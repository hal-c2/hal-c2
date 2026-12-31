defmodule HalC2.Templates do
  @moduledoc """
  The MC's app template catalog (`templates.*` RPC methods).

  Discovers bundled templates (`HalC2.Templates.Bundled`) and user-installed
  templates under `<MC_DATA>/templates/<id>/template.json`, caches the catalog
  in an ETS table for fast lock-free reads, installs/uninstalls third-party
  template packages safely (`HalC2.Templates.Zip`), and scaffolds new app
  projects (`HalC2.Templates.Scaffold`).

  When a user template has the same id as a bundled template, the user package
  takes precedence only if its semver is strictly newer; otherwise the bundled
  template stays active with `passedOver` explaining why.
  """

  use GenServer

  alias HalC2.{Attachments, Paths}
  alias HalC2.Templates.{Bundled, Package, Scaffold, Zip}

  @table :hal_c2_templates
  @call_timeout 120_000

  @category_order %{
    "starter" => 0,
    "desktop" => 1,
    "web" => 2,
    "plugin" => 3,
    "business" => 4,
    "communications" => 5,
    "other" => 6
  }

  # --- lifecycle -------------------------------------------------------------

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Directory where user-installed template packages live."
  def templates_dir, do: Path.join(Paths.data_dir(), "templates")

  # --- public API & RPC dispatch ---------------------------------------------

  @doc "Lists all catalog entries, sorted by category and name."
  def list do
    case :ets.whereis(@table) do
      :undefined ->
        []

      _ ->
        @table
        |> :ets.tab2list()
        |> Enum.map(fn {_id, record} -> record.entry end)
        |> Enum.sort_by(&sort_key/1)
    end
  end

  @doc "Rescans bundled and user template directories."
  def rescan do
    GenServer.call(__MODULE__, :rescan, @call_timeout)
  end

  @doc "RPC dispatcher invoked by `HalC2.Rpc` for `templates.*`."
  def handle("list", _input), do: {:ok, %{"templates" => list()}}

  def handle("rescan", _input), do: {:ok, %{"templates" => rescan()}}

  def handle("file", %{"id" => id, "path" => path})
      when is_binary(id) and is_binary(path) do
    with {:ok, record} <- fetch_record(id),
         {:ok, file} <- Package.read_file(record.dir, path) do
      {:ok, file}
    else
      {:error, :not_found} ->
        {:error, %{"_tag" => "TemplateNotFound", "message" => "Unknown template #{inspect(id)}."}}

      {:error, msg} ->
        {:error, %{"_tag" => "TemplateFileNotFound", "message" => msg}}
    end
  end

  def handle("file", _input),
    do: {:error, %{"_tag" => "TemplateError", "message" => "id and path are required."}}

  def handle("install", %{"zipBase64" => encoded}) when is_binary(encoded) do
    case Base.decode64(String.trim(encoded)) do
      {:ok, bytes} ->
        install_zip_bytes(bytes)

      :error ->
        {:error,
         %{"_tag" => "TemplateInstallError", "message" => "zipBase64 is not valid base64."}}
    end
  end

  def handle("install", %{"attachmentId" => attachment_id}) when is_binary(attachment_id) do
    case read_attachment_bytes(attachment_id) do
      {:ok, bytes} ->
        install_zip_bytes(bytes)

      {:error, msg} ->
        {:error, %{"_tag" => "TemplateInstallError", "message" => msg}}
    end
  end

  def handle("install", %{"url" => url} = input) when is_binary(url) do
    if input["acceptUnsigned"] == true do
      case Zip.download(String.trim(url)) do
        {:ok, bytes} ->
          install_zip_bytes(bytes)

        {:error, msg} ->
          {:error, %{"_tag" => "TemplateInstallError", "message" => msg}}
      end
    else
      {:error,
       %{
         "_tag" => "TemplateUnsigned",
         "message" =>
           "Downloading a template from #{url} requires accepting an unsigned template package (acceptUnsigned: true)."
       }}
    end
  end

  def handle("install", _input) do
    {:error,
     %{
       "_tag" => "TemplateInstallError",
       "message" => "Provide zipBase64, attachmentId, or url to install a template."
     }}
  end

  def handle("uninstall", %{"id" => id}) when is_binary(id) do
    GenServer.call(__MODULE__, {:uninstall, String.trim(id)}, @call_timeout)
  end

  def handle("uninstall", _input),
    do: {:error, %{"_tag" => "TemplateError", "message" => "id is required."}}

  def handle("createApp", %{"templateId" => id} = input) when is_binary(id) do
    case fetch_record(String.trim(id)) do
      {:ok, %{status: :ready, manifest: manifest, dir: dir, entry: entry}} ->
        bundled? = entry["bundled"] == true and entry["source"] == "bundled"

        case Scaffold.create(%{manifest: manifest, dir: dir, bundled?: bundled?}, input) do
          {:ok, result} ->
            {:ok, result}

          {:error, msg} when is_binary(msg) ->
            {:error, %{"_tag" => "TemplateCreateError", "message" => msg}}

          {:error, %{} = err} ->
            {:error, err}
        end

      {:ok, %{entry: %{"error" => err}}} ->
        {:error,
         %{
           "_tag" => "TemplateUnavailable",
           "message" => "Template #{id} cannot be used: #{err || "invalid template package"}"
         }}

      {:error, :not_found} ->
        {:error, %{"_tag" => "TemplateNotFound", "message" => "Unknown template #{inspect(id)}."}}
    end
  end

  def handle("createApp", _input),
    do:
      {:error,
       %{"_tag" => "TemplateCreateError", "message" => "templateId and name are required."}}

  def handle(method, _input),
    do: {:error, %{"_tag" => "TemplateError", "message" => "Unknown templates method: #{method}"}}

  # --- GenServer callbacks ---------------------------------------------------

  @impl true
  def init(_opts) do
    ensure_table()
    scan_into_table()
    {:ok, %{}}
  end

  @impl true
  def handle_call(:rescan, _from, state) do
    scan_into_table()
    {:reply, list(), state}
  end

  def handle_call({:install_dir, unpacked_dir, staging_root}, _from, state) do
    reply = do_install_dir(unpacked_dir, staging_root)
    {:reply, reply, state}
  end

  def handle_call({:uninstall, id}, _from, state) do
    reply = do_uninstall(id)
    {:reply, reply, state}
  end

  # --- install & uninstall ---------------------------------------------------

  defp install_zip_bytes(bytes) do
    staging = Path.join(System.tmp_dir!(), "hal-c2-tpl-#{HalC2.Environment.uuid4()}")

    case Zip.unpack(bytes, staging) do
      {:ok, unpacked_dir} ->
        GenServer.call(__MODULE__, {:install_dir, unpacked_dir, staging}, @call_timeout)

      {:error, msg} ->
        {:error, %{"_tag" => "TemplateInstallError", "message" => msg}}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp do_install_dir(unpacked_dir, staging_root) do
    try do
      id = Path.basename(unpacked_dir)

      if not Package.valid_slug?(id) do
        {:error,
         %{"_tag" => "TemplateInstallError", "message" => "Invalid template id #{inspect(id)}."}}
      else
        dest_root = templates_dir()
        dest = Path.join(dest_root, id)

        # Dot-prefixed so `list_user_dirs/0` never scans a backup dir if a crash interrupts install,
        # while staying on the same filesystem as `dest` for atomic `File.rename/2`.
        backup = Path.join(dest_root, ".bak-#{id}-#{HalC2.Environment.uuid4()}")

        with :ok <- File.mkdir_p(dest_root),
             {:ok, had_existing?} <- backup_existing(dest, backup) do
          case move_or_copy(unpacked_dir, dest) do
            :ok ->
              if had_existing?, do: Paths.remove_tree(backup)
              scan_into_table()

              case fetch_record(id) do
                {:ok, %{entry: entry}} ->
                  {:ok, %{"template" => entry}}

                {:error, :not_found} ->
                  {:error,
                   %{
                     "_tag" => "TemplateInstallError",
                     "message" => "Installed template #{id} could not be loaded."
                   }}
              end

            {:error, reason} ->
              Paths.remove_tree(dest)

              if had_existing? and File.exists?(backup) do
                File.rename(backup, dest)
              end

              {:error,
               %{
                 "_tag" => "TemplateInstallError",
                 "message" => "Could not place template package: #{inspect(reason)}"
               }}
          end
        else
          {:error, reason} ->
            {:error,
             %{
               "_tag" => "TemplateInstallError",
               "message" => "Could not prepare template install: #{inspect(reason)}"
             }}
        end
      end
    after
      Paths.remove_tree(staging_root)
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp backup_existing(dest, backup) do
    if File.exists?(dest) do
      case File.rename(dest, backup) do
        :ok -> {:ok, true}
        {:error, reason} -> {:error, reason}
      end
    else
      {:ok, false}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp do_uninstall(id) do
    if not Package.valid_slug?(id) do
      {:error, %{"_tag" => "TemplateError", "message" => "Invalid template id #{inspect(id)}."}}
    else
      user_path = Path.join(templates_dir(), id)
      bundled_exists? = Enum.any?(Bundled.package_dirs(), &(Path.basename(&1) == id))

      cond do
        File.exists?(user_path) ->
          Paths.remove_tree(user_path)
          scan_into_table()
          {:ok, %{"removed" => true, "restoredBundled" => bundled_exists?}}

        bundled_exists? ->
          {:error,
           %{
             "_tag" => "TemplateBundled",
             "message" => "Bundled template #{id} cannot be uninstalled."
           }}

        true ->
          {:error,
           %{"_tag" => "TemplateNotFound", "message" => "Template #{id} is not installed."}}
      end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp move_or_copy(src, dst) do
    case File.rename(src, dst) do
      :ok ->
        :ok

      {:error, :exdev} ->
        case File.cp_r(src, dst) do
          {:ok, _} -> :ok
          {:error, reason, _file} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_attachment_bytes(attachment_id) do
    result =
      case Attachments.read(%{"id" => attachment_id}) do
        {:ok, bytes} when is_binary(bytes) -> {:ok, bytes}
        _ -> {:error, "The uploaded zip is not on this MC."}
      end

    Attachments.delete(%{"attachmentId" => attachment_id})
    result
  end

  # --- scanning & ETS --------------------------------------------------------

  defp ensure_table do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    end

    :ok
  end

  defp fetch_record(id) do
    case :ets.whereis(@table) do
      :undefined ->
        {:error, :not_found}

      _ ->
        case :ets.lookup(@table, id) do
          [{^id, record}] -> {:ok, record}
          [] -> {:error, :not_found}
        end
    end
  end

  defp scan_into_table do
    bundled =
      Bundled.package_dirs()
      |> Map.new(fn dir -> {Path.basename(dir), read_candidate(dir, "bundled", true)} end)

    user =
      list_user_dirs()
      |> Map.new(fn dir -> {Path.basename(dir), read_candidate(dir, "user", false)} end)

    merged =
      MapSet.union(MapSet.new(Map.keys(bundled)), MapSet.new(Map.keys(user)))
      |> Enum.map(fn id ->
        {id, merge_candidate(Map.get(bundled, id), Map.get(user, id))}
      end)

    new_ids = MapSet.new(merged, &elem(&1, 0))

    # Upsert all current records first, then prune removed ids so concurrent
    # ETS readers never observe an empty or partially populated catalog.
    if merged != [] do
      :ets.insert(@table, merged)
    end

    existing_ids = :ets.foldl(fn {id, _}, acc -> [id | acc] end, [], @table)

    for id <- existing_ids, not MapSet.member?(new_ids, id) do
      :ets.delete(@table, id)
    end

    :ok
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp list_user_dirs do
    dir = templates_dir()

    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.reject(&String.starts_with?(&1, "."))
        |> Enum.map(&Path.join(dir, &1))
        |> Enum.filter(fn path ->
          case File.lstat(path) do
            {:ok, %File.Stat{type: :directory}} -> true
            _ -> false
          end
        end)

      {:error, _} ->
        []
    end
  end

  defp read_candidate(dir, source, bundled?) do
    case Package.read(dir) do
      {:ok, manifest, rev} ->
        %{
          status: :ready,
          dir: dir,
          manifest: manifest,
          revision: rev,
          source: source,
          bundled: bundled?,
          entry:
            Package.to_entry(manifest, %{
              source: source,
              bundled: bundled?,
              revision: rev
            })
        }

      {:incompatible, partial, msg, rev} ->
        %{
          status: :incompatible,
          dir: dir,
          manifest: nil,
          revision: rev,
          source: source,
          bundled: bundled?,
          error: msg,
          version: partial[:version],
          entry:
            Package.to_error_entry(partial, "incompatible", msg, %{
              id: Path.basename(dir),
              source: source,
              bundled: bundled?,
              revision: rev
            })
        }

      {:error, partial, msg, rev} ->
        %{
          status: :error,
          dir: dir,
          manifest: nil,
          revision: rev,
          source: source,
          bundled: bundled?,
          error: msg,
          version: partial[:version],
          entry:
            Package.to_error_entry(partial, "error", msg, %{
              id: Path.basename(dir),
              source: source,
              bundled: bundled?,
              revision: rev
            })
        }
    end
  end

  defp merge_candidate(bundled, nil), do: bundled
  defp merge_candidate(nil, user), do: user

  defp merge_candidate(
         %{status: :ready, manifest: bm} = bundled,
         %{status: :ready, manifest: um} = user
       ) do
    if Package.newer_version?(um.version, bm.version) do
      %{
        user
        | entry: Map.put(user.entry, "replacesBundled", bm.version)
      }
    else
      passed = %{
        "version" => um.version,
        "reason" =>
          "User template version #{um.version} is not newer than bundled version #{bm.version}."
      }

      %{
        bundled
        | entry: Map.put(bundled.entry, "passedOver", passed)
      }
    end
  end

  defp merge_candidate(%{status: :ready} = bundled, user) do
    passed = %{
      "version" => Map.get(user, :version),
      "reason" => Map.get(user, :error) || "User template package is invalid."
    }

    %{bundled | entry: Map.put(bundled.entry, "passedOver", passed)}
  end

  defp merge_candidate(_bundled, user), do: user

  defp sort_key(entry) do
    cat_rank = Map.get(@category_order, entry["category"], 99)
    {cat_rank, String.downcase(entry["name"] || entry["id"] || "")}
  end
end
