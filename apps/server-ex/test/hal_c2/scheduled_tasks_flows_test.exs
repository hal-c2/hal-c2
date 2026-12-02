defmodule HalC2.ScheduledTasksFlowsTest do
  use ExUnit.Case, async: false

  alias HalC2.{Flows, ScheduledTasks, Streams}

  @moduletag :tmp_dir
  @wait 10_000

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    on_exit(fn -> Application.delete_env(:hal_c2, :scheduled_tasks_fire) end)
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

  # A migrated task's timer record, once its flow's arming has finished its move.
  defp await_unmarked do
    case Enum.find(ScheduledTasks.flow_tasks(), &Map.has_key?(&1, "flowEnablePending")) do
      nil ->
        :ok

      _record ->
        assert_receive {:hal_c2_scheduled_tasks, _, _}, @wait
        await_unmarked()
    end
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

    assert [] = for(%{"enabled" => enabled} = task <- shown, enabled != true, do: task)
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
    # The flows' boot tells the watchers from its own process; wait it out.
    for {{HalC2.Flows.Boot, :start}, boot, _, _} <- Supervisor.which_children(flows),
        do: :sys.get_state(boot)

    flush_told()

    {:ok, _} = Flows.create("Not a task", "f-other")
    Flows.rename("f-other", "Still not a task")
    refute_received {:hal_c2_scheduled_tasks, _, _}

    {:ok, _} =
      ScheduledTasks.upsert(%{"title" => "Nightly", "prompt" => "go", "projectId" => "p1"})

    assert_received {:hal_c2_scheduled_tasks, _, [%{"title" => "Nightly"}]}
  end

  defp flush_told do
    receive do
      {:hal_c2_scheduled_tasks, _, _} -> flush_told()
    after
      0 -> :ok
    end
  end
end
