defmodule HalC2.OrchestrationQueueGuardsTest do
  # Regressions `prop/hal_c2/orchestration_prop_test.exs` found: queue commands and
  # messages on threads that cannot take them, and boot recovery missing a running turn.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.TurnWriter

  @moduletag :tmp_dir
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])
    on_exit(fn -> Application.delete_env(:hal_c2, :codex_command) end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Settings)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})
    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})

    thread_id = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => thread_id,
        "projectId" => "project-1",
        "title" => "Guards",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    %{thread_id: thread_id}
  end

  test "queue commands on an unknown thread are refused" do
    for {type, extra} <- [
          {"queue.resume", %{}},
          {"queued-run.cancel", %{"runId" => "run-x"}},
          {"queued-run.edit", %{"runId" => "run-x", "text" => "hi"}},
          {"queued-run.reorder", %{"runId" => "run-x"}}
        ] do
      assert {:error, "unknown thread nowhere"} =
               Orchestration.dispatch(
                 Map.merge(%{"type" => type, "threadId" => "nowhere"}, extra)
               )
    end
  end

  test "reordering a run that already started leaves the queue alone", %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    [running] = await_statuses(thread_id, ["running"])

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "queued-run.reorder",
        "threadId" => thread_id,
        "runId" => running["id"]
      })

    assert [%{"status" => "running", "queuePosition" => nil}] = runs(current(thread_id))
  end

  # Upstream #34620: a delegated result waits behind what was queued before it, the user's
  # own moves are kept, and nothing queued after the result is moved ahead of it.
  test "a delegated result queues in request order and keeps its place", %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    [running] = await_statuses(thread_id, ["running"])
    for id <- ~w(a b), do: {:ok, _} = send_message(thread_id, id)
    {:ok, _} = reorder(thread_id, "b", "a")

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => thread_id,
        "messageId" => "result",
        "text" => "The delegated tasks finished.",
        "attachments" => [],
        "createdBy" => "system",
        "creationSource" => "server",
        "dispatchMode" => %{"type" => "queue_after_active"},
        "delegatedCompletion" => %{
          "parentRunId" => running["id"],
          "taskIds" => ["task-1"],
          "acceptedAt" => nil
        }
      })

    {:ok, _} = send_message(thread_id, "c")
    assert queue(thread_id) == ~w(b a result c)

    assert {:error, "Queued messages cannot be reordered ahead of automatic completion delivery."} =
             reorder(thread_id, "c", "a")

    # A message ahead of the result may still go behind it.
    {:ok, _} = reorder(thread_id, "a", nil)
    assert queue(thread_id) == ~w(b result c a)
  end

  test "promoting a run that is not queued refuses and leaves the turn running",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    [running] = await_statuses(thread_id, ["running"])
    run_id = running["id"]

    assert {:error, "Queued run " <> _} =
             Orchestration.dispatch(%{
               "type" => "queued-message.promote-to-steer",
               "threadId" => thread_id,
               "queuedRunId" => run_id,
               "targetRunId" => run_id
             })

    assert [%{"status" => "running", "queuePosition" => nil}] = runs(current(thread_id))
  end

  # Send now for the run that is itself the active turn (the queue started it
  # first, or a double click): it is not queued, not stuck behind another turn.
  test "sending now the run that is already the active turn says it is not queued",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    [running] = await_statuses(thread_id, ["running"])

    assert {:error, "Queued run #{running["id"]} is not queued."} ==
             Orchestration.dispatch(%{
               "type" => "queued-run.start",
               "threadId" => thread_id,
               "runId" => running["id"]
             })

    assert [%{"status" => "running"}] = runs(current(thread_id))
  end

  # The queue stays held while an agent's or the MC's message runs. A message the user
  # sent now from it stopped the turn that refused it, but stayed held itself.
  test "a held message sent now that the turn refuses runs once the turn stops",
       %{thread_id: thread_id, tmp_dir: dir} do
    reject = Path.join(dir, "reject-steer")
    File.touch!(reject)
    command = ["env", "FAKE_CODEX_REJECT_STEER=#{reject}", "python3", "-u", @fake_codex]
    Application.put_env(:hal_c2, :codex_command, command)

    {:ok, _} = send_message(thread_id, "m1")
    [running] = await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "m2")
    {:ok, _} = send_message(thread_id, "m3")
    [_, m2, m3] = await_statuses(thread_id, ["running", "queued", "queued"])

    HalC2.Streams.transact(thread_id, :thread, fn _state ->
      {for(run <- [m2, m3], do: {"run", run["id"], %{"s" => Map.put(run, "queueHeld", true)}}),
       :ok}
    end)

    assert {:ok, _} =
             Orchestration.dispatch(%{
               "type" => "queued-message.promote-to-steer",
               "threadId" => thread_id,
               "queuedRunId" => m3["id"],
               "targetRunId" => running["id"]
             })

    assert [_, %{"userMessageId" => "m3"}, %{"queueHeld" => true}] =
             await_statuses(thread_id, ["interrupted", "running", "queued"])
  end

  # Archived while idle: a running thread is not archived, but a message still runs on
  # an archived one.
  test "promoting on an archived thread is refused", %{thread_id: thread_id} do
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => thread_id})
    {:ok, _} = send_message(thread_id, "m1")
    [running] = await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "m2")
    [_, queued] = await_statuses(thread_id, ["running", "queued"])

    assert {:error, "Thread #{thread_id} is not active."} ==
             Orchestration.dispatch(%{
               "type" => "queued-message.promote-to-steer",
               "threadId" => thread_id,
               "queuedRunId" => queued["id"],
               "targetRunId" => running["id"]
             })
  end

  test "an archived thread starts nothing from its queue until it is unarchived",
       %{thread_id: thread_id} do
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => thread_id})
    {:ok, _} = send_message(thread_id, "m1")
    await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "m2")
    await_statuses(thread_id, ["running", "queued"])

    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => thread_id})
    await_statuses(thread_id, ["interrupted", "queued"])

    assert {:error, "Thread #{thread_id} is not active."} ==
             Orchestration.dispatch(%{"type" => "queue.resume", "threadId" => thread_id})

    assert ["interrupted", "queued"] = Enum.map(runs(current(thread_id)), & &1["status"])

    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.unarchive", "threadId" => thread_id})
    {:ok, _} = Orchestration.dispatch(%{"type" => "queue.resume", "threadId" => thread_id})
    await_statuses(thread_id, ["interrupted", "running"])
  end

  # The next queued message starts off the runtime's process once a run has ended: an
  # unarchive landing in between must not start what the archived thread left queued.
  test "a turn that ends on an archived thread leaves its queue to the user",
       %{thread_id: thread_id} do
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => thread_id})
    {:ok, _} = send_message(thread_id, "m1")
    [running] = await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "m2")
    await_statuses(thread_id, ["running", "queued"])

    # Its runtime dies, so the run is ended from what the thread recorded.
    for {pid, _} <- Registry.lookup(HalC2.Codex.Registry, thread_id),
        do: :ok = DynamicSupervisor.terminate_child(HalC2.Codex.Supervisor, pid)

    # Held, the stream takes the run's end, then the unarchive, then what the end
    # starts once it has returned. What the end reads before it is answered first.
    stream = HalC2.Streams.ensure(thread_id)
    :ok = :sys.suspend(stream)
    :erlang.trace(stream, true, [:receive, :send])

    # What follows the end starts under `HalC2.Streams.Tasks`, its first task first.
    tasks = Process.whereis(HalC2.Streams.Tasks)
    :erlang.trace(tasks, true, [:procs])
    ender = spawn(fn -> TurnWriter.abandon(thread_id, running["id"], "failed", nil) end)
    await_transact(stream, ender)

    test = self()
    unarchive = %{"type" => "thread.unarchive", "threadId" => thread_id}
    unarchiver = spawn(fn -> send(test, {:unarchived, Orchestration.dispatch(unarchive)}) end)
    await_call(stream, unarchiver)

    :erlang.trace(stream, false, [:receive, :send])
    :ok = :sys.resume(stream)
    assert {:ok, _} = receive(do: ({:unarchived, result} -> result))

    # What follows the end runs in a task of its own; once it is over, the queue waits.
    task = receive(do: ({:trace, ^tasks, :spawn, task, _} -> task))
    :erlang.trace(tasks, false, [:procs])
    await_down(Process.monitor(task))
    assert ["failed", "queued"] = Enum.map(runs(current(thread_id)), & &1["status"])

    {:ok, _} = Orchestration.dispatch(%{"type" => "queue.resume", "threadId" => thread_id})
    await_statuses(thread_id, ["failed", "running"])
  end

  # A stop's interrupted end captures the run's checkpoint before its transaction: when
  # another end wins the run in between, the capture it no longer records is dropped.
  # Another `abandon/5` of the run waits for this one, so the end that wins is one
  # written outside it, as a runtime's own does.
  test "an interrupted end that loses its run to a failed one leaves no checkpoint behind",
       %{thread_id: thread_id, tmp_dir: dir} do
    {:ok, _} = send_message(thread_id, "m1")
    [running] = await_statuses(thread_id, ["running"])
    File.write!(Path.join([dir, "work", "changed.txt"]), "work in progress\n")

    for {pid, _} <- Registry.lookup(HalC2.Codex.Registry, thread_id),
        do: :ok = DynamicSupervisor.terminate_child(HalC2.Codex.Supervisor, pid)

    # Held, the stream answers the stop's read of the run (still running), then the
    # failed end already waiting behind it, before the stop's capture is done.
    failed_end = fn stream ->
      done = %{"status" => "failed", "completedAt" => HalC2.Orchestration.Entities.now()}
      {[Orchestration.upsert(stream, "run", running["id"], &Map.merge(&1, done))], :ok}
    end

    stream = HalC2.Streams.ensure(thread_id)
    :ok = :sys.suspend(stream)
    :erlang.trace(stream, true, [:receive])

    {stopper, stopped} =
      spawn_monitor(fn -> TurnWriter.abandon(thread_id, running["id"], "interrupted", nil) end)

    await_call(stream, stopper)

    {failer, failed} =
      spawn_monitor(fn -> :ok = HalC2.Streams.transact(thread_id, :thread, failed_end) end)

    await_call(stream, failer)

    :erlang.trace(stream, false, [:receive])
    :ok = :sys.resume(stream)
    # Both ends are over once their callers are: the failed one has the run, and the
    # stop, past its capture, has dropped the checkpoint it could not record.
    assert await_down(failed) == :normal
    assert await_down(stopped) == :normal

    state = current(thread_id)
    assert ["failed"] = Enum.map(runs(state), & &1["status"])
    assert [] = StreamState.list(state, "checkpoint")
    # The run's own ref: what is left is the workspace before it (ordinal 0).
    ref = HalC2.Checkpoint.ref(HalC2.Checkpoint.scope_id(thread_id), running["ordinal"])
    refute HalC2.Checkpoint.exists?(Path.join(dir, "work"), ref)
  end

  # #277: a limit stop on a queue the restart held is what the user resumes at the reset.
  # The sweep hands the queue on once; the next finds a newer run and sends nothing.
  test "a limit stop behind a restart-held queue resumes the queue once",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "m2")
    await_statuses(thread_id, ["running", "queued"])
    restart(thread_id)

    # Sent, not queued: an explicitly queued message would wait behind the held queue.
    {:ok, _} = send_message(thread_id, "m3", "usage limit m3", "start_immediately")
    await_statuses(thread_id, ["interrupted", "failed", "queued"])
    {:ok, _} = recover(thread_id)
    restart(thread_id)

    assert [%{"type" => "queue.resume"}] = sweep(thread_id)
    await_statuses(thread_id, ["interrupted", "failed", "running"])
    assert [] = sweep(thread_id)

    assert ["m1", "m3", "m2"] = Enum.map(runs(current(thread_id)), & &1["userMessageId"])
    assert ["m1", "m2", "m3"] = user_messages(thread_id)
  end

  # #277: the held message says "usage limit" too, so the resumed queue stops at once on
  # a limit of its own, which nobody armed.
  test "a held message that hits the limit again ends the recovery", %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "m2", "usage limit m2")
    await_statuses(thread_id, ["running", "queued"])
    restart(thread_id)

    # Sent, not queued: an explicitly queued message would wait behind the held queue.
    {:ok, _} = send_message(thread_id, "m3", "usage limit m3", "start_immediately")
    await_statuses(thread_id, ["interrupted", "failed", "queued"])
    {:ok, _} = recover(thread_id)
    restart(thread_id)

    assert [%{"type" => "queue.resume"}] = sweep(thread_id)
    await_statuses(thread_id, ["interrupted", "failed", "failed"])
    assert [] = sweep(thread_id)

    assert ["m1", "m3", "m2"] = Enum.map(runs(current(thread_id)), & &1["userMessageId"])
    assert ["m1", "m2", "m3"] = user_messages(thread_id)
  end

  # The resumed queue is refused on a limit that names no reset: the thread keeps the reset
  # of the stop the queue resume continued, as an automatic resume's message does.
  test "a held queue resume refused without a reset keeps the stop's reset time",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "m2", "capped m2")
    await_statuses(thread_id, ["running", "queued"])
    restart(thread_id)

    {:ok, _} = send_message(thread_id, "m3", "usage limit m3", "start_immediately")
    [_, stopped, _] = await_statuses(thread_id, ["interrupted", "failed", "queued"])
    {:ok, _} = recover(thread_id)
    HalC2.Streams.flush_shell(thread_id)
    reset = HalC2.Projection.Shell.thread_shell(current(thread_id))["usageLimitResetAt"]
    assert reset
    restart(thread_id)

    assert [%{"type" => "queue.resume"}] = sweep(thread_id)
    [_, _, resumed] = await_statuses(thread_id, ["interrupted", "failed", "failed"])
    assert resumed["usageLimitContinuationOfRunId"] == stopped["id"]

    shell = HalC2.Projection.Shell.thread_shell(current(thread_id))
    assert shell["lastErrorClass"] == "usage_limit"
    assert shell["usageLimitResetAt"] == reset
  end

  # #3609: the sweep decides on its continuation from a read of the thread and dispatches it
  # after. A cancel that commits in between is the user's last word: the held queue stays
  # held, and no message goes out for the stop.
  test "a resume at the reset cancelled after the sweep decided releases nothing",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "m2")
    await_statuses(thread_id, ["running", "queued"])
    restart(thread_id)

    {:ok, _} = send_message(thread_id, "m3", "usage limit m3", "start_immediately")
    await_statuses(thread_id, ["interrupted", "failed", "queued"])
    {:ok, _} = recover(thread_id)
    restart(thread_id)

    resume = decided(thread_id)
    assert %{"type" => "queue.resume"} = resume
    {:ok, _} = recover(thread_id, false)

    assert {:error, %{"code" => "limit-resume-withdrawn"}} = Orchestration.dispatch(resume)
    [_, _, held] = runs(current(thread_id))
    assert %{"status" => "queued", "queueHeld" => true} = held
  end

  test "a continue at the reset cancelled after the sweep decided sends nothing",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1", "usage limit m1", "start_immediately")
    await_statuses(thread_id, ["failed"])
    {:ok, _} = recover(thread_id)

    continue = decided(thread_id)
    assert %{"type" => "message.dispatch"} = continue
    {:ok, _} = recover(thread_id, false)

    assert {:error, %{"code" => "limit-resume-withdrawn"}} = Orchestration.dispatch(continue)
    assert [%{"status" => "failed"}] = runs(current(thread_id))
    assert ["m1"] = user_messages(thread_id)
  end

  # #3680: a choice about a limit stop is made for the agent the thread was on. An update
  # that leaves an option out keeps the choice only while the thread is still on that
  # agent: stamping the new agent on the old choice would bring its resume back.
  describe "a limit recovery update that leaves an option out" do
    setup %{thread_id: thread_id} do
      {:ok, _} = send_message(thread_id, "m1", "usage limit m1", "start_immediately")
      await_statuses(thread_id, ["failed"])
      :ok
    end

    test "keeps the other option while the thread is on the same agent", %{thread_id: id} do
      {:ok, _} = choose(id, %{"autoResume" => true})
      {:ok, _} = choose(id, %{"snooze" => true})
      assert %{"autoResume" => true, "snooze" => true} = recovery(id)
      {:ok, _} = choose(id, %{"autoResume" => true})
      assert %{"autoResume" => true, "snooze" => true} = recovery(id)
      assert wakes_at_reset?(id)
      assert %{"type" => "message.dispatch"} = decided(id)
    end

    test "does not resume the agent switched to when only the snooze is named",
         %{thread_id: id} do
      {:ok, _} = choose(id, %{"autoResume" => true})
      switch(id, "claudeAgent")
      {:ok, _} = choose(id, %{"snooze" => true})

      assert %{"autoResume" => false, "snooze" => true, "instanceId" => "claudeAgent"} =
               recovery(id)

      assert wakes_at_reset?(id)
      assert decided(id) == nil
    end

    test "waking the thread after a switch does not schedule a resume", %{thread_id: id} do
      {:ok, _} = choose(id, %{"autoResume" => true, "snooze" => true})
      switch(id, "claudeAgent")
      {:ok, _} = choose(id, %{"snooze" => false})

      assert %{"autoResume" => false, "snooze" => false} = recovery(id)
      assert snoozed_until(id) == nil
      assert decided(id) == nil
    end

    # The snooze waited for the other agent's limit, so its wake time goes with it.
    test "drops the other agent's snooze and the wake time it set", %{thread_id: id} do
      {:ok, _} = choose(id, %{"snooze" => true})
      assert wakes_at_reset?(id)
      switch(id, "claudeAgent")
      {:ok, _} = choose(id, %{"autoResume" => true})

      assert %{"autoResume" => true, "snooze" => false} = recovery(id)
      assert snoozed_until(id) == nil
      assert %{"type" => "message.dispatch"} = decided(id)
    end

    test "leaves a wake time the user set by hand after a switch", %{thread_id: id} do
      {:ok, _} = choose(id, %{"snooze" => true})
      by_hand = snooze_by_hand(id)
      switch(id, "claudeAgent")
      {:ok, _} = choose(id, %{"autoResume" => true})
      assert snoozed_until(id) == by_hand
    end

    test "keeps the choice for the agent the thread was switched back to", %{thread_id: id} do
      {:ok, _} = choose(id, %{"autoResume" => true})
      switch(id, "claudeAgent")
      switch(id, "codex")
      {:ok, _} = choose(id, %{"snooze" => true})
      assert %{"autoResume" => true, "snooze" => true, "instanceId" => "codex"} = recovery(id)
      assert %{"type" => "message.dispatch"} = decided(id)
    end

    test "does not bring the resume back for the first agent once dropped", %{thread_id: id} do
      {:ok, _} = choose(id, %{"autoResume" => true})
      switch(id, "claudeAgent")
      {:ok, _} = choose(id, %{"snooze" => true})
      switch(id, "codex")
      {:ok, _} = choose(id, %{"snooze" => false})
      assert %{"autoResume" => false, "snooze" => false} = recovery(id)
      assert decided(id) == nil
    end

    test "takes the options it names after a switch", %{thread_id: id} do
      {:ok, _} = choose(id, %{"autoResume" => false, "snooze" => false})
      switch(id, "claudeAgent")
      {:ok, _} = choose(id, %{"autoResume" => true, "snooze" => true})

      assert %{"autoResume" => true, "snooze" => true, "instanceId" => "claudeAgent"} =
               recovery(id)

      assert wakes_at_reset?(id)
      assert %{"type" => "message.dispatch"} = decided(id)
    end

    # Older data names no agent, and counts as made for the one the thread is on.
    test "keeps a choice that names no agent", %{thread_id: id} do
      {:ok, _} = choose(id, %{"autoResume" => true})
      unnamed = Map.delete(recovery(id), "instanceId")

      {:ok, _} =
        HalC2.Streams.commit(id, :thread, [
          {"thread", id, %{"s" => %{"limitRecovery" => unnamed}}}
        ])

      refute Map.has_key?(recovery(id), "instanceId")
      switch(id, "claudeAgent")
      {:ok, _} = choose(id, %{"snooze" => true})
      assert %{"autoResume" => true, "snooze" => true} = recovery(id)
    end

    # A wake is the last word on the recovery's snooze too: left on, the next update that
    # does not name it snoozed the thread until the reset again.
    # Settling gives up the resume too, which a wake alone does not.
    for {how, types, resumes} <- [
          {"waking", ["thread.unsnooze"], true},
          {"pinning", ["thread.pin"], true},
          {"settling and unsettling", ["thread.settle", "thread.unsettle"], false}
        ] do
      test "does not snooze the thread again after #{how} it", %{thread_id: id} do
        {:ok, _} = choose(id, %{"autoResume" => true, "snooze" => true})
        assert wakes_at_reset?(id)

        for type <- unquote(types),
            do: {:ok, _} = Orchestration.dispatch(%{"type" => type, "threadId" => id})

        assert %{"autoResume" => unquote(resumes), "snooze" => false} = recovery(id)
        assert snoozed_until(id) == nil

        {:ok, _} = choose(id, %{"autoResume" => true})
        assert %{"autoResume" => true, "snooze" => false} = recovery(id)
        assert snoozed_until(id) == nil
        assert %{"type" => "message.dispatch"} = decided(id)
      end
    end

    test "leaves the time the user moved the snooze to by hand", %{thread_id: id} do
      {:ok, _} = choose(id, %{"snooze" => true})
      by_hand = snooze_by_hand(id)
      {:ok, _} = choose(id, %{"autoResume" => true})
      assert %{"autoResume" => true, "snooze" => false} = recovery(id)
      assert snoozed_until(id) == by_hand
    end

    test "does not snooze the thread again after waking it from a snooze set by hand",
         %{thread_id: id} do
      {:ok, _} = choose(id, %{"snooze" => true})
      snooze_by_hand(id)
      {:ok, _} = Orchestration.dispatch(%{"type" => "thread.unsnooze", "threadId" => id})
      {:ok, _} = choose(id, %{"autoResume" => true})
      assert %{"autoResume" => true, "snooze" => false} = recovery(id)
      assert snoozed_until(id) == nil
    end
  end

  # The settings arm a stop from a read of the thread and dispatch after it, so the arm
  # weighs what the user chose as it commits.
  describe "the settings arming a limited thread" do
    setup %{thread_id: thread_id} do
      {:ok, _} = send_message(thread_id, "m1", "usage limit m1", "start_immediately")
      await_statuses(thread_id, ["failed"])
      :ok
    end

    for auto <- [false, true] do
      test "leave a snooze the user set by hand, auto-resume #{auto}", %{thread_id: id} do
        by_hand = snooze_by_hand(id)
        {:ok, _} = Orchestration.dispatch(armed_by_settings(id, unquote(auto), true))

        assert %{"autoResume" => unquote(auto), "snooze" => false} = recovery(id)
        assert snoozed_until(id) == by_hand
        # Armed once: the user's time ending first does not snooze it until the reset.
        assert armed_by_settings(id, unquote(auto), true, 2 * 3_600_000) == nil
      end
    end

    test "leave a snooze the user set after the sweep decided", %{thread_id: id} do
      arm = armed_by_settings(id, true, true)
      by_hand = snooze_by_hand(id)
      {:ok, _} = Orchestration.dispatch(arm)
      assert %{"autoResume" => true, "snooze" => false} = recovery(id)
      assert snoozed_until(id) == by_hand
    end

    test "leave a choice the user made after the sweep decided", %{thread_id: id} do
      arm = armed_by_settings(id, true, false)
      {:ok, _} = choose(id, %{"autoResume" => false, "snooze" => true})
      chosen = recovery(id)
      {:ok, _} = Orchestration.dispatch(arm)
      assert recovery(id) == chosen
      assert wakes_at_reset?(id)
    end

    test "snooze it until the reset once the user's snooze is over", %{thread_id: id} do
      over = DateTime.utc_now() |> DateTime.add(-1, :minute) |> DateTime.to_iso8601()
      patch_thread(id, %{"snoozedUntil" => over, "snoozedAt" => over})
      {:ok, _} = Orchestration.dispatch(armed_by_settings(id, false, true))
      assert %{"autoResume" => false, "snooze" => true} = recovery(id)
      assert wakes_at_reset?(id)
    end

    # The provider amended the reset: the snooze until the earlier one was the recovery's.
    test "move the recovery's own snooze to an amended reset", %{thread_id: id} do
      {:ok, _} = choose(id, %{"snooze" => true})
      earlier = DateTime.utc_now() |> DateTime.add(1, :hour) |> DateTime.to_iso8601()
      recovery = Map.put(recovery(id), "resetAt", earlier)
      patch_thread(id, %{"snoozedUntil" => earlier, "limitRecovery" => recovery})
      {:ok, _} = Orchestration.dispatch(armed_by_settings(id, false, true))
      assert %{"snooze" => true} = recovery(id)
      refute recovery(id)["resetAt"] == earlier
      assert wakes_at_reset?(id)
    end

    test "leave the user free to snooze it until the reset instead", %{thread_id: id} do
      snooze_by_hand(id)
      {:ok, _} = Orchestration.dispatch(armed_by_settings(id, true, true))
      {:ok, _} = choose(id, %{"snooze" => true})
      assert %{"autoResume" => true, "snooze" => true} = recovery(id)
      assert wakes_at_reset?(id)
    end
  end

  # A message that joins the held queue (one from a client releases it) wakes the thread
  # without a newer run, so the limit stop and its recovery stay current.
  test "a message held behind the limit wakes the thread for good", %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "m2")
    await_statuses(thread_id, ["running", "queued"])
    restart(thread_id)

    {:ok, _} = send_message(thread_id, "m3", "usage limit m3", "start_immediately")
    await_statuses(thread_id, ["interrupted", "failed", "queued"])
    {:ok, _} = choose(thread_id, %{"snooze" => true})
    assert wakes_at_reset?(thread_id)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => thread_id,
        "messageId" => "m4",
        "text" => "wait m4",
        "attachments" => [],
        "createdBy" => "user",
        "creationSource" => "mcp",
        "dispatchMode" => %{"type" => "queue_after_active"}
      })

    await_statuses(thread_id, ["interrupted", "failed", "queued", "queued"])
    assert snoozed_until(thread_id) == nil
    {:ok, _} = choose(thread_id, %{"autoResume" => true})
    assert %{"autoResume" => true, "snooze" => false} = recovery(thread_id)
    assert snoozed_until(thread_id) == nil
  end

  # Nothing starts a held run by itself, so it is not about to start: the thread can sleep
  # over it, and the run stays queued.
  test "a held queue does not stand in the way of a snooze", %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "m2")
    await_statuses(thread_id, ["running", "queued"])
    restart(thread_id)

    until = snooze_by_hand(thread_id)

    assert snoozed_until(thread_id) == until
    assert queue(thread_id) == ["m2"]
  end

  # Upstream #28360: the armed resume outlived the settle, and unsettling started it.
  test "settling gives up a limited thread's resume and snooze", %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1", "usage limit m1", "start_immediately")
    await_statuses(thread_id, ["failed"])
    {:ok, _} = choose(thread_id, %{"autoResume" => true, "snooze" => true})

    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => thread_id})
    assert %{"autoResume" => false, "snooze" => false} = recovery(thread_id)

    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.unsettle", "threadId" => thread_id})
    assert %{"autoResume" => false} = recovery(thread_id)
    assert decided(thread_id) == nil
  end

  # The stop had no recovery yet when it was settled, so the settings armed it afterwards.
  test "settling a limited thread nothing had armed keeps the settings from arming it",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1", "usage limit m1", "start_immediately")
    [failed] = await_statuses(thread_id, ["failed"])
    assert recovery(thread_id) == nil

    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => thread_id})
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.unsettle", "threadId" => thread_id})

    assert %{"runId" => run_id, "autoResume" => false, "snooze" => false} = recovery(thread_id)
    assert run_id == failed["id"]
    assert armed_by_settings(thread_id, true, true) == nil
  end

  # Found by the orchestration property: the second stop leaves the recovery as it is, and
  # its unchanged write reached the store as a nil change.
  test "stopping a limited thread twice gives up its resume once", %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1", "usage limit m1", "start_immediately")
    [failed] = await_statuses(thread_id, ["failed"])
    stop = %{"type" => "run.interrupt", "threadId" => thread_id}

    {:ok, _} = Orchestration.dispatch(stop)
    recovery = HalC2.Streams.state(thread_id) |> StreamState.list("thread") |> hd()
    assert %{"runId" => run_id, "autoResume" => false} = recovery["limitRecovery"]
    assert run_id == failed["id"]

    {:ok, _} = Orchestration.dispatch(stop)
    again = HalC2.Streams.state(thread_id) |> StreamState.list("thread") |> hd()
    assert again["limitRecovery"] == recovery["limitRecovery"]
  end

  # Reading every limited thread's stream each sweep kept all of them loaded for as long
  # as the MC ran, though most needed nothing. The sweep runs in this process, so the
  # hook sees any read of the stream it makes; the run's end reports read the thread
  # from their own processes, whenever they get to it, and are not the sweep's doing.
  test "the recovery sweep leaves unloaded a limited thread that needs nothing",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1", "usage limit m1", "start_immediately")
    await_statuses(thread_id, ["failed"])

    for {pid, _} <- Registry.lookup(HalC2.Codex.Registry, thread_id),
        do: :ok = DynamicSupervisor.terminate_child(HalC2.Codex.Supervisor, pid)

    HalC2.Streams.flush_shell(thread_id)
    :sys.get_state(HalC2.Shell)
    assert {"thread", %{"lastErrorClass" => "usage_limit"}} = HalC2.Shell.row(node(), thread_id)
    HalC2.Test.Env.put_app(:streams_hook, {__MODULE__, :note_read, [self()]})

    # Nobody chose to resume it, nor turned automatic resumes on.
    assert HalC2.Orchestration.LimitRecovery.sweep() == []
    refute_received {:read, ^thread_id}
  end

  # A `:streams_hook`: tells `test` of each stream it asks a server for itself.
  def note_read(test, :ensured, stream_id) when test == self(), do: send(test, {:read, stream_id})
  def note_read(_test, _stage, _stream_id), do: :ok

  # Upstream #32899: the turn ended before the restart named it, as the client had not
  # heard. The held queue is not the user's to resume with it.
  test "a restart for a turn that ended starts a new one", %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    [ended] = await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "m2")
    await_statuses(thread_id, ["running", "queued"])
    restart(thread_id)

    late = %{"type" => "restart_active", "targetRunId" => ended["id"]}
    {:ok, _} = dispatch_message(thread_id, "m3", %{"dispatchMode" => late})
    await_statuses(thread_id, ["interrupted", "running", "queued"])

    assert [_, %{"userMessageId" => "m3"}, %{"queueHeld" => true}] = runs(current(thread_id))

    # Another turn runs since: it is not the one to restart.
    assert {:error, "Codex cannot deliver a message that way right now."} =
             dispatch_message(thread_id, "m4", %{"dispatchMode" => late})

    assert ["m1", "m2", "m3"] = user_messages(thread_id)
  end

  # What the restart was to replace is history by then: the user has moved on from it.
  test "a restart for a turn that ended before another one ran starts nothing",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    [old] = await_statuses(thread_id, ["running"])
    restart(thread_id)
    {:ok, _} = send_message(thread_id, "m2")
    [_, last] = await_statuses(thread_id, ["interrupted", "running"])
    restart(thread_id)
    await_statuses(thread_id, ["interrupted", "interrupted"])

    late = fn run -> %{"type" => "restart_active", "targetRunId" => run["id"]} end

    assert {:error, "Codex cannot deliver a message that way right now."} =
             dispatch_message(thread_id, "m3", %{"dispatchMode" => late.(old)})

    assert ["m1", "m2"] = user_messages(thread_id)

    # Nothing ran since the last one ended.
    {:ok, _} = dispatch_message(thread_id, "m4", %{"dispatchMode" => late.(last)})
    await_statuses(thread_id, ["interrupted", "interrupted", "running"])
  end

  # Upstream #15691: between a run's provider turns nothing can take a message.
  test "a turn that refuses a message queues it, unless the user asked to steer",
       %{thread_id: thread_id, tmp_dir: dir} do
    refuse = Path.join(dir, "refuse-steer")
    fake_codex(%{"FAKE_CODEX_REJECT_STEER" => refuse})
    {:ok, _} = send_message(thread_id, "m1")
    await_statuses(thread_id, ["running"])
    File.touch!(refuse)

    assert {:error, message} =
             dispatch_message(thread_id, "steer", %{
               "dispatchMode" => %{"type" => "start_immediately"},
               "deliveryIntent" => "steer"
             })

    assert message =~ "did not take the message into its running turn"

    for {id, extra} <- [
          {"auto", %{"deliveryIntent" => "auto"}},
          {"unsaid", %{}},
          {"agent", agent_send(thread_id)}
        ] do
      assert {:ok, _} =
               dispatch_message(
                 thread_id,
                 id,
                 Map.merge(%{"dispatchMode" => %{"type" => "start_immediately"}}, extra)
               )
    end

    assert queue(thread_id) == ~w(auto unsaid agent)
    refute "steer" in user_messages(thread_id)
  end

  # Upstream #34163: nothing goes into a turn the user is stopping, and what an agent
  # sends meanwhile does not resume the queue the stop holds.
  test "an agent's automatic send while the turn is being stopped waits in the held queue",
       %{thread_id: thread_id, tmp_dir: dir} do
    ignore = Path.join(dir, "ignore-interrupt")
    fake_codex(%{"FAKE_CODEX_IGNORE_INTERRUPT_FILE" => ignore})
    File.touch!(ignore)
    {:ok, _} = send_message(thread_id, "m1")
    await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "m2")
    await_statuses(thread_id, ["running", "queued"])
    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => thread_id})

    assert {:ok, _} = dispatch_message(thread_id, "agent", agent_send(thread_id))
    assert queue(thread_id) == ~w(m2 agent)

    assert [_, %{"queueHeld" => true}, %{"queueHeld" => true}] = runs(current(thread_id))
  end

  # The turn was still to answer the message as the user pressed Stop, which is their last
  # word on the queue: what the turn refuses waits in the hold with the rest.
  test "a message refused by the turn the user stopped meanwhile waits in the held queue",
       %{thread_id: thread_id, tmp_dir: dir} do
    [hold, refuse, ignore] =
      for name <- ~w(hold-steer refuse-steer ignore-interrupt), do: Path.join(dir, name)

    fake_codex(%{
      "FAKE_CODEX_HOLD_STEER" => hold,
      "FAKE_CODEX_REJECT_STEER" => refuse,
      "FAKE_CODEX_IGNORE_INTERRUPT_FILE" => ignore
    })

    {:ok, _} = send_message(thread_id, "m1")
    [%{"id" => run}] = await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "m2")
    await_statuses(thread_id, ["running", "queued"])
    for file <- [hold, refuse, ignore], do: File.touch!(file)

    sent = Task.async(fn -> dispatch_message(thread_id, "auto", auto_send()) end)
    await_item(thread_id, "turn-item:user:auto")

    stopped =
      Task.async(fn ->
        Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => thread_id})
      end)

    await_item(thread_id, "turn-item:run:#{run}:signal:interrupt-request")
    File.rm!(hold)
    assert {:ok, _} = Task.await(sent, :infinity)
    assert {:ok, _} = Task.await(stopped, :infinity)

    assert queue(thread_id) == ~w(m2 auto)
    assert [_, %{"queueHeld" => true}, %{"queueHeld" => true}] = runs(current(thread_id))
  end

  # Upstream #15691: the message queues as the user's own, a new request as any other.
  test "a message the running turn refuses resumes a queue held before it was sent",
       %{thread_id: thread_id, tmp_dir: dir} do
    refuse = Path.join(dir, "refuse-steer")
    fake_codex(%{"FAKE_CODEX_REJECT_STEER" => refuse})
    {:ok, _} = send_message(thread_id, "m1")
    [ended] = await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "m2")
    await_statuses(thread_id, ["running", "queued"])
    restart(thread_id)

    late = %{"type" => "restart_active", "targetRunId" => ended["id"]}
    {:ok, _} = dispatch_message(thread_id, "m3", %{"dispatchMode" => late})

    assert [_, _, %{"queueHeld" => true}] =
             await_statuses(thread_id, ["interrupted", "running", "queued"])

    File.touch!(refuse)
    assert {:ok, _} = dispatch_message(thread_id, "auto", auto_send())
    assert queue(thread_id) == ~w(m2 auto)

    refute Enum.any?(runs(current(thread_id)), &(&1["queueHeld"] == true))
  end

  # Upstream #22425: started, each held message would only hit the same limit again.
  test "what waits for one provider's limit stays held through a send to another",
       %{thread_id: thread_id} do
    codex_work()
    {:ok, _} = send_message(thread_id, "m1")
    await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "held")
    restart(thread_id)
    {:ok, _} = send_message(thread_id, "limit", "usage limit reached", "start_immediately")
    await_statuses(thread_id, ["interrupted", "failed", "queued"])

    {:ok, _} = dispatch_message(thread_id, "other", on("codex-work", "queue_after_active"))
    await_statuses(thread_id, ["interrupted", "failed", "running", "queued"])

    assert [_, _, %{"userMessageId" => "other"}, %{"userMessageId" => "held"} = held] =
             runs(current(thread_id))

    assert held["queueHeld"] == true

    # The user resumes it all the same.
    {:ok, _} = Orchestration.dispatch(%{"type" => "queue.resume", "threadId" => thread_id})
    assert List.last(runs(current(thread_id)))["queueHeld"] == false
  end

  test "a send to the limited provider itself resumes what waits for it",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "held")
    restart(thread_id)
    {:ok, _} = send_message(thread_id, "limit", "usage limit reached", "start_immediately")
    await_statuses(thread_id, ["interrupted", "failed", "queued"])

    {:ok, _} = send_message(thread_id, "again", nil, "start_immediately")
    await_statuses(thread_id, ["interrupted", "failed", "running", "queued"])
    assert List.last(runs(current(thread_id)))["queueHeld"] == false
  end

  test "a deleted thread refuses messages, updates and queue commands", %{thread_id: thread_id} do
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => thread_id})
    deleted = "Thread #{thread_id} is deleted."

    assert {:error, ^deleted} = send_message(thread_id, "m1")

    assert {:error, ^deleted} =
             Orchestration.dispatch(%{
               "type" => "thread.metadata.update",
               "threadId" => thread_id,
               "title" => "Back"
             })

    assert {:error, ^deleted} =
             Orchestration.dispatch(%{"type" => "queue.resume", "threadId" => thread_id})

    # Deleting it again changes nothing.
    assert {:ok, _} =
             Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => thread_id})

    assert runs(current(thread_id)) == []
  end

  # Found by the orchestration property: the archived refusal answered first.
  test "resuming the queue of an archived thread that was deleted says it is deleted",
       %{thread_id: thread_id} do
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => thread_id})
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => thread_id})
    deleted = "Thread #{thread_id} is deleted."

    assert {:error, ^deleted} =
             Orchestration.dispatch(%{"type" => "queue.resume", "threadId" => thread_id})
  end

  test "boot recovery interrupts a running turn behind a cancelled queued message",
       %{thread_id: thread_id} do
    {:ok, _} = send_message(thread_id, "m1")
    await_statuses(thread_id, ["running"])
    {:ok, _} = send_message(thread_id, "m2")
    [_, queued] = await_statuses(thread_id, ["running", "queued"])

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "queued-run.cancel",
        "threadId" => thread_id,
        "runId" => queued["id"]
      })

    # The sidebar row's status is now the cancelled run's.
    HalC2.Streams.flush_shell(thread_id)
    :sys.get_state(HalC2.Shell)

    # The MC stops: its provider processes go with it.
    for {pid, _} <- Registry.lookup(HalC2.Codex.Registry, thread_id),
        do: :ok = DynamicSupervisor.terminate_child(HalC2.Codex.Supervisor, pid)

    assert thread_id in HalC2.Orchestration.Recovery.run()
    await_statuses(thread_id, ["interrupted", "cancelled"])
  end

  defp send_message(thread_id, message_id, text \\ nil, mode \\ "queue_after_active") do
    Orchestration.dispatch(%{
      "type" => "message.dispatch",
      "threadId" => thread_id,
      "messageId" => message_id,
      "text" => text || "wait #{message_id}",
      "attachments" => [],
      "dispatchMode" => %{"type" => mode}
    })
  end

  defp dispatch_message(thread_id, message_id, extra) do
    Orchestration.dispatch(
      Map.merge(
        %{
          "type" => "message.dispatch",
          "threadId" => thread_id,
          "messageId" => message_id,
          "text" => "wait #{message_id}",
          "attachments" => []
        },
        extra
      )
    )
  end

  # As a client sends the user's message, leaving it to the MC whether it steers or waits.
  defp auto_send,
    do: %{"dispatchMode" => %{"type" => "start_immediately"}, "deliveryIntent" => "auto"}

  # As `hal_c2_thread_send` sends for another agent that read the thread's turn as running.
  defp agent_send(thread_id) do
    %{"id" => run} = Enum.find(runs(current(thread_id)), &(&1["status"] == "running"))

    %{
      "createdBy" => "agent",
      "creationSource" => "mcp",
      "dispatchMode" => %{"type" => "steer_active", "targetRunId" => run},
      "deliveryIntent" => "auto"
    }
  end

  defp on(instance, mode),
    do: %{
      "modelSelection" => %{"instanceId" => instance, "model" => "gpt-5.4"},
      "dispatchMode" => %{"type" => mode}
    }

  defp fake_codex(env) do
    env = for {name, value} <- env, do: "#{name}=#{value}"
    command = ["env"] ++ env ++ ["python3", "-u", @fake_codex]
    Application.put_env(:hal_c2, :codex_command, command)
  end

  # A second Codex instance.
  defp codex_work do
    {:ok, _} =
      HalC2.Settings.update(
        &Map.put(&1, "providerInstances", %{
          "codex-work" => %{"driver" => "codex", "enabled" => true}
        })
      )
  end

  # Moves the run of message `message_id` before that of `before_id` (last for `nil`).
  defp reorder(thread_id, message_id, before_id) do
    messages = StreamState.get(current(thread_id), "message")

    Orchestration.dispatch(%{
      "type" => "queued-run.reorder",
      "threadId" => thread_id,
      "runId" => messages[message_id]["runId"],
      "beforeRunId" => before_id && messages[before_id]["runId"]
    })
  end

  # The queued messages' ids, in the order they start.
  defp queue(thread_id) do
    state = current(thread_id)
    messages = StreamState.get(state, "message")

    for run <- state |> StreamState.list("run") |> Enum.sort_by(& &1["queuePosition"]),
        run["status"] == "queued",
        do: messages[run["userMessageId"]]["id"]
  end

  # What a restart does to one thread: its provider process goes with the MC, and boot
  # recovery ends what ran and holds the queue.
  defp restart(thread_id) do
    for {pid, _} <- Registry.lookup(HalC2.Codex.Registry, thread_id),
        do: :ok = DynamicSupervisor.terminate_child(HalC2.Codex.Supervisor, pid)

    HalC2.Orchestration.Recovery.settle(thread_id)
  end

  # Resume at the reset (or cancel that, `auto` false), as the limit banner asks for the
  # thread's current stop.
  defp recover(thread_id, auto \\ true), do: choose(thread_id, %{"autoResume" => auto})

  # The options `choice` names for the thread's current stop, leaving the others out.
  defp choose(thread_id, choice) do
    shell = HalC2.Projection.Shell.thread_shell(current(thread_id))

    Orchestration.dispatch(%{
      "type" => "thread.metadata.update",
      "threadId" => thread_id,
      "limitRecovery" =>
        Map.merge(
          %{"runId" => shell["latestRunId"], "resetAt" => shell["usageLimitResetAt"]},
          choice
        )
    })
  end

  # Snoozes the thread for an hour, a time of the user's own; returns it.
  defp snooze_by_hand(thread_id) do
    until = DateTime.utc_now() |> DateTime.add(1, :hour) |> DateTime.to_iso8601()

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.snooze",
        "threadId" => thread_id,
        "snoozedUntil" => until
      })

    refute wakes_at_reset?(thread_id)
    until
  end

  defp switch(thread_id, instance) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "provider.switch",
        "threadId" => thread_id,
        "modelSelection" => %{"instanceId" => instance, "model" => "default"}
      })

    assert get_in(thread(thread_id), ["modelSelection", "instanceId"]) == instance
  end

  defp thread(thread_id), do: StreamState.get(current(thread_id), "thread")[thread_id]
  defp recovery(thread_id), do: thread(thread_id)["limitRecovery"]
  defp snoozed_until(thread_id), do: thread(thread_id)["snoozedUntil"]

  defp wakes_at_reset?(thread_id),
    do: snoozed_until(thread_id) == recovery(thread_id)["resetAt"]

  # What the recovery sweep a week on decides on for the thread, before it dispatches it.
  defp decided(thread_id) do
    later = System.system_time(:millisecond) + 7 * 86_400_000
    HalC2.Orchestration.LimitRecovery.decide(thread_id, later)
  end

  # What a recovery sweep `in_ms` from now decides on with the settings set so: the arm of
  # a thread that has none.
  defp armed_by_settings(thread_id, auto, snooze, in_ms \\ 0) do
    settings = %{"autoResumeLimitedThreads" => auto, "snoozeLimitedThreads" => snooze}
    now = System.system_time(:millisecond) + in_ms
    HalC2.Orchestration.LimitRecovery.decide(thread_id, now, settings)
  end

  defp patch_thread(thread_id, fields),
    do:
      {:ok, _} =
        HalC2.Streams.commit(thread_id, :thread, [{"thread", thread_id, %{"s" => fields}}])

  # The recovery sweep a week on, past every reset the fake reports.
  defp sweep(thread_id) do
    HalC2.Streams.flush_shell(thread_id)
    HalC2.Orchestration.LimitRecovery.sweep(System.system_time(:millisecond) + 7 * 86_400_000)
  end

  defp user_messages(thread_id) do
    for {id, %{"role" => "user"}} <- StreamState.get(current(thread_id), "message"),
        do: id
  end

  # The waits below wait on the event itself, however long it takes; a hang fails at
  # the test's timeout.
  defp await_call(stream, from),
    do: receive(do: ({:trace, ^stream, :receive, {:"$gen_call", {^from, _}, _}} -> :ok))

  # Waits for `from`'s transaction on the suspended, traced (`:receive` and `:send`)
  # `stream`, answering each call it makes before it and holding it again after.
  defp await_transact(stream, from) do
    receive do
      {:trace, ^stream, :receive, {:"$gen_call", {^from, _}, {:transact, _, _, _}}} ->
        :ok

      {:trace, ^stream, :receive, {:"$gen_call", {^from, tag}, _}} ->
        true = :erlang.suspend_process(from)
        :ok = :sys.resume(stream)
        receive(do: ({:trace, ^stream, :send, {^tag, _}, _} -> :ok))
        :ok = :sys.suspend(stream)
        true = :erlang.resume_process(from)
        await_transact(stream, from)
    end
  end

  # Waits for monitor `ref`'s process to exit; returns why.
  defp await_down(ref), do: receive(do: ({:DOWN, ^ref, :process, _, reason} -> reason))

  defp current(thread_id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))

  defp runs(state), do: state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

  defp await_item(thread_id, id) do
    unless StreamState.get(current(thread_id), "turn-item")[id] do
      receive do
        {:hal_c2_stream, ^thread_id, _} -> await_item(thread_id, id)
      end
    end
  end

  # Waits until the thread's runs, in order, have these statuses; returns the runs.
  defp await_statuses(thread_id, statuses) do
    runs = runs(current(thread_id))

    if Enum.map(runs, & &1["status"]) == statuses do
      runs
    else
      receive do
        {:hal_c2_stream, ^thread_id, _} -> await_statuses(thread_id, statuses)
      end
    end
  end
end
