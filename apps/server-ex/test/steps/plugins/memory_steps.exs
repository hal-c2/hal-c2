defmodule HalC2.Steps.Plugins.Memory do
  @moduledoc """
  Steps for `features/plugins/memory.feature`, on the real package in the repository's
  `plugins/memory`, copied into the MC's plugins directory as a user would install it.

  What an agent does in its turn reaches the plugin as the MC's turn feed sends it
  (`HalC2.Plugins.observe/1`): a thread's turn starts when it is created, and each
  tool it "calls" is a `turn.item` of that turn. The agents' memory tools are called
  through HAL-C2's MCP server as the thread's agent would; what the Memory page shows
  is the plugin's `memory` topic, watched from the start, and what the user does on it
  goes through `plugins.call`. A turn where the agent "answers a message" is a real one:
  it runs on the fake Codex or Claude, and the MC's own feed tells the plugin of it.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Flows
  alias HalC2.Flows.Run
  alias HalC2.Orchestration
  alias HalC2.Orchestration.TurnWriter
  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Streams
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @id "memory"
  @flow_id "plugin:memory:memory"
  @package Path.expand("../../../../../plugins/memory", __DIR__)
  @on %{
    "codex" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
    "claudeAgent" => %{"instanceId" => "claudeAgent", "model" => "claude-sonnet-5-5"}
  }

  # --- background ------------------------------------------------------------------------

  step "an MC running the memory plugin", context do
    dir = Path.join([context.mc.home, "plugins", @id])
    File.mkdir_p!(Path.dirname(dir))
    File.cp_r!(@package, dir)

    context = context |> Fixtures.ensure() |> Fixtures.rescan()
    Mc.ensure(HalC2.Mcp)
    accepted = Enum.map(Fixtures.entry(@id)["permissions"], & &1["id"])

    {_, context} =
      World.call!(context, "plugins.enable", %{"id" => @id, "acceptPermissions" => accepted})

    assert %{"status" => "running"} = Fixtures.entry(@id)
    watch(context)
  end

  step "a project {string} whose remote is {string}", %{args: [title, url]} = context do
    context = World.create_project(context, title)
    World.git!(World.project(context, title).root, ["remote", "add", "origin", url])
    context
  end

  step "a project {string} without a remote", %{args: [title]} = context do
    World.create_project(context, title)
  end

  # --- threads and what their agents did -------------------------------------------------

  step "a Codex thread {string} in {string}", %{args: [title, project]} = context do
    started(context, title, project, "codex")
  end

  step "a Codex thread {string} and a Claude thread {string} in {string}",
       %{args: [codex, claude, project]} = context do
    context
    |> started(codex, project, "codex")
    |> started(claude, project, "claudeAgent")
  end

  step "Codex threads {string} in {string} and {string} in {string}",
       %{args: [a, in_a, b, in_b]} = context do
    context |> started(a, in_a, "codex") |> started(b, in_b, "codex")
  end

  step "Codex threads {string} in {string}, {string} in {string} and {string} in {string}",
       %{args: [a, in_a, b, in_b, c, in_c]} = context do
    context |> started(a, in_a, "codex") |> started(b, in_b, "codex") |> started(c, in_c, "codex")
  end

  step "a Codex thread {string} in {string} whose agent called {string}",
       %{args: [title, project, tool]} = context do
    context |> started(title, project, "codex") |> called(title, tool)
  end

  step "a Codex thread {string} in {string} whose turn started before the memory plugin heard of it",
       %{args: [title, project]} = context do
    create(context, title, project, "codex")
  end

  # The turn ended before the plugin ran: it is in the thread's history, and the plugin
  # heard nothing of it.
  step "a Codex thread {string} in {string} whose earlier turn called {string} while the memory plugin was off",
       %{args: [title, project, tool]} = context do
    context |> create(title, project, "codex") |> ended_turn(title, tool)
  end

  # More turns than one page of the thread's history holds, the one that took in
  # outside content the oldest.
  step "a Codex thread {string} in {string} that ran {int} turns while the memory plugin was off, the first calling {string}",
       %{args: [title, project, turns, tool]} = context do
    context = context |> create(title, project, "codex") |> ended_turn(title, tool)
    Enum.reduce(2..turns//1, context, fn _, context -> ended_turn(context, title, nil) end)
  end

  # Past the 500 turns the plugin reads back: none of them took in anything, so only the
  # length of the history makes the thread propose.
  step "a Codex thread {string} in {string} that ran {int} turns while the memory plugin was off, none taking in outside content",
       %{args: [title, project, turns]} = context do
    context = create(context, title, project, "codex")
    Enum.reduce(1..turns//1, context, fn _, context -> ended_turn(context, title, nil) end)
  end

  # A thread the agent in `parent` delegated (`delegate_task`, or a provider's own
  # subagent): its lineage names `parent`, and its first turn starts.
  step "the agent in {string} delegated a Codex thread {string}",
       %{args: [parent, title]} = context do
    context |> delegated(parent, title) |> turn(title, true)
  end

  step "the agent in {string} delegated a Codex thread {string} whose turn has not started",
       %{args: [parent, title]} = context do
    delegated(context, parent, title)
  end

  # A turn that brought nothing in, then one that called `tool`; both are in the thread's
  # history, for a fork to be taken from after either.
  step "a Codex thread {string} in {string} that ran a turn, then one calling {string}, while the memory plugin was off",
       %{args: [title, project, tool]} = context do
    context
    |> create(title, project, "codex")
    |> ended_turn(title, nil)
    |> ended_turn(title, tool)
  end

  # The turn the plugin heard start ends, so a fork can be taken after it.
  step "the first turn in {string} ends", %{args: [title]} = context do
    World.add_run(context, title, "completed", nil, %{"id" => context.runs[title]})
  end

  step "the user forks {string} into {string}", %{args: [source, title]} = context do
    forked(context, source, title, %{})
  end

  step "the user forks {string} into {string} from its first turn",
       %{args: [source, title]} = context do
    [first | _] = World.runs(context, source)
    point = %{"type" => "run", "runId" => first["id"]}
    forked(context, source, title, %{"sourcePoint" => point})
  end

  step "the user deletes the thread {string}", %{args: [title]} = context do
    id = World.thread_id(context, title)
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => id})
    World.await_row(id, & &1["deletedAt"])
    context
  end

  step "the fork {string} is merged back into {string}", %{args: [fork, target]} = context do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.merge_back",
        "createdBy" => "user",
        "sourceThreadId" => World.thread_id(context, fork),
        "targetThreadId" => World.thread_id(context, target),
        "sourcePoint" => %{"type" => "latest_stable"}
      })

    context
  end

  step "a turn in {string} called {string} while the memory plugin was off",
       %{args: [title, tool]} = context do
    ended_turn(context, title, tool)
  end

  # As a rewind leaves the turn (`HalC2.Orchestration.Rollback`): dropped from the
  # conversation, kept in the store. The turns here have no provider session to rewind.
  step "{string} is rewound past its last turn", %{args: [title]} = context do
    run = List.last(World.runs(context, title))
    at = run["completedAt"]
    World.add_run(context, title, "rolled_back", at, Map.merge(run, %{"status" => "rolled_back"}))
  end

  step "the agent in {string} answers a message", %{args: [title]} = context do
    answered(context, title, %{})
  end

  # The thread ran on another provider, so Claude is handed its transcript.
  step "the agent in {string} answers a message on Claude", %{args: [title]} = context do
    context
    |> put_in([:instances, title], "claudeAgent")
    |> answered(title, %{"modelSelection" => @on["claudeAgent"]})
  end

  # Codex's own web search (an ACP `fetch` alike): the item says what it is, and names
  # no tool.
  step "the agent in {string} searches the web with its provider's own search",
       %{args: [title]} = context do
    called(context, title, nil)
  end

  step "a Codex thread {string} in {string} whose earlier turn searched the web with its provider's own search while the memory plugin was off",
       %{args: [title, project]} = context do
    context |> create(title, project, "codex") |> ended_turn(title, :web_search)
  end

  step "the agent in {string} calls {string}", %{args: [title, tool]} = context do
    called(context, title, tool)
  end

  step "the agent in {string} starts a new conversation", %{args: [title]} = context do
    turn(context, title, true)
  end

  step "the agent in {string} continues its conversation", %{args: [title]} = context do
    turn(context, title, false)
  end

  # --- the agents' memory tools ----------------------------------------------------------

  step "the agent in {string} has the memory tools search, open, read, create, add observations and delete",
       %{args: [title]} = context do
    result = mcp(context, title, "tools/list", %{})
    names = for %{"name" => "memory_" <> _ = name} <- result["tools"], do: name

    assert Enum.sort(names) ==
             ~w(memory_add_observations memory_create memory_delete memory_open memory_read memory_search)

    context
  end

  step "the agent in {string} remembers that {string} {string}",
       %{args: [title, entity, fact]} = context do
    remember(context, title, entity, fact, %{})
  end

  step "the agent in {string} remembers for the user that {string} {string}",
       %{args: [title, entity, fact]} = context do
    remember(context, title, entity, fact, %{"scope" => "user"})
  end

  step "the agent in {string} remembered that {string} {string}",
       %{args: [title, entity, fact]} = context do
    context = remember(context, title, entity, fact, %{})
    assert %{"created" => [^entity]} = answer!(context)
    context
  end

  step "the agent in {string} adds {string} to {string}",
       %{args: [title, fact, entity]} = context do
    tool(context, title, "memory_add_observations", %{
      "observations" => [%{"entity" => entity, "contents" => [fact]}]
    })
  end

  step "the agent in {string} deletes {string} from memory", %{args: [title, entity]} = context do
    context = tool(context, title, "memory_delete", %{"entities" => [entity]})
    assert %{"deleted" => 1} = answer!(context)
    context
  end

  step "the agent in {string} searches memory for {string}", %{args: [title, query]} = context do
    tool(context, title, "memory_search", %{"query" => query})
  end

  step "it finds {string} holding {string}", %{args: [entity, fact]} = context do
    holding(context, answer!(context), entity, fact)
  end

  step "the agent in {string} finds {string} holding {string}",
       %{args: [title, entity, fact]} = context do
    context = open(context, title, entity)
    holding(context, answer!(context), entity, fact)
  end

  step "the agent in {string} finds {string} in memory", %{args: [title, entity]} = context do
    context = open(context, title, entity)
    assert [_] = answer!(context)["entities"]
    context
  end

  step "the agent in {string} does not find {string} in memory",
       %{args: [title, entity]} = context do
    context = open(context, title, entity)
    assert answer!(context)["entities"] == []
    context
  end

  step "the agent in {string} finds {string} in memory without {string}",
       %{args: [title, entity, fact]} = context do
    context = open(context, title, entity)
    assert [%{"observations" => observations}] = answer!(context)["entities"]
    refute Enum.any?(observations, &(&1["content"] == fact))
    context
  end

  step "that was written by the agent of {string} on {string}, trusted as {string}",
       %{args: [title, provider, tier]} = context do
    assert %{"threadTitle" => ^title, "provider" => ^provider, "tier" => ^tier} = context.found
    context
  end

  step "that was written in a thread titled {string}", %{args: [title]} = context do
    assert %{"threadTitle" => ^title} = context.found
    context
  end

  step "memory tells the agent {string}", %{args: [message]} = context do
    assert context.tool_result["isError"] == true, inspect(context.tool_result)
    assert inspect(context.tool_result) =~ message
    context
  end

  step "the agent is told its change waits for the user", context do
    assert %{"pending" => "p" <> _, "message" => message} = answer!(context)
    assert message =~ "Memory page"
    context
  end

  step "the agent is told its change waits for the user because it called {string}",
       %{args: [tool]} = context do
    assert %{"pending" => "p" <> _, "message" => message} = answer!(context)
    assert message =~ "(it called #{tool})"
    context
  end

  step "the agent is told its change waits for the user because it ran more turns than the memory plugin reads back",
       context do
    assert %{"pending" => "p" <> _, "message" => message} = answer!(context)
    assert message =~ "(it ran more turns than the memory plugin reads back)"
    context
  end

  step "the agent is told its change waits for the user because the thread that delegated it took in outside content",
       context do
    assert %{"pending" => "p" <> _, "message" => message} = answer!(context)
    assert message =~ "(the thread that delegated it took in outside content)"
    context
  end

  step "the agent is told its change waits for the user because the conversation it was forked from took in outside content",
       context do
    assert %{"pending" => "p" <> _, "message" => message} = answer!(context)
    assert message =~ "(the conversation it was forked from took in outside content)"
    context
  end

  step "the agent is told its change waits for the user because a fork merged back into it took in outside content",
       context do
    assert %{"pending" => "p" <> _, "message" => message} = answer!(context)
    assert message =~ "(a fork merged back into it took in outside content)"
    context
  end

  step "the agent is told its change waits for the user because the plugin cannot judge a fork merged back into it",
       context do
    assert %{"pending" => "p" <> _, "message" => message} = answer!(context)
    assert message =~ "(the memory plugin cannot judge a fork merged back into it)"
    context
  end

  step "the agent is told its change waits for the user because the conversation it was forked from is no longer here",
       context do
    assert %{"pending" => "p" <> _, "message" => message} = answer!(context)
    assert message =~ "(the conversation it was forked from is no longer here to judge)"
    context
  end

  step "the agent is told a secret was redacted", context do
    assert answer!(context)["redacted"] =~ "1 secret"
    context
  end

  step "the agent in {string} is told memory is held when it searches memory",
       %{args: [title]} = context do
    context = tool(context, title, "memory_search", %{"query" => "auth"})
    assert context.tool_result["isError"] == true, inspect(context.tool_result)
    assert inspect(context.tool_result) =~ "Memory is held"
    context
  end

  step "the agent in {string} searches memory and finds it empty", %{args: [title]} = context do
    context = tool(context, title, "memory_read", %{})
    assert %{"entities" => [], "relations" => []} = answer!(context)
    context
  end

  # --- the Memory page -------------------------------------------------------------------

  step "the Memory page has a proposal from {string} to remember {string}",
       %{args: [title, fact]} = context do
    {_, context} =
      topic(context, fn summary ->
        Enum.any?(summary["pending"], fn p ->
          p["by"]["threadTitle"] == title and inspect(p["input"]) =~ fact and
            p["by"]["tier"] == "untrusted-external" and is_binary(p["reason"])
        end)
      end)

    context
  end

  step "the Memory page has no proposals", context do
    {_, context} = topic(context, &(&1["pending"] == []))
    context
  end

  step "the user approves the proposal on the Memory page", context do
    {summary, context} = topic(context, &match?([_], &1["pending"]))
    [%{"id" => id}] = summary["pending"]
    {_, context} = page(context, "approve", %{"id" => id})
    context
  end

  step "the user rejects the proposal on the Memory page", context do
    {summary, context} = topic(context, &match?([_], &1["pending"]))
    [%{"id" => id}] = summary["pending"]
    {_, context} = page(context, "reject", %{"id" => id})
    context
  end

  step "the user changes that fact to {string} on the Memory page",
       %{args: [content]} = context do
    {key, observation, context} = fact(context, context.remembered)

    {_, context} =
      page(context, "edit", %{"key" => key, "id" => observation, "content" => content})

    context
  end

  step "the user deletes the fact {string} on the Memory page", %{args: [content]} = context do
    {key, observation, context} = fact(context, content)
    {_, context} = page(context, "delete", %{"key" => key, "observations" => [observation]})
    context
  end

  step "the user forgets the memory of {string} on the Memory page", %{args: [title]} = context do
    {key, context} = scope_key(context, title)
    {_, context} = page(context, "forget", %{"key" => key})
    context
  end

  step "the Memory page lists only the user's memory", context do
    {_, context} = topic(context, &match?([%{"key" => "user"}], &1["scopes"]))
    context
  end

  step "the Memory page says memory is held", context do
    {_, context} = topic(context, &is_binary(&1["held"]))
    context
  end

  step "the user starts afresh on the Memory page", context do
    {reply, context} = page(context, "startAfresh", %{})
    Map.put(context, :kept_as, reply["keptAs"])
  end

  step "the unreadable file is kept beside the new memory", context do
    assert "memory.json.unreadable-" <> _ = context.kept_as
    assert File.read!(Path.join(data_dir(), context.kept_as)) == "not memory"
    {_, context} = topic(context, &(&1["held"] == nil))
    context
  end

  # --- keeping it ------------------------------------------------------------------------

  step "the memory plugin restarts", context do
    {_, context} = World.call!(context, "plugins.restart", %{"id" => @id})
    assert %{"status" => "running"} = Fixtures.entry(@id)
    context
  end

  step "the memory plugin's file holds something that is not memory", context do
    File.write!(Path.join(data_dir(), "memory.json"), "not memory")
    context
  end

  # --- shipped turn-to-memory flow -------------------------------------------------------

  step "flows start for the memory plugin", context do
    boot_memory_flow(context)
  end

  step "the memory plugin's turn-to-memory flow is installed and turned off", context do
    flow = StreamState.get(Streams.state(Flows.index()), "flow")[@flow_id]
    assert is_map(flow)
    assert flow["enabled"] == false
    assert get_in(flow, ["owner", "pluginId"]) == @id
    context
  end

  step "the flow node catalog includes {string}, {string}, {string} and {string}",
       %{args: [a, b, c, d]} = context do
    {%{"nodeTypes" => types}, context} = World.call!(context, "flow.nodeTypes", %{})
    names = Enum.map(types, & &1["type"])

    for expected <- [a, b, c, d] do
      assert expected in names, "expected #{expected} in #{inspect(names)}"
    end

    context
  end

  # The engine and the FlowInputPort contract read `optional`; a port without it is
  # never required, so a memory.save with no candidate wired would run.
  step "every input of the memory node types says whether it is optional", context do
    {%{"nodeTypes" => types}, context} = World.call!(context, "flow.nodeTypes", %{})
    memory = Enum.filter(types, &(&1["pluginId"] == @id))
    assert memory != []

    for type <- memory, port <- type["inputs"] do
      assert is_boolean(port["optional"]), "#{type["type"]}.#{port["id"]}: #{inspect(port)}"
    end

    save = Enum.find(memory, &(&1["type"] == "memory.save"))
    assert [%{"id" => "candidate", "optional" => false}] = save["inputs"]
    context
  end

  step "the user runs a flow whose {string} node has nothing connected",
       %{args: [type]} = context do
    {%{"flowId" => flow_id}, context} = World.call!(context, "flow.create", %{"name" => "Loose"})

    for node_type <- ["trigger.manual", type] do
      World.call!(context, "flow.node.add", %{
        "flowId" => flow_id,
        "type" => node_type,
        "position" => %{"x" => 0, "y" => 0}
      })
    end

    {%{"runId" => run_id}, context} = World.call!(context, "flow.runNow", %{"flowId" => flow_id})
    Map.merge(context, %{loose_flow: flow_id, flow_run_id: run_id})
  end

  step "the run of that flow fails with {string}", %{args: [message]} = context do
    run =
      World.await_stream(Flows.stream_id(context.loose_flow), fn state ->
        run = StreamState.get(state, "flowRun")[context.flow_run_id]
        if run && run["status"] in ~w(completed failed cancelled), do: run
      end)

    assert run["status"] == "failed"
    assert Enum.any?(Map.values(run["nodes"]), &(&1["error"] == message)), inspect(run)
    context
  end

  step "a Codex thread {string} that belongs to no project", %{args: [title]} = context do
    # A thread is made in a project; this one then names none, as an older row may.
    context = started(context, title, "api", "codex")
    thread_id = World.thread_id(context, title)

    :ok =
      Streams.transact(thread_id, :thread, fn state ->
        thread = StreamState.get(state, "thread")[thread_id]

        {[
           Orchestration.upsert(state, "thread", thread_id, fn _ ->
             Map.delete(thread, "projectId")
           end)
         ], :ok}
      end)

    context
  end

  step "the turn-to-memory flow run completes with the proposal skipped, saying the thread has no project memory",
       context do
    run = await_completed_run(context[:flow_run_id])
    assert get_in(run, ["nodes", "proposal", "status"]) == "skipped"
    assert get_in(run, ["nodes", "save", "status"]) == "skipped"
    assert get_in(run, ["nodes", "extract", "preview"]) =~ "no project memory"
    context
  end

  step "the memory plugin's turn-to-memory flow is on", context do
    context = boot_memory_flow(context)

    {_, context} =
      World.call!(context, "flow.setEnabled", %{"flowId" => @flow_id, "enabled" => true})

    context
  end

  step "the turn in {string} finishes with {string}", %{args: [title, text]} = context do
    thread_id = World.thread_id(context, title)
    run_id = context.runs[title]
    user_msg_id = "user-#{run_id}"
    assistant_msg_id = "asst-#{run_id}"

    :ok =
      Streams.transact(thread_id, :thread, fn state ->
        thread = StreamState.get(state, "thread")[thread_id] || %{"id" => thread_id}

        changes = [
          Orchestration.upsert(state, "thread", thread_id, fn _ ->
            Map.put(thread, "activeRunId", run_id)
          end),
          Orchestration.upsert(state, "message", user_msg_id, fn _ ->
            %{
              "id" => user_msg_id,
              "threadId" => thread_id,
              "role" => "user",
              "text" => "Finish work",
              "createdAt" => "2026-01-01T00:00:00Z"
            }
          end),
          Orchestration.upsert(state, "message", assistant_msg_id, fn _ ->
            %{
              "id" => assistant_msg_id,
              "threadId" => thread_id,
              "runId" => run_id,
              "role" => "assistant",
              "text" => text,
              "createdAt" => "2026-01-01T00:00:01Z"
            }
          end),
          Orchestration.upsert(state, "run", run_id, fn _ ->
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

    :ok = TurnWriter.abandon(thread_id, run_id, "completed", nil)
    Map.put(context, :turn_text, text)
  end

  step "the turn-to-memory flow pauses on a proposal mentioning {string}",
       %{args: [expected]} = context do
    run = await_waiting_proposal()
    proposal_text = get_in(run, ["nodes", "proposal", "proposal"]) || ""
    assert proposal_text =~ expected, "expected #{inspect(expected)} in #{inspect(proposal_text)}"
    Map.put(context, :flow_run_id, run["id"])
  end

  step "the turn-to-memory flow pauses on a proposal mentioning {string} without {string}",
       %{args: [expected, forbidden]} = context do
    run = await_waiting_proposal()
    proposal_text = get_in(run, ["nodes", "proposal", "proposal"]) || ""
    assert proposal_text =~ expected, "expected #{inspect(expected)} in #{inspect(proposal_text)}"

    refute proposal_text =~ forbidden,
           "did not expect #{inspect(forbidden)} in #{inspect(proposal_text)}"

    Map.put(context, :flow_run_id, run["id"])
  end

  step "the user approves the turn-to-memory flow's proposal", context do
    decide_memory_proposal(context, "approved")
  end

  step "the user rejects the turn-to-memory flow's proposal", context do
    decide_memory_proposal(context, "rejected")
  end

  step "the memory plugin's turn-to-memory flow is on, set to apply its proposal without asking",
       context do
    context = boot_memory_flow(context)

    # The plugin's flow is listed before its nodes are written to the flow's stream.
    World.await_stream(Flows.stream_id(@flow_id), fn state ->
      Map.has_key?(StreamState.get(state, "flowNode"), "proposal")
    end)

    {_, context} =
      World.call!(context, "flow.node.update", %{
        "flowId" => @flow_id,
        "nodeId" => "proposal",
        "config" => %{"text" => "{{summary}}", "apply" => true}
      })

    {_, context} =
      World.call!(context, "flow.setEnabled", %{"flowId" => @flow_id, "enabled" => true})

    context
  end

  # Nor the candidate found in it, which says what the turn said.
  step "the turn-to-memory flow's run keeps none of the turn's text", context do
    run_id = context.flow_run_id
    outputs = Flows.State.outputs(@flow_id, run_id)
    kept = JSON.encode!([outputs, Flows.State.checkpoint(@flow_id, run_id)])

    assert outputs["extract"]["candidate"]["kept"] == false, "the run kept its candidate"
    refute kept =~ "auth-service", "the run kept its candidate"
    refute kept =~ context.turn_text, "the run kept the turn's text"
    context
  end

  step "the turn-to-memory flow run fails with {string}", %{args: [message]} = context do
    run =
      World.await_stream(Flows.stream_id(@flow_id), fn state ->
        run = StreamState.get(state, "flowRun")[context.flow_run_id]
        if run && run["status"] in ~w(completed failed cancelled), do: run
      end)

    assert run["status"] == "failed", inspect(run)
    assert get_in(run, ["nodes", "save", "error"]) == message, inspect(run)
    context
  end

  step "the turn-to-memory flow run completes", context do
    run = await_completed_run(context[:flow_run_id])
    assert run["status"] == "completed"
    Map.put(context, :flow_run_id, run["id"])
  end

  # The shipped flow's Extract memories, run as a flow's run runs it, on a turn that
  # ended before: a thread deleted meanwhile is deterministic here, where the live
  # flow would race the deletion.
  step "Extract memories reads the turn in {string}", %{args: [title]} = context do
    thread_id = World.thread_id(context, title)

    inputs = %{
      "event" => %{"runId" => context.runs[title], "threadId" => thread_id},
      "thread" => %{"threadId" => thread_id}
    }

    ctx = %{flow_id: @flow_id, run_id: "run-extract", node_id: "extract", owner: nil}
    Map.put(context, :extracted, Flows.NodeTypes.run("memory.extract", inputs, %{}, ctx))
  end

  step "it skips the turn, saying {string} was deleted", %{args: [title]} = context do
    reason = "#{World.thread_id(context, title)} was deleted."
    assert {:ok, %{"skipped" => %{"reason" => ^reason}}} = context.extracted
    context
  end

  step "the turn-to-memory flow run completes with the proposal skipped", context do
    run = await_completed_run(context[:flow_run_id])
    assert run["status"] == "completed"
    assert get_in(run, ["nodes", "proposal", "status"]) == "skipped"
    assert get_in(run, ["nodes", "save", "status"]) == "skipped"
    Map.put(context, :flow_run_id, run["id"])
  end

  # --- helpers ---------------------------------------------------------------------------

  defp create(context, title, project, instance) do
    context =
      World.create_thread(context, title, project, %{"modelSelection" => @on[instance]})

    Map.update(context, :instances, %{title => instance}, &Map.put(&1, title, instance))
  end

  defp forked(context, source, title, fields) do
    context = World.fork_thread(context, source, title, fields)
    lineage = World.thread(context, title)["lineage"]
    assert lineage["relationshipToParent"] == "fork"
    assert lineage["parentThreadId"] == World.thread_id(context, source)
    put_in(context, [:instances, title], "codex")
  end

  defp delegated(context, parent, title) do
    context = create(context, title, nil, "codex")

    lineage = %{
      "parentThreadId" => World.thread_id(context, parent),
      "relationshipToParent" => "subagent"
    }

    id = World.thread_id(context, title)
    World.put_entity(context, title, "thread", id, %{"s" => %{"lineage" => lineage}})
  end

  # A real turn, on the fake CLIs: the MC's own turn feed tells the plugin it started.
  defp answered(context, title, fields) do
    before = MapSet.new(World.runs(context, title), & &1["id"])
    context = World.send_turn(context, title, "Go on", fields)
    ended = &(&1["id"] not in before and &1["status"] in ~w(completed failed interrupted))

    state =
      World.await_state(context, title, fn state ->
        state |> StreamState.list("run") |> Enum.any?(ended)
      end)

    run = state |> StreamState.list("run") |> Enum.find(ended)
    assert run["status"] == "completed", inspect(run)
    Map.update(context, :runs, %{title => run["id"]}, &Map.put(&1, title, run["id"]))
  end

  # A turn of the thread that ended, calling `tool` (or nothing) on the way, that the
  # plugin did not hear.
  defp ended_turn(context, title, tool) do
    run = "run-#{System.unique_integer([:positive])}"
    context = World.add_run(context, title, "completed", nil, %{"id" => run})

    if tool do
      item = "turn-item:#{run}:fetch"

      named =
        if tool == :web_search,
          do: %{"type" => "web_search", "patterns" => ["auth tokens"]},
          else: %{"type" => "dynamic_tool_call", "toolName" => tool}

      World.put_entity(context, title, "turn-item", item, %{
        "s" =>
          Map.merge(named, %{
            "id" => item,
            "threadId" => World.thread_id(context, title),
            "runId" => run,
            "ordinal" => HalC2.Orchestration.next_ordinal(World.state(context, title)),
            "status" => "completed"
          })
      })
    else
      context
    end
  end

  # A thread whose first turn the plugin heard start.
  defp started(context, title, project, instance) do
    context |> create(title, project, instance) |> turn(title, true)
  end

  defp turn(context, title, new?) do
    run = "run-#{System.unique_integer([:positive])}"
    on = @on[context.instances[title]]

    :ok =
      HalC2.Plugins.observe(%{
        "type" => "turn.started",
        "threadId" => World.thread_id(context, title),
        "runId" => run,
        "instanceId" => on["instanceId"],
        "provider" => on["instanceId"],
        "model" => on["model"],
        "newConversation" => new?
      })

    Map.update(context, :runs, %{title => run}, &Map.put(&1, title, run))
  end

  defp called(context, title, tool) do
    :ok =
      HalC2.Plugins.observe(%{
        "type" => "turn.item",
        "threadId" => World.thread_id(context, title),
        "runId" => context.runs[title],
        "provider" => context.instances[title],
        "itemId" => "item-#{System.unique_integer([:positive])}",
        "itemType" => if(tool, do: "dynamic_tool_call", else: "web_search"),
        "tool" => tool,
        "status" => "completed"
      })

    context
  end

  defp remember(context, title, entity, fact, extra) do
    context
    |> tool(
      title,
      "memory_create",
      Map.merge(
        %{"entities" => [%{"name" => entity, "type" => "service", "observations" => [fact]}]},
        extra
      )
    )
    |> Map.put(:remembered, fact)
  end

  defp open(context, title, entity),
    do: tool(context, title, "memory_open", %{"names" => [entity]})

  defp holding(context, answer, entity, fact) do
    found =
      for %{"name" => ^entity, "observations" => observations} <- answer["entities"],
          %{"content" => ^fact} = observation <- observations,
          do: observation

    assert [observation | _] = found, "no #{inspect(fact)} in #{inspect(answer)}"
    Map.put(context, :found, observation)
  end

  defp mcp(context, title, method, params) do
    %{authorization: auth} =
      HalC2.Mcp.server(World.thread_id(context, title), context.instances[title])

    body = JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})
    {200, %{"result" => result}} = HalC2.Mcp.handle(auth, body)
    result
  end

  defp tool(context, title, name, arguments) do
    result = mcp(context, title, "tools/call", %{"name" => name, "arguments" => arguments})
    Map.put(context, :tool_result, result)
  end

  defp answer!(context) do
    assert context.tool_result["isError"] != true, inspect(context.tool_result)
    context.tool_result["structuredContent"]
  end

  defp page(context, method, input),
    do: World.call!(context, "plugins.call", %{"id" => @id, "method" => method, "input" => input})

  defp scope_key(context, title) do
    {summary, context} =
      topic(context, fn s -> Enum.any?(s["scopes"], &(&1["title"] == title)) end)

    {Enum.find(summary["scopes"], &(&1["title"] == title))["key"], context}
  end

  # The scope and id of the observation whose content is `content`, as the page finds it
  # by opening each scope.
  defp fact(context, content) do
    # The user's scope is always listed, so wait for one that holds a fact.
    {summary, context} =
      topic(context, fn s -> Enum.any?(s["scopes"], &(&1["observations"] > 0)) end)

    Enum.find_value(summary["scopes"], fn %{"key" => key} ->
      {view, _} = page(context, "scope", %{"key" => key})

      Enum.find_value(view["entities"], fn entity ->
        Enum.find_value(entity["observations"], &(&1["content"] == content && {key, &1["id"]}))
      end)
    end)
    |> case do
      {key, id} -> {key, id, context}
      nil -> flunk("the Memory page shows no fact #{inspect(content)}")
    end
  end

  defp data_dir, do: HalC2.Plugins.Host.data_dir(@id)

  defp watch(context) do
    sub = System.unique_integer([:positive])

    shape = %{
      "type" => "plugin",
      "environment" => context.mc.environment,
      "id" => @id,
      "topic" => "memory"
    }

    client = context |> World.client(@id) |> Mc.sub(sub, shape)

    context
    |> World.put_client(@id, client)
    |> Map.put(:watched, {sub, nil})
  end

  # Waits for the topic's value to satisfy `fun`; returns `{value, context}`.
  defp topic(context, fun) do
    {sub, last} = context.watched
    fun = &(is_map(&1) and fun.(&1))

    if last && fun.(last) do
      {last, context}
    else
      {frame, client} =
        Mc.await(
          World.client(context, @id),
          &(&1["t"] == "plugin" and &1["id"] == sub and fun.(&1["value"])),
          15_000
        )

      value = frame["value"]

      {value,
       context
       |> World.put_client(@id, client)
       |> Map.put(:watched, {sub, value})}
    end
  end

  defp boot_memory_flow(context) do
    Mc.ensure(HalC2.Flows.Supervisor)

    World.await_stream(Flows.index(), fn state ->
      Map.has_key?(StreamState.get(state, "flow"), @flow_id)
    end)

    context
  end

  defp await_waiting_proposal do
    World.await_stream(Flows.stream_id(@flow_id), fn state ->
      state
      |> StreamState.get("flowRun")
      |> Map.values()
      |> Enum.find(&Run.proposal_waits?/1)
    end)
  end

  defp await_completed_run(run_id) do
    World.await_stream(Flows.stream_id(@flow_id), fn state ->
      runs = StreamState.get(state, "flowRun")

      if run_id do
        run = runs[run_id]
        if run && run["status"] == "completed", do: run
      else
        Enum.find(Map.values(runs), &(&1["status"] == "completed"))
      end
    end)
  end

  defp decide_memory_proposal(context, decision) do
    {_, context} =
      World.call!(context, "flow.run.decide", %{
        "flowId" => @flow_id,
        "runId" => context.flow_run_id,
        "nodeId" => "proposal",
        "decision" => decision
      })

    context
  end
end
