defmodule HalC2.Steps.Providers.MuseChildren do
  @moduledoc """
  Steps for `features/providers/muse.feature`: Muse Code's subagents and workflows
  (`HalC2.Muse.Children`), which go on after the turn that started them, and the
  approvals they ask for. The fake host (`fake_muse_msp.py`) plays each turn's `after`
  steps one at a time as it gets SIGCONT.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @review %{
    "as" => "review",
    "kind" => "subagent",
    "subagentId" => "sub-review",
    "childSessionId" => "child-review",
    "objective" => "Review the diff for bugs",
    "role" => "reviewer",
    "controlStatus" => "running"
  }

  @reviewed %{
    "as" => "review",
    "status" => "completed",
    "controlStatus" => "resultReady",
    "result" => %{"text" => "Found one bug in app.ts."}
  }

  @workflow %{
    "as" => "audit",
    "kind" => "workflow",
    "entryId" => "audit",
    "childSessionId" => "child-audit",
    "fallbackText" => "Workflow audit",
    "children" => [
      %{"childId" => "agent-1", "status" => "running"},
      %{"childId" => "agent-2", "status" => "scheduled"}
    ]
  }

  @audited %{
    "as" => "audit",
    "status" => "completed",
    "result" => %{"summary" => "Both checks passed."},
    "children" => [
      %{"childId" => "agent-1", "status" => "terminal", "terminal" => "completed"},
      %{"childId" => "agent-2", "status" => "terminal", "terminal" => "completed"}
    ]
  }

  # --- subagents that outlive their turn ---

  step "Muse Code delegates a review to a subagent and the turn completes first", context do
    context = delegated(context, [%{"item" => @review}], [[%{"item" => @reviewed}]])
    assert [%{"status" => "running"}] = subagents(context)
    context
  end

  step "the subagent answers after the turn has ended", context do
    go_on(context)
    await_subagent(context, &(&1["status"] != "running"))
    context
  end

  step "the subagent is shown with its answer in its own thread", context do
    assert [%{"status" => "completed", "result" => "Found one bug in app.ts."} = subagent] =
             subagents(context)

    assert [%{"status" => "completed"}] = items(context, "subagent")

    assert [{"user", "Review the diff for bugs"}, {"assistant", "Found one bug in app.ts."}] =
             said(subagent)

    # The answer came in no turn of the thread's.
    assert [%{"status" => "completed"}] = StreamState.list(state(context), "run")
    context
  end

  step "Muse Code delegates a review to a subagent that is still running", context do
    # Its next revision is an item under the id of the subagent's own session.
    named = %{
      "as" => "review",
      "itemId" => "child-review",
      "subagentId" => nil,
      "objective" => nil,
      "fallbackText" => "Reading app.ts"
    }

    context = delegated(context, [%{"item" => @review}], [[%{"item" => named}]])
    assert [_] = await_background(context, &(&1 != []))
    context
  end

  step "Muse Code names the subagent's own session while it runs", context do
    go_on(context)
    await_subagent(context, &(&1["progress"] == "Reading app.ts"))
    context
  end

  step "the thread lists the subagent once as background work", context do
    assert [%{"taskType" => "subagent", "description" => "Review the diff for bugs"}] =
             await_background(context, &(&1 != []))

    assert [%{"status" => "running"}] = subagents(context)
    assert [_] = items(context, "subagent")
    context
  end

  # The first restart ends it with its host; what a second finds on record is over.
  step "recovering after a restart does not stop it a second time", context do
    context = restart(context)
    assert [%{"status" => "interrupted"} = stopped] = subagents(context)
    assert [item] = items(context, "subagent")
    assert await_background(context, &(&1 == [])) == []

    context = restart(context)
    assert subagents(context) == [stopped]
    assert items(context, "subagent") == [item]
    context
  end

  step "Muse Code delegates a review titled {string} to a subagent", %{args: [title]} = context do
    untitled = %{"as" => "review", "objective" => nil, "fallbackText" => "Reading app.ts"}
    review = Map.put(@review, "objective", title)
    delegated(context, [%{"item" => review}], [[%{"item" => untitled}]])
  end

  step "Muse Code updates the subagent without its title", context do
    go_on(context)
    await_subagent(context, &(&1["progress"] == "Reading app.ts"))
    context
  end

  step "the subagent and its thread are still titled {string}", %{args: [title]} = context do
    assert [%{"title" => ^title, "childThreadId" => child}] = subagents(context)
    assert [%{"title" => ^title}] = items(context, "subagent")
    assert %{"title" => ^title} = StreamState.get(stream(child), "thread")[child]
    context
  end

  # --- turns that end badly ---

  step "Muse Code delegates a review to a subagent and starts a workflow", context do
    steps = [%{"item" => @review}, %{"item" => @workflow}, %{"waitInterrupt" => true}]

    # What Muse says of the two after the turn's end changes nothing.
    late = [[%{"item" => Map.put(@review, "fallbackText", "Still here")}, %{"item" => @audited}]]
    context = start(context, [%{"after" => late} | steps])

    World.await_stream(World.thread_id(context, context.thread), fn state ->
      match?([_, _], StreamState.list(state, "subagent"))
    end)

    context
  end

  step ~r/^the turn is (?<ended>stopped|failed) while both are running$/,
       %{args: [ended]} = context do
    assert ["running", "running"] = for(s <- subagents(context), do: s["status"])

    if ended == "stopped" do
      [%{"id" => run}] = StreamState.list(state(context), "run")

      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "run.interrupt",
          "threadId" => World.thread_id(context, context.thread),
          "runId" => run
        })
    else
      signal(context, "USR1")
    end

    status = if ended == "stopped", do: "interrupted", else: "failed"
    FakeAcp.await_run(context, status)
    Map.put(context, :ended, status)
  end

  step "neither is shown as background work of the thread any longer", context do
    assert await_background(context, &(&1 == [])) == []
    ended = for s <- subagents(context), do: {s["title"], s["status"], s["result"]}

    assert Enum.sort(ended) ==
             for(t <- ["Review the diff for bugs", "audit"], do: {t, context.ended, nil})

    go_on(context)
    heard_all(context)
    assert ended == for(s <- subagents(context), do: {s["title"], s["status"], s["result"]})
    assert World.row(context, context.thread)["runningBackgroundTasks"] == []
    context
  end

  # --- approvals of a subagent or a workflow's agent ---

  step "Muse Code delegates a review to a subagent that asks to run a command", context do
    ask = %{"as" => "review", "command" => "npm test", "then" => [%{"item" => @reviewed}]}
    start(context, [%{"item" => @review}, %{"childAsk" => ask}, %{"waitInterrupt" => true}])
  end

  step "the approval is asked on the parent thread", context do
    assert %{"kind" => "command"} = request = FakeAcp.await_request(context)
    assert [%{"prompt" => "npm test"}] = items(context, "approval_request")
    assert [%{"childThreadId" => child, "status" => "running"}] = subagents(context)
    assert StreamState.list(stream(child), "runtime-request") == []
    Map.put(context, :request, request)
  end

  step "approving it lets the subagent go on", context do
    FakeAcp.respond(context, context.request["id"], %{"decision" => "accept"})
    await_subagent(context, &(&1["status"] == "completed"))
    assert [%{"choiceId" => "once"}] = received(context, "approval/decide")
    assert [%{"approved" => true}] = tools(context)
    go_on(context)
    FakeAcp.await_run(context, "completed")
    assert [%{"status" => "resolved"}] = requests(context)
    context
  end

  # Its agents ask three times, each time once the last answer let the workflow go on.
  step "a Muse Code workflow's subagent is still running after the parent turn ended", context do
    asks =
      for agent <- ["agent-1", "agent-2", "agent-1"] do
        said = %{"item" => %{"as" => "audit", "fallbackText" => "#{agent} ran its command"}}
        ask = %{"as" => "audit", "agentId" => agent, "command" => "make", "then" => [said]}
        [%{"childAsk" => ask}]
      end

    context = context |> configure([%{"item" => @workflow}], asks) |> turn("work on it")
    assert [%{"description" => "audit"}] = await_background(context, &(&1 != []))
    context
  end

  step "the subagent asks to run a command", context do
    go_on(context)
    context
  end

  step "the request is shown to the user and stays open until answered or Muse Code stops",
       context do
    assert %{"kind" => "command"} = request = FakeAcp.await_request(context)

    # Another turn that ends leaves it open.
    context = turn(context, "and the docs?")
    assert %{"status" => "pending"} = request(context, request["id"])
    assert received(context, "approval/decide") == []
    Map.put(context, :request, request)
  end

  step "answering it lets the subagent continue", context do
    FakeAcp.respond(context, context.request["id"], %{"decision" => "accept"})
    await_subagent(context, &(&1["progress"] == "agent-1 ran its command"))
    assert %{"status" => "resolved"} = request(context, context.request["id"])
    assert [_] = received(context, "approval/decide")

    # The next one is still open as Muse Code stops, which closes it.
    go_on(context)
    %{"id" => next} = FakeAcp.await_request(context)
    signal(context, "KILL")
    await_subagent(context, &(&1["status"] != "running"))

    World.await_stream(World.thread_id(context, context.thread), fn state ->
      StreamState.fetch(state, "runtime-request", next)["status"] == "expired"
    end)

    assert await_background(context, &(&1 == [])) == []
    context
  end

  # A session at a turn is not detached (`runs.feature`), and only a subagent's request
  # outlives the turn: Muse Code's do.
  step "the agent is waiting for the user to approve a command", context do
    ask = %{"as" => "audit", "agentId" => "agent-1", "command" => "make", "then" => []}

    context =
      context
      |> Map.put(:mode, "approval-required")
      |> delegated([%{"item" => @workflow}], [[%{"childAsk" => ask}]])
      |> go_on()

    assert %{"kind" => "command", "status" => "pending"} =
             request = FakeAcp.await_request(context)

    assert World.await_row(
             World.thread_id(context, context.thread),
             &(&1["pendingRuntimeRequest"] != nil)
           )

    Map.put(context, :request, request)
  end

  step "the thread's provider session is detached", context do
    [session] = StreamState.list(state(context), "provider-session")

    context =
      World.command(context, %{
        "type" => "provider-session.detach",
        "threadId" => World.thread_id(context, context.thread),
        "providerSessionId" => session["id"]
      })

    assert {:ok, _} = context.reply, "provider-session.detach failed: #{inspect(context.reply)}"
    context
  end

  step "the approval request is cancelled", context do
    reason = "Provider session was closed before this runtime request was resolved."

    assert %{
             "status" => "cancelled",
             "responseCapability" => %{"type" => "not_resumable", "reason" => ^reason}
           } = request(context, context.request["id"])

    context
  end

  step "no client still offers to answer it", context do
    id = World.thread_id(context, context.thread)
    assert World.await_row(id, &(&1["pendingRuntimeRequest"] == nil))

    assert [%{"status" => "cancelled"}] = items(context, "approval_request")

    # Nor does a client that still showed it have anywhere to send an answer.
    context =
      World.command(context, %{
        "type" => "runtime-request.respond",
        "threadId" => id,
        "requestId" => context.request["id"],
        "decision" => "accept"
      })

    assert {:error, "Provider session was closed before" <> _, _} = context.reply
    assert received(context, "approval/decide") == []
    context
  end

  step "if Muse Code refuses that answer, the request is shown to the user", context do
    refused_goes_to_user(context, "agent-2")
  end

  step "a Muse Code thread in full access runs a workflow of two agents", context do
    context = Map.put(context, :mode, "full-access")

    asks =
      for agent <- ["agent-1", "agent-2"] do
        said = %{"item" => %{"as" => "audit", "fallbackText" => "#{agent} ran its command"}}
        ask = %{"as" => "audit", "agentId" => agent, "command" => "make", "then" => [said]}
        [%{"childAsk" => ask}]
      end

    delegated(context, [%{"item" => @workflow}], asks)
  end

  step "a workflow agent asks for approval", context do
    go_on(context)
    context
  end

  step "the approval is given without showing it to the user", context do
    approved_for_user(context, "agent-1")
  end

  step "the thread does not wait on it after a reconnect", context do
    id = World.thread_id(context, context.thread)
    HalC2.Streams.flush_shell(id)
    row = World.fresh_shell(context)[id]
    assert %{"status" => "completed", "pendingRuntimeRequest" => nil} = row
    context
  end

  step "if giving it fails while the agent is still running, the user is asked", context do
    refused_goes_to_user(context, "agent-2")
  end

  @doc "Muse went on with the workflow's `agent`, and no client ever had a request of it."
  def approved_for_user(context, agent) do
    await_subagent(context, &(&1["progress"] == "#{agent} ran its command"))
    assert requests(context) == []
    assert [%{"choiceId" => "once"}] = received(context, "approval/decide")
    context
  end

  # The next agent's: Muse refuses the answer HAL-C2 gives it, and takes the user's.
  defp refused_goes_to_user(context, agent) do
    FakeAcp.configure(context, &Map.put(&1, "refuseDecide", 1))
    go_on(context)
    request = FakeAcp.await_request(context)
    assert [_, _] = received(context, "approval/decide")
    FakeAcp.respond(context, request["id"], %{"decision" => "accept"})
    await_subagent(context, &(&1["progress"] == "#{agent} ran its command"))
    assert [_, _, _] = received(context, "approval/decide")
    assert [%{"status" => "resolved"}] = requests(context)
    context
  end

  # --- workflows ---

  step "Muse Code runs a workflow that ends with a summary", context do
    delegated(context, [%{"item" => @workflow}, %{"item" => @audited}], [])
  end

  step "the workflow shows that summary rather than its generated label", context do
    assert [%{"status" => "completed", "result" => "Both checks passed."} = workflow] =
             subagents(context)

    assert [%{"result" => "Both checks passed."}] = items(context, "subagent")
    assert {"assistant", "Both checks passed."} = List.last(said(workflow))
    context
  end

  step "a Muse Code workflow agent ends as completed with a failure kind and no reason",
       context do
    failed = %{
      "childId" => "agent-2",
      "label" => "Lint",
      "status" => "terminal",
      "terminal" => "completed",
      "failureKind" => "budgetExhausted"
    }

    ended = Map.update!(@audited, "children", &[hd(&1), failed])
    delegated(context, [%{"item" => @workflow}, %{"item" => ended}], [])
  end

  step "the agent is shown as failed with the failure kind as its result", context do
    assert [
             %{"title" => "Agent 1", "status" => "completed", "result" => nil},
             %{"title" => "Lint", "status" => "failed", "result" => "budgetExhausted"}
           ] = agents(context)

    context
  end

  step "Muse Code launched a workflow of two agents and ended its turn", context do
    report = %{"ownTurn" => %{"id" => "own-1", "steps" => [%{"text" => "The audit passed."}]}}
    delegated(context, [%{"item" => @workflow}], [[%{"item" => @audited}, report]])
  end

  step "the workflow stays live and is listed as the thread's background work", context do
    assert [%{"status" => "running"}] = subagents(context)

    assert [%{"taskType" => "subagent", "description" => "audit"}] =
             await_background(context, &(&1 != []))

    context
  end

  step "its agents show as {string} and {string} with their status under it",
       %{args: [first, second]} = context do
    assert [
             %{"title" => ^first, "status" => "running"},
             %{"title" => ^second, "status" => "pending"}
           ] = agents(context)

    context
  end

  step "Muse Code starts a turn on its own to report the workflow's result", context do
    go_on(context)
    FakeAcp.await_runs(context, 2)
    context
  end

  step "the report runs in the thread as a continuation and is not interrupted", context do
    assert [%{"status" => "completed"}, %{"status" => "completed", "id" => own}] =
             context |> state() |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

    assert [%{"text" => "The audit passed."}] =
             for(
               %{"role" => "assistant", "runId" => ^own} = m <-
                 StreamState.list(state(context), "message"),
               do: m
             )

    assert [_] = received(context, "turn/start")
    assert received(context, "turn/interrupt") == []
    assert [%{"status" => "completed", "result" => "Both checks passed."}] = subagents(context)
    context
  end

  # --- the fake and what the thread shows, for `muse_endings_steps.exs` too ---

  # A thread whose turn went as `steps` and ended, with `cues` still to come.
  defp delegated(context, steps, cues) do
    context |> thread() |> configure(steps, cues) |> turn("work on it")
  end

  # A thread at a turn of `steps`.
  def start(context, steps),
    do: context |> thread() |> configure(steps, []) |> FakeAcp.send_message("work on it")

  def thread(context, config \\ %{}) do
    Mc.ensure(HalC2.Mcp)

    context
    |> FakeAcp.install_muse(config, enabled: true)
    |> FakeAcp.thread("Work", context[:mode] || "full-access")
  end

  def configure(context, steps, cues) do
    steps = if cues == [], do: steps, else: [%{"after" => cues} | steps]
    turn = %{"match" => "work on it", "steps" => steps ++ [%{"text" => "On it."}]}
    FakeAcp.configure(context, &Map.put(&1, "turns", [turn | &1["turns"]]))
  end

  # Sends `text` and waits for its run to complete.
  def turn(context, text) do
    count = length(StreamState.list(state(context), "run"))
    FakeAcp.send_message(context, text)
    FakeAcp.await_runs(context, count + 1)
    FakeAcp.await_run(context, "completed")
    context
  end

  def restart(context) do
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    FakeAcp.services()
    context
  end

  # What the Muse that serves the thread waits for is over.
  def go_on(context), do: signal(context, "CONT")

  def signal(context, name) do
    cwd = World.project(context).root

    %{"pid" => pid} =
      context
      |> FakeAcp.starts()
      |> Enum.filter(&(&1["cwd"] == cwd and "--disable-write" not in &1["argv"]))
      |> List.last()

    {_, 0} = System.cmd("kill", ["-#{name}", "#{pid}"])
    context
  end

  # The runtime has taken in what Muse said so far: a command's answer comes after it.
  defp heard_all(context), do: turn(context, "anything else?")

  defp stream(thread_id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))
  def state(context), do: stream(World.thread_id(context, context.thread))

  def subagents(context),
    do: context |> state() |> StreamState.list("subagent") |> Enum.sort_by(& &1["startedAt"])

  def items(context, type),
    do: for(%{"type" => ^type} = item <- StreamState.list(state(context), "turn-item"), do: item)

  # The workflow's agents, as its own thread lists them.
  defp agents(context) do
    [%{"childThreadId" => child}] = subagents(context)

    for %{"type" => "subagent"} = item <-
          child |> stream() |> StreamState.list("turn-item") |> Enum.sort_by(& &1["ordinal"]),
        do: item
  end

  defp said(subagent) do
    subagent["childThreadId"]
    |> stream()
    |> StreamState.list("message")
    |> Enum.sort_by(& &1["createdAt"])
    |> Enum.map(&{&1["role"], &1["text"]})
  end

  def requests(context), do: StreamState.list(state(context), "runtime-request")
  defp request(context, id), do: StreamState.fetch(state(context), "runtime-request", id)
  def received(context, method), do: for(m <- FakeAcp.received(context, method), do: m["params"])
  def tools(context), do: for(%{"tool" => tool} <- FakeAcp.log(context), do: tool)

  def await_subagent(context, fun) do
    World.await_stream(World.thread_id(context, context.thread), fn state ->
      state |> StreamState.list("subagent") |> Enum.find(fun)
    end)
  end

  def await_background(context, fun) do
    World.await_row(
      World.thread_id(context, context.thread),
      &fun.(&1["runningBackgroundTasks"])
    )["runningBackgroundTasks"]
  end
end
