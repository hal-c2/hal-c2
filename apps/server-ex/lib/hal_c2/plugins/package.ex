defmodule HalC2.Plugins.Package do
  @moduledoc """
  A plugin package: a directory `<plugins>/<id>/` holding `plugin.json` (the
  manifest, `PluginManifest` in `packages/contracts/src/plugin.ts`), an optional
  `mc/` of Elixir sources the MC compiles in name order, and the UI parts and
  assets the MC serves to its clients (`file/3`).

  `read/1` checks the manifest and turns it into the atom-keyed map
  `HalC2.Plugins` keeps for every plugin, with the manifest itself under
  `:package`. The checks are the ones the MC relies on; the contract's schema is the
  complete description for authors.
  """

  @permissions %{
    "projects:read" => "Read this MC's projects and their repositories",
    "pullRequests:read" => "Read pull requests",
    "pullRequests:write" => "Comment on, review and change pull requests",
    "issues:read" => "Read issues, milestones and boards",
    "issues:write" => "Create and change issues, milestones and boards",
    "slack:read" => "Read Slack channels and hear messages to the bot",
    "slack:write" => "Post in Slack as the bot",
    "threads:read" => "Read threads",
    "threads:create" => "Start threads that run agents",
    "threads:organize" =>
      "Settle and stop threads it started, and show or hide them in the thread list",
    "agentTools" => "Offer tools to agents",
    "turns:observe" =>
      "See what agents do in every thread: the tools they call, what those return, and the tokens turns use",
    "runs:shape" =>
      "Add context to agents starting a new conversation, and turn some of their tools off",
    "threads:steer" => "Send messages to agents while they work",
    "threads:notice" => "Show notices in threads, with a button to stop the agent",
    "textGeneration" => "Ask your text generation model to write for it",
    "providers:configure" => "Add provider instances of its own and keep them set up",
    "push:deliver" =>
      "Read the phones registered for push and deliver alerts to them, dropping a registration whose endpoint is gone",
    "browserProfiles:writeCookies" =>
      "Write cookies into a browser profile, and list the profiles to offer them",
    "observability:export" =>
      "Receive the trace spans clients send this MC, to export them where you point it",
    "diagnostics:read" =>
      "Read this MC's resource samples and trace diagnostics: the processes it runs, their CPU and memory, and its recorded spans",
    "globalShortcuts" =>
      "Hold shortcuts it declares while another app is in front, and hear when they are pressed",
    "drafts:attach" =>
      "Attach what it makes to the draft you are writing, or start one in the current project"
  }

  @setting_types ~w(text longText secret boolean number choice list object)

  # The shape of what the MC and its clients read from a manifest, after
  # `PluginManifest`: `:text` is a non-empty string, `:slug` one that is fit for an
  # id, `:path` a relative path inside the package, `{:map, required, optional}` an
  # object with those keys. An optional key that is absent or null is left out.
  @contributes {:map, %{},
                %{
                  "pages" =>
                    {:list,
                     {:map, %{"id" => :slug, "title" => :text, "qml" => :path},
                      %{"icon" => :text}}},
                  "threadKinds" =>
                    {:list,
                     {:map, %{"kind" => :text, "label" => :text},
                      %{"rowMark" => :path, "header" => :path}}},
                  "slots" =>
                    {:list, {:map, %{"slot" => :text, "qml" => :path}, %{"order" => :int}}},
                  "settingsPage" => :path,
                  "flows" =>
                    {:list,
                     {:map, %{"id" => :slug, "name" => :text, "path" => :path},
                      %{"description" => :string, "keepTriggerValues" => :bool}}},
                  "nodeTypes" =>
                    {:list,
                     {:map, %{"type" => :node_type, "label" => :text},
                      %{
                        "description" => :string,
                        "permissions" => {:list, :text},
                        "pure" => :bool,
                        "module" => :module
                      }}},
                  "globalShortcuts" =>
                    {:list, {:map, %{"id" => :slug, "label" => :text, "action" => :text}, %{}}},
                  "attachToDraft" => :bool
                }}
  @shape {:map, %{},
          %{
            "author" => {:map, %{"name" => :text}, %{"url" => :text}},
            "homepage" => :text,
            "license" => :text,
            "icon" => :path,
            "screenshots" => {:list, {:map, %{"path" => :path}, %{"caption" => :string}}},
            "permissions" => {:list, {:map, %{"id" => :text, "reason" => :text}, %{}}},
            "settings" =>
              {:list,
               {:map, %{"key" => :text},
                %{"label" => :text, "description" => :string, "exec" => :bool}}},
            "execCalls" => {:list, :text},
            "provider" =>
              {:map, %{"driver" => :driver},
               %{
                 "name" => :text,
                 "capabilities" => {:list, :text},
                 "defaultEnabled" => :bool,
                 "instanceSettings" =>
                   {:list,
                    {:map, %{"key" => :text},
                     %{"label" => :text, "description" => :string, "exec" => :bool}}}
               }},
            "contributes" => @contributes,
            "threadsStay" => :bool,
            "defaultEnabled" => :bool,
            "migration" =>
              {:map, %{},
               %{
                 "fromSettingsKeys" => {:list, :text},
                 "fromStoreMeta" => {:list, :text},
                 "moveSettings" => {:record, :text},
                 "grantPermissions" => {:list, :text}
               }}
          }}
  # `PackagePath`'s pattern: never absolute, never `..`.
  @path ~r/^(?!\/)(?!.*(?:^|\/)\.\.(?:\/|$))[\w.\/-]+$/
  # Served as text: Qt's QML, Ljós's API (`.ljos`) and its TypeScript (`.lts`, `.ts`), and
  # the rest a page reads.
  @text ~w(.qml .ljos .lts .ts .js .mjs .json .md .txt .svg .css)
  # `PluginNodeTypeContribution`'s pattern; flows name the type `<pluginId>.<type>`.
  @node_type ~r/^[a-z][A-Za-z0-9]*(\.[a-z][A-Za-z0-9]*)*$/
  # An Elixir module name, as a pure node type's `module` gives it.
  @module ~r/^[A-Z][A-Za-z0-9_]*(\.[A-Z][A-Za-z0-9_]*)*$/
  # `ProviderDriverKind`'s slug: instances name their driver by it.
  @driver ~r/^[a-zA-Z][a-zA-Z0-9_-]{0,63}$/

  @doc "A permission's label as the consent shows it."
  def permission_label(id), do: @permissions[id] || id

  @doc "The package directories under `dir`."
  def dirs(dir) do
    dir
    |> Path.join("*/plugin.json")
    |> Path.wildcard()
    |> Enum.map(&Path.dirname/1)
  end

  @doc """
  `{:ok, manifest, sources, hash}` for the package at `dir`, where `sources` are its
  `mc/*.ex` files and `hash` covers every file in it; `{:error, message, hash}` when
  its manifest cannot be used.
  """
  def read(dir) do
    hash = hash(dir)
    file = Path.join(dir, "plugin.json")

    with {:ok, text} <- File.read(file),
         {:ok, json} <- decode(text),
         :ok <- check(json, Path.basename(dir)),
         :ok <- check_flows(json, dir),
         :ok <- check_pure(json, dir) do
      sources = dir |> Path.join("mc/*.ex") |> Path.wildcard() |> Enum.sort()
      {:ok, manifest(json), sources, hash}
    else
      {:error, reason} when is_atom(reason) ->
        {:error, "plugin.json could not be read: #{:file.format_error(reason)}", hash}

      {:error, message} ->
        {:error, message, hash}
    end
  end

  @doc """
  Whether the package `id` installed here declares that its threads never leave the
  machine (`"threadsStay"` in its `plugin.json`). It is read from the package on disk,
  so it holds with the plugin off and with no plugin host running (an export from the
  command line); a plugin that is not installed declares nothing. `HalC2.Plugins.threads_stay?/1`
  also asks the version loaded.

  It fails closed: a package that is there (its directory, or the copy set aside) but
  whose `plugin.json` is missing, unreadable, not valid JSON or not a JSON object is
  taken to declare it, since the declaration cannot be read and a thread from before
  the mark would otherwise leave when the plugin host starts with the manifest broken.
  Its threads stay until the manifest is fixed or the package is uninstalled.

  While `replace/3` replaces the package, which takes two renames (`aside_dir/2`), the
  manifest moved aside speaks for it. The installed package is
  read, then the one aside, then the installed one again: absent at the first read,
  the package was aside then, and absent aside too, the replacement is in place by
  the next read. A few rounds cover installs one after another.
  """
  def threads_stay?(id) when is_binary(id) do
    if Regex.match?(~r/\A[\w.-]+\z/, id) and id not in [".", ".."] do
      plugins = Path.join(HalC2.Paths.data_dir(), "plugins")
      declared(Path.join(plugins, id), aside_dir(plugins, id), 3)
    else
      false
    end
  end

  def threads_stay?(_id), do: false

  defp declared(installed, aside, rounds) do
    case manifest_at(installed) do
      :absent -> declared_aside(installed, aside, rounds)
      found -> stays?(found)
    end
  end

  defp declared_aside(installed, aside, rounds) do
    case manifest_at(aside) do
      :absent when rounds > 1 -> declared(installed, aside, rounds - 1)
      :absent -> false
      found -> stays?(found)
    end
  end

  # Only a `threadsStay` that is absent or `false` frees the threads. Any other value fails
  # the manifest's validation, and like an unreadable manifest it keeps them where they are.
  defp stays?({:ok, json}), do: Map.get(json, "threadsStay", false) != false
  defp stays?(:unreadable), do: true

  # The manifest of the package at `dir`: `:absent` when there is no such package, and
  # `:unreadable` when there is one whose manifest says nothing, or when the disk cannot
  # say whether there is one (the plugins directory cannot be read, say).
  defp manifest_at(dir) do
    with :present <- presence(dir) do
      with {:ok, text} <- File.read(Path.join(dir, "plugin.json")),
           {:ok, %{} = json} <- HalC2.TextJSON.decode_file(text),
           do: {:ok, json},
           else: (_ -> with(:present <- presence(dir), do: :unreadable))
    end
  end

  defp presence(dir) do
    case File.lstat(dir) do
      {:ok, _} -> :present
      {:error, reason} when reason in [:enoent, :enotdir] -> :absent
      {:error, _} -> :unreadable
    end
  end

  @doc """
  Where `replace/3` copies a new version of package `id` before it goes into `plugins`, beside that directory, where a scan does not see it.
  """
  def staged_dir(plugins, id), do: Path.join(Path.dirname(plugins), ".plugin-#{id}.partial")

  @doc """
  Where `replace/3` moves the installed package `id` aside, between
  renaming it away and renaming its replacement (`staged_dir/2`) into its place, and
  then removes it. `threads_stay?/1` reads it.
  """
  def aside_dir(plugins, id), do: Path.join(Path.dirname(plugins), ".plugin-#{id}.old")

  @doc """
  Replaces package `id` in `plugins` with the one `fill` writes into the directory it is
  given (`staged_dir/2`), or installs it there, as `mix hal_c2.plugins.install` does: the
  installed package goes aside (`aside_dir/2`), the new one into its place, and the one
  aside is removed.

  Cut off at any point (a crash, a kill, a full disk), it leaves the package installed
  or aside, so `threads_stay?/1` always has a manifest to read and a plugin's threads
  never read as those of a plugin that was uninstalled. An install cut off between its
  two renames left the package aside with nothing in its place: the next one puts it
  back before it stages, and removes what is aside only with a package in place.
  """
  def replace(plugins, id, fill) do
    staged = staged_dir(plugins, id)
    aside = aside_dir(plugins, id)
    target = Path.join(plugins, id)

    if presence(target) == :absent, do: put_back(aside, target)
    File.rm_rf!(staged)
    if presence(target) == :present, do: File.rm_rf!(aside)

    fill.(staged)

    if presence(target) == :present, do: File.rename!(target, aside)
    File.rename!(staged, target)
    File.rm_rf!(aside)
    :ok
  end

  # Nothing aside is a first install. Any other failure stops the install with the
  # package still aside, where `threads_stay?/1` reads it.
  defp put_back(aside, target) do
    case File.rename(aside, target) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        raise File.RenameError,
          reason: reason,
          action: "rename",
          source: aside,
          destination: target
    end
  end

  @doc """
  A file of the package at `dir` as `PluginFileResult` fields, or an error when the
  path leaves the package or names no file.
  """
  def file(dir, path, revision) do
    with path when is_binary(path) <- safe(dir, path),
         {:ok, content} <- File.read(Path.join(dir, path)) do
      if Path.extname(path) in @text and String.valid?(content),
        do: {:ok, result(path, "utf8", content, revision)},
        else: {:ok, result(path, "base64", Base.encode64(content), revision)}
    else
      _ -> {:error, "#{path} is not a file of this plugin."}
    end
  end

  defp result(path, encoding, content, revision),
    do: %{"path" => path, "encoding" => encoding, "content" => content, "revision" => revision}

  # A path inside the package, symlinks included, or nil.
  defp safe(dir, path) when is_binary(path) do
    case Path.safe_relative(path, dir) do
      {:ok, relative} -> relative
      :error -> nil
    end
  end

  defp safe(_dir, _path), do: nil

  @doc """
  Copies the package at `dir` to `to`: the files it can serve, without its `.git`
  checkout or what a link in it leads to outside it. A file it cannot copy (one an
  install removed meanwhile, or one it cannot read) is `{:error, message}`.
  """
  def copy(dir, to) do
    Enum.reduce_while(files(dir), :ok, fn file, :ok ->
      path = Path.relative_to(file, dir)
      target = Path.join(to, path)

      with :ok <- File.mkdir_p(Path.dirname(target)),
           :ok <- File.cp(file, target) do
        {:cont, :ok}
      else
        {:error, reason} ->
          {:halt, {:error, "#{path} could not be copied: #{:file.format_error(reason)}"}}
      end
    end)
  end

  # The files the package can serve. Hidden files count; a `.git` checkout of the
  # package does not, nor does a link that leads out of it.
  defp files(dir) do
    dir
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.reject(&(".git" in Path.split(Path.relative_to(&1, dir))))
    |> Enum.filter(&(File.regular?(&1) and safe(dir, Path.relative_to(&1, dir)) != nil))
    |> Enum.sort()
  end

  defp hash(dir) do
    dir
    |> files()
    |> Enum.reduce(:crypto.hash_init(:sha256), fn file, acc ->
      acc
      |> :crypto.hash_update(Path.relative_to(file, dir))
      |> :crypto.hash_update(contents(file))
    end)
    |> :crypto.hash_final()
  end

  # A file that cannot be read (gone since the listing, as when an install replaces the
  # package under a scan) hashes as its error, so the next scan reads it again. A file
  # that can hashes as it always did: an upgrade leaves the packages' hashes as they were.
  defp contents(file) do
    case File.read(file) do
      {:ok, bytes} -> bytes
      {:error, reason} -> "\0could not be read: #{reason}"
    end
  end

  defp decode(text) do
    case HalC2.TextJSON.decode_file(text) do
      {:ok, %{} = json} -> {:ok, json}
      {:ok, _} -> {:error, "plugin.json must hold an object."}
      {:error, _} -> {:error, "plugin.json is not valid JSON."}
    end
  end

  defp check(json, dirname) do
    cond do
      not is_binary(json["id"]) ->
        {:error, "plugin.json has no id."}

      json["id"] != dirname ->
        {:error,
         "plugin.json names the id #{inspect(json["id"])}, but its directory is #{inspect(dirname)}; they must be the same."}

      # The id goes into tab, topic and cache keys, so it is held to `PluginManifest`'s pattern.
      not slug?(json["id"]) ->
        {:error,
         "plugin.json names the id #{inspect(json["id"])}; an id is lowercase letters, digits and dashes, starting with a letter."}

      missing = Enum.find(~w(name version description), &(not text?(json[&1]))) ->
        {:error, "plugin.json has no #{missing}."}

      not is_integer(json["apiVersion"]) ->
        {:error, "plugin.json has no apiVersion."}

      problem = misshapen(json, @shape, nil) ->
        {:error, "plugin.json does not fit its schema: #{problem}."}

      # A page's id is its tab's, so two pages cannot share one.
      at = repeated_page(json) ->
        {:error,
         "plugin.json does not fit its schema: #{at} must differ from the other pages' ids."}

      at =
          repeated(json, "flows", "id") || repeated(json, "nodeTypes", "type") ||
            repeated(json, "globalShortcuts", "id") ->
        {:error, "plugin.json does not fit its schema: #{at} must differ from the others."}

      problem = undeclared_node_permission(json) ->
        {:error, "plugin.json #{problem}"}

      problem = migration_problem(json) ->
        {:error, "plugin.json #{problem}"}

      type = core_node_type(json) ->
        {:error, "plugin.json names a node type #{type}, which is HAL-C2's own."}

      unknown = Enum.find(list(json["permissions"]), &(not Map.has_key?(@permissions, &1["id"]))) ->
        {:error, "plugin.json asks for the unknown permission #{inspect(unknown["id"])}."}

      field = Enum.find(list(json["settings"]), &(not setting?(&1))) ->
        {:error, "plugin.json has a setting HAL-C2 cannot show: #{inspect(field)}."}

      field =
          Enum.find(
            list(json["settings"]),
            &(&1["default"] != nil and not typed?(&1, &1["default"]))
          ) ->
        {:error,
         "plugin.json gives the setting #{inspect(field["key"])} a default it cannot take: #{inspect(field["default"])}."}

      field =
          Enum.find(
            list((json["provider"] || %{})["instanceSettings"]),
            &(not HalC2.Plugins.ProviderSettings.valid?(&1))
          ) ->
        {:error,
         "plugin.json has a provider instance setting HAL-C2 cannot show: #{inspect(field)}."}

      # A saved value is checked against every field of its key, so one key
      # declared twice (as text and as a boolean, say) could take no value.
      at = repeated_instance_setting(json) ->
        {:error, "plugin.json does not fit its schema: #{at} must differ from the others."}

      true ->
        :ok
    end
  end

  # Where `value` does not have `shape`, as "<where> must be <what>", or nil.
  defp misshapen(value, {:map, required, optional}, at) when is_map(value) do
    Enum.find_value(required, fn {key, shape} ->
      if value[key] == nil,
        do: "#{under(at, key)} is missing",
        else: misshapen(value[key], shape, under(at, key))
    end) ||
      Enum.find_value(optional, fn {key, shape} ->
        if value[key] != nil, do: misshapen(value[key], shape, under(at, key))
      end)
  end

  defp misshapen(value, {:list, shape}, at) when is_list(value) do
    value
    |> Enum.with_index()
    |> Enum.find_value(fn {item, i} -> misshapen(item, shape, "#{at}[#{i}]") end)
  end

  defp misshapen(value, {:record, shape}, at) when is_map(value) do
    Enum.find_value(value, fn {key, item} -> misshapen(item, shape, under(at, key)) end)
  end

  defp misshapen(value, :text, _at) when is_binary(value) and value != "", do: nil

  defp misshapen(value, :slug, at) when is_binary(value) do
    if not slug?(value),
      do: "#{at} must be lowercase letters, digits and dashes, starting with a letter"
  end

  defp misshapen(value, :node_type, at) when is_binary(value) do
    if not Regex.match?(@node_type, value),
      do: "#{at} must be camelCase words joined by dots, such as resolveTitle"
  end

  defp misshapen(value, :module, at) when is_binary(value) do
    if not Regex.match?(@module, value),
      do: "#{at} must be an Elixir module name, such as AwsBudget.Plan"
  end

  defp misshapen(value, :driver, at) when is_binary(value) do
    if not Regex.match?(@driver, value),
      do:
        "#{at} must be letters, digits, dashes and underscores, starting with a letter, at most 64"
  end

  defp misshapen(value, :path, at) when is_binary(value) do
    if not Regex.match?(@path, value), do: "#{at} must be a relative path inside the package"
  end

  defp misshapen(value, :string, _at) when is_binary(value), do: nil
  defp misshapen(value, :int, _at) when is_integer(value), do: nil
  defp misshapen(value, :bool, _at) when is_boolean(value), do: nil
  defp misshapen(_value, :bool, at), do: "#{at} must be true or false"
  defp misshapen(_value, {:map, _, _}, at), do: "#{at} must be an object"
  defp misshapen(_value, {:record, _}, at), do: "#{at} must be an object"
  defp misshapen(_value, {:list, _}, at), do: "#{at} must be a list"
  defp misshapen(_value, :int, at), do: "#{at} must be a whole number"
  defp misshapen(_value, _text, at), do: "#{at} must be text"

  defp under(nil, key), do: key
  defp under(at, key), do: "#{at}.#{key}"

  defp text?(value), do: is_binary(value) and value != ""
  defp slug?(value), do: Regex.match?(~r/^[a-z][a-z0-9-]*$/, value)

  # Where a page names an id an earlier page has, or nil.
  defp repeated_page(json) do
    ids = Enum.map(list((json["contributes"] || %{})["pages"]), & &1["id"])

    Enum.find_value(Enum.with_index(ids), fn {id, i} ->
      if id in Enum.take(ids, i), do: "contributes.pages[#{i}].id"
    end)
  end

  defp repeated(json, part, key) do
    values = Enum.map(list((json["contributes"] || %{})[part]), & &1[key])

    Enum.find_value(Enum.with_index(values), fn {value, i} ->
      if value in Enum.take(values, i), do: "contributes.#{part}[#{i}].#{key}"
    end)
  end

  defp repeated_instance_setting(json) do
    keys = Enum.map(list((json["provider"] || %{})["instanceSettings"]), & &1["key"])

    Enum.find_value(Enum.with_index(keys), fn {key, i} ->
      if key in Enum.take(keys, i), do: "provider.instanceSettings[#{i}].key"
    end)
  end

  # A node type goes by `<pluginId>.<type>`, which must not be a core type's name.
  defp core_node_type(json) do
    list((json["contributes"] || %{})["nodeTypes"])
    |> Enum.map(&"#{json["id"]}.#{&1["type"]}")
    |> Enum.find(&HalC2.Flows.NodeTypes.module/1)
  end

  # A node type may only use what the plugin asks for, so the consent covers it.
  defp undeclared_node_permission(json) do
    asked = MapSet.new(list(json["permissions"]), & &1["id"])

    list((json["contributes"] || %{})["nodeTypes"])
    |> Enum.find_value(fn node_type ->
      case Enum.reject(node_type["permissions"] || [], &MapSet.member?(asked, &1)) do
        [] ->
          nil

        [id | _] ->
          "gives the node type #{inspect(node_type["type"])} the permission #{inspect(id)}, which the plugin does not ask for."
      end
    end)
  end

  # A migration may grant only what the plugin asks for, and may move an old
  # setting only to a setting the plugin declares (`HalC2.Plugins.Migration`).
  defp migration_problem(json) do
    migration = json["migration"]
    asked = MapSet.new(list(json["permissions"]), & &1["id"])
    declared = MapSet.new(list(json["settings"]), & &1["key"])
    targets = if is_map(migration), do: Map.values(migration["moveSettings"] || %{}), else: []

    cond do
      not is_map(migration) ->
        nil

      id =
          Enum.find(migration["grantPermissions"] || [], &(not MapSet.member?(asked, &1))) ->
        "gives its migration the permission #{inspect(id)}, which the plugin does not ask for."

      key =
          Enum.find_value(migration["moveSettings"] || %{}, fn {_from, to} ->
            if not MapSet.member?(declared, to), do: to
          end) ->
        "moves an old setting to #{inspect(key)}, which is not one of its settings."

      targets != Enum.uniq(targets) ->
        "moves two old settings to the same setting of its own."

      true ->
        nil
    end
  end

  # Each shipped flow's file is there and holds a flow (`HalC2.Flows.Overrides.base/1`).
  defp check_flows(json, dir) do
    list((json["contributes"] || %{})["flows"])
    |> Enum.find_value(:ok, fn flow ->
      case read_flow(dir, flow["path"]) do
        {:ok, _base} ->
          nil

        {:error, message} ->
          {:error, "plugin.json ships the flow #{inspect(flow["id"])}, but #{message}"}
      end
    end)
  end

  @doc """
  The directory of the package at `dir`'s pure code (`pure/*.ex`, which runs in
  `HalC2.Plugins.Sandbox`), or nil when it has none.
  """
  def pure(dir) do
    pure = Path.join(dir, "pure")
    if Path.wildcard(Path.join(pure, "*.ex")) != [], do: pure
  end

  # A pure node type names the module in `pure/` that runs it, and asks for no
  # permission: its sandbox has nothing a permission would let it use.
  defp check_pure(json, dir) do
    list((json["contributes"] || %{})["nodeTypes"])
    |> Enum.find_value(:ok, fn node_type ->
      type = inspect(node_type["type"])

      cond do
        node_type["pure"] != true and node_type["module"] != nil ->
          {:error,
           "plugin.json names a module for the node type #{type}, which only a pure node type has."}

        node_type["pure"] != true ->
          nil

        node_type["module"] == nil ->
          {:error,
           "plugin.json marks the node type #{type} pure, but names no module in pure/ to run it."}

        (node_type["permissions"] || []) != [] ->
          {:error,
           "plugin.json gives the pure node type #{type} permissions; it runs in a sandbox, where none apply."}

        pure(dir) == nil ->
          {:error,
           "plugin.json marks the node type #{type} pure, but the plugin has no pure/*.ex code."}

        true ->
          nil
      end
    end)
  end

  @doc """
  The base of a flow the package at `dir` ships at `path` (`HalC2.Flows.Overrides.base/1`).
  """
  # `safe/2` keeps the read inside the package, links included.
  # sobelow_skip ["Traversal.FileModule"]
  def read_flow(dir, path) do
    with path when is_binary(path) <- safe(dir, path),
         {:ok, text} <- File.read(Path.join(dir, path)),
         {:json, {:ok, json}} <- {:json, HalC2.TextJSON.decode_file(text)},
         {:ok, base} <- HalC2.Flows.Overrides.base(json) do
      {:ok, base}
    else
      {:error, message} when is_binary(message) -> {:error, "#{path}: #{message}"}
      {:json, _} -> {:error, "#{path} is not valid JSON."}
      _ -> {:error, "#{path} is not a file of this plugin."}
    end
  end

  defp list(value) when is_list(value), do: Enum.filter(value, &is_map/1)
  defp list(_), do: []

  defp setting?(%{"key" => key, "type" => type} = field) when is_binary(key) do
    type in @setting_types and (type != "choice" or options?(field["options"]))
  end

  defp setting?(_), do: false

  defp options?(options) when is_list(options),
    do:
      Enum.all?(
        options,
        &match?(
          %{"value" => value, "label" => label} when is_binary(value) and is_binary(label),
          &1
        )
      )

  defp options?(_), do: false

  @doc """
  Whether `value` fits the setting `field` (string keys) declares: its type, and for a
  choice one of its options that is not turned off. A field without a type takes anything.
  """
  def typed?(%{"type" => type}, value) when type in ~w(text longText secret),
    do: is_binary(value)

  def typed?(%{"type" => "boolean"}, value), do: is_boolean(value)
  def typed?(%{"type" => "number"}, value), do: is_number(value)
  def typed?(%{"type" => "list"}, value), do: is_list(value) and Enum.all?(value, &is_binary/1)

  # Structured JSON, never a scalar: a map, or a list such as the
  # `customModels` (slugs and `{slug, name}` objects) providers keep hidden.
  def typed?(%{"type" => "object"}, value), do: is_map(value) or is_list(value)

  def typed?(%{"type" => "choice"} = field, value),
    do: Enum.any?(field["options"] || [], &(&1["value"] == value and &1["disabled"] != true))

  def typed?(_field, _value), do: true

  # The shape `HalC2.Plugins` reads for every plugin.
  defp manifest(json) do
    %{
      id: json["id"],
      name: json["name"],
      version: json["version"],
      api_version: json["apiVersion"],
      description: json["description"],
      settings:
        for field <- list(json["settings"]) do
          %{
            key: field["key"],
            label: field["label"] || field["key"],
            type: field["type"],
            secret: field["type"] == "secret" or field["secret"] == true,
            description: field["description"],
            default: field["default"],
            options: field["options"],
            exec: field["exec"] == true
          }
        end,
      exec_calls:
        if(is_list(json["execCalls"]), do: Enum.filter(json["execCalls"], &is_binary/1), else: []),
      permissions:
        for permission <- list(json["permissions"]) do
          %{
            id: permission["id"],
            label: permission_label(permission["id"]),
            reason: permission["reason"]
          }
        end,
      default_enabled: json["defaultEnabled"] == true,
      migration: migration(json["migration"]),
      package: json
    }
    |> then(fn manifest ->
      case json["provider"] do
        %{} = provider -> Map.put(manifest, :provider, provider_manifest(provider))
        _ -> manifest
      end
    end)
  end

  # A package's provider declaration in the shape a bundled module's manifest
  # holds (`HalC2.Plugins.ProviderAdapter`): capability names HAL-C2 knows
  # become their atoms, the rest are left out rather than made into atoms.
  # A bundled package's stand-in reads its own through this too
  # (`HalC2.Plugins.Bundled.package_manifest/1`).
  @doc false
  def provider_manifest(provider) do
    known =
      Map.new(HalC2.Plugins.ProviderAdapter.capabilities(), &{Atom.to_string(&1), &1})

    %{
      driver: provider["driver"],
      name: provider["name"],
      capabilities:
        Enum.flat_map(provider["capabilities"] || [], fn name ->
          case known[name] do
            nil -> []
            capability -> [capability]
          end
        end),
      default_enabled: provider["defaultEnabled"],
      instance_settings:
        for(field <- list(provider["instanceSettings"])) do
          %{
            key: field["key"],
            label: field["label"] || field["key"],
            type: field["type"],
            secret: field["type"] == "secret" or field["secret"] == true,
            description: field["description"],
            default: field["default"],
            options: field["options"],
            placeholder: field["placeholder"],
            clear_when_empty: field["clearWhenEmpty"],
            hidden: field["hidden"],
            order: field["order"],
            pattern: field["pattern"],
            exec: field["exec"]
          }
        end
    }
  end

  # The migration as `HalC2.Plugins.Migration` reads it, or nil.
  defp migration(%{} = migration) do
    %{
      from_settings_keys:
        if(is_list(migration["fromSettingsKeys"]),
          do: Enum.filter(migration["fromSettingsKeys"], &is_binary/1),
          else: []
        ),
      from_store_meta:
        if(is_list(migration["fromStoreMeta"]),
          do: Enum.filter(migration["fromStoreMeta"], &is_binary/1),
          else: []
        ),
      move_settings:
        if(is_map(migration["moveSettings"]),
          do: Map.filter(migration["moveSettings"], fn {_from, to} -> is_binary(to) end),
          else: %{}
        ),
      grant_permissions:
        if(is_list(migration["grantPermissions"]),
          do: Enum.filter(migration["grantPermissions"], &is_binary/1),
          else: []
        )
    }
  end

  defp migration(_), do: nil
end
