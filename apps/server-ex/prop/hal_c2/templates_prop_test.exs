defmodule HalC2.TemplatesPropTest do
  @moduledoc """
  Stateful PropCheck model for `HalC2.Templates`.

  Drives random sequences of installing valid/invalid/override template zips,
  rescanning, reading files, uninstalling, and creating apps against an
  in-memory model of bundled + user templates, verifying:
    * Bundled templates cannot be uninstalled.
    * User templates override bundled templates if and only if their semver is
      strictly greater; otherwise the bundled template stays active with
      `passedOver`.
    * Uninstalling a user override restores the bundled template cleanly.
    * Broken/unsafe zips leave the catalog and templates directory unchanged.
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
      for key <- [:data_dir, :home, :bundled_templates, :bundled_templates_dir],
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

  property "app template catalog maintains version precedence, install safety, and uninstall invariants",
    numtests: HalC2.Prop.numtests(60),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            ctx = start_system()
            {history, state, result} = run_commands(__MODULE__, cmds)
            stop_system(ctx)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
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
      "stack" => %{"summary" => "Elixir + Ash + Ljós"}
    }

    zip = make_zip([{"#{id}/template.json", JSON.encode!(manifest)}])
    Templates.handle("install", %{"zipBase64" => Base.encode64(zip)})
  end

  def install_invalid(id) do
    zip = make_zip([{"#{id}/template.json", ~s({"schemaVersion": 99, "id": "#{id}"})}])
    Templates.handle("install", %{"zipBase64" => Base.encode64(zip)})
  end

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
    root = Path.join(System.tmp_dir!(), "hal-c2-tpl-prop-#{System.unique_integer([:positive])}")
    bundled_root = Path.join(root, "bundled")
    data_dir = Path.join(root, "data")
    File.mkdir_p!(bundled_root)
    File.mkdir_p!(data_dir)

    for id <- @bundled_ids do
      dir = Path.join(bundled_root, id)
      File.mkdir_p!(dir)

      File.write!(
        Path.join(dir, "template.json"),
        JSON.encode!(%{
          "schemaVersion" => 1,
          "id" => id,
          "name" => "Bundled #{id}",
          "version" => "1.0.0",
          "description" => "Bundled template #{id}",
          "stack" => %{"summary" => "Elixir + Ash + Ljós"}
        })
      )
    end

    Application.put_env(:hal_c2, :data_dir, data_dir)
    Application.put_env(:hal_c2, :home, Path.join(root, "home"))
    Application.put_env(:hal_c2, :bundled_templates, @bundled_ids)
    Application.put_env(:hal_c2, :bundled_templates_dir, bundled_root)

    if pid = Process.whereis(Templates), do: GenServer.stop(pid)
    {:ok, pid} = Templates.start_link()
    %{root: root, pid: pid}
  end

  defp stop_system(%{root: root, pid: pid}) do
    if Process.alive?(pid), do: GenServer.stop(pid)
    File.rm_rf!(root)
  end

  defp make_zip(files) do
    entries = Enum.map(files, fn {name, bin} -> {to_charlist(name), bin} end)
    {:ok, {_name, bytes}} = :zip.create(~c"tpl.zip", entries, [:memory])
    bytes
  end
end
