defmodule HalC2.ScheduledTasksFlowsTest do
  use ExUnit.Case, async: false

  alias HalC2.{Flows, ScheduledTasks, Streams}

  @moduletag :tmp_dir
  @wait 10_000

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    # The fixtures' saved runs are aimed at 2027-01-01 03:00 UTC; a wall clock
    # past that would let a tick advance them before a test reads them.
    Application.put_env(:hal_c2, :scheduled_tasks_clock, fn -> ~U[2026-06-01 00:00:00.000Z] end)

    on_exit(fn ->
      Application.delete_env(:hal_c2, :scheduled_tasks_fire)
      Application.delete_env(:hal_c2, :scheduled_tasks_clock)
    end)

    {:ok, dir: dir}
  end

  defp start_mc(dir) do
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(Streams)
    start_supervised!(ScheduledTasks)
    {:ok, _} = ScheduledTasks.subscribe(self())
    start_supervised!(Flows.Supervisor)
  end

  # The tasks the watchers were last told, once one `id` is among them: starting
  # the flows migrates and refreshes in its boot, which tells them.
  defp await_task(id, settled \\ fn _task -> true end) do
    {:ok, %{"tasks" => tasks}} = ScheduledTasks.list()

    case Enum.find(tasks, &(&1["id"] == id)) do
      %{} = task ->
        if settled.(task) do
          task
        else
          assert_receive {:hal_c2_scheduled_tasks, _, _}, @wait
          await_task(id, settled)
        end

      nil ->
        assert_receive {:hal_c2_scheduled_tasks, _, _}, @wait
        await_task(id, settled)
    end
  end

  defp send_node(id) do
    Flows.graph(Streams.state(Flows.stream_id(id))).nodes
    |> Map.values()
    |> Enum.find(&(&1["type"] == "agent.send"))
  end

  # Runs `fun` in a traced process; its result, and the config it sent the
  # node `node_id` through `Flows.update_node/1` (nil when it sent none).
  defp traced_send_update(node_id, fun) do
    update = {Flows, :update_node, 1}
    task = Task.async(fn -> receive(do: (:go -> fun.())) end)
    HalC2.Test.CallTrace.calls(update, [[:_]], task.pid)
    send(task.pid, :go)
    result = Task.await(task, @wait)
    HalC2.Test.CallTrace.delivered(task.pid)
    {result, sent_config(task.pid, node_id, nil)}
  end

  defp sent_config(pid, node_id, sent) do
    receive do
      {:trace, ^pid, :call, {Flows, :update_node, [%{"nodeId" => ^node_id} = input]}} ->
        sent_config(pid, node_id, input["config"])

      {:trace, ^pid, :call, _} ->
        sent_config(pid, node_id, sent)
    after
      0 -> sent
    end
  end

  defp schedule_node(id) do
    Flows.graph(Streams.state(Flows.stream_id(id))).nodes
    |> Map.values()
    |> Enum.sort_by(&{&1["position"]["y"], &1["position"]["x"], &1["id"]})
    |> Enum.find(&(&1["type"] == "trigger.schedule"))
  end

  defp await_flow_tasks(flow_id, count) do
    records = Enum.filter(ScheduledTasks.flow_tasks(), &(&1["flow"]["flowId"] == flow_id))

    if length(records) >= count do
      records
    else
      assert_receive {:hal_c2_scheduled_tasks, _, _}, @wait
      await_flow_tasks(flow_id, count)
    end
  end

  # A migrated task's timer record, once its flow's arming has finished its
  # move and the flows' boot that made it has finished too: the boot goes on
  # to finish interrupted moves, start the flows that are on and prune timer
  # records, so a test that changes the task before it ends races it.
  defp await_unmarked do
    :ok = await_boot()

    case Enum.find(ScheduledTasks.flow_tasks(), &Map.has_key?(&1, "flowEnablePending")) do
      nil ->
        :ok

      _record ->
        assert_receive {:hal_c2_scheduled_tasks, _, _}, @wait
        await_unmarked()
    end
  end

  # `HalC2.Flows.Boot` runs `Flows.boot/0` in its `handle_continue/2` and
  # answers a system message only after it, so its state comes back once the
  # boot has returned.
  defp await_boot do
    {_, pid, _, _} =
      Flows.Supervisor
      |> Supervisor.which_children()
      |> List.keyfind({Flows.Boot, :start}, 0)

    _ = :sys.get_state(pid, @wait)
    :ok
  end

  defp saved_task(overrides) do
    Map.merge(
      %{
        "id" => "old-1",
        "title" => "Nightly",
        "prompt" => "check sentry",
        "enabled" => true,
        "schedule" => %{"type" => "fixed_time", "timeOfDay" => "03:00", "weekdays" => [1, 2]},
        "projectId" => "p1",
        "threadId" => "th-1",
        "workspaceStrategy" => %{"type" => "root"},
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "createdBy" => "user",
        "creationSource" => "web",
        "createdAt" => "2026-01-01T00:00:00.000Z",
        "updatedAt" => "2026-01-02T00:00:00.000Z",
        "nextRunAt" => "2027-01-01T03:00:00.000Z",
        "lastRunAt" => "2026-01-02T03:00:00.000Z",
        "lastRunStatus" => "succeeded",
        "lastRunError" => nil,
        "runCount" => 4
      },
      overrides
    )
  end

  test "tasks saved before they were flows become flows, keeping their next run and history",
       %{dir: dir} do
    paused =
      saved_task(%{
        "id" => "old-2",
        "title" => "Paused",
        "enabled" => false,
        "schedule" => %{"type" => "interval", "everyMs" => 3_600_000},
        "threadId" => nil,
        "nextRunAt" => nil,
        "runCount" => 7
      })

    path = Path.join(HalC2.Paths.data_dir(), "scheduled-tasks.json")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, JSON.encode!([saved_task(%{}), paused]))

    start_mc(dir)

    task = await_task("old-1", &(&1["nextRunAt"] == "2027-01-01T03:00:00.000Z"))

    assert %{
             "title" => "Nightly",
             "prompt" => "check sentry",
             "enabled" => true,
             "schedule" => %{
               "type" => "fixed_time",
               "timeOfDay" => "03:00",
               "weekdays" => [1, 2]
             },
             "projectId" => "p1",
             "threadId" => "th-1",
             "modelSelection" => %{"instanceId" => "codex", "model" => "gpt"},
             "createdAt" => "2026-01-01T00:00:00.000Z",
             "nextRunAt" => "2027-01-01T03:00:00.000Z",
             "lastRunStatus" => "succeeded",
             "runCount" => 4
           } = task

    assert %{"enabled" => false, "nextRunAt" => nil, "runCount" => 7} =
             await_task("old-2", &(&1["runCount"] == 7))

    # The converted record alone does not prove arming finished (the view
    # already reads enabled from its pending marker); wait for the marker
    # to clear before reading the flow's own state.
    :ok = await_unmarked()

    # The flow is the task: same id, a schedule feeding its prompt sender.
    assert %{"name" => "Nightly", "enabled" => true} = Flows.get("old-1")
    graph = Flows.graph(Streams.state(Flows.stream_id("old-1")))

    assert [%{"type" => "trigger.schedule"}, %{"type" => "agent.send"}] =
             graph.nodes
             |> Map.values()
             |> Enum.sort_by(& &1["position"]["x"])

    assert map_size(graph.edges) == 1
    assert ScheduledTasks.prompt_tasks() == []

    # And it does not move again on a second boot.
    assert :ok = Flows.migrate_scheduled_tasks()
    assert %{"runCount" => 4, "nextRunAt" => "2027-01-01T03:00:00.000Z"} = await_task("old-1")
  end

  test "an enabled task never shows as paused while it becomes a flow", %{dir: dir} do
    path = Path.join(HalC2.Paths.data_dir(), "scheduled-tasks.json")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, JSON.encode!([saved_task(%{})]))

    start_mc(dir)

    # Every list the watchers are told, until the move has armed the flow.
    shown =
      Stream.repeatedly(fn ->
        assert_receive {:hal_c2_scheduled_tasks, _, tasks}, @wait
        {Enum.find(tasks, &(&1["id"] == "old-1")), ScheduledTasks.flow_tasks()}
      end)
      |> Enum.reduce_while([], fn {task, records}, seen ->
        seen = [task | seen]
        armed? = records != [] and not Enum.any?(records, & &1["flowEnablePending"])
        if armed? and task["enabled"] == true, do: {:halt, seen}, else: {:cont, seen}
      end)

    # Empty frames are allowed only before the task first appears; from
    # then on, every frame until arming completes holds it, enabled.
    frames = shown |> Enum.reverse() |> Enum.drop_while(&is_nil/1)
    assert [%{"enabled" => true} | _] = frames
    assert Enum.all?(frames, &match?(%{"enabled" => true}, &1))
  end

  test "saving a task makes its flow, and the view reads it back", %{dir: dir} do
    start_mc(dir)
    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _, _ -> {:ok, %{}} end)

    {:ok, %{"task" => task}} =
      ScheduledTasks.upsert(%{
        "id" => "t1",
        "title" => "Hourly",
        "prompt" => "go",
        "enabled" => true,
        "schedule" => %{"type" => "interval", "everyMs" => 90_000},
        "projectId" => "p1",
        "threadId" => "th-9",
        "workspaceStrategy" => %{"type" => "root"},
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt"},
        "runtimeMode" => "auto",
        "interactionMode" => "default"
      })

    assert %{
             "id" => "t1",
             "schedule" => %{"type" => "interval", "everyMs" => 90_000},
             "lastRunStatus" => "never",
             "nextRunAt" => next
           } = task

    assert is_binary(next)
    assert %{"name" => "Hourly", "enabled" => true} = Flows.get("t1")

    # A run is recorded on the task through its timer record.
    assert {:ok, %{"task" => %{"lastRunStatus" => "succeeded", "runCount" => 1}}} =
             ScheduledTasks.run_now(%{"id" => "t1"})

    # Editing without touching the schedule keeps the pending run.
    {:ok, %{"task" => edited}} =
      ScheduledTasks.upsert(%{
        "id" => "t1",
        "title" => "Hourly",
        "prompt" => "go again",
        "enabled" => true,
        "schedule" => %{"type" => "interval", "everyMs" => 90_000},
        "projectId" => "p1",
        "threadId" => "th-9"
      })

    assert %{"prompt" => "go again", "nextRunAt" => ^next, "runCount" => 1} = edited

    # Pausing keeps the history, and the flow being off is the pause.
    assert {:ok, %{"task" => %{"enabled" => false, "nextRunAt" => nil, "runCount" => 1}}} =
             ScheduledTasks.set_enabled(%{"id" => "t1", "enabled" => false})

    assert Flows.get("t1")["enabled"] == false

    # A change of schedule is the trigger node's, read back in the task's shape.
    {:ok, %{"task" => moved}} =
      ScheduledTasks.upsert(%{
        "id" => "t1",
        "title" => "Hourly",
        "prompt" => "go again",
        "enabled" => true,
        "schedule" => %{"type" => "fixed_time", "timeOfDay" => "09:30", "weekdays" => [1]},
        "projectId" => "p1",
        "threadId" => "th-9"
      })

    assert %{
             "schedule" => %{"type" => "fixed_time", "timeOfDay" => "09:30", "weekdays" => [1]},
             "nextRunAt" => moved_next
           } = moved

    assert is_binary(moved_next) and moved_next != next

    assert {:ok, %{"id" => "t1"}} = ScheduledTasks.delete(%{"id" => "t1"})
    assert Flows.get("t1") == nil
    assert {:ok, %{"tasks" => []}} = ScheduledTasks.list()
  end

  test "a move stopped between the record's conversion and the flow turning on is finished, not paused",
       %{dir: dir} do
    path = Path.join(HalC2.Paths.data_dir(), "scheduled-tasks.json")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, JSON.encode!([saved_task(%{})]))

    start_mc(dir)

    assert %{"enabled" => true, "runCount" => 4} =
             await_task("old-1", &(&1["enabled"] and &1["runCount"] == 4))

    :ok = await_unmarked()

    # A task paused since its move stays paused when the move is re-run.
    assert {:ok, _} = Flows.set_enabled("old-1", false)
    assert :ok = Flows.migrate_scheduled_tasks()
    assert Flows.get("old-1")["enabled"] == false

    # The interrupted move, as the next start finds it: the record already
    # converted and still enabled, marked as awaiting its flow, and the flow
    # never turned on.
    :ok = stop_supervised(ScheduledTasks)
    records = path |> File.read!() |> JSON.decode!()

    records =
      Enum.map(records, fn
        %{"flow" => %{"flowId" => "old-1"}} = record ->
          Map.merge(record, %{
            "enabled" => true,
            "flowEnablePending" => true,
            "nextRunAt" => "2027-01-01T03:00:00.000Z"
          })

        record ->
          record
      end)

    File.write!(path, JSON.encode!(records))
    start_supervised!(ScheduledTasks)
    {:ok, _} = ScheduledTasks.subscribe(self())

    # Booting again finishes the move instead of pruning the record off.
    assert :ok = Flows.boot()

    assert %{
             "enabled" => true,
             "prompt" => "check sentry",
             "nextRunAt" => "2027-01-01T03:00:00.000Z",
             "runCount" => 4
           } = await_task("old-1", & &1["enabled"])

    assert Flows.get("old-1")["enabled"] == true
    :ok = await_unmarked()
  end

  test "a task's sending node cannot be edited empty of prompt or project, and an invalid flow leaves the view",
       %{dir: dir} do
    start_mc(dir)

    save = fn id, prompt ->
      ScheduledTasks.upsert(%{
        "id" => id,
        "title" => "Task #{id}",
        "prompt" => prompt,
        "enabled" => false,
        "schedule" => %{"type" => "interval", "everyMs" => 90_000},
        "projectId" => "p1",
        "threadId" => nil,
        "workspaceStrategy" => %{"type" => "root"},
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt"},
        "runtimeMode" => "auto",
        "interactionMode" => "default"
      })
    end

    assert {:ok, _} = save.("t1", "go")
    assert {:ok, _} = save.("t2", "stay")
    send = send_node("t1")

    edit = fn config ->
      Flows.update_node(%{"flowId" => "t1", "nodeId" => send["id"], "config" => config})
    end

    assert {:error, message} = edit.(%{"prompt" => ""})
    assert message =~ "prompt"
    assert {:error, _} = edit.(%{"prompt" => "  "})
    assert {:error, message} = edit.(%{"projectId" => nil})
    assert message =~ "project"
    assert {:error, _} = edit.(%{"projectId" => ""})

    assert {:ok, %{"tasks" => tasks}} = ScheduledTasks.list()
    assert %{"prompt" => "go", "projectId" => "p1"} = Enum.find(tasks, &(&1["id"] == "t1"))

    # A node written past the editor (saved before the refusal, or by
    # nobody's editor) still cannot break the frame for every client: its
    # flow is left out, and the other task lists.
    Streams.transact(Flows.stream_id("t1"), :flow, fn state ->
      node = Flows.graph(state).nodes[send["id"]]
      next = Map.put(node, "config", Map.put(node["config"], "prompt", ""))
      {[{"flowNode", send["id"], HalC2.Patch.diff(node, next)}], :ok}
    end)

    assert {:ok, %{"tasks" => [%{"id" => "t2"}]}} = ScheduledTasks.list()

    # Writing a prompt back repairs it.
    assert {:ok, _} = edit.(%{"prompt" => "go"})
    assert {:ok, %{"tasks" => tasks}} = ScheduledTasks.list()
    assert [%{"id" => "t1"}, %{"id" => "t2"}] = Enum.sort_by(tasks, & &1["id"])
  end

  test "a save without a prompt or project is refused with why, and changes nothing",
       %{dir: dir} do
    start_mc(dir)
    task = %{"title" => "Nightly", "prompt" => "go", "projectId" => "p1"}

    assert {:error, %{"message" => "A scheduled task needs a project" <> _}} =
             ScheduledTasks.upsert(Map.delete(task, "projectId"))

    assert Flows.list() == []

    {:ok, %{"task" => %{"id" => id}}} = ScheduledTasks.upsert(task)

    assert {:error, %{"message" => "A scheduled task needs a prompt" <> _}} =
             ScheduledTasks.upsert(%{"id" => id, "prompt" => " "})

    assert {:ok, %{"tasks" => [%{"id" => ^id, "prompt" => "go"}]}} = ScheduledTasks.list()
  end

  test "a flow that is no task changes without telling the scheduled tasks' watchers",
       %{dir: dir} do
    flows = start_mc(dir)
    # Wait the flows' boot out, run the timer's continue to its end, then
    # let a real task's own telling land and flush what startup told. A
    # startup refresh still in flight after that cannot be mistaken for
    # the rename's doing: the save bumped the view's generation, so a
    # snapshot taken before it is answered stale, and a retaken one that
    # changes nothing tells nobody. What is refuted below can only be
    # the rename's.
    for {{HalC2.Flows.Boot, :start}, boot, _, _} <- Supervisor.which_children(flows),
        do: :sys.get_state(boot)

    _ = :sys.get_state(ScheduledTasks)

    {:ok, %{"task" => %{"id" => task_id}}} =
      ScheduledTasks.upsert(%{"title" => "Nightly", "prompt" => "go", "projectId" => "p1"})

    assert_received {:hal_c2_scheduled_tasks, _, [%{"title" => "Nightly"}]}
    _ = :sys.get_state(ScheduledTasks)
    flush_told()

    {:ok, _} = Flows.create("Not a task", "f-other")
    Flows.rename("f-other", "Still not a task")
    refute_received {:hal_c2_scheduled_tasks, _, _}

    # A real task's change still tells them.
    Flows.rename(task_id, "Nightly renamed")
    assert_received {:hal_c2_scheduled_tasks, _, [%{"title" => "Nightly renamed"}]}
  end

  # Regression: a task resumed whose flow could not start answered as resumed,
  # and nothing said why it did not run.
  test "a task resumed whose flow cannot start says why until it starts", %{dir: dir} do
    start_mc(dir)
    on_exit(fn -> Application.delete_env(:hal_c2, :streams_hook) end)

    {:ok, _} =
      ScheduledTasks.upsert(%{
        "id" => "t1",
        "title" => "Hourly",
        "prompt" => "go",
        "enabled" => false,
        "schedule" => %{"type" => "interval", "everyMs" => 90_000},
        "projectId" => "p1"
      })

    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :fail, [Flows.stream_id("t1")]})

    assert {:ok, %{"task" => %{"enabled" => true, "triggerError" => message}}} =
             ScheduledTasks.set_enabled(%{"id" => "t1", "enabled" => true})

    assert message =~ "could not start"

    # The GitHub poller starts it again each round, and clears it once it does.
    Application.delete_env(:hal_c2, :streams_hook)
    :ok = HalC2.Flows.GitHubPoll.poll_now()
    refute Map.has_key?(await_task("t1", &(not Map.has_key?(&1, "triggerError"))), "triggerError")
  end

  # A flow's Live fails as it starts; the rest of the MC reads the flow as ever.
  @doc false
  def fail(stream, :ensured, stream) do
    if Process.get(:"$initial_call") == {HalC2.Flows.Live, :init, 1},
      do: raise("the flow's stream is not there"),
      else: :ok
  end

  def fail(_stream, _stage, _stream_id), do: :ok

  # Regression: the watchers were told a resumed task before its flow failed to
  # start, and never told why, nor when the poller started it.
  test "a resumed task's watchers are told why its flow cannot start, and when it starts",
       %{dir: dir} do
    start_mc(dir)
    on_exit(fn -> Application.delete_env(:hal_c2, :streams_hook) end)

    {:ok, _} =
      ScheduledTasks.upsert(%{
        "id" => "t1",
        "title" => "Hourly",
        "prompt" => "go",
        "enabled" => false,
        "schedule" => %{"type" => "interval", "everyMs" => 90_000},
        "projectId" => "p1"
      })

    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :fail, [Flows.stream_id("t1")]})
    {:ok, _} = ScheduledTasks.set_enabled(%{"id" => "t1", "enabled" => true})
    assert await_told("t1", &is_binary(&1["triggerError"]))["triggerError"] =~ "could not start"

    Application.delete_env(:hal_c2, :streams_hook)
    :ok = HalC2.Flows.GitHubPoll.poll_now()
    await_told("t1", &(&1["triggerError"] == nil))
  end

  # Regression: a flow turned off whose Live could not start kept its timer on.
  test "a task paused whose flow cannot start has its timer turned off", %{dir: dir} do
    start_mc(dir)
    on_exit(fn -> Application.delete_env(:hal_c2, :streams_hook) end)

    {:ok, _} =
      ScheduledTasks.upsert(%{
        "id" => "t1",
        "title" => "Hourly",
        "prompt" => "go",
        "enabled" => true,
        "schedule" => %{"type" => "interval", "everyMs" => 90_000},
        "projectId" => "p1"
      })

    assert [%{"enabled" => true}] = await_flow_tasks("t1", 1)
    [{live, _}] = Registry.lookup(HalC2.Flows.Registry, "t1")
    ref = Process.monitor(live)
    Process.exit(live, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}

    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :fail, [Flows.stream_id("t1")]})
    {:ok, _} = Flows.set_enabled("t1", false)

    assert [%{"enabled" => false}] =
             Enum.filter(ScheduledTasks.flow_tasks(), &(&1["flow"]["flowId"] == "t1"))
  end

  # Regression: a sync whose Live could not start read its flow off, and turned off
  # the timers of the flow a turning on had armed since.
  test "a failed sync of a flow turned off leaves on the timers of one turned on since",
       %{dir: dir} do
    start_mc(dir)
    on_exit(fn -> Application.delete_env(:hal_c2, :streams_hook) end)

    {:ok, _} =
      ScheduledTasks.upsert(%{
        "id" => "t1",
        "title" => "Hourly",
        "prompt" => "go",
        "enabled" => true,
        "schedule" => %{"type" => "interval", "everyMs" => 90_000},
        "projectId" => "p1"
      })

    assert [%{"enabled" => true}] = await_flow_tasks("t1", 1)
    {:ok, _} = Flows.set_enabled("t1", false)
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :fail, [Flows.stream_id("t1")]})

    # The sync reads the flow off, and waits there while it is turned on.
    index = Streams.ensure(Flows.index())
    :ok = :sys.suspend(index)
    sync = Task.async(fn -> receive(do: (:go -> Flows.Live.sync("t1"))) end)
    :erlang.trace(sync.pid, true, [:send])
    send(sync.pid, :go)
    assert_receive {:trace, _, :send, {:"$gen_call", _, _}, ^index}, @wait
    true = :erlang.suspend_process(sync.pid)
    :erlang.trace(sync.pid, false, [:send])
    :ok = :sys.resume(index)

    Application.delete_env(:hal_c2, :streams_hook)
    {:ok, %{"enabled" => true}} = Flows.set_enabled("t1", true)
    assert [%{"enabled" => true}] = await_flow_tasks("t1", 1)

    true = :erlang.resume_process(sync.pid)
    Task.await(sync, @wait)

    assert [%{"enabled" => true}] =
             Enum.filter(ScheduledTasks.flow_tasks(), &(&1["flow"]["flowId"] == "t1"))
  end

  # The task `id` as the watchers were next told it, once `settled`, without asking
  # for the list.
  defp await_told(id, settled) do
    assert_receive {:hal_c2_scheduled_tasks, _, tasks}, @wait

    case Enum.find(tasks, &(&1["id"] == id)) do
      %{} = task -> if settled.(task), do: task, else: await_told(id, settled)
      nil -> await_told(id, settled)
    end
  end

  test "a paused task's watchers are never told it has a next run", %{dir: dir} do
    flows = start_mc(dir)

    for {{HalC2.Flows.Boot, :start}, boot, _, _} <- Supervisor.which_children(flows),
        do: :sys.get_state(boot)

    _ = :sys.get_state(ScheduledTasks)
    flush_told()

    # A paused task's record is made turned on and then turned off, inside
    # the save: every telling it causes is in this mailbox once it returns.
    {:ok, %{"task" => %{"id" => id}}} =
      ScheduledTasks.upsert(%{
        "title" => "Paused",
        "prompt" => "go",
        "projectId" => "p1",
        "enabled" => false,
        "schedule" => %{"type" => "interval", "everyMs" => 3_600_000}
      })

    told = told_tasks()
    assert told != []

    for tasks <- told,
        task <- tasks,
        task["id"] == id,
        task["enabled"] == false,
        do: assert(task["nextRunAt"] == nil, "told a paused task's next run: #{inspect(task)}")
  end

  test "a whole-view snapshot taken before a save neither drops the saved task nor tells the watchers",
       %{dir: dir} do
    start_mc(dir)

    # The startup refresh's snapshot, as its worker took it: the view and
    # its generation before the task below is saved.
    generation = GenServer.call(ScheduledTasks, :view_generation)
    snapshot = :sys.get_state(ScheduledTasks).view

    {:ok, %{"task" => %{"id" => task_id}}} =
      ScheduledTasks.upsert(%{"title" => "Nightly", "prompt" => "go", "projectId" => "p1"})

    assert_received {:hal_c2_scheduled_tasks, _, [%{"id" => ^task_id}]}
    _ = :sys.get_state(ScheduledTasks)
    flush_told()

    # Submitted after the save, as the worker's would be: stale, silent,
    # and the saved task stays in what a watcher is answered with.
    assert :stale = GenServer.call(ScheduledTasks, {:refresh_view, generation, snapshot})
    refute_received {:hal_c2_scheduled_tasks, _, _}
    assert {:ok, [%{"id" => ^task_id, "title" => "Nightly"}]} = ScheduledTasks.subscribe(self())

    # A fresh snapshot that changes nothing is applied silently too, by
    # hand and through the startup path itself.
    generation = GenServer.call(ScheduledTasks, :view_generation)
    snapshot = :sys.get_state(ScheduledTasks).view
    assert :ok = GenServer.call(ScheduledTasks, {:refresh_view, generation, snapshot})
    assert :ok = ScheduledTasks.refresh_all()
    refute_received {:hal_c2_scheduled_tasks, _, _}
  end

  test "editing a task-backed schedule's minutes changes its cadence, and a bad time of day is refused",
       %{dir: dir} do
    start_mc(dir)

    {:ok, %{"task" => %{"id" => "t1"}}} =
      ScheduledTasks.upsert(%{
        "id" => "t1",
        "title" => "Quarterly",
        "prompt" => "go",
        "enabled" => true,
        "schedule" => %{"type" => "interval", "everyMs" => 900_000},
        "projectId" => "p1"
      })

    schedule = schedule_node("t1")
    # The pair a task save writes: editing only the minutes must not leave
    # the stale millisecond count (900_000) in charge.
    assert %{"everyMs" => 900_000, "everyMinutes" => 15.0} = schedule["config"]

    edit = fn config ->
      Flows.update_node(%{"flowId" => "t1", "nodeId" => schedule["id"], "config" => config})
    end

    assert {:ok, _} = edit.(%{"everyMinutes" => 30})

    assert %{"schedule" => %{"type" => "interval", "everyMs" => 1_800_000}} =
             await_task(
               "t1",
               &(&1["schedule"] == %{"type" => "interval", "everyMs" => 1_800_000})
             )

    # A millisecond-only edit still wins, and refreshes the minutes beside it.
    assert {:ok, _} = edit.(%{"everyMs" => 120_000})

    assert %{"schedule" => %{"type" => "interval", "everyMs" => 120_000}} =
             await_task("t1", &(&1["schedule"] == %{"type" => "interval", "everyMs" => 120_000}))

    assert schedule_node("t1")["config"]["everyMinutes"] == 2.0

    assert {:error, message} = edit.(%{"timeOfDay" => "25:00"})
    assert message =~ "HH:MM"

    assert {:error, _} =
             Flows.add_node(%{
               "flowId" => "t1",
               "type" => "trigger.schedule",
               "position" => %{"x" => 0, "y" => 200},
               "config" => %{"timeOfDay" => "25:00"}
             })

    assert {:ok, _} = edit.(%{"timeOfDay" => "09:30", "weekdays" => [1]})
  end

  test "a new or changed interval under a minute is refused at save, not silently unarmed",
       %{dir: dir} do
    start_mc(dir)

    {:ok, %{"task" => %{"id" => "t1"}}} =
      ScheduledTasks.upsert(%{
        "id" => "t1",
        "title" => "Quarterly",
        "prompt" => "go",
        "enabled" => true,
        "schedule" => %{"type" => "interval", "everyMs" => 900_000},
        "projectId" => "p1"
      })

    schedule = schedule_node("t1")

    edit = fn config ->
      Flows.update_node(%{"flowId" => "t1", "nodeId" => schedule["id"], "config" => config})
    end

    assert {:error, message} = edit.(%{"everyMs" => 30_000})
    assert message =~ "at least a minute"

    assert {:error, _} =
             Flows.add_node(%{
               "flowId" => "t1",
               "type" => "trigger.schedule",
               "position" => %{"x" => 0, "y" => 200},
               "config" => %{"everyMs" => 30_000}
             })

    # Nothing was saved over the armed schedule.
    assert %{"schedule" => %{"type" => "interval", "everyMs" => 900_000}} =
             await_task("t1", &(&1["schedule"] == %{"type" => "interval", "everyMs" => 900_000}))

    [timer] = await_flow_tasks("t1", 1)
    assert timer["schedule"] == %{"type" => "interval", "everyMs" => 900_000}
  end

  test "an unchanged legacy interval under a minute still saves in the editor; a changed one is refused",
       %{dir: dir} do
    legacy =
      saved_task(%{
        "id" => "old-legacy",
        "schedule" => %{"type" => "interval", "everyMs" => 10_000},
        "nextRunAt" => "2026-06-01T00:01:00.000Z"
      })

    path = Path.join(HalC2.Paths.data_dir(), "scheduled-tasks.json")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, JSON.encode!([legacy]))

    start_mc(dir)

    assert %{"enabled" => true, "schedule" => %{"everyMs" => 10_000}} =
             await_task("old-legacy", & &1["enabled"])

    :ok = await_unmarked()
    schedule = schedule_node("old-legacy")

    edit = fn config ->
      Flows.update_node(%{
        "flowId" => "old-legacy",
        "nodeId" => schedule["id"],
        "config" => config
      })
    end

    assert {:ok, _} = edit.(%{"everyMs" => 10_000})
    assert {:error, message} = edit.(%{"everyMs" => 20_000})
    assert message =~ "at least a minute"

    assert %{"schedule" => %{"type" => "interval", "everyMs" => 10_000}} =
             await_task("old-legacy")
  end

  # Fails writes to the flows index stream so `Flows.set_enabled/2` fails mid-boot.
  @doc false
  def fail_index(index, :append_change, index), do: raise("disk full")
  def fail_index(_index, _stage, _stream_id), do: :ok

  # Regression: if turning an interrupted move's flow back on failed during boot,
  # `prune_timer_records/0` in the same boot saw the flow off and disabled the timer
  # record, so the next boot left the migrated task paused.
  test "a boot whose interrupted move cannot turn its flow on keeps the record enabled for the next boot",
       %{dir: dir} do
    start_mc(dir)
    on_exit(fn -> Application.delete_env(:hal_c2, :store_hook) end)

    # Create a scheduled task, pause it, then restore its timer record into the
    # interrupted-move state (flow off, timer record enabled + flowEnablePending).
    {:ok, _} =
      ScheduledTasks.upsert(%{
        "id" => "old-1",
        "title" => "Nightly",
        "prompt" => "check sentry",
        "enabled" => true,
        "schedule" => %{"type" => "fixed_time", "timeOfDay" => "03:00", "weekdays" => [1, 2]},
        "projectId" => "p1"
      })

    {:ok, _} = ScheduledTasks.set_enabled(%{"id" => "old-1", "enabled" => false})
    assert %{"enabled" => false} = Flows.get("old-1")

    [timer] = Enum.filter(ScheduledTasks.flow_tasks(), &(&1["flow"]["flowId"] == "old-1"))
    timer_id = timer["id"]

    # Also keep an ordinary paused flow whose timer record was left enabled (not pending),
    # to confirm boot pruning still turns non-pending records off.
    {:ok, _} =
      ScheduledTasks.upsert(%{
        "id" => "paused-1",
        "title" => "Paused",
        "prompt" => "nope",
        "enabled" => false,
        "schedule" => %{"type" => "interval", "everyMs" => 90_000},
        "projectId" => "p1"
      })

    [%{"id" => paused_timer_id}] =
      Enum.filter(ScheduledTasks.flow_tasks(), &(&1["flow"]["flowId"] == "paused-1"))

    # Rewrite scheduled-tasks.json directly and restart ScheduledTasks so both records
    # load from disk as they would on a real boot.
    stop_supervised!(ScheduledTasks)
    path = Path.join(HalC2.Paths.data_dir(), "scheduled-tasks.json")
    saved = path |> File.read!() |> JSON.decode!()

    updated =
      Enum.map(saved, fn
        %{"id" => ^timer_id} = record ->
          Map.merge(record, %{
            "enabled" => true,
            "flowEnablePending" => true,
            "nextRunAt" => "2027-01-01T03:00:00.000Z",
            "runCount" => 4
          })

        %{"id" => ^paused_timer_id} = record ->
          Map.merge(record, %{"enabled" => true, "nextRunAt" => "2027-01-01T04:00:00.000Z"})

        record ->
          record
      end)

    File.write!(path, JSON.encode!(updated))
    start_supervised!(ScheduledTasks)
    {:ok, _} = ScheduledTasks.subscribe(self())

    # Boot while writes to the flows index fail: `finish_interrupted_moves/0` logs and
    # leaves the flow off, and `prune_timer_records/0` must keep the pending record enabled
    # while still turning off the non-pending paused flow's timer record.
    Application.put_env(:hal_c2, :store_hook, {__MODULE__, :fail_index, [Flows.index()]})
    :ok = Flows.boot()
    Application.delete_env(:hal_c2, :store_hook)

    assert %{"enabled" => false} = Flows.get("old-1")

    assert [
             %{
               "id" => ^timer_id,
               "enabled" => true,
               "flowEnablePending" => true,
               "nextRunAt" => "2027-01-01T03:00:00.000Z",
               "runCount" => 4
             }
           ] = Enum.filter(ScheduledTasks.flow_tasks(), &(&1["flow"]["flowId"] == "old-1"))

    assert [%{"enabled" => false, "nextRunAt" => nil}] =
             Enum.filter(ScheduledTasks.flow_tasks(), &(&1["flow"]["flowId"] == "paused-1"))

    # Even a stale `prune_disable/1` call targeting the pending record leaves it on.
    assert {:ok, %{"task" => %{"enabled" => true, "flowEnablePending" => true}}} =
             ScheduledTasks.prune_disable(timer_id)

    # The next boot (store healthy again) finishes turning the flow on and clears the mark,
    # preserving `nextRunAt` and `runCount`.
    :ok = Flows.boot()
    :ok = await_unmarked()

    assert %{"enabled" => true} = Flows.get("old-1")

    assert %{
             "enabled" => true,
             "nextRunAt" => "2027-01-01T03:00:00.000Z",
             "runCount" => 4
           } = await_task("old-1", &(&1["enabled"] == true))
  end

  test "concurrent saves of one task do not write each other's fields back", %{dir: dir} do
    start_mc(dir)

    {:ok, %{"task" => %{"id" => "t1"}}} =
      ScheduledTasks.upsert(%{
        "id" => "t1",
        "title" => "Shared",
        "prompt" => "start",
        "enabled" => false,
        "schedule" => %{"type" => "interval", "everyMs" => 900_000},
        "projectId" => "p1"
      })

    await_task("t1")

    # Each save changes one field the others leave out, so each takes the
    # rest from the task it read: released together, every one of them
    # must still land.
    saves = [
      %{"prompt" => "new prompt"},
      %{"runtimeMode" => "full-access"},
      %{"interactionMode" => "default"},
      %{"workspaceStrategy" => %{"type" => "root"}},
      %{"modelSelection" => %{"instanceId" => "codex", "model" => "gpt"}}
    ]

    test = self()

    tasks =
      for save <- saves do
        Task.async(fn ->
          send(test, {:ready, self()})

          receive do
            :go -> ScheduledTasks.upsert(Map.put(save, "id", "t1"))
          end
        end)
      end

    for _ <- saves, do: assert_receive({:ready, _pid}, @wait)
    for task <- tasks, do: send(task.pid, :go)
    for task <- tasks, do: assert({:ok, %{"task" => _}} = Task.await(task, @wait))

    assert %{
             "prompt" => "new prompt",
             "runtimeMode" => "full-access",
             "interactionMode" => "default",
             "workspaceStrategy" => %{"type" => "root"},
             "modelSelection" => %{"instanceId" => "codex", "model" => "gpt"}
           } = await_task("t1")
  end

  test "a flow-editor prompt edit survives a partial save that changes something else",
       %{dir: dir} do
    start_mc(dir)

    {:ok, %{"task" => %{"id" => "t1"}}} =
      ScheduledTasks.upsert(%{
        "id" => "t1",
        "title" => "Edited",
        "prompt" => "old prompt",
        "enabled" => false,
        "schedule" => %{"type" => "interval", "everyMs" => 900_000},
        "projectId" => "p1",
        "threadId" => "th-1",
        "workspaceStrategy" => %{"type" => "root"},
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt"},
        "runtimeMode" => "auto",
        "interactionMode" => "default",
        "createdBy" => "agent"
      })

    send = send_node("t1")

    # The flow editor changes the prompt on the node itself.
    assert {:ok, _} =
             Flows.update_node(%{
               "flowId" => "t1",
               "nodeId" => send["id"],
               "config" => %{"prompt" => "new prompt"}
             })

    # A save that carries no prompt sends the node only what it carries
    # (`runtimeMode`, the binding, the title), merged into the node's
    # current config by `Flows.update_node/1`: had it sent the full
    # config its read of the task held, a prompt edited between that
    # read and this write would be written back. No hook opens that
    # window, so what the save sends is read off a trace of it.
    {result, sent} =
      traced_send_update(send["id"], fn ->
        ScheduledTasks.upsert(%{
          "id" => "t1",
          "runtimeMode" => "full-access",
          "threadId" => "th-1"
        })
      end)

    assert {:ok, %{"task" => task}} = result
    assert Enum.sort(Map.keys(sent)) == ["runtimeMode", "threadId", "title"]

    assert %{
             "prompt" => "new prompt",
             "runtimeMode" => "full-access",
             "projectId" => "p1",
             "threadId" => "th-1",
             "workspaceStrategy" => %{"type" => "root"},
             "modelSelection" => %{"instanceId" => "codex", "model" => "gpt"},
             "interactionMode" => "default",
             "createdBy" => "agent"
           } = task

    assert send_node("t1")["config"]["prompt"] == "new prompt"
  end

  test "a plain partial save keeps unchanged fields, and one without a threadId unbinds",
       %{dir: dir} do
    start_mc(dir)

    {:ok, %{"task" => %{"id" => "t1"}}} =
      ScheduledTasks.upsert(%{
        "id" => "t1",
        "title" => "Partial",
        "prompt" => "start",
        "enabled" => false,
        "schedule" => %{"type" => "interval", "everyMs" => 900_000},
        "projectId" => "p1",
        "threadId" => "th-1",
        "workspaceStrategy" => %{"type" => "root"},
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt"},
        "runtimeMode" => "auto",
        "interactionMode" => "default"
      })

    assert {:ok, %{"task" => task}} =
             ScheduledTasks.upsert(%{"id" => "t1", "prompt" => "changed", "threadId" => "th-1"})

    assert %{
             "title" => "Partial",
             "prompt" => "changed",
             "enabled" => false,
             "schedule" => %{"type" => "interval", "everyMs" => 900_000},
             "projectId" => "p1",
             "threadId" => "th-1",
             "workspaceStrategy" => %{"type" => "root"},
             "modelSelection" => %{"instanceId" => "codex", "model" => "gpt"},
             "runtimeMode" => "auto",
             "interactionMode" => "default"
           } = task

    # No threadId in the save at all: the binding goes, the rest stays.
    assert {:ok, %{"task" => %{"prompt" => "changed", "threadId" => nil}}} =
             ScheduledTasks.upsert(%{"id" => "t1"})

    refute Map.has_key?(send_node("t1")["config"], "threadId")
  end

  test "a removal the view does not hold yet stales a snapshot taken before it", %{dir: dir} do
    start_mc(dir)

    {:ok, %{"task" => %{"id" => "t1"}}} =
      ScheduledTasks.upsert(%{
        "id" => "t1",
        "title" => "Kept",
        "prompt" => "go",
        "enabled" => false,
        "schedule" => %{"type" => "interval", "everyMs" => 900_000},
        "projectId" => "p1"
      })

    await_task("t1")

    # A snapshot in flight, as the startup refresh takes one, while a flow
    # that is no task in the view — a task deleted before its entry first
    # reached it — is removed: the snapshot must be answered stale and
    # retaken, never applied over the removal. The calls are the ones
    # `refresh_all/0` itself makes, as in the property model.
    :ok = ScheduledTasks.refresh_all()
    generation = GenServer.call(ScheduledTasks, :view_generation)
    snapshot = :sys.get_state(ScheduledTasks).view
    assert Enum.any?(snapshot, &(&1["id"] == "t1"))

    :ok = ScheduledTasks.refresh_flow("no-such-flow")

    assert :stale = GenServer.call(ScheduledTasks, {:refresh_view, generation, snapshot})

    {:ok, merged} = ScheduledTasks.subscribe(self())
    assert Enum.map(merged, & &1["id"]) == ["t1"]
  end

  test "a migrated task saved under the minute floor rearms after pause and resume",
       %{dir: dir} do
    legacy =
      saved_task(%{
        "id" => "old-legacy",
        "schedule" => %{"type" => "interval", "everyMs" => 10_000},
        "nextRunAt" => "2026-06-01T00:01:00.000Z"
      })

    path = Path.join(HalC2.Paths.data_dir(), "scheduled-tasks.json")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, JSON.encode!([legacy]))

    start_mc(dir)

    assert %{"enabled" => true, "schedule" => %{"everyMs" => 10_000}} =
             await_task("old-legacy", & &1["enabled"])

    # Arming the migrated flow is what clears the marker; pausing before it
    # lands would pause a flow whose timer was never the Live process's.
    :ok = await_unmarked()

    assert {:ok, _} = ScheduledTasks.set_enabled(%{"id" => "old-legacy", "enabled" => false})

    assert %{"enabled" => false, "nextRunAt" => nil} =
             await_task("old-legacy", &(&1["enabled"] == false and &1["nextRunAt"] == nil))

    assert {:ok, _} = ScheduledTasks.set_enabled(%{"id" => "old-legacy", "enabled" => true})

    # Rearmed at its saved interval, aimed no sooner than the minute floor
    # from the controlled clock (2026-06-01T00:00:00Z).
    assert %{"enabled" => true, "nextRunAt" => "2026-06-01T00:01:00.000Z"} =
             await_task("old-legacy", &(&1["nextRunAt"] == "2026-06-01T00:01:00.000Z"))

    assert Flows.get("old-legacy")["enabled"] == true

    [timer] = await_flow_tasks("old-legacy", 1)

    flow_task = fn id, schedule ->
      ScheduledTasks.put_flow_task(%{
        "id" => id,
        "title" => "Legacy",
        "flow" => timer["flow"],
        "schedule" => schedule
      })
    end

    # The floor still refuses a new record and a changed interval.
    assert {:error, _} =
             flow_task.("flow:new:node", %{"type" => "interval", "everyMs" => 10_000})

    assert {:error, _} = flow_task.(timer["id"], %{"type" => "interval", "everyMs" => 20_000})
  end

  test "a task whose flow has two schedules shows its own schedule's timer", %{dir: dir} do
    clock = {__MODULE__, :two_schedules_clock}
    :persistent_term.put(clock, ~U[2026-06-01 00:00:00.000Z])
    Application.put_env(:hal_c2, :scheduled_tasks_clock, fn -> :persistent_term.get(clock) end)
    on_exit(fn -> :persistent_term.erase(clock) end)

    start_mc(dir)
    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _, _ -> {:ok, %{}} end)

    {:ok, _} =
      ScheduledTasks.upsert(%{
        "id" => "t1",
        "title" => "Two schedules",
        "prompt" => "go",
        "enabled" => true,
        "schedule" => %{"type" => "interval", "everyMs" => 90_000},
        "projectId" => "p1"
      })

    first = schedule_node("t1")
    [first_timer] = await_flow_tasks("t1", 1)
    assert first_timer["flow"]["nodeId"] == first["id"]
    assert first_timer["nextRunAt"] == "2026-06-01T00:01:30.000Z"

    # A later-created second schedule, below the task's in reading order.
    :persistent_term.put(clock, ~U[2026-06-01 00:01:00.000Z])

    {:ok, second} =
      Flows.add_node(%{
        "flowId" => "t1",
        "type" => "trigger.schedule",
        "position" => %{"x" => 0, "y" => 100},
        "config" => %{"everyMinutes" => 120}
      })

    timers = await_flow_tasks("t1", 2)
    second_timer = Enum.find(timers, &(&1["flow"]["nodeId"] == second["id"]))
    assert second_timer["nextRunAt"] == "2026-06-01T02:01:00.000Z"

    # Only the second schedule runs; the task must not take its history.
    assert {:ok, %{"task" => %{"runCount" => 1}}} =
             ScheduledTasks.run_now(%{"id" => second_timer["id"]})

    shown = %{
      "schedule" => %{"type" => "interval", "everyMs" => 90_000},
      "nextRunAt" => "2026-06-01T00:01:30.000Z",
      "runCount" => 0,
      "lastRunStatus" => "never"
    }

    # The list, the single-task view, and the watchers' merged view agree.
    assert {:ok, %{"tasks" => [task]}} = ScheduledTasks.list()
    assert Map.take(task, Map.keys(shown)) == shown

    assert {:ok, %{"task" => single}} =
             ScheduledTasks.set_enabled(%{"id" => "t1", "enabled" => true})

    assert Map.take(single, Map.keys(shown)) == shown

    {:ok, merged} = ScheduledTasks.subscribe(self())
    assert [entry] = merged
    assert Map.take(entry, Map.keys(shown)) == shown
    refute Map.has_key?(entry, "_scheduleNodeId")
  end

  # The timer saw flows up and started the run; flows restarted before the run reached
  # them. The run used to fail with "Flows had not started yet", and a one-time task's
  # only run was gone.
  test "a due one-time run that finds flows down is held, and fires when they are back",
       %{dir: dir} do
    clock = {__MODULE__, :flows_down_clock}
    :persistent_term.put(clock, ~U[2026-06-01 00:00:00.000Z])
    Application.put_env(:hal_c2, :scheduled_tasks_clock, fn -> :persistent_term.get(clock) end)
    on_exit(fn -> :persistent_term.erase(clock) end)

    start_mc(dir)
    test = self()

    # Each run asks the test what to do: go on into the real flows, or succeed.
    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn record, key ->
      send(test, {:attempt, self()})

      receive do
        :real -> Flows.scheduled(record, key)
        :ok -> {:ok, %{}}
      end
    end)

    {:ok, %{"task" => %{"nextRunAt" => run_at}}} =
      ScheduledTasks.upsert(%{
        "id" => "t1",
        "title" => "Release notes",
        "prompt" => "go",
        "enabled" => true,
        "schedule" => %{"type" => "once", "runAt" => "2026-06-01T00:02:00Z"},
        "projectId" => "p1"
      })

    [_timer] = await_flow_tasks("t1", 1)
    :ok = await_boot()

    :persistent_term.put(clock, ~U[2026-06-01 00:03:00.000Z])
    send(ScheduledTasks, :tick)
    assert_receive {:attempt, run}, @wait

    :ok = stop_supervised(Flows.Supervisor)
    send(run, :real)

    held = await_task("t1", &(&1["lastRunStatus"] != "running"))
    assert %{"lastRunStatus" => "never", "runCount" => 0, "nextRunAt" => ^run_at} = held

    # Flows' boot arms the timer again: the run comes without another tick.
    start_supervised!(Flows.Supervisor)
    assert_receive {:attempt, again}, @wait
    send(again, :ok)

    assert %{"runCount" => 1, "nextRunAt" => nil} =
             await_task("t1", &(&1["lastRunStatus"] == "succeeded"))
  end

  # hal-c2#2389: the MC was killed, so the record was saved still running.
  test "a one-time task whose only run died with the MC stays failed until it is run by hand",
       %{dir: dir} do
    start_mc(dir)
    test = self()

    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _record, key ->
      send(test, {:fired, key})
      {:ok, %{}}
    end)

    {:ok, _} =
      ScheduledTasks.upsert(%{
        "id" => "t1",
        "title" => "Release notes",
        "prompt" => "go",
        "enabled" => true,
        "schedule" => %{"type" => "once", "runAt" => "2026-06-01T00:02:00Z"},
        "projectId" => "p1"
      })

    [_timer] = await_flow_tasks("t1", 1)
    :ok = await_boot()
    :ok = stop_supervised(Flows.Supervisor)
    :ok = stop_supervised(ScheduledTasks)

    path = Path.join(dir, "scheduled-tasks.json")
    [record] = path |> File.read!() |> JSON.decode!()
    File.write!(path, JSON.encode!([Map.put(record, "lastRunStatus", "running")]))

    Application.put_env(:hal_c2, :scheduled_tasks_clock, fn -> ~U[2026-06-01 03:00:00.000Z] end)
    start_supervised!(ScheduledTasks)
    {:ok, _} = ScheduledTasks.subscribe(self())
    start_supervised!(Flows.Supervisor)
    :ok = await_boot()
    send(ScheduledTasks, :tick)

    assert %{"lastRunError" => "The server stopped during this run.", "nextRunAt" => nil} =
             await_task("t1", &(&1["lastRunStatus"] == "failed"))

    refute_received {:fired, _}

    assert {:ok, %{"task" => task}} = ScheduledTasks.run_now(%{"id" => "t1"})
    assert %{"lastRunStatus" => "succeeded", "lastRunError" => nil, "runCount" => 2} = task
    assert_received {:fired, _}

    send(ScheduledTasks, :tick)
    assert :sys.get_state(ScheduledTasks).runs == %{}
    refute_received {:fired, _}
  end

  # Elixir reads `2099-06-01 09:00:00Z`; the clients' contract does not, and one such
  # task stopped the whole list from decoding on them.
  test "a flow edit's run time is kept in the form a task save keeps", %{dir: dir} do
    start_mc(dir)

    {:ok, _} =
      ScheduledTasks.upsert(%{
        "id" => "t1",
        "title" => "Release notes",
        "prompt" => "go",
        "enabled" => true,
        "schedule" => %{"type" => "once", "runAt" => "2099-01-01T09:00+02:00"},
        "projectId" => "p1"
      })

    schedule = schedule_node("t1")
    assert schedule["config"]["runAt"] == "2099-01-01T07:00:00.000Z"

    assert {:ok, _} =
             Flows.update_node(%{
               "flowId" => "t1",
               "nodeId" => schedule["id"],
               "config" => %{"runAt" => "2099-06-01 09:00:00Z"}
             })

    assert schedule_node("t1")["config"]["runAt"] == "2099-06-01T09:00:00.000Z"

    assert %{"schedule" => %{"type" => "once", "runAt" => "2099-06-01T09:00:00.000Z"}} =
             await_task("t1", &(&1["schedule"]["runAt"] != "2099-01-01T07:00:00.000Z"))

    # One written past the editor still reads back in that form.
    Streams.transact(Flows.stream_id("t1"), :flow, fn state ->
      node = Flows.graph(state).nodes[schedule["id"]]
      next = put_in(node, ["config", "runAt"], "2099-07-01 09:00:00Z")
      {[{"flowNode", node["id"], HalC2.Patch.diff(node, next)}], :ok}
    end)

    assert {:ok, %{"tasks" => [%{"schedule" => %{"runAt" => "2099-07-01T09:00:00.000Z"}}]}} =
             ScheduledTasks.list()
  end

  # `Z` and `.000Z` name one instant; compared as structs they differed in precision,
  # and a save that kept a past one-time run as it was read as aiming it anew.
  test "a save that keeps a past one-time run in another form is not refused", %{dir: dir} do
    clock = {__MODULE__, :past_once_clock}
    :persistent_term.put(clock, ~U[2026-06-01 00:00:00.000Z])
    Application.put_env(:hal_c2, :scheduled_tasks_clock, fn -> :persistent_term.get(clock) end)
    on_exit(fn -> :persistent_term.erase(clock) end)
    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _record, _key -> {:ok, %{}} end)
    start_mc(dir)

    task = %{
      "id" => "t1",
      "title" => "Release notes",
      "prompt" => "go",
      "enabled" => true,
      "schedule" => %{"type" => "once", "runAt" => "2026-06-01T00:02:00.000Z"},
      "projectId" => "p1"
    }

    {:ok, _} = ScheduledTasks.upsert(task)
    schedule = schedule_node("t1")

    Streams.transact(Flows.stream_id("t1"), :flow, fn state ->
      node = Flows.graph(state).nodes[schedule["id"]]
      next = put_in(node, ["config", "runAt"], "2026-06-01T00:02Z")
      {[{"flowNode", node["id"], HalC2.Patch.diff(node, next)}], :ok}
    end)

    :persistent_term.put(clock, ~U[2026-06-01 00:03:00.000Z])

    assert {:ok, %{"task" => %{"prompt" => "go on"}}} =
             ScheduledTasks.upsert(%{task | "prompt" => "go on"})

    # Aimed anew at a time already past, it is still refused.
    assert {:error, _} =
             ScheduledTasks.upsert(
               put_in(task, ["schedule", "runAt"], "2026-06-01T00:01:00.000Z")
             )
  end

  # The flow's Live alone stops (its supervisor's `:shutdown`) after `Live.ensure/1`
  # handed it out and with the run's call still unread in its mailbox. The call's exit
  # named the Live's pid, not the Lives supervisor, so the run was recorded as failed
  # and a one-time task's only run was gone.
  test "a due one-time run whose Live stops before taking it is held, and fires again",
       %{dir: dir} do
    clock = {__MODULE__, :live_stop_clock}
    :persistent_term.put(clock, ~U[2026-06-01 00:00:00.000Z])
    Application.put_env(:hal_c2, :scheduled_tasks_clock, fn -> :persistent_term.get(clock) end)
    on_exit(fn -> :persistent_term.erase(clock) end)
    on_exit(fn -> Application.delete_env(:hal_c2, :flow_live_before_take) end)

    start_mc(dir)
    test = self()

    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn record, key ->
      send(test, {:attempt, self()})

      receive do
        :real -> Flows.scheduled(record, key)
        :ok -> {:ok, %{}}
      end
    end)

    Application.put_env(:hal_c2, :flow_live_before_take, fn pid ->
      send(test, {:taking, pid, self()})
      receive(do: (:go -> :ok))
    end)

    {:ok, %{"task" => %{"nextRunAt" => run_at}}} =
      ScheduledTasks.upsert(%{
        "id" => "t1",
        "title" => "Release notes",
        "prompt" => "go",
        "enabled" => true,
        "schedule" => %{"type" => "once", "runAt" => "2026-06-01T00:02:00Z"},
        "projectId" => "p1"
      })

    [_timer] = await_flow_tasks("t1", 1)
    :ok = await_boot()

    :persistent_term.put(clock, ~U[2026-06-01 00:03:00.000Z])
    send(ScheduledTasks, :tick)
    assert_receive {:attempt, run}, @wait
    send(run, :real)

    # The run's call lands in the Live's mailbox while it is suspended; the Live then
    # stops before reading it.
    assert_receive {:taking, live, ^run}, @wait
    Application.delete_env(:hal_c2, :flow_live_before_take)
    :ok = :sys.suspend(live)
    :erlang.trace(live, true, [:receive])
    send(run, :go)
    assert_receive {:trace, ^live, :receive, {:"$gen_call", _, {:fire, _, true}}}, @wait
    :erlang.trace(live, false, [:receive])
    :ok = DynamicSupervisor.terminate_child(Flows.Lives, live)

    # Held, not failed: the record is as it was, and still due, so the timer fires it
    # again at once into a new Live.
    assert_receive {:attempt, again}, @wait
    held = await_task("t1")
    assert %{"runCount" => 0, "nextRunAt" => ^run_at} = held
    assert held["lastRunStatus"] in ["never", "running"]
    send(again, :ok)

    assert %{"runCount" => 1, "nextRunAt" => nil} =
             await_task("t1", &(&1["lastRunStatus"] == "succeeded"))
  end

  # Lives are temporary: one that crashed, or stopped alone before taking a run, leaves
  # its flow on with no Live. An edit armed only a Live that was there, so a one-time
  # task that had run, changed to a daily one, had no next run. Found by the scheduled
  # tasks property.
  test "a task edited while its flow has no Live arms its new schedule", %{dir: dir} do
    clock = {__MODULE__, :no_live_clock}
    :persistent_term.put(clock, ~U[2026-06-01 12:00:00.000Z])
    Application.put_env(:hal_c2, :scheduled_tasks_clock, fn -> :persistent_term.get(clock) end)
    on_exit(fn -> :persistent_term.erase(clock) end)
    start_mc(dir)
    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _record, _key -> exit(:crashed) end)

    input = %{
      "id" => "t1",
      "title" => "Digest",
      "prompt" => "go",
      "enabled" => true,
      "schedule" => %{"type" => "once", "runAt" => "2026-06-01T12:01:01Z"},
      "projectId" => "p1"
    }

    {:ok, _} = ScheduledTasks.upsert(input)
    [_timer] = await_flow_tasks("t1", 1)
    :ok = await_boot()
    :persistent_term.put(clock, ~U[2026-06-01 12:01:30.000Z])
    send(ScheduledTasks, :tick)
    await_task("t1", &(&1["runCount"] == 1 and &1["lastRunStatus"] == "failed"))
    [{live, _}] = Registry.lookup(Flows.Registry, "t1")
    :ok = DynamicSupervisor.terminate_child(Flows.Lives, live)

    {:ok, %{"task" => saved}} =
      ScheduledTasks.upsert(
        Map.put(input, "schedule", %{
          "type" => "fixed_time",
          "timeOfDay" => "09:05",
          "weekdays" => []
        })
      )

    assert saved["nextRunAt"] != nil
  end

  # Every list the watchers were told, oldest first, without waiting.
  defp told_tasks do
    receive do
      {:hal_c2_scheduled_tasks, _, tasks} -> [tasks | told_tasks()]
    after
      0 -> []
    end
  end

  defp flush_told do
    receive do
      {:hal_c2_scheduled_tasks, _, _} -> flush_told()
    after
      0 -> :ok
    end
  end
end
