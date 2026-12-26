defmodule HalC2.Steps.Providers.ClaudeWaits do
  @moduledoc """
  Steps for what a Claude thread waits on between turns, in
  `features/providers/claude.feature`: the answer that follows an empty turn, a delegated
  child's Monitor, and a delegated task that holds a goal. The goal's Stop hook is asked
  by the fake CLI (`asks_stop_hook` in `fake_claude.py`).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc.World

  @thread "Claude work"

  # --- an empty turn before the answer (upstream #15816) --------------------------------

  step "two background tasks of a Claude thread finish at the same moment", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "background commands: build, tests")

    World.await_runs(context, @thread, ["completed"])
    tasks = ["task-build-1", "task-tests-1"]
    id = World.thread_id(context, @thread)
    assert {:ok, waited} = HalC2.Claude.ThreadRuntime.await_background(id, tasks, true)
    assert Enum.sort(waited) == tasks
    World.await_row(id, &match?([_, _], &1["pendingBackgroundTasks"]))
    says(context, [activity("running"), notice("build"), notice("tests")])
    context
  end

  # The rows are read at each point Claude is at, the answer not yet whole.
  step "Claude ends an empty turn and starts answering right after it", context do
    says(context, [init(), empty_turn()])
    after_empty = {row(context), run_statuses(context)}
    says(context, [init(), text("Both passed")])
    World.await_runs(context, @thread, ["completed", "running"])
    Map.merge(context, %{after_empty: after_empty, answering: row(context)})
  end

  step "the thread stays working until Claude's answer is done", context do
    {row, statuses} = context.after_empty
    assert [_, _] = row["pendingBackgroundTasks"]
    assert statuses == ["completed"]

    row = context.answering
    assert row["latestRunId"] == List.last(World.runs(context, @thread))["id"]
    assert row["status"] == "running"
    context
  end

  step "the run completes once with that answer", context do
    says(context, [notice_result("Both passed"), activity("idle")])
    state = World.await_runs(context, @thread, ["completed", "completed"])
    wake = List.last(World.runs(context, @thread))

    assert ["Both passed"] ==
             for(
               %{"role" => "assistant", "runId" => run} = message <-
                 StreamState.list(state, "message"),
               run == wake["id"],
               do: message["text"]
             )

    assert row(context)["pendingBackgroundTasks"] in [nil, []]

    ends =
      for %{entity: id, patch: %{"s" => %{"status" => "completed"}}} <-
            World.stream_events(context, @thread),
          id == wake["id"],
          do: id

    assert ends == [wake["id"]]
    context
  end

  # A command ends as Claude is at the user's turn, too late for its answer: the turn
  # that would hear of it is empty, and Claude goes idle.
  step "an empty turn that nothing follows still completes the run", context do
    context = World.post_message(context, @thread, "background commands: lint")
    World.await_runs(context, @thread, ["completed", "completed", "completed"])
    context = World.post_message(context, @thread, "start and wait")
    World.await_claude(context, @thread, &World.prompt_started?/1)
    says(context, [activity("running"), text("Done here"), notice("lint", 2)])
    says(context, [Map.put(empty_turn(), "user_message_uuids", [prompt(context)])])
    assert List.last(run_statuses(context)) == "running"

    says(context, [activity("idle")])
    World.await_runs(context, @thread, List.duplicate("completed", 4))
    context
  end

  # --- a delegated child's Monitor (upstream #36339) ------------------------------------

  step "a delegated Claude child is waiting on a Monitor", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on("parent", "codex", "wait for it")

    World.await_runs(context, "parent", ["running"])

    context =
      delegate(
        context,
        "parent",
        "start a monitor and hold the turn",
        %{"target" => %{"providerInstanceId" => "claudeAgent"}},
        "codex"
      )

    World.await_state(context, "delegated", fn state ->
      Enum.any?(StreamState.list(state, "turn-item"), &(to_string(&1["output"]) =~ "task-mon-1"))
    end)

    child = World.thread_id(context, "delegated")

    assert {:ok, ["task-mon-1"]} =
             HalC2.Claude.ThreadRuntime.await_background(child, ["task-mon-1"], true)

    World.open_gate(context, "monitor-awaited")
    World.await_runs(context, "delegated", ["completed"])

    World.send_turn(context, "parent", "say Waiting for the watcher", %{
      "dispatchMode" => %{"type" => "steer_active"}
    })

    World.await_runs(context, "parent", ["completed"])
    context
  end

  # Claude answers the line in a turn of its own; the Monitor runs on.
  step "the Monitor emits a line while it is still running", context do
    says(context, [init(), text("One request so far"), notice_result("One request so far")], [
      "delegated"
    ])

    World.await_runs(context, "delegated", ["completed", "completed"])
    settled()
    context
  end

  step "the parent stays asleep and its task stays open", context do
    assert %{"status" => "running"} = task(context, "parent")
    assert run_statuses(context, "parent") == ["completed"]

    # It hears of the task once the Monitor is over and Claude has answered that.
    over = %{notice("mon") | "summary" => "The log ended"}

    says(context, [over, init(), text("Two requests"), notice_result("Two requests")], [
      "delegated"
    ])

    # What the woken agent makes of it is its own affair.
    state =
      World.await_state(context, "parent", fn state ->
        Enum.any?(StreamState.list(state, "message"), & &1["delegatedCompletion"])
      end)

    assert %{"status" => "completed"} = task(context, "parent")
    assert length(StreamState.list(state, "run")) == 2

    assert [%{"text" => woken}] =
             Enum.filter(StreamState.list(state, "message"), & &1["delegatedCompletion"])

    assert woken =~ "Two requests"
    context
  end

  # --- a goal that waits for a delegated task (upstream #30646) ---------------------------

  @objective "ship it with a delegated task"

  # The task's agent, a Codex one, runs until it is told what to say ("wait for it"). HAL-C2's
  # own tools are there from the start: Claude is started anew for a server it gains.
  step "a Claude thread has an active goal and a delegated task that will wake the thread when it finishes",
       context do
    context =
      context
      |> World.fake_providers()
      |> World.providers()
      |> World.launch_on(@thread, "claudeAgent", "/goal " <> @objective)

    World.await_value(context, @thread, fn _ -> match?(%{"status" => "active"}, goal(context)) end)

    # The title is what its result's message names: the fake answers that one.
    context = delegate(context, @thread, "wait for it", %{"title" => "The other half"})
    World.await_runs(context, "delegated", ["running"])
    context
  end

  step "the Claude turn reaches its Stop hook while that delegated task is still pending",
       context do
    World.open_gate(context, "goal-turn")
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the Stop hook defers goal re-prompting until the delegated task completes", context do
    settled()
    assert hook_answers(context) == [%{"continue" => false}]
    assert goal(context) == %{"objective" => @objective, "status" => "active", "checks" => 0}
    assert run_statuses(context) == ["completed"]
    refute "Fixing the last test" in said(context)
    # The MC's own hook is nothing to tell the user of.
    refute inspect(World.state(context, @thread).entities, limit: :infinity) =~ "Stop hook"

    World.send_turn(context, "delegated", "say Delegated work done", %{
      "dispatchMode" => %{"type" => "steer_active"}
    })

    state = World.await_runs(context, @thread, ["completed", "completed"])

    assert [%{"text" => woken}] =
             Enum.filter(StreamState.list(state, "message"), & &1["delegatedCompletion"])

    assert woken =~ "Delegated work done"
    # Then Claude's own check decides: unmet once, which prompts Claude, and then met.
    assert hook_answers(context) == [%{"continue" => false}, %{}, %{}]
    assert "Fixing the last test" in said(context)
    assert goal(context) == %{"objective" => @objective, "status" => "complete", "checks" => 1}
    context
  end

  # --- helpers ------------------------------------------------------------------------

  defp delegate(context, caller, task, input, instance \\ "claudeAgent") do
    assert {:ok, %{"taskId" => task_id}} =
             World.mcp_tool(
               context,
               caller,
               "delegate_task",
               Map.put(input, "task", task),
               instance
             )

    %{"childThreadId" => child} =
      StreamState.get(World.state(context, caller), "subagent")[task_id]

    Map.merge(context, %{task_id: task_id, threads: Map.put(context.threads, "delegated", child)})
  end

  defp task(context, caller),
    do: StreamState.get(World.state(context, caller), "subagent")[context.task_id]

  # What the end of a run started (a report to its caller, a wake) is done once these are.
  defp settled do
    for task <- Task.Supervisor.children(HalC2.Streams.Tasks) do
      ref = Process.monitor(task)
      assert_receive {:DOWN, ^ref, _, _, _}, HalC2.Test.Wait.ms()
    end
  end

  defp hook_answers(context) do
    log = World.provider_log(context, "claude")

    for %{"in" => %{"type" => "control_response", "response" => %{"response" => answer}}} <- log,
        do: answer
  end

  defp goal(context) do
    context
    |> World.state(@thread)
    |> StreamState.list("provider-thread")
    |> Enum.find_value(& &1["goal"])
  end

  defp said(context) do
    for %{"role" => "assistant", "text" => text} <-
          StreamState.list(World.state(context, @thread), "message"),
        do: text
  end

  defp run_statuses(context, title \\ @thread),
    do: context |> World.runs(title) |> Enum.map(& &1["status"])

  defp row(context) do
    :ok = HalC2.Streams.flush_shell(World.thread_id(context, @thread))
    World.row(context, @thread)
  end

  defp prompt(context), do: :sys.get_state(runtime(context, @thread)).turn.prompt.uuid

  defp runtime(context, title) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, title))
    pid
  end

  # The thread's Claude sends `messages`, which its runtime has handled on return.
  defp says(context, messages, [title] \\ [@thread]) do
    pid = runtime(context, title)
    session = :sys.get_state(pid).session
    for message <- messages, do: send(pid, {:claude, session, {:message, message}})
    :sys.get_state(pid)
  end

  defp activity(state),
    do: %{"type" => "system", "subtype" => "session_state_changed", "state" => state}

  defp init, do: %{"type" => "system", "subtype" => "init", "session_id" => "fake-session-1"}

  defp notice(name, turn \\ 1) do
    %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-#{name}-#{turn}",
      "tool_use_id" => "#{name}-#{turn}",
      "status" => "completed",
      "summary" => "#{name} completed (exit code 0)"
    }
  end

  defp text(text) do
    message = %{
      "id" => "m-waits-#{System.unique_integer([:positive])}",
      "content" => [%{"type" => "text", "text" => text}]
    }

    %{"type" => "assistant", "message" => message}
  end

  defp empty_turn, do: Map.put(notice_result(""), "num_turns", 0)

  defp notice_result(text) do
    %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "num_turns" => 1,
      "result" => text,
      "origin" => %{"kind" => "task-notification"}
    }
  end
end
