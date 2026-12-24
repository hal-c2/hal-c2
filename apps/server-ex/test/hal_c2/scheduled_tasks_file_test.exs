defmodule HalC2.ScheduledTasksFileTest do
  @moduledoc """
  What the scheduler does with a scheduled-tasks.json it cannot read (#3199, #3200) or
  cannot write (#3741).
  """

  use ExUnit.Case, async: false

  alias HalC2.{ScheduledTasks, Space}
  alias HalC2.Space.Schedule

  @moduletag :tmp_dir
  @moduletag :capture_log
  @clock {__MODULE__, :clock}

  # Bounds how long a failing test takes to say so; every wait is for a message.
  @wait 5_000

  # A list cut off as it was written.
  @truncated ~s([{"id":"flow:t1:)

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    :persistent_term.put(@clock, ~U[2026-06-01 08:00:00.000Z])
    Application.put_env(:hal_c2, :scheduled_tasks_clock, fn -> :persistent_term.get(@clock) end)
    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _, _ -> {:ok, %{}} end)

    on_exit(fn ->
      :persistent_term.erase(@clock)
      Application.delete_env(:hal_c2, :scheduled_tasks_clock)
      Application.delete_env(:hal_c2, :scheduled_tasks_fire)
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(ScheduledTasks)
    start_supervised!(HalC2.Flows.Supervisor)
    {:ok, _} = ScheduledTasks.subscribe(self())
    %{path: Path.join(HalC2.Paths.data_dir(), "scheduled-tasks.json")}
  end

  defp interval_task(id, fields \\ %{}) do
    %{
      "id" => id,
      "title" => id,
      "prompt" => "go",
      "enabled" => true,
      "schedule" => %{"type" => "interval", "everyMs" => 60_000},
      "projectId" => "p1"
    }
    |> Map.merge(fields)
    |> ScheduledTasks.upsert()
  end

  # Moves the clock and wakes the scheduler, which has handled it on return.
  defp advance(ms) do
    :persistent_term.put(@clock, DateTime.add(:persistent_term.get(@clock), ms, :millisecond))
    send(ScheduledTasks, :tick)
    :sys.get_state(ScheduledTasks)
  end

  defp task(id) do
    {:ok, %{"tasks" => tasks}} = ScheduledTasks.list()
    Enum.find(tasks, &(&1["id"] == id))
  end

  defp await(id, fun) do
    task = task(id)

    if task && fun.(task) do
      task
    else
      receive do
        {:hal_c2_scheduled_tasks, _, _} -> await(id, fun)
      after
        @wait -> flunk("task #{id} never got there: #{inspect(task)}")
      end
    end
  end

  defp ran(id, times),
    do: await(id, &(&1["runCount"] == times and &1["lastRunStatus"] != "running"))

  # Stops the scheduler, runs `change` on its file, and starts it again.
  defp restart(path, change) do
    :ok = stop_supervised(ScheduledTasks)
    change.(path)
    start_supervised!(ScheduledTasks)
    {:ok, _} = ScheduledTasks.subscribe(self())
  end

  # Nothing can be written beside the file until `writable/1`, or the test ends.
  defp unwritable(path) do
    dir = Path.dirname(path)
    on_exit(fn -> File.chmod!(dir, 0o755) end)
    File.chmod!(dir, 0o555)
  end

  defp writable(path), do: path |> Path.dirname() |> File.chmod!(0o755)

  defp records(path), do: path |> File.read!() |> JSON.decode!()

  defp message({:error, %{"message" => message}}), do: message

  test "a file that cannot be read as the MC starts is kept, and taken in once repaired", ctx do
    {:ok, _} = interval_task("t1")
    advance(60_000)
    ran("t1", 1)
    saved = File.read!(ctx.path)

    restart(ctx.path, &File.write!(&1, @truncated))

    # The task is still a flow, so it is listed, saying what is wrong, and still runs.
    shown = await("t1", & &1["nextRunAt"])
    assert shown["triggerError"] =~ ctx.path
    assert shown["triggerError"] =~ "not a list of tasks in JSON"
    advance(60_000)
    ran("t1", 1)

    # What a user changes would be lost, so it is refused, with the same reason.
    for change <- [
          fn -> interval_task("t2") end,
          fn -> ScheduledTasks.set_enabled(%{"id" => "t1", "enabled" => false}) end,
          fn -> ScheduledTasks.delete(%{"id" => "t1"}) end
        ] do
      assert message(change.()) == shown["triggerError"]
    end

    assert task("t2") == nil
    assert task("t1")["enabled"]
    assert File.read!(ctx.path) == @truncated

    File.write!(ctx.path, saved)
    send(ScheduledTasks, :tick)
    :sys.get_state(ScheduledTasks)

    # The run before the restart and the one made while the file could not be read.
    assert %{"runCount" => 2} = repaired = task("t1")
    refute repaired["triggerError"]
    assert [%{"flow" => %{"flowId" => "t1"}, "runCount" => 2}] = records(ctx.path)
    assert {:ok, _} = interval_task("t2")
  end

  test "a run due by a file that could not be read fires once, when it can be", ctx do
    {:ok, _} = interval_task("t1")
    advance(30_000)
    saved = File.read!(ctx.path)
    restart(ctx.path, &File.write!(&1, @truncated))

    # When it was due is only in the file, so it is aimed from the start.
    assert %{"nextRunAt" => "2026-06-01T08:01:30.000Z"} = await("t1", & &1["nextRunAt"])
    advance(30_000)
    assert %{"runCount" => 0, "lastRunStatus" => "never"} = task("t1")

    File.write!(ctx.path, saved)
    advance(0)
    ran("t1", 1)
    advance(0)
    assert %{"runCount" => 1, "nextRunAt" => "2026-06-01T08:02:00.000Z"} = task("t1")
  end

  test "a run skipped while the file could not be read is not due again after", ctx do
    {:ok, _} = interval_task("t1", %{"threadId" => "th1"})

    # The prompt the task sent last still waits in its thread.
    {:ok, _} =
      HalC2.Streams.commit("th1", :thread, [
        {"run", "r1",
         %{"s" => %{"id" => "r1", "status" => "queued", "userMessageId" => "message1"}}},
        {"message", "message1", %{"s" => %{"id" => "message1", "scheduledTaskId" => "t1"}}}
      ])

    saved = File.read!(ctx.path)
    restart(ctx.path, &File.write!(&1, @truncated))
    await("t1", & &1["nextRunAt"])
    advance(60_000)
    skipped = &(&1["nextRunAt"] == "2026-06-01T08:02:00.000Z" and &1["lastRunStatus"] == "never")
    await("t1", skipped)

    File.write!(ctx.path, saved)
    advance(0)
    await("t1", skipped)
    {:ok, %{"deliveries" => log}} = ScheduledTasks.webhook_deliveries(%{"id" => "t1"})
    assert [%{"outcome" => "busy"}] = log
  end

  test "a file that stops being readable while the MC runs is not written over", ctx do
    {:ok, _} = interval_task("t1")
    File.write!(ctx.path, @truncated)

    assert message(interval_task("t2")) =~ ctx.path
    assert message(ScheduledTasks.delete(%{"id" => "t1"})) =~ ctx.path
    assert task("t1")["triggerError"] =~ ctx.path

    advance(60_000)
    ran("t1", 1)
    assert File.read!(ctx.path) == @truncated

    # Moved elsewhere: what the scheduler holds is saved again.
    File.rm!(ctx.path)
    assert {:ok, _} = interval_task("t2")
    refute task("t1")["triggerError"]
    assert ctx.path |> records() |> Enum.map(& &1["runCount"]) |> Enum.sort() == [0, 1]
  end

  test "a file that cannot be opened is not taken for no tasks", ctx do
    {:ok, _} = interval_task("t1")

    restart(ctx.path, fn path ->
      File.rm!(path)
      File.mkdir!(path)
    end)

    assert message(interval_task("t2")) =~ "illegal operation on a directory"
    assert File.dir?(ctx.path)
  end

  test "an empty or missing file holds no tasks and is written", ctx do
    for change <- [&File.write!(&1, ""), &File.write!(&1, " \n"), &File.rm!/1] do
      {:ok, _} = interval_task("t1")
      restart(ctx.path, change)
      assert {:ok, %{"task" => task}} = interval_task("t1")
      refute task["triggerError"]
      assert [%{"flow" => %{"flowId" => "t1"}}] = records(ctx.path)
    end
  end

  test "a page whose task cannot be read says so and keeps its update", ctx do
    {:ok, space} = Space.create("Work")
    {:ok, page} = Space.create_page(space["id"], "Status")
    cadence = %{"type" => "interval", "everyMs" => 7_200_000}
    {:ok, _} = Schedule.set(space["id"], page["id"], "Summarise", cadence)
    saved = File.read!(ctx.path)
    schedule = fn -> elem(Space.page(space["id"], page["id"]), 1).page["schedule"] end
    before = schedule.()
    assert before["nextRunAt"]

    restart(ctx.path, &File.write!(&1, "{}"))
    :sys.get_state(ScheduledTasks)

    assert %{"instruction" => "Summarise", "nextRunAt" => nil, "lastRunStatus" => "failed"} =
             shown = schedule.()

    assert shown["lastRunError"] =~ ctx.path
    assert {:error, _, refused} = Schedule.set(space["id"], page["id"], "Else", cadence)
    assert refused == shown["lastRunError"]
    assert {:error, _, ^refused} = Schedule.remove(space["id"], page["id"])
    assert schedule.() == shown
    assert File.read!(ctx.path) == "{}"

    File.write!(ctx.path, saved)
    send(ScheduledTasks, :tick)
    :sys.get_state(ScheduledTasks)
    assert schedule.() == before

    # Moved away instead, the page's task is gone, and the page no longer shows one.
    restart(ctx.path, &File.write!(&1, "{}"))
    :sys.get_state(ScheduledTasks)
    assert schedule.() == shown
    File.rm!(ctx.path)
    send(ScheduledTasks, :tick)
    :sys.get_state(ScheduledTasks)
    assert schedule.() == nil
  end

  test "a file that cannot be written loses nothing, and is written once it can be", ctx do
    {:ok, _} = interval_task("t1")
    scheduler = Process.whereis(ScheduledTasks)
    unwritable(ctx.path)

    # The change that finds it out is saved with its flow, so it is made, and says why.
    assert {:ok, %{"task" => %{"triggerError" => refused}}} =
             ScheduledTasks.set_enabled(%{"id" => "t1", "enabled" => false})

    assert refused =~ "could not write #{ctx.path} (permission denied)"
    refute task("t1")["enabled"]
    writable(ctx.path)
    {:ok, %{"task" => back}} = ScheduledTasks.set_enabled(%{"id" => "t1", "enabled" => true})
    refute back["triggerError"]
    unwritable(ctx.path)
    advance(60_000)
    ran("t1", 1)
    before = task("t1")
    assert before["triggerError"] == refused

    # Those after it are refused, with the same reason, and made nowhere.
    for change <- [
          fn -> interval_task("t2") end,
          fn -> interval_task("t1") end,
          fn -> ScheduledTasks.set_enabled(%{"id" => "t1", "enabled" => false}) end,
          fn -> ScheduledTasks.delete(%{"id" => "t1"}) end
        ],
        do: assert(message(change.()) == refused)

    assert HalC2.Flows.get("t2") == nil
    assert {:ok, %{"tasks" => [shown]}} = ScheduledTasks.list()
    assert shown == before

    # It runs on, keeps what it ran, and says why until a save works.
    advance(60_000)
    ran("t1", 2)

    assert task("t1")["triggerError"] == refused
    assert Process.whereis(ScheduledTasks) == scheduler
    assert [%{"runCount" => 0}] = records(ctx.path)
    refute File.exists?(ctx.path <> ".tmp")

    writable(ctx.path)
    advance(0)
    refute task("t1")["triggerError"]
    assert [%{"runCount" => 2, "lastRunStatus" => "succeeded"}] = records(ctx.path)
  end

  test "a run finds the file cannot be written, and a user's change writes it again", ctx do
    {:ok, _} = interval_task("t1")
    unwritable(ctx.path)
    advance(60_000)
    assert_receive {:hal_c2_scheduled_tasks, _, [%{"triggerError" => why}]}, @wait
    assert why =~ "could not write"
    ran("t1", 1)

    # Tried again before a change is refused: no tick, no restart.
    writable(ctx.path)
    assert {:ok, _} = interval_task("t2")
    refute task("t1")["triggerError"]
    assert ctx.path |> records() |> Enum.map(& &1["runCount"]) |> Enum.sort() == [0, 1]
  end

  test "a reason is logged once, not on every tick", ctx do
    {:ok, _} = interval_task("t1")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        unwritable(ctx.path)
        advance(60_000)
        ran("t1", 1)
        for _ <- 1..3, do: advance(0)
        interval_task("t2")
        writable(ctx.path)
        for _ <- 1..3, do: advance(0)
      end)

    assert [_, _] = String.split(log, "could not write #{ctx.path}")
  end

  test "a file that reads but cannot be written as the MC starts holds its tasks", ctx do
    {:ok, _} = interval_task("t1")
    advance(60_000)
    ran("t1", 1)
    saved = File.read!(ctx.path)

    # A record nobody can read has the start itself save, too.
    for extra <- [[], [%{"id" => "x", "enabled" => "yes"}]] do
      restart(ctx.path, fn path ->
        File.write!(path, JSON.encode!(JSON.decode!(saved) ++ extra))
        unwritable(path)
      end)

      :sys.get_state(ScheduledTasks)
      assert %{"runCount" => 1, "triggerError" => why} = task("t1")
      assert why =~ "could not write"
      assert length(records(ctx.path)) == 1 + length(extra)
      writable(ctx.path)
    end

    advance(60_000)
    ran("t1", 2)
    refute task("t1")["triggerError"]
  end

  test "a directory in the way of the write is no reason to stop either", ctx do
    {:ok, _} = interval_task("t1")
    File.mkdir!(ctx.path <> ".tmp")
    advance(60_000)
    ran("t1", 1)
    assert message(interval_task("t2")) =~ "illegal operation on a directory"
    File.rmdir!(ctx.path <> ".tmp")
    assert {:ok, _} = interval_task("t2")
  end

  # Upstream #18820: a request that could not be accepted kept its duplicate key, so
  # the sender's retry was answered as a duplicate and never ran.
  test "a webhook request whose key cannot be saved is not run, and its retry runs once", ctx do
    request = webhook(%{"dedupe" => %{"replayKey" => "{{headers.x-id}}"}})
    unwritable(ctx.path)

    # The first finds the file cannot be written, the second knows it already.
    for _ <- 1..2 do
      assert {:refused, 500, message} = request.("abc")
      assert message == "This request could not be saved, so it was not run. Send it again later."
      assert %{"runCount" => 0, "lastRunStatus" => "never"} = task("hook")
      assert {:ok, %{"deliveries" => []}} = ScheduledTasks.webhook_deliveries(%{"id" => "hook"})
    end

    refute_received {:fired, _}
    writable(ctx.path)

    # Two retries at once: one runs, and the other is told to come back or that it ran.
    answers =
      1..2 |> Enum.map(fn _ -> Task.async(fn -> request.("abc") end) end) |> Task.await_many()

    assert [_] = for({:accepted, id} <- answers, do: id)

    assert Enum.all?(answers, fn
             {:accepted, _} -> true
             {:refused, 503, _} -> true
             {:ignored, "duplicate", _} -> true
             _ -> false
           end)

    ran("hook", 1)
    assert {:ignored, "duplicate", _} = request.("abc")

    restart(ctx.path, fn _ -> :ok end)
    await("hook", & &1["enabled"])
    assert {:ignored, "duplicate", _} = request.("abc")
    ran("hook", 1)
    assert_received {:fired, _}
    refute_received {:fired, _}
  end

  test "a webhook request without a duplicate key runs while the file cannot be written", ctx do
    request = webhook(%{})
    unwritable(ctx.path)
    assert {:accepted, _} = request.("abc")
    ran("hook", 1)
    assert_received {:fired, _}
  end

  # A request sender for a webhook task saved with `schedule`, given the request's id;
  # each run tells the test.
  defp webhook(schedule) do
    test = self()

    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _, key ->
      send(test, {:fired, key})
      {:ok, %{}}
    end)

    {:ok, _} =
      ScheduledTasks.upsert(%{
        "id" => "hook",
        "title" => "hook",
        "prompt" => "go",
        "enabled" => true,
        "schedule" => Map.put(schedule, "type", "webhook"),
        "projectId" => "p1"
      })

    {:ok, %{"path" => path}} = ScheduledTasks.webhook_url(%{"id" => "hook"})
    token = path |> String.split("/") |> List.last()

    fn id ->
      ScheduledTasks.deliver(
        "hook",
        token,
        ScheduledTasks.Webhook.request([{"x-id", id}], "", "{}")
      )
    end
  end

  test "a page's update is not changed while the file cannot be written", ctx do
    {:ok, space} = Space.create("Work")
    {:ok, page} = Space.create_page(space["id"], "Status")
    {:ok, other} = Space.create_page(space["id"], "Other")
    cadence = %{"type" => "interval", "everyMs" => 7_200_000}
    {:ok, _} = Schedule.set(space["id"], page["id"], "Summarise", cadence)
    schedule = fn page -> elem(Space.page(space["id"], page["id"]), 1).page["schedule"] end
    before = schedule.(page)
    [record] = ScheduledTasks.page_tasks()

    for change <- [
          fn -> Schedule.set(space["id"], page["id"], "Else", cadence) end,
          fn -> Schedule.set(space["id"], other["id"], "New", cadence) end,
          fn -> Schedule.set_enabled(space["id"], page["id"], false) end,
          fn -> Schedule.remove(space["id"], page["id"]) end,
          fn -> ScheduledTasks.delete(%{"id" => record["id"]}) end
        ] do
      # Each finds the failure itself: the one before it ended with a save.
      unwritable(ctx.path)

      why =
        case change.() do
          {:error, _, why} -> why
          {:error, %{"message" => why}} -> why
        end

      assert why =~ "could not write #{ctx.path}"
      assert ScheduledTasks.page_tasks() == [record]
      assert schedule.(page) == before
      assert schedule.(other) == nil
      writable(ctx.path)
      advance(0)
      assert records(ctx.path) == [record]
    end

    assert {:ok, %{"schedule" => %{"enabled" => false}}} =
             Schedule.set_enabled(space["id"], page["id"], false)

    assert {:ok, _} = Schedule.remove(space["id"], page["id"])
    assert records(ctx.path) == []
  end

  describe "a flow's task armed afresh over a record that cannot be read" do
    setup ctx do
      {:ok, _} = interval_task("t1")
      advance(60_000)
      ran("t1", 1)
      %{ran_at: task("t1")["lastRunAt"], path: ctx.path}
    end

    # Rewrites t1's record with `fields`, and answers the task its flow then arms.
    defp healed(path, fields) do
      restart(path, fn path ->
        [record] = records(path)
        File.write!(path, JSON.encode!([Map.merge(record, fields)]))
      end)

      HalC2.Flows.Live.rearm("t1")
      task = await("t1", & &1["nextRunAt"])
      # The fresh record took the unreadable one's place.
      assert [%{"nextRunAt" => next, "runCount" => count}] = records(path)
      assert {next, count} == {task["nextRunAt"], task["runCount"]}
      task
    end

    test "keeps the run count and last run it still holds", ctx do
      task = healed(ctx.path, %{"nextRunAt" => 42, "runCount" => 7})
      assert %{"runCount" => 7, "lastRunStatus" => "succeeded", "lastRunError" => nil} = task
      assert task["lastRunAt"] == ctx.ran_at
    end

    test "keeps why its last run failed", ctx do
      failed = %{"nextRunAt" => 42, "lastRunStatus" => "failed", "lastRunError" => "no"}
      assert %{"lastRunStatus" => "failed", "lastRunError" => "no"} = healed(ctx.path, failed)
    end

    test "still hears that its last run was stopped after it reported success", ctx do
      assert %{"lastRunStatus" => "succeeded"} = healed(ctx.path, %{"nextRunAt" => 42})
      sent = HalC2.Orchestration.Entities.now()
      GenServer.cast(ScheduledTasks, {:outcome, "t1", sent, "The run was stopped."})
      :sys.get_state(ScheduledTasks)
      assert %{"lastRunStatus" => "failed", "lastRunError" => "The run was stopped."} = task("t1")
    end

    test "shows a run the stop cut off as failed", ctx do
      task = healed(ctx.path, %{"nextRunAt" => 42, "lastRunStatus" => "running"})
      assert %{"runCount" => 1, "lastRunStatus" => "failed"} = task
      assert task["lastRunError"] == "The server stopped during this run."
    end

    test "takes no value of the wrong type", ctx do
      for {count, at, status} <- [
            {"many", ctx.ran_at, 7},
            {-1, 42, "succeeded"},
            {1.5, "yesterday", "succeeded"}
          ] do
        task =
          healed(ctx.path, %{
            "nextRunAt" => 42,
            "runCount" => count,
            "lastRunAt" => at,
            "lastRunStatus" => status
          })

        assert %{"runCount" => 0, "lastRunAt" => nil, "lastRunStatus" => "never"} = task
      end

      task = healed(ctx.path, %{"nextRunAt" => 42, "runCount" => 3, "lastRunAt" => 42})
      assert %{"runCount" => 3, "lastRunAt" => nil, "lastRunStatus" => "never"} = task

      wrong = %{"nextRunAt" => 42, "lastRunStatus" => "failed", "lastRunError" => %{"a" => 1}}
      assert %{"lastRunStatus" => "failed", "lastRunError" => nil} = healed(ctx.path, wrong)
    end
  end
end
