defmodule HalC2.PluginFlowsPropTest do
  @moduledoc """
  The flows plugins ship (`HalC2.Flows.Shipped`) against the packages on disk, across
  restarts of the MC: a package that ships a flow is installed and turned on, the user
  duplicates a plugin's flow, a package is removed while the MC runs or while it is
  down, and the MC stops and starts again (`HalC2.Plugins`, then flows and their boot).

  Whenever the MC runs, the plugins' flows are exactly those of the packages on disk,
  and every copy the user made is still there.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Flows, Plugins}
  alias HalC2.Flows.Rpc

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @plugins ~w(alpha beta)

  property "a plugin's flows go with its package, whether the MC was running or down",
    numtests: HalC2.Prop.numtests(30),
    max_size: 20 do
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

  # The file check of the settings document is driven by nobody: the host is the only writer.
  defp start do
    HalC2.Prop.put_env(:settings_check_ms, nil)
    HalC2.Prop.put_env(:bundled_plugins, [])
    home = HalC2.Prop.scratch_home("plugin-flows")
    Process.put(:copies, [])

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Settings,
      Plugins,
      Flows.Supervisor
    ])

    boot_done()
  end

  # --- the real thing ---------------------------------------------------------------------

  def install(id) do
    write(id)
    {:ok, _} = Plugins.handle("rescan", %{})
    {:ok, _} = Plugins.handle("enable", %{"id" => id, "acceptPermissions" => []})
    observe()
  end

  def duplicate(id) do
    {:ok, %{"flowId" => copy}} =
      Rpc.handle("duplicate", %{"flowId" => flow_id(id), "name" => "Copy of #{id}"})

    Process.put(:copies, [copy | Process.get(:copies)])
    observe()
  end

  def remove(id) do
    File.rm_rf!(dir(id))
    {:ok, _} = Plugins.handle("rescan", %{})
    observe()
  end

  def remove_while_down(id) do
    File.rm_rf!(dir(id))
    :ok
  end

  # Flows go down before the plugins and come up after them, as the MC orders them.
  def stop do
    sup = Process.get({HalC2.Prop, :services})
    :ok = Supervisor.terminate_child(sup, Flows.Supervisor)
    :ok = Supervisor.terminate_child(sup, Plugins)
    :ok
  end

  def start_again do
    sup = Process.get({HalC2.Prop, :services})
    {:ok, _} = Supervisor.restart_child(sup, Plugins)
    {:ok, _} = Supervisor.restart_child(sup, Flows.Supervisor)
    boot_done()
    observe()
  end

  # The flows' boot is a task of `HalC2.Flows.Supervisor`; it is done once it is gone.
  defp boot_done do
    for {:boot, pid, _, _} when is_pid(pid) <- Supervisor.which_children(Flows.Supervisor) do
      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      end
    end

    :ok
  end

  # The plugins whose flows are listed, and the copies the user made that are gone.
  defp observe do
    flows = Flows.list()

    shipped =
      for %{"owner" => %{"type" => "plugin", "pluginId" => id}} <- flows,
          into: MapSet.new(),
          do: id

    ids = MapSet.new(flows, & &1["id"])
    %{shipped: shipped, lost: Enum.reject(Process.get(:copies), &MapSet.member?(ids, &1))}
  end

  defp flow_id(id), do: "plugin:#{id}:actions"

  defp dir(id), do: Path.join([HalC2.Paths.data_dir(), "plugins", id])

  # A package `id` shipping the flow `actions`: one manual trigger.
  defp write(id) do
    File.mkdir_p!(Path.join(dir(id), "flows"))
    File.mkdir_p!(Path.join(dir(id), "mc"))

    File.write!(Path.join([dir(id), "mc", "#{id}.ex"]), """
    defmodule HalC2PluginFlowsProp.#{Macro.camelize(id)} do
      @behaviour HalC2.Plugins.Extension
      def node_types, do: []
    end
    """)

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

  # --- the model --------------------------------------------------------------------------

  def initial_state, do: %{installed: MapSet.new(), up: true}

  def command(%{up: true, installed: installed}) do
    on = MapSet.to_list(installed)

    frequency(
      [
        {4, {:call, __MODULE__, :install, [oneof(@plugins)]}},
        {2, {:call, __MODULE__, :stop, []}}
      ] ++
        if(on == [],
          do: [],
          else: [
            {2, {:call, __MODULE__, :duplicate, [oneof(on)]}},
            {1, {:call, __MODULE__, :remove, [oneof(on)]}}
          ]
        )
    )
  end

  def command(%{up: false}) do
    frequency([
      {2, {:call, __MODULE__, :remove_while_down, [oneof(@plugins)]}},
      {2, {:call, __MODULE__, :start_again, []}}
    ])
  end

  def precondition(%{up: up, installed: installed}, {:call, _, name, args}) do
    case {name, args} do
      {:install, [id]} -> up and id not in installed
      {:duplicate, [id]} -> up and id in installed
      {:remove, [id]} -> up and id in installed
      {:stop, []} -> up
      {:remove_while_down, [_]} -> not up
      {:start_again, []} -> not up
    end
  end

  def next_state(state, _result, {:call, _, name, args}) do
    case {name, args} do
      {:install, [id]} -> update_in(state.installed, &MapSet.put(&1, id))
      {:remove, [id]} -> update_in(state.installed, &MapSet.delete(&1, id))
      {:remove_while_down, [id]} -> update_in(state.installed, &MapSet.delete(&1, id))
      {:stop, []} -> %{state | up: false}
      {:start_again, []} -> %{state | up: true}
      {:duplicate, [_]} -> state
    end
  end

  def postcondition(_state, {:call, _, name, _}, :ok) when name in [:stop, :remove_while_down],
    do: true

  def postcondition(state, {:call, _, _, _} = call, %{shipped: shipped, lost: lost}) do
    %{installed: installed} = next_state(state, nil, call)
    shipped == installed and lost == []
  end

  def postcondition(_state, _call, _result), do: false
end
