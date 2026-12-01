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
end
