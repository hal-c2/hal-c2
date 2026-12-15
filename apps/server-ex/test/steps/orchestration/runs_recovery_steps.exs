defmodule HalC2.Steps.Orchestration.RunsRecovery do
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc.World

  # Recovery of runs and turns (`runs.feature`, group "recovery"): late updates
  # from a replaced attempt, turn starts whose recovery state cannot be read
  # (upstream #35013), follow-ups recovering abandoned turns on superseded
  # attempts (upstream #34639), and the next turn starting during the previous
  # Git status refresh (upstream #32349). All MC-only.
  #
  # An MC run has a single attempt; a restart ends the run and starts a new one.
  # "The new attempt" below is the new run's attempt, "the first attempt" the
  # replaced run's, and "the provider conversation" the runs' shared
  # provider thread.

  # --- late updates from an attempt that was replaced ---------------------------

  step "a turn of {string} was restarted as a new attempt", %{args: [thread]} = context do
    context = World.running_turn(context, thread)
    {_, runtime} = World.codex_runtime(context, thread)
    first_native = runtime.turn.native_turn_id
    [turn] = World.entities(context, thread, "provider-turn")

    context =
      World.command(context, %{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, thread),
        "runId" => context.running
      })

    assert {:ok, _} = context.reply, "run.interrupt failed: #{inspect(context.reply)}"
    World.await_runs(context, thread, ["interrupted"])

    context = World.dispatch_message(context, thread, "wait for it")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    run = World.await_latest_run(context, thread, "running")

    state = World.state(context, thread)
    provider_thread_id = run["providerThreadId"]

    context
    |> Map.put(:thread, thread)
    |> Map.put(:running, run["id"])
    |> Map.put(:first_native, first_native)
    |> Map.put(:first_provider_turn, turn["id"])
    |> Map.put(:new_attempt, run["activeAttemptId"])
    |> Map.put(:conversation_id, provider_thread_id)
    |> Map.put(:conversation_before, state.entities["provider-thread"][provider_thread_id])
  end

  step "the first attempt reports a late change to the run or to its provider conversation",
       context do
    thread = context.thread
    {pid, runtime} = World.codex_runtime(context, thread)
    native_thread = runtime.native_thread_id
    first_native = context.first_native

    context
    |> World.codex_notify(thread, "item/started", %{
      "threadId" => native_thread,
      "turnId" => first_native,
      "item" => %{"type" => "agentMessage", "id" => "msg-late", "text" => ""}
    })
    |> World.codex_notify(thread, "item/agentMessage/delta", %{
      "threadId" => native_thread,
      "turnId" => first_native,
      "itemId" => "msg-late",
      "delta" => "Late, from the replaced turn."
    })
    |> World.codex_notify(thread, "turn/completed", %{
      "threadId" => native_thread,
      "turn" => %{"id" => first_native, "status" => "completed"}
    })

    # The runtime has heard all three before this returns.
    _ = :sys.get_state(pid)
    context
  end

  step "the run keeps following the new attempt", context do
    run = World.latest_run(context, context.thread)
    assert run["status"] == "running"
    assert run["activeAttemptId"] == context.new_attempt

    attempt =
      World.state(context, context.thread).entities["run-attempt"][context.new_attempt]

    assert attempt["status"] == "running"

    refute Enum.any?(
             World.entities(context, context.thread, "turn-item"),
             &String.contains?(&1["id"] || "", "msg-late")
           )

    refute Enum.any?(
             World.entities(context, context.thread, "message"),
             &String.contains?(&1["text"] || "", "replaced turn")
           )

    context
  end

  step "the provider conversation the new attempt claimed is not changed", context do
    now =
      World.state(context, context.thread).entities["provider-thread"][
        context.conversation_id
      ]

    before = context.conversation_before
    assert now["nativeThreadRef"] == before["nativeThreadRef"]
    assert now["status"] == before["status"]
    assert now["lastRunOrdinal"] == before["lastRunOrdinal"]
    context
  end

  # --- a run whose recovery state cannot be read (upstream #35013) ---------------

  # The turn start's read of the thread's state fails as a locked store fails it,
  # `left` times (`:effects_hook`): each failed try sends the scenario
  # `:turn_start_read_failed`.
  def unreadable(test, left, :execute, %{"type" => "provider-turn.start"}) do
    if :counters.get(left, 1) > 0 do
      :counters.sub(left, 1, 1)
      send(test, :turn_start_read_failed)
      raise "database is locked"
    end

    :ok
  end

  def unreadable(_test, _left, _stage, _record), do: :ok

  defp unreadable(times) do
    left = :counters.new(1, [])
    :counters.put(left, 1, times)
    World.put_app_env(:effects_hook, {__MODULE__, :unreadable, [self(), left]})
  end

  step "a thread has a run left in \"starting\" state when recovery runs", context do
    thread = "t1"
    unreadable(2)
    thread_id = World.thread_id(context, thread)

    task =
      Task.async(fn ->
        HalC2.Orchestration.dispatch(%{
          "type" => "message.dispatch",
          "threadId" => thread_id,
          "messageId" => "msg-recovery-1",
          "text" => "wait for it",
          "attachments" => []
        })
      end)

    assert_receive :turn_start_read_failed, 5_000
    # The read failed, yet the run is still starting: the start is tried again.
    run = World.latest_run(context, thread)
    assert run["status"] == "starting"

    context
    |> Map.put(:thread, thread)
    |> Map.put(:dispatch_task, task)
    |> Map.put(:run, run["id"])
  end

  step "reading its recovery state fails transiently", context do
    assert_receive :turn_start_read_failed, 5_000
    context
  end

  step "recovery retries and resumes the run if a retry succeeds", context do
    assert {:ok, _} = Task.await(context.dispatch_task, 15_000)
    run = World.await_latest_run(context, context.thread, "running")
    assert run["id"] == context.run
    assert World.codex_requests(context, "turn/start") != []

    # The exhausted-retries half needs an idle thread.
    World.complete_codex_turn(context, context.thread)
    World.await_runs(context, context.thread, ["completed"])
    context
  end

  step "if retries are exhausted, the run settles as failed with an error item instead of staying \"starting\"",
       context do
    unreadable(1_000)
    context = World.dispatch_message(context, context.thread, "Again")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    run = World.await_latest_run(context, context.thread, "failed")
    assert run["failure"] == "The turn could not start: database is locked"

    assert Enum.any?(
             World.entities(context, context.thread, "turn-item"),
             &(&1["runId"] == run["id"] and &1["type"] == "error" and
                 &1["title"] == "Couldn't read thread state")
           )

    # The thread is not stuck starting: its next message runs.
    World.put_app_env(:effects_hook, nil)
    context = World.dispatch_message(context, context.thread, "wait for it")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_latest_run(context, context.thread, "running")
    context
  end

  # --- a follow-up recovers abandoned turns (upstream #34639) --------------------

  step ~r/^a run that was (?<state>interrupted|cancelled|rolled back) left a provider turn running on an earlier attempt$/,
       %{args: [state]} = context do
    thread = "t1"

    context =
      case state do
        "interrupted" -> interrupted_abandoned(context, thread)
        "cancelled" -> terminal_abandoned(context, thread, "cancelled")
        "rolled back" -> terminal_abandoned(context, thread, "rolled_back")
      end

    Map.put(context, :methods_before, length(World.codex_methods(context)))
  end

  # The user stops the turn and Codex goes on with it past the stop's deadline:
  # the run is interrupted while its native turn keeps running, held as the
  # runtime's left-over.
  defp interrupted_abandoned(context, thread) do
    context = World.running_turn(context, thread)
    World.put_app_env(:codex_interrupt_deadline_ms, 100)
    File.write!(Path.join(context.mc.home, "ignore-interrupt"), "")

    context =
      World.command(context, %{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, thread),
        "runId" => context.running
      })

    assert {:ok, _} = context.reply, "run.interrupt failed: #{inspect(context.reply)}"
    World.await_runs(context, thread, ["interrupted"])

    {_, runtime} = World.codex_runtime(context, thread)
    assert %{turn: native, provider_turn: provider_turn} = runtime.leftover

    context
    |> Map.put(:abandoned, provider_turn)
    |> Map.put(:abandoned_native, native)
    |> Map.put(:first_state, "interrupted")
  end

  # The run ended (cancelled, rolled back) while its provider turn kept running:
  # the store still reads the turn as running on the earlier attempt, and the
  # runtime still drives it, with nothing stopped, so no left-over was taken.
  # (Upstream's fixture builds the same shape directly in its projection.)
  defp terminal_abandoned(context, thread, status) do
    context = World.running_turn(context, thread)
    run_id = context.running
    thread_id = World.thread_id(context, thread)
    at = HalC2.Orchestration.Entities.now()

    :ok =
      HalC2.Streams.transact(thread_id, :thread, fn stream ->
        run = HalC2.StreamState.get(stream, "run")[run_id]

        changes =
          [
            HalC2.Orchestration.upsert(stream, "run", run_id, fn
              nil -> nil
              run -> Map.merge(run, %{"status" => status, "completedAt" => at})
            end),
            HalC2.Orchestration.upsert(stream, "run-attempt", run["activeAttemptId"], fn
              nil -> nil
              attempt -> Map.merge(attempt, %{"status" => status, "completedAt" => at})
            end)
          ]
          |> Enum.filter(&is_tuple/1)

        {changes, :ok}
      end)

    [turn] = World.entities(context, thread, "provider-turn")
    assert turn["status"] == "running"
    {_, runtime} = World.codex_runtime(context, thread)
    assert runtime.leftover == nil
    # The run ended outside the runtime; its claim goes with it.
    HalC2.Orchestration.TurnWatch.release(run_id)

    context
    |> Map.put(:abandoned, turn["id"])
    |> Map.put(:first_state, status)
  end

  step "the user sends a follow-up on that thread", context do
    File.rm(Path.join(context.mc.home, "ignore-interrupt"))
    context = World.dispatch_message(context, context.thread, "wait for it")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_runs(context, context.thread, [context.first_state, "running"])

    Map.put(
      context,
      :methods_since,
      Enum.drop(World.codex_methods(context), context.methods_before)
    )
  end

  step "the MC stops the abandoned turn before starting the follow-up", context do
    assert ["turn/interrupt" | _] = context.methods_since
    assert "turn/start" in context.methods_since

    turn =
      Enum.find(
        World.entities(context, context.thread, "provider-turn"),
        &(&1["id"] == context.abandoned)
      )

    assert turn["status"] == "interrupted"
    assert World.latest_run(context, context.thread)["status"] == "running"
    context
  end

  # --- the next turn during the previous Git status refresh (upstream #32349) ----

  step "a turn has finished its checkpoint and the Git status refresh is still pending",
       context do
    context = World.running_turn(context, "t1")
    root = World.project(context, "demo").root

    HalC2.Test.Mc.ensure(
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Vcs.Registry},
        id: HalC2.Vcs.Registry
      )
    )

    HalC2.Test.Mc.ensure(
      Supervisor.child_spec(
        {DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one},
        id: HalC2.Vcs.Supervisor
      )
    )

    _ = HalC2.Vcs.Watch.subscribe(root, self())
    [{watch, _}] = Registry.lookup(HalC2.Vcs.Registry, root)
    :ok = :sys.suspend(watch)

    # The MC's teardown may have stopped the watch already.
    ExUnit.Callbacks.on_exit(fn ->
      try do
        :sys.resume(watch)
      catch
        :exit, _ -> :ok
      end
    end)

    File.write!(Path.join(root, "done.txt"), "done\n")
    World.complete_codex_turn(context, "t1")
    World.await_runs(context, "t1", ["completed"])
    assert World.entities(context, "t1", "checkpoint") != []
    # The runtime asks for the refresh once the run has ended; a call to it is past that.
    _ = World.codex_runtime(context, "t1")

    {:message_queue_len, queued} = :erlang.process_info(watch, :message_queue_len)
    assert queued >= 1

    Map.put(context, :watch, watch)
  end

  step "a follow-up is ready to run", context do
    context = World.dispatch_message(context, context.thread, "wait for it")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    context
  end

  step "the follow-up starts without waiting for the refresh", context do
    run = World.await_latest_run(context, context.thread, "running")
    assert run["ordinal"] == 2
    {:message_queue_len, queued} = :erlang.process_info(context.watch, :message_queue_len)
    assert queued >= 1
    :ok = :sys.resume(context.watch)
    context
  end
end
