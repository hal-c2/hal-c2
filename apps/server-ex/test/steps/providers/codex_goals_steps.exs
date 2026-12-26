defmodule HalC2.Steps.Providers.CodexGoals do
  @moduledoc """
  Steps for the `/goal` scenarios of `features/providers/codex.feature`: Codex's own
  goal, which the fake app-server keeps (`test/support/fake_codex_goals.py`) and works
  toward in turns of its own.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc.World

  @thread "Codex goal"
  @objective "ship the fix"

  # The goal each command finds: one to pause is active, the others a paused one.
  @seeded %{
    "/goal pause" => "active",
    "/goal resume" => "paused",
    "/goal clear" => "paused",
    "/goal" => "paused"
  }

  step "the user sends {string} in a Codex thread", %{args: [input]} = context do
    context = World.fake_providers(context)
    # The fake goes on with the goal at once, so no grace may run out between its turns:
    # a slow runner took longer than the default five seconds and the goal was paused.
    World.put_app_env(:codex_goal_grace_ms, 3_600_000)

    if status = @seeded[input],
      do: World.put_env("FAKE_CODEX_GOAL", JSON.encode!(%{objective: @objective, status: status}))

    # Codex goes on with the goal in these scenarios, so the grace never decides one: at
    # its 5 s a slow runner paused the goal between the fake's turns.
    World.put_app_env(:codex_goal_grace_ms, 3_600_000)

    context
    |> World.launch_on(@thread, "codex", input)
    |> Map.put(:goal_input, input)
  end

  step "the thread uses Codex's goal for it", context do
    state = World.await_runs(context, @thread, ["completed"], 10_000)
    calls = goal_calls(context)

    case context.goal_input do
      "/goal " <> @objective ->
        assert [
                 {"thread/goal/get", _},
                 {"thread/goal/set", %{"objective" => @objective, "status" => "paused"}},
                 {"thread/goal/set", %{"status" => "active"} = active}
               ] = calls

        refute Map.has_key?(active, "objective")
        assert %{"objective" => @objective, "status" => "complete"} = goal(state)

      "/goal pause" ->
        assert [{"thread/goal/get", _}, {"thread/goal/set", %{"status" => "paused"}}] = calls
        assert %{"objective" => @objective, "status" => "paused"} = goal(state)

      "/goal resume" ->
        assert [{"thread/goal/get", _}, {"thread/goal/set", %{"status" => "active"}}] = calls
        assert %{"objective" => @objective, "status" => "complete"} = goal(state)

      "/goal clear" ->
        assert [{"thread/goal/get", _}, {"thread/goal/clear", _}] = calls
        assert goal(state) == nil

      "/goal" ->
        assert [{"thread/goal/get", _}] = calls
        assert "Goal paused: #{@objective}" in assistant_texts(state)
    end

    Map.put(context, :goal_state, state)
  end

  # The fake works toward an active goal in two turns of its own after the one that
  # set it, completing it in the last.
  step "while a goal is active, Codex's follow-up turns stay in the same run and the thread stays Working",
       context do
    state = context.goal_state
    assert [run] = StreamState.list(state, "run")
    turns = StreamState.list(state, "provider-turn")

    case context.goal_input do
      input when input in ["/goal #{@objective}", "/goal resume"] ->
        native = Enum.map(turns, &get_in(&1, ["nativeTurnRef", "nativeId"]))

        expected =
          if input == "/goal resume",
            do: ["goal-turn-1", "goal-turn-2"],
            else: [first_turn(native), "goal-turn-1", "goal-turn-2"]

        assert native == expected
        assert [attempt] = StreamState.list(state, "run-attempt")
        assert attempt["runId"] == run["id"]

        assert Enum.all?(
                 turns,
                 &(&1["runAttemptId"] == attempt["id"] and &1["status"] == "completed")
               )

        # Working until the last of them ended.
        assert Enum.all?(turns, &(&1["completedAt"] <= run["completedAt"]))
        assert run_running_through_turns?(context)

        assert ["Working toward the goal (1)", "Working toward the goal (2)"] --
                 assistant_texts(state) == []

      _ ->
        assert turns == []
    end

    context
  end

  # The goal's first turn stays open, with a command it started left running in the
  # background (cmd-goal-bg), until the gate "goal-first-turn" opens; each turn Codex
  # then starts for the goal waits for the gate "goal-turn-N" (fake_codex_goals.py).
  step "a Codex thread is working toward a goal", context do
    step_working_toward_goal(context)
  end

  # The grace is cut short for the test; the run waits it out on the runtime's timer.
  # Codex never starts its next turn: its gate stays shut.
  step "the run ends and Codex does not continue the goal within five seconds", context do
    World.put_app_env(:codex_goal_grace_ms, 200)
    World.open_gate(context, "goal-first-turn")
    state = World.await_runs(context, @thread, ["completed"])
    assert [_first_turn] = StreamState.list(state, "provider-turn")
    Map.put(context, :goal_state, state)
  end

  step "the goal shows as paused", context do
    assert %{"status" => "paused", "objective" => @objective} = goal(context.goal_state)

    assert [{"thread/goal/set", %{"status" => "paused"}} | _] =
             context |> goal_calls() |> Enum.reverse()

    context
  end

  step "a turn Codex starts for it later is stopped", context do
    {_pid, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "turn/started", %{
      "threadId" => runtime.native_thread_id,
      "turn" => %{"id" => "late-goal-turn", "status" => "inProgress"}
    })

    World.await_provider_log(
      context,
      "codex",
      &match?(
        %{"in" => %{"method" => "turn/interrupt", "params" => %{"turnId" => "late-goal-turn"}}},
        &1
      )
    )

    # Stopping it started no run.
    assert ["completed"] ==
             World.stream(context, @thread) |> StreamState.list("run") |> statuses()

    context
  end

  step "the goal never shows as paused while it starts", context do
    World.await_runs(context, @thread, ["completed"], 10_000)
    id = World.thread_id(context, @thread)

    shown =
      HalC2.Store.path()
      |> HalC2.Store.reduce_stream(id, 0, [], fn event, acc ->
        if event.kind == "provider-thread", do: [inspect(event.patch) | acc], else: acc
      end)

    assert Enum.any?(shown, &(&1 =~ ~s("goal")))
    refute Enum.any?(shown, &(&1 =~ ~s("goal") and &1 =~ ~s("paused")))
    context
  end

  step "Codex is asked to start working toward {string}", %{args: [objective]} = context do
    turn_start =
      World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))

    texts = for %{"text" => text} <- get_in(turn_start, ["in", "params", "input"]), do: text
    assert Enum.any?(texts, &(&1 =~ "Start working toward this goal: #{objective}"))
    context
  end

  step "Codex is told the goal {string} is already set and is not to create it",
       %{args: [objective]} = context do
    World.await_runs(context, @thread, ["completed"], 10_000)

    turn_start =
      World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))

    [text] = for %{"text" => text} <- get_in(turn_start, ["in", "params", "input"]), do: text
    assert text =~ "goal is already set, so do not create it again"
    assert String.ends_with?(text, "Start working toward this goal: #{objective}")
    context
  end

  # The fake calls Codex's own tool for a new goal when the prompt reads as asking for one.
  step "Codex does not try to create a second goal", context do
    items = context |> World.stream(@thread) |> StreamState.list("turn-item")
    refute Enum.any?(items, &(&1["toolName"] == "create_goal"))
    context
  end

  step "a Codex thread is working toward {string}", %{args: [objective]} = context do
    context = World.fake_providers(context)
    World.put_env("FAKE_CODEX_GOAL", JSON.encode!(%{objective: objective, status: "active"}))
    Map.put(context, :goal_objective, objective)
  end

  # Counted as Codex counts them, in Unicode scalar values, not bytes.
  step ~r/^the user sends "(?<command>[^"]+)" with an objective of (?<count>[\d,]+) characters$/,
       %{args: [command, count]} = context do
    objective = String.duplicate("é", count |> String.replace(",", "") |> String.to_integer())
    text = "#{command} #{objective}"
    context = World.launch_on(context, @thread, "codex", text)
    Map.put(context, :goal_text, text)
  end

  step ~r/^the turn fails saying the objective has (?<count>[\d,]+) characters and must be at most (?<max>[\d,]+)$/,
       %{args: [count, max]} = context do
    state = World.await_runs(context, @thread, ["failed"])
    assert [run] = StreamState.list(state, "run")
    failure = inspect(run["failure"] || run)
    assert failure =~ "#{count} characters"
    assert failure =~ "at most #{max}"
    assert goal_calls(context) == []
    Map.put(context, :goal_state, state)
  end

  step "the message stays in the thread", context do
    assert context.goal_text in (context.goal_state
                                 |> StreamState.list("message")
                                 |> Enum.filter(&(&1["role"] == "user"))
                                 |> Enum.map(& &1["text"]))

    context
  end

  step "the thread is still working toward {string}", %{args: [objective]} = context do
    {:ok, _} = World.send_message(context, @thread, "/goal") |> elem(0)
    state = World.await_runs(context, @thread, ["failed", "completed"])
    assert "Goal active: #{objective}" in assistant_texts(state)
    refute Enum.any?(goal_calls(context), &match?({"thread/goal/" <> m, _} when m != "get", &1))
    context
  end

  # Codex starts the goal's next turn as the first ends; the command the first turn
  # left running finishes during it.
  step "a background command the agent started finishes", context do
    World.open_gate(context, "goal-turn-1")
    World.open_gate(context, "goal-first-turn")

    state =
      World.await_state(context, @thread, fn state ->
        Enum.any?(
          StreamState.list(state, "provider-turn"),
          &(get_in(&1, ["nativeTurnRef", "nativeId"]) == "goal-turn-1" and
              &1["status"] == "running")
        )
      end)

    [first | _] =
      state
      |> StreamState.list("provider-turn")
      |> Enum.map(&get_in(&1, ["nativeTurnRef", "nativeId"]))

    finish_command(context, @thread, first, "cmd-goal-bg", "npm test -- --watch")
    context
  end

  step "its result is steered into the running turn", context do
    steer =
      World.await_provider_log(
        context,
        "codex",
        &match?(%{"in" => %{"method" => "turn/steer"}}, &1),
        10_000
      )

    assert %{"expectedTurnId" => "goal-turn-1", "input" => [%{"text" => text} | _]} =
             steer["in"]["params"]

    assert text =~ "npm test -- --watch"

    # It joined the goal's run instead of waiting behind it.
    state =
      World.await_state(context, @thread, fn state ->
        Enum.any?(assistant_texts(state), &String.starts_with?(&1, "steered: "))
      end)

    assert ["running"] = state |> StreamState.list("run") |> statuses()
    :ok = HalC2.Orchestration.Wake.drain()
    assert [_once] = steers(context)
    context
  end

  # The same command in a thread with no goal: its result waits for the turn that is
  # running to end, and is not steered into it.
  step "outside a goal the same result waits for the run to end", context do
    title = "Codex without a goal"

    # The command outlives the turn that started it; another turn runs when it ends.
    context = World.launch_on(context, title, "codex", "start the dev server in the background")
    World.await_runs(context, title, ["completed"])
    await_item(context, title, "cmd-bg", "running")

    [%{"nativeTurnRef" => %{"nativeId" => turn}}] =
      World.stream(context, title) |> StreamState.list("provider-turn")

    {{:ok, _}, context} = World.send_message(context, title, "wait")
    World.await_runs(context, title, ["completed", "running"])
    steers = length(steers(context))
    finish_command(context, title, turn, "cmd-bg", "npm run dev")

    # The wake waits as a run of its own behind the turn that runs.
    World.await_runs(context, title, ["completed", "running", "queued"])
    :ok = HalC2.Orchestration.Wake.drain()
    assert length(steers(context)) == steers
    context
  end

  # The goal's first turn ends with the goal still active; Codex's next turn waits for
  # its gate, and the command the first turn left running finishes meanwhile.
  step "a background command the agent started finishes between the goal's turns", context do
    World.open_gate(context, "goal-first-turn")

    state =
      World.await_state(context, @thread, fn state ->
        match?([%{"status" => "completed"}], StreamState.list(state, "provider-turn"))
      end)

    [%{"nativeTurnRef" => %{"nativeId" => first}}] = StreamState.list(state, "provider-turn")
    # Behind the runtime's handling of the turn's end: the run waits for Codex's next turn.
    assert {_pid, %{goal_hold: hold}} = World.codex_runtime(context, @thread)
    assert hold != nil
    finish_command(context, @thread, first, "cmd-goal-bg", "npm test -- --watch")
    # Behind the runtime's handling of the command's end.
    World.codex_runtime(context, @thread)
    context
  end

  # Nothing is queued behind the goal's run, and nothing is steered while no turn runs.
  step "its result waits for the goal's next turn instead of the end of the run", context do
    :ok = HalC2.Orchestration.Wake.drain()
    assert ["running"] = World.stream(context, @thread) |> StreamState.list("run") |> statuses()
    assert steers(context) == []
    context
  end

  step "it is steered into that turn as it starts, once", context do
    World.open_gate(context, "goal-turn-1")

    steer =
      World.await_provider_log(
        context,
        "codex",
        &match?(%{"in" => %{"method" => "turn/steer"}}, &1),
        10_000
      )

    assert %{"expectedTurnId" => "goal-turn-1", "input" => [%{"text" => text} | _]} =
             steer["in"]["params"]

    assert text =~ "npm test -- --watch"

    state =
      World.await_state(context, @thread, fn state ->
        Enum.any?(assistant_texts(state), &String.starts_with?(&1, "steered: "))
      end)

    # It joined the goal's run, and nothing else carries it.
    :ok = HalC2.Orchestration.Wake.drain()
    assert ["running"] = state |> StreamState.list("run") |> statuses()

    assert ["running"] =
             World.stream(context, @thread) |> StreamState.list("run") |> statuses()

    assert [_once] = steers(context)
    context
  end

  # --- a goal that waits for a delegated task (upstream #34898) ---------------------------

  # The task's agent runs until it is told what to say ("wait for it").
  step "a Codex thread is working toward a goal and has a pending delegated task wake", context do
    context = step_working_toward_goal(context)

    assert {:ok, %{"taskId" => task}} =
             World.mcp_tool(context, @thread, "delegate_task", %{"task" => "wait for it"})

    %{"childThreadId" => child} =
      context |> World.stream(@thread) |> StreamState.get("subagent") |> Map.fetch!(task)

    context =
      Map.merge(context, %{
        task_id: task,
        threads: Map.put(context.threads, "delegated", child)
      })

    World.await_runs(context, "delegated", ["running"])
    context
  end

  # Codex starts its next turn for the goal with the end of this one.
  step "the current turn finishes", context do
    World.open_gate(context, "goal-turn-1")
    World.open_gate(context, "goal-first-turn")
    Map.put(context, :goal_state, World.await_runs(context, @thread, ["completed"]))
  end

  step "the goal pauses and any immediate continuation turn is stopped instead of re-prompting",
       context do
    World.await_provider_log(
      context,
      "codex",
      &match?(
        %{"in" => %{"method" => "turn/interrupt", "params" => %{"turnId" => "goal-turn-1"}}},
        &1
      )
    )

    assert %{"status" => "paused", "objective" => @objective} = goal(context.goal_state)
    assert {"thread/goal/set", %{"status" => "paused"}} = context |> goal_calls() |> List.last()

    # The run was one turn, the task still works, and Codex was asked nothing more.
    state = World.stream(context, @thread)
    assert ["completed"] == state |> StreamState.list("run") |> statuses()
    assert [_first_turn] = StreamState.list(state, "provider-turn")
    assert %{"status" => "running"} = StreamState.get(state, "subagent")[context.task_id]
    context
  end

  step ~r/^the user checks "\/goal" while waiting$/, context do
    World.send_turn(context, @thread, "/goal")
    state = World.await_runs(context, @thread, ["completed", "completed"])
    assert "Goal paused: #{@objective}" in assistant_texts(state)
    assert %{"status" => "paused"} = goal(state)
    context
  end

  step "the delegated task wake later arrives", context do
    World.send_turn(context, "delegated", "say Delegated work done", %{
      "dispatchMode" => %{"type" => "steer_active"}
    })

    context
  end

  step "the goal resumes on the wake turn", context do
    state =
      World.await_state(context, @thread, &match?(%{"status" => "active"}, goal(&1)), 10_000)

    assert [_goal, _look, wake] =
             state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

    assert wake["status"] == "running"
    message = StreamState.get(state, "message")[wake["userMessageId"]]
    assert message["delegatedCompletion"]["taskIds"] == [context.task_id]

    # Codex took the result in a turn, and the goal was made active in it, not before.
    assert [{"turn/start", %{"input" => [%{"text" => text} | _]}}, {"thread/goal/set", set}] =
             for(
               %{"in" => %{"method" => method, "params" => params}} <-
                 World.provider_log(context, "codex"),
               method in ["turn/start", "thread/goal/set"],
               do: {method, params}
             )
             |> Enum.take(-2)

    assert text =~ "Delegated work done"
    assert %{"status" => "active"} = set
    context
  end

  # --- helpers ------------------------------------------------------------------------

  defp step_working_toward_goal(context) do
    context = World.fake_providers(context)
    World.put_env("FAKE_CODEX_GOAL_GATED", "1")
    World.put_env("FAKE_CODEX_GATE", Path.join(context.mc.home, "gate"))
    World.put_app_env(:codex_goal_grace_ms, 3_600_000)
    context = World.launch_on(context, @thread, "codex", "/goal #{@objective}")
    World.await_provider_log(context, "codex", &goal_set?(&1, "active"))
    await_item(context, @thread, "cmd-goal-bg", "running")
    context
  end

  defp await_item(context, title, native, status) do
    World.await_state(context, title, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(get_in(&1, ["nativeItemRef", "nativeId"]) == native and &1["status"] == status)
      )
    end)
  end

  # Codex reports the command the turn `turn` left running as finished.
  defp finish_command(context, title, turn, item, command) do
    {_pid, runtime} = World.codex_runtime(context, title)

    World.codex_notify(context, title, "item/completed", %{
      "threadId" => runtime.native_thread_id,
      "turnId" => turn,
      "item" => %{
        "type" => "commandExecution",
        "id" => item,
        "command" => command,
        "status" => "completed",
        "aggregatedOutput" => "done",
        "exitCode" => 0
      }
    })
  end

  defp steers(context),
    do:
      for(
        %{"in" => %{"method" => "turn/steer"}} = entry <- World.provider_log(context, "codex"),
        do: entry
      )

  defp goal_calls(context) do
    for %{"in" => %{"method" => "thread/goal/" <> _ = method} = msg} <-
          World.provider_log(context, "codex"),
        do: {method, msg["params"]}
  end

  defp goal_set?(entry, status),
    do:
      match?(
        %{"in" => %{"method" => "thread/goal/set", "params" => %{"status" => ^status}}},
        entry
      )

  defp goal(state) do
    assert [thread] = StreamState.list(state, "provider-thread")
    thread["goal"]
  end

  defp assistant_texts(state) do
    for %{"role" => "assistant", "text" => text} <- StreamState.list(state, "message"), do: text
  end

  defp statuses(runs), do: Enum.map(runs, & &1["status"])

  defp first_turn([first | _]), do: first

  # Every provider turn of the run but the last ended while the run was still
  # running: the run's own events say it stayed running until the last one ended.
  defp run_running_through_turns?(context) do
    id = World.thread_id(context, @thread)

    events =
      HalC2.Store.path()
      |> HalC2.Store.reduce_stream(id, 0, [], &[&1 | &2])
      |> Enum.reverse()

    completed_runs =
      Enum.filter(
        events,
        &(&1.kind == "run" and inspect(&1.patch) =~ ~s("completed"))
      )

    last_turn_done =
      events
      |> Enum.filter(&(&1.kind == "provider-turn" and inspect(&1.patch) =~ ~s("completed")))
      |> List.last()

    match?([_], completed_runs) and hd(completed_runs).seq >= last_turn_done.seq
  end
end
