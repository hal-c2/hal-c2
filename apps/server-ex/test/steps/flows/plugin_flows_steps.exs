defmodule HalC2.Steps.Flows.PluginFlows do
  @moduledoc """
  Steps for `features/flows/plugin-flows.feature`: plugin packages that declare flow
  node types (`contributes.nodeTypes`) and ship flows (`contributes.flows`), written
  into the MC's plugins directory. A scenario builds the package up in
  `context.flow_packages` and each step that changes it writes it again.

  The flow `"actions"` a plugin ships by default is a manual trigger `go` feeding a
  template `brief` feeding an agent run `ask` (prompt "Answer in full.", model "m1").
  A plugin's flow is named in `context.flows` by its id, `plugin:<plugin>:<flow>`, and
  the user's edits go over the socket as `flow.*` RPCs, like the user's own flows.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.{Flows, StreamState, Streams}
  alias HalC2.Flows.Shipped
  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @prompt "Answer in full."
  @ended ~w(completed failed cancelled)

  # --- packages ------------------------------------------------------------------------

  defp package(context, id), do: get_in(context, [:flow_packages, id]) || blank(id)

  defp blank(id),
    do: %{id: id, permissions: [], declared: [], code: [], flows: [], files: %{}, settings: []}

  defp put(context, %{id: id} = package) do
    context
    |> Map.update(:flow_packages, %{id => package}, &Map.put(&1, id, package))
    |> write(package)
  end

  defp write(context, package) do
    dir = Path.join([context.mc.home, "plugins", package.id])
    File.rm_rf!(dir)
    File.mkdir_p!(Path.join(dir, "mc"))

    manifest = %{
      "id" => package.id,
      "name" => package.id,
      "version" => "1",
      "description" => "Ships flow node types.",
      "apiVersion" => 1,
      "permissions" => for(p <- package.permissions, do: %{"id" => p, "reason" => "The test."}),
      "settings" => package.settings,
      "contributes" => %{
        "nodeTypes" =>
          for(
            {type, permissions} <- package.declared,
            do: %{
              "type" => type,
              "label" => String.capitalize(type),
              "permissions" => permissions
            }
          ),
        "flows" =>
          for(
            {id, path} <- package.flows,
            do: %{"id" => id, "name" => String.capitalize(id), "path" => path}
          )
      }
    }

    File.write!(Path.join(dir, "plugin.json"), JSON.encode!(manifest))
    File.write!(Path.join([dir, "mc", "#{package.id}.ex"]), source(package))

    for {path, text} <- package.files do
      File.mkdir_p!(Path.dirname(Path.join(dir, path)))
      File.write!(Path.join(dir, path), text)
    end

    Fixtures.rescan(Fixtures.ensure(context))
  end

  # One `HalC2.Flows.NodeType` module per type its code offers, and the extension
  # listing them. Ids and types may hold `-` and `.`, so modules go by their hex.
  defp source(package) do
    base = "HalC2FlowPluginFixture.#{alias_of(package.id)}"

    types =
      for {type, permissions} <- package.code do
        """
        defmodule #{base}.#{alias_of(type)} do
          def spec, do: %{"type" => #{inspect(type)}, "label" => #{inspect(type)}, "permissions" => #{inspect(permissions)}}
          def run(inputs, _config, _ctx), do: {:ok, inputs}
        end
        """
      end

    modules =
      Enum.map_join(package.code, ", ", fn {type, _} -> "#{base}.#{alias_of(type)}" end)

    Enum.join(types) <>
      """
      defmodule #{base} do
        @behaviour HalC2.Plugins.Extension
        def node_types, do: [#{modules}]
      end
      """
  end

  defp alias_of(name), do: "X" <> Base.encode16(name)

  defp declare(context, id, type, permissions) do
    package = package(context, id)

    put(context, %{
      package
      | permissions: Enum.uniq(package.permissions ++ permissions),
        declared: package.declared ++ [{type, permissions}],
        code: package.code ++ [{type, permissions}]
    })
  end

  # Public, with `ship/4` and `update_plugin/3`, for the capabilities steps' plugin flows.
  def enable(context, id, accepted) do
    {_, context} =
      World.call!(context, "plugins.enable", %{"id" => id, "acceptPermissions" => accepted})

    assert %{"status" => "running"} = Fixtures.entry(id)
    context
  end

  # --- node types ----------------------------------------------------------------------

  step "a plugin {string} whose package declares the node type {string}",
       %{args: [id, type]} = context do
    declare(context, id, type, [])
  end

  step "a plugin {string} whose package declares the node type {string} needing {string}",
       %{args: [id, type, permission]} = context do
    declare(context, id, type, [permission])
  end

  step "a plugin {string} whose code offers the node type {string} without declaring it",
       %{args: [id, type]} = context do
    package = package(context, id)
    put(context, %{package | code: package.code ++ [{type, []}]})
  end

  step "its code says the node type {string} needs {string} and {string}",
       %{args: [type, a, b]} = context do
    [id] = Map.keys(context.flow_packages)
    package = package(context, id)
    code = Enum.map(package.code, fn {t, p} -> if t == type, do: {t, [a, b]}, else: {t, p} end)
    put(context, %{package | code: code})
  end

  step "the package asks for no {string} permission", %{args: [permission]} = context do
    [id] = Map.keys(context.flow_packages)
    package = package(context, id)
    put(context, %{package | permissions: package.permissions -- [permission]})
  end

  step "the plugin {string} offering the node type {string} is running",
       %{args: [id, type]} = context do
    context |> declare(id, type, []) |> enable(id, [])
  end

  step "the user enables the plugin {string}", %{args: [id]} = context do
    enable(context, id, package(context, id).permissions)
  end

  step "the user enables the plugin {string} accepting {string}",
       %{args: [id, permission]} = context do
    enable(context, id, [permission])
  end

  step "the user disables the plugin {string}", %{args: [id]} = context do
    {_, context} = World.call!(context, "plugins.disable", %{"id" => id})
    context
  end

  step "the MC looks for plugins", context do
    Fixtures.rescan(Fixtures.ensure(context))
  end

  step "the node type {string} is offered by the plugin {string}",
       %{args: [type, id]} = context do
    assert %{plugin_id: ^id, spec: %{"type" => ^type, "pluginId" => ^id}} =
             HalC2.Plugins.node_type(type)

    assert type in Enum.map(HalC2.Plugins.node_types(), & &1.spec["type"])
    context
  end

  step "no node type {string} is offered", %{args: [type]} = context do
    assert HalC2.Plugins.node_type(type) == nil
    refute type in Enum.map(HalC2.Plugins.node_types(), & &1.spec["type"])
    context
  end

  step "the node type {string} needs only {string}", %{args: [type, permission]} = context do
    assert %{spec: %{"permissions" => [^permission]}} = HalC2.Plugins.node_type(type)
    context
  end

  # --- shipped flows -------------------------------------------------------------------

  step "a plugin {string} whose package ships the flow {string} and the node type {string}",
       %{args: [id, flow, type]} = context do
    package = package(context, id)
    path = "flows/#{flow}.json"
    file = JSON.encode!(%{"nodes" => [%{"id" => "one", "type" => "#{id}.#{type}"}]})

    put(context, %{
      package
      | declared: package.declared ++ [{type, []}],
        code: package.code ++ [{type, []}],
        flows: package.flows ++ [{flow, path}],
        files: Map.put(package.files, path, file)
    })
  end

  step "the user lists the MC's plugins", context do
    {%{"plugins" => plugins}, context} = World.call!(context, "plugins.list", %{})
    Map.put(context, :listed_plugins, plugins)
  end

  step "the plugin {string} lists the flow {string} and the node type {string}",
       %{args: [id, flow, type]} = context do
    plugin = Enum.find(context.listed_plugins, &(&1["id"] == id))
    assert %{"flows" => flows, "nodeTypes" => types} = plugin["contributes"]
    assert flow in Enum.map(flows, & &1["name"])
    assert type in Enum.map(types, & &1["label"])
    context
  end

  step "a plugin {string} whose package ships the flow {string} from a file that is not there",
       %{args: [id, flow]} = context do
    package = package(context, id)
    put(context, %{package | flows: package.flows ++ [{flow, "flows/#{flow}.json"}]})
  end

  step "the plugin {string} is listed as not loading, naming the flow {string}",
       %{args: [id, flow]} = context do
    assert %{"status" => "error", "error" => error} = Fixtures.entry(id)
    assert error =~ ~s(the flow "#{flow}")
    context
  end

  step "the plugin {string} is listed as not loading, naming {string}",
       %{args: [id, fragment]} = context do
    assert %{"status" => "error", "error" => error} = Fixtures.entry(id)
    assert error =~ fragment
    context
  end

  step "a plugin {string} whose package ships the flow {string} with edges that make a loop",
       %{args: [id, flow]} = context do
    template = fn id -> %{"id" => id, "type" => "text.template", "config" => %{}} end

    ship(context, id, flow, %{
      "nodes" => [template.("a"), template.("b")],
      "edges" => [edge("a", "text", "b", "variables"), edge("b", "text", "a", "variables")]
    })
  end

  step "the plugin {string} is listed as not loading, naming the flow {string} and its file",
       %{args: [id, flow]} = context do
    assert %{"status" => "error", "error" => error} = Fixtures.entry(id)
    assert error =~ ~s(the flow "#{flow}", but flows/#{flow}.json: Its edges make a loop)
    context
  end

  # --- a plugin's flows, listed and held -----------------------------------------------

  step "a plugin {string} whose package ships the flow {string}", %{args: [id, flow]} = context do
    ship(context, id, flow, actions())
  end

  step "a plugin {string} whose package ships the flow {string} with a wire from an event to a text",
       %{args: [id, flow]} = context do
    ship(context, id, flow, %{
      "nodes" => [vertex("go", "trigger.manual"), ask()],
      "edges" => [edge("go", "event", "ask", "prompt")]
    })
  end

  step "the plugin {string} with its flow {string}", %{args: [id, flow]} = context do
    shipped(context, id, flow)
  end

  step "the plugin {string} with its flow {string} turned on", %{args: [id, flow]} = context do
    context = shipped(context, id, flow)

    {_, context} =
      World.call!(context, "flow.setEnabled", %{"flowId" => context.flow, "enabled" => true})

    context
  end

  step "the flow {string} held because the plugin {string} is off",
       %{args: [name, id]} = context do
    "plugin:" <> rest = name
    [^id, flow] = String.split(rest, ":")
    context = shipped(context, id, flow)
    {_, context} = World.call!(context, "plugins.disable", %{"id" => id})
    assert %{"code" => "pluginOff"} = Flows.get(name)["held"]
    context
  end

  step "the flow {string} is listed, owned by the plugin {string}",
       %{args: [name, plugin]} = context do
    assert %{"owner" => %{"type" => "plugin", "pluginId" => ^plugin}} =
             Enum.find(Flows.list(), &(&1["id"] == name))

    context |> put_in([:flows, name], name) |> Map.put(:flow, name)
  end

  step "every node and edge of it came from the plugin", context do
    graph = graph(context)
    assert Map.keys(graph.nodes) == ~w(ask brief go)
    assert map_size(graph.edges) == 2

    for {_, e} <- Map.merge(graph.nodes, graph.edges),
        do: assert(%{"origin" => "plugin", "hidden" => false} = e)

    context
  end

  step "the flow {string} is held because the plugin is off", %{args: [name]} = context do
    assert %{"code" => "pluginOff"} = Flows.get(fid(context, name))["held"]
    context
  end

  step "the flow {string} does not run when its trigger fires", %{args: [name]} = context do
    assert {{:error, _, %{"_tag" => "FlowHeld"}}, context} =
             World.call(context, "flow.runNow", %{"flowId" => fid(context, name)})

    context
  end

  step "the flow {string} is not held", %{args: [name]} = context do
    assert Flows.get(fid(context, name))["held"] == nil
    context
  end

  step "the user's flow {string} with a node of type {string}",
       %{args: [name, "typer." <> type]} = context do
    context = context |> ready() |> declare("typer", type, []) |> enable("typer", [])
    context = user_flow(context, name)
    add(context, "typed", "typer." <> type)
  end

  step "the flow {string} is held because the node type {string} is missing",
       %{args: [name, type]} = context do
    assert %{"code" => "nodeTypeMissing", "reason" => reason} =
             Flows.get(fid(context, name))["held"]

    assert reason =~ type
    context
  end

  step "the flow {string} is held because a wire does not fit", %{args: [name]} = context do
    context = context |> put_in([:flows, name], name) |> Map.put(:flow, name)

    assert %{"code" => "overrideConflict", "reason" => reason} =
             Flows.get(fid(context, name))["held"]

    assert reason =~ "types do not fit"
    Map.put(context, :reason, reason)
  end

  step "the reason names the plugin's wire", context do
    assert context.reason =~ "The plugin's wire from the trigger.manual node go"
    context
  end

  step "the user duplicated the flow {string} as {string}", %{args: [name, copy]} = context do
    duplicate(context, name, copy)
  end

  step "the user duplicates the flow {string} as {string}", %{args: [name, copy]} = context do
    duplicate(context, name, copy)
  end

  step "the user removes the plugin {string}", %{args: [id]} = context do
    File.rm_rf!(Path.join([context.mc.home, "plugins", id]))
    context = Map.update!(context, :flow_packages, &Map.delete(&1, id))
    Fixtures.rescan(context)
  end

  # The plugins and flows stop, the package goes, and they start again in the order the
  # application starts them: the host scans before flows start, and flows' boot prunes.
  step "the plugin {string} is removed while the MC is down", %{args: [id]} = context do
    :ok = ExUnit.Callbacks.stop_supervised(HalC2.Flows.Supervisor)
    :ok = ExUnit.Callbacks.stop_supervised(HalC2.Plugins)
    File.rm_rf!(Path.join([context.mc.home, "plugins", id]))
    ExUnit.Callbacks.start_supervised!(HalC2.Plugins)
    :sys.get_state(HalC2.Plugins)
    flows = ExUnit.Callbacks.start_supervised!(HalC2.Flows.Supervisor)

    # The boot step answers a call only once it has started the flows.
    {_, start, _, _} = List.keyfind(Supervisor.which_children(flows), {Flows.Boot, :start}, 0)
    :sys.get_state(start)

    Map.update!(context, :flow_packages, &Map.delete(&1, id))
  end

  # --- the user's changes --------------------------------------------------------------

  step "the user sets the prompt of the node {string} in the flow {string} to {string}",
       %{args: [node, name, prompt]} = context do
    update(context, name, node, %{"config" => %{"prompt" => prompt}})
  end

  step "the user set the prompt of the node {string} in the flow {string} to {string}",
       %{args: [node, name, prompt]} = context do
    update(context, name, node, %{"config" => %{"prompt" => prompt}})
  end

  step "the user renames the node {string} in the flow {string} to {string}",
       %{args: [node, name, label]} = context do
    update(context, name, node, %{"label" => label})
  end

  step "the user moves the node {string} in the flow {string}",
       %{args: [node, name]} = context do
    move = %{"nodeId" => node, "position" => %{"x" => 900, "y" => 500}}

    {_, context} =
      World.call!(context, "flow.node.move", %{"flowId" => fid(context, name), "moves" => [move]})

    context
  end

  step "the user removes the node {string} from the flow {string}",
       %{args: [node, name]} = context do
    remove(context, name, node)
  end

  step "the user removed the node {string} from the flow {string}",
       %{args: [node, name]} = context do
    remove(context, name, node)
  end

  step "the user added a template node joined to the node {string}",
       %{args: [node]} = context do
    add_joined(context, node)
  end

  step "the user changed the node {string} and added a template node",
       %{args: [node]} = context do
    context
    |> update(context.flow, node, %{"config" => %{"prompt" => "Be brief."}, "label" => "Mine"})
    |> add_joined(node)
  end

  step "the node {string} records that its setting {string} was changed by the user",
       %{args: [node, key]} = context do
    assert node_of(context, node)["overrides"] == ["config." <> key]
    context
  end

  step "the node {string} records that its {string} and {string} were changed by the user",
       %{args: [node, a, b]} = context do
    assert Enum.sort(node_of(context, node)["overrides"]) == Enum.sort([a, b])
    context
  end

  step "the node {string} records no changes", %{args: [node]} = context do
    assert node_of(context, node)["overrides"] == []
    context
  end

  # --- a plugin's update ---------------------------------------------------------------

  step "the plugin {string} is updated", %{args: [id]} = context do
    update_plugin(context, id, actions(ask(%{"prompt" => @prompt, "model" => "m2"})))
  end

  step "the plugin {string} is updated to a version that changes the node {string}",
       %{args: [id, "ask"]} = context do
    update_plugin(context, id, actions(ask(%{"prompt" => "Answer briefly.", "model" => "m2"})))
  end

  step "the plugin {string} is updated to a version that changes the node {string}'s model and prompt",
       %{args: [id, "ask"]} = context do
    update_plugin(context, id, actions(ask(%{"prompt" => "Answer briefly.", "model" => "m2"})))
  end

  step "the plugin {string} is updated to a version without the node {string}",
       %{args: [id, "ask"]} = context do
    update_plugin(context, id, %{
      "nodes" => [vertex("go", "trigger.manual"), brief()],
      "edges" => [edge("go", "event", "brief", "variables")]
    })
  end

  step "the flow {string} held because the update dropped the changed node {string}",
       %{args: [name, "ask"]} = context do
    "plugin:" <> rest = name
    [id, flow] = String.split(rest, ":")

    context =
      context
      |> shipped(id, flow)
      |> update(name, "ask", %{"config" => %{"prompt" => "Be brief."}})

    context =
      update_plugin(context, id, %{
        "nodes" => [vertex("go", "trigger.manual"), brief()],
        "edges" => [edge("go", "event", "brief", "variables")]
      })

    assert %{"code" => "overrideConflict"} = Flows.get(name)["held"]
    context
  end

  step "the node {string} is hidden in the flow {string}", %{args: [node, name]} = context do
    graph = graph(context, name)
    assert graph.nodes[node]["hidden"] == true
    assert graph.nodes[node]["config"]["prompt"] == "Answer briefly."
    context
  end

  step "the node {string} has the prompt {string} and the update's model",
       %{args: [node, prompt]} = context do
    assert %{"prompt" => ^prompt, "model" => "m2"} = node_of(context, node)["config"]
    context
  end

  step "the template node and its edge are still in the flow {string}",
       %{args: [name]} = context do
    graph = graph(context, name)
    assert %{"origin" => "user", "hidden" => false} = graph.nodes[context.nodes["template"]]
    assert %{"origin" => "user", "hidden" => false} = graph.edges[context.template_edge]
    context
  end

  step "the flow {string} is held because an override conflicts",
       %{args: [name]} = context do
    assert %{"code" => "overrideConflict", "reason" => reason} =
             Flows.get(fid(context, name))["held"]

    Map.put(context, :reason, reason)
  end

  step "the reason names the node {string}", %{args: [node]} = context do
    assert context.reason =~ "node #{node}"
    context
  end

  # --- the way back --------------------------------------------------------------------

  step "the user resets the node {string}", %{args: [node]} = context do
    {_, context} =
      World.call!(context, "flow.node.reset", %{"flowId" => context.flow, "nodeIds" => [node]})

    context
  end

  step "the user resets the flow {string}", %{args: [name]} = context do
    {reply, context} = World.call(context, "flow.reset", %{"flowId" => fid(context, name)})
    Map.put(context, :reset, reply)
  end

  step "the node {string} is gone from the flow {string}", %{args: [node, name]} = context do
    refute Map.has_key?(graph(context, name).nodes, node)
    context
  end

  step "the node {string} has the plugin's prompt", %{args: [node]} = context do
    assert %{"prompt" => @prompt} = node_of(context, node)["config"]
    context
  end

  step "the node {string} is shown in the flow {string} with the plugin's edges",
       %{args: [node, name]} = context do
    graph = graph(context, name)
    assert graph.nodes[node]["hidden"] == false
    edges = for {_, e} <- graph.edges, node in [e["from"]["nodeId"], e["to"]["nodeId"]], do: e
    assert [%{"origin" => "plugin", "hidden" => false}] = edges
    context
  end

  step "the flow {string} is as the plugin ships it", %{args: [name]} = context do
    assert {:ok, _} = context.reset
    graph = graph(context, name)
    assert Map.keys(graph.nodes) == ~w(ask brief go)
    assert map_size(graph.edges) == 2

    for {_, e} <- Map.merge(graph.nodes, graph.edges),
        do: assert(%{"origin" => "plugin", "hidden" => false} = e)

    assert %{"config" => %{"prompt" => @prompt}, "overrides" => []} = graph.nodes["ask"]
    assert graph.nodes["ask"]["label"] == nil
    context
  end

  step "the user's flow {string}", %{args: [name]} = context do
    user_flow(context, name)
  end

  step "the reset is refused because the flow is the user's own", context do
    assert {:error, message, _} = context.reset
    assert message =~ "Only a plugin's flow"
    context
  end

  step "the flow {string} is the user's, turned off, with the node {string} prompting {string}",
       %{args: [name, node, prompt]} = context do
    id = fid(context, name)
    assert %{"enabled" => false, "held" => nil} = flow = Flows.get(id)
    refute match?(%{"type" => "plugin"}, flow["owner"])
    graph = graph(context, name)
    assert %{"origin" => "user", "overrides" => []} = graph.nodes[node]
    assert graph.nodes[node]["config"]["prompt"] == prompt
    assert Enum.all?(Map.values(graph.edges), &(&1["origin"] == "user"))
    context
  end

  step "a plugin update leaves the flow {string} as it was", %{args: [name]} = context do
    before = graph(context, name)
    [{id, _}] = context.flow_packages |> Enum.to_list()

    context =
      update_plugin(context, id, actions(ask(%{"prompt" => "Answer briefly.", "model" => "m2"})))

    assert graph(context, name) == before
    assert node_of(context, "ask", "plugin:#{id}:actions")["config"]["model"] == "m2"
    context
  end

  # --- settings ------------------------------------------------------------------------

  step "the plugin {string} with the setting {string} at {int} ships a flow reading it",
       %{args: [id, key, value]} = context do
    setting = %{"key" => key, "label" => key, "type" => "number", "default" => value}
    settings_flow(context, id, setting)
  end

  step "the plugin {string} with the secret setting {string} ships a flow reading it",
       %{args: [id, key]} = context do
    settings_flow(context, id, %{"key" => key, "label" => key, "type" => "secret"})
  end

  step "the user saves {int} as the plugin's {string}", %{args: [value, key]} = context do
    [id] = Map.keys(context.flow_packages)

    {_, context} =
      World.call!(context, "plugins.saveSettings", %{"id" => id, "settings" => %{key => value}})

    context
  end

  step "the user's flow {string} with a setting node reading {string}",
       %{args: [name, key]} = context do
    context
    |> user_flow(name)
    |> add("trigger", "trigger.manual")
    |> add("setting", "setting", %{"key" => key})
  end

  step "the flow {string} runs", %{args: [name]} = context do
    id = fid(context, name)
    {%{"runId" => run}, context} = World.call!(context, "flow.runNow", %{"flowId" => id})

    World.await_stream(Flows.stream_id(id), fn state ->
      run = StreamState.get(state, "flowRun")[run]
      run && run["status"] in @ended
    end)

    context |> Map.put(:flow, id) |> Map.put(:run, run)
  end

  step "the setting node hands on {int}", %{args: [value]} = context do
    payload = %{
      "flowId" => context.flow,
      "runId" => context.run,
      "nodeId" => context.nodes["setting"],
      "port" => "value"
    }

    assert {{:ok, %{"value" => ^value}}, context} = World.call(context, "flow.run.value", payload)
    context
  end

  step "the setting node's config names only the key {string}", %{args: [key]} = context do
    assert node_of(context, context.nodes["setting"])["config"] == %{"key" => key}
    context
  end

  step "the setting node fails with {string}", %{args: [text]} = context do
    run = Streams.get(Flows.stream_id(context.flow), "flowRun", context.run)
    assert %{"status" => "failed"} = run
    assert run["nodes"][context.nodes["setting"]]["error"] =~ text
    context
  end

  # --- the planner's actions -----------------------------------------------------------
  #
  # The real package in `plugins/planner`, copied into the MC's plugins directory. Its
  # settings page reads and writes its actions with the plugin's `settings` and
  # `saveActions` calls; the flow `plugin:planner:actions` is where they live.

  @planner Path.expand("../../../../../plugins/planner", __DIR__)

  step("the planner is enabled", context, do: planner(context))

  step "it has a node for each of the planner's actions", context do
    nodes =
      for {id, %{"hidden" => false} = node} <- graph(context).nodes, into: %{}, do: {id, node}

    assert Map.keys(nodes) |> Enum.sort() == Map.keys(planner_defaults()) |> Enum.sort()
    assert Enum.all?(Map.values(nodes), &(&1["type"] == "planner.action"))
    context
  end

  step "the user sets the prompt of the planner's action {string} to {string}",
       %{args: [action, prompt]} = context do
    save_actions(context, %{"actions" => %{action => %{"prompt" => prompt}}})
  end

  step "the user changed the prompt of the planner's action {string}",
       %{args: [action]} = context do
    context
    |> planner()
    |> save_actions(%{"actions" => %{action => %{"prompt" => "Check it twice."}}})
  end

  step "the user resets the planner's action {string}", %{args: [action]} = context do
    save_actions(context, %{"reset" => [action]})
  end

  # The page follows the planner's `plan` topic, whose actions are its action menus.
  step "the Planner page is open", context do
    sub = System.unique_integer([:positive])

    shape = %{
      "type" => "plugin",
      "environment" => context.mc.environment,
      "id" => "planner",
      "topic" => "plan"
    }

    client = context |> World.client("page") |> Mc.sub(sub, shape)
    context |> World.put_client("page", client) |> Map.put(:plan_sub, sub)
  end

  step "the Planner page offers the action {string}", %{args: [label]} = context do
    offers? = fn frame ->
      frame["t"] == "plugin" and frame["id"] == context.plan_sub and
        Enum.any?(frame["value"]["actions"] || [], &(&1["label"] == label))
    end

    {_frame, client} = Mc.await(World.client(context, "page"), offers?, 10_000)
    World.put_client(context, "page", client)
  end

  # The settings page shows what the node holds.
  step "the node {string} in the flow {string} prompts {string}",
       %{args: [node, name, prompt]} = context do
    assert node_of(context, node, name)["config"]["prompt"] == prompt
    assert planner_actions(context)[node]["prompt"] == prompt
    context
  end

  step "the node {string} has the planner's prompt and records no changes",
       %{args: [node]} = context do
    prompt = planner_defaults()[node]["config"]["prompt"]
    assert %{"config" => %{"prompt" => ^prompt}, "overrides" => []} = node_of(context, node)
    assert %{"prompt" => ^prompt, "overrides" => []} = planner_actions(context)[node]
    context
  end

  # An older planner kept its actions in its `actions` setting; the MC is down, with the
  # planner enabled and the setting as that planner left it.
  step "the planner's settings hold a changed prompt for the action {string}",
       %{args: [action]} = context do
    install_planner(context)
    Mc.ensure(HalC2.Settings)
    prompt = "Kept from before."

    actions =
      Map.new(planner_defaults(), fn {id, node} ->
        config = if id == action, do: %{node["config"] | "prompt" => prompt}, else: node["config"]
        {id, Map.put(config, "label", node["label"])}
      end)

    granted =
      Path.join(@planner, "plugin.json")
      |> File.read!()
      |> JSON.decode!()
      |> Map.fetch!("permissions")
      |> Enum.map(& &1["id"])

    config = %{"enabled" => true, "granted" => granted, "settings" => %{"actions" => actions}}
    {settings, version} = HalC2.Settings.get()
    plugins = Map.put(settings["plugins"] || %{}, "planner", config)
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "plugins", plugins), version, :host)

    Map.put(context, :kept_prompt, prompt)
  end

  # In the order the application starts them: the plugins, then flows.
  step "the MC starts with the planner enabled", context do
    context = Fixtures.ensure(context)
    assert %{"status" => "running"} = Fixtures.entry("planner")
    context = ready(context)

    # The boot step answers a call only once it has started the flows.
    flows = Process.whereis(HalC2.Flows.Supervisor)
    {_, start, _, _} = List.keyfind(Supervisor.which_children(flows), {Flows.Boot, :start}, 0)
    :sys.get_state(start)

    Map.put(context, :flow, Shipped.id("planner", "actions"))
  end

  # The planner moves the setting once its flow is there, which may be after the flows
  # start, so this waits on the flow's stream.
  step "the node {string} in the flow {string} has that prompt as the user's change",
       %{args: [node, name]} = context do
    stream = Flows.stream_id(fid(context, name))
    :ok = Streams.watch(stream, self())
    await_node(context, node, name, &(&1["config"]["prompt"] == context.kept_prompt))
    Streams.Server.unsubscribe(stream, self())

    assert node_of(context, node, name)["overrides"] == ["config.prompt"]
    assert planner_actions(context)[node]["prompt"] == context.kept_prompt
    context
  end

  # --- helpers -------------------------------------------------------------------------

  defp install_planner(context) do
    dir = Path.join([context.mc.home, "plugins", "planner"])
    File.rm_rf!(dir)
    File.mkdir_p!(Path.dirname(dir))
    File.cp_r!(@planner, dir)
  end

  defp planner(context) do
    install_planner(context)
    context = context |> ready() |> Fixtures.ensure() |> Fixtures.rescan()
    accepted = Enum.map(Fixtures.entry("planner")["permissions"], & &1["id"])
    context = enable(context, "planner", accepted)
    name = Shipped.id("planner", "actions")
    assert Flows.get(name)
    context |> put_in([:flows, name], name) |> Map.put(:flow, name)
  end

  # The actions as the plugin's `actions` flow ships them, by node id.
  defp planner_defaults do
    Path.join(@planner, "flows/actions.json")
    |> File.read!()
    |> JSON.decode!()
    |> Map.fetch!("nodes")
    |> Map.new(&{&1["id"], &1})
  end

  # The actions as the planner's settings page reads them.
  defp planner_actions(context) do
    {reply, _} =
      World.call(context, "plugins.call", %{
        "id" => "planner",
        "method" => "settings",
        "input" => %{}
      })

    assert {:ok, %{"actions" => actions}} = reply
    actions
  end

  defp save_actions(context, input) do
    {_, context} =
      World.call!(context, "plugins.call", %{
        "id" => "planner",
        "method" => "saveActions",
        "input" => input
      })

    context
  end

  defp await_node(context, node, name, done?) do
    unless done?.(node_of(context, node, name) || %{"config" => %{}}) do
      assert_receive {:hal_c2_stream, _, _}, 15_000
      await_node(context, node, name, done?)
    end
  end

  # Flows run on the scenario's MC, with the test node types on its catalog, before any
  # plugin starts, so enabling one makes its flows (`HalC2.Flows.Shipped.refresh/0`).
  defp ready(%{flows_ready: true} = context), do: context

  defp ready(context) do
    World.put_app_env(:flow_node_types, HalC2.Test.FlowNodes.modules())
    Mc.ensure(HalC2.Flows.Supervisor)

    context
    |> Map.put(:flows_ready, true)
    |> Map.put_new(:flows, %{})
    |> Map.put_new(:nodes, %{})
  end

  # A node of a shipped file, placed left to right in the order a run takes them.
  defp vertex(id, type, config \\ %{}) do
    x = Enum.find_index(~w(go brief ask read), &(&1 == id)) * 300
    %{"id" => id, "type" => type, "config" => config, "position" => %{"x" => x, "y" => 0}}
  end

  defp edge(a, pa, b, pb),
    do: %{"from" => %{"nodeId" => a, "port" => pa}, "to" => %{"nodeId" => b, "port" => pb}}

  defp brief, do: vertex("brief", "text.template", %{"template" => "Plan the day."})

  defp ask(config \\ %{"prompt" => @prompt, "model" => "m1"}),
    do: vertex("ask", "agent.run", config)

  defp actions(ask \\ ask()) do
    %{
      "nodes" => [vertex("go", "trigger.manual"), brief(), ask],
      "edges" => [
        edge("go", "event", "brief", "variables"),
        edge("brief", "text", "ask", "prompt")
      ]
    }
  end

  def ship(context, id, flow, graph) do
    context = ready(context)
    package = package(context, id)
    path = "flows/#{flow}.json"

    put(context, %{
      package
      | flows: Enum.uniq(package.flows ++ [{flow, path}]),
        files: Map.put(package.files, path, JSON.encode!(graph))
    })
  end

  # The plugin `id` running, with the flow it ships as `flow` made on this MC.
  defp shipped(context, id, flow) do
    context = context |> ship(id, flow, actions()) |> enable(id, [])
    name = Shipped.id(id, flow)
    assert %{"owner" => %{"pluginId" => ^id}} = Flows.get(name)
    context |> put_in([:flows, name], name) |> Map.put(:flow, name)
  end

  def update_plugin(context, id, graph) do
    package = package(context, id)
    [{flow, path}] = package.flows
    revision = Flows.get(Shipped.id(id, flow))["owner"]["revision"]
    context = put(context, %{package | files: Map.put(package.files, path, JSON.encode!(graph))})
    refute Flows.get(Shipped.id(id, flow))["owner"]["revision"] == revision
    context
  end

  defp settings_flow(context, id, setting) do
    graph = %{
      "nodes" => [
        vertex("go", "trigger.manual"),
        vertex("read", "setting", %{"key" => setting["key"]})
      ]
    }

    context = ready(context)
    package = package(context, id)

    context =
      context
      |> Map.update(:flow_packages, %{id => package}, &Map.put(&1, id, package))
      |> put_in([:flow_packages, id, :settings], [setting])
      |> ship(id, "actions", graph)
      |> enable(id, [])

    name = Shipped.id(id, "actions")
    assert Flows.get(name)

    context
    |> put_in([:flows, name], name)
    |> put_in([:nodes, "setting"], "read")
    |> Map.put(:flow, name)
  end

  defp user_flow(context, name) do
    context = ready(context)
    {%{"flowId" => id}, context} = World.call!(context, "flow.create", %{"name" => name})
    context |> put_in([:flows, name], id) |> Map.put(:flow, id)
  end

  defp add(context, role, type, config \\ %{}) do
    payload = %{
      "flowId" => context.flow,
      "type" => type,
      "position" => %{"x" => map_size(context.nodes) * 300, "y" => 40},
      "config" => config
    }

    {%{"nodeId" => id}, context} = World.call!(context, "flow.node.add", payload)
    put_in(context, [:nodes, role], id)
  end

  # A template the user adds after `node`, fed its text.
  defp add_joined(context, node) do
    context = add(context, "template", "text.template", %{"template" => "Mine."})

    {%{"edgeId" => edge}, context} =
      World.call!(context, "flow.edge.connect", %{
        "flowId" => context.flow,
        "from" => %{"nodeId" => node, "port" => "text"},
        "to" => %{"nodeId" => context.nodes["template"], "port" => "variables"}
      })

    Map.put(context, :template_edge, edge)
  end

  defp update(context, name, node, fields) do
    payload = Map.merge(%{"flowId" => fid(context, name), "nodeId" => node}, fields)
    {_, context} = World.call!(context, "flow.node.update", payload)
    context
  end

  defp remove(context, name, node) do
    payload = %{"flowId" => fid(context, name), "nodeIds" => [node]}
    {_, context} = World.call!(context, "flow.node.remove", payload)
    context
  end

  defp duplicate(context, name, copy) do
    payload = %{"flowId" => fid(context, name), "name" => copy}
    {%{"flowId" => id}, context} = World.call!(context, "flow.duplicate", payload)
    put_in(context, [:flows, copy], id)
  end

  defp fid(context, name), do: (context[:flows] || %{})[name] || name

  defp graph(context, name \\ nil),
    do: Shipped.full_graph(Streams.state(Flows.stream_id(fid(context, name || context.flow))))

  defp node_of(context, node, name \\ nil), do: graph(context, name).nodes[node]
end
