defmodule HalC2.CodexGoalRuntimeTest do
  # A Codex goal's run waits between turns for Codex's next one, with a grace timer.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}

  @moduletag :tmp_dir
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    HalC2.Test.Env.put_app(:home, dir)
    HalC2.Test.Env.put_app(:codex_command, ["python3", "-u", @fake_codex])
    # The test fires the grace itself.
    HalC2.Test.Env.put_app(:codex_goal_grace_ms, 3_600_000)
    HalC2.Test.Env.put_system("FAKE_CODEX_GOAL_STALL", "1")
    on_exit(fn -> HalC2.Test.Machines.refuse_changes(nil) end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Orchestration.TurnWatch)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})

    for registry <- [HalC2.Claude.Registry, HalC2.Acp.Registry, HalC2.Pi.Registry],
        do: start_supervised!({Registry, keys: :unique, name: registry}, id: registry)

    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    %{work: work}
  end

  # The run the app-server's exit failed kept the goal's grace, and the grace then
  # ended a turn that was no longer there, crashing the thread's runtime.
  test "a goal's run whose app-server exits between turns fails, and its grace ends nothing",
       %{work: work} do
    thread_id = "thread-goal"
    start_goal_run(thread_id, work)

    [{pid, _}] = await(fn -> Registry.lookup(HalC2.Codex.Registry, thread_id) end)
    %{goal_hold: hold, conn: conn} = await_state(pid, &(&1.goal_hold != nil))
    assert ["running"] = statuses(thread_id)

    ref = Process.monitor(conn)
    os_pid = HalC2.Subprocess.os_pid(:sys.get_state(conn).sub)
    {_, 0} = System.cmd("kill", ["-9", Integer.to_string(os_pid)])
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    assert %{turn: nil, goal_hold: nil} = await_state(pid, &(&1.conn == nil))
    assert ["failed"] = statuses(thread_id)

    send(pid, {:goal_grace, hold})
    assert %{turn: nil} = :sys.get_state(pid)
    assert ["failed"] = statuses(thread_id)
  end

  # Codex finishes the goal while the MC still waits for its answer to the goal being
  # set active (the fake reports the completion ahead of that answer), so the report
  # is already queued when the answer is read. Keeping the goal active would hold the
  # run until the grace paused it.
  test "a goal Codex finished before the MC heard the activation answer is complete, not active",
       %{work: work} do
    HalC2.Test.Env.put_system("FAKE_CODEX_GOAL_FINISH_FIRST", "1")
    thread_id = "thread-goal-done"
    start_goal_run(thread_id, work)

    [{pid, _}] = await(fn -> Registry.lookup(HalC2.Codex.Registry, thread_id) end)
    state = await_state(pid, &(&1.turn == nil and &1.goal != nil))
    assert %{goal_hold: nil, goal: %{"status" => "complete"}} = state
    assert ["completed"] = statuses(thread_id)
  end

  # Codex finishes the goal just before the user's clear or pause reaches it, so its
  # report that the goal is complete is queued ahead of the answer. The answer is newer:
  # the goal stays cleared or paused.
  for {command, expected} <- [{"/goal clear", nil}, {"/goal pause", "paused"}] do
    test "#{command} answered after Codex reported the goal complete keeps the answer",
         %{work: work} do
      HalC2.Test.Env.put_system(
        "FAKE_CODEX_GOAL",
        ~s({"objective": "ship the fix", "status": "active"})
      )

      HalC2.Test.Env.put_system("FAKE_CODEX_GOAL_DONE_BEFORE_STOP", "1")

      thread_id = "thread-goal-#{String.replace(unquote(command), " ", "-")}"
      start_goal_run(thread_id, work, unquote(command))

      [{pid, _}] = await(fn -> Registry.lookup(HalC2.Codex.Registry, thread_id) end)
      state = await_state(pid, &(&1.turn == nil))
      assert get_in(state.goal, ["status"]) == unquote(expected)
      assert ["completed"] = statuses(thread_id)
    end
  end

  # Codex's report of the context's usage reaches the turn it runs in as it comes: a
  # goal's later turn, which the run's attempt names from its start, shows it while it
  # is still running (the goals property's counterexample, a continue then a report).
  test "a goal's later turn keeps the usage Codex reports in it while it runs",
       %{work: work} do
    thread_id = "thread-goal-usage"
    start_goal_run(thread_id, work)

    [{pid, _}] = await(fn -> Registry.lookup(HalC2.Codex.Registry, thread_id) end)
    %{conn: conn, native_thread_id: native} = await_state(pid, &(&1.goal_hold != nil))

    notify = fn method, params ->
      send(pid, {:json_rpc, conn, {:notification, method, Map.put(params, "threadId", native)}})
    end

    notify.("turn/started", %{"turn" => %{"id" => "goal-turn-1", "status" => "inProgress"}})
    GenServer.call(pid, :settle)
    assert nil == attempt_turn(thread_id)["tokenUsage"]

    notify.("thread/tokenUsage/updated", %{
      "turnId" => "goal-turn-1",
      "tokenUsage" => %{"last" => %{"totalTokens" => 5}}
    })

    GenServer.call(pid, :settle)
    assert ["running"] = statuses(thread_id)

    assert %{"id" => "provider-turn:codex:goal-turn-1", "tokenUsage" => usage} =
             attempt_turn(thread_id)

    assert %{"usedTokens" => 5, "updatedAt" => at} = usage
    assert is_binary(at)
  end

  # A goal's run is several of Codex's turns: each records what it used itself.
  test "each of a goal's turns records its own tokens", %{work: work} do
    thread_id = "thread-goal-turn-usage"
    start_goal_run(thread_id, work)

    [{pid, _}] = await(fn -> Registry.lookup(HalC2.Codex.Registry, thread_id) end)
    %{conn: conn, native_thread_id: native} = await_state(pid, &(&1.goal_hold != nil))

    notify = fn method, params ->
      send(pid, {:json_rpc, conn, {:notification, method, Map.put(params, "threadId", native)}})
    end

    for {id, total} <- [{"goal-turn-1", 700}, {"goal-turn-2", 1000}] do
      notify.("turn/started", %{"turn" => %{"id" => id, "status" => "inProgress"}})

      notify.("thread/tokenUsage/updated", %{
        "turnId" => id,
        "tokenUsage" => %{
          "total" => %{"inputTokens" => total, "outputTokens" => 50},
          "last" => %{"totalTokens" => total + 50}
        }
      })

      GenServer.call(pid, :settle)

      assert %{"turnTokenUsage" => %{"usageStatus" => "partial"}} = attempt_turn(thread_id)
      notify.("turn/completed", %{"turn" => %{"id" => id, "status" => "completed"}})
      GenServer.call(pid, :settle)
      used = %{"goal-turn-1" => {700, 50}, "goal-turn-2" => {300, 0}}[id]

      assert %{"turnTokenUsage" => %{"usageStatus" => "complete"} = usage} =
               attempt_turn(thread_id)

      assert {usage["inputTokens"], usage["outputTokens"]} == used
    end
  end

  # Codex names the turn and thread each usage report is of. A report of another turn
  # (one that ended before the running turn's start was answered, say) or of a thread
  # that is not the conversation's is not the running turn's to keep, nor the meter's.
  test "a running turn keeps only the usage Codex reports of it", %{work: work} do
    thread_id = "thread-goal-usage-other"
    start_goal_run(thread_id, work)

    [{pid, _}] = await(fn -> Registry.lookup(HalC2.Codex.Registry, thread_id) end)
    %{conn: conn, native_thread_id: native} = await_state(pid, &(&1.goal_hold != nil))

    notify = fn method, params ->
      send(
        pid,
        {:json_rpc, conn, {:notification, method, Map.put_new(params, "threadId", native)}}
      )
    end

    notify.("turn/started", %{"turn" => %{"id" => "goal-turn-1", "status" => "inProgress"}})
    GenServer.call(pid, :settle)
    meter = provider_thread(thread_id)["contextUsage"]

    notify.("thread/tokenUsage/updated", %{
      "turnId" => "an-earlier-turn",
      "tokenUsage" => %{"last" => %{"totalTokens" => 7}}
    })

    notify.("thread/tokenUsage/updated", %{
      "threadId" => "another-thread",
      "turnId" => "goal-turn-1",
      "tokenUsage" => %{"last" => %{"totalTokens" => 9}}
    })

    GenServer.call(pid, :settle)
    assert nil == attempt_turn(thread_id)["tokenUsage"]
    assert meter == provider_thread(thread_id)["contextUsage"]

    notify.("thread/tokenUsage/updated", %{
      "turnId" => "goal-turn-1",
      "tokenUsage" => %{"last" => %{"totalTokens" => 5}}
    })

    GenServer.call(pid, :settle)
    assert %{"usedTokens" => 5} = attempt_turn(thread_id)["tokenUsage"]
  end

  # The run goes on after the goal's turn, but the turn's images are its own: they join
  # its reply as it ends, and one still generating does not go on in the next turn.
  test "a goal turn's images join its reply while the run goes on", %{work: work} do
    thread_id = "thread-goal-images"
    start_goal_run(thread_id, work)

    [{pid, _}] = await(fn -> Registry.lookup(HalC2.Codex.Registry, thread_id) end)
    %{conn: conn, native_thread_id: native} = await_state(pid, &(&1.goal_hold != nil))

    notify = fn method, params ->
      params = Map.merge(%{"threadId" => native, "turnId" => "goal-turn-1"}, params)
      send(pid, {:json_rpc, conn, {:notification, method, params}})
    end

    image = %{"type" => "imageGeneration", "id" => "image-1", "status" => "inProgress"}
    saved = %{image | "status" => "completed"} |> Map.put("savedPath", "/images/fox.png")

    notify.("turn/started", %{"turn" => %{"id" => "goal-turn-1", "status" => "inProgress"}})
    notify.("item/started", %{"item" => image})
    notify.("item/completed", %{"item" => saved})
    notify.("item/started", %{"item" => %{image | "id" => "image-2"}})

    notify.("turn/completed", %{"turn" => %{"id" => "goal-turn-1", "status" => "completed"}})
    GenServer.call(pid, :settle)

    assert ["running"] = statuses(thread_id)
    replies = for m <- list(thread_id, "message"), m["role"] == "assistant", do: m["text"]
    assert "![](</images/fox.png>)" in replies

    calls = for i <- list(thread_id, "turn-item"), i["toolName"] == "image_generation", do: i

    assert ["completed", "cancelled"] =
             calls |> Enum.sort_by(& &1["ordinal"]) |> Enum.map(& &1["status"])

    # The other image arrives after all, in the reply its turn ended with.
    notify.("item/completed", %{
      "item" => %{saved | "id" => "image-2", "savedPath" => "/images/owl.png"}
    })

    GenServer.call(pid, :settle)
    replies = for m <- list(thread_id, "message"), m["role"] == "assistant", do: m["text"]
    assert "![](</images/fox.png>)\n\n![](</images/owl.png>)" in replies
    calls = for i <- list(thread_id, "turn-item"), i["toolName"] == "image_generation", do: i
    assert Enum.all?(calls, &(&1["status"] == "completed"))
  end

  # A command the goal's first turn left in the background finishes during a later
  # turn, after Codex took the goal out of active (it ran out of budget) but while the
  # turn still runs. The result is the running turn's: steered into it, not queued in a
  # run behind it (the goals property's counterexample, main check 50843954435).
  test "a background result during a goal turn Codex took out of active is steered into it",
       %{work: work, tmp_dir: dir} do
    trace = Path.join(dir, "codex.log")
    keep_turn = Path.join(dir, "keep-turn")
    File.touch!(keep_turn)
    HalC2.Test.Env.put_system("FAKE_CODEX_TRACE", trace)
    HalC2.Test.Env.put_system("FAKE_CODEX_KEEP_TURN", keep_turn)
    HalC2.Test.Env.put_system("FAKE_CODEX_GOAL_BACKGROUND", "1")
    start_supervised!(HalC2.Orchestration.Wake)

    thread_id = "thread-goal-bg-budget"
    start_goal_run(thread_id, work)

    [{pid, _}] = await(fn -> Registry.lookup(HalC2.Codex.Registry, thread_id) end)
    %{conn: conn, native_thread_id: native} = await_state(pid, &(&1.goal_hold != nil))

    ["provider-turn:codex:" <> first] =
      Enum.map(list(thread_id, "provider-turn"), & &1["id"])

    notify = fn method, params ->
      send(pid, {:json_rpc, conn, {:notification, method, Map.put(params, "threadId", native)}})
    end

    # Codex's next turn for the goal, the one a steer reaches.
    HalC2.JsonRpc.Connection.call(conn, "test/turn", %{
      "threadId" => native,
      "turnId" => "goal-turn-1"
    })

    notify.("turn/started", %{"turn" => %{"id" => "goal-turn-1", "status" => "inProgress"}})

    notify.("thread/goal/updated", %{
      "goal" => %{"objective" => "ship the fix", "status" => "budgetLimited", "tokensUsed" => 10}
    })

    notify.("item/completed", %{
      "turnId" => first,
      "item" => %{
        "type" => "commandExecution",
        "id" => "cmd-goal-bg",
        "command" => "npm test -- --watch",
        "processId" => "4276",
        "source" => "unifiedExecStartup",
        "status" => "completed",
        "exitCode" => 0,
        "aggregatedOutput" => "42 passed\n"
      }
    })

    GenServer.call(pid, :settle)
    :ok = HalC2.Orchestration.Wake.drain()
    GenServer.call(pid, :settle)

    assert ["running"] = statuses(thread_id)

    steers =
      trace
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)
      |> Enum.count(&match?(%{"in" => %{"method" => "turn/steer"}}, &1))

    assert steers == 1
  end

  defp provider_thread(thread_id) do
    state = HalC2.Streams.ensure(thread_id) |> HalC2.Streams.Server.state()
    state |> StreamState.list("provider-thread") |> List.first()
  end

  # The provider turn the thread's run attempt names.
  defp attempt_turn(thread_id) do
    state = HalC2.Streams.ensure(thread_id) |> HalC2.Streams.Server.state()
    [attempt] = StreamState.list(state, "run-attempt")
    StreamState.get(state, "provider-turn")[attempt["providerTurnId"]]
  end

  # hal-c2#4348: the paused goal was written before Codex was asked to stop its turn, so
  # with the store holding that write the stop read as one that could not be delivered.
  test "a stop of a goal's turn is answered while the store holds the paused goal",
       %{work: work, tmp_dir: dir} do
    HalC2.Test.Env.put_system("FAKE_CODEX_GOAL_GATED", "1")
    HalC2.Test.Env.put_system("FAKE_CODEX_GATE", dir)
    thread_id = "thread-goal-stopped"
    start_goal_run(thread_id, work)

    [{pid, _}] = await(fn -> Registry.lookup(HalC2.Codex.Registry, thread_id) end)

    %{turn: turn} =
      await_state(pid, fn state ->
        match?(%{goal: %{"status" => "active"}, turn: %{native_turn_id: <<_::binary>>}}, state)
      end)

    # A stop that waits on the write is given up a second after it was made.
    HalC2.Test.Env.put_app(:effect_attempt_limits, %{"provider-turn.interrupt" => 2_000})
    HalC2.Test.Env.put_app(:store_hook, {__MODULE__, :hold_write, [self(), thread_id]})
    stop = Task.async(fn -> HalC2.Codex.ThreadRuntime.interrupt(thread_id, turn.ids.run) end)

    assert_receive {:appending, store}, 5_000
    answer = Task.await(stop)
    Application.delete_env(:hal_c2, :store_hook)
    send(store, :go)
    assert answer == :ok

    assert %{goal: %{"status" => "paused"}} = await_state(pid, &(&1.turn == nil))
    assert ["interrupted"] = statuses(thread_id)
  end

  @doc false
  def hold_write(test, thread_id, :append_change, thread_id) do
    send(test, {:appending, self()})
    receive do: (:go -> :ok)
  end

  def hold_write(_test, _thread_id, _stage, _stream), do: :ok

  defp start_goal_run(thread_id, work, text \\ "/goal ship the fix") do
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)
    selection = %{"instanceId" => "codex", "model" => "gpt-5.4"}

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => thread_id,
        "projectId" => "project-1",
        "title" => "Goal",
        "modelSelection" => selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => thread_id,
        "messageId" => "m1",
        "text" => text,
        "attachments" => [],
        "modelSelection" => selection,
        "dispatchMode" => %{"type" => "start_immediately"}
      })
  end

  # The activation is asked for once the wake's turn runs. The goal stayed paused for good
  # when Codex refused it, as nothing remembered what it had waited for.
  test "a goal Codex would not take up again on its wake goes on in the next turn",
       %{work: work, tmp_dir: dir} do
    refuse = Path.join(dir, "refuse-goal")
    HalC2.Test.Env.put_system("FAKE_CODEX_GOAL_REFUSE", refuse)
    thread_id = "thread-goal-refused"
    start_goal_run(thread_id, work)

    [{pid, _}] = await(fn -> Registry.lookup(HalC2.Codex.Registry, thread_id) end)
    %{goal_hold: hold, native_thread_id: native} = await_state(pid, &(&1.goal_hold != nil))
    send(pid, {:goal_grace, hold})
    assert %{goal: %{"status" => "paused"}} = await_state(pid, &(&1.turn == nil))
    # As `pause_for_wake/1` leaves it with a task's result still to come.
    :sys.replace_state(pid, &%{&1 | goal_waits: native})

    File.touch!(refuse)
    send_text(thread_id, "m2", "the worker is done")
    await(fn -> if statuses(thread_id) == ["completed", "completed"], do: true, else: [] end)

    assert %{goal: %{"status" => "paused"}, goal_waits: ^native} =
             await_state(pid, &(&1.turn == nil))

    File.rm!(refuse)
    send_text(thread_id, "m3", "carry on")

    assert %{goal: %{"status" => "active"}, goal_waits: nil} =
             await_state(pid, &(&1.goal_hold not in [nil, hold]))
  end

  defp send_text(thread_id, message_id, text) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => thread_id,
        "messageId" => message_id,
        "text" => text,
        "attachments" => [],
        "dispatchMode" => %{"type" => "start_immediately"}
      })
  end

  # The stop of a goal's run the store failed between its turns wrote the turn Codex had
  # completed as interrupted.
  test "a goal's run the store fails between turns fails, its completed turn kept",
       %{work: work} do
    thread_id = "thread-goal-unrecorded"
    HalC2.Test.Env.put_app(:unrecorded_retry_ms, 20)
    start_goal_run(thread_id, work)
    [{pid, _}] = await(fn -> Registry.lookup(HalC2.Codex.Registry, thread_id) end)
    %{conn: conn, native_thread_id: native} = await_state(pid, &(&1.goal_hold != nil))
    assert ["completed"] = provider_turns(thread_id)

    # Codex reports what the goal used so far, which the store refuses.
    HalC2.Test.Machines.refuse_changes(thread_id)
    goal = %{"objective" => "ship the fix", "status" => "active", "tokensUsed" => 10}
    params = %{"threadId" => native, "goal" => goal}
    send(pid, {:json_rpc, conn, {:notification, "thread/goal/updated", params}})
    assert %{turn: nil, goal_hold: nil} = :sys.get_state(pid)
    HalC2.Test.Machines.refuse_changes(nil)

    assert %{"status" => "failed", "failure" => "The MC could not write its database." <> _} =
             await_run(thread_id)

    assert ["completed"] = provider_turns(thread_id)
  end

  # Wakes on the thread stream's commits until its one run ended.
  defp await_run(thread_id) do
    case runs(thread_id) do
      [%{"status" => status} = run] when status in ~w(completed failed interrupted) ->
        run

      _ ->
        assert_receive {:hal_c2_stream, _, _}, 5_000
        await_run(thread_id)
    end
  end

  defp provider_turns(thread_id),
    do: Enum.map(list(thread_id, "provider-turn"), & &1["status"])

  defp runs(thread_id), do: list(thread_id, "run")

  defp list(thread_id, kind),
    do: HalC2.Streams.ensure(thread_id) |> HalC2.Streams.Server.state() |> StreamState.list(kind)

  # Codex's answer to the activation came behind its reports of the goal turns it ran
  # and of the goal it completed in the last; dropping those as stale left the run
  # waiting for a turn Codex would never start.
  test "a goal Codex completes before its answer to the activation is read ends the run",
       %{work: work} do
    System.delete_env("FAKE_CODEX_GOAL_STALL")
    System.put_env("FAKE_CODEX_GOAL_ANSWER_LAST", "1")
    on_exit(fn -> System.delete_env("FAKE_CODEX_GOAL_ANSWER_LAST") end)

    thread_id = "thread-goal-answer-last"
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)
    selection = %{"instanceId" => "codex", "model" => "gpt-5.4"}

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => thread_id,
        "projectId" => "project-1",
        "title" => "Goal",
        "modelSelection" => selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => thread_id,
        "messageId" => "m1",
        "text" => "/goal ship the fix",
        "attachments" => [],
        "modelSelection" => selection,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await(fn -> if statuses(thread_id) == ["completed"], do: :done, else: [] end)
    state = HalC2.Streams.ensure(thread_id) |> HalC2.Streams.Server.state()
    assert [%{"goal" => %{"status" => "complete"}}] = StreamState.list(state, "provider-thread")

    assert ["completed", "completed", "completed"] =
             state |> StreamState.list("provider-turn") |> Enum.map(& &1["status"])
  end

  defp statuses(thread_id) do
    HalC2.Streams.ensure(thread_id)
    |> HalC2.Streams.Server.state()
    |> StreamState.list("run")
    |> Enum.map(& &1["status"])
  end

  # Wakes on the thread stream's commits.
  defp await(fun) do
    case fun.() do
      [] ->
        assert_receive {:hal_c2_stream, _, _}, 5_000
        await(fun)

      found ->
        found
    end
  end

  # Wakes on the thread stream's commits: each state waited for comes with one.
  defp await_state(pid, fun) do
    state = :sys.get_state(pid)

    if fun.(state) do
      state
    else
      assert_receive {:hal_c2_stream, _, _}, 5_000
      await_state(pid, fun)
    end
  end
end
