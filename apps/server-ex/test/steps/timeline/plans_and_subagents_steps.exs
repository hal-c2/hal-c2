defmodule HalC2.Steps.Timeline.PlansAndSubagents do
  @moduledoc """
  Steps for the `@mc` scenarios of `features/timeline/plans-and-subagents.feature`.
  The working agent delegates through the MC's MCP `delegate_task` tool, as a
  provider would. Outcome scenarios delegate "answer from gate", which the fake Codex
  answers with whatever the test puts in the gate file "answer".
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc.World

  step "the agent delegates {string} to a subagent", %{args: [task]} = context do
    title = World.current(context)
    before = World.stream(context, title)
    HalC2.Test.Mc.ensure(HalC2.Mcp)
    result = delegate(context, %{"task" => task})

    # Every version of the parent's subagent item since the call, oldest first: the
    # fake child can finish before the next step looks.
    items =
      events(World.thread_id(context, title), before.seq, before)
      |> Enum.flat_map(&StreamState.list(&1, "turn-item"))
      |> Enum.filter(&(&1["type"] == "subagent"))

    Map.merge(context, %{
      task: task,
      delegated: result["structuredContent"],
      subagent_items: items
    })
  end

  step "a subagent thread starts with only that task", context do
    child_id = context.delegated["childThreadId"]
    parent_id = World.thread_id(context, World.current(context))

    child =
      await(
        child_id,
        &Enum.any?(StreamState.list(&1, "run"), fn run -> run["status"] == "completed" end)
      )

    assert %{"relationshipToParent" => "subagent", "parentThreadId" => ^parent_id} =
             StreamState.get(child, "thread")[child_id]["lineage"]

    # The child's one message is the task after the MC's worker preamble.
    assert [text] =
             for(
               %{"role" => "user", "text" => text} <- StreamState.list(child, "message"),
               do: text
             )

    assert String.ends_with?(text, "\nTask:\n" <> context.task)

    # The provider was given that message alone, with none of the parent's conversation.
    assert text in World.started_turns(context)
    context
  end

  step "the parent's timeline shows the subagent working", context do
    task_id = context.delegated["taskId"]

    assert [%{"status" => "running", "prompt" => prompt} | _] =
             Enum.filter(context.subagent_items, &(&1["subagentId"] == task_id))

    assert prompt == context.task
    context
  end

  # --- a start Claude replays ----------------------------------------------------------

  @survey %{
    "type" => "system",
    "subtype" => "task_started",
    "uuid" => "survey-started",
    "task_id" => "task-survey",
    "tool_use_id" => "survey",
    "prompt" => "Survey the repo",
    "task_type" => "local_agent",
    "is_backgrounded" => true
  }

  # The fake leaves a turn that says "wait" open: the steps play Claude's side of it.
  step "a Claude subagent has finished", context do
    title = "Claude thread"

    context =
      context
      |> World.fake_providers()
      |> World.launch_on(title, "claudeAgent", "wait for the survey")
      |> Map.put(:current, title)

    World.await_value(context, title, fn state ->
      Enum.find(StreamState.list(state, "provider-thread"), & &1["nativeThreadRef"])
    end)

    input = %{"prompt" => "Survey the repo", "run_in_background" => true}
    call = %{"type" => "tool_use", "id" => "survey", "name" => "Agent", "input" => input}

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{"id" => "launch", "content" => [call]}
    })

    claude_says(context, @survey)

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-survey",
      "tool_use_id" => "survey",
      "status" => "completed",
      "summary" => "All surveyed"
    })

    assert %{"status" => "completed"} = survey(context)
    context
  end

  step "Claude replays an older start of that subagent", context do
    claude_says(context, @survey)
    context
  end

  step "the subagent still reads as finished", context do
    assert %{"status" => "completed", "result" => "All surveyed", "completedAt" => at} =
             survey(context)

    assert is_binary(at)
    state = World.stream(context, World.current(context))

    assert [%{"status" => "completed"}] =
             Enum.filter(StreamState.list(state, "turn-item"), &(&1["type"] == "subagent"))

    context
  end

  # A resume is a start of its own, with a uuid of its own.
  step "a subagent Claude really resumes reads as running", context do
    %{"id" => id} = survey(context)
    claude_says(context, %{@survey | "uuid" => "survey-resumed"})
    assert %{"id" => ^id, "status" => "running"} = survey(context)
    context
  end

  # Handled once this returns.
  defp claude_says(context, message) do
    id = World.thread_id(context, World.current(context))
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, id)
    send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})
    :sys.get_state(pid)
  end

  defp survey(context) do
    [subagent] = StreamState.list(World.stream(context, World.current(context)), "subagent")
    subagent
  end

  step "the agent delegated a task and chose to carry on", context do
    context = World.working_thread(context, World.current(context))
    HalC2.Test.Mc.ensure(HalC2.Mcp)
    result = delegate(context, %{"task" => "answer from gate"})
    Map.merge(context, %{delegated: result["structuredContent"], mode: :carry_on})
  end

  step "the agent delegated a task and chose to wait for it", context do
    title = World.current(context)
    context = World.working_thread(context, title)
    HalC2.Test.Mc.ensure(HalC2.Mcp)

    waiting =
      Task.async(fn -> delegate(context, %{"task" => "answer from gate", "mode" => "wait"}) end)

    # The call blocks until the task ends, so the task is read from the parent.
    state = World.await_thread(context, title, &(StreamState.list(&1, "subagent") != []))
    [task] = StreamState.list(state, "subagent")
    assert task["completionWake"] == "settled_only"
    Map.merge(context, %{delegated: task, waiting: waiting, mode: :wait})
  end

  step "the subagent asks for approval", context do
    child_request(context, :approval, "item/commandExecution/requestApproval", %{
      "command" => "ls",
      "reason" => "list it"
    })
  end

  step "the subagent asks the user a question", context do
    child_request(context, :question, "item/tool/requestUserInput", %{
      "questions" => [
        %{
          "id" => "q1",
          "header" => "Question",
          "question" => "Which database?",
          "options" => [%{"label" => "Postgres"}, %{"label" => "SQLite"}]
        }
      ]
    })
  end

  step "the parent's timeline shows the subagent waiting on {word}", %{args: [kind]} = context do
    assert %{"status" => "waiting", "waitingOn" => ^kind} =
             await_subagent_item(context, &(&1["status"] == "waiting"))

    context
  end

  # The follow-up keeps the subagent working, and is the scenario's task from here on.
  step "the agent sends the finished subagent a follow-up", context do
    parent = World.thread_id(context, World.current(context))
    child = context.delegated["childThreadId"]
    await_subagent_item(context, &(&1["status"] == "completed"))

    %{"structuredContent" => %{"taskId" => follow_up}} =
      tool(parent, "hal_c2_thread_send", %{"threadId" => child, "message" => "wait for it"})

    first = context.delegated["taskId"]
    refute follow_up == first
    context = put_in(context.delegated["taskId"], follow_up)
    Map.put(context, :first_task, first)
  end

  step "the first task still shows as finished", context do
    context = put_in(context.delegated["taskId"], context.first_task)
    item = await_subagent_item(context, & &1)
    assert item["status"] == "completed"
    refute Map.has_key?(item, "waitingOn")
    context
  end

  step "threads go on after the MC restarts", context do
    on = %{"continueThreadsAfterServerUpdate" => true}
    World.update_settings(context, %{"projectSettingsOverrides" => %{project(context) => on}})
  end

  # The MC stops with the answer in and the subagent's item still waiting: the service
  # that writes the item is held, as a crash between the two leaves it. The cut-off turn
  # goes on in a run of its own, which stays running.
  step "the MC restarts just as the user answers the subagent", context do
    await_subagent_item(context, &(&1["status"] == "waiting"))
    hold = Path.join(context.mc.home, "hold-turns")
    File.write!(hold, "")
    World.put_os_env("FAKE_CODEX_HOLD_TURN_FILE", hold)

    :ok = :sys.suspend(HalC2.Orchestration.SubagentWaits)
    context = answer(context)
    assert await_subagent_item(context, & &1)["waitingOn"] == "question"

    context = %{context | mc: HalC2.Test.Mc.restart(context.mc), clients: %{}}
    World.await_runs(context, "subagent", ["interrupted", "running"])
    context
  end

  # --- the effort a delegated task ran at ------------------------------------------------

  step "a delegated task finished before the user opened the thread", context do
    title = World.current(context)
    context = World.working_thread(context, title)
    HalC2.Test.Mc.ensure(HalC2.Mcp)
    selection = World.thread(context, title)["modelSelection"]

    result =
      delegate(context, %{
        "task" => "answer from gate",
        "target" => %{
          "providerInstanceId" => selection["instanceId"],
          "options" => [%{"id" => "reasoningEffort", "value" => "high"}]
        }
      })

    context =
      context
      |> Map.merge(%{delegated: result["structuredContent"], mode: :carry_on})
      |> finish("Done")

    await_subagent_item(context, &(&1["status"] == "completed"))
    context
  end

  # As a client reads it: the thread's record of the subagent, and the subagent's own thread.
  step "the user inspects the subagent's lineage", context do
    task = context.delegated["taskId"]
    child = context.delegated["childThreadId"]
    parent = World.thread_id(context, World.current(context))
    [subagent] = for ["subagent", ^task, row] <- read_thread(context, parent), do: row
    [thread] = for ["thread", ^child, row] <- read_thread(context, child), do: row
    Map.put(context, :inspected, {subagent, thread})
  end

  step "its model appears with the effort chosen for that task", context do
    {%{"status" => "completed", "model" => model}, thread} = context.inspected
    assert is_binary(model)
    assert %{"model" => ^model, "options" => options} = thread["modelSelection"]
    assert %{"value" => "high"} = Enum.find(options, &(&1["id"] == "reasoningEffort"))

    # The sidebar row, which clients list the thread's subagents from, says the same.
    {_kind, row} = HalC2.Shell.row(node(), thread["id"])
    assert row["modelSelection"] == thread["modelSelection"]
    context
  end

  step "the user answers the subagent", context do
    answer(context)
  end

  step "the parent's timeline shows the subagent working again", context do
    item = await_subagent_item(context, &(&1["status"] != "waiting"))
    assert item["status"] == "running"
    refute Map.has_key?(item, "waitingOn")
    context
  end

  step "the subagent finishes with {string}", %{args: [answer]} = context do
    finish(context, answer)
  end

  step "the subagent finishes without an answer", context do
    finish(context, "")
  end

  step "the parent receives {string} once it is free", %{args: [text]} = context do
    title = World.current(context)
    # The result may already be queued behind the parent's run (ordinal 1).
    parent_run = Enum.min_by(World.runs(context, title), & &1["ordinal"])

    # The result waits behind the parent's run.
    state =
      World.await_thread(context, title, fn state ->
        Enum.any?(StreamState.list(state, "run"), &(&1["status"] == "queued"))
      end)

    assert [{result, _run}] = World.queued(context, title)
    assert result =~ "<delegated_task_result"
    assert result =~ text
    assert StreamState.get(state, "run")[parent_run["id"]]["status"] == "running"

    stop_run(context, parent_run)
    assert_result_runs(context, title, text)
  end

  step "the parent receives {string} once its own run is over", %{args: [text]} = context do
    title = World.current(context)

    # The wait ended with the parent's run, which nobody is left to answer: it returns
    # without the result, and the result reaches the parent once, as its next turn
    # (delegation.feature, Upstream #32573).
    assert %{"structuredContent" => %{"waitEnded" => true} = reply} =
             Task.await(context.waiting, 5_000)

    refute reply["summary"]
    assert_result_runs(context, title, text)
  end

  step "the parent's timeline shows a notification that the task finished, not a message of the user's",
       context do
    state = World.stream(context, World.current(context))
    task_id = context.delegated["taskId"] || context.delegated["id"]

    assert [message] =
             Enum.filter(StreamState.list(state, "message"), &(&1["delegatedCompletion"] != nil))

    assert %{
             "type" => "notification",
             "source" => %{"kind" => "delegated_task", "taskIds" => [^task_id]},
             "outcome" => "completed",
             "summary" => summary
           } = item = StreamState.get(state, "turn-item")["turn-item:user:#{message["id"]}"]

    assert String.ends_with?(summary, " finished")
    refute Map.has_key?(item, "text")

    assert [] ==
             for(
               %{"type" => "user_message", "text" => text} <- StreamState.list(state, "turn-item"),
               text =~ "<delegated_task_result",
               do: text
             )

    context
  end

  step "the user tries to {word} the result waiting to wake the parent",
       %{args: [action]} = context do
    title = World.current(context)
    thread_id = World.thread_id(context, title)

    state =
      World.await_thread(context, title, fn state ->
        Enum.any?(StreamState.list(state, "run"), &(&1["status"] == "queued"))
      end)

    [run] = Enum.filter(StreamState.list(state, "run"), &(&1["status"] == "queued"))

    command =
      case action do
        "edit" ->
          %{"type" => "queued-run.edit", "runId" => run["id"], "text" => "something else"}

        "steer" ->
          [target] = Enum.filter(StreamState.list(state, "run"), &(&1["status"] == "running"))

          %{
            "type" => "queued-message.promote-to-steer",
            "queuedRunId" => run["id"],
            "targetRunId" => target["id"]
          }
      end

    reply = HalC2.Orchestration.dispatch(Map.put(command, "threadId", thread_id))
    Map.merge(context, %{refusal: reply, waiting_run: run})
  end

  step "the MC refuses, as the result is the agent's own message", context do
    assert {:error, reason} = context.refusal
    assert reason =~ "Automatic completion deliveries cannot be"
    state = World.stream(context, World.current(context))
    run = StreamState.get(state, "run")[context.waiting_run["id"]]
    assert run["status"] == "queued"
    assert StreamState.get(state, "message")[run["userMessageId"]]["text"] =~ "12 tests added"
    context
  end

  step "the parent's notification names the worker's thread and carries {string}",
       %{args: [result]} = context do
    child_id = context.delegated["childThreadId"]

    # The child's run completes before the MC writes the result to the parent.
    state =
      World.await_thread(context, World.current(context), fn state ->
        Enum.any?(StreamState.list(state, "message"), &(&1["delegatedCompletion"] != nil))
      end)

    assert [message] =
             Enum.filter(StreamState.list(state, "message"), &(&1["delegatedCompletion"] != nil))

    assert %{
             "workerThreadId" => ^child_id,
             "workerTitle" => title,
             "detail" => ^result
           } = message["notification"]

    assert title != ""
    context
  end

  step "the worker's first message says it is from the parent", context do
    child_id = context.delegated["childThreadId"]
    parent_id = World.thread_id(context, World.current(context))

    assert [%{"senderThreadId" => ^parent_id, "createdBy" => "agent"}] =
             for(
               ["message", _, %{"role" => "user"} = message] <- read_thread(context, child_id),
               do: message
             )

    context
  end

  step "the user can open the parent", context do
    parent_id = World.thread_id(context, World.current(context))

    assert [%{"id" => ^parent_id}] =
             for(["thread", ^parent_id, thread] <- read_thread(context, parent_id), do: thread)

    context
  end

  step "a subagent sent a message to its parent", context do
    context = World.working_thread(context, World.current(context))
    HalC2.Test.Mc.ensure(HalC2.Mcp)
    :ok = HalC2.Shell.subscribe(self())
    # The subagent holds its run open on the gate, as the sender must be running.
    %{"childThreadId" => child_id} =
      delegate(context, %{"task" => "answer from gate"})["structuredContent"]

    await(
      child_id,
      &Enum.any?(StreamState.list(&1, "run"), fn run -> run["status"] == "running" end)
    )

    # The MC finds a calling thread by its sidebar row.
    World.await_row(child_id, & &1)

    text = "The cart totals are fixed."

    %{"structuredContent" => %{"messageId" => message_id}} =
      tool(child_id, "hal_c2_thread_send", %{
        "threadId" => World.thread_id(context, World.current(context)),
        "message" => text
      })

    World.open_gate(context, "answer", "done")
    Map.merge(context, %{sender: child_id, sent: {message_id, text}})
  end

  step "the user reads the message in the parent thread", context do
    {message_id, text} = context.sent
    rows = read_thread(context, World.thread_id(context, World.current(context)))

    assert [item] =
             for(
               ["turn-item", _, %{"type" => "user_message", "messageId" => ^message_id} = item] <-
                 rows,
               do: item
             )

    assert item["text"] == text
    Map.put(context, :read, item)
  end

  step "it says which thread it came from", context do
    assert context.read["senderThreadId"] == context.sender
    assert context.read["createdBy"] == "agent"
    context
  end

  step "the user can open that thread", context do
    sender = context.read["senderThreadId"]

    assert [%{"lineage" => %{"relationshipToParent" => "subagent"}}] =
             for(["thread", ^sender, thread] <- read_thread(context, sender), do: thread)

    context
  end

  step "the agent delegated work to a subagent on the model {string}",
       %{args: [model]} = context do
    # The model is one this MC offers for Codex (a custom model in settings), so
    # naming it is asking for an advertised model.
    context =
      World.update_settings(context, %{"providers" => %{"codex" => %{"customModels" => [model]}}})

    context = World.working_thread(context, World.current(context))
    HalC2.Test.Mc.ensure(HalC2.Mcp)
    result = delegate(context, %{"task" => "answer from gate", "target" => %{"model" => model}})
    Map.merge(context, %{delegated: result["structuredContent"], mode: :carry_on})
  end

  step "the user looks at the parent's subagents", context do
    parent = World.thread_id(context, World.current(context))
    rows = read_thread(context, parent)
    [thread] = for ["thread", ^parent, thread] <- rows, do: thread

    Map.merge(context, %{
      parent_model: thread["modelSelection"]["model"],
      subagents: for(["subagent", _, subagent] <- rows, do: subagent)
    })
  end

  step "the subagent is shown with {string}", %{args: [model]} = context do
    task_id = context.delegated["taskId"]
    assert [%{"id" => ^task_id, "model" => ^model}] = context.subagents
    context
  end

  step "the parent's model is not shown for it", context do
    assert [subagent] = context.subagents
    assert is_binary(context.parent_model) and subagent["model"] != context.parent_model
    context
  end

  # --- subagents the provider runs itself ------------------------------------------------
  # Claude's own subagents (its Agent tool) run inside the parent's Claude session, so
  # what they start and ask reaches the MC on the parent thread. The fake Claude plays
  # them on "subagent ..." messages (`test/support/fake_claude.py`).

  step "a subagent returned its result while background work it started is still running",
       context do
    context = claude_thread(context, "subagent leaves work running")
    title = World.current(context)

    World.await_thread(context, title, fn state ->
      Enum.any?(StreamState.list(state, "run"), &(&1["status"] == "completed")) and
        Enum.any?(StreamState.list(state, "subagent"), &(&1["status"] == "completed"))
    end)

    # The turn is over; the command the subagent started is what is still pending.
    World.await_row(World.thread_id(context, title), &(&1["runningBackgroundTasks"] != []))
    context
  end

  step "a subagent asks for approval to run a command", context do
    context = claude_thread(context, "subagent approve run: npm test")
    title = World.current(context)

    state =
      World.await_thread(context, title, fn state ->
        Enum.any?(StreamState.list(state, "runtime-request"), &(&1["status"] == "pending"))
      end)

    assert [%{"status" => "running", "childThreadId" => child}] =
             StreamState.list(state, "subagent")

    assert [request] = StreamState.list(state, "runtime-request")
    # The thread's sidebar row trails its stream.
    World.await_row(World.thread_id(context, title), &(&1["pendingRuntimeRequest"] != nil))
    Map.merge(context, %{request_id: request["id"], child: child, command: "npm test"})
  end

  step "five subagents each wait for approval in the parent thread", context do
    context = claude_thread(context, "five subagents approve run: npm test")
    title = World.current(context)

    state =
      World.await_thread(context, title, fn state ->
        length(
          Enum.filter(StreamState.list(state, "runtime-request"), &(&1["status"] == "pending"))
        ) ==
          5
      end)

    assert 5 = length(StreamState.list(state, "subagent"))
    requests = Enum.sort_by(StreamState.list(state, "runtime-request"), & &1["id"])
    assert [fifth] = Enum.filter(requests, &String.ends_with?(&1["id"], "-5"))
    Map.merge(context, %{request_ids: Enum.map(requests, & &1["id"]), fifth_id: fifth["id"]})
  end

  step "the user declines the fifth", context do
    assert {:ok, _} =
             HalC2.Orchestration.dispatch(%{
               "type" => "runtime-request.respond",
               "threadId" => World.thread_id(context, World.current(context)),
               "requestId" => context.fifth_id,
               "commandId" => "cmd-decline-#{System.unique_integer([:positive])}",
               "decision" => "decline"
             })

    context
  end

  step "only the fifth subagent goes on", context do
    # The decline reaches only the fifth subagent's ask, so only its Agent call returns.
    state =
      World.await_thread(context, World.current(context), fn state ->
        Enum.any?(StreamState.list(state, "subagent"), &(&1["status"] == "completed"))
      end)

    assert [%{"result" => result}] =
             Enum.filter(StreamState.list(state, "subagent"), &(&1["status"] == "completed"))

    assert result =~ "was not allowed to run npm test"
    assert 4 = Enum.count(StreamState.list(state, "subagent"), &(&1["status"] == "running"))
    context
  end

  step "the other four approvals are still listed", context do
    state = World.stream(context, World.current(context))

    pending =
      for %{"status" => "pending"} = request <- StreamState.list(state, "runtime-request"),
          do: request["id"]

    assert Enum.sort(pending) == Enum.sort(List.delete(context.request_ids, context.fifth_id))

    fifth = Enum.find(StreamState.list(state, "runtime-request"), &(&1["id"] == context.fifth_id))
    assert fifth["status"] == "resolved"
    context
  end

  step "the user looks at the parent thread", context do
    id = World.thread_id(context, World.current(context))

    Map.merge(context, %{
      parent_rows: read_thread(context, id),
      parent_row: World.row(context, World.current(context))
    })
  end

  step "the subagent's result is shown", context do
    assert [%{"status" => "completed", "result" => "Dev server started", "id" => id}] =
             for(["subagent", _, subagent] <- context.parent_rows, do: subagent)

    assert [%{"status" => "completed", "result" => "Dev server started"}] =
             for(
               ["turn-item", _, %{"type" => "subagent", "subagentId" => ^id} = item] <-
                 context.parent_rows,
               do: item
             )

    context
  end

  step "its background work is still shown as running", context do
    assert [%{"status" => "running", "id" => item_id}] =
             for(
               ["turn-item", _, %{"type" => "command_execution", "input" => "npm run dev"} = item] <-
                 context.parent_rows,
               do: item
             )

    # The thread's row lists it as pending, though the turn and the subagent are over.
    assert context.parent_row["activeRunId"] == nil

    assert [%{"taskType" => "command_execution", "description" => "npm run dev"}] =
             context.parent_row["runningBackgroundTasks"]

    assert is_binary(item_id)
    context
  end

  step "the approval is listed there", context do
    request_id = context.request_id

    assert [%{"status" => "pending", "kind" => "command"}] =
             for(["runtime-request", ^request_id, request] <- context.parent_rows, do: request)

    assert [%{"prompt" => "Bash: npm test", "status" => status}] =
             for(
               [
                 "turn-item",
                 _,
                 %{"type" => "approval_request", "requestId" => ^request_id} = item
               ] <-
                 context.parent_rows,
               do: item
             )

    assert status in ~w(waiting pending running)
    assert context.parent_row["pendingRuntimeRequest"] != nil

    # The subagent's own thread holds its task, and no request of its own.
    assert [] =
             for(
               ["runtime-request", _, request] <- read_thread(context, context.child),
               do: request
             )

    context
  end

  # An approval is accepted; a question asked without waiting (Codex's async questions,
  # `context.request`) gets its answer, which goes back as a message; one the agent waits
  # on gets `context.answers`.
  step "the user answers it", context do
    answer =
      case context[:request] do
        %{"id" => id, "responseCapability" => %{"type" => "message"}} ->
          %{
            "requestId" => id,
            "commandId" => "cmd-answer-#{System.unique_integer([:positive])}",
            "answers" => %{"0" => "Red"}
          }

        %{"id" => id} when is_map_key(context, :answers) ->
          %{
            "requestId" => id,
            "commandId" => "cmd-answer-#{System.unique_integer([:positive])}",
            "answers" => context.answers
          }

        _ ->
          %{"requestId" => context.request_id, "decision" => "accept"}
      end

    assert {:ok, _} =
             HalC2.Orchestration.dispatch(
               Map.merge(
                 %{
                   "type" => "runtime-request.respond",
                   "threadId" => World.thread_id(context, World.current(context))
                 },
                 answer
               )
             )

    context
  end

  # The fake's subagent reports "ran CMD" only when its request was allowed.
  step "the subagent continues with the answer", context do
    state =
      World.await_thread(context, World.current(context), fn state ->
        Enum.any?(StreamState.list(state, "subagent"), &(&1["status"] == "completed")) and
          Enum.all?(StreamState.list(state, "run"), &(&1["status"] == "completed"))
      end)

    assert [%{"result" => "ran npm test"}] = StreamState.list(state, "subagent")

    assert %{"status" => "resolved"} =
             StreamState.get(state, "runtime-request")[context.request_id]

    context
  end

  # A thread on the fake Claude, sent `text`.
  defp claude_thread(context, text) do
    title = "Claude thread"

    context =
      context
      |> World.agents()
      |> World.create_thread(title, nil, %{
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-haiku-4-5"}
      })
      |> Map.put(:current, title)

    {{:ok, _}, context} = World.send_message(context, title, text)
    context
  end

  # Calls the MC's MCP tool `delegate_task` as the current thread's provider. The
  # test process must have started `HalC2.Mcp` (`HalC2.Test.Mc.ensure/1`).
  defp project(context), do: World.project(context).id

  defp delegate(context, arguments),
    do: tool(World.thread_id(context, World.current(context)), "delegate_task", arguments)

  # Calls one of the MC's MCP tools as the provider of `thread_id`.
  defp tool(thread_id, name, arguments) do
    %{authorization: auth} = HalC2.Mcp.server(thread_id, "codex")

    {200, %{"result" => result}} =
      HalC2.Mcp.handle(
        auth,
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{"name" => name, "arguments" => arguments}
        })
      )

    assert result["isError"] != true, inspect(result)
    result
  end

  # A waiting parent hears the result only when its own run is already over when the
  # child finishes (otherwise the blocking call hands it over), so its run ends first.
  defp finish(context, answer) do
    title = World.current(context)
    child_id = context.delegated["childThreadId"]

    if context.mode == :wait do
      [parent_run] = World.runs(context, title)
      stop_run(context, parent_run)
    end

    World.open_gate(context, "answer", answer)

    await(
      child_id,
      &Enum.any?(StreamState.list(&1, "run"), fn run -> run["status"] == "completed" end)
    )

    context
  end

  # The child's provider asks the user (`kind` is :approval or :question), and its turn
  # stops until it has an answer. The child is the scenario's "subagent" thread.
  defp child_request(context, kind, method, params) do
    HalC2.Test.Mc.ensure(HalC2.Orchestration.SubagentWaits)
    context = put_in(context, [:threads, "subagent"], context.delegated["childThreadId"])
    World.await_latest_run(context, "subagent", "running")
    {pid, runtime} = World.codex_runtime(context, "subagent")
    rpc = System.unique_integer([:positive])
    item = "item-#{rpc}"
    send(pid, {:json_rpc, runtime.conn, {:request, rpc, method, Map.put(params, "itemId", item)}})
    request = "runtime-request:codex:#{item}"

    World.await_state(context, "subagent", fn state ->
      get_in(StreamState.get(state, "runtime-request"), [request, "status"]) == "pending"
    end)

    Map.merge(context, %{child_request: request, child_asked: kind})
  end

  defp answer(context) do
    reply =
      case context.child_asked do
        :question -> %{"answers" => %{"q1" => "Postgres"}}
        :approval -> %{"decision" => "accept"}
      end

    assert {:ok, _} =
             HalC2.Orchestration.dispatch(
               Map.merge(reply, %{
                 "type" => "runtime-request.respond",
                 "threadId" => context.delegated["childThreadId"],
                 "requestId" => context.child_request,
                 "commandId" => "cmd-answer-#{System.unique_integer([:positive])}"
               })
             )

    context
  end

  # The task's item in the parent once `fun` holds for it. The item follows the child's
  # sidebar row, so the row is flushed first.
  defp await_subagent_item(context, fun) do
    :ok = HalC2.Streams.flush_shell(context.delegated["childThreadId"])
    item_id = "turn-item:subagent:" <> context.delegated["taskId"]

    state =
      await(World.thread_id(context, World.current(context)), fn state ->
        (item = StreamState.get(state, "turn-item")[item_id]) && fun.(item)
      end)

    StreamState.get(state, "turn-item")[item_id]
  end

  # Ends the parent's turn as the agent ending it does (a steer it answers), not
  # as the user stopping it: a stop would also stop the task waking it later.
  defp stop_run(context, run) do
    title = World.current(context)
    World.send_turn(context, title, "say Carrying on")

    World.await_thread(
      context,
      title,
      &(StreamState.get(&1, "run")[run["id"]]["status"] == "completed")
    )
  end

  # The result message runs as the parent's next turn, and the agent is given it.
  defp assert_result_runs(context, title, text) do
    state =
      World.await_thread(context, title, fn state ->
        messages = StreamState.get(state, "message")

        Enum.any?(
          StreamState.list(state, "run"),
          &(&1["status"] == "completed" and messages[&1["userMessageId"]]["text"] =~ text)
        )
      end)

    assert [message] =
             Enum.filter(
               StreamState.list(state, "message"),
               &(&1["text"] =~ "<delegated_task_result")
             )

    assert message["text"] =~
             ~s(taskId="#{context.delegated["taskId"] || context.delegated["id"]}")

    assert Enum.any?(
             World.started_turns(context),
             &(&1 =~ "<delegated_task_result" and &1 =~ text)
           )

    context
  end

  # A thread as a client that opens it reads it: the snapshot of its stream.
  defp read_thread(context, thread_id) do
    shape = %{"type" => "stream", "mc" => Atom.to_string(node()), "stream" => thread_id}

    context.mc
    |> HalC2.Test.Mc.connect()
    |> HalC2.Test.Mc.sub(1, shape)
    |> snapshot([])
  end

  defp snapshot(client, rows) do
    {frame, client} =
      HalC2.Test.Mc.await(client, &(&1["id"] == 1 and &1["t"] == "snapshot"), 5_000)

    rows = rows ++ frame["rows"]
    if frame["done"], do: rows, else: snapshot(client, rows)
  end

  defp await(id, fun) do
    :ok = HalC2.Streams.subscribe(id, self(), nil)
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
    if fun.(state), do: state, else: await_next(id, fun)
  end

  defp await_next(id, fun) do
    receive do
      {:hal_c2_stream, ^id, _} ->
        state = HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
        if fun.(state), do: state, else: await_next(id, fun)
    after
      5_000 -> flunk("thread #{id} never reached the expected state")
    end
  end

  # The states a stream passed through after `seq`, from the commits already in the mailbox.
  defp events(id, seq, state) do
    receive do
      {:hal_c2_stream, ^id, {:events, events}} ->
        next =
          Enum.reduce(
            Enum.filter(events, &(&1.seq > seq)),
            state,
            &StreamState.apply_event(&2, &1)
          )

        [next | events(id, max(seq, next.seq), next)]
    after
      0 -> []
    end
  end
end
