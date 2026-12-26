defmodule HalC2.Steps.Flows.Flows do
  @moduledoc """
  Steps for `features/flows/flows.feature`. The user's edits and runs go over the
  socket as `flow.*` RPCs; outcomes are read from the flow's stream. The scenario's
  flows are `context.flows` (name → id), its current flow `context.flow`, and the
  nodes it placed `context.nodes` (role → id), the role being how the scenario names
  the node ("trigger", "template", "state writer"). The last run is `context.run`.
  The test node types `test.fail` and `test.hold` (`HalC2.Test.FlowNodes`) are on the
  MC's catalog in every scenario.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.{Flows, Patch, StreamState, Streams}
  alias HalC2.Test.{FakeSlack, Mc, WsClient}
  alias HalC2.Test.Mc.World

  @follow 81
  @ended ~w(completed failed cancelled)

  # --- building ------------------------------------------------------------------------

  step "the user creates the flow {string}", %{args: [name]} = context do
    create(context, name)
  end

  step("the flow {string}", %{args: [name]} = context, do: create(context, name))

  step "the flow {string} is listed", %{args: [name]} = context do
    assert listed(context, name)
    context
  end

  step "no flow {string} is listed", %{args: [name]} = context do
    refute listed(context, name)
    context
  end

  step "the flow {string} is turned off", %{args: [name]} = context do
    assert %{"enabled" => false} = Flows.get(flow_id(context, name))
    context
  end

  step "the user renames the flow {string} to {string}", %{args: [name, next]} = context do
    id = flow_id(context, name)
    {_, context} = World.call!(context, "flow.rename", %{"flowId" => id, "name" => next})
    put_in(context, [:flows, next], id)
  end

  step "the user deletes the flow {string}", %{args: [name]} = context do
    {_, context} = World.call!(context, "flow.delete", %{"flowId" => flow_id(context, name)})
    context
  end

  step "nothing is left of the flow {string}", %{args: [name]} = context do
    id = flow_id(context, name)
    state = Streams.state(Flows.stream_id(id))

    for kind <- ~w(flowNode flowEdge flowRun), do: assert(StreamState.list(state, kind) == [])

    # `HalC2.Flows.State` keeps a flow's files under `flows/<flowId>/` in the data dir.
    refute File.exists?(Path.join([HalC2.Paths.data_dir(), "flows", id]))
    assert HalC2.Store.metas(HalC2.Store.path(), Flows.Live.receipt_prefix(id)) == %{}
    context
  end

  step "the flow {string} with a manual trigger connected to a template",
       %{args: [name]} = context do
    context
    |> create(name)
    |> add("trigger", "trigger.manual")
    |> add("template", "text.template", %{"template" => "Hello {{name}}"})
    |> connect!({"trigger", "event"}, {"template", "variables"})
  end

  step "the flow {string} has run once", %{args: [name]} = context do
    context |> run_now(name) |> await_run()
  end

  step "the user lists the node types", context do
    {%{"nodeTypes" => types}, context} = World.call!(ready(context), "flow.nodeTypes", %{})
    Map.put(context, :node_types, types)
  end

  step "the catalog has these node types", %{datatable: table} = context do
    [_header | rows] = table.raw
    roles = Map.new(context.node_types, &{&1["type"], &1["role"]})

    for [type, role] <- rows,
        do: assert(roles[type] == role, "#{type} is #{inspect(roles[type])}")

    context
  end

  step "each node type names its inputs, outputs and settings with their types", context do
    for spec <- context.node_types do
      assert is_binary(spec["label"])
      assert is_binary(spec["category"])

      for port <- spec["inputs"] ++ spec["outputs"] do
        assert %{"id" => _, "label" => _, "type" => type} = port
        assert is_binary(type), "#{spec["type"]} port #{inspect(port)}"
      end

      for setting <- spec["config"] do
        assert %{"key" => _, "label" => _, "type" => type} = setting
        assert is_binary(type), "#{spec["type"]} setting #{inspect(setting)}"
      end
    end

    context
  end

  step "another client follows the flow {string}", %{args: [name]} = context do
    shape = %{
      "type" => "stream",
      "mc" => Atom.to_string(node()),
      "stream" => Flows.stream_id(flow_id(context, name))
    }

    client = context.mc |> Mc.connect() |> Mc.sub(@follow, shape)

    {_live, frames, client} =
      WsClient.recv_until(client, &(&1["t"] == "live" and &1["id"] == @follow), 10_000)

    # A snapshot's rows, then the events after it.
    seen =
      Enum.reduce(frames, %{}, fn
        %{"t" => "snapshot", "id" => @follow, "rows" => rows}, seen ->
          Enum.reduce(rows, seen, fn [kind, id, entity], acc ->
            Map.put(acc, {kind, id}, entity)
          end)

        %{"t" => "events", "id" => @follow, "events" => events}, seen ->
          Enum.reduce(events, seen, fn [_seq, kind, id, patch | _], acc ->
            Map.put(acc, {kind, id}, Patch.apply(acc[{kind, id}], patch))
          end)

        _, seen ->
          seen
      end)

    context |> World.put_client("follower", client) |> Map.put(:followed, seen)
  end

  step "it sees both nodes, where they were placed, and the edge between them", context do
    seen = context.followed

    for role <- ["trigger", "template"] do
      id = node_id(context, role)
      assert %{"position" => position} = seen[{"flowNode", id}]
      assert position == node(context, role)["position"]
    end

    assert [edge] = for({{"flowEdge", _}, edge} <- seen, edge, do: edge)
    assert edge["from"] == %{"nodeId" => node_id(context, "trigger"), "port" => "event"}
    assert edge["to"] == %{"nodeId" => node_id(context, "template"), "port" => "variables"}
    context
  end

  step "the user adds a node of the type {string} to {string}",
       %{args: [type, name]} = context do
    payload = %{
      "flowId" => flow_id(context, name),
      "type" => type,
      "position" => %{"x" => 0, "y" => 0}
    }

    {reply, context} = World.call(context, "flow.node.add", payload)
    Map.put(context, :reply, reply)
  end

  step "the node is refused because its type is unknown", context do
    assert {:error, _, %{"_tag" => "FlowNodeTypeUnknown"}} = context.reply
    context
  end

  step "the flow {string} has no nodes", %{args: [name]} = context do
    assert nodes(context, name) == []
    context
  end

  step "the user drops both nodes of {string} somewhere else at once",
       %{args: [name]} = context do
    dropped = %{"trigger" => %{"x" => 40, "y" => 120}, "template" => %{"x" => 520, "y" => -80}}
    moves = for {role, at} <- dropped, do: %{"nodeId" => node_id(context, role), "position" => at}

    {_, context} =
      World.call!(context, "flow.node.move", %{
        "flowId" => flow_id(context, name),
        "moves" => moves
      })

    Map.put(context, :dropped, dropped)
  end

  step "both nodes are where they were dropped", context do
    for {role, at} <- context.dropped, do: assert(node(context, role)["position"] == at)
    context
  end

  step "the flow {string} with a template {string} named {string}",
       %{args: [name, template, label]} = context do
    context
    |> create(name)
    |> add("template", "text.template", %{"template" => template}, %{"label" => label})
  end

  step "the user renames the node {string} to {string}", %{args: [_label, next]} = context do
    update_node(context, "template", %{"label" => next})
  end

  step "the user sets the node's template to {string}", %{args: [template]} = context do
    update_node(context, "template", %{"config" => %{"template" => template}})
  end

  step "the node {string} has the template {string}", %{args: [label, template]} = context do
    assert %{"label" => ^label, "config" => %{"template" => ^template}} =
             node(context, "template")

    context
  end

  step "the user removes the template from {string}", %{args: [name]} = context do
    payload = %{"flowId" => flow_id(context, name), "nodeIds" => [node_id(context, "template")]}
    {_, context} = World.call!(context, "flow.node.remove", payload)
    context
  end

  step "the flow {string} has one node and no edges", %{args: [name]} = context do
    assert [_] = nodes(context, name)
    assert edges(context, name) == []
    context
  end

  step "the flow {string} has two nodes and one edge", %{args: [name]} = context do
    assert [_, _] = nodes(context, name)
    assert [_] = edges(context, name)
    context
  end

  step "the connect answers the edge that was already there", context do
    assert [%{"id" => kept}] = edges(context, context.flow)
    assert {:ok, %{"edgeId" => ^kept}} = context.reply
    context
  end

  step "the flow {string} has two nodes and no edges", %{args: [name]} = context do
    assert [_, _] = nodes(context, name)
    assert edges(context, name) == []
    context
  end

  step "a page writer in {string}", %{args: [_name]} = context do
    add(context, "page writer", "page.write")
  end

  step "a second template in {string}", %{args: [_name]} = context do
    add(context, "second template", "text.template", %{"template" => "From the second"})
  end

  step ~r/^the user connects (?<from>the [a-z ]+'s (?:[a-z]+|"[a-z]+" output)|a node that is not in the flow) to (?<to>the [a-z ]+'s [a-z]+)$/,
       %{args: [from, to]} = context do
    {reply, context} = connect(context, endpoint(from), endpoint(to))
    Map.put(context, :reply, reply)
  end

  step ~r/^the edge is refused because (?<reason>the types differ|it would make a loop|the port is not there|the node is not there)$/,
       %{args: [reason]} = context do
    expected =
      %{
        "the types differ" => "type",
        "it would make a loop" => "cycle",
        "the port is not there" => "port",
        "the node is not there" => "node"
      }[reason]

    assert {:error, _, %{"_tag" => "FlowEdgeRefused", "reason" => ^expected}} = context.reply
    context
  end

  step "the first template's variables come from both the trigger and the second template",
       context do
    template = node_id(context, "template")

    from =
      for %{"to" => %{"nodeId" => ^template, "port" => "variables"}} = e <-
            edges(context, context.flow),
          do: e["from"]

    assert Enum.sort_by(from, & &1["nodeId"]) ==
             Enum.sort_by(
               [
                 %{"nodeId" => node_id(context, "trigger"), "port" => "event"},
                 %{"nodeId" => node_id(context, "second template"), "port" => "text"}
               ],
               & &1["nodeId"]
             )

    context
  end

  step "the user disconnects the edge between them", context do
    [edge] = edges(context, context.flow)
    payload = %{"flowId" => context.flow, "edgeIds" => [edge["id"]]}
    {_, context} = World.call!(context, "flow.edge.disconnect", payload)
    context
  end

  step "the user asks for the flow {string} as Mermaid", %{args: [name]} = context do
    {%{"text" => text}, context} =
      World.call!(context, "flow.mermaid", %{"flowId" => flow_id(context, name)})

    Map.put(context, :mermaid, text)
  end

  step "the Mermaid has both nodes and an arrow from the trigger to the template", context do
    text = context.mermaid
    assert text =~ ~r/^flowchart/
    assert text =~ ~s(n1["Run by hand"])
    assert text =~ ~s(n2["Template"])
    assert text =~ ~r/n1 -->\|"event → variables"\| n2/
    context
  end

  # --- runs ----------------------------------------------------------------------------

  step "the flow {string} with a manual trigger, a template {string} and a state writer",
       %{args: [name, template]} = context do
    context
    |> create(name)
    |> add("trigger", "trigger.manual")
    |> add("template", "text.template", %{"template" => template})
    |> add("state writer", "state.write")
    |> connect!({"trigger", "event"}, {"template", "variables"})
    |> connect!({"template", "text"}, {"state writer", "value"})
  end

  step "the user runs {string} now with the name {string}", %{args: [name, person]} = context do
    context |> run_now(name, %{"name" => person}) |> await_run()
  end

  step "{string} has run with the name {string}", %{args: [name, person]} = context do
    context |> run_now(name, %{"name" => person}) |> await_run()
  end

  step "the user runs {string} now with a name {int} characters long",
       %{args: [name, length]} = context do
    context
    |> Map.put(:long_name, String.duplicate("a", length))
    |> then(&run_now(&1, name, %{"name" => &1.long_name}))
    |> await_run()
  end

  step "the user runs {string} now", %{args: [name]} = context do
    context |> run_now(name) |> await_run()
  end

  # Starts a run and leaves it going; a later step waits on what it must reach.
  step("the user starts {string}", %{args: [name]} = context, do: run_now(context, name))

  step "the user runs {string} now twice", %{args: [name]} = context do
    first = context |> run_now(name) |> await_run()
    second = first |> run_now(name) |> await_run()
    Map.put(second, :runs, [first.run, second.run])
  end

  step ~r/^the run ends (?<status>completed|failed|cancelled)$/,
       %{args: [status]} = context do
    context = await_run(context)
    assert %{"status" => ^status} = run(context), inspect(run(context))
    context
  end

  step "the run ends failed with {string}", %{args: [error]} = context do
    context = await_run(context)
    assert %{"status" => "failed", "error" => ^error} = run(context)
    context
  end

  step "every node of the run is completed", context do
    statuses = Map.new(run(context)["nodes"], fn {id, entry} -> {id, entry["status"]} end)
    assert map_size(statuses) == map_size(context.nodes)
    assert Enum.all?(Map.values(statuses), &(&1 == "completed")), inspect(statuses)
    context
  end

  step "the template's preview is {string}", %{args: [preview]} = context do
    assert run_node(context, "template")["preview"] == preview
    context
  end

  step "the user asks for the template's text in that run", context do
    {reply, context} = value(context, "template", "text")
    Map.put(context, :reply, reply)
  end

  step "they get the text {string}", %{args: [text]} = context do
    assert {:ok, %{"type" => "text", "value" => ^text}} = context.reply
    context
  end

  step "the template's preview is at most 2 KB", context do
    preview = run_node(context, "template")["preview"]
    assert byte_size(preview) <= 2048
    assert String.starts_with?(preview, "Hello aaa")
    context
  end

  step "the template's whole text can still be fetched", context do
    {reply, context} = value(context, "template", "text")
    expected = "Hello " <> context.long_name
    assert {:ok, %{"value" => ^expected}} = reply
    context
  end

  step "the flow {string} where a manual trigger feeds a template and a node that fails",
       %{args: [name]} = context do
    context
    |> create(name)
    |> add("trigger", "trigger.manual")
    |> add("template", "text.template", %{"template" => "Fine"})
    |> add("node that fails", "test.fail")
    |> connect!({"trigger", "event"}, {"template", "variables"})
    |> connect!({"trigger", "event"}, {"node that fails", "value"})
  end

  step "a state writer after the node that fails", context do
    context
    |> add("state writer", "state.write")
    |> connect!({"node that fails", "value"}, {"state writer", "value"})
  end

  step "the flow {string} where a schedule and a manual trigger both feed a template",
       %{args: [name]} = context do
    context
    |> create(name)
    |> add("schedule", "trigger.schedule")
    |> add("trigger", "trigger.manual")
    |> add("template", "text.template", %{"template" => "Hello"})
    |> connect!({"schedule", "event"}, {"template", "variables"})
    |> connect!({"trigger", "event"}, {"template", "variables"})
  end

  step "the flow {string} where a schedule feeds a template and a manual trigger feeds a state writer",
       %{args: [name]} = context do
    context
    |> create(name)
    |> add("schedule", "trigger.schedule")
    |> add("template", "text.template", %{"template" => "Scheduled"})
    |> add("trigger", "trigger.manual")
    |> add("state writer", "state.write", %{"key" => "last"})
    |> connect!({"schedule", "event"}, {"template", "variables"})
    |> connect!({"trigger", "event"}, {"state writer", "value"})
  end

  step ~r/^the (?<role>template|state writer|schedule) is (?<status>completed|skipped)$/,
       %{args: [role, status]} = context do
    assert run_node(context, role)["status"] == status
    context
  end

  step "the node that fails is failed with its reason", context do
    assert %{"status" => "failed", "error" => "It was made to fail."} =
             run_node(context, "node that fails")

    context
  end

  step "the flow {string} has run {int} times", %{args: [name, times]} = context do
    context =
      context
      |> create(name)
      |> add("trigger", "trigger.manual")
      |> add("template", "text.template", %{"template" => "Hello"})
      |> connect!({"trigger", "event"}, {"template", "variables"})

    {runs, context} =
      Enum.map_reduce(1..times, context, fn _, context ->
        context = context |> run_now(name) |> await_run()
        {context.run, context}
      end)

    Map.put(context, :runs, runs)
  end

  step "the flow {string} keeps {int} runs", %{args: [name, kept]} = context do
    runs = StreamState.list(flow_state(flow_id(context, name)), "flowRun")
    assert length(runs) == kept
    assert MapSet.new(runs, & &1["id"]) == MapSet.new(Enum.take(context.runs, -kept))
    context
  end

  step "its first run is gone", context do
    [first | _] = context.runs

    {reply, context} =
      World.call(context, "flow.run.value", %{
        "flowId" => context.flow,
        "runId" => first,
        "nodeId" => node_id(context, "template"),
        "port" => "text"
      })

    assert {:error, _, %{"_tag" => "FlowNotFound"}} = reply
    context
  end

  step "the flow {string} whose run waits until it is let go", %{args: [name]} = context do
    World.put_app_env(:flow_test_hold, self())

    context
    |> create(name)
    |> add("trigger", "trigger.manual")
    |> add("hold", "test.hold")
    |> connect!({"trigger", "event"}, {"hold", "value"})
  end

  step "a run of {string} is going", %{args: [name]} = context do
    context = run_now(context, name)
    run_id = context.run
    assert_receive {:flow_held, ^run_id, pid}, 10_000
    await_run(context, &(&1["status"] == "waiting"))
    Map.put(context, :held, pid)
  end

  step "{string} is triggered three more times", %{args: [name]} = context do
    going = context.run

    queued =
      for _ <- 1..3 do
        {%{"runId" => run}, _} =
          World.call!(context, "flow.runNow", %{"flowId" => flow_id(context, name)})

        run
      end

    # The three wait together in one queued run.
    assert [queued] = Enum.uniq(queued)
    refute queued == going
    Map.put(context, :queued, queued)
  end

  step "the going run is let go", context do
    Application.put_env(:hal_c2, :flow_test_hold, nil)
    send(context.held, :let_go)
    context
  end

  step "{string} has run twice", %{args: [name]} = context do
    id = flow_id(context, name)

    runs =
      World.await_stream(Flows.stream_id(id), fn state ->
        runs = StreamState.list(state, "flowRun")
        Enum.all?(runs, &(&1["status"] in @ended)) and length(runs) >= 2 and runs
      end)

    assert [_, _] = runs
    assert Enum.all?(runs, &(&1["status"] == "completed"))
    context
  end

  step "the agent node is waiting on its turn", context do
    agent = node_id(context, "agent")
    await_run(context, &(&1["nodes"][agent]["status"] == "waiting"))
  end

  step "the agent's thread has no turn going", context do
    thread = run_node(context, "agent")["threadId"]
    assert is_binary(thread)

    World.await_stream(thread, fn state ->
      runs = StreamState.list(state, "run")

      runs != [] and
        Enum.all?(runs, &(&1["status"] in ~w(completed failed cancelled interrupted)))
    end)

    context
  end

  # Each prompt goes to an agent of its own, both at once.
  step "the flow {string} running an agent in {string} for each of the prompts it is given",
       %{args: [name, project]} = context do
    config = %{
      "type" => "agent.run",
      "config" => %{"projectId" => World.project(context, project).id},
      "port" => "prompt",
      "limit" => 2
    }

    context
    |> create(name)
    |> add("source", "test.requests")
    |> add("each", "forEach", config)
    |> connect!({"source", "requests"}, {"each", "items"})
  end

  step "the user starts {string} with the prompts {string} and {string}",
       %{args: [name, first, second]} = context do
    run_now(context, name, %{"requests" => [first, second]})
  end

  step "both of its agents are waiting on their turns", context do
    each = node_id(context, "each")
    context = await_run(context, &(map_size(&1["nodes"][each]["itemThreads"] || %{}) == 2))
    threads = Map.values(run_node(context, "each")["itemThreads"])
    assert length(Enum.uniq(threads)) == 2

    for thread <- threads do
      World.await_stream(thread, fn state ->
        StreamState.list(state, "run")
        |> Enum.any?(&(&1["status"] not in ~w(completed failed cancelled interrupted)))
      end)
    end

    Map.put(context, :item_threads, threads)
  end

  step "no thread its agents started has a turn going", context do
    for thread <- context.item_threads do
      World.await_stream(thread, fn state ->
        runs = StreamState.list(state, "run")

        runs != [] and
          Enum.all?(runs, &(&1["status"] in ~w(completed failed cancelled interrupted)))
      end)
    end

    context
  end

  step "the user cancels that run", context do
    payload = %{"flowId" => context.flow, "runId" => context.run}
    {_, context} = World.call!(context, "flow.run.cancel", payload)
    context
  end

  step "the node that was waiting is cancelled", context do
    assert run_node(context, "hold")["status"] == "cancelled"
    context
  end

  step "{string} is turned on", %{args: [name]} = context do
    turn(context, name, true)
  end

  # "Keep threads with a PR" is a setting (settings/general_steps.exs), not a flow.
  step ~r/^the user turns "(?!Keep threads with a PR")(?<name>[^"]+)" (?<state>on|off)$/,
       %{args: [name, state]} = context do
    turn(context, name, state == "on")
  end

  # --- triggers ------------------------------------------------------------------------

  step "the flow {string} with a schedule trigger every hour and a state writer",
       %{args: [name]} = context do
    Mc.ensure(HalC2.ScheduledTasks)

    Mc.ensure(HalC2.Flows.Supervisor)

    context
    |> create(name)
    |> add("trigger", "trigger.schedule", %{"everyMinutes" => 60})
    |> add("state writer", "state.write")
    |> connect!({"trigger", "event"}, {"state writer", "value"})
  end

  step "{string} is scheduled to run within the hour", %{args: [name]} = context do
    assert {:ok, next} = DateTime.from_iso8601(scheduled(context, name)["nextRunAt"]) |> ok()
    assert DateTime.diff(next, DateTime.utc_now()) in 0..3600
    context
  end

  step "{string} is not scheduled to run", %{args: [name]} = context do
    # Its timer record stays while the flow is off, with no next run.
    record = scheduled(context, name)
    assert record == nil or record["nextRunAt"] == nil
    context
  end

  step "the schedule of {string} comes due", %{args: [name]} = context do
    {:ok, next} = DateTime.from_iso8601(scheduled(context, name)["nextRunAt"]) |> ok()
    at = DateTime.add(next, 1)
    Application.put_env(:hal_c2, :scheduled_tasks_clock, fn -> at end)
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :scheduled_tasks_clock) end)
    send(HalC2.ScheduledTasks, :tick)
    context
  end

  step "{string} has run once, started by its schedule", %{args: [name]} = context do
    [run] = ended_runs(context, name, 1)
    assert %{"summary" => "On schedule", "key" => "schedule:" <> _} = run["trigger"]
    assert run["status"] == "completed"
    context
  end

  step "the scheduled task of {string} records its run as succeeded",
       %{args: [name]} = context do
    {:ok, _} = HalC2.ScheduledTasks.subscribe(self())
    task = await_task_ran(context, name)
    HalC2.ScheduledTasks.unsubscribe(self())
    assert %{"lastRunStatus" => "succeeded", "lastRunError" => nil} = task
    context
  end

  step "the flow {string} with a Slack mention trigger and a state writer",
       %{args: [name]} = context do
    context
    |> create(name)
    |> add("trigger", "trigger.slack")
    |> add("state writer", "state.write")
    |> connect!({"trigger", "text"}, {"state writer", "value"})
  end

  step "Slack delivers the same mention twice", context do
    mention = mention()
    deliver(context, [mention, mention])
  end

  step("Slack delivers a mention", context, do: deliver(context, [mention()]))

  step("Slack delivers the same mention again", context, do: deliver(context, [mention()]))

  step "the user runs {string} now {int} times", %{args: [name, times]} = context do
    Enum.reduce(1..times, context, fn _, context -> context |> run_now(name) |> await_run() end)
  end

  step "{string} keeps 20 runs, none of them for the mention", %{args: [name]} = context do
    %{"channel" => channel, "ts" => ts} = mention()
    runs = ended_runs(context, name, 20)
    assert length(runs) == 20
    refute Enum.any?(runs, &(&1["trigger"]["key"] == "slack:#{channel}:#{ts}")), inspect(runs)
    context
  end

  step "{string} has run once", %{args: [name]} = context do
    [run] = ended_runs(context, name, 1)
    Map.put(context, :run, run["id"])
  end

  step "the run's trigger names the mention", context do
    %{"channel" => channel, "ts" => ts} = mention()
    assert run(context)["trigger"]["key"] == "slack:#{channel}:#{ts}"
    context
  end

  step "{string} has not run", %{args: [name]} = context do
    assert StreamState.list(flow_state(flow_id(context, name)), "flowRun") == []
    context
  end

  # --- the GitHub trigger, against a fake GitHub -----------------------------------
  #
  # The fake answers `HalC2.Flows.GitHubPoll`'s REST reads from an Agent the
  # scenario owns (`:flow_github_api`), in GitHub's shapes, on a clock that moves a
  # minute per change and reads half a minute past the last (`:flow_github_clock`),
  # so a flow turned on between two changes listens from between them. No scenario
  # here asks the real GitHub.

  step "the flow {string} with a GitHub trigger on {string} and a state writer",
       %{args: [name, repo]} = context do
    github_flow(context, name, %{"repository" => repo})
  end

  step "the flow {string} with a GitHub trigger on {string} for the label {string} and a state writer",
       %{args: [name, repo, label]} = context do
    github_flow(context, name, %{"repository" => repo, "label" => label})
  end

  step "GitHub repository {string} is empty", %{args: [repo]} = context do
    context |> fake_github() |> Map.put(:github_repo, repo)
  end

  step "GitHub repository {string} has issue {int} {string}",
       %{args: [repo, number, title]} = context do
    context |> fake_github() |> github_open(number, title, false) |> Map.put(:github_repo, repo)
  end

  step "GitHub repository {string} has pull request {int} {string}",
       %{args: [repo, number, title]} = context do
    context |> fake_github() |> github_open(number, title, true) |> Map.put(:github_repo, repo)
  end

  step "issue {int} {string} opens in {string}",
       %{args: [number, title, _repo]} = context do
    github_open(context, number, title, false)
  end

  step "issue {int} {string} opens in {string} with the label {string}",
       %{args: [number, title, _repo, label]} = context do
    context = github_open(context, number, title, false)
    github_label(number, label, & &1)
    context
  end

  # GitHub lists the label put on among the item's issue events, and the item
  # shows changed then.
  step "issue {int} in {string} gains the label {string}",
       %{args: [number, _repo, label]} = context do
    github_label(number, label, &(&1 + 1))
    context
  end

  # Puts the label on the item at the change `next` of the last one: the same for
  # one set as the item opens, the next for one added later.
  defp github_label(number, label, next) do
    fake_change(fn state ->
      seq = next.(state.seq)
      at = github_at(seq)

      item =
        state.items[number]
        |> Map.put("updated_at", at)
        |> Map.update!("labels", &(&1 ++ [%{"name" => label}]))

      event = %{
        "id" => 5000 + seq,
        "event" => "labeled",
        "label" => %{"name" => label},
        "created_at" => at
      }

      %{
        state
        | seq: seq,
          items: Map.put(state.items, number, item),
          events: Map.update(state.events, number, [event], &(&1 ++ [event]))
      }
    end)
  end

  step "someone comments {string} on number {int} in {string}",
       %{args: [body, number, repo]} = context do
    fake_change(fn state ->
      seq = state.seq + 1
      at = github_at(seq)

      comment = %{
        "id" => 1000 + seq,
        "body" => body,
        "html_url" => "https://github.com/#{repo}/issues/#{number}#issuecomment-#{1000 + seq}",
        "issue_url" => "https://api.github.com/repos/#{repo}/issues/#{number}",
        "user" => %{"login" => "dana"},
        "created_at" => at,
        "updated_at" => at
      }

      items = Map.update!(state.items, number, &Map.put(&1, "updated_at", at))
      %{state | seq: seq, items: items, comments: [comment | state.comments]}
    end)

    context
  end

  # Made in the same second, so with few rows a page GitHub lists them by page number.
  step "{int} comments are made on number {int} in {string} in one second",
       %{args: [count, number, repo]} = context do
    fake_change(fn state ->
      seq = state.seq + 1
      at = github_at(seq)

      comments =
        for i <- 1..count do
          id = (1000 + seq) * 100 + i

          %{
            "id" => id,
            "body" => "Comment #{i}",
            "html_url" => "https://github.com/#{repo}/issues/#{number}#issuecomment-#{id}",
            "issue_url" => "https://api.github.com/repos/#{repo}/issues/#{number}",
            "user" => %{"login" => "dana"},
            "created_at" => at,
            "updated_at" => at
          }
        end

      items = Map.update!(state.items, number, &Map.put(&1, "updated_at", at))
      %{state | seq: seq, items: items, comments: comments ++ state.comments}
    end)

    context
  end

  step "GitHub lists {int} rows a page", %{args: [per_page]} = context do
    context = fake_github(context)
    Application.put_env(:hal_c2, :flow_github_per_page, per_page)
    context
  end

  # The oldest comment goes just before GitHub answers the first ask for a second
  # page of comments.
  step "GitHub is polled while the oldest comment is deleted as the second page is asked",
       context do
    fake_change(&%{&1 | delete_on_page: 2})
    Mc.ensure(HalC2.Flows.Supervisor)
    fake_install()
    :ok = HalC2.Flows.GitHubPoll.poll_now()
    assert Agent.get(HalC2FlowFakeGitHub, & &1.delete_on_page) == nil, "no second page was asked"
    context
  end

  step "{string} has run for each of the {int} comments", %{args: [name, count]} = context do
    runs = ended_runs(context, name, count)
    keys = for run <- runs, do: run["trigger"]["key"]

    assert length(runs) == count, inspect(keys)
    assert Enum.all?(keys, &(&1 =~ ":commented:")) and Enum.uniq(keys) == keys, inspect(keys)
    context
  end

  step "GitHub cannot be reached", context do
    fake_change(&%{&1 | fail: "GitHub could not be reached (fake)."})
    context
  end

  step "GitHub can be reached again", context do
    fake_change(&%{&1 | fail: nil})
    context
  end

  step "GitHub is polled", context do
    Mc.ensure(HalC2.Flows.Supervisor)
    fake_install()
    :ok = HalC2.Flows.GitHubPoll.poll_now()
    context
  end

  step "GitHub was asked about {string} {int} times", %{args: [repo, times]} = context do
    asked = Agent.get(HalC2FlowFakeGitHub, & &1.asked)
    assert asked[repo] == times, "GitHub was asked #{inspect(asked)}"
    context
  end

  step "{string} has run for the opening of issue {int} and for its label {string}",
       %{args: [name, number, label]} = context do
    keys =
      ended_runs(context, name, 2)
      |> Enum.map(&String.replace(&1["trigger"]["key"], ~r/^github:[^:]+:/, ""))
      |> Enum.sort()

    events = Agent.get(HalC2FlowFakeGitHub, & &1.events[number])
    [%{"id" => id, "label" => %{"name" => ^label}}] = events
    repo = "github.com/" <> context.github_repo

    assert keys == ["#{repo}:#{number}:labelled:#{id}", "#{repo}:#{number}:opened"]
    context
  end

  step "the run's trigger names the opened issue", context do
    # The node, then the repository, number and kind.
    key = run(context)["trigger"]["key"]

    assert key =~ ~r/^github:[^:]+:github\.com\/#{Regex.escape(context.github_repo)}:1:opened$/,
           inspect(run(context))

    context
  end

  step "the run's GitHub text is {string}", %{args: [text]} = context do
    {{:ok, %{"value" => got}}, context} = value(context, "trigger", "text")
    assert got == text
    context
  end

  step "the flow {string} says why GitHub cannot be reached", %{args: [name]} = context do
    assert Flows.get(flow_id(context, name))["triggerError"] =~ "could not be reached"
    context
  end

  step "the flow {string} no longer says why GitHub cannot be reached",
       %{args: [name]} = context do
    assert Flows.get(flow_id(context, name))["triggerError"] == nil
    context
  end

  defp github_flow(context, name, config) do
    Mc.ensure(HalC2.Flows.Supervisor)

    context
    |> create(name)
    |> add("trigger", "trigger.github", config)
    |> add("state writer", "state.write")
    |> connect!({"trigger", "text"}, {"state writer", "value"})
  end

  defp fake_github(context) do
    if Process.whereis(HalC2FlowFakeGitHub) == nil do
      {:ok, _} =
        Agent.start_link(
          fn ->
            %{
              seq: 0,
              items: %{},
              comments: [],
              events: %{},
              fail: nil,
              asked: %{},
              delete_on_page: nil
            }
          end,
          name: HalC2FlowFakeGitHub
        )

      ExUnit.Callbacks.on_exit(fn ->
        for key <- [
              :flow_github_api,
              :flow_github_clock,
              :flow_github_poll_ms,
              :flow_github_per_page
            ],
            do: Application.delete_env(:hal_c2, key)
      end)
    end

    fake_install()
    context
  end

  # The poller's own wake is stilled, so only a scenario's polls ask GitHub.
  defp fake_install do
    Application.put_env(:hal_c2, :flow_github_poll_ms, 3_600_000)

    Application.put_env(:hal_c2, :flow_github_clock, fn ->
      seq = Agent.get(HalC2FlowFakeGitHub, & &1.seq)
      DateTime.from_unix!(github_unix(seq) + 30)
    end)

    Application.put_env(:hal_c2, :flow_github_api, fn repo, endpoint, _etag ->
      Agent.get_and_update(HalC2FlowFakeGitHub, &fake_answer(&1, repo, endpoint))
    end)
  end

  # One look asks for the issues list once; that is what "asked about" counts.
  defp fake_answer(%{fail: fail} = state, _repo, _endpoint) when is_binary(fail),
    do: {{:error, fail}, state}

  # Each feed lists the rows changed after `since`, as GitHub does, oldest change
  # first as the look must ask, `per_page` a page; an item's issue events are oldest
  # first.
  defp fake_answer(state, repo, endpoint) do
    [path | query] = String.split(endpoint, "?", parts: 2)
    query = URI.decode_query(hd(query ++ [""]))
    page = String.to_integer(query["page"] || "1")

    state =
      if state.delete_on_page == page and String.ends_with?(path, "/issues/comments"),
        do: %{
          state
          | delete_on_page: nil,
            comments: state.comments |> Enum.sort_by(&{&1["updated_at"], &1["id"]}) |> tl()
        },
        else: state

    {answer, state} = fake_rows(state, repo, path, query)

    case {answer, query["per_page"]} do
      {{:ok, rows}, per_page} when is_list(rows) and is_binary(per_page) ->
        per_page = String.to_integer(per_page)
        {{:ok, rows |> Enum.drop((page - 1) * per_page) |> Enum.take(per_page)}, state}

      _unpaged ->
        {answer, state}
    end
  end

  defp fake_rows(state, repo, path, query) do
    {:ok, since, _} = DateTime.from_iso8601(query["since"] || "1970-01-01T00:00:00Z")

    changed = fn rows ->
      {"updated", "asc"} = {query["sort"], query["direction"]}

      rows
      |> Enum.filter(&(&1["updated_at"] > DateTime.to_iso8601(since)))
      |> Enum.sort_by(&{&1["updated_at"], &1["id"] || &1["number"]})
    end

    cond do
      String.ends_with?(path, "/issues/comments") ->
        {{:ok, changed.(state.comments)}, state}

      match = Regex.run(~r{/issues/(\d+)/events$}, path) ->
        {{:ok, state.events[String.to_integer(List.last(match))] || []}, state}

      String.ends_with?(path, "/issues") ->
        name = repo["owner"] <> "/" <> repo["name"]
        state = %{state | asked: Map.update(state.asked, name, 1, &(&1 + 1))}
        {{:ok, changed.(Map.values(state.items))}, state}

      match = Regex.run(~r{/issues/(\d+)$}, path) ->
        {{:ok, state.items[String.to_integer(List.last(match))]}, state}

      # The open pull requests a node hearing `pushed` reads the heads of: none here.
      String.ends_with?(path, "/pulls") ->
        {{:ok, []}, state}
    end
  end

  defp fake_change(fun), do: Agent.update(HalC2FlowFakeGitHub, fun)

  defp github_open(context, number, title, pull_request?) do
    fake_change(fn state ->
      seq = state.seq + 1
      at = github_at(seq)

      item = %{
        "number" => number,
        "title" => title,
        "body" => "Body of #{title}",
        "html_url" => "https://github.com/acme/widgets/issues/#{number}",
        "state" => "open",
        "labels" => [],
        "user" => %{"login" => "dana"},
        "created_at" => at,
        "updated_at" => at
      }

      item = if pull_request?, do: Map.put(item, "pull_request", %{}), else: item
      %{state | seq: seq, items: Map.put(state.items, number, item)}
    end)

    context
  end

  defp github_unix(seq), do: 1_767_225_600 + seq * 60
  defp github_at(seq), do: seq |> github_unix() |> DateTime.from_unix!() |> DateTime.to_iso8601()

  step "the flow {string} with a tool trigger {string}, a template {string} and a tool answer",
       %{args: [name, tool, template]} = context do
    config = %{"name" => tool, "description" => "Who owns a file.", "arguments" => ["path"]}

    context
    |> create(name)
    |> add("trigger", "trigger.mcpTool", config)
    |> add("template", "text.template", %{"template" => template})
    |> add("tool answer", "tool.answer")
    |> connect!({"trigger", "arguments"}, {"template", "variables"})
    |> connect!({"template", "text"}, {"tool answer", "value"})
  end

  step "an agent calls the tool {string} with the path {string}",
       %{args: [tool, path]} = context do
    context = agent_thread(context)
    Map.put(context, :reply, World.mcp_tool(context, "agent", tool, %{"path" => path}))
  end

  step "the agent gets {string}", %{args: [answer]} = context do
    assert {:ok, %{"answer" => ^answer}} = context.reply
    context
  end

  step "agents are not offered the tool {string}", %{args: [tool]} = context do
    context = agent_thread(context)
    assert {200, %{"result" => %{"tools" => tools}}} = World.mcp(context, "agent", "tools/list")
    refute Enum.any?(tools, &(&1["name"] == tool))
    context
  end

  # --- the core's nodes ----------------------------------------------------------------

  step "the flow {string} that reads its state {string} and writes it back",
       %{args: [name, key]} = context do
    context
    |> create(name)
    |> add("trigger", "trigger.manual")
    |> add("state reader", "state.read", %{"key" => key, "default" => "0"})
    |> add("template", "text.template", %{"template" => "{{value}}1"})
    |> add("state writer", "state.write", %{"key" => key})
    |> connect!({"state reader", "value"}, {"template", "variables"})
    |> connect!({"template", "text"}, {"state writer", "value"})
  end

  step "the second run read what the first run wrote", context do
    [first, second] = context.runs
    {{:ok, %{"value" => wrote}}, context} = value(context, "template", "text", first)
    {{:ok, %{"value" => read}}, context} = value(context, "state reader", "value", second)
    assert wrote == "01"
    assert read == wrote
    context
  end

  step "a project {string}", %{args: [title]} = context do
    context |> World.providers() |> World.create_project(title)
  end

  step "the flow {string} with a manual trigger, a template {string} and an agent run in {string}",
       %{args: [name, template, project]} = context do
    context
    |> create(name)
    |> add("trigger", "trigger.manual")
    |> add("template", "text.template", %{"template" => template})
    |> add("agent", "agent.run", %{"projectId" => World.project(context, project).id})
    |> connect!({"template", "text"}, {"agent", "prompt"})
  end

  step "the agent node's text is {string} and it names the thread it started",
       %{args: [text]} = context do
    context = await_run(context)
    {{:ok, %{"value" => ^text}}, context} = value(context, "agent", "text")
    {{:ok, %{"value" => %{"threadId" => thread}}}, context} = value(context, "agent", "thread")
    assert run_node(context, "agent")["threadId"] == thread
    assert StreamState.list(Streams.state(thread), "message") != []
    context
  end

  step "the flow {string} with a manual trigger, a template {string} and a Slack post to {string}",
       %{args: [name, template, channel]} = context do
    context
    |> create(name)
    |> add("trigger", "trigger.manual")
    |> add("template", "text.template", %{"template" => template})
    |> add("Slack post", "slack.post", %{"channel" => channel})
    |> connect!({"template", "text"}, {"Slack post", "text"})
  end

  step "Slack was sent {string} in {string}", %{args: [text, "#" <> channel]} = context do
    context = await_run(context)
    assert %{"status" => "completed"} = run(context), inspect(run(context))
    id = %{"planning" => "CPLAN", "random" => "CRANDOM"}[channel]
    posts = FakeSlack.calls("chat.postMessage")
    assert Enum.any?(posts, &(&1["text"] == text and &1["channel"] == id)), inspect(posts)

    context
  end

  step "the flow {string} with a manual trigger, a template {string} and a page writer to {string}",
       %{args: [name, template, page]} = context do
    space = context.space
    page_id = page_id(space, page)

    context
    |> create(name)
    |> add("trigger", "trigger.manual")
    |> add("template", "text.template", %{"template" => template})
    |> add("page writer", "page.write", %{"spaceId" => space, "pageId" => page_id})
    |> connect!({"template", "text"}, {"page writer", "text"})
  end

  step "the page {string} says {string}", %{args: [page, text]} = context do
    context = await_run(context)
    assert %{"status" => "completed"} = run(context), inspect(run(context))
    state = Streams.state(HalC2.Space.stream_id(context.space))

    texts =
      for b <- HalC2.Space.Blocks.of_page(state, page_id(context.space, page)), do: b["text"]

    assert Enum.any?(texts, &(&1 =~ text)), inspect(texts)
    context
  end

  step "the flow {string} with a manual trigger, a template {string} and an image generator in {string}",
       %{args: [name, template, space]} = context do
    context
    |> create(name)
    |> add("trigger", "trigger.manual")
    |> add("template", "text.template", %{"template" => template})
    |> add("image", "image.generate", %{"spaceId" => context.spaces[space]})
    |> connect!({"template", "text"}, {"image", "prompt"})
  end

  step "the image node's output names that image", context do
    {{:ok, %{"type" => "image", "value" => image}}, context} = value(context, "image", "image")
    space = image["spaceId"]
    state = Streams.state(HalC2.Space.stream_id(space))
    assert %{"prompt" => prompt} = StreamState.get(state, "image")[image["id"]]
    assert prompt == run_node(context, "template")["preview"]
    context
  end

  step "the flow {string} with a manual trigger, a template {string} and a publish to {string}",
       %{args: [name, template, topic]} = context do
    Mc.ensure(HalC2.Plugins)

    context
    |> create(name)
    |> add("trigger", "trigger.manual")
    |> add("template", "text.template", %{"template" => template})
    |> add("publish", "topic.publish", %{"topic" => topic})
    |> connect!({"template", "text"}, {"publish", "value"})
  end

  step "the running plugin {string} owns the flow {string} with a manual trigger, a template {string} and a publish to {string}",
       %{args: [plugin, name, template, topic]} = context do
    context =
      HalC2.Steps.Plugins.Packages.install(context, plugin,
        mc: false,
        manifest: %{
          "permissions" => [],
          "settings" => [],
          "contributes" => %{
            "pages" => [%{"id" => "main", "title" => "Main", "qml" => "ui/Main.qml"}]
          }
        }
      )

    {_, context} =
      World.call!(context, "plugins.enable", %{"id" => plugin, "acceptPermissions" => []})

    context =
      context
      |> create(name)
      |> add("trigger", "trigger.manual")
      |> add("template", "text.template", %{"template" => template})
      |> add("publish", "topic.publish", %{"topic" => topic})
      |> connect!({"template", "text"}, {"publish", "value"})

    # Shipping a plugin's flows is phase 2's; the owner it writes is all this needs.
    owner = %{"type" => "plugin", "pluginId" => plugin, "flowId" => name, "revision" => "1"}

    Streams.transact(Flows.index(), :flow, fn state ->
      flow = StreamState.get(state, "flow")[context.flow]
      {[{"flow", flow["id"], Patch.diff(flow, %{flow | "owner" => owner})}], :ok}
    end)

    context
  end

  step "a client watching the topic {string} of the plugin {string}",
       %{args: [topic, plugin]} = context do
    shape = %{
      "type" => "plugin",
      "environment" => context.mc.environment,
      "id" => plugin,
      "topic" => topic
    }

    client = context.mc |> Mc.connect() |> Mc.sub(@follow, shape)
    World.put_client(context, "watcher", client)
  end

  step "a client watching the topic {string} of the flow {string}",
       %{args: [topic, name]} = context do
    shape = %{
      "type" => "plugin",
      "environment" => context.mc.environment,
      "id" => "flow:" <> flow_id(context, name),
      "topic" => topic
    }

    client = context.mc |> Mc.connect() |> Mc.sub(@follow, shape)
    World.put_client(context, "watcher", client)
  end

  step "the watching client sees {string}", %{args: [text]} = context do
    {_frame, client} =
      Mc.await(World.client(context, "watcher"), fn frame ->
        frame["t"] == "plugin" and frame["id"] == @follow and frame["value"] == text
      end)

    World.put_client(context, "watcher", client)
  end

  # --- turn and page triggers ----------------------------------------------------------

  step "the flow {string} with a turn trigger in {string} and a state writer",
       %{args: [name, project]} = context do
    context
    |> create(name)
    |> add("trigger", "trigger.turn", %{"projectId" => World.project(context, project).id})
    |> add("writer", "state.write", %{"key" => "last"})
    |> connect!({"trigger", "text"}, {"writer", "value"})
  end

  step "the flow {string} with a turn trigger in {string}, a template {string} and a state writer",
       %{args: [name, project, template]} = context do
    context
    |> create(name)
    |> add("trigger", "trigger.turn", %{"projectId" => World.project(context, project).id})
    |> add("template", "text.template", %{"template" => template})
    |> add("writer", "state.write", %{"key" => "last"})
    |> connect!({"trigger", "text"}, {"template", "variables"})
    |> connect!({"template", "text"}, {"writer", "value"})
  end

  step "a turn in {string} ends completed with {string}",
       %{args: [project, answer]} = context do
    finish_seeded_turn(World.project(context, project).id, answer, %{})
    context
  end

  step "a flow-started turn in {string} ends completed with {string}",
       %{args: [project, answer]} = context do
    finish_seeded_turn(World.project(context, project).id, answer, %{"flowId" => "other-flow"})
    context
  end

  step "the flow {string} with a page trigger on {string} and a state writer",
       %{args: [name, page]} = context do
    space = context.space
    page_id = page_id(space, page)

    context
    |> create(name)
    |> add("trigger", "trigger.page", %{"spaceId" => space, "pageId" => page_id})
    |> add("writer", "state.write", %{"key" => "last"})
    |> connect!({"trigger", "text"}, {"writer", "value"})
  end

  step "the flow {string} with a page trigger on {string} that writes back to {string}",
       %{args: [name, page, _target]} = context do
    space = context.space
    page_id = page_id(space, page)

    context
    |> create(name)
    |> add("trigger", "trigger.page", %{
      "spaceId" => space,
      "pageId" => page_id,
      "events" => ["updated"],
      "ignoreFlowWrites" => false
    })
    |> add("template", "text.template", %{"template" => "Acknowledged\n\n{{value}}"})
    |> add("page writer", "page.write", %{})
    |> connect!({"trigger", "text"}, {"template", "variables"})
    |> connect!({"trigger", "page"}, {"page writer", "page"})
    |> connect!({"template", "text"}, {"page writer", "text"})
    |> Map.put(:page_self_write_flow, name)
  end

  step "the user adds {string} to the page {string}", %{args: [text, page]} = context do
    space = context.space
    pid = page_id(space, page)
    {ref, context} = ensure_trigger_dispatch_watcher(context)
    before_seq = Streams.state(HalC2.Space.stream_id(space)).seq

    {:ok, _} =
      HalC2.Space.insert_block(space, pid, %{
        "kind" => "paragraph",
        "text" => text
      })

    if HalC2.Flows.Live.armed(:page) != [] do
      await_page_dispatch(context, ref, space, pid, fn event ->
        event["originFlowId"] == nil and is_integer(event["revision"]) and
          event["revision"] > before_seq
      end)
    else
      context
    end
  end

  step "{string} does not keep its trigger's values", %{args: [name]} = context do
    payload = %{"flowId" => flow_id(context, name), "keepTriggerValues" => false}
    {_, context} = World.call!(context, "flow.setKeepTriggerValues", payload)
    context
  end

  step "that run of {string} stored nothing of {string}", %{args: [name, text]} = context do
    id = flow_id(context, name)
    [run] = ended_runs(context, name, 1)
    refute JSON.encode!(HalC2.Flows.State.outputs(id, run["id"])) =~ text
    refute JSON.encode!(run) =~ text
    context
  end

  step "the turn trigger's text in that run of {string} shows as not kept",
       %{args: [name]} = context do
    id = flow_id(context, name)
    [run] = ended_runs(context, name, 1)
    trigger = node_id(context, "trigger")
    assert "text" in run["nodes"][trigger]["notKept"]
    assert HalC2.Flows.State.output(id, run["id"], trigger, "text")["kept"] == false

    {reply, context} =
      World.call(context, "flow.run.value", %{
        "flowId" => id,
        "runId" => run["id"],
        "nodeId" => trigger,
        "port" => "text"
      })

    assert {:error, message, %{"_tag" => "FlowNotFound"}} = reply
    assert message =~ "does not keep its trigger's values"
    context
  end

  step "{string} has run once with the text {string}", %{args: [name, text]} = context do
    assert [_] = ended_runs(context, name, 1)
    assert HalC2.Flows.State.read(flow_id(context, name))["last"] =~ text
    context
  end

  step "the page {string} now says {string}", %{args: [page, text]} = context do
    space = context.space
    pid = page_id(space, page)
    state = Streams.state(HalC2.Space.stream_id(space))

    texts =
      for b <- HalC2.Space.Blocks.of_page(state, pid), do: b["text"]

    assert Enum.any?(texts, &(&1 =~ text)), inspect(texts)

    if name = context[:page_self_write_flow] do
      flow = flow_id(context, name)

      context =
        if ref = context[:trigger_dispatch_ref] do
          await_page_dispatch(context, ref, space, pid, &(&1["originFlowId"] == flow))
        else
          context
        end

      assert [_] = StreamState.list(flow_state(flow_id(context, name)), "flowRun")
      context
    else
      context
    end
  end

  defp ensure_trigger_dispatch_watcher(%{trigger_dispatch_ref: ref} = context), do: {ref, context}

  defp ensure_trigger_dispatch_watcher(context) do
    ref = make_ref()
    parent = self()
    handler = {:flows_steps_trigger_dispatched, ref}

    :ok =
      :telemetry.attach(
        handler,
        [:hal_c2, :flows, :trigger_dispatched],
        fn _event, _measurements, meta, _config ->
          send(parent, {:flow_trigger_dispatched, ref, meta})
        end,
        nil
      )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler) end)
    {ref, Map.put(context, :trigger_dispatch_ref, ref)}
  end

  # Waits for the page's trigger dispatch whose event `wanted?` accepts, keeping the
  # page's others for a later wait: a flow's own write back can be dispatched before
  # the edit that started it.
  defp await_page_dispatch(context, ref, space_id, page_id, wanted?) do
    deadline = System.monotonic_time(:millisecond) + 5_000
    {found, kept} = Enum.split_with(context[:page_dispatches] || [], wanted?)

    kept =
      case found do
        [_ | rest] -> rest ++ kept
        [] -> do_await_page_dispatch(ref, space_id, page_id, wanted?, kept, deadline)
      end

    Map.put(context, :page_dispatches, kept)
  end

  defp do_await_page_dispatch(ref, space_id, page_id, wanted?, kept, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:flow_trigger_dispatched, ^ref,
       %{kind: :page, space_id: ^space_id, page_id: ^page_id, event: event}} ->
        if wanted?.(event),
          do: kept,
          else: do_await_page_dispatch(ref, space_id, page_id, wanted?, kept ++ [event], deadline)

      {:flow_trigger_dispatched, ^ref, _other} ->
        do_await_page_dispatch(ref, space_id, page_id, wanted?, kept, deadline)
    after
      remaining -> flunk("the page trigger dispatch on #{page_id} did not finish")
    end
  end

  defp finish_seeded_turn(project_id, answer, user_extra) do
    thread_id = HalC2.Environment.uuid4()
    run_id = HalC2.Environment.uuid4()
    user_msg_id = "user-#{run_id}"

    :ok =
      Streams.transact(thread_id, :thread, fn state ->
        user_msg =
          Map.merge(
            %{
              "id" => user_msg_id,
              "threadId" => thread_id,
              "role" => "user",
              "text" => "Run check",
              "createdAt" => "2026-01-01T00:00:00Z"
            },
            user_extra
          )

        assistant_msg = %{
          "id" => "asst-#{run_id}",
          "threadId" => thread_id,
          "runId" => run_id,
          "role" => "assistant",
          "text" => answer,
          "createdAt" => "2026-01-01T00:00:01Z"
        }

        changes = [
          HalC2.Orchestration.upsert(state, "thread", thread_id, fn _ ->
            %{
              "id" => thread_id,
              "projectId" => project_id,
              "title" => "Check",
              "activeRunId" => run_id
            }
          end),
          HalC2.Orchestration.upsert(state, "message", user_msg_id, fn _ -> user_msg end),
          HalC2.Orchestration.upsert(state, "message", assistant_msg["id"], fn _ ->
            assistant_msg
          end),
          HalC2.Orchestration.upsert(state, "run", run_id, fn _ ->
            %{
              "id" => run_id,
              "threadId" => thread_id,
              "userMessageId" => user_msg_id,
              "status" => "running",
              "createdAt" => "2026-01-01T00:00:00Z"
            }
          end)
        ]

        {changes, :ok}
      end)

    ref = make_ref()
    parent = self()
    handler = {:flows_steps_turn_dispatched, ref}
    armed? = HalC2.Flows.Live.armed(:turn) != []

    :ok =
      :telemetry.attach(
        handler,
        [:hal_c2, :flows, :trigger_dispatched],
        fn _event, _measurements, meta, _config ->
          send(parent, {:flow_trigger_dispatched, ref, meta})
        end,
        nil
      )

    try do
      :ok = HalC2.Orchestration.TurnWriter.abandon(thread_id, run_id, "completed", nil)

      if armed? do
        receive do
          {:flow_trigger_dispatched, ^ref, %{kind: :turn, run_id: ^run_id}} -> :ok
        after
          5_000 ->
            flunk("turn trigger dispatch for run #{run_id} did not finish")
        end
      end
    after
      :telemetry.detach(handler)
    end
  end

  # --- helpers -------------------------------------------------------------------------

  # Flows run on the scenario's MC with the test node types on its catalog.
  defp ready(%{flows_ready: true} = context), do: context

  defp ready(context) do
    World.put_app_env(:flow_node_types, HalC2.Test.FlowNodes.modules())
    Mc.ensure(HalC2.Flows.Supervisor)

    context
    |> Map.put(:flows_ready, true)
    |> Map.put_new(:flows, %{})
    |> Map.put_new(:nodes, %{})
  end

  defp create(context, name) do
    context = ready(context)
    {%{"flowId" => id}, context} = World.call!(context, "flow.create", %{"name" => name})
    context |> put_in([:flows, name], id) |> Map.put(:flow, id)
  end

  defp flow_id(context, name),
    do: (context[:flows] || %{})[name] || flunk("no flow #{inspect(name)} in this scenario")

  # A flow by its name, or a plugin's by its id (`plugin:<plugin>:<flow>`).
  defp listed(_context, name), do: Enum.any?(Flows.list(), &(name in [&1["name"], &1["id"]]))

  defp flow_state(id), do: Streams.state(Flows.stream_id(id))

  defp nodes(context, name),
    do: StreamState.list(flow_state(flow_id(context, name)), "flowNode")

  defp edges(context, name) when is_binary(name) do
    id = if Map.has_key?(context.flows, name), do: context.flows[name], else: name
    StreamState.list(flow_state(id), "flowEdge")
  end

  defp node_id(context, role),
    do: context.nodes[role] || flunk("no #{role} node in this scenario")

  defp node(context, role),
    do: StreamState.get(flow_state(context.flow), "flowNode")[node_id(context, role)]

  # Places the node `role` to the right of the ones before it.
  defp add(context, role, type, config \\ %{}, extra \\ %{}) do
    payload =
      Map.merge(
        %{
          "flowId" => context.flow,
          "type" => type,
          "position" => %{"x" => map_size(context.nodes) * 300, "y" => 40},
          "config" => config
        },
        extra
      )

    {%{"nodeId" => id}, context} = World.call!(context, "flow.node.add", payload)
    put_in(context, [:nodes, role], id)
  end

  defp connect(context, {from, out}, {to, in_}) do
    World.call(context, "flow.edge.connect", %{
      "flowId" => context.flow,
      "from" => %{"nodeId" => context.nodes[from] || "not-in-the-flow", "port" => out},
      "to" => %{"nodeId" => context.nodes[to] || "not-in-the-flow", "port" => in_}
    })
  end

  defp connect!(context, from, to) do
    case connect(context, from, to) do
      {{:ok, %{"edgeId" => _}}, context} -> context
      {reply, _} -> flunk("connecting #{inspect(from)} to #{inspect(to)}: #{inspect(reply)}")
    end
  end

  # "the template's text", "the template's \"nowhere\" output", "a node that is not in
  # the flow": `{role, port}`; "first template" is the template.
  defp endpoint("a node that is not in the flow"), do: {"not in the flow", "text"}

  defp endpoint(phrase) do
    [_, role, port] = Regex.run(~r/^the ([a-z ]+)'s "?([a-z]+)"?(?: output)?$/, phrase)
    {String.replace_prefix(role, "first ", ""), port}
  end

  defp update_node(context, role, fields) do
    payload = Map.merge(%{"flowId" => context.flow, "nodeId" => node_id(context, role)}, fields)
    {_, context} = World.call!(context, "flow.node.update", payload)
    context
  end

  defp turn(context, name, on?) do
    payload = %{"flowId" => flow_id(context, name), "enabled" => on?}
    {_, context} = World.call!(context, "flow.setEnabled", payload)
    context
  end

  defp run_now(context, name, inputs \\ %{}) do
    payload = %{"flowId" => flow_id(context, name), "inputs" => inputs}
    {%{"runId" => run}, context} = World.call!(context, "flow.runNow", payload)
    Map.put(context, :run, run)
  end

  # Waits until the scenario's run satisfies `done?` (by default, until it ended).
  defp await_run(context, done? \\ &(&1["status"] in @ended)) do
    run_id = context.run

    World.await_stream(Flows.stream_id(context.flow), fn state ->
      run = StreamState.get(state, "flowRun")[run_id]
      run && done?.(run)
    end)

    context
  end

  defp run(context), do: StreamState.get(flow_state(context.flow), "flowRun")[context.run]

  defp run_node(context, role), do: run(context)["nodes"][node_id(context, role)] || %{}

  defp value(context, role, port, run \\ nil) do
    World.call(context, "flow.run.value", %{
      "flowId" => context.flow,
      "runId" => run || context.run,
      "nodeId" => node_id(context, role),
      "port" => port
    })
  end

  # The flow's runs once `count` of them ended and none is going.
  defp ended_runs(context, name, count) do
    World.await_stream(Flows.stream_id(flow_id(context, name)), fn state ->
      runs = StreamState.list(state, "flowRun")
      length(runs) >= count and Enum.all?(runs, &(&1["status"] in @ended)) and runs
    end)
  end

  defp scheduled(context, name) do
    id = flow_id(context, name)
    Enum.find(HalC2.ScheduledTasks.flow_tasks(), &(&1["flow"]["flowId"] == id))
  end

  # The flow's scheduled task once its run ended; the scheduler tells subscribers of
  # every change, so each wait is for its next one.
  defp await_task_ran(context, name) do
    case scheduled(context, name) do
      %{"runCount" => n, "lastRunStatus" => status} = task when n > 0 and status != "running" ->
        task

      _ ->
        assert_receive {:hal_c2_scheduled_tasks, _, _}, 10_000
        await_task_ran(context, name)
    end
  end

  defp ok({:ok, at, _offset}), do: {:ok, at}
  defp ok(other), do: other

  defp mention do
    %{
      "type" => "app_mention",
      "channel" => "CPLAN",
      "user" => "UDANA",
      "text" => "<@UHAL> what shipped?",
      "ts" => "1700000200.000001"
    }
  end

  # Delivers each event and waits until the MC handled them all: the socket reads them
  # before the ping behind them, and each runs in a `HalC2.Slack.Tasks` child.
  defp deliver(context, events) do
    FakeSlack.hello(true, self())
    Enum.each(events, &FakeSlack.event/1)
    FakeSlack.ping()
    assert_receive :fake_slack_pong, 10_000

    refs = for pid <- Task.Supervisor.children(HalC2.Slack.Tasks), do: Process.monitor(pid)

    for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _}, 30_000)
    context
  end

  defp agent_thread(%{agent_thread: true} = context), do: context

  defp agent_thread(context) do
    context
    |> World.providers()
    |> World.create_project("shop")
    |> World.create_thread("agent", "shop")
    |> Map.put(:agent_thread, true)
  end

  defp page_id(space, title) do
    state = Streams.state(HalC2.Space.stream_id(space))

    (Enum.find(StreamState.list(state, "page"), &(&1["title"] == title)) ||
       flunk("no page #{inspect(title)}"))["id"]
  end
end
