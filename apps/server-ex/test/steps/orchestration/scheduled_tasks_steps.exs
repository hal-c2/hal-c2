defmodule HalC2.Steps.Orchestration.ScheduledTasks do
  @moduledoc """
  Steps for `features/mc/orchestration/scheduled-tasks.feature`.

  Clients act over the socket (`scheduledTasks.*`), agents through the MCP tools.
  The scheduler's clock is pinned (`:scheduled_tasks_clock`) so times of day are
  exact; "becomes due" moves it past the task's next run and wakes the scheduler.
  Times of day are local times on `context.day` (a Monday unless a step says).
  A task is saved the first time a step names it; "missing" names one that is not.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.ScheduledTasks
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @hour 3_600_000
  @monday ~D[2026-07-06]
  @model %{"instanceId" => "codex", "model" => "gpt-5.4"}
  @days ~w(Monday Tuesday Wednesday Thursday Friday Saturday Sunday)

  # --- background ----------------------------------------------------------------------

  step "the local time zone of the MC is used for times of day", context do
    Mc.ensure(HalC2.ScheduledTasks)
    Mc.ensure(HalC2.Flows.Supervisor)
    Mc.ensure(HalC2.WorktreeSetup)
    at = DateTime.utc_now()
    noon = ScheduledTasks.next_run(%{"type" => "fixed_time", "timeOfDay" => "12:00"}, at)
    assert %NaiveDateTime{hour: 12, minute: 0} = local(noon)
    context |> World.providers() |> Map.merge(%{tasks: %{}, day: @monday})
  end

  # --- saving ----------------------------------------------------------------------------

  step "a client saves a new task {string} every {int} hour(s) in {string}",
       %{args: [title, hours, project]} = context do
    context = pin(context, now(context))

    input =
      input(context, title, %{"schedule" => every(hours), "projectId" => id(context, project)})

    save(context, title, input)
  end

  step "the task is enabled, has never run, has run 0 times and is due in 1 hour", context do
    assert {:ok, %{"task" => task}} = context.reply
    assert %{"enabled" => true, "lastRunStatus" => "never", "lastRunAt" => nil} = task
    assert task["runCount"] == 0
    assert task["nextRunAt"] == iso(DateTime.add(context.now, @hour, :millisecond))
    context
  end

  step "it was created by the user from the web", context do
    assert {:ok, %{"task" => %{"createdBy" => "user", "creationSource" => "web"}}} =
             context.reply

    context
  end

  step ~r/^a client saves a task with schedule (?<schedule>.+)$/,
       %{args: [schedule]} = context do
    schedule =
      case schedule do
        "every 30 seconds" -> %{"type" => "interval", "everyMs" => 30_000}
        ~s(every "ten" milliseconds) -> %{"type" => "interval", "everyMs" => "ten"}
        "at time of day " <> time -> %{"type" => "fixed_time", "timeOfDay" => unquoted(time)}
        "of an unknown type" -> %{"type" => "cron", "expression" => "0 9 * * *"}
      end

    save(context, "invalid", input(context, "invalid", %{"schedule" => schedule}))
  end

  step "it is {word} local time on a {word}", %{args: [time, weekday]} = context do
    day = Date.add(@monday, Enum.find_index(@days, &(&1 == weekday)))
    context = Map.put(context, :day, day)
    pin(context, at(context, time))
  end

  step ~r/^a client saves a task at "(?<time>[^"]+)" on (?<days>every day|Mondays only)$/,
       %{args: [time, days]} = context do
    schedule = %{"type" => "fixed_time", "timeOfDay" => time}
    schedule = if days == "Mondays only", do: Map.put(schedule, "weekdays", [1]), else: schedule
    save(context, "fixed", input(context, "fixed", %{"schedule" => schedule}))
  end

  step ~r/^the task is next due (?<when>(?:next )?[A-Za-z]+) at (?<time>\d\d:\d\d)$/,
       %{args: [on, time]} = context do
    assert {:ok, %{"task" => task}} = context.reply
    weekday = Enum.find_index(@days, &(&1 == String.replace_prefix(on, "next ", ""))) + 1

    offset =
      Enum.find(0..7, fn offset ->
        date = Date.add(context.day, offset)
        Date.day_of_week(date) == weekday and (offset > 0 or not String.starts_with?(on, "next"))
      end)

    day = Date.add(context.day, offset)
    assert local(task["nextRunAt"]) == NaiveDateTime.new!(day, time(time))
    context
  end

  # --- listing and editing ------------------------------------------------------------------

  step "tasks {string} then {string} were created", %{args: [first, second]} = context do
    context |> task(first) |> task(second)
  end

  step "a client lists the tasks", context do
    {reply, context} = World.call(context, "scheduledTasks.list")
    Map.put(context, :reply, reply)
  end

  step "it receives {string} then {string}", %{args: [first, second]} = context do
    assert {:ok, %{"tasks" => tasks}} = context.reply
    assert Enum.map(tasks, & &1["title"]) == [first, second]
    context
  end

  step "a client opened task {string} for editing and it was then deleted",
       %{args: [name]} = context do
    context = task(context, name)
    form = current(context, name)
    {{:ok, _}, context} = World.call(context, "scheduledTasks.delete", %{"id" => form["id"]})
    Map.put(context, :form, form)
  end

  step "the client saves its edit as an edit of an existing task", context do
    edit =
      context.form
      |> Map.take(~w(id title prompt enabled schedule projectId threadId workspaceStrategy
        modelSelection runtimeMode interactionMode))
      |> Map.merge(%{"title" => "Edited", "requireExisting" => true})

    {reply, context} = World.call(context, "scheduledTasks.upsert", edit)
    Map.put(context, :reply, reply)
  end

  step "no task is recreated", context do
    assert tasks() == []
    context
  end

  step "task {string} is due at {word}", %{args: [name, time]} = context do
    if World.given?(context) do
      # Saved an hour before, running every hour.
      due = at(context, time)
      context |> pin(DateTime.add(due, -@hour, :millisecond)) |> task(name)
    else
      assert local(current(context, name)["nextRunAt"]) == local_at(context, time)
      context
    end
  end

  step "task {string} runs every hour and is due at {word}", %{args: [name, time]} = context do
    due = at(context, time)
    context |> pin(DateTime.add(due, -@hour, :millisecond)) |> task(name)
  end

  step "a client renames task {string} without changing its schedule",
       %{args: [name]} = context do
    context
    |> advance(30 * 60_000)
    |> edit(name, %{"title" => "Renamed"})
  end

  # The save's own answer: a pending run it kept may fire right after.
  step "task {string} is still due at {word}", %{args: [name, time]} = context do
    assert {:ok, %{"task" => %{"id" => id} = task}} = context.reply
    assert id == context.tasks[name]
    assert local(task["nextRunAt"]) == local_at(context, time)
    context
  end

  step "a client changes it to every {int} hours at {word}", %{args: [hours, time]} = context do
    [name] = Map.keys(context.tasks)

    context
    |> pin(at(context, time))
    |> edit(name, %{"schedule" => every(hours)})
  end

  step "task {string} at {string} is due at {word}", %{args: [name, time, due]} = context do
    schedule = %{"type" => "fixed_time", "timeOfDay" => time}

    context =
      context
      |> pin(DateTime.add(at(context, due), -60_000, :millisecond))
      |> task(name, %{"schedule" => schedule})

    assert local(current(context, name)["nextRunAt"]) == local_at(context, due)
    context
  end

  # A minute after the pending run was due, so aiming afresh would pick tomorrow.
  step "a client saves it with time {string}", %{args: [time]} = context do
    [name] = Map.keys(context.tasks)
    task = current(context, name)

    context
    |> advance(2 * 60_000)
    |> edit(name, %{"schedule" => Map.put(task["schedule"], "timeOfDay", time)})
  end

  # --- enabling and deleting -------------------------------------------------------------------

  step("a client disables task {string}", %{args: [name]} = context,
    do: set_enabled(context, name, false)
  )

  step("a client enables task {string}", %{args: [name]} = context,
    do: set_enabled(context, name, true)
  )

  step "task {string} has no next run", %{args: [name]} = context do
    assert {:ok, %{"task" => %{"enabled" => false}}} = context.reply
    assert current(context, name)["nextRunAt"] == nil
    context
  end

  step "task {string} has a next run", %{args: [name]} = context do
    assert {:ok, %{"task" => %{"enabled" => true}}} = context.reply
    assert is_binary(current(context, name)["nextRunAt"])
    context
  end

  step "a client deletes task {string}", %{args: [name]} = context do
    context = task(context, name)

    {reply, context} =
      World.call(context, "scheduledTasks.delete", %{"id" => task_id(context, name)})

    Map.put(context, :reply, reply)
  end

  step "task {string} is no longer listed", %{args: [name]} = context do
    assert {:ok, %{"id" => id}} = context.reply
    assert id == context.tasks[name]
    refute Enum.any?(tasks(), &(&1["id"] == id))
    context
  end

  step("a client runs now task {string}", %{args: [name]} = context, do: run_now(context, name))

  # --- runs --------------------------------------------------------------------------------------

  # The thread has a turn running, so the queueing behind it shows.
  step "task {string} is bound to thread {string}", %{args: [name, thread]} = context do
    context = World.running_turn(context, thread)
    task(context, name, %{"threadId" => World.thread_id(context, thread)})
  end

  step("task {string} becomes due", %{args: [name]} = context, do: run_due(context, name))

  step "its prompt is sent to {string} to start after any active turn",
       %{args: [thread]} = context do
    [name] = Map.keys(context.tasks)
    prompt = current(context, name)["prompt"]
    runs = World.entities(context, thread, "run")
    message = Enum.find(World.entities(context, thread, "message"), &(&1["text"] == prompt))
    assert message, "no message #{inspect(prompt)} in #{thread}"
    assert %{"status" => "queued"} = Enum.find(runs, &(&1["id"] == message["runId"]))
    assert Enum.any?(runs, &(&1["status"] == "running"))
    Map.put(context, :message, message)
  end

  step "the message records that it came from task {string}", %{args: [name]} = context do
    assert context.message["scheduledTaskId"] == context.tasks[name]
    context
  end

  step "task {string} was created bound to thread {string} while {string} used {string}",
       %{args: [name, thread, thread, provider]} = context do
    model = selection(provider)
    context = World.named_thread(context, thread, "demo", %{"modelSelection" => model})

    context
    |> task(name, %{"threadId" => World.thread_id(context, thread), "modelSelection" => model})
    |> Map.put(:thread, thread)
  end

  step "the user has since switched {string} to {string}",
       %{args: [thread, provider]} = context do
    model = selection(provider)

    context =
      World.command(context, %{
        "type" => "provider.switch",
        "threadId" => World.thread_id(context, thread),
        "modelSelection" => model
      })

    assert {:ok, _} = context.reply, "provider.switch failed: #{inspect(context.reply)}"
    assert World.thread(context, thread)["modelSelection"] == model
    context
  end

  step "its prompt runs on {string} with the model {string} uses now",
       %{args: [provider, thread]} = context do
    [name] = Map.keys(context.tasks)
    id = task_id(context, name)

    message =
      Enum.find(World.entities(context, thread, "message"), &(&1["scheduledTaskId"] == id))

    assert message, "no scheduled message for task #{name} in #{thread}"
    run_id = message["runId"]

    World.await_state(context, thread, &(&1.entities["run"][run_id]["status"] == "completed"))

    run = World.state(context, thread).entities["run"][run_id]
    expected = selection(provider)
    assert run["providerInstanceId"] == provider
    assert run["modelSelection"] == expected
    assert World.thread(context, thread)["modelSelection"] == expected
    context
  end

  step "{string} is not switched back to {string}", %{args: [thread, provider]} = context do
    current = World.thread(context, thread)
    refute current["providerInstanceId"] == provider
    refute get_in(current, ["modelSelection", "instanceId"]) == provider
    context
  end

  step "a thread-bound scheduled task has no explicit model override and queues a delivery while the thread is busy",
       context do
    thread = "t1"
    context = World.running_turn(context, thread)

    context =
      context
      |> task("queued-follow", %{
        "threadId" => World.thread_id(context, thread),
        "modelSelection" => selection("codex")
      })
      |> run_due("queued-follow")

    [queued] = queued_copies(context, thread, "queued-follow")
    assert queued["status"] == "queued"
    assert queued["providerInstanceId"] == "codex"
    assert queued["selectionPicked"] == false

    context
    |> Map.put(:thread, thread)
    |> Map.put(:queued_run, queued["id"])
  end

  step "the user switches the thread's model before the queued delivery starts", context do
    thread = context.thread
    model = selection("claudeAgent")

    context =
      World.command(context, %{
        "type" => "provider.switch",
        "threadId" => World.thread_id(context, thread),
        "modelSelection" => model
      })

    assert {:ok, _} = context.reply, "provider.switch failed: #{inspect(context.reply)}"

    queued = World.state(context, thread).entities["run"][context.queued_run]
    assert queued["status"] == "queued"
    assert queued["providerInstanceId"] == "claudeAgent"
    assert queued["modelSelection"] == model

    context
    |> World.complete_codex_turn(thread)
    |> Map.put(:expected_selection, model)
  end

  step "the scheduled delivery runs on the thread's current provider and model", context do
    thread = context.thread
    run_id = context.queued_run
    expected = context.expected_selection

    World.await_state(context, thread, &(&1.entities["run"][run_id]["status"] == "completed"))

    run = World.state(context, thread).entities["run"][run_id]
    assert run["providerInstanceId"] == expected["instanceId"]
    assert run["modelSelection"] == expected
    assert World.thread(context, thread)["providerInstanceId"] == expected["instanceId"]
    assert World.thread(context, thread)["modelSelection"] == expected
    context
  end

  step "task {string} is not bound to a thread and uses a new worktree",
       %{args: [name]} = context do
    task(context, name, %{
      "threadId" => nil,
      "workspaceStrategy" => %{"type" => "worktree", "baseRef" => "main"},
      "runtimeMode" => "approval-required",
      "interactionMode" => "plan"
    })
  end

  step "a new thread titled like the task is launched in {string} with the task's model and modes",
       %{args: [project]} = context do
    [name] = Map.keys(context.tasks)
    task = current(context, name)
    {context, thread} = launched(context, task)
    assert thread["projectId"] == id(context, project)
    assert thread["modelSelection"] == task["modelSelection"]
    assert thread["runtimeMode"] == task["runtimeMode"]
    assert thread["interactionMode"] == task["interactionMode"]
    Map.put(context, :launched, thread["id"])
  end

  step "its first message is the task's prompt, recorded as coming from task {string}",
       %{args: [name]} = context do
    [first | _] =
      context
      |> World.entities(context.launched, "message")
      |> Enum.sort_by(& &1["createdAt"])

    assert %{"role" => "user", "text" => text, "scheduledTaskId" => id} = first
    assert text == current(context, name)["prompt"]
    assert id == context.tasks[name]
    context
  end

  step "task {string} runs and the prompt is delivered", %{args: [name]} = context do
    context = run_due(context, name)
    {context, thread} = launched(context, current(context, name))

    assert Enum.any?(
             World.entities(context, thread["id"], "message"),
             &(&1["scheduledTaskId"] == context.tasks[name])
           )

    context
  end

  step "task {string} last ran successfully, its run count grows by 1 and its next run is aimed",
       %{args: [name]} = context do
    task = current(context, name)
    assert %{"lastRunStatus" => "succeeded", "lastRunError" => nil} = task
    assert task["runCount"] == context.run_count + 1
    assert task["lastRunAt"] == iso(context.now)
    assert task["nextRunAt"] == iso(DateTime.add(context.now, @hour, :millisecond))
    context
  end

  step "task {string} is bound to a thread that no longer exists", %{args: [name]} = context do
    task(context, name, %{"threadId" => "thread-gone"})
  end

  # A task the MC already found due is awaited; otherwise it is made due first.
  step("task {string} runs", %{args: [name]} = context, do: run_due(context, name))

  step "task {string} last failed with the reason and its run count grows by 1",
       %{args: [name]} = context do
    task = current(context, name)
    assert task["lastRunStatus"] == "failed"
    assert is_binary(task["lastRunError"]) and task["lastRunError"] != ""
    assert task["runCount"] == context.run_count + 1
    context
  end

  step("a client runs task {string} now", %{args: [name]} = context, do: run_now(context, name))

  step "the answer is task {string} after the run, with its outcome",
       %{args: [name]} = context do
    assert {:ok, %{"task" => task}} = context.reply
    assert task["id"] == context.tasks[name]
    assert %{"lastRunStatus" => "succeeded", "runCount" => 1} = task
    assert task["lastRunAt"] == iso(context.now)
    assert task == current(context, name)
    context
  end

  # A daily task saved an hour after its time of day, so its pending run is tomorrow's.
  step "task {string} is due at {word} tomorrow", %{args: [name, time]} = context do
    context =
      context
      |> pin(DateTime.add(at(context, time), @hour, :millisecond))
      |> task(name, %{"schedule" => %{"type" => "fixed_time", "timeOfDay" => time}})

    assert local(current(context, name)["nextRunAt"]) == tomorrow_at(context, time)
    context
  end

  step "one run starts immediately", context do
    [name] = Map.keys(context.tasks)
    assert {:ok, %{"task" => task}} = context.reply
    assert %{"lastRunStatus" => "succeeded", "runCount" => 1} = task
    assert task["lastRunAt"] == iso(context.now)
    # Its prompt went out now, as the first message of a new thread.
    {context, thread} = launched(context, task)

    World.await_state(context, thread["id"], fn state ->
      Enum.any?(
        HalC2.StreamState.list(state, "message"),
        &(&1["scheduledTaskId"] == context.tasks[name] and &1["text"] == task["prompt"])
      )
    end)

    context
  end

  step "task {string} is still due at {word} tomorrow", %{args: [name, time]} = context do
    assert {:ok, %{"task" => answered}} = context.reply
    task = current(context, name)
    assert local(task["nextRunAt"]) == tomorrow_at(context, time)
    assert answered["nextRunAt"] == task["nextRunAt"]
    # The scheduler did not take the manual run for the scheduled one.
    assert task["runCount"] == 1
    context
  end

  step("task {string} is running", %{args: [name]} = context, do: running(context, name))

  step "task {string} is running and becomes due again", %{args: [name]} = context do
    context = running(context, name)
    due = current(context, name)["nextRunAt"]
    {:ok, due, _} = DateTime.from_iso8601(due)
    context = pin(context, DateTime.add(due, @hour, :millisecond))
    tick()
    context
  end

  # Killed as it starts, its thread held (`running/2`) so it sent nothing yet.
  step "a run of task {string} was interrupted just as it began", %{args: [name]} = context do
    context = context |> running(name) |> interrupt(name)
    Map.put(context, :run_count, current(context, name)["runCount"])
  end

  # A webhook task interrupted the same way takes the next request.
  step "its due runs and waiting webhook runs are not skipped", context do
    name = only_task(context)
    context = run_due(context, name)
    assert %{"lastRunStatus" => "succeeded"} = current(context, name)

    context = bound(context, "hook", %{"schedule" => %{"type" => "webhook"}})
    stream = suspend(context, "hook")
    {:ok, %{"path" => path}} = ScheduledTasks.webhook_url(%{"id" => task_id(context, "hook")})
    assert {202, _, _} = Mc.request(context.mc, :post, path, json: %{"n" => 1})
    await_task(context, "hook", &(&1["lastRunStatus"] == "running"))
    context = context |> Map.put(:suspended, stream) |> interrupt("hook")

    assert {202, _, %{"outcome" => "accepted"}} =
             Mc.request(context.mc, :post, path, json: %{"n" => 2})

    hook =
      await_task(context, "hook", &(&1["runCount"] == 2 and &1["lastRunStatus"] != "running"))

    assert hook["lastRunStatus"] == "succeeded"
    context
  end

  step "no second run starts", context do
    [name] = Map.keys(context.tasks)
    assert map_size(:sys.get_state(ScheduledTasks).runs) == 1
    :sys.resume(context.suspended)
    task = await_task(context, name, &(&1["lastRunStatus"] != "running"))
    assert task["runCount"] == 1
    assert :sys.get_state(ScheduledTasks).runs == %{}
    context
  end

  step "a client ran task {string} now and deleted it during the run",
       %{args: [name]} = context do
    context = bound(context, name)
    stream = suspend(context, name)
    request = System.unique_integer([:positive])

    client =
      Mc.rpc(
        World.client(context),
        context.mc.environment,
        request,
        "scheduledTasks.runNow",
        %{"id" => task_id(context, name)}
      )

    context = World.put_client(context, client)
    await_task(context, name, &(&1["lastRunStatus"] == "running"))

    {result, context} =
      World.call(context, "scheduledTasks.delete", %{"id" => task_id(context, name)}, "other")

    assert {:ok, _} = result
    Map.merge(context, %{suspended: stream, request: request})
  end

  step "the run ends", context do
    :sys.resume(context.suspended)
    # The deleted task's run is over however far its prompt got: deleting it
    # cancelled its flow run, and a prompt already on its way into the held
    # stream is ended there by the run's cleanup, not left running. The
    # waiting client being told (the next step's frame) is the receipt.
    context
  end

  # With a suspended scheduler request in flight the telling is its reply
  # frame; a command already answered (the orchestration commands scenarios)
  # told the client in that answer.
  step "the client is told {string}", %{args: [message]} = context do
    if context[:request] do
      {frame, client} = Mc.await(World.client(context), Mc.reply?(context.request), 5_000)
      assert %{"t" => "rpc.error", "error" => ^message} = frame
      assert :sys.get_state(ScheduledTasks).runs == %{}
      assert tasks() == []
      World.put_client(context, client)
    else
      assert {:error, ^message, _} = context.reply
      context
    end
  end

  # --- a busy thread ------------------------------------------------------------------------

  # The thread's turn keeps running, so every prompt sent into it queues behind it.
  step "a recurring scheduled task is bound to an existing thread whose active run stays busy across three due intervals",
       context do
    context = World.running_turn(context, "busy")
    task(context, "recurring", %{"threadId" => World.thread_id(context, "busy")})
  end

  # Each interval moves the clock past the task's next run and wakes the scheduler;
  # the run over, its next run aimed on, is the receipt.
  step "those due intervals elapse", context do
    {:ok, _} = ScheduledTasks.subscribe(self())

    Enum.reduce(1..3, Map.put(context, :next_runs, []), fn _, context ->
      due = current(context, "recurring")["nextRunAt"]
      {:ok, at, _} = DateTime.from_iso8601(due)
      context = pin(context, DateTime.add(at, 1_000, :millisecond))
      tick()

      task =
        await_task(
          context,
          "recurring",
          &(&1["nextRunAt"] != due and &1["lastRunStatus"] != "running")
        )

      Map.update!(context, :next_runs, &(&1 ++ [task["nextRunAt"]]))
    end)
  end

  step "at most one occurrence of that task sits queued in the thread while its next scheduled run time keeps advancing",
       context do
    assert [_] = queued_copies(context, "busy", "recurring")
    task = current(context, "recurring")
    assert %{"runCount" => 1, "lastRunStatus" => "succeeded", "enabled" => true} = task
    assert context.next_runs == Enum.sort(context.next_runs)
    assert context.next_runs == Enum.uniq(context.next_runs)
    assert DateTime.compare(at!(task["nextRunAt"]), context.now) == :gt

    # The two runs that sent nothing are logged as skipped.
    assert [busy, busy, {"accepted", "scheduled", "succeeded"}] = log(context, "recurring")
    assert busy == {"busy", nil, nil}
    context
  end

  step "the task is run by hand", context do
    context = run_now(context, "recurring")
    assert {:ok, _} = context.reply
    context
  end

  step "the task's log lists, newest first, the run by hand, the two skipped runs as busy and the run on its schedule",
       context do
    assert log(context, "recurring") == [
             {"accepted", "manual", "succeeded"},
             {"busy", nil, nil},
             {"busy", nil, nil},
             {"accepted", "scheduled", "succeeded"}
           ]

    context
  end

  step ~r/^manual "Run now" triggers, webhooks and fresh-thread scheduled tasks are unaffected$/,
       context do
    # Run now asks for this run: a second copy queues.
    context = run_now(context, "recurring")
    assert {:ok, _} = context.reply
    assert [_, _] = queued_copies(context, "busy", "recurring")

    # A request to a webhook task's URL asks for its run too, each time.
    context =
      task(context, "hook", %{
        "schedule" => %{"type" => "webhook"},
        "threadId" => World.thread_id(context, "busy")
      })

    {:ok, %{"path" => path}} = ScheduledTasks.webhook_url(%{"id" => task_id(context, "hook")})

    for count <- 1..2 do
      assert {202, _, %{"outcome" => "accepted"}} =
               Mc.request(context.mc, :post, path, json: %{"n" => count})

      await_task(context, "hook", &(&1["runCount"] == count and &1["lastRunStatus"] != "running"))
    end

    assert [_, _] = queued_copies(context, "busy", "hook")

    # A task that starts a thread each run has no queue to wait on.
    context = task(context, "fresh", %{"threadId" => nil})
    context = context |> run_due("fresh") |> run_due("fresh")
    assert %{"runCount" => 2, "lastRunStatus" => "succeeded"} = current(context, "fresh")
    context
  end

  # --- the scheduler ---------------------------------------------------------------------------

  step "task {string} was due at {word} and the MC was asleep until {word}",
       %{args: [name, due, woke]} = context do
    schedule = %{"type" => "fixed_time", "timeOfDay" => due}

    context
    |> pin(DateTime.add(at(context, due), -@hour, :millisecond))
    |> task(name, %{"schedule" => schedule})
    |> pin(at(context, woke))
  end

  step "task {string} runs every hour and was due while the MC was asleep",
       %{args: [name]} = context do
    context = context |> pin(at(context, "08:00")) |> task(name)
    context |> pin(at(context, "12:00")) |> Map.put(:run_count, 0)
  end

  step "the MC checks its schedule", context do
    {:ok, _} = ScheduledTasks.subscribe(self())
    tick()
    # The check is done once the scheduler has handled the wake-up.
    :sys.get_state(ScheduledTasks)
    context
  end

  step "task {string} does not run and is next due at its following slot",
       %{args: [name]} = context do
    task = current(context, name)
    # Not run; the skipped slot shows as its last run (upstream #34815).
    assert %{"lastRunAt" => nil, "runCount" => 0} = task

    assert local(task["nextRunAt"]) ==
             NaiveDateTime.add(local_at(context, task["schedule"]["timeOfDay"]), 1, :day)

    context
  end

  step "task {string} does not run and is next due in an hour", %{args: [name]} = context do
    task = current(context, name)
    assert %{"lastRunStatus" => "never", "runCount" => 0} = task
    assert task["nextRunAt"] == iso(DateTime.add(context.now, @hour, :millisecond))
    context
  end

  step "the next task is due in 3 hours", context do
    context = context |> pin(now(context)) |> task("later", %{"schedule" => every(3)})
    due = current(context, "later")["nextRunAt"]
    assert due == iso(DateTime.add(context.now, 3 * @hour, :millisecond))
    context
  end

  # New York's clocks go back at 06:00 UTC on 1 November 2026.
  step "a task runs every two hours in New York", context do
    context
    |> pin(~U[2026-11-01 03:30:00.000Z])
    |> task("a", %{"schedule" => every(2)})
  end

  # Runs at 01:30 before the change and at 02:30 after it, two hours later.
  step "the clocks go back an hour between two runs", context do
    context = pin(context, ~U[2026-11-01 05:30:00.000Z])
    tick()
    await_task(context, "a", &(&1["runCount"] == 1))
    context
  end

  step "the next run is two hours after the last one", context do
    %{"lastRunAt" => last, "nextRunAt" => next, "schedule" => schedule} = current(context, "a")
    assert {last, next} == {"2026-11-01T05:30:00.000Z", "2026-11-01T07:30:00.000Z"}

    # The time zone is the machine's, fixed as its VM starts: one in New York says the same.
    {:ok, peer, _} =
      :peer.start_link(%{
        connection: :standard_io,
        env: [{~c"TZ", ~c"America/New_York"}],
        args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      })

    {:ok, _} = :peer.call(peer, :application, :ensure_all_started, [:elixir])
    local = &:peer.call(peer, :calendar, :universal_time_to_local_time, [{{2026, 11, 1}, &1}])

    assert {local.({5, 30, 0}), local.({7, 30, 0})} ==
             {{{2026, 11, 1}, {1, 30, 0}}, {{2026, 11, 1}, {2, 30, 0}}}

    args = [schedule, ~U[2026-11-01 05:30:00.000Z]]
    assert :peer.call(peer, ScheduledTasks, :next_run, args) == next
    :peer.stop(peer)
    context
  end

  # An interval of 300 trillion milliseconds, the only way there: a one-time run's date
  # has a four-digit year.
  step "task {string} is next due in the year {int}", %{args: [name, year]} = context do
    context = pin(context, ~U[2026-11-01 08:00:00.000Z])
    every = DateTime.diff(%{context.now | year: year}, context.now, :millisecond)
    schedule = %{"type" => "interval", "everyMs" => every}
    context = task(context, name, %{"schedule" => schedule})
    assert current(context, name)["nextRunAt"] =~ "#{year}-11-01T08:00:00"
    context
  end

  step "task {string} is due now", %{args: [name]} = context do
    context = task(context, name)
    {:ok, due, _} = DateTime.from_iso8601(current(context, name)["nextRunAt"])
    pin(context, due)
  end

  step "the MC checks its schedule again within a minute", context do
    %{timer: timer} = :sys.get_state(ScheduledTasks)
    left = Process.read_timer(timer)
    assert is_integer(left) and left > 0 and left <= 60_000
    context
  end

  step "task {string} was running when the MC stopped", %{args: [name]} = context do
    context = running(context, name)

    stored =
      Path.join(context.mc.home, "scheduled-tasks.json") |> File.read!() |> JSON.decode!()

    assert [%{"lastRunStatus" => "running"}] = stored
    context
  end

  step "task {string} runs every hour and was running when the MC stopped",
       %{args: [name]} = context do
    context = in_flow(context, name)
    Map.put(context, :run_count, current(context, name)["runCount"])
  end

  step "task {string} runs once and was running when the MC stopped",
       %{args: [name]} = context do
    once = %{"type" => "once", "runAt" => iso(DateTime.add(now(context), @hour, :millisecond))}
    context = in_flow(context, name, %{"schedule" => once})
    Map.put(context, :run_count, current(context, name)["runCount"])
  end

  step "task {string} is left switched {word}", %{args: [name, state]} = context do
    context = if state == "off", do: set_enabled(context, name, false), else: context
    assert current(context, name)["enabled"] == (state == "on")
    context
  end

  # The cut-off run's own message never reached the thread, so the one there is this run's.
  step "task {string} runs once more and shows that run's result", %{args: [name]} = context do
    assert {:ok, %{"task" => task}} = context.reply
    assert %{"lastRunStatus" => "succeeded", "lastRunError" => nil, "nextRunAt" => nil} = task
    assert task["lastRunAt"] == iso(context.now)
    assert task["runCount"] == context.run_count + 2

    tick()
    assert :sys.get_state(ScheduledTasks).runs == %{}
    assert current(context, name) == task

    messages = World.entities(context, "t-#{name}", "message")
    assert [_] = Enum.filter(messages, &(&1["scheduledTaskId"] == context.tasks[name]))
    context
  end

  # Stopped for three hours, so a next run aimed from the stop is long past.
  step "the MC starts and checks its schedule", context do
    later = DateTime.add(now(context), 3 * @hour, :millisecond)
    # Flows stop before the scheduler, as the application stops them: the run, in its
    # flow, ends with them and is recorded before the scheduler goes.
    [pid] = Map.keys(:sys.get_state(ScheduledTasks).runs)
    ref = Process.monitor(pid)
    :ok = ExUnit.Callbacks.stop_supervised(HalC2.Flows.Supervisor)
    assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, _}}
    :sys.get_state(ScheduledTasks)
    mc = Mc.restart(context.mc, fn -> pin(context, later) end)
    context = %{pin(context, later) | mc: mc, clients: %{}}
    {:ok, _} = ScheduledTasks.subscribe(self())
    tick()
    :sys.get_state(ScheduledTasks)
    context
  end

  step "task {string} does not run again straight away", %{args: [name]} = context do
    assert :sys.get_state(ScheduledTasks).runs == %{}
    assert current(context, name)["lastRunStatus"] == "failed"
    context
  end

  step "its run count includes the interrupted run", context do
    assert current(context, only_task(context))["runCount"] == context.run_count + 1
    context
  end

  step "it is next due one interval after the restart", context do
    task = current(context, only_task(context))
    assert task["nextRunAt"] == iso(DateTime.add(context.now, @hour, :millisecond))
    context
  end

  # The task's flow arms a fresh record in place of the corrupt one, so its schedule is a
  # day long: the check that finds another task due, an hour on, is not this one's.
  step "the stored record of task {string} is corrupt", %{args: [name]} = context do
    context
    |> task(name, %{"schedule" => every(24)})
    |> corrupt(name, %{})
    |> restarted_scheduler()
  end

  step "the stored record of task {string} is corrupt and shows it running when the MC stopped",
       %{args: [name]} = context do
    context |> task(name) |> corrupt(name, %{"lastRunStatus" => "running"})
  end

  step "task {string} is due", %{args: [name]} = context do
    context = task(context, name)
    {:ok, due, _} = DateTime.from_iso8601(current(context, name)["nextRunAt"])
    pin(context, DateTime.add(due, 1_000, :millisecond))
  end

  # The scheduler that read the corrupt record still answers, and tells nothing of it.
  step "task {string} is skipped without an error to the clients", %{args: [name]} = context do
    assert Process.whereis(ScheduledTasks) == context.scheduler
    # Its flow still holds the task, and arms a fresh record for it: what clients
    # see of it comes from that, never from the unreadable fields.
    await_task(context, name, &(&1["runCount"] == 0 and is_binary(&1["nextRunAt"])))
    {reply, context} = World.call(context, "scheduledTasks.list")
    assert {:ok, %{"tasks" => listed}} = reply

    assert %{"runCount" => 0, "lastRunAt" => nil, "nextRunAt" => next} =
             Enum.find(listed, &(&1["id"] == task_id(context, name)))

    assert is_binary(next)
    refute Enum.any?(stored(context, name), &(&1["lastRunStatus"] == "running"))
    context
  end

  step "task {string} is no longer marked running", %{args: [name]} = context do
    records = stored(context, name)
    assert records != []
    refute Enum.any?(records, &(&1["lastRunStatus"] == "running")), inspect(records)
    context
  end

  step "it is not run again", context do
    name = only_task(context)
    tick()
    assert :sys.get_state(ScheduledTasks).runs == %{}
    refute Enum.any?(stored(context, name), &(&1["lastRunStatus"] == "running"))
    context
  end

  step "its last error reads {string}", %{args: [message]} = context do
    task = current(context, only_task(context))
    assert task["lastRunStatus"] == "failed"
    assert task["lastRunError"] == message
    context
  end

  step "the error has no stack trace or server file paths", context do
    error = current(context, only_task(context))["lastRunError"]
    refute error =~ ~r/\n\s+(\(|at |[\w.]+\.ex:)/, "stack trace in #{inspect(error)}"
    refute error =~ ~r{(^|\s)/[\w.-]+/[\w./-]+}, "server path in #{inspect(error)}"
    refute error =~ ~r/\.exs?:\d+/
    context
  end

  step "task {string} last failed with {string}", %{args: [name, message]} = context do
    assert %{"lastRunStatus" => "failed", "lastRunError" => ^message} = current(context, name)
    context
  end

  step "task {string} exists", %{args: [name]} = context do
    context = context |> task(name) |> run_due(name)
    Map.put(context, :before_restart, current(context, name))
  end

  step "task {string} is listed with its schedule and history", %{args: [name]} = context do
    task = current(context, name)
    assert task == context.before_restart
    assert task["runCount"] == 1 and task["lastRunStatus"] == "succeeded"
    context
  end

  step "only the next run of its stored record is corrupt", context do
    change_stored(context, only_task(context), &Map.put(&1, "nextRunAt", 42))
  end

  step "task {string} is due again, with the run count and last run it had",
       %{args: [name]} = context do
    task = await_task(context, name, &(&1["nextRunAt"] != nil))
    history = ~w(runCount lastRunAt lastRunStatus lastRunError)
    assert Map.take(task, history) == Map.take(context.before_restart, history)
    assert %{"runCount" => 1, "lastRunStatus" => "succeeded"} = task
    # The fresh record took the corrupt one's place.
    assert [%{"runCount" => 1, "nextRunAt" => next}] = stored(context, name)
    assert next == task["nextRunAt"]
    context
  end

  step "the file of saved tasks was cut off while the MC was {word}",
       %{args: [state]} = context do
    if state == "stopped", do: stop_scheduler()
    text = File.read!(tasks_file(context))
    cut = binary_part(text, 0, div(byte_size(text), 2))
    assert {:error, _} = JSON.decode(cut)
    File.write!(tasks_file(context), cut)
    Map.merge(context, %{whole_file: text, cut_file: cut})
  end

  step "task {string} is listed as before and says the saved tasks could not be read",
       %{args: [name]} = context do
    task = await_task(context, name, &(&1["nextRunAt"] != nil))
    kept = ~w(title prompt schedule enabled projectId threadId)
    assert Map.take(task, kept) == Map.take(context.before_restart, kept)
    assert unread?(context, task["triggerError"]), inspect(task)
    context
  end

  step "task {string} runs on its schedule", %{args: [name]} = context do
    run_due(context, name)
  end

  step "task {string} says the saved tasks could not be read", %{args: [name]} = context do
    task = current(context, name)
    assert unread?(context, task["triggerError"]), inspect(task)
    context
  end

  step "the file of saved tasks is still as it was found", context do
    # Whatever the scheduler was doing it has done.
    :sys.get_state(ScheduledTasks)
    assert File.read!(tasks_file(context)) == context.cut_file
    context
  end

  step "a client saves a new task {string}, pauses task {string} and deletes task {string}",
       %{args: [new, paused, deleted]} = context do
    input =
      context
      |> current(paused)
      |> Map.take(~w(prompt schedule projectId))
      |> Map.merge(%{"id" => HalC2.Environment.uuid4(), "title" => new})

    {saved, context} = World.call(context, "scheduledTasks.upsert", input)
    context = set_enabled(context, paused, false)

    {gone, context} =
      World.call(context, "scheduledTasks.delete", %{"id" => task_id(context, deleted)})

    Map.put(context, :replies, [saved, context.reply, gone])
  end

  step "each is refused, saying the saved tasks could not be read", context do
    assert [_, _, _] = context.replies

    for reply <- context.replies do
      assert {:error, message, %{"_tag" => "ScheduledTaskError"}} = reply
      assert unread?(context, message), message
    end

    context
  end

  step "task {string} is the only task, still on", %{args: [name]} = context do
    assert [%{"enabled" => true, "id" => id}] = tasks()
    assert id == task_id(context, name)
    context
  end

  step "the user repairs the file of saved tasks", context do
    File.write!(tasks_file(context), context.whole_file)
    context
  end

  # A directory where the new file is written before it takes the old one's place.
  step "the file of saved tasks cannot be written", context do
    File.mkdir!(tasks_file(context) <> ".tmp")
    Map.put(context, :scheduler, Process.whereis(ScheduledTasks))
  end

  step "the file of saved tasks can be written again", context do
    File.rmdir!(tasks_file(context) <> ".tmp")
    context
  end

  step "task {string} says the saved tasks could not be written", %{args: [name]} = context do
    task = current(context, name)
    assert unwritten?(context, task["triggerError"]), inspect(task)
    context
  end

  step "each is refused, saying the saved tasks could not be written", context do
    assert [_, _, _] = context.replies

    for reply <- context.replies do
      assert {:error, message, %{"_tag" => "ScheduledTaskError"}} = reply
      assert unwritten?(context, message), message
    end

    context
  end

  step "task {string} is saved with its run and says nothing is wrong",
       %{args: [name]} = context do
    ran = context.run_count + 1
    assert %{"runCount" => ^ran, "lastRunStatus" => "succeeded"} = task = current(context, name)
    refute task["triggerError"]
    assert [%{"runCount" => ^ran, "lastRunStatus" => "succeeded"}] = stored(context, name)
    # The one that ran it, never restarted.
    assert Process.whereis(ScheduledTasks) == context.scheduler
    context
  end

  step "a client can save a new task {string}", %{args: [name]} = context do
    context = task(context, name)
    assert [%{"runCount" => 0}] = stored(context, name)
    context
  end

  step "a client watches the scheduled tasks", context do
    shape = %{"type" => "scheduledTasks", "mc" => Atom.to_string(node())}
    client = context.mc |> Mc.connect() |> Mc.sub(1, shape)
    {_, client} = Mc.await(client, &(&1["t"] == "scheduledTasks" and &1["tasks"] == []))
    World.put_client(context, "watcher", client)
  end

  step "task {string} is saved, runs or is deleted", %{args: [name]} = context do
    context = context |> task(name) |> run_due(name)

    {{:ok, _}, context} =
      World.call(context, "scheduledTasks.delete", %{"id" => task_id(context, name)})

    context
  end

  step "the client receives the updated task list each time", context do
    [name] = Map.keys(context.tasks)
    id = task_id(context, name)
    frames = &(&1["t"] == "scheduledTasks" and pred(&1["tasks"], id, &2))
    client = World.client(context, "watcher")
    {_, client} = Mc.await(client, &frames.(&1, fn task -> task["runCount"] == 0 end))

    {_, client} =
      Mc.await(client, &frames.(&1, fn task -> task["lastRunStatus"] == "running" end))

    {_, client} = Mc.await(client, &frames.(&1, fn task -> task["runCount"] == 1 end))
    {_, client} = Mc.await(client, &(&1["t"] == "scheduledTasks" and &1["tasks"] == []))
    World.put_client(context, "watcher", client)
  end

  # --- agents through MCP ------------------------------------------------------------------------

  step "thread {string} in {string} has a turn running", %{args: [thread, project]} = context do
    caller(context, thread, project)
  end

  step "the agent of {string} schedules {string} every hour",
       %{args: [thread, title]} = context do
    context = caller(context, thread, "demo")

    reply =
      tool(context, thread, "schedule_task", %{
        "title" => title,
        "prompt" => "Check CI on the open pull requests.",
        "schedule" => every(1)
      })

    assert {:ok, %{"task" => task}} = reply
    context |> Map.put(:reply, reply) |> put_in([:tasks, title], task["id"])
  end

  step "an agent schedules {string} to run once tomorrow at {word}",
       %{args: [title, time]} = context do
    context = context |> pin(at(context, "08:00")) |> caller("caller", "demo")
    run_at = at(%{context | day: Date.add(context.day, 1)}, time)

    reply =
      tool(context, "caller", "schedule_task", %{
        "title" => title,
        "prompt" => "Check CI on the open pull requests.",
        "schedule" => %{"type" => "once", "runAt" => iso(run_at)},
        "bindToCurrentThread" => false
      })

    assert {:ok, %{"task" => task}} = reply
    context |> Map.put(:reply, reply) |> put_in([:tasks, title], task["id"])
  end

  step "a scheduled task exists with freshSession turned off", context do
    context = caller(context, "caller", "demo")

    reply =
      tool(context, "caller", "schedule_task", %{
        "title" => "fresh",
        "prompt" => "Check CI in a new conversation.",
        "schedule" => every(1),
        "freshSession" => false
      })

    assert {:ok, %{"task" => task}} = reply
    assert task["threadMode"] != "fresh_session"
    put_in(context, [:tasks, "fresh"], task["id"])
  end

  step "the scheduled task is updated with freshSession turned on", context do
    args = %{"scheduledTaskId" => context.tasks["fresh"], "freshSession" => true}

    assert {:ok, %{"freshSession" => true}} =
             tool(context, "caller", "update_scheduled_task", args)

    context
  end

  step "the stored task has freshSession turned on and its next run starts a fresh session",
       context do
    assert %{"threadMode" => "fresh_session", "threadId" => thread} = current(context, "fresh")
    assert thread == World.thread_id(context, "caller")
    context = run_due(context, "fresh")

    assert [%{"freshSession" => true}] =
             context
             |> World.entities("caller", "message")
             |> Enum.filter(&(&1["text"] == "Check CI in a new conversation."))

    context
  end

  step "an agent's unbound scheduled task exists with freshSession turned off", context do
    context = caller(context, "caller", "demo")

    reply =
      tool(context, "caller", "schedule_task", %{
        "title" => "loose",
        "prompt" => "Check CI in a new conversation.",
        "schedule" => every(1),
        "bindToCurrentThread" => false
      })

    assert {:ok, %{"task" => task}} = reply
    assert task["threadId"] == nil
    put_in(context, [:tasks, "loose"], task["id"])
  end

  step "an agent asks for freshSession on a new unbound task and on that unbound task", context do
    created =
      tool(context, "caller", "schedule_task", %{
        "title" => "never",
        "prompt" => "Never stored.",
        "schedule" => every(1),
        "bindToCurrentThread" => false,
        "freshSession" => true
      })

    updated =
      tool(context, "caller", "update_scheduled_task", %{
        "scheduledTaskId" => context.tasks["loose"],
        "freshSession" => true
      })

    Map.put(context, :refusals, {created, updated})
  end

  step "both calls are refused as invalid requests and the stored tasks are unchanged", context do
    {created, updated} = context.refusals

    for reply <- [created, updated] do
      assert {:error, text} = reply
      assert text =~ "freshSession needs a task bound to this thread"
    end

    loose = current(context, "loose")
    assert loose["threadId"] == nil
    refute loose["threadMode"] == "fresh_session"
    assert Enum.map(tasks(), & &1["title"]) == ["loose"]
    context
  end

  # --- runs that do not complete (upstream #34815) ------------------------------------------------

  step "a project folder is outside any Git repository", context do
    root = Mc.tmp_dir(context.mc, "plain")
    refute HalC2.Checkpoint.repo?(root)
    context |> World.providers() |> World.create_project("plain", %{"workspaceRoot" => root})
  end

  step "the user saves a scheduled task requesting a new worktree", context do
    worktree = %{"type" => "worktree", "baseRef" => "main", "branch" => "hal-c2/plain"}

    task(context, "plain", %{"projectId" => id(context, "plain"), "workspaceStrategy" => worktree})
  end

  step "the task is saved to run in the project folder", context do
    assert current(context, "plain")["workspaceStrategy"] == %{"type" => "root"}
    context
  end

  step "its runs start there", context do
    context = run_due(context, "plain")
    {context, thread} = launched(context, current(context, "plain"))
    assert thread["worktreePath"] == nil
    state = World.await_state(context, thread["id"], &ran?/1)
    assert [%{"status" => "completed"}] = HalC2.StreamState.list(state, "run")
    context
  end

  step "a scheduled task is due to run", context do
    context |> World.providers() |> World.named_thread("scheduled")
  end

  step "a fixed-time slot is missed while the MC is stopped", context do
    context = pin(context, at(context, "08:00"))
    schedule = %{"type" => "fixed_time", "timeOfDay" => "09:00"}
    context = context |> due(schedule: schedule) |> pin(at(context, "09:30"))
    {:ok, _} = ScheduledTasks.subscribe(self())
    tick()
    :sys.get_state(ScheduledTasks)
    Map.put(context, :ended, nil)
  end

  step "the scheduled run fails without a provider message", context do
    context
    |> due(prompt: "refuse to start without a reason")
    |> run_due("due")
    |> ended("failed")
  end

  step "the user stops the scheduled run", context do
    context = context |> due(prompt: "wait for it") |> run_due("due") |> ended("running")

    context =
      World.command(context, %{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, "scheduled"),
        "runId" => context.ended
      })

    assert {:ok, _} = context.reply
    context
  end

  step "the queued scheduled run is cancelled before starting", context do
    context = context |> World.running_turn("scheduled") |> due() |> run_due("due")
    [queued] = queued_copies(context, "scheduled", "due")

    context =
      World.command(context, %{
        "type" => "queued-run.cancel",
        "threadId" => World.thread_id(context, "scheduled"),
        "runId" => queued["id"]
      })

    assert {:ok, _} = context.reply
    Map.put(context, :ended, queued["id"])
  end

  step "the scheduled run is rolled back", context do
    World.finish_turn(context, "scheduled", "Hello.")
    context = context |> due() |> run_due("due") |> ended("completed")
    context = World.rollback(context, "scheduled", 1, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply
    context
  end

  step "the scheduled task records its last run status as failed with {string}",
       %{args: [reason]} = context do
    task = await_task(context, "due", &(&1["lastRunStatus"] == "failed"))
    assert task["lastRunError"] =~ reason
    # A skipped slot is no run.
    if context.ended == nil, do: assert(%{"runCount" => 0, "lastRunAt" => nil} = task)
    context
  end

  # The task runs again and completes; the outcome of the run before, told again
  # late, leaves the newer run as it is.
  step "a newer run's status is never overwritten by a stale outcome", context do
    context = edit(context, "due", %{"prompt" => "All done."})
    assert {:ok, _} = context.reply
    context = run_due(context, "due")
    assert %{"lastRunStatus" => "succeeded"} = current(context, "due")

    if run = context.ended,
      do: :ok = ScheduledTasks.run_ended(World.thread_id(context, "scheduled"), run)

    :sys.get_state(ScheduledTasks)
    assert %{"lastRunStatus" => "succeeded", "lastRunError" => nil} = current(context, "due")
    context
  end

  step "a scheduled task queued a message on a busy thread", context do
    context = World.running_turn(context, "scheduled")
    context = context |> due() |> run_due("due")
    [queued] = queued_copies(context, "scheduled", "due")
    assert %{"lastRunStatus" => "succeeded"} = current(context, "due")
    Map.put(context, :queued_run, queued["id"])
  end

  step "the queued message is promoted to steer the active run", context do
    context =
      World.command(context, %{
        "type" => "queued-message.promote-to-steer",
        "threadId" => World.thread_id(context, "scheduled"),
        "queuedRunId" => context.queued_run,
        "targetRunId" => context.running
      })

    assert {:ok, _} = context.reply
    context
  end

  # Its queue entry ends cancelled, and even told of, it fails nothing: the message
  # went on in the run it steered.
  step "the cancelled queue wrapper does not mark the scheduled task as failed", context do
    thread = World.thread_id(context, "scheduled")
    id = context.queued_run

    World.await_state(context, "scheduled", fn state ->
      HalC2.StreamState.get(state, "run")[id]["status"] == "cancelled"
    end)

    :ok = ScheduledTasks.run_ended(thread, id)
    :sys.get_state(ScheduledTasks)
    assert %{"lastRunStatus" => "succeeded"} = current(context, "due")
    context
  end

  # Upstream #32115. The model's window is 1,000 tokens, and the prompt alone overflows it
  # even in a new conversation: the MC refuses the run as it starts.
  step "a scheduled task requests a fresh session in its bound thread", context do
    context = context |> World.providers() |> World.named_thread("scheduled")
    World.finish_turn(context, "scheduled", "Hello.")

    turn =
      context
      |> World.entities("scheduled", "provider-turn")
      |> Enum.max_by(& &1["ordinal"])

    World.put_entity(context, "scheduled", "provider-turn", turn["id"], %{
      "s" => %{"tokenUsage" => %{"usedTokens" => 100, "maxTokens" => 1_000}}
    })

    due(context,
      prompt: String.duplicate("word ", 1_000),
      fields: %{"threadMode" => "fresh_session"}
    )
  end

  step "the MC refuses the send", context do
    context |> run_due("due") |> ended("failed")
  end

  step "the task's last error still gives the specific reason when reopened", context do
    reason = "does not fit in the model's context window"
    task = await_task(context, "due", &(&1["lastRunStatus"] == "failed"))
    assert task["lastRunError"] =~ reason

    :ok = ExUnit.Callbacks.stop_supervised(HalC2.Flows.Supervisor)
    :ok = ExUnit.Callbacks.stop_supervised(HalC2.ScheduledTasks)
    context = restarted_scheduler(context)
    assert %{"lastRunStatus" => "failed", "lastRunError" => error} = current(context, "due")
    assert error =~ reason
    context
  end

  step "the task's next run is tomorrow at {word}", %{args: [time]} = context do
    assert local(current(context, only_task(context))["nextRunAt"]) == tomorrow_at(context, time)
    context
  end

  step "after that run it has no next run", context do
    name = only_task(context)
    context = run_due(context, name)
    assert %{"enabled" => true, "nextRunAt" => nil, "runCount" => 1} = current(context, name)
    context
  end

  step "the task is bound to {string}, uses its model and modes, and was created by an agent through MCP",
       %{args: [thread]} = context do
    assert {:ok, %{"task" => task}} = context.reply
    caller = World.thread(context, thread)
    assert task["threadId"] == caller["id"]
    assert task["modelSelection"] == caller["modelSelection"]
    assert task["runtimeMode"] == caller["runtimeMode"]
    assert task["interactionMode"] == caller["interactionMode"]
    assert %{"createdBy" => "agent", "creationSource" => "mcp"} = task
    context
  end

  step "an agent schedules a task without a title", context do
    context = caller(context, "caller", "demo")
    prompt = String.duplicate("Summarise yesterday's commits and flag risky ones. ", 3)

    reply =
      tool(context, "caller", "schedule_task", %{"prompt" => prompt, "schedule" => every(1)})

    context |> Map.put(:reply, reply) |> Map.put(:prompt, prompt)
  end

  step "the title is the first 60 characters of the prompt", context do
    assert {:ok, %{"task" => %{"title" => title}}} = context.reply
    assert title == String.slice(context.prompt, 0, 60)
    context
  end

  step "thread {string} has a task bound to it", %{args: [thread]} = context do
    context = caller(context, thread, "demo")

    reply =
      tool(context, thread, "schedule_task", %{"prompt" => "Check CI.", "schedule" => every(1)})

    assert {:ok, %{"task" => %{"id" => id, "threadId" => bound}}} = reply
    assert bound == World.thread_id(context, thread)
    put_in(context, [:tasks, "bound"], id)
  end

  step "the agent of {string} updates the task to not be bound to its thread",
       %{args: [thread]} = context do
    args = %{"scheduledTaskId" => context.tasks["bound"], "bindToCurrentThread" => false}
    assert {:ok, %{"boundThreadId" => nil}} = tool(context, thread, "update_scheduled_task", args)
    context
  end

  # The base is read as a run starts, so a remote added since the task was saved counts.
  step "each run launches a new worktree from origin's main", context do
    assert current(context, "bound")["threadId"] == nil
    repository(~s(origin's default branch is "main"), context)
    launches_from(context, "bound", "origin/main")
  end

  step ~r/^"demo" is a repository where (?<repository>.+)$/, %{args: [repository]} = context do
    repository(repository, context)
    context
  end

  step "an agent schedules a task in {string} that is not bound to its thread",
       %{args: [project]} = context do
    context = caller(context, "caller", project)

    assert {:ok, %{"task" => %{"id" => id, "threadId" => nil}}} =
             tool(context, "caller", "schedule_task", %{
               "title" => "Nightly",
               "prompt" => "Check CI.",
               "schedule" => every(1),
               "bindToCurrentThread" => false
             })

    put_in(context, [:tasks, "unbound"], id)
  end

  step "each run launches a new worktree from {string}", %{args: [base]} = context do
    launches_from(context, "unbound", base)
  end

  step "task {string} is not bound to a thread and the user set it to use the project checkout",
       %{args: [name]} = context do
    task(context, name, %{"threadId" => nil, "workspaceStrategy" => %{"type" => "root"}})
  end

  step "an agent updates task {string} and says it is not bound to its thread",
       %{args: [name]} = context do
    context = caller(context, "caller", "demo")

    args = %{
      "scheduledTaskId" => task_id(context, name),
      "title" => "Renamed",
      "bindToCurrentThread" => false
    }

    assert {:ok, %{"title" => "Renamed", "boundThreadId" => nil}} =
             tool(context, "caller", "update_scheduled_task", args)

    context
  end

  step "task {string} still uses the project checkout", %{args: [name]} = context do
    task = current(context, name)
    assert %{"threadId" => nil, "workspaceStrategy" => %{"type" => "root"}} = task
    {context, thread} = context |> run_due(name) |> launched(task)
    assert thread["worktreePath"] == nil
    context
  end

  step "a task belongs to another project", context do
    context = context |> caller("caller", "demo") |> World.create_project("other")
    task(context, "elsewhere", %{"projectId" => id(context, "other")})
  end

  step "the agent of {string} lists, updates, deletes or runs it", %{args: [thread]} = context do
    id = task_id(context, "elsewhere")

    replies = %{
      list: tool(context, thread, "list_scheduled_tasks", %{}),
      update:
        tool(context, thread, "update_scheduled_task", %{
          "scheduledTaskId" => id,
          "title" => "Mine"
        }),
      delete: tool(context, thread, "delete_scheduled_task", %{"scheduledTaskId" => id}),
      run: tool(context, thread, "run_scheduled_task_now", %{"taskId" => id})
    }

    Map.put(context, :replies, replies)
  end

  step "it is not listed and every change is refused", context do
    id = task_id(context, "elsewhere")
    assert {:ok, %{"tasks" => listed}} = context.replies.list
    refute Enum.any?(listed, &(&1["id"] == id))

    for action <- [:update, :delete, :run],
        do: assert({:error, _} = context.replies[action], "#{action} was not refused")

    assert %{"title" => "elsewhere", "runCount" => 0} = current(context, "elsewhere")
    context
  end

  step "the agent of {string} schedules a task in project {string} without saying where its runs go",
       %{args: [thread, project]} = context do
    context = schedule_elsewhere(context, thread, project, %{})
    assert {:ok, %{"task" => %{"id" => id}}} = context.reply
    put_in(context, [:tasks, "elsewhere"], id)
  end

  step "the agent of {string} schedules a task in project {string} bound to its own thread",
       %{args: [thread, project]} = context do
    schedule_elsewhere(context, thread, project, %{"bindToCurrentThread" => true})
  end

  step "each run starts a new thread in {string}", %{args: [project]} = context do
    assert %{"threadId" => nil, "projectId" => in_project} = current(context, "elsewhere")
    assert in_project == id(context, project)
    {context, first} = launched_anew(context, "elsewhere")
    {context, second} = launched_anew(context, "elsewhere")
    assert first != second

    for thread <- [first, second],
        do: assert({"thread", %{"projectId" => ^in_project}} = HalC2.Shell.row(node(), thread))

    context
  end

  step "the agent of {string} lists, updates, runs and deletes that task",
       %{args: [thread]} = context do
    id = task_id(context, "elsewhere")
    before = task_threads(context, "elsewhere")

    assert {:ok, %{"tasks" => listed}} = tool(context, thread, "list_scheduled_tasks", %{})
    assert id in Enum.map(listed, & &1["id"])

    assert {:ok, %{"prompt" => "Check CI again.", "boundThreadId" => nil}} =
             tool(context, thread, "update_scheduled_task", %{
               "scheduledTaskId" => id,
               "prompt" => "Check CI again."
             })

    assert {:ok, %{"threadId" => started}} =
             tool(context, thread, "run_scheduled_task_now", %{"taskId" => id})

    refute started in before

    assert {:ok, %{"deleted" => true}} =
             tool(context, thread, "delete_scheduled_task", %{"scheduledTaskId" => id})

    refute id in Enum.map(tasks(), & &1["id"])
    context
  end

  step "it is refused saying to leave bindToCurrentThread out", context do
    assert {:error, text} = context.reply
    assert text =~ "cannot post into this thread. Leave bindToCurrentThread out"
    context
  end

  step "no task is saved", context do
    assert tasks() == []
    context
  end

  defp schedule_elsewhere(context, thread, project, fields) do
    context = context |> pin(now(context)) |> caller(thread, "demo")
    context = World.create_project(context, project)

    args = %{
      "title" => "Elsewhere",
      "prompt" => "Check CI.",
      "schedule" => every(1),
      "projectId" => id(context, project)
    }

    Map.put(context, :reply, tool(context, thread, "schedule_task", Map.merge(args, fields)))
  end

  step "an agent inspects the schema of {string}", %{args: [name]} = context do
    context = caller(context, "caller", "demo")

    {200, %{"result" => %{"tools" => tools}}} =
      World.mcp(context, "caller", "tools/list", %{}, "codex")

    Map.put(context, :tool_schema, Enum.find(tools, &(&1["name"] == name)))
  end

  step "the description of {string} explains that omitting it binds to the current thread only for the thread's own project and otherwise starts a new thread per run",
       %{args: [field]} = context do
    schema = get_in(context.tool_schema, ["inputSchema", "properties", field])
    assert [%{"description" => text}] = Enum.filter(schema["anyOf"], & &1["description"])

    assert text =~
             "Omitted, it binds to this thread only when the task is in this thread's own project"

    assert text =~ "in another project each run starts a new thread"
    context
  end

  # The agent works in "api" too, so only the scope it asks for keeps the task out.
  step "task {string} belongs to project {string}", %{args: [name, project]} = context do
    context = context |> World.create_project(project) |> caller("caller", project)
    task(context, name, %{"projectId" => id(context, project)})
  end

  step "the agent lists task {string} scoped to another project", %{args: [name]} = context do
    context = World.create_project(context, "other")
    args = %{"scheduledTaskId" => task_id(context, name), "projectId" => id(context, "other")}
    Map.put(context, :reply, tool(context, "caller", "list_scheduled_tasks", args))
  end

  step "no tasks are returned", context do
    assert {:ok, %{"tasks" => []}} = context.reply
    context
  end

  # --- webhooks ----------------------------------------------------------------------------

  step ~r/^task "(?<name>[^"]+)" runs when its webhook URL receives a request$/,
       %{args: [name]} = context do
    task(context, name, %{"schedule" => %{"type" => "webhook"}})
  end

  step "an agent runs task {string} now", %{args: [name]} = context do
    context = caller(context, "caller", "demo")

    result =
      tool_result(context, "caller", "run_scheduled_task_now", %{
        "taskId" => task_id(context, name)
      })

    Map.put(context, :tool_result, result)
  end

  # --- running a task now ------------------------------------------------------------------

  step "task {string} is still dispatching its run", %{args: [name]} = context do
    running(context, name)
  end

  # The client still lists it: its request names a task the MC no longer has.
  step "task {string} is deleted just before it starts", %{args: [name]} = context do
    context = task(context, name)

    {reply, context} =
      World.call(context, "scheduledTasks.delete", %{"id" => task_id(context, name)})

    assert {:ok, _} = reply
    context
  end

  step "the user runs task {string} now", %{args: [name]} = context do
    run_now(context, name)
  end

  step "the run is refused with {string}", %{args: [reason]} = context do
    assert {:error, ^reason, _} = context.reply
    Map.put(context, :refusal, reason)
  end

  step "an agent running it now with run_scheduled_task_now is told the same", context do
    context = caller(context, "caller", "demo")
    args = %{"taskId" => task_id(context, only_task(context))}
    assert {:error, failure} = tool(context, "caller", "run_scheduled_task_now", args)
    assert JSON.decode!(failure)["message"] == context.refusal
    if context[:suspended], do: :sys.resume(context.suspended)
    context
  end

  # Another provider than its caller's, so a scenario can turn it off for the run alone.
  step "task {string} starts a new thread each time", %{args: [name]} = context do
    task(context, name, %{"threadId" => nil, "modelSelection" => selection("claudeAgent")})
  end

  # Its thread has a turn running, for a run to queue behind.
  step "task {string} is bound to the thread {string}", %{args: [name, thread]} = context do
    context = World.running_turn(context, thread)
    bound = World.thread_id(context, thread)
    context |> Map.put(:bound, bound) |> task(name, %{"threadId" => bound})
  end

  # An earlier run has a thread of its own, which the answer must not name. The clock is
  # pinned, and a run is known by the time it started, so the agent's comes a second later.
  step ~r/^an agent runs task "(?<name>[^"]+)" now and the run starts "(?<thread>[^"]+)"$/,
       %{args: [name, thread]} = context do
    context = run_now(context, name)
    assert {:ok, %{"threadId" => _}} = context.reply
    earlier = await_launched(fn -> List.first(task_threads(context, name)) end)
    context = context |> advance(1_000) |> run_by_agent(name)
    assert {:ok, %{"lastRunStatus" => "succeeded"}} = context.reply
    started = await_launched(fn -> List.first(task_threads(context, name) -- [earlier]) end)
    put_in(context, [Access.key(:threads, %{}), thread], started)
  end

  step ~r/^an agent runs task "(?<name>[^"]+)" now and the run is queued there$/,
       %{args: [name]} = context do
    context = run_by_agent(context, name)
    assert [_] = queued_copies(context, context.bound, name)
    context
  end

  step ~r/^an agent runs task "(?<name>[^"]+)" now and the run fails to start$/,
       %{args: [name]} = context do
    World.merge_settings(%{"providers" => %{"claudeAgent" => %{"enabled" => false}}})
    context = run_by_agent(context, name)
    assert {:ok, %{"lastRunStatus" => "failed"}} = context.reply
    assert task_threads(context, name) == []
    context
  end

  step "the answer names no thread", context do
    assert {:ok, %{"threadId" => nil} = answer} = context.reply
    refute Map.has_key?(answer, "threadLink")
    context
  end

  step "the answer names {string}", %{args: [thread]} = context do
    id = World.thread_id(context, thread)
    assert {:ok, %{"threadId" => ^id, "threadLink" => link}} = context.reply
    assert link =~ ~r/\]\(hal-c2:\/\/thread\/[^\/]+\/#{id}\)$/
    context
  end

  step "task {string} keeps starts a new thread each time", %{args: [name]} = context do
    assert %{"threadId" => nil, "workspaceStrategy" => %{"type" => "root"}} =
             current(context, name)

    context
  end

  step "task {string} keeps is bound to the thread {string}",
       %{args: [name, thread]} = context do
    assert current(context, name)["threadId"] == World.thread_id(context, thread)
    context
  end

  step "a scheduled task has a webhook trigger", context do
    context =
      context
      |> caller("caller", "demo")
      |> task("hook", %{"schedule" => %{"type" => "webhook"}})

    {:ok, %{"path" => path}} = ScheduledTasks.webhook_url(%{"id" => task_id(context, "hook")})
    Map.put(context, :hook, path)
  end

  step "the agent lists the task", context do
    Map.put(context, :reply, tool(context, "caller", "list_scheduled_tasks", %{}))
  end

  step "the agent changes its title", context do
    reply =
      tool(context, "caller", "update_scheduled_task", %{
        "scheduledTaskId" => task_id(context, "hook"),
        "title" => "Renamed"
      })

    Map.put(context, :reply, reply)
  end

  step "the response omits the webhook URL", context do
    token = context.hook |> String.split("/") |> List.last()
    assert {:ok, result} = context.reply
    assert inspect(result) =~ task_id(context, "hook")
    refute inspect(result) =~ token
    refute inspect(result) =~ "/hooks/"
    # The URL still works: the change kept its token.
    assert {:ok, %{"path" => path}} =
             ScheduledTasks.webhook_url(%{"id" => task_id(context, "hook")})

    assert path == context.hook
    context
  end

  # --- tasks of a deleted thread ---------------------------------------------------------------

  step "{string} is bound to thread {string} and {string} was unbound from it",
       %{args: [bound, thread, unbound]} = context do
    context = World.named_thread(context, thread)
    id = World.thread_id(context, thread)

    context =
      context
      |> task(bound, %{"threadId" => id, "schedule" => %{"type" => "webhook"}})
      |> task(unbound, %{"threadId" => id})
      |> edit(unbound, %{"threadId" => nil, "threadMode" => "new_thread"})

    assert {:ok, %{"task" => %{"threadId" => nil}}} = context.reply
    {:ok, %{"path" => path}} = ScheduledTasks.webhook_url(%{"id" => task_id(context, bound)})
    assert {202, _, _} = Mc.request(context.mc, :post, path, json: %{"n" => 1})
    await_task(context, bound, &(&1["lastRunStatus"] == "succeeded"))
    assert [_] = log(context, bound)
    Map.put(context, :hook, path)
  end

  step "the user deletes thread {string}", %{args: [thread]} = context do
    id = World.thread_id(context, thread)
    command = %{"type" => "thread.delete", "threadId" => id}
    {{:ok, _}, context} = World.dispatch(context, command)
    # Its clean-up is recorded with the delete and done once the thread's effects are.
    :ok = HalC2.Orchestration.Effects.drain(id)
    context
  end

  step "{string} and its webhook deliveries are deleted", %{args: [name]} = context do
    id = task_id(context, name)
    refute Enum.any?(tasks(), &(&1["id"] == id))
    assert stored(context, name) == []
    assert {:error, %{"message" => reason}} = ScheduledTasks.webhook_deliveries(%{"id" => id})
    assert reason == ScheduledTasks.not_found()
    # Nor is its URL or the token kept for it.
    assert {404, _, _} = Mc.request(context.mc, :post, context.hook, json: %{"n" => 2})
    assert HalC2.Secrets.get("scheduled-task-webhook-" <> id) == nil
    context
  end

  step ~r/^"(?<name>Nightly)" is kept$/, %{args: [name]} = context do
    assert %{"enabled" => true, "threadId" => nil} = current(context, name)
    run_due(context, name)
  end

  # --- legacy tasks ------------------------------------------------------------------------------

  step "a stored task from an older version runs every 30 seconds", context do
    context = pin(context, at(context, "08:00"))
    # An older MC's save is read as this one starts: the timer and the flows
    # (whose boot makes a flow of it) both start over it.
    :ok = ExUnit.Callbacks.stop_supervised(HalC2.Flows.Supervisor)
    :ok = ExUnit.Callbacks.stop_supervised(HalC2.ScheduledTasks)
    created = iso(context.now)

    legacy =
      input(context, "legacy", %{"schedule" => %{"type" => "interval", "everyMs" => 30_000}})
      |> Map.merge(%{
        "id" => "legacy-task",
        "threadId" => nil,
        "createdBy" => "user",
        "creationSource" => "web",
        "createdAt" => created,
        "updatedAt" => created,
        "nextRunAt" => iso(DateTime.add(context.now, 30_000, :millisecond)),
        "lastRunAt" => nil,
        "lastRunStatus" => "never",
        "lastRunError" => nil,
        "runCount" => 0
      })

    File.write!(Path.join(context.mc.home, "scheduled-tasks.json"), JSON.encode!([legacy]))
    put_in(context, [:tasks, "legacy"], "legacy-task")
  end

  step "the MC loads it", context do
    Mc.ensure(HalC2.ScheduledTasks)
    Mc.ensure(HalC2.Flows.Supervisor)

    await_task(
      context,
      "legacy",
      &match?(
        %{"schedule" => %{"everyMs" => 30_000}, "nextRunAt" => next} when is_binary(next),
        &1
      )
    )

    run_due(context, "legacy")
  end

  step "it runs every minute rather than being refused", context do
    task = current(context, "legacy")
    assert %{"lastRunStatus" => "succeeded", "runCount" => 1} = task
    assert task["nextRunAt"] == iso(DateTime.add(context.now, 60_000, :millisecond))
    context
  end

  # --- helpers -------------------------------------------------------------------------------

  # Pins the scheduler's clock at `at` (a UTC DateTime) for the rest of the scenario.
  defp pin(context, at) do
    at = DateTime.truncate(at, :millisecond)
    Application.put_env(:hal_c2, :scheduled_tasks_clock, fn -> at end)

    ExUnit.Callbacks.on_exit({__MODULE__, :clock}, fn ->
      Application.delete_env(:hal_c2, :scheduled_tasks_clock)
    end)

    Map.put(context, :now, at)
  end

  defp now(context), do: context[:now] || DateTime.truncate(DateTime.utc_now(), :millisecond)

  defp advance(context, ms), do: pin(context, DateTime.add(now(context), ms, :millisecond))

  # `time` ("09:00") local on the scenario's day, as a UTC DateTime.
  defp at(context, time) do
    naive = local_at(context, time)
    [utc | _] = :calendar.local_time_to_universal_time_dst(NaiveDateTime.to_erl(naive))
    DateTime.from_naive!(NaiveDateTime.from_erl!(utc), "Etc/UTC")
  end

  defp local_at(context, time), do: NaiveDateTime.new!(context.day, time(time))

  defp tomorrow_at(context, time), do: NaiveDateTime.new!(Date.add(context.day, 1), time(time))

  defp time(time) do
    [hour, minute] = time |> String.split(":") |> Enum.map(&String.to_integer/1)
    Time.new!(hour, minute, 0)
  end

  defp local(iso) do
    {:ok, at, _} = DateTime.from_iso8601(iso)

    at
    |> DateTime.to_naive()
    |> NaiveDateTime.truncate(:second)
    |> NaiveDateTime.to_erl()
    |> :calendar.universal_time_to_local_time()
    |> NaiveDateTime.from_erl!()
  end

  defp iso(at), do: DateTime.to_iso8601(at)

  defp every(hours), do: %{"type" => "interval", "everyMs" => hours * @hour}

  defp selection("codex"), do: %{"instanceId" => "codex", "model" => "gpt-5.4"}
  defp selection("claudeAgent"), do: %{"instanceId" => "claudeAgent", "model" => "claude-haiku"}

  defp unquoted(text), do: String.trim(text, "\"")

  defp id(context, project), do: World.project(context, project).id

  defp input(context, title, fields) do
    Map.merge(
      %{
        "title" => title,
        "prompt" => "Prompt of #{title}",
        "enabled" => true,
        "schedule" => every(1),
        "projectId" => id(context, "demo"),
        "workspaceStrategy" => %{"type" => "root"},
        "modelSelection" => @model,
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      },
      fields
    )
  end

  # Saves over the socket; a created task is remembered by name.
  defp save(context, name, input) do
    {reply, context} = World.call(context, "scheduledTasks.upsert", input)

    context = Map.put(context, :reply, reply)

    case reply do
      {:ok, %{"task" => %{"id" => id}}} -> put_in(context, [:tasks, name], id)
      _ -> context
    end
  end

  # The named task, saved on first mention.
  defp task(context, name, fields \\ %{}) do
    cond do
      name == "missing" or context.tasks[name] ->
        context

      true ->
        reply = context[:reply]
        # A second after the last one, so the order they were created in is clear.
        context =
          if context.tasks == %{}, do: pin(context, now(context)), else: advance(context, 1_000)

        context = save(context, name, input(context, name, fields))
        assert {:ok, _} = context.reply, "saving #{name} failed: #{inspect(context.reply)}"
        Map.put(context, :reply, reply)
    end
  end

  # The one task the scenario made.
  defp only_task(context), do: context.tasks |> Map.keys() |> then(fn [name] -> name end)

  defp task_id(context, name), do: context.tasks[name] || name

  defp tasks do
    {:ok, %{"tasks" => tasks}} = ScheduledTasks.list()
    tasks
  end

  defp current(context, name) do
    id = task_id(context, name)
    Enum.find(tasks(), &(&1["id"] == id)) || flunk("task #{name} is not listed")
  end

  defp edit(context, name, fields) do
    input = Map.merge(current(context, name), fields)
    {reply, context} = World.call(context, "scheduledTasks.upsert", input)
    Map.put(context, :reply, reply)
  end

  defp set_enabled(context, name, enabled) do
    context = task(context, name)
    payload = %{"id" => task_id(context, name), "enabled" => enabled}
    {reply, context} = World.call(context, "scheduledTasks.setEnabled", payload)
    Map.put(context, :reply, reply)
  end

  defp run_now(context, name) do
    context = task(context, name)

    {reply, context} =
      World.call(context, "scheduledTasks.runNow", %{"id" => task_id(context, name)})

    Map.put(context, :reply, reply)
  end

  defp tick, do: send(ScheduledTasks, :tick)

  # Moves the clock past the task's next run, wakes the scheduler and waits for the run.
  # A task already due by the clock (the MC checked its schedule) is only awaited.
  defp run_due(context, name) do
    context = task(context, name)
    task = current(context, name)
    {:ok, due, _} = DateTime.from_iso8601(task["nextRunAt"])

    context =
      if DateTime.compare(due, now(context)) == :gt do
        context = pin(context, DateTime.add(due, 1_000, :millisecond))
        {:ok, _} = ScheduledTasks.subscribe(self())
        tick()
        context
      else
        context
      end

    await_task(context, name, &(&1["runCount"] > task["runCount"]))
    Map.put(context, :run_count, task["runCount"])
  end

  defp await_task(context, name, fun) do
    {:ok, _} = ScheduledTasks.subscribe(self())
    await_changed(context, name, fun)
  end

  defp await_changed(context, name, fun) do
    id = task_id(context, name)
    task = Enum.find(tasks(), &(&1["id"] == id))

    if task && fun.(task) do
      task
    else
      receive do
        {:hal_c2_scheduled_tasks, _, _} -> await_changed(context, name, fun)
      after
        5_000 -> flunk("task #{name} never got there: #{inspect(task)}")
      end
    end
  end

  defp pred(tasks, id, fun), do: Enum.any?(tasks, &(&1["id"] == id and fun.(&1)))

  # A task bound to its own idle thread "t-<name>".
  defp bound(context, name, fields \\ %{}) do
    thread = "t-#{name}"
    context = World.named_thread(context, thread)
    task(context, name, Map.put(fields, "threadId", thread))
  end

  # Kills task `name`'s run, held in its thread (`running/2`), and lets the thread go.
  defp interrupt(context, name) do
    [{pid, _}] = Map.to_list(:sys.get_state(ScheduledTasks).runs)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    await_task(context, name, &(&1["lastRunStatus"] != "running"))
    :sys.resume(context.suspended)
    Map.delete(context, :suspended)
  end

  # Writes `fields` and corrupt values into task `name`'s stored record.
  defp corrupt(context, name, fields) do
    garbage = %{"nextRunAt" => 42, "runCount" => "many", "enabled" => "yes"}
    change_stored(context, name, &(&1 |> Map.merge(garbage) |> Map.merge(fields)))
  end

  # Changes task `name`'s stored record, the scheduler and the flows stopped as an MC
  # that is down.
  defp change_stored(context, name, change) do
    stop_scheduler()
    path = tasks_file(context)
    id = task_id(context, name)

    records =
      for record <- path |> File.read!() |> JSON.decode!(),
          do: if(record["flow"]["flowId"] == id, do: change.(record), else: record)

    File.write!(path, JSON.encode!(records))
    context
  end

  defp stop_scheduler do
    :ok = ExUnit.Callbacks.stop_supervised(HalC2.Flows.Supervisor)
    :ok = ExUnit.Callbacks.stop_supervised(HalC2.ScheduledTasks)
  end

  defp tasks_file(context), do: Path.join(context.mc.home, "scheduled-tasks.json")

  # Whether `message` tells a user which file could not be read, and what to do.
  defp unread?(context, message) do
    is_binary(message) and message =~ "could not read #{tasks_file(context)}" and
      message =~ "Fix the file"
  end

  # The same for a file that could not be written.
  defp unwritten?(context, message) do
    is_binary(message) and message =~ "could not write #{tasks_file(context)}" and
      message =~ "disk is not full"
  end

  defp restarted_scheduler(context) do
    Mc.ensure(HalC2.ScheduledTasks)
    Mc.ensure(HalC2.Flows.Supervisor)
    :sys.get_state(ScheduledTasks)
    Map.put(context, :scheduler, Process.whereis(ScheduledTasks))
  end

  # Task `name`'s timer records as saved.
  defp stored(context, name) do
    id = task_id(context, name)

    Path.join(context.mc.home, "scheduled-tasks.json")
    |> File.read!()
    |> JSON.decode!()
    |> Enum.filter(&(&1["flow"]["flowId"] == id))
  end

  # Holds the task's thread so a run sending into it stays running.
  defp suspend(context, name) do
    stream = HalC2.Streams.ensure(World.thread_id(context, "t-#{name}"))
    :sys.suspend(stream)
    stream
  end

  # A bound task that became due and whose run its flow has taken, the flow's
  # message held up in the thread.
  defp in_flow(context, name, fields \\ %{}) do
    context = bound(context, name, fields)
    stream = HalC2.Streams.ensure(World.thread_id(context, "t-#{name}"))
    test = self()

    Application.put_env(:hal_c2, :flow_live_before_take, fn live ->
      :sys.suspend(stream)
      send(test, {:taking, live, self()})

      receive do
        :go -> :ok
      after
        30_000 -> exit(:not_let_go)
      end
    end)

    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :flow_live_before_take) end)
    {:ok, due, _} = DateTime.from_iso8601(current(context, name)["nextRunAt"])
    context = pin(context, DateTime.add(due, 1_000, :millisecond))
    {:ok, _} = ScheduledTasks.subscribe(self())
    tick()
    assert_receive {:taking, live, run}, 30_000
    Application.delete_env(:hal_c2, :flow_live_before_take)
    # The Live answers this only once it has taken the run's call.
    :erlang.trace(live, true, [:receive])
    send(run, :go)
    assert_receive {:trace, ^live, :receive, {:"$gen_call", _, {:fire, _, true}}}, 30_000
    :erlang.trace(live, false, [:receive])
    :sys.get_state(live)
    Map.put(context, :suspended, stream)
  end

  # A bound task that became due and is running, its message held up.
  defp running(context, name) do
    context = bound(context, name)
    stream = suspend(context, name)
    {:ok, due, _} = DateTime.from_iso8601(current(context, name)["nextRunAt"])
    context = pin(context, DateTime.add(due, 1_000, :millisecond))
    {:ok, _} = ScheduledTasks.subscribe(self())
    tick()
    await_task(context, name, &(&1["lastRunStatus"] == "running"))
    Map.put(context, :suspended, stream)
  end

  # Task `name`'s log, newest first: each entry's outcome, what started it and how it went.
  defp log(context, name) do
    {:ok, %{"deliveries" => entries}} =
      ScheduledTasks.webhook_deliveries(%{"id" => task_id(context, name)})

    Enum.map(entries, &{&1["outcome"], &1["trigger"], &1["status"]})
  end

  # The queued runs in `thread` whose prompt task `name` sent.
  defp queued_copies(context, thread, name) do
    id = task_id(context, name)
    messages = Map.new(World.entities(context, thread, "message"), &{&1["id"], &1})

    for run <- World.entities(context, thread, "run"),
        run["status"] == "queued",
        messages[run["userMessageId"]]["scheduledTaskId"] == id,
        do: run
  end

  # Task "due", posting `prompt` into the thread "scheduled".
  defp due(context, opts \\ []) do
    fields = %{
      "prompt" => opts[:prompt] || "Prompt of due",
      "threadId" => World.thread_id(context, "scheduled")
    }

    fields = if opts[:schedule], do: Map.put(fields, "schedule", opts[:schedule]), else: fields
    task(context, "due", Map.merge(fields, opts[:fields] || %{}))
  end

  # Waits for task "due"'s prompt's run in "scheduled" to be `status`; keeps its id.
  defp ended(context, status) do
    id = task_id(context, "due")
    state = World.await_state(context, "scheduled", &(scheduled_run(&1, id, status) != nil))
    Map.put(context, :ended, scheduled_run(state, id, status)["id"])
  end

  defp scheduled_run(state, task_id, status) do
    messages = HalC2.StreamState.get(state, "message")

    Enum.find(
      HalC2.StreamState.list(state, "run"),
      &(&1["status"] == status and messages[&1["userMessageId"]]["scheduledTaskId"] == task_id)
    )
  end

  defp ran?(state),
    do: Enum.any?(HalC2.StreamState.list(state, "run"), &(&1["status"] == "completed"))

  defp at!(iso) do
    {:ok, at, _} = DateTime.from_iso8601(iso)
    at
  end

  # The thread a run of `task` launched, with its entity.
  defp launched(context, task) do
    %{"title" => title, "projectId" => project} = task

    thread =
      await_launched(fn ->
        Enum.find_value(HalC2.Shell.rows(), fn
          {{_, id}, {"thread", %{"title" => ^title, "projectId" => ^project}}} -> id
          _ -> nil
        end)
      end)

    context = put_in(context, [:threads, thread], thread)
    {context, World.thread(context, thread)}
  end

  # The sidebar can list a run's thread a moment after the run is answered.
  defp await_launched(find) do
    :ok = HalC2.Shell.subscribe(self())
    await_listed(find)
  end

  defp await_listed(find) do
    case find.() do
      nil ->
        receive do
          {:hal_c2_shell, _} -> await_listed(find)
        after
          HalC2.Test.Wait.ms() -> flunk("no thread was launched")
        end

      id ->
        id
    end
  end

  # Makes "demo", a repository on its local "main", the one a scenario describes. Each
  # branch has a commit of its own, so where a worktree starts tells which it came from.
  defp repository(described, context) do
    root = World.project(context, "demo").root

    case described do
      ~s(origin's default branch is ") <> branch ->
        remote_branch(context, root, "origin", unquoted(branch))
        World.git!(root, ["remote", "set-head", "origin", unquoted(branch)])

      ~s(origin has "master" but records no default branch) ->
        remote_branch(context, root, "origin", "master")

      ~s(the only remote is "upstream", whose default branch is "develop") ->
        remote_branch(context, root, "upstream", "develop")
        World.git!(root, ~w(remote set-head upstream develop))

      ~s(there is no remote and the local branch is "master") ->
        World.git!(root, ~w(branch -m main master))

      ~s(origin has "main" and a stale local "master" exists) ->
        World.git!(root, ~w(branch -m main master))
        remote_branch(context, root, "origin", "main")

      ~s(no remote or local branch is named "main" or "master") ->
        World.git!(root, ~w(branch -m main trunk))
    end
  end

  # A remote whose one branch is a commit ahead of the checkout, with no default recorded.
  defp remote_branch(context, root, remote, branch) do
    url = Mc.tmp_dir(context.mc, remote)
    World.git!(url, ~w(init -q --bare -b none))
    World.git!(root, ["remote", "add", remote, url])
    advance_remote(root, remote, branch)
    refute File.exists?(Path.join(root, ".git/refs/remotes/#{remote}/HEAD"))
  end

  defp advance_remote(root, remote, branch) do
    tree = World.git!(root, ["rev-parse", "HEAD^{tree}"])
    message = "#{branch} #{System.unique_integer([:positive])}"
    commit = World.git!(root, ["commit-tree", tree, "-p", "HEAD", "-m", message])
    World.git!(root, ["push", "-q", "-f", remote, "#{commit}:refs/heads/#{branch}"])
    World.git!(root, ["fetch", "-q", remote])
  end

  # Runs task `name` twice, each in a worktree of its own from where `base` is by then.
  # A `base` the repository lacks is the checkout's commit.
  defp launches_from(context, name, base) do
    root = World.project(context, "demo").root

    Enum.reduce(1..2, World.worktree_setup(context), fn _run, context ->
      with [remote, branch] <- String.split(base, "/"), do: advance_remote(root, remote, branch)
      {context, thread} = launched_anew(context, name)
      path = World.await_row(thread, &is_binary(&1["worktreePath"]))["worktreePath"]
      refute path in Map.get(context, :worktrees, [])

      from =
        Enum.find_value(["refs/remotes/#{base}", "refs/heads/#{base}", "HEAD"], fn ref ->
          case System.cmd("git", ["rev-parse", "--verify", "-q", ref], cd: root) do
            {sha, 0} -> String.trim(sha)
            _ -> nil
          end
        end)

      assert World.git!(path, ~w(rev-parse HEAD)) == from
      Map.update(context, :worktrees, [path], &[path | &1])
    end)
  end

  # Runs task `name` when it is due and answers the thread that run started.
  defp launched_anew(context, name) do
    started = fn -> task_threads(context, name) end
    before = started.()
    context = run_due(context, name)
    assert %{"lastRunStatus" => "succeeded"} = current(context, name)
    {context, await_launched(fn -> List.first(started.() -- before) end)}
  end

  # The threads titled like task `name`, which its runs started.
  defp task_threads(context, name) do
    for {{_, id}, {"thread", %{"title" => title}}} <- HalC2.Shell.rows(),
        title == current(context, name)["title"],
        do: id
  end

  # The agent of "caller" runs task `name` now; its answer is the reply.
  defp run_by_agent(context, name) do
    context = caller(context, "caller", "demo")
    args = %{"taskId" => task_id(context, name)}
    Map.put(context, :reply, tool(context, "caller", "run_scheduled_task_now", args))
  end

  # A thread of `project` with a turn running, whose agent calls the MCP tools.
  defp caller(context, thread, project) do
    Mc.ensure(HalC2.Mcp)

    context =
      if (context[:threads] || %{})[thread],
        do: context,
        else: World.named_thread(context, thread, project)

    if context[:callers][thread],
      do: context,
      else:
        context |> World.running_turn(thread) |> put_in([Access.key(:callers, %{}), thread], true)
  end

  defp tool(context, thread, name, arguments) do
    case tool_result(context, thread, name, arguments) do
      %{"isError" => true, "content" => [%{"text" => text}]} -> {:error, text}
      %{"structuredContent" => result} -> {:ok, result}
    end
  end

  # The tool call's MCP result, as the agent receives it.
  defp tool_result(context, thread, name, arguments) do
    %{authorization: auth} = HalC2.Mcp.server(World.thread_id(context, thread), "codex")

    request = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => name, "arguments" => arguments}
    }

    {200, %{"result" => result}} = HalC2.Mcp.handle(auth, JSON.encode!(request))
    result
  end
end
