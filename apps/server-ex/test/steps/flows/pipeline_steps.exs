defmodule HalC2.Steps.Flows.Pipeline do
  @moduledoc """
  Steps for the plugin flows Rule "Agent pipelines share their nodes": the shared node
  types agent pipelines are built from (`HalC2.Flows.Nodes.Proposal` and the rest).

  The agent runs on the fake Codex, which answers "say X" with X, so a flow's prompt
  template is `say {{text}}` and a run's `text` input is what the agent says. `gh` is
  `test/support/fake_gh.py`.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.{Flows, StreamState, Streams}
  alias HalC2.Flows.Run
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @ended ~w(completed failed cancelled)

  # --- proposals -------------------------------------------------------------------------

  step "a flow whose agent node feeds a proposal", context do
    agent_proposal(context, %{})
  end

  step "a flow whose proposal node applies what is proposed", context do
    agent_proposal(context, %{"apply" => true})
  end

  step "the agent proposes {string}", %{args: [text]} = context do
    context
    |> run_now(%{"text" => text})
    |> await_run(&(Run.proposal_waits?(&1) or &1["status"] in @ended))
  end

  step "the run still waits on the proposal {string}", %{args: [text]} = context do
    proposal = node_id(context, "proposal")

    context =
      await_run(context, fn run ->
        Run.proposal_waits?(run) and run["nodes"][proposal]["proposal"] == text
      end)

    # The flow's Live took the run up again, once the flows' boot step has started
    # their Lives (in a continue, which its state call waits behind): it runs it.
    for {{HalC2.Flows.Boot, :start}, pid, _, _} <- Supervisor.which_children(Flows.Supervisor),
        do: :sys.get_state(pid)

    # It waits there, having given up the flow's turn (`HalC2.Flows.Live.waits/2`).
    assert [{live, _}] = Registry.lookup(HalC2.Flows.Registry, context.flow)
    live = :sys.get_state(live)

    assert match?(%{run_id: run} when run == context.run, live.running) or
             Map.has_key?(live.parked, context.run)

    context
  end

  step "a run waiting on the proposal {string}", %{args: [text]} = context do
    context
    |> proposals()
    |> run_now(%{"text" => text})
    |> await_run(&Run.proposal_waits?/1)
  end

  step "a flow that proposes what it is given", context do
    proposals(context)
  end

  step "it runs for {string} and for {string}", %{args: texts} = context do
    runs = for text <- texts, do: run_now(context, %{"text" => text}).run
    Map.put(context, :proposal_runs, runs)
  end

  # The second run is not queued behind the first: each reaches its proposal while the
  # other still waits on its own.
  step "both runs wait on their proposals at once", context do
    [first, second] = context.proposal_runs
    proposal = node_id(context, "proposal")

    World.await_stream(Flows.stream_id(context.flow), fn state ->
      runs = StreamState.get(state, "flowRun")
      Enum.all?([first, second], &(runs[&1] && Run.proposal_waits?(runs[&1])))
    end)

    assert run(Map.put(context, :run, first))["nodes"][proposal]["proposal"] == "Close issue 12"
    assert run(Map.put(context, :run, second))["nodes"][proposal]["proposal"] == "Close issue 13"
    context
  end

  step "the person approves the first and rejects the second", context do
    for {run, decision} <- Enum.zip(context.proposal_runs, ~w(approved rejected)),
        reduce: context do
      context ->
        payload = %{
          "flowId" => context.flow,
          "runId" => run,
          "nodeId" => node_id(context, "proposal"),
          "decision" => decision
        }

        {_, context} = World.call!(context, "flow.run.decide", payload)
        context
    end
  end

  step "the first goes on approved and the second rejected", context do
    for {run, decision} <- Enum.zip(context.proposal_runs, ~w(approved rejected)),
        reduce: context do
      context ->
        context = await_run(Map.put(context, :run, run))
        assert run(context)["status"] == "completed"
        assert run(context)["nodes"][node_id(context, "proposal")]["decision"] == decision

        assert %{"value" => %{"decision" => ^decision}} =
                 value(context, "proposal", "decision")

        context
    end
  end

  step ~r/^the person (?<decides>approves|rejects) the proposal$/,
       %{args: [decides]} = context do
    decision = if decides == "approves", do: "approved", else: "rejected"

    payload = %{
      "flowId" => context.flow,
      "runId" => context.run,
      "nodeId" => node_id(context, "proposal"),
      "decision" => decision
    }

    {_, context} = World.call!(context, "flow.run.decide", payload)
    context
  end

  step "the decision output carries {string}", %{args: [decision]} = context do
    context = await_run(context)
    assert run(context)["status"] == "completed"
    assert run(context)["nodes"][node_id(context, "proposal")]["decision"] == decision
    assert %{"value" => %{"decision" => ^decision}} = value(context, "proposal", "decision")
    context
  end

  step "the decision output carries {string} without waiting for a person",
       %{args: [decision]} = context do
    context = await_run(context)
    assert run(context)["status"] == "completed"
    refute Map.has_key?(run(context)["nodes"][node_id(context, "proposal")], "proposal")
    assert %{"value" => %{"decision" => ^decision}} = value(context, "proposal", "decision")
    context
  end

  # A manual trigger's `text` is what the proposal proposes.
  defp proposals(context) do
    context
    |> create("Proposals")
    |> add("trigger", "trigger.manual")
    |> add("template", "text.template", %{"template" => "{{text}}"})
    |> add("proposal", "proposal")
    |> connect!({"trigger", "event"}, {"template", "variables"})
    |> connect!({"template", "text"}, {"proposal", "value"})
  end

  # A manual trigger feeds the template `say {{text}}`, which prompts an agent whose
  # answer the proposal proposes.
  defp agent_proposal(context, config) do
    context = context |> World.providers() |> World.create_project("Pipelines")

    context
    |> create("Proposals")
    |> add("trigger", "trigger.manual")
    |> add("template", "text.template", %{"template" => "say {{text}}"})
    |> add("agent", "agent.run", %{"projectId" => World.project(context, "Pipelines").id})
    |> add("proposal", "proposal", config)
    |> connect!({"trigger", "event"}, {"template", "variables"})
    |> connect!({"template", "text"}, {"agent", "prompt"})
    |> connect!({"agent", "text"}, {"proposal", "value"})
  end

  # --- for each, lock and filter ---------------------------------------------------------

  # Each item is a `test.hold` that tells the scenario it started and waits to be let go,
  # counting how many are going at once (`:flow_test_active`).
  step "a flow with a for-each node limited to {int} at a time over five issues",
       %{args: [limit]} = context do
    World.put_app_env(:flow_test_hold, self())
    World.put_app_env(:flow_test_active, :atomics.new(2, []))

    context
    |> create("Each issue")
    |> add("source", "test.requests")
    |> add("each", "forEach", %{"type" => "test.hold", "limit" => limit})
    |> connect!({"source", "requests"}, {"each", "items"})
    |> Map.put(:issues, for(n <- 1..5, do: %{"number" => n}))
    |> Map.put(:limit, limit)
  end

  step "the flow runs", context do
    run_now(context, %{"requests" => context.issues})
  end

  # Lets the items go one at a time, oldest first, once as many have started as the
  # limit allows.
  step "each issue is handled once", context do
    let_go_each(context.run, length(context.issues), context.limit, [], 0)
    context = await_run(context)
    assert run(context)["status"] == "completed"
    assert %{"value" => results} = value(context, "each", "results")
    assert results == context.issues
    context
  end

  # The most items going at once, as the items counted them.
  step "no more than {int} are handled at once", %{args: [limit]} = context do
    most = :atomics.get(Application.fetch_env!(:hal_c2, :flow_test_active), 2)
    assert most in 1..limit
    context
  end

  step "two flows with a lock on the issue number", context do
    World.put_app_env(:flow_test_hold, self())

    for name <- ["First", "Second"], reduce: context do
      context ->
        context
        |> create(name)
        |> add("trigger", "trigger.manual")
        |> add("lock", "lock", %{"key" => "issue-{{number}}"})
        |> add("hold", "test.hold")
        |> connect!({"trigger", "event"}, {"lock", "value"})
        |> connect!({"lock", "value"}, {"hold", "value"})
        |> then(
          &Map.update(&1, :locks, %{name => &1.nodes}, fn l -> Map.put(l, name, &1.nodes) end)
        )
    end
  end

  step "a run of each for issue {int} arrives together", %{args: [number]} = context do
    runs =
      for name <- ["First", "Second"], into: %{} do
        flow = context.flows[name]
        payload = %{"flowId" => flow, "inputs" => %{"number" => number}}
        {%{"runId" => run}, _} = World.call!(context, "flow.runNow", payload)
        {run, flow}
      end

    Map.put(context, :lock_runs, runs)
  end

  step "the second waits until the first is done", context do
    assert_receive {:flow_held, first, held}, 10_000
    [second] = Map.keys(context.lock_runs) -- [first]
    second_flow = context.lock_runs[second]
    lock = lock_node(context, second_flow)

    # The second waits at its lock while the first holds the key.
    await_run(Map.merge(context, %{run: second, flow: second_flow}), fn run ->
      run["nodes"][lock]["status"] == "waiting"
    end)

    send(held, :let_go)

    # It goes on only once the first ended.
    assert_receive {:flow_held, ^second, held}, 10_000
    first_run = Map.merge(context, %{run: first, flow: context.lock_runs[first]})
    assert run(first_run)["status"] == "completed"
    send(held, :let_go)
    context = await_run(Map.merge(context, %{run: second, flow: second_flow}))
    assert run(context)["status"] == "completed"
    context
  end

  # "Forward" takes `first`, holds, then takes `second`; "Backward" the other way round.
  step "two flows taking the keys {string} and {string} in opposite orders",
       %{args: [first, second]} = context do
    World.put_app_env(:flow_test_hold, self())

    for {name, keys} <- [{"Forward", [first, second]}, {"Backward", [second, first]}],
        reduce: context do
      context ->
        [taken, wanted] = keys

        context
        |> create(name)
        |> add("trigger", "trigger.manual")
        |> add("taken", "lock", %{"key" => taken})
        |> add("hold", "test.hold")
        |> add("wanted", "lock", %{"key" => wanted})
        |> connect!({"trigger", "event"}, {"taken", "value"})
        |> connect!({"taken", "value"}, {"hold", "value"})
        |> connect!({"hold", "value"}, {"wanted", "value"})
        |> then(&put_in(&1, [Access.key(:locks, %{}), name], &1.nodes))
    end
  end

  # Forward goes on first, and waits for its second key, which Backward holds; then
  # Backward goes on, wanting the key Forward holds.
  step "a run of each holds its first key", context do
    [forward, backward] =
      for name <- ["Forward", "Backward"] do
        flow = context.flows[name]
        payload = %{"flowId" => flow, "inputs" => %{}}
        {%{"runId" => run}, _} = World.call!(context, "flow.runNow", payload)
        assert_receive {:flow_held, ^run, held}, 10_000
        %{run: run, flow: flow, held: held, wanted: context.locks[name]["wanted"]}
      end

    send(forward.held, :let_go)
    await_run(Map.merge(context, forward), &(&1["nodes"][forward.wanted]["status"] == "waiting"))
    send(backward.held, :let_go)
    Map.merge(context, %{forward: forward, backward: backward})
  end

  step "the run that would wait on the other fails with {string}",
       %{args: [error]} = context do
    backward = await_run(Map.merge(context, context.backward))
    assert run(backward)["status"] == "failed"
    assert run(backward)["nodes"][context.backward.wanted]["error"] == error
    context
  end

  step "the other run goes on and completes", context do
    forward = await_run(Map.merge(context, context.forward))
    assert run(forward)["status"] == "completed"
    context
  end

  step "a flow with a for-each node", context do
    context |> create("Each") |> add("each", "forEach")
  end

  step "the user sets the for each to run a lock for each item", context do
    payload = %{
      "flowId" => context.flow,
      "nodeId" => node_id(context, "each"),
      "config" => %{"type" => "lock"}
    }

    {reply, context} = World.call(context, "flow.node.update", payload)
    Map.put(context, :reply, reply)
  end

  step "a flow with a filter keeping issues labelled {string}", %{args: [label]} = context do
    context
    |> create("Bugs")
    |> add("source", "test.requests")
    |> add("filter", "filter", %{"field" => "labels", "equals" => label})
    |> add("after", "text.template", %{"template" => "{{value}}"})
    |> connect!({"source", "requests"}, {"filter", "value"})
    |> connect!({"filter", "kept"}, {"after", "variables"})
  end

  step "the flow runs over issues labelled {string} and {string}",
       %{args: [first, second]} = context do
    run_issues(context, [first, second])
  end

  step "the flow runs over issues labelled {string}", %{args: [label]} = context do
    run_issues(context, [label])
  end

  step "only the issue labelled {string} goes on", %{args: [label]} = context do
    context = await_run(context)
    assert run(context)["status"] == "completed"
    kept = Enum.filter(context.issues, &(label in &1["labels"]))
    assert %{"value" => ^kept} = value(context, "filter", "kept")
    assert %{"value" => text} = value(context, "after", "text")
    assert JSON.decode!(text) == kept
    context
  end

  step "nothing goes on past the filter", context do
    context = await_run(context)
    assert run(context)["status"] == "completed"
    assert run(context)["nodes"][node_id(context, "filter")]["status"] == "completed"
    assert run(context)["nodes"][node_id(context, "after")]["status"] == "skipped"
    context
  end

  defp run_issues(context, labels) do
    issues =
      for {label, n} <- Enum.with_index(labels, 1), do: %{"number" => n, "labels" => [label]}

    context
    |> Map.put(:issues, issues)
    |> run_now(%{"requests" => issues})
  end

  defp lock_node(context, flow) do
    {name, _} = Enum.find(context.flows, fn {_, id} -> id == flow end)
    context.locks[name]["lock"]
  end

  # Lets `total` held items go, oldest first, each once `limit` of them (or all that
  # are left) have started.
  defp let_go_each(_run, total, _limit, [], gone) when gone == total, do: :ok

  defp let_go_each(run, total, limit, held, gone) do
    if length(held) < min(limit, total - gone) do
      assert_receive {:flow_held, ^run, pid}, 10_000
      let_go_each(run, total, limit, held ++ [pid], gone)
    else
      [oldest | rest] = held
      send(oldest, :let_go)
      let_go_each(run, total, limit, rest, gone + 1)
    end
  end

  # --- agent reports and GitHub writes --------------------------------------------------

  step "a flow whose agent node asks for a report with a {string} field",
       %{args: [field]} = context do
    context = context |> World.providers() |> World.create_project("Pipelines")
    project = World.project(context, "Pipelines").id

    context
    |> create("Reports")
    |> add("trigger", "trigger.manual")
    |> add("template", "text.template", %{"template" => "say {{text}}"})
    |> add("agent", "agent.run", %{"projectId" => project, "report" => [field]})
    |> connect!({"trigger", "event"}, {"template", "variables"})
    |> connect!({"template", "text"}, {"agent", "prompt"})
    |> Map.put(:field, field)
  end

  # The fake Codex says what it is told to, with no report in it; told what its report
  # lacks, it answers the report again with that filled in.
  step "the agent reports without a {string}", context do
    context |> run_now(%{"text" => "all good"}) |> await_run()
  end

  step "the agent is told what is missing in the same thread", context do
    assert run(context)["status"] == "completed"
    assert %{"value" => %{"threadId" => thread}} = value(context, "agent", "thread")

    asked =
      Streams.state(thread)
      |> StreamState.list("message")
      |> Enum.filter(&(&1["role"] == "user"))
      |> Enum.sort_by(&{&1["createdAt"], &1["id"]})
      |> Enum.map(& &1["text"])

    assert [first, again] = asked
    assert first =~ ~r/\Asay all good\n/
    assert again =~ ~s(Your report lacks "#{context.field}".)
    Map.put(context, :thread, thread)
  end

  step "the node waits for a report that fits", context do
    field = context.field
    report = %{field => "the #{field}"}
    assert %{"value" => ^report} = value(context, "agent", "report")
    assert %{"value" => answer} = value(context, "agent", "text")
    assert JSON.decode!(answer) == report

    assert [_, _] =
             thread_turns = StreamState.list(Streams.state(context.thread), "run")

    assert Enum.all?(thread_turns, &(&1["status"] == "completed"))
    context
  end

  step "a flow ending in a GitHub write that comments", context do
    commenting(context, "issue")
  end

  step "a flow ending in a GitHub write that comments on pull requests", context do
    commenting(context, "pullRequest")
  end

  # The flow is off, so nothing watches GitHub: the run is started by hand with the
  # event a look would have heard, and `gh` is the fake, which keeps every call.
  step "the flow runs for issue {int}", %{args: [number]} = context do
    run_for(context, "issue", number)
  end

  step "the flow runs for pull request {int}", %{args: [number]} = context do
    run_for(context, "pullRequest", number)
  end

  step "issue {int} has the comment", %{args: [number]} = context do
    commented(context, number)
  end

  step "pull request {int} has the comment", %{args: [number]} = context do
    commented(context, number)
  end

  defp commenting(context, port) do
    context
    |> create("Comments")
    |> add("trigger", "trigger.github", %{"repository" => "acme/app"})
    |> add("comment", "github.comment", %{"comment" => "Seen: {{title}}"})
    |> connect!({"trigger", port}, {"comment", "issue"})
  end

  defp run_for(context, kind, number) do
    endpoint = "repos/acme/app/issues/#{number}/comments"
    url = "https://github.com/acme/app/issues/#{number}#issuecomment-1"
    item = %{"kind" => kind, "repository" => "acme/app", "number" => number}

    context
    |> fake_gh([%{"args" => [endpoint], "stdout" => url <> "\n"}])
    |> Map.put(:comment_url, url)
    |> run_now(%{"kind" => "opened", "item" => Map.put(item, "title", "Crash on start")})
    |> await_run()
  end

  defp commented(context, number) do
    assert run(context)["status"] == "completed"
    endpoint = "repos/acme/app/issues/#{number}/comments"

    commented =
      for line <- String.split(File.read!(context.gh_log), "\n", trim: true),
          call = JSON.decode!(line),
          endpoint in call["args"],
          do: {call["args"], JSON.decode!(call["stdin"])}

    assert [{args, %{"body" => "Seen: Crash on start"}}] = commented
    assert ["api", ^endpoint, "--hostname", "github.com", "--method", "POST" | _] = args
    assert %{"value" => url} = value(context, "comment", "url")
    assert url == context.comment_url
    context
  end

  # --- helpers ---------------------------------------------------------------------------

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

  # Answers `gh` from `rules` (see test/support/fake_gh.py), logging each call.
  defp fake_gh(context, rules) do
    dir = Mc.tmp_dir(context.mc, "gh")
    log = Path.join(dir, "calls.jsonl")
    File.write!(Path.join(dir, "rules.json"), JSON.encode!(rules))
    File.write!(log, "")
    System.put_env("FAKE_GH_LOG", log)
    System.put_env("FAKE_GH_RULES", Path.join(dir, "rules.json"))
    World.put_app_env(:gh_command, Path.expand("../../support/fake_gh.py", __DIR__))

    ExUnit.Callbacks.on_exit(fn ->
      System.delete_env("FAKE_GH_LOG")
      System.delete_env("FAKE_GH_RULES")
    end)

    Map.put(context, :gh_log, log)
  end

  defp create(context, name) do
    context = ready(context)
    {%{"flowId" => id}, context} = World.call!(context, "flow.create", %{"name" => name})
    context |> put_in([:flows, name], id) |> Map.put(:flow, id) |> Map.put(:nodes, %{})
  end

  defp node_id(context, role),
    do: context.nodes[role] || flunk("no #{role} node in this scenario")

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

  defp connect!(context, {from, out}, {to, in_}) do
    payload = %{
      "flowId" => context.flow,
      "from" => %{"nodeId" => node_id(context, from), "port" => out},
      "to" => %{"nodeId" => node_id(context, to), "port" => in_}
    }

    case World.call(context, "flow.edge.connect", payload) do
      {{:ok, %{"edgeId" => _}}, context} -> context
      {reply, _} -> flunk("connecting #{from}.#{out} to #{to}.#{in_}: #{inspect(reply)}")
    end
  end

  defp run_now(context, inputs) do
    payload = %{"flowId" => context.flow, "inputs" => inputs}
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

  defp run(context),
    do: StreamState.get(Streams.state(Flows.stream_id(context.flow)), "flowRun")[context.run]

  defp value(context, role, port) do
    {reply, _} =
      World.call(context, "flow.run.value", %{
        "flowId" => context.flow,
        "runId" => context.run,
        "nodeId" => node_id(context, role),
        "port" => port
      })

    case reply do
      {:ok, value} -> value
      other -> flunk("#{role}.#{port}: #{inspect(other)}")
    end
  end
end
