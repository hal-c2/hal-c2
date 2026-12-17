defmodule HalC2.Flows.ScheduledTest do
  use ExUnit.Case, async: false

  alias HalC2.{Flows, ScheduledTasks, StreamState, Streams}

  @moduletag :tmp_dir

  # Every wait is for a message the scheduler sends; this only bounds a failing test.
  @wait 10_000

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(Streams)
    start_supervised!(ScheduledTasks)
    start_supervised!(Flows.Supervisor)
    {:ok, _} = ScheduledTasks.subscribe(self())
    :ok
  end

  defp node(flow_id, type, x) do
    {:ok, node} =
      Flows.add_node(%{"flowId" => flow_id, "type" => type, "position" => %{"x" => x, "y" => 0}})

    node["id"]
  end

  defp task(flow_id),
    do: Enum.find(ScheduledTasks.flow_tasks(), &(&1["flow"]["flowId"] == flow_id))

  defp await_ran(flow_id) do
    case task(flow_id) do
      %{"runCount" => n, "lastRunStatus" => status} = task when n > 0 and status != "running" ->
        task

      _ ->
        assert_receive {:hal_c2_scheduled_tasks, _, _}, @wait
        await_ran(flow_id)
    end
  end

  # Regression: `Flows.scheduled/2` answered a bare `:ok`, which the scheduler only
  # takes as `{:ok, _}`, so every scheduled flow run was recorded as failed with ":ok".
  test "a flow's scheduled task that starts the flow records its run as succeeded" do
    {:ok, %{"id" => flow_id}} = Flows.create("Digest")
    trigger = node(flow_id, "trigger.schedule", 0)
    writer = node(flow_id, "state.write", 300)

    {:ok, _} =
      Flows.connect(%{
        "flowId" => flow_id,
        "from" => %{"nodeId" => trigger, "port" => "event"},
        "to" => %{"nodeId" => writer, "port" => "value"}
      })

    {:ok, _} = Flows.set_enabled(flow_id, true)
    assert {:ok, _} = ScheduledTasks.start(%{"id" => task(flow_id)["id"]})

    assert %{"lastRunStatus" => "succeeded", "lastRunError" => nil} = await_ran(flow_id)

    assert [%{"trigger" => %{"summary" => "On schedule"}}] =
             StreamState.list(Streams.state(Flows.stream_id(flow_id)), "flowRun")
  end

  describe "schedule_claim_key/5" do
    test "uses canonical scheduled slot independent of local fire_key timestamp or ISO formatting" do
      task_utc = %{
        "schedule" => %{"type" => "fixed_time", "timeOfDay" => "09:00"},
        "nextRunAt" => "2026-12-17T09:00:00Z"
      }

      task_ms = Map.put(task_utc, "nextRunAt", "2026-12-17T09:00:00.000Z")
      task_tz = Map.put(task_utc, "nextRunAt", "2026-12-17T10:00:00+01:00")

      k1 = Flows.schedule_claim_key("f1", "n1", task_utc, "t1:1765962000010:scheduled", false)
      k2 = Flows.schedule_claim_key("f1", "n1", task_ms, "t1:1765962000125:scheduled", false)
      k3 = Flows.schedule_claim_key("f1", "n1", task_tz, "t1:1765962000999:scheduled", false)

      assert k1 == k2
      assert k2 == k3

      assert k1 ==
               "flow:f1:schedule:n1:#{DateTime.to_unix(~U[2026-12-17 09:00:00Z], :millisecond)}"
    end

    test "falls back to schedule.runAt for once schedules and uses nextRunAt for interval" do
      once_task = %{
        "schedule" => %{"type" => "once", "runAt" => "2026-12-17T12:30:00Z"},
        "nextRunAt" => nil
      }

      assert Flows.schedule_claim_key("f1", "n1", once_task, "t1:123:scheduled", false) ==
               "flow:f1:schedule:n1:#{DateTime.to_unix(~U[2026-12-17 12:30:00Z], :millisecond)}"

      interval_task = %{
        "schedule" => %{"type" => "interval", "everyMinutes" => 15},
        "nextRunAt" => "2026-12-17T12:45:00Z"
      }

      assert Flows.schedule_claim_key("f1", "n1", interval_task, "t1:456:scheduled", false) ==
               "flow:f1:schedule:n1:#{DateTime.to_unix(~U[2026-12-17 12:45:00Z], :millisecond)}"
    end

    test "skips cluster claim for manual runs and local webhooks without an external key" do
      task = %{
        "schedule" => %{"type" => "fixed_time"},
        "nextRunAt" => "2026-12-17T09:00:00Z"
      }

      assert Flows.schedule_claim_key("f1", "n1", task, "t1:100:manual", true) == nil

      webhook_no_key = %{
        "schedule" => %{"type" => "webhook"},
        "webhookPrompt" => "hello"
      }

      assert Flows.schedule_claim_key(
               "f1",
               "n1",
               webhook_no_key,
               "t1:100:webhook:local-uuid",
               false
             ) == nil

      webhook_with_key = Map.put(webhook_no_key, "webhookKey", "ext-123")

      assert Flows.schedule_claim_key(
               "f1",
               "n1",
               webhook_with_key,
               "t1:100:webhook:local-uuid",
               false
             ) == "flow:f1:webhook:n1:ext-123"
    end
  end
end
