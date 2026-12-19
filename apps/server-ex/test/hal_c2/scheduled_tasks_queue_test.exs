defmodule HalC2.ScheduledTasksQueueTest do
  use ExUnit.Case, async: false

  alias HalC2.ScheduledTasks
  alias HalC2.StreamState

  @moduletag :tmp_dir
  @clock {__MODULE__, :clock}

  # Every wait here is for a message the scheduler sends, so this only bounds how
  # long a failing test takes to say so.
  @wait 5_000

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    File.write!(Path.join(dir, "config.json"), "{}")
    HalC2.PersistentTerm.put(@clock, ~U[2026-06-01 08:00:00.000Z])
    Application.put_env(:hal_c2, :scheduled_tasks_clock, fn -> :persistent_term.get(@clock) end)

    on_exit(fn ->
      :persistent_term.erase(@clock)
      Application.delete_env(:hal_c2, :scheduled_tasks_clock)
    end)

    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(ScheduledTasks)
    start_supervised!(HalC2.Flows.Supervisor)
    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => "busy",
        "projectId" => "p1",
        "title" => "Busy",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{"busy", {"thread", _}}]}}, @wait
    {:ok, _} = ScheduledTasks.subscribe(self())
    :ok
  end

  # The thread's turn is being stopped by a Stop that holds the queue: whatever the
  # MC sends it now waits in the queue, held, until the user sends something.
  defp hold_queue(thread_id) do
    at = HalC2.Orchestration.Entities.now()

    ids = %{
      thread: thread_id,
      run: "run-active",
      root_node: "node-active",
      provider_thread: "provider-thread:codex:#{thread_id}",
      message: "m-active",
      attempt: "attempt-active",
      instance: "codex",
      driver: "codex"
    }

    run =
      ids
      |> HalC2.Orchestration.Entities.run(1, %{"instanceId" => "codex", "model" => "gpt-5"}, at)
      |> Map.put("status", "running")

    interrupt = "turn-item:run:run-active:signal:interrupt-request"

    {:ok, _} =
      HalC2.Streams.commit(thread_id, :thread, [
        {"run", "run-active", %{"s" => run}},
        {"turn-item", interrupt, %{"s" => %{"id" => interrupt, "holdQueue" => true}}}
      ])
  end

  defp continue_task(thread_id) do
    {:ok, _} =
      ScheduledTasks.upsert(%{
        "id" => "t1",
        "title" => "t1",
        "prompt" => "check the build",
        "enabled" => true,
        "schedule" => %{"type" => "interval", "everyMs" => 60_000},
        "projectId" => "p1",
        "threadId" => thread_id,
        "threadMode" => "continue"
      })
  end

  # The clock moves a minute, the scheduler ticks, and whatever run that started
  # has been recorded when this returns.
  defp next_minute do
    HalC2.PersistentTerm.put(
      @clock,
      DateTime.add(:persistent_term.get(@clock), 60_000, :millisecond)
    )

    send(ScheduledTasks, :tick)
    :sys.get_state(ScheduledTasks)
    await_idle()
  end

  defp task do
    {:ok, %{"tasks" => tasks}} = ScheduledTasks.list()
    Enum.find(tasks, &(&1["id"] == "t1"))
  end

  defp await_idle do
    if task()["lastRunStatus"] == "running" do
      assert_receive {:hal_c2_scheduled_tasks, _, _}, @wait
      await_idle()
    end
  end

  # The task's prompts waiting in the thread's queue.
  defp queued_copies(thread_id) do
    state = HalC2.Streams.state(thread_id)
    messages = StreamState.get(state, "message")

    for %{"status" => "queued"} = run <- StreamState.list(state, "run"),
        messages[run["userMessageId"]]["scheduledTaskId"] == "t1",
        do: run
  end

  test "a task whose last prompt still waits in a held queue does not queue another" do
    hold_queue("busy")
    continue_task("busy")

    next_minute()
    assert [%{"queueHeld" => true}] = queued_copies("busy")
    assert %{"runCount" => 1, "lastRunStatus" => "succeeded"} = task()

    next_minute()
    assert [_one] = queued_copies("busy")

    # The tick that queued nothing is no run: it is logged as turned away, and the
    # task is aimed at its next minute.
    assert %{"runCount" => 1, "lastRunStatus" => "succeeded", "nextRunAt" => next} = task()
    assert next == "2026-06-01T08:03:00.000Z"

    # Its log shows both, newest first: the skip and the run that queued the prompt.
    assert {:ok,
            %{
              "deliveries" => [
                %{"outcome" => "busy", "detail" => detail, "receivedAt" => skipped},
                %{
                  "outcome" => "accepted",
                  "trigger" => "scheduled",
                  "status" => "succeeded",
                  "receivedAt" => ran
                }
              ]
            }} = ScheduledTasks.webhook_deliveries(%{"id" => "t1"})

    assert detail =~ "still waiting"
    assert {skipped, ran} == {"2026-06-01T08:02:00.000Z", "2026-06-01T08:01:00.000Z"}
  end

  # A scheduler that restarts while flows run rebuilds its view of them in a
  # process of its own, and a tick can come first: the view, emptied here as
  # it is then, does not yet name the task's thread, and the run reads it
  # from the flow.
  test "a run due before a restarted scheduler's view is rebuilt still finds its last prompt waiting" do
    hold_queue("busy")
    continue_task("busy")

    next_minute()
    assert [_one] = queued_copies("busy")

    :sys.replace_state(ScheduledTasks, &%{&1 | view: []})
    next_minute()

    assert [_one] = queued_copies("busy")
    assert %{"runCount" => 1} = task()
  end

  test "a run by hand is logged with what started it, and is not held back by the queue" do
    hold_queue("busy")
    continue_task("busy")

    next_minute()
    {:ok, _} = ScheduledTasks.run_now(%{"id" => "t1"})
    await_idle()

    assert {:ok, %{"deliveries" => deliveries}} =
             ScheduledTasks.webhook_deliveries(%{"id" => "t1"})

    assert Enum.map(deliveries, &{&1["outcome"], &1["trigger"], &1["status"]}) == [
             {"accepted", "manual", "succeeded"},
             {"accepted", "scheduled", "succeeded"}
           ]
  end

  # The cap is lowered so two runs fill the log.
  test "a run skipped at a full log keeps the oldest run that happened" do
    Application.put_env(:hal_c2, :scheduled_tasks_logged_runs, 2)
    on_exit(fn -> Application.delete_env(:hal_c2, :scheduled_tasks_logged_runs) end)

    hold_queue("busy")
    continue_task("busy")

    next_minute()
    {:ok, _} = ScheduledTasks.run_now(%{"id" => "t1"})
    await_idle()
    next_minute()

    assert {:ok, %{"deliveries" => deliveries}} =
             ScheduledTasks.webhook_deliveries(%{"id" => "t1"})

    assert Enum.map(deliveries, &{&1["outcome"], &1["trigger"]}) == [
             {"busy", nil},
             {"accepted", "manual"},
             {"accepted", "scheduled"}
           ]
  end

  test "a prompt the user cancelled from the queue no longer holds the next one back" do
    hold_queue("busy")
    continue_task("busy")

    next_minute()
    [copy] = queued_copies("busy")

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "queued-run.cancel",
        "threadId" => "busy",
        "runId" => copy["id"]
      })

    assert queued_copies("busy") == []

    next_minute()
    assert [%{"id" => id}] = queued_copies("busy")
    assert id != copy["id"]
    assert %{"runCount" => 2} = task()
  end
end
