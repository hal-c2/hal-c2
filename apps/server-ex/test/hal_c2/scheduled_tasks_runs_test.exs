defmodule HalC2.ScheduledTasksRunsTest do
  use ExUnit.Case, async: false

  alias HalC2.ScheduledTasks

  @moduletag :tmp_dir
  @clock {__MODULE__, :clock}

  # Every wait here is for a message the scheduler or a run sends, so this only bounds
  # how long a failing test takes to say so. ExUnit's 100 ms default is shorter than a
  # loaded runner may take to schedule the process that sends it.
  @wait 5_000

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    :persistent_term.put(@clock, ~U[2026-06-01 08:00:00.000Z])
    Application.put_env(:hal_c2, :scheduled_tasks_clock, fn -> :persistent_term.get(@clock) end)

    on_exit(fn ->
      :persistent_term.erase(@clock)
      Application.delete_env(:hal_c2, :scheduled_tasks_clock)
      Application.delete_env(:hal_c2, :scheduled_tasks_fire)
      Application.delete_env(:hal_c2, :scheduled_tasks_run_timeout_ms)
    end)

    # A scheduled task is a flow now, so its timer runs beside the flows.
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(ScheduledTasks)
    start_supervised!(HalC2.Flows.Supervisor)
    {:ok, _} = ScheduledTasks.subscribe(self())
    :ok
  end

  defp interval_task(id \\ "t1") do
    {:ok, _} =
      ScheduledTasks.upsert(%{
        "id" => id,
        "title" => id,
        "prompt" => "go",
        "enabled" => true,
        "schedule" => %{"type" => "interval", "everyMs" => 60_000},
        "projectId" => "p1"
      })
  end

  defp advance(ms) do
    :persistent_term.put(@clock, DateTime.add(:persistent_term.get(@clock), ms, :millisecond))
    send(ScheduledTasks, :tick)
    :sys.get_state(ScheduledTasks)
  end

  defp task(id \\ "t1") do
    {:ok, %{"tasks" => tasks}} = ScheduledTasks.list()
    Enum.find(tasks, &(&1["id"] == id))
  end

  defp await_idle(id \\ "t1") do
    if task(id)["lastRunStatus"] == "running" do
      assert_receive {:hal_c2_scheduled_tasks, _, _}, @wait
      await_idle(id)
    end
  end

  test "a run that exits fails its task and the scheduler lives on" do
    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _, _ -> exit(:crashed) end)
    server = Process.whereis(ScheduledTasks)
    interval_task()

    advance(60_000)
    await_idle()

    assert Process.whereis(ScheduledTasks) == server
    assert %{"lastRunStatus" => "failed", "runCount" => 1} = task()
  end

  test "a run in flight does not block the scheduler or keep its timer spinning" do
    blocking_fire()
    interval_task()
    advance(60_000)
    assert_receive {:started, run}, @wait
    send(run, :armed)

    # Answers while the run is out, and is not waiting on the due time it already met.
    assert %{"lastRunStatus" => "running"} = task()
    assert Process.read_timer(:sys.get_state(ScheduledTasks).timer) > 1_000

    send(run, :release)
    await_idle()
    assert %{"lastRunStatus" => "succeeded", "runCount" => 1} = task()
  end

  test "enabling a task that is already on keeps its pending run" do
    {:ok, %{"task" => %{"nextRunAt" => next}}} = interval_task()
    :persistent_term.put(@clock, DateTime.add(:persistent_term.get(@clock), 30_000, :millisecond))

    assert {:ok, %{"task" => %{"nextRunAt" => ^next}}} =
             ScheduledTasks.set_enabled(%{"id" => "t1", "enabled" => true})
  end

  # A fire that blocks until released. It cannot finish before the test says
  # `:armed`, so a test that monitors the run on `{:started, run}` always has its
  # monitor in place first: there is no window in which the run has already gone
  # and the monitor answers `:noproc` (#207).
  defp blocking_fire do
    test = self()

    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _, _ ->
      send(test, {:started, self()})

      receive do
        :armed -> :ok
      end

      receive do
        :release -> {:ok, %{}}
      end
    end)
  end

  # Monitors a started run, then lets it proceed (see `blocking_fire/0`).
  defp monitor_started(run) do
    ref = Process.monitor(run)
    send(run, :armed)
    ref
  end

  test "a task deleted and made again during a run does not take the old run's result" do
    blocking_fire()
    interval_task()
    caller = Task.async(fn -> ScheduledTasks.run_now(%{"id" => "t1"}) end)
    assert_receive {:started, run}, @wait
    ref = monitor_started(run)

    assert {:ok, %{"id" => "t1"}} = ScheduledTasks.delete(%{"id" => "t1"})
    assert {:error, %{"message" => "Schedule task not found."}} = Task.await(caller)
    assert_receive {:DOWN, ^ref, :process, ^run, :killed}, @wait

    interval_task()
    assert %{"lastRunStatus" => "never", "runCount" => 0} = task()

    # Nothing of the old run is left to block the new task.
    Task.async(fn -> ScheduledTasks.run_now(%{"id" => "t1"}) end)
    assert_receive {:started, _}, @wait
  end

  test "a run does not outlive the scheduler that started it" do
    blocking_fire()
    interval_task()
    advance(60_000)
    assert_receive {:started, run}, @wait
    ref = monitor_started(run)

    # The run is linked to the scheduler from the moment it exists, so the kill below
    # reaches it however late the exit signal is delivered.
    scheduler = Process.whereis(ScheduledTasks)
    assert {:links, links} = Process.info(run, :links)
    assert scheduler in links

    Process.exit(scheduler, :kill)

    assert_receive {:DOWN, ^ref, :process, ^run, :killed}, @wait
  end

  test "a scheduler updated in place from before runs were linked outlives a run it ends" do
    scheduler = Process.whereis(ScheduledTasks)
    down = Process.monitor(scheduler)

    # What the version before was: a scheduler that did not trap exits.
    :sys.replace_state(scheduler, fn state ->
      Process.flag(:trap_exit, false)
      state
    end)

    # What a release upgrade (`{update, M, {advanced, []}}`) does for a process whose module changed.
    :ok = :sys.suspend(scheduler)
    :ok = :sys.change_code(scheduler, ScheduledTasks, nil, :hot)
    :ok = :sys.resume(scheduler)

    blocking_fire()
    interval_task()
    caller = Task.async(fn -> ScheduledTasks.run_now(%{"id" => "t1"}) end)
    assert_receive {:started, run}, @wait
    ref = monitor_started(run)
    assert {:ok, _} = ScheduledTasks.delete(%{"id" => "t1"})
    Task.await(caller)
    assert_receive {:DOWN, ^ref, :process, ^run, :killed}, @wait

    _ = :sys.get_state(scheduler)
    refute_received {:DOWN, ^down, _, _, _}
  end

  test "a run started before the scheduler was updated in place does not outlive it" do
    scheduler = Process.whereis(ScheduledTasks)
    blocking_fire()
    interval_task()
    advance(60_000)
    assert_receive {:started, run}, @wait
    ref = monitor_started(run)

    # What the version before was: a scheduler that did not trap exits, nor link its runs.
    :sys.replace_state(scheduler, fn state ->
      Process.flag(:trap_exit, false)
      Process.unlink(run)
      state
    end)

    :ok = :sys.suspend(scheduler)
    :ok = :sys.change_code(scheduler, ScheduledTasks, nil, :hot)
    :ok = :sys.resume(scheduler)

    Process.exit(scheduler, :kill)

    assert_receive {:DOWN, ^ref, :process, ^run, :killed}, @wait
  end

  test "a run that never finishes times out, fails its task and answers its caller" do
    Application.put_env(:hal_c2, :scheduled_tasks_run_timeout_ms, 50)
    blocking_fire()
    interval_task()
    caller = Task.async(fn -> ScheduledTasks.run_now(%{"id" => "t1"}) end)
    assert_receive {:started, run}, @wait
    ref = monitor_started(run)

    # The waiting "run now" caller is answered with the failed task, as for a
    # run that fails or crashes.
    assert {:ok,
            %{
              "task" => %{
                "lastRunStatus" => "failed",
                "lastRunError" => "The run timed out.",
                "runCount" => 1
              }
            }} = Task.await(caller, @wait)

    assert_receive {:DOWN, ^ref, :process, ^run, :killed}, @wait
    assert %{"lastRunStatus" => "failed", "lastRunError" => "The run timed out."} = task()

    # The timed-out run no longer blocks the task: it can run again.
    Application.delete_env(:hal_c2, :scheduled_tasks_run_timeout_ms)
    caller = Task.async(fn -> ScheduledTasks.run_now(%{"id" => "t1"}) end)
    assert_receive {:started, run}, @wait
    send(run, :armed)
    send(run, :release)

    assert {:ok, %{"task" => %{"lastRunStatus" => "succeeded", "runCount" => 2}}} =
             Task.await(caller, @wait)
  end

  # A run started before the cap existed has no timer of its own and none of
  # what its cleanup needs; an upgrade in place arms it for the time left
  # (never more than the cap, even if the clock moved backwards meanwhile)
  # and fills those in, and the armed timer then ends it like any other.
  test "an upgrade in place arms a pre-cap run, which then times out" do
    scheduler = Process.whereis(ScheduledTasks)
    blocking_fire()

    {:ok, _} =
      ScheduledTasks.upsert(%{
        "id" => "t1",
        "title" => "t1",
        "prompt" => "go",
        "enabled" => true,
        "schedule" => %{"type" => "interval", "everyMs" => 60_000},
        "projectId" => "p1",
        "threadId" => "th-old"
      })

    caller = Task.async(fn -> ScheduledTasks.run_now(%{"id" => "t1"}) end)
    assert_receive {:started, run}, @wait
    ref = monitor_started(run)

    old_shape = fn state ->
      Map.update!(state, :runs, fn runs ->
        Map.new(runs, fn {pid, run} ->
          if run[:timer], do: Process.cancel_timer(run.timer)
          Process.unlink(pid)
          {pid, Map.drop(run, [:timer, :thread_id, :message_id])}
        end)
      end)
    end

    upgrade = fn ->
      :ok = :sys.suspend(scheduler)
      :ok = :sys.change_code(scheduler, ScheduledTasks, nil, :hot)
      :ok = :sys.resume(scheduler)
    end

    :sys.replace_state(scheduler, old_shape)
    upgrade.()

    assert %{^run => backfilled} = :sys.get_state(scheduler).runs
    assert backfilled.thread_id == "th-old"
    # The run's record is its flow's timer record now, so its fire key names it.
    assert backfilled.message_id =~ "scheduled-task-message:flow:t1:"
    assert backfilled.message_id =~ ":manual"
    assert is_reference(backfilled.timer)

    # Again, now with a short cap and a clock that moved backwards in
    # flight: the re-armed timer is at most the cap, and firing it fails
    # the task and answers the waiting caller.
    :sys.replace_state(scheduler, old_shape)
    :persistent_term.put(@clock, ~U[2026-06-01 07:00:00.000Z])
    Application.put_env(:hal_c2, :scheduled_tasks_run_timeout_ms, 50)
    upgrade.()

    assert %{^run => rearmed} = :sys.get_state(scheduler).runs
    assert (left = Process.read_timer(rearmed.timer)) == false or left <= 50

    assert {:ok,
            %{
              "task" => %{
                "lastRunStatus" => "failed",
                "lastRunError" => "The run timed out."
              }
            }} = Task.await(caller, @wait)

    assert_receive {:DOWN, ^ref, :process, ^run, :killed}, @wait
  end

  test "a timeout for a run that already finished is ignored" do
    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _, _ -> {:ok, %{}} end)
    interval_task()

    assert {:ok, %{"task" => %{"lastRunStatus" => "succeeded"}}} =
             ScheduledTasks.run_now(%{"id" => "t1"})

    send(ScheduledTasks, {:run_timeout, self()})
    _ = :sys.get_state(ScheduledTasks)

    assert %{"lastRunStatus" => "succeeded", "runCount" => 1} = task()
  end

  test "a deleted webhook task leaves none of its request counts behind" do
    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _, _ -> {:ok, %{}} end)

    {:ok, _} =
      ScheduledTasks.upsert(%{
        "id" => "hook",
        "title" => "hook",
        "prompt" => "go",
        "enabled" => true,
        "schedule" => %{"type" => "webhook"},
        "projectId" => "p1"
      })

    token = webhook_token("hook")
    request = HalC2.ScheduledTasks.Webhook.request([], "", "{}")
    assert {:accepted, _} = ScheduledTasks.deliver("hook", token, request)
    await_idle("hook")

    counted = fn -> map_size(:sys.get_state(ScheduledTasks).webhook_hits) end
    assert counted.() == 1

    # A task made again gets a new timer, so counts left behind would only grow.
    {:ok, _} = ScheduledTasks.delete(%{"id" => "hook"})
    assert counted.() == 0
  end

  test "a webhook request turned away while its task runs can be sent again" do
    test = self()

    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _, _ ->
      send(test, {:fired, self()})

      receive do
        :release -> {:ok, %{}}
      end
    end)

    {:ok, _} =
      ScheduledTasks.upsert(%{
        "id" => "hook",
        "title" => "hook",
        "prompt" => "go",
        "enabled" => true,
        "schedule" => %{"type" => "webhook", "dedupe" => %{"replayKey" => "{{headers.x-id}}"}},
        "projectId" => "p1"
      })

    token = webhook_token("hook")
    request = &HalC2.ScheduledTasks.Webhook.request([{"x-id", &1}], "", "{}")

    assert {:accepted, _} = ScheduledTasks.deliver("hook", token, request.("before"))
    assert_receive {:fired, running}, @wait
    assert {:refused, 503, _} = ScheduledTasks.deliver("hook", token, request.("abc"))
    send(running, :release)
    await_idle("hook")

    assert {:accepted, _} = ScheduledTasks.deliver("hook", token, request.("abc"))
    assert_receive {:fired, running}, @wait
    send(running, :release)
    await_idle("hook")
    assert %{"runCount" => 2, "lastRunStatus" => "succeeded"} = task("hook")
  end

  # #2849: a turned-away request was logged without telling watchers, so an open
  # editor listed it only once the task next changed.
  test "a webhook request turned away tells watchers once it is logged, and only then" do
    test = self()

    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _, _ ->
      send(test, {:fired, self()})

      receive do
        :release -> {:ok, %{}}
      end
    end)

    token = webhook_task()
    request = HalC2.ScheduledTasks.Webhook.request([], "", "{}")
    assert {:accepted, _} = ScheduledTasks.deliver("hook", token, request)
    assert_receive {:fired, running}, @wait
    told()

    # A telling is sent before the reply, so it is in the mailbox by now.
    for n <- 1..10 do
      assert {:refused, 503, _} = ScheduledTasks.deliver("hook", token, request)
      assert told() == 1
      assert busy_logged() == n
    end

    # Ten turned away are logged a minute; the rest are neither logged nor told.
    assert {:refused, 503, _} = ScheduledTasks.deliver("hook", token, request)
    assert told() == 0
    assert busy_logged() == 10

    send(running, :release)
    await_idle("hook")
  end

  defp busy_logged do
    {:ok, %{"deliveries" => log}} = ScheduledTasks.webhook_deliveries(%{"id" => "hook"})
    Enum.count(log, &(&1["outcome"] == "busy"))
  end

  defp told(n \\ 0) do
    receive do
      {:hal_c2_scheduled_tasks, _, _} -> told(n + 1)
    after
      0 -> n
    end
  end

  # A client without webhook forms sent back the schedule it could show, a daily
  # 09:00, which silently made the task timed and dropped its URL and secret.
  test "a client save keeps a webhook task's trigger unless it says it replaces it" do
    signature = %{"header" => "X-Hub-Signature-256", "encoding" => "hex", "prefix" => "sha256="}
    filters = [%{"path" => "body.action", "op" => "equals", "value" => "opened"}]

    base = %{
      "id" => "hook",
      "title" => "hook",
      "prompt" => "go",
      "enabled" => true,
      "projectId" => "p1",
      "requireExisting" => true
    }

    {:ok, _} =
      ScheduledTasks.upsert(
        base
        |> Map.delete("requireExisting")
        |> Map.put("schedule", %{
          "type" => "webhook",
          "signature" => Map.put(signature, "secret", "s3cret"),
          "filters" => filters
        })
      )

    {:ok, %{"path" => path}} = ScheduledTasks.webhook_url(%{"id" => "hook"})
    daily = %{"type" => "fixed_time", "timeOfDay" => "09:00"}

    assert {:error, %{"message" => message}} =
             ScheduledTasks.upsert(%{base | "title" => "renamed"} |> Map.put("schedule", daily))

    assert message =~ "runs on a webhook"
    assert %{"title" => "hook", "schedule" => %{"type" => "webhook"}} = task("hook")

    # The schedule as read, and no schedule at all, keep the trigger and its secrets.
    read = task("hook")["schedule"]

    assert {:ok, _} =
             ScheduledTasks.upsert(Map.put(%{base | "title" => "renamed"}, "schedule", read))

    assert {:ok, _} = ScheduledTasks.upsert(%{base | "title" => "renamed", "prompt" => "triage"})

    assert %{
             "title" => "renamed",
             "prompt" => "triage",
             "schedule" => %{
               "type" => "webhook",
               "signature" => ^signature,
               "filters" => ^filters
             },
             "webhook" => %{"hasSecret" => true}
           } = task("hook")

    assert {:ok, %{"path" => ^path}} = ScheduledTasks.webhook_url(%{"id" => "hook"})

    # Saying so replaces it, and the URL goes with it.
    assert {:ok, _} =
             ScheduledTasks.upsert(
               base
               |> Map.put("schedule", daily)
               |> Map.put("replaceWebhook", true)
             )

    assert %{"schedule" => %{"type" => "fixed_time", "timeOfDay" => "09:00"}} = task("hook")
    assert {:error, _} = ScheduledTasks.webhook_url(%{"id" => "hook"})
  end

  # HAL-C2 #2872: a client knows only the address it connected to, so the MC the task
  # lives on says where senders reach it, and a client on any machine shows that URL.
  test "a webhook task's URL is at the address its MC advertises, once it has a valid one" do
    start_supervised!(HalC2.Settings)
    token = webhook_task()
    path = "/hooks/scheduled-tasks/hook/#{token}"
    assert {:ok, answer} = ScheduledTasks.webhook_url(%{"id" => "hook"})
    assert answer == %{"path" => path}

    advertise = fn base ->
      {settings, version} = HalC2.Settings.get()
      {:ok, _} = HalC2.Settings.put(Map.put(settings, "webhookBaseUrl", base), version)
      {:ok, answer} = ScheduledTasks.webhook_url(%{"id" => "hook"})
      answer["url"]
    end

    assert advertise.("https://hooks.example.com/hal/") == "https://hooks.example.com/hal" <> path
    assert advertise.(" http://10.0.0.5:3780 ") == "http://10.0.0.5:3780" <> path

    for wrong <- [
          "",
          "hooks.example.com",
          "ftp://hooks.example.com",
          "https://a:b@h.example",
          "https://h.example/?x=1",
          "https://h.example/#top",
          "https://",
          "https://h.example:abc",
          "https://h.example:0",
          "https://h.example:65536",
          "https://@h.example",
          "https://h.example/a\nb",
          "https://h.example/a\tb",
          "https://h.example\\evil",
          "http://[invalid",
          "https://h.example?",
          "https://h.example#"
        ] do
      assert advertise.(wrong) == nil, "#{inspect(wrong)} is not an address senders can use"
    end

    # A rotation answers the new URL at the same address.
    advertise.("https://hooks.example.com")
    {:ok, %{"path" => rotated, "url" => url}} = rotate(token)
    assert rotated != path and url == "https://hooks.example.com" <> rotated
  end

  defp webhook_token(id) do
    {:ok, %{"path" => path}} = ScheduledTasks.webhook_url(%{"id" => id})
    path |> String.split("/") |> List.last()
  end

  # Rotates the URL the client was shown, `token`'s.
  defp rotate(token),
    do:
      ScheduledTasks.rotate_webhook_token(%{
        "id" => "hook",
        "path" => "/hooks/scheduled-tasks/hook/#{token}"
      })

  defp webhook_task(schedule \\ %{}, extra \\ %{}) do
    {:ok, _} =
      ScheduledTasks.upsert(
        Map.merge(
          %{
            "id" => "hook",
            "title" => "hook",
            "prompt" => "go",
            "enabled" => true,
            "schedule" => Map.put(schedule, "type", "webhook"),
            "projectId" => "p1"
          },
          extra
        )
      )

    webhook_token("hook")
  end

  defp trigger_node(id) do
    HalC2.Flows.graph(HalC2.Streams.state(HalC2.Flows.stream_id(id))).nodes
    |> Map.values()
    |> Enum.find(&(&1["type"] == "trigger.schedule"))
  end

  defp record(id) do
    :sys.get_state(ScheduledTasks).tasks
    |> Map.values()
    |> Enum.find(&(&1["id"] == id or match?(%{"flow" => %{"flowId" => ^id}}, &1)))
  end

  # The flow editor's node writes go round the task's settings, which make and drop
  # its URL token and secret with its trigger.
  test "a flow edit does not turn a schedule into a webhook or back, nor keep a secret in it" do
    interval_task()
    node = trigger_node("t1")
    edit = &HalC2.Flows.update_node(%{"flowId" => "t1", "nodeId" => node["id"], "config" => &1})

    assert {:error, message} = edit.(%{"webhook" => %{"filters" => []}})
    assert message =~ "scheduled task's settings"

    assert {:error, _} =
             HalC2.Flows.add_node(%{
               "flowId" => "t1",
               "type" => "trigger.schedule",
               "position" => %{"x" => 0, "y" => 200},
               "config" => %{"webhook" => %{}}
             })

    webhook_task()
    node = trigger_node("hook")
    edit = &HalC2.Flows.update_node(%{"flowId" => "hook", "nodeId" => node["id"], "config" => &1})

    assert {:error, _} = edit.(%{"webhook" => nil, "everyMinutes" => 5})

    signature = %{"header" => "X-Sig", "encoding" => "hex", "secret" => "s3cret"}
    assert {:error, _} = edit.(%{"webhook" => %{"signature" => signature}})
    refute inspect(trigger_node("hook")) =~ "s3cret"

    # A webhook's own settings still edit there.
    filters = [%{"path" => "body.action", "op" => "exists"}]
    assert {:ok, _} = edit.(%{"webhook" => %{"filters" => filters}})
    assert %{"schedule" => %{"type" => "webhook"}} = task("hook")
  end

  test "a task that becomes a webhook again gets a new URL and none of its old secret" do
    signature = %{"header" => "X-Sig", "encoding" => "hex"}
    old = webhook_task(%{"signature" => Map.put(signature, "secret", "s3cret")})

    daily = %{"type" => "fixed_time", "timeOfDay" => "09:00"}

    {:ok, _} =
      ScheduledTasks.upsert(%{"id" => "hook", "schedule" => daily, "replaceWebhook" => true})

    assert {:error, %{"message" => message}} =
             ScheduledTasks.upsert(%{
               "id" => "hook",
               "schedule" => %{"type" => "webhook", "signature" => signature}
             })

    assert message =~ "needs its secret"

    assert webhook_task() != old
    assert ScheduledTasks.webhook("hook", old) == :not_found
    assert %{"webhook" => %{"hasSecret" => false}} = task("hook")
  end

  test "a webhook secret that cannot be removed fails the save that drops it, and a retry removes it" do
    token = webhook_task()
    secrets = Path.join(HalC2.Paths.data_dir(), "secrets")
    File.chmod!(secrets, 0o500)
    on_exit(fn -> File.chmod(secrets, 0o700) end)
    daily = %{"type" => "fixed_time", "timeOfDay" => "09:00"}
    save = %{"id" => "hook", "schedule" => daily, "replaceWebhook" => true}

    assert {:error, %{"message" => message}} = ScheduledTasks.upsert(save)
    assert message =~ "could not be removed"
    assert {:error, %{"message" => message}} = ScheduledTasks.delete(%{"id" => "hook"})
    assert message =~ "could not be removed"

    File.chmod!(secrets, 0o700)
    assert {:ok, _} = ScheduledTasks.delete(%{"id" => "hook"})
    assert HalC2.Secrets.get("scheduled-task-webhook-hook") == nil
    assert ScheduledTasks.webhook("hook", token) == :not_found
  end

  test "a request on a URL replaced since it was looked up is not let in" do
    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _, _ -> {:ok, %{}} end)
    token = webhook_task()
    assert {:ok, _} = ScheduledTasks.webhook("hook", token)
    {:ok, _} = rotate(token)

    request = HalC2.ScheduledTasks.Webhook.request([], "", "{}")
    assert ScheduledTasks.deliver("hook", token, request) == :not_found
    assert task("hook")["runCount"] in [nil, 0]
  end

  # A client showing the URL re-reads it when told; the view it is told never carries it.
  test "a new URL tells watchers, with nothing of the URL" do
    token = webhook_task()
    told()
    {:ok, %{"path" => path}} = rotate(token)

    # The telling is cast after the rotation; a call after it finds it sent.
    {:ok, _} = ScheduledTasks.list()
    assert_received {:hal_c2_scheduled_tasks, _, tasks}
    new_token = path |> String.split("/") |> List.last()
    told = inspect(tasks)
    refute told =~ token
    refute told =~ new_token
  end

  # The old URL is gone once the token is written: the answer carries the new one even
  # when the scheduler is not there to tell watchers.
  test "a new URL is answered while the scheduler is down" do
    token = webhook_task()
    :ok = stop_supervised(ScheduledTasks)

    assert {:ok, %{"path" => path}} = rotate(token)
    new_token = path |> String.split("/") |> List.last()
    refute new_token == token
    assert webhook_token("hook") == new_token
  end

  # A confirmation asked against one URL never replaces another: a rotation since, or
  # a task made again under the id.
  test "a rotation of a URL the task no longer has is refused and changes nothing" do
    token = webhook_task()
    {:ok, _} = rotate(token)
    current = webhook_token("hook")

    assert {:error, %{"message" => message}} = rotate(token)
    assert message =~ "changed since it was shown"
    assert {:error, _} = ScheduledTasks.rotate_webhook_token(%{"id" => "hook"})
    assert webhook_token("hook") == current

    {:ok, _} = ScheduledTasks.delete(%{"id" => "hook"})
    webhook_task()
    assert {:error, _} = rotate(current)
  end

  test "a new URL keeps the task's signing secret" do
    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _, _ -> {:ok, %{}} end)

    webhook_task(%{
      "signature" => %{"header" => "X-Sig", "encoding" => "hex", "secret" => "s3cret"}
    })

    {:ok, %{"path" => path}} = rotate(webhook_token("hook"))
    token = path |> String.split("/") |> List.last()
    mac = :crypto.mac(:hmac, :sha256, "s3cret", "{}") |> Base.encode16(case: :lower)
    request = HalC2.ScheduledTasks.Webhook.request([{"x-sig", mac}], "", "{}")

    assert {:accepted, _} = ScheduledTasks.deliver("hook", token, request)
  end

  test "a webhook task does not run on its own on an MC that runs nothing on its own" do
    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _, _ -> flunk("ran") end)
    Application.put_env(:hal_c2, :auto_actions, false)
    on_exit(fn -> Application.delete_env(:hal_c2, :auto_actions) end)
    token = webhook_task()

    request = HalC2.ScheduledTasks.Webhook.request([], "", "{}")
    assert {:ignored, "paused", _} = ScheduledTasks.deliver("hook", token, request)
  end

  # Forgetting a key early would let its request run twice.
  test "a full duplicate key store turns new keys away instead of forgetting one" do
    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _, _ -> {:ok, %{}} end)
    token = webhook_task(%{"dedupe" => %{"replayKey" => "{{headers.x-id}}"}})
    request = &HalC2.ScheduledTasks.Webhook.request([{"x-id", &1}], "", "{}")
    assert {:accepted, _} = ScheduledTasks.deliver("hook", token, request.("first"))
    await_idle("hook")

    id = record("hook")["id"]
    ms = DateTime.to_unix(:persistent_term.get(@clock), :millisecond)

    :sys.replace_state(ScheduledTasks, fn state ->
      update_in(state.tasks[id]["webhookKeys"], fn keys ->
        Map.merge(keys, Map.new(1..1_999, &{"k#{&1}", ms - 1_000}))
      end)
    end)

    assert {:refused, 429, message} = ScheduledTasks.deliver("hook", token, request.("new"))
    assert message =~ "duplicate request keys"
    assert {:ignored, "duplicate", _} = ScheduledTasks.deliver("hook", token, request.("first"))
    assert map_size(record("hook")["webhookKeys"]) == 2_000

    # Kept a week, then let go of, which makes room.
    :persistent_term.put(@clock, DateTime.add(:persistent_term.get(@clock), 7, :day))
    assert {:accepted, _} = ScheduledTasks.deliver("hook", token, request.("new"))
  end

  test "a webhook prompt over its size fails its run and delivery instead of being sent" do
    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _, _ -> flunk("sent") end)
    token = webhook_task(%{}, %{"prompt" => String.duplicate("{{body}}", 64)})
    body = JSON.encode!(%{"text" => String.duplicate("x", 100_000)})
    request = HalC2.ScheduledTasks.Webhook.request([], "", body)

    assert {:accepted, delivery} = ScheduledTasks.deliver("hook", token, request)
    await_idle("hook")

    assert %{"lastRunStatus" => "failed"} = task("hook")

    assert [%{"id" => ^delivery, "status" => "failed", "error" => error}] =
             record("hook")["webhookDeliveries"]

    assert error =~ "over 2.0 MiB"
  end

  test "a delivery whose run the MC stopped during is failed when it starts again" do
    stop_supervised!(HalC2.Flows.Supervisor)
    stop_supervised!(ScheduledTasks)
    path = Path.join(HalC2.Paths.data_dir(), "scheduled-tasks.json")
    running = %{"id" => "d1", "status" => "running", "error" => nil}
    done = %{"id" => "d0", "status" => "succeeded", "error" => nil}

    File.write!(
      path,
      JSON.encode!([
        %{
          "id" => "r1",
          "enabled" => true,
          "lastRunStatus" => "running",
          "runCount" => 1,
          "schedule" => %{"type" => "webhook"},
          "webhookDeliveries" => [running, done]
        }
      ])
    )

    start_supervised!(ScheduledTasks)

    assert [
             %{
               "id" => "d1",
               "status" => "failed",
               "error" => "The server stopped during this run."
             },
             ^done
           ] = :sys.get_state(ScheduledTasks).tasks["r1"]["webhookDeliveries"]
  end

  test "a Space page does not update on a webhook" do
    assert {:error, %{"message" => message}} =
             ScheduledTasks.put_page_task(%{
               "id" => "page-task",
               "prompt" => "refresh",
               "schedule" => %{"type" => "webhook"},
               "page" => %{"spaceId" => "s", "pageId" => "p"}
             })

    assert message =~ "not a webhook"
    refute Map.has_key?(:sys.get_state(ScheduledTasks).tasks, "page-task")
  end

  defmodule HookPlug do
    @moduledoc false
    def init(opts), do: opts

    def call(%{path_info: ["hooks", "scheduled-tasks", id, token]} = conn, _opts),
      do: HalC2.ScheduledTasks.WebhookEndpoint.call(conn, id, token)
  end

  # Bandit's own reader, as the MC serves the URL: a chunked body names no length.
  test "a webhook body is held to 1 MiB of bytes, whatever its chunks say" do
    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _, _ -> {:ok, %{}} end)
    token = webhook_task()

    server =
      start_supervised!({Bandit, plug: HookPlug, ip: :loopback, port: 0, startup_log: false})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    path = "/hooks/scheduled-tasks/hook/#{token}"

    assert post_chunked(port, path, [String.duplicate("x", 1_048_577)]) == 413
    assert post_chunked(port, path, List.duplicate(String.duplicate("x", 65_536), 17)) == 413
    assert post_chunked(port, path, [String.duplicate("x", 1_048_576)]) == 202
    await_idle("hook")
    assert post_chunked(port, path, List.duplicate(String.duplicate("x", 65_536), 16)) == 202
  end

  defp post_chunked(port, path, chunks) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port)
    {:ok, conn, ref} = Mint.HTTP.request(conn, "POST", path, [], :stream)

    conn =
      Enum.reduce(chunks, conn, fn chunk, conn ->
        case Mint.HTTP.stream_request_body(conn, ref, chunk) do
          {:ok, conn} -> conn
          # The MC may answer and close before the whole body is sent.
          {:error, conn, _reason} -> conn
        end
      end)

    conn =
      case Mint.HTTP.stream_request_body(conn, ref, :eof) do
        {:ok, conn} -> conn
        {:error, conn, _reason} -> conn
      end

    status = http_status(conn, ref)
    Mint.HTTP.close(conn)
    status
  end

  defp http_status(conn, ref) do
    socket = Mint.HTTP.get_socket(conn)

    receive do
      message
      when is_tuple(message) and tuple_size(message) >= 2 and elem(message, 1) == socket ->
        {:ok, conn, parts} = Mint.HTTP.stream(conn, message)

        case Enum.find_value(parts, fn
               {:status, ^ref, status} -> status
               _ -> nil
             end) do
          nil -> http_status(conn, ref)
          status -> status
        end
    after
      @wait -> flunk("the webhook URL did not answer")
    end
  end

  test "a record whose fields are not the shapes they should be is set aside, not a crash" do
    good = %{"id" => "good", "enabled" => false, "schedule" => %{"type" => "interval"}}

    bad =
      [
        %{"id" => "b1", "flow" => "x"},
        %{"id" => "b2", "flow" => [1]},
        %{"id" => "b3", "flow" => 7},
        %{"id" => "b4", "flow" => true},
        %{"id" => "b5", "page" => "x"},
        %{"id" => "b6", "schedule" => "x"},
        %{"id" => "b7", "webhookKeys" => [1]}
      ]
      |> Enum.map(&Map.merge(good, &1))

    :ok = stop_supervised(ScheduledTasks)
    path = Path.join(HalC2.Paths.data_dir(), "scheduled-tasks.json")
    File.write!(path, JSON.encode!([good | bad] ++ ["not a map"]))

    pid = start_supervised!(ScheduledTasks)
    assert Process.alive?(pid)

    saved = path |> File.read!() |> JSON.decode!()
    assert Enum.sort_by(saved, & &1["id"]) == Enum.sort_by([good | bad], & &1["id"])
  end
end
