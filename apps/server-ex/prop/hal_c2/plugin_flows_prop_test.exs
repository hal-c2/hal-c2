defmodule HalC2.PluginFlowsPropTest do
  @moduledoc """
  The flows plugins ship (`HalC2.Flows.Shipped`), against a model of what is installed,
  what is on, and which plugins' flows the MC has made: commands install a package
  shipping a flow, turn it on and off, duplicate its flow, remove it while flows run or
  while the MC is down (the host scans before flows start), and restart the MC. After
  every step the plugins' flows on this MC are exactly the model's, each held
  `pluginOff` while its plugin does not run, and every copy the user made stays.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Flows, Plugins}
  alias HalC2.Flows.{Rpc, Shipped}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @ids ~w(p1 p2)

  property "a plugin's flow is on this MC while the plugin is, and the user's copies stay",
    numtests: HalC2.Prop.numtests(50),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        start()
        {history, state, result} = run_commands(__MODULE__, cmds)
        HalC2.Prop.stop_services()

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      end
    end
  end

  defp start do
    HalC2.Prop.put_env(:settings_check_ms, nil)
    HalC2.Prop.put_env(:bundled_plugins, [])
    HalC2.Prop.put_env(:bundled_packages, [])
    home = HalC2.Prop.scratch_home("plugin-flows")

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Settings,
      Plugins,
      Flows.Supervisor
    ])

    await_boot()
  end

  # --- model ------------------------------------------------------------------------

  # disk: the plugins installed. enabled: those the user turned on, which the settings
  # keep through a removal. made: the plugins whose flow is on this MC. copies: the
  # flows the user duplicated.
  def initial_state,
    do: %{disk: MapSet.new(), enabled: MapSet.new(), made: MapSet.new(), copies: 0}

  def command(state) do
    id = oneof(@ids)

    if MapSet.size(state.disk) == 0,
      do: {:call, __MODULE__, :install, [id]},
      else: some(id)
  end

  defp some(id) do
    oneof([
      {:call, __MODULE__, :install, [id]},
      {:call, __MODULE__, :enable, [id]},
      {:call, __MODULE__, :disable, [id]},
      {:call, __MODULE__, :duplicate, [id]},
      {:call, __MODULE__, :remove, [id]},
      {:call, __MODULE__, :remove_while_down, [id]},
      {:call, __MODULE__, :restart, []}
    ])
  end

  def precondition(s, {:call, _, :install, [id]}), do: id not in s.disk
  def precondition(s, {:call, _, :duplicate, [id]}), do: id in s.made
  def precondition(_s, {:call, _, :restart, []}), do: true
  def precondition(s, {:call, _, _, [id]}), do: id in s.disk

  def next_state(s, _result, {:call, _, :install, [id]}) do
    s = %{s | disk: MapSet.put(s.disk, id)}
    if id in s.enabled, do: %{s | made: MapSet.put(s.made, id)}, else: s
  end

  def next_state(s, _result, {:call, _, :enable, [id]}),
    do: %{s | enabled: MapSet.put(s.enabled, id), made: MapSet.put(s.made, id)}

  def next_state(s, _result, {:call, _, :disable, [id]}),
    do: %{s | enabled: MapSet.delete(s.enabled, id)}

  def next_state(s, _result, {:call, _, :duplicate, [_id]}), do: %{s | copies: s.copies + 1}

  def next_state(s, _result, {:call, _, op, [id]}) when op in [:remove, :remove_while_down],
    do: %{s | disk: MapSet.delete(s.disk, id), made: MapSet.delete(s.made, id)}

  def next_state(s, _result, {:call, _, :restart, []}), do: s

  def postcondition(s, call, result) do
    s = next_state(s, result, call)
    flows = Flows.list()

    shipped =
      for %{"owner" => %{"type" => "plugin", "pluginId" => p}} = flow <- flows,
          into: %{},
          do: {p, flow}

    copies = Enum.count(flows, &(&1["owner"]["type"] != "plugin"))
    running = MapSet.intersection(s.disk, s.enabled)

    held_right? =
      Enum.all?(shipped, fn {p, flow} ->
        flow["id"] == Shipped.id(p, "actions") and
          match?(%{"code" => "pluginOff"}, flow["held"]) == p not in running
      end)

    MapSet.new(Map.keys(shipped)) == s.made and copies == s.copies and held_right?
  end

  # --- commands ---------------------------------------------------------------------

  def install(id) do
    package(id)
    {:ok, _} = Plugins.handle("rescan", %{})
    :ok
  end

  def enable(id) do
    {:ok, _} = Plugins.handle("enable", %{"id" => id, "acceptPermissions" => []})
    :ok
  end

  def disable(id) do
    {:ok, _} = Plugins.handle("disable", %{"id" => id})
    :ok
  end

  def duplicate(id) do
    {:ok, _} = Rpc.handle("duplicate", %{"flowId" => Shipped.id(id, "actions"), "name" => "Mine"})
    :ok
  end

  def remove(id) do
    File.rm_rf!(dir(id))
    {:ok, _} = Plugins.handle("rescan", %{})
    :ok
  end

  # The host scans with flows stopped, then flows start.
  def remove_while_down(id), do: down(fn -> File.rm_rf!(dir(id)) end)

  def restart, do: down(fn -> :ok end)

  defp down(between) do
    sup = Process.get({HalC2.Prop, :services})
    :ok = Supervisor.terminate_child(sup, Flows.Supervisor)
    :ok = Supervisor.terminate_child(sup, Plugins)
    between.()
    {:ok, _} = Supervisor.restart_child(sup, Plugins)
    _ = :sys.get_state(Plugins)
    {:ok, _} = Supervisor.restart_child(sup, Flows.Supervisor)
    await_boot()
  end

  # Waits for flows' boot to end; a temporary child that ended is no longer listed.
  defp await_boot do
    case List.keyfind(Supervisor.which_children(Flows.Supervisor), :boot, 0) do
      {:boot, boot, _, _} when is_pid(boot) ->
        ref = Process.monitor(boot)
        assert_receive {:DOWN, ^ref, :process, ^boot, _}, 60_000

      _ ->
        :ok
    end
  end

  defp dir(id), do: Path.join([HalC2.Paths.data_dir(), "plugins", id])

  # A package with no code shipping one flow, `actions`.
  defp package(id) do
    File.mkdir_p!(Path.join(dir(id), "flows"))

    graph = %{
      "nodes" => [
        %{
          "id" => "go",
          "type" => "trigger.manual",
          "config" => %{},
          "position" => %{"x" => 0, "y" => 0}
        }
      ],
      "edges" => []
    }

    File.write!(Path.join([dir(id), "flows", "actions.json"]), JSON.encode!(graph))

    File.write!(
      Path.join(dir(id), "plugin.json"),
      JSON.encode!(%{
        "id" => id,
        "name" => id,
        "version" => "1",
        "description" => "Ships a flow.",
        "apiVersion" => 1,
        "permissions" => [],
        "contributes" => %{
          "flows" => [%{"id" => "actions", "name" => "Actions", "path" => "flows/actions.json"}]
        }
      })
    )
  end
end
