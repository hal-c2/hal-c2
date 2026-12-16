defmodule HalC2.PluginFlowsPropTest do
  @moduledoc """
  The flows plugins ship (`HalC2.Flows.Shipped`), against a model of what is installed,
  what is on, and which plugins' flows the MC has made: commands install a package
  shipping a flow, turn it on and off, duplicate its flow, remove it while flows run or
  while the MC is down (the host scans before flows start), and restart the MC. After
  every step the plugins' flows on this MC are exactly the model's, each held
  `pluginOff` while its plugin does not run, and every copy the user made stays.

  A plugin's own page edits the same nodes its flow has (`HalC2.Plugins.Host.edit_flow/3`,
  as the planner's settings edit its actions), so the prompt of a flow's `brief` node is
  set from that page and from the canvas, reset from either, and the plugin is updated
  to a version that ships another prompt. What the page reads (`Host.flow_nodes/2`) and
  what the canvas shows are one node: the user's prompt while they have one, else the
  prompt the installed version ships, and the change recorded only while it is theirs.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Flows, Plugins, StreamState, Streams}
  alias HalC2.Flows.{Rpc, Shipped}
  alias HalC2.Plugins.Host

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @ids ~w(p1 p2)

  property "a plugin's flow is on this MC while the plugin is, and the user's copies stay",
    numtests: HalC2.Prop.numtests(50),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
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
  # flows the user duplicated. version: the version installed of each plugin, whose
  # `brief` prompt is "v<version>". prompt: the prompt the user gave a plugin's `brief`.
  def initial_state,
    do: %{
      disk: MapSet.new(),
      enabled: MapSet.new(),
      made: MapSet.new(),
      copies: 0,
      version: %{},
      prompt: %{}
    }

  def command(state) do
    id = oneof(@ids)

    cond do
      MapSet.size(state.disk) == 0 -> {:call, __MODULE__, :install, [id]}
      MapSet.size(running(state)) == 0 -> some(id)
      # Edits of a running plugin's flow, interleaved with the rest often enough.
      true -> frequency([{1, some(id)}, {1, edit(elements(MapSet.to_list(running(state))))}])
    end
  end

  defp some(id) do
    oneof([
      {:call, __MODULE__, :install, [id]},
      {:call, __MODULE__, :enable, [id]},
      {:call, __MODULE__, :disable, [id]},
      {:call, __MODULE__, :duplicate, [id]},
      {:call, __MODULE__, :remove, [id]},
      {:call, __MODULE__, :remove_while_down, [id]},
      {:call, __MODULE__, :restart, []},
      {:call, __MODULE__, :update, [id]}
    ])
  end

  defp edit(id) do
    oneof([
      {:call, __MODULE__, :page_prompt, [id, elements(~w(x y))]},
      {:call, __MODULE__, :canvas_prompt, [id, elements(~w(x y))]},
      {:call, __MODULE__, :page_reset, [id]},
      {:call, __MODULE__, :node_reset, [id]},
      {:call, __MODULE__, :flow_reset, [id]}
    ])
  end

  @edits [:page_prompt, :canvas_prompt, :page_reset, :node_reset, :flow_reset]

  def precondition(s, {:call, _, :install, [id]}), do: id not in s.disk
  def precondition(s, {:call, _, :duplicate, [id]}), do: id in s.made
  def precondition(s, {:call, _, op, [id | _]}) when op in @edits, do: id in running(s)
  def precondition(_s, {:call, _, :restart, []}), do: true
  def precondition(s, {:call, _, _, [id]}), do: id in s.disk

  def next_state(s, _result, {:call, _, :install, [id]}) do
    s = %{s | disk: MapSet.put(s.disk, id), version: Map.put(s.version, id, 0)}
    if id in s.enabled, do: %{s | made: MapSet.put(s.made, id)}, else: s
  end

  def next_state(s, _result, {:call, _, :enable, [id]}),
    do: %{s | enabled: MapSet.put(s.enabled, id), made: MapSet.put(s.made, id)}

  def next_state(s, _result, {:call, _, :disable, [id]}),
    do: %{s | enabled: MapSet.delete(s.enabled, id)}

  def next_state(s, _result, {:call, _, :duplicate, [_id]}), do: %{s | copies: s.copies + 1}

  def next_state(s, _result, {:call, _, op, [id]}) when op in [:remove, :remove_while_down],
    do: %{
      s
      | disk: MapSet.delete(s.disk, id),
        made: MapSet.delete(s.made, id),
        prompt: Map.delete(s.prompt, id)
    }

  def next_state(s, _result, {:call, _, :restart, []}), do: s

  def next_state(s, _result, {:call, _, :update, [id]}),
    do: %{s | version: Map.update!(s.version, id, &(&1 + 1))}

  def next_state(s, _result, {:call, _, op, [id, prompt]})
      when op in [:page_prompt, :canvas_prompt],
      do: %{s | prompt: Map.put(s.prompt, id, prompt)}

  def next_state(s, _result, {:call, _, op, [id]}) when op in @edits,
    do: %{s | prompt: Map.delete(s.prompt, id)}

  defp running(s), do: s.disk |> MapSet.intersection(s.enabled) |> MapSet.intersection(s.made)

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

    MapSet.new(Map.keys(shipped)) == s.made and copies == s.copies and held_right? and
      Enum.all?(running(s), &one_brief?(s, &1))
  end

  # The page and the canvas show the one node, as the model says it is.
  defp one_brief?(s, id) do
    {:ok, %{"brief" => shown}} = Host.flow_nodes(id, "actions")

    canvas =
      StreamState.get(Streams.state(Flows.stream_id(Shipped.id(id, "actions"))), "flowNode")

    mine = s.prompt[id]

    shown == canvas["brief"] and
      shown["config"]["template"] == (mine || "v#{s.version[id]}") and
      shown["overrides"] == if(mine, do: ["config.template"], else: [])
  end

  # --- commands ---------------------------------------------------------------------

  def install(id) do
    package(id, 0)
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

  # The next version, shipping the prompt "v<version>".
  def update(id) do
    %{"version" => version} = JSON.decode!(File.read!(Path.join(dir(id), "plugin.json")))
    package(id, String.to_integer(version))
    {:ok, _} = Plugins.handle("rescan", %{})
    :ok
  end

  def page_prompt(id, prompt) do
    {:ok, _} =
      Host.edit_flow(id, "actions", [{:update, "brief", %{"config" => %{"template" => prompt}}}])

    :ok
  end

  def canvas_prompt(id, prompt) do
    {:ok, _} =
      Rpc.handle("node.update", %{
        "flowId" => Shipped.id(id, "actions"),
        "nodeId" => "brief",
        "config" => %{"template" => prompt}
      })

    :ok
  end

  def page_reset(id) do
    {:ok, _} = Host.edit_flow(id, "actions", [{:reset, ["brief"]}])
    :ok
  end

  def node_reset(id) do
    {:ok, _} =
      Rpc.handle("node.reset", %{"flowId" => Shipped.id(id, "actions"), "nodeIds" => ["brief"]})

    :ok
  end

  def flow_reset(id) do
    {:ok, _} = Rpc.handle("reset", %{"flowId" => Shipped.id(id, "actions")})
    :ok
  end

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

  # Waits for flows' boot to end: the boot step answers a call only once it has started them.
  defp await_boot do
    children = Supervisor.which_children(Flows.Supervisor)
    {_, start, _, _} = List.keyfind(children, {Flows.Boot, :start}, 0)
    :sys.get_state(start)
  end

  defp dir(id), do: Path.join([HalC2.Paths.data_dir(), "plugins", id])

  # A package with no code shipping one flow, `actions`: a trigger and a template
  # `brief` whose prompt names the version.
  defp package(id, version) do
    File.mkdir_p!(Path.join(dir(id), "flows"))

    graph = %{
      "nodes" => [
        %{
          "id" => "go",
          "type" => "trigger.manual",
          "config" => %{},
          "position" => %{"x" => 0, "y" => 0}
        },
        %{
          "id" => "brief",
          "type" => "text.template",
          "config" => %{"template" => "v#{version}"},
          "position" => %{"x" => 300, "y" => 0}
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
        "version" => "#{version + 1}",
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

defmodule HalC2.PlannerActionsFlowPropTest do
  @moduledoc """
  The planner's actions, which it keeps from its `actions` flow and learns of through
  `HalC2.Plugins.Host.watch_flow/2`, against a model of the labels the user gave them:
  from the canvas, from the planner's settings page, reset from either or with the whole
  flow, while the flow's stream stops (its watch ends with it) and the planner's
  process restarts. After every step the actions the planner holds are the flow's
  nodes, and the Planner page's plan offers them under the model's labels. The canvas
  may also clear an action's prompt: the page then offers it as one that cannot run,
  and the settings page cannot save a label of it until a reset gives it a prompt.

  An older planner's actions, kept in its settings, move into the flow once its nodes
  are there: not on a read of the flow made but not yet written, and without undoing
  the canvas edits made while they move.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Flows, Plugins}
  alias HalC2.Flows.{Rpc, Shipped}
  alias HalC2.Plugins.Host

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @id "planner"
  @server HalC2Plugins.Planner
  @package Path.expand("../../../../plugins/planner", __DIR__)
  @flow Shipped.id(@id, "actions")
  @shipped for node <-
                 JSON.decode!(File.read!(Path.join(@package, "flows/actions.json")))[
                   "nodes"
                 ],
               into: %{},
               do: {node["id"], node["label"]}
  @actions ~w(validate reschedule)

  property "the planner's actions are its flow's nodes after every change to the flow",
    numtests: HalC2.Prop.numtests(10),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  property "old actions move into the flow once its nodes are there, and the canvas's edits made meanwhile stay",
    numtests: HalC2.Prop.numtests(10) do
    old =
      such_that(labels <- map(elements(@actions), elements(~w(Old1 Old2))), when: labels != %{})

    canvas = map(elements(@actions), elements(~w(Mine Theirs)))

    forall {old, canvas, early?} <- {old, canvas, boolean()} do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            try do
              {read_early, held, nodes} = migrate(old, canvas, early?)
              labels = @shipped |> Map.merge(old) |> Map.merge(canvas)
              shown = Map.new(actions(nodes), fn {id, action} -> {id, action["label"]} end)

              (read_early in [nil, {%{}, false}] and held.actions_moved and
                 held.actions == actions(nodes) and shown == labels)
              |> when_fail(
                IO.puts(
                  "early read #{inspect(read_early)}, moved #{held.actions_moved}, labels #{inspect(shown)}, wanted #{inspect(labels)}"
                )
              )
            after
              HalC2.Prop.stop_services()
            end
          end,
          fn -> %{early: early?, canvas: canvas, old: old} end
        )
      end
    end
  end

  # An older planner, enabled with `old` labels in its settings, starts; with `early?`
  # it reads its flow while the flow is made and not yet written. Then flows start and
  # write the flow's nodes while the planner waits; it moves the old labels as the
  # canvas sets `canvas`, each action's label at once. Answers what the early read
  # held, then what the planner holds and the flow's nodes once every change reached it.
  defp migrate(old, canvas, early?) do
    HalC2.Prop.put_env(:settings_check_ms, nil)
    HalC2.Prop.put_env(:bundled_plugins, [])
    HalC2.Prop.put_env(:bundled_packages, [])
    home = HalC2.Prop.scratch_home("planner-actions-move")

    sup =
      HalC2.Prop.start_services([
        {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
        HalC2.Streams,
        HalC2.Settings
      ])

    File.mkdir_p!(Path.join(HalC2.Paths.data_dir(), "plugins"))
    File.cp_r!(@package, Path.join([HalC2.Paths.data_dir(), "plugins", @id]))
    permissions = JSON.decode!(File.read!(Path.join(@package, "plugin.json")))["permissions"]

    config = %{
      "enabled" => true,
      "granted" => Enum.map(permissions, & &1["id"]),
      "settings" => %{"actions" => Map.new(old, fn {id, label} -> {id, %{"label" => label}} end)}
    }

    {settings, version} = HalC2.Settings.get()
    plugins = Map.put(settings["plugins"] || %{}, @id, config)
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "plugins", plugins), version, :host)
    {:ok, _} = Supervisor.start_child(sup, Plugins)
    :sys.get_state(Plugins)
    :sys.get_state(@server)
    read_early = if early?, do: read_unwritten()
    :ok = :sys.suspend(@server)
    {:ok, _} = Supervisor.start_child(sup, Flows.Supervisor)

    {_, boot, _, _} =
      List.keyfind(Supervisor.which_children(Flows.Supervisor), {Flows.Boot, :start}, 0)

    :sys.get_state(boot)

    edits =
      for {action, label} <- canvas do
        Task.async(fn ->
          Rpc.handle("node.update", %{"flowId" => @flow, "nodeId" => action, "label" => label})
        end)
      end

    :ok = :sys.resume(@server)
    Enum.each(edits, &({:ok, _} = Task.await(&1)))

    # The planner's own write reaches it after the read it made.
    :sys.get_state(@server)
    held = :sys.get_state(@server)
    {:ok, nodes} = Host.flow_nodes(@id, "actions")
    {read_early, held, nodes}
  end

  # The flow's row as `Shipped` makes it before writing its nodes, and the planner's
  # read of it then: the actions it holds and whether it counts the old ones moved.
  defp read_unwritten do
    at = HalC2.Orchestration.Entities.now()

    row = %{
      "id" => @flow,
      "name" => "Actions",
      "enabled" => false,
      "concurrency" => 1,
      "owner" => %{
        "type" => "plugin",
        "pluginId" => @id,
        "flowId" => "actions",
        "revision" => nil
      },
      "held" => nil,
      "createdAt" => at,
      "updatedAt" => at
    }

    HalC2.Streams.transact(Flows.index(), :flow, fn _ ->
      {[{"flow", @flow, HalC2.Patch.diff(nil, row)}], :ok}
    end)

    send(@server, {:hal_c2_stream, Flows.stream_id(@flow), {:changed, 0}})
    held = :sys.get_state(@server)
    {held.actions, held.actions_moved}
  end

  # The real planner, installed and turned on, its flow made.
  defp start do
    HalC2.Prop.put_env(:settings_check_ms, nil)
    HalC2.Prop.put_env(:bundled_plugins, [])
    HalC2.Prop.put_env(:bundled_packages, [])
    home = HalC2.Prop.scratch_home("planner-actions-flow")

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Settings,
      Plugins,
      Flows.Supervisor
    ])

    File.mkdir_p!(Path.join(HalC2.Paths.data_dir(), "plugins"))
    File.cp_r!(@package, Path.join([HalC2.Paths.data_dir(), "plugins", @id]))
    {:ok, _} = Plugins.handle("rescan", %{})
    {:ok, %{"plugins" => plugins}} = Plugins.handle("list", %{})
    permissions = Enum.find(plugins, &(&1["id"] == @id))["permissions"] |> Enum.map(& &1["id"])
    {:ok, _} = Plugins.handle("enable", %{"id" => @id, "acceptPermissions" => permissions})
    :sys.get_state(@server)
  end

  # --- model ------------------------------------------------------------------------

  # labels: the label the user gave each action. cleared: the actions the canvas left
  # without a prompt. restarts: the planner's restarts, kept under the host's limit on
  # crashes.
  def initial_state, do: %{labels: %{}, cleared: MapSet.new(), restarts: 0}

  def command(_state) do
    action = elements(@actions)
    label = elements(~w(Mine Theirs))

    frequency([
      {3, {:call, __MODULE__, :canvas_label, [action, label]}},
      {3, {:call, __MODULE__, :page_label, [action, label]}},
      {2, {:call, __MODULE__, :node_reset, [action]}},
      {2, {:call, __MODULE__, :page_reset, [action]}},
      {2, {:call, __MODULE__, :canvas_clear_prompt, [action]}},
      {1, {:call, __MODULE__, :flow_reset, []}},
      {2, {:call, __MODULE__, :stream_stop, []}},
      {1, {:call, __MODULE__, :planner_restart, []}}
    ])
  end

  def precondition(s, {:call, _, :planner_restart, []}), do: s.restarts < 2
  def precondition(_s, _call), do: true

  # The settings page saves no label of an action without a prompt.
  def next_state(s, _result, {:call, _, :page_label, [action, label]}) do
    if action in s.cleared, do: s, else: %{s | labels: Map.put(s.labels, action, label)}
  end

  def next_state(s, _result, {:call, _, :canvas_label, [action, label]}),
    do: %{s | labels: Map.put(s.labels, action, label)}

  def next_state(s, _result, {:call, _, op, [action]}) when op in [:node_reset, :page_reset],
    do: %{s | labels: Map.delete(s.labels, action), cleared: MapSet.delete(s.cleared, action)}

  def next_state(s, _result, {:call, _, :canvas_clear_prompt, [action]}),
    do: %{s | cleared: MapSet.put(s.cleared, action)}

  def next_state(s, _result, {:call, _, :flow_reset, []}),
    do: %{s | labels: %{}, cleared: MapSet.new()}

  def next_state(s, _result, {:call, _, :planner_restart, []}),
    do: %{s | restarts: s.restarts + 1}

  def next_state(s, _result, _call), do: s

  # The planner has handled every change sent it before this call: a commit's change
  # reaches its watchers before the commit answers.
  def postcondition(s, call, result) do
    refused? =
      case call do
        {:call, _, :page_label, [action, _]} -> action in s.cleared
        _ -> false
      end

    s = next_state(s, result, call)
    held = :sys.get_state(@server)
    {:ok, nodes} = Host.flow_nodes(@id, "actions")
    labels = Map.merge(@shipped, s.labels)
    published = held.published["plan"]["actions"]
    offered = for action <- published, into: %{}, do: {action["id"], action["label"]}
    unready = for action <- published, action["problem"], into: MapSet.new(), do: action["id"]

    held.actions == actions(nodes) and
      Map.new(held.actions, fn {id, action} -> {id, action["label"]} end) == labels and
      offered == labels and unready == s.cleared and
      match?({:error, _}, result) == refused?
  end

  # The actions the flow's nodes are, as the planner's settings page reads them.
  defp actions(nodes) do
    for {id, %{"type" => "planner.action"} = node} <- nodes, into: %{} do
      {id,
       Map.merge(node["config"] || %{}, %{
         "label" => node["label"] || id,
         "builtin" => node["origin"] == "plugin",
         "overrides" => node["overrides"] || []
       })}
    end
  end

  # --- commands ---------------------------------------------------------------------

  def canvas_label(action, label) do
    {:ok, _} =
      Rpc.handle("node.update", %{"flowId" => @flow, "nodeId" => action, "label" => label})

    :ok
  end

  # Answers the save's refusal rather than raising on it.
  def page_label(action, label) do
    input = %{"actions" => %{action => %{"label" => label}}}

    case Plugins.handle("call", %{"id" => @id, "method" => "saveActions", "input" => input}, []) do
      {:ok, _} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  # The canvas, which checks nothing of a node, leaves `action` without a prompt.
  def canvas_clear_prompt(action) do
    {:ok, _} =
      Rpc.handle("node.update", %{
        "flowId" => @flow,
        "nodeId" => action,
        "config" => %{"prompt" => ""}
      })

    :ok
  end

  def node_reset(action) do
    {:ok, _} = Rpc.handle("node.reset", %{"flowId" => @flow, "nodeIds" => [action]})
    :ok
  end

  def page_reset(action), do: save(%{"reset" => [action]})

  def flow_reset do
    {:ok, _} = Rpc.handle("reset", %{"flowId" => @flow})
    :ok
  end

  # The flow's stream stops, as an idle one does, and the planner's watch with it.
  def stream_stop, do: HalC2.Streams.stop(Flows.stream_id(@flow))

  # The planner's process ends and its supervisor starts it again, as after a crash.
  def planner_restart do
    pid = Process.whereis(@server)
    {:dictionary, dictionary} = Process.info(pid, :dictionary)
    [sup | _] = dictionary[:"$ancestors"]
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    end

    :sys.get_state(sup)
    :ok
  end

  defp save(input) do
    {:ok, _} =
      Plugins.handle("call", %{"id" => @id, "method" => "saveActions", "input" => input}, [])

    :ok
  end
end
