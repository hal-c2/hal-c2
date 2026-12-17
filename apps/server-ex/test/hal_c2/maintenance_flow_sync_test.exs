defmodule HalC2.MaintenanceFlowSyncTest do
  @moduledoc """
  Covers the startup race between `HalC2.Plugins.reconcile/1` (which starts plugin
  processes before `sync/1` publishes their shipped flows into `HalC2.Plugins.Flows`)
  and `HalC2Plugins.Maintenance` syncing its schedule onto `plugin:maintenance:maintenance`.
  """
  use ExUnit.Case, async: false

  alias HalC2.{Flows, Plugins, ScheduledTasks, Settings, Store, Streams, StreamState}

  @package Path.expand("../../../../plugins/maintenance", __DIR__)
  @flow_id "plugin:maintenance:maintenance"

  setup do
    home =
      Path.join(
        System.tmp_dir!(),
        "hal-c2-maint-sync-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(home, "plugins"))
    File.cp_r!(@package, Path.join([home, "plugins", "maintenance"]))

    prior_home = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, home)

    on_exit(fn ->
      if prior_home,
        do: Application.put_env(:hal_c2, :home, prior_home),
        else: Application.delete_env(:hal_c2, :home)

      File.rm_rf!(home)
    end)

    start_supervised!({Store, path: Path.join(home, "state.sqlite")})
    start_supervised!(Streams)
    start_supervised!(Settings)
    start_supervised!(ScheduledTasks)
    start_supervised!(Plugins)
    flows = start_supervised!(Flows.Supervisor)
    await_boot(flows)

    {:ok, home: home}
  end

  test "recovers from Plugins.reconcile/1 startup race when the shipped flow already exists" do
    enable_maintenance!()
    await_flow_loaded!()

    # The shipped flow starts at its default Monday 06:00 with no overrides.
    assert %{"config" => %{"timeOfDay" => "06:00", "weekdays" => [1]}, "overrides" => []} =
             schedule_node()

    # Disable the plugin (holding its flow in HalC2.Plugins.Flows while keeping the
    # materialized stream at the same revision), then change its saved schedule to
    # daily 07:30 while it is off.
    assert {:ok, _} = Plugins.handle("disable", %{"id" => "maintenance"})

    assert {:ok, _} =
             Plugins.handle("saveSettings", %{
               "id" => "maintenance",
               "settings" => %{"schedule" => "daily", "time" => "07:30"}
             })

    # Re-enabling runs Plugins.reconcile/1, which starts HalC2Plugins.Maintenance BEFORE
    # sync/1 repopulates HalC2.Plugins.Flows, and Shipped.refresh/0 writes no stream event
    # because the flow revision is unchanged.
    enable_maintenance!()

    node =
      await_schedule_node!(
        &(&1["config"]["timeOfDay"] == "07:30" and &1["config"]["weekdays"] == [])
      )

    assert node["config"]["timeOfDay"] == "07:30"
    assert node["config"]["weekdays"] == []

    state = :sys.get_state(HalC2Plugins.Maintenance)
    assert state.flow_synced == true
    assert state.flow_sync_timer == nil

    # Repeat across a full Plugins supervisor restart (cold boot with pre-existing flow).
    assert {:ok, _} =
             Flows.Shipped.reset_nodes(%{"flowId" => @flow_id, "nodeIds" => ["schedule"]})

    await_schedule_node!(&(&1["overrides"] == []))

    stop_supervised!(Plugins)
    start_supervised!(Plugins)

    node =
      await_schedule_node!(
        &(&1["config"]["timeOfDay"] == "07:30" and &1["config"]["weekdays"] == [])
      )

    assert node["config"]["timeOfDay"] == "07:30"
    assert node["config"]["weekdays"] == []

    state = :sys.get_state(HalC2Plugins.Maintenance)
    assert state.flow_synced == true
    assert state.flow_sync_timer == nil
  end

  test "retries flow sync with bounded backoff when Host.edit_flow/3 returns FlowHeld" do
    enable_maintenance!()
    await_flow_loaded!()

    # Disable so the flow is materialized in Streams but held in HalC2.Plugins.Flows.
    assert {:ok, _} = Plugins.handle("disable", %{"id" => "maintenance"})

    assert {:ok, pid} =
             GenServer.start_link(HalC2Plugins.Maintenance, %{
               "schedule" => "daily",
               "time" => "08:45",
               "repositories" => []
             })

    on_exit(fn ->
      if Process.alive?(pid), do: GenServer.stop(pid)
    end)

    # First :sync_flow attempt hits FlowHeld and schedules a bounded retry.
    state =
      await_until!(fn ->
        s = :sys.get_state(pid)
        if s.flow_sync_attempts >= 1, do: s
      end)

    assert state.flow_synced == false
    assert is_reference(state.flow_sync_timer)
    assert schedule_node()["config"]["timeOfDay"] == "06:00"
  end

  defp enable_maintenance! do
    {:ok, %{"plugins" => list}} = Plugins.handle("list", %{})
    entry = Enum.find(list, &(&1["id"] == "maintenance"))
    accepted = Enum.map(entry["permissions"], & &1["id"])

    assert {:ok, _} =
             Plugins.handle("enable", %{"id" => "maintenance", "acceptPermissions" => accepted})
  end

  defp await_boot(flows) do
    {_, start, _, _} = List.keyfind(Supervisor.which_children(flows), {Flows.Boot, :start}, 0)
    :sys.get_state(start)
  end

  defp await_flow_loaded! do
    await_until!(fn ->
      flow = StreamState.get(Streams.state(Flows.index()), "flow")[@flow_id]
      if flow && get_in(flow, ["owner", "revision"]) != nil, do: flow
    end)
  end

  defp schedule_node do
    StreamState.get(Streams.state(Flows.stream_id(@flow_id)), "flowNode")["schedule"]
  end

  defp await_schedule_node!(predicate) do
    await_until!(fn ->
      node = schedule_node()
      if node && predicate.(node), do: node
    end)
  end

  defp await_until!(fun, timeout_ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    poll(fun, deadline)
  end

  defp poll(fun, deadline) do
    case fun.() do
      nil ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("condition not met before timeout")
        else
          Process.sleep(20)
          poll(fun, deadline)
        end

      false ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("condition not met before timeout")
        else
          Process.sleep(20)
          poll(fun, deadline)
        end

      value ->
        value
    end
  end
end
