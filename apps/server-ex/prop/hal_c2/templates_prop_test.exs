defmodule HalC2.TemplatesPropTest do
  @moduledoc """
  Stateful PropCheck model for `HalC2.Templates`.

  Drives random sequences of installing valid/invalid/traversal/override template
  zips, rescanning, reading active template files (`templates.file`), listing,
  and uninstalling against an in-memory model of bundled + user templates,
  verifying:
    * Bundled templates cannot be uninstalled.
    * User templates override bundled templates if and only if their semver is
      strictly greater; otherwise the bundled template stays active with
      `passedOver`.
    * `templates.file` always serves content from the active version (bundled or
      winning user override) and rejects directory or unknown paths cleanly.
    * Uninstalling a user override restores the bundled template cleanly.
    * Broken or path-traversal zips leave the catalog and templates directory unchanged.
    * `templates.list` always matches the model's expected active entries.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Templates

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @bundled_ids ["bundled-a", "bundled-b"]
  @user_ids ["bundled-a", "custom-x", "custom-y"]
  @versions ["0.5.0", "1.0.0", "1.1.0", "2.0.0"]

  setup do
    saved =
      for key <- [:bundled_templates, :bundled_templates_dir],
          do: {key, Application.fetch_env(:hal_c2, key)}

    on_exit(fn ->
      for {key, val} <- saved do
        case val do
          {:ok, v} -> Application.put_env(:hal_c2, key, v)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)
  end

  property "app template catalog maintains version precedence, install safety, file serving, and uninstall invariants",
    numtests: HalC2.Prop.numtests(60),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            ctx = start_system()

            try do
              {history, state, result} = run_commands(__MODULE__, cmds)

              (result == :ok)
              |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
              |> aggregate(command_names(cmds))
            after
              stop_system(ctx)
            end
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- StateM callbacks ------------------------------------------------------

  def initial_state do
    %{
      bundled: Map.new(@bundled_ids, &{&1, "1.0.0"}),
      user: %{}
    }
  end

  def command(_state) do
    frequency([
      {4, {:call, __MODULE__, :install_valid, [oneof(@user_ids), oneof(@versions)]}},
      {2, {:call, __MODULE__, :install_invalid, [oneof(@user_ids)]}},
      {1, {:call, __MODULE__, :install_traversal, [oneof(@user_ids)]}},
      {3,
       {:call, __MODULE__, :read_file,
        [oneof(@bundled_ids ++ @user_ids), oneof(["files/marker.txt", "files"])]}},
      {3, {:call, __MODULE__, :uninstall, [oneof(@bundled_ids ++ @user_ids)]}},
      {2, {:call, __MODULE__, :rescan, []}},
      {2, {:call, __MODULE__, :list_catalog, []}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _res, {:call, __MODULE__, :install_valid, [id, version]}) do
    %{state | user: Map.put(state.user, id, version)}
  end

  def next_state(state, _res, {:call, __MODULE__, :install_invalid, [_id]}), do: state
  def next_state(state, _res, {:call, __MODULE__, :install_traversal, [_id]}), do: state
  def next_state(state, _res, {:call, __MODULE__, :read_file, [_id, _path]}), do: state

  def next_state(state, _res, {:call, __MODULE__, :uninstall, [id]}) do
    %{state | user: Map.delete(state.user, id)}
  end

  def next_state(state, _res, {:call, __MODULE__, :rescan, []}), do: state
  def next_state(state, _res, {:call, __MODULE__, :list_catalog, []}), do: state

  def postcondition(
        state,
        {:call, __MODULE__, :install_valid, [id, version]},
        {:ok, %{"template" => entry}}
      ) do
    next = %{state | user: Map.put(state.user, id, version)}
    expected = expected_entry(next, id)

    entry["id"] == id and
      entry["source"] == expected.source and
      entry["version"] == expected.version and
      matches_catalog?(next, Templates.list())
  end

  def postcondition(_state, {:call, __MODULE__, :install_valid, _}, _other), do: false

  def postcondition(
        state,
        {:call, __MODULE__, :install_invalid, _},
        {:error, %{"_tag" => "TemplateInstallError"}}
      ) do
    matches_catalog?(state, Templates.list())
  end

  def postcondition(_state, {:call, __MODULE__, :install_invalid, _}, _other), do: false

  def postcondition(
        state,
        {:call, __MODULE__, :install_traversal, _},
        {:error, %{"_tag" => "TemplateInstallError"}}
      ) do
    matches_catalog?(state, Templates.list())
  end

  def postcondition(_state, {:call, __MODULE__, :install_traversal, _}, _other), do: false

  def postcondition(state, {:call, __MODULE__, :read_file, [id, path]}, res) do
    exists? = Map.has_key?(state.bundled, id) or Map.has_key?(state.user, id)

    cond do
      not exists? ->
        match?({:error, %{"_tag" => "TemplateNotFound"}}, res)

      path == "files" ->
        match?({:error, %{"_tag" => "TemplateFileNotFound"}}, res)

      true ->
        exp = expected_entry(state, id)
        expected_body = "#{exp.source}:#{id}:#{exp.version}"

        case res do
          {:ok, %{"contentBase64" => b64}} -> Base.decode64!(b64) == expected_body
          _ -> false
        end
    end
  end

  def postcondition(state, {:call, __MODULE__, :uninstall, [id]}, res) do
    has_user? = Map.has_key?(state.user, id)
    has_bundled? = Map.has_key?(state.bundled, id)
    next = %{state | user: Map.delete(state.user, id)}

    ok_result? =
      cond do
        has_user? ->
          match?({:ok, %{"removed" => true, "restoredBundled" => ^has_bundled?}}, res)

        has_bundled? ->
          match?({:error, %{"_tag" => "TemplateBundled"}}, res)

        true ->
          match?({:error, %{"_tag" => "TemplateNotFound"}}, res)
      end

    ok_result? and matches_catalog?(next, Templates.list())
  end

  def postcondition(state, {:call, __MODULE__, :rescan, []}, {:ok, %{"templates" => list}}) do
    matches_catalog?(state, list)
  end

  def postcondition(state, {:call, __MODULE__, :list_catalog, []}, {:ok, %{"templates" => list}}) do
    matches_catalog?(state, list)
  end

  def postcondition(_state, _call, _res), do: false

  # --- Command executors -----------------------------------------------------

  def install_valid(id, version) do
    manifest = %{
      "schemaVersion" => 1,
      "id" => id,
      "name" => "Template #{id}",
      "version" => version,
      "description" => "Generated template #{id} v#{version}",
      "stack" => %{"summary" => "Elixir + Ash + Ljós"},
      "filesDir" => "files"
    }

    zip =
      make_zip([
        {"#{id}/template.json", JSON.encode!(manifest)},
        {"#{id}/files/marker.txt", "user:#{id}:#{version}"}
      ])

    Templates.handle("install", %{"zipBase64" => Base.encode64(zip)})
  end

  def install_invalid(id) do
    zip = make_zip([{"#{id}/template.json", ~s({"schemaVersion": 99, "id": "#{id}"})}])
    Templates.handle("install", %{"zipBase64" => Base.encode64(zip)})
  end

  def install_traversal(id) do
    manifest = %{
      "schemaVersion" => 1,
      "id" => id,
      "name" => "Traversal #{id}",
      "version" => "9.0.0",
      "description" => "Traversal test",
      "stack" => %{"summary" => "Elixir"}
    }

    zip =
      make_zip([
        {"#{id}/template.json", JSON.encode!(manifest)},
        {"#{id}/files/../../escape.txt", "nope"}
      ])

    Templates.handle("install", %{"zipBase64" => Base.encode64(zip)})
  end

  def read_file(id, path), do: Templates.handle("file", %{"id" => id, "path" => path})
  def uninstall(id), do: Templates.handle("uninstall", %{"id" => id})
  def rescan, do: Templates.handle("rescan", %{})
  def list_catalog, do: Templates.handle("list", %{})

  # --- Model helpers ---------------------------------------------------------

  defp expected_entry(state, id) do
    bundled = Map.get(state.bundled, id)
    user = Map.get(state.user, id)

    case {bundled, user} do
      {b, nil} ->
        %{source: "bundled", version: b, passed_over?: false, replaces?: false}

      {nil, u} ->
        %{source: "user", version: u, passed_over?: false, replaces?: false}

      {b, u} ->
        if HalC2.Templates.Package.newer_version?(u, b) do
          %{source: "user", version: u, passed_over?: false, replaces?: true}
        else
          %{source: "bundled", version: b, passed_over?: true, replaces?: false}
        end
    end
  end

  defp matches_catalog?(state, list) do
    ids = MapSet.union(MapSet.new(Map.keys(state.bundled)), MapSet.new(Map.keys(state.user)))
    by_id = Map.new(list, &{&1["id"], &1})

    MapSet.new(Map.keys(by_id)) == ids and
      Enum.all?(ids, fn id ->
        exp = expected_entry(state, id)
        got = by_id[id]

        got["source"] == exp.source and
          got["version"] == exp.version and
          got["status"] == "ready" and
          is_map(got["passedOver"]) == exp.passed_over? and
          is_binary(got["replacesBundled"]) == exp.replaces?
      end)
  end

  defp start_system do
    home = HalC2.Prop.scratch_home("templates")
    bundled_root = Path.join(home, "bundled")
    File.mkdir_p!(bundled_root)

    for id <- @bundled_ids do
      dir = Path.join(bundled_root, id)
      File.mkdir_p!(Path.join(dir, "files"))

      File.write!(
        Path.join(dir, "template.json"),
        JSON.encode!(%{
          "schemaVersion" => 1,
          "id" => id,
          "name" => "Bundled #{id}",
          "version" => "1.0.0",
          "description" => "Bundled template #{id}",
          "stack" => %{"summary" => "Elixir + Ash + Ljós"},
          "filesDir" => "files"
        })
      )

      File.write!(Path.join([dir, "files", "marker.txt"]), "bundled:#{id}:1.0.0")
    end

    Application.put_env(:hal_c2, :bundled_templates, @bundled_ids)
    Application.put_env(:hal_c2, :bundled_templates_dir, bundled_root)

    HalC2.Prop.start_services([Templates])
    %{home: home}
  end

  defp stop_system(%{home: home}) do
    HalC2.Prop.stop_services()
    File.rm_rf!(home)
  end

  defp make_zip(files) do
    entries = Enum.map(files, fn {name, bin} -> {to_charlist(name), bin} end)
    {:ok, {_name, bytes}} = :zip.create(~c"template.zip", entries, [:memory])
    bytes
  end
end
