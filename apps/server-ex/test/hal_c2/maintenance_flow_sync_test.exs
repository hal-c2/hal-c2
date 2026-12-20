defmodule HalC2.MaintenanceFlowSyncTest do
  @moduledoc """
  Covers flow-bridge synchronization, concurrency slot draining, deferred
  canvas-override slot restoration, caller failure cleanup, pending settings
  push retries, and custom schedule `nextRunAt` calculation for
  `HalC2Plugins.Maintenance`.
  """
  use ExUnit.Case, async: false

  alias HalC2.{Flows, Patch, Plugins, ScheduledTasks, Settings, Store, Streams, StreamState}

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

  test "drains waiting due repositories when a scheduled start fails before thread launch or is refused" do
    enable_maintenance!()
    await_flow_loaded!()

    assert {:ok, _} =
             Plugins.handle("saveSettings", %{
               "id" => "maintenance",
               "settings" => %{
                 "repositories" => ["acme/first", "acme/second"],
                 "concurrency" => 1
               }
             })

    assert {:ok, _} =
             Flows.update_node(%{
               "flowId" => @flow_id,
               "nodeId" => "schedule",
               "config" => %{"timeOfDay" => "", "weekdays" => [], "everyMinutes" => 60}
             })

    await_until!(fn ->
      s = :sys.get_state(HalC2Plugins.Maintenance)
      if s.schedule_override == :custom, do: s
    end)

    # Trigger run_due directly: acme/first fails before thread launch (no project on MC),
    # which pops pending via :scheduled_failed and must immediately trigger :plan for acme/second.
    assert {:ok, []} =
             apply(HalC2Plugins.Maintenance, :run_due, [%{"firedAt" => "2026-04-20T06:00:00Z"}])

    runs =
      await_until!(fn ->
        runs = GenServer.call(HalC2Plugins.Maintenance, :snapshot)["runs"]

        repos =
          runs
          |> Enum.filter(&(&1["trigger"] == "scheduled" and &1["status"] == "failed"))
          |> Enum.map(& &1["repository"])
          |> MapSet.new()

        if MapSet.equal?(repos, MapSet.new(["acme/first", "acme/second"])), do: runs
      end)

    assert Enum.count(runs, &(&1["repository"] == "acme/first" and &1["status"] == "failed")) == 1

    assert Enum.count(runs, &(&1["repository"] == "acme/second" and &1["status"] == "failed")) ==
             1

    # Also verify non-:busy refusal in {:started, run, limit} drains the next waiting due repo.
    stamp = "2026-04-20T07:00:00Z"

    {:ok, ["acme/first"], _settings} =
      GenServer.call(HalC2Plugins.Maintenance, {:plan_due, %{"firedAt" => stamp}})

    :sys.replace_state(HalC2Plugins.Maintenance, fn s ->
      holding = %{
        "id" => "hold-first",
        "repository" => "acme/first",
        "trigger" => "manual",
        "status" => "waiting",
        "createdAt" => System.system_time(:millisecond)
      }

      %{s | runs: [holding | s.runs]}
    end)

    scheduled_run = %{
      "id" => "sched-first",
      "repository" => "acme/first",
      "trigger" => "scheduled",
      "status" => "running",
      "createdAt" => System.system_time(:millisecond)
    }

    assert {:error, msg} = GenServer.call(HalC2Plugins.Maintenance, {:started, scheduled_run, 1})
    assert msg =~ "waiting"

    await_until!(fn ->
      runs = GenServer.call(HalC2Plugins.Maintenance, :snapshot)["runs"]

      if Enum.count(runs, &(&1["repository"] == "acme/second" and &1["status"] == "failed")) == 2,
        do: runs
    end)
  end

  test "preserves deferred canvas-override slots across startup retries until flow sync finishes",
       %{home: home} do
    enable_maintenance!()
    await_flow_loaded!()

    # Apply a canvas override (Friday 09:15) onto the shipped flow, then stop the plugin.
    assert {:ok, _} =
             Flows.update_node(%{
               "flowId" => @flow_id,
               "nodeId" => "schedule",
               "config" => %{"timeOfDay" => "09:15", "weekdays" => [5]}
             })

    await_until!(fn ->
      s = :sys.get_state(HalC2Plugins.Maintenance)

      if s.schedule_override == %{
           "schedule" => "weekly",
           "weekday" => "friday",
           "time" => "09:15"
         },
         do: s
    end)

    assert {:ok, _} = Plugins.handle("disable", %{"id" => "maintenance"})

    # Temporarily remove the flow index entry so initial flow_schedule_node() returns :not_found.
    flow_entry = hide_flow_entry!()

    override_schedule = %{"schedule" => "weekly", "weekday" => "friday", "time" => "09:15"}

    saved_slot =
      HalC2Plugins.Maintenance.Schedule
      |> apply(:last_slot, [override_schedule, NaiveDateTime.from_erl!(:calendar.local_time())])
      |> NaiveDateTime.to_iso8601()

    state_file = Path.join([home, "plugin-data", "maintenance", "state.json"])
    File.mkdir_p!(Path.dirname(state_file))

    File.write!(
      state_file,
      JSON.encode!(%{
        "runs" => [],
        "slots" => %{"acme/api" => saved_slot},
        "schedule" => override_schedule,
        "syncedNodeConfig" => nil
      })
    )

    assert {:ok, pid} =
             GenServer.start_link(HalC2Plugins.Maintenance, %{
               "schedule" => "daily",
               "time" => "06:00",
               "repositories" => ["acme/api"]
             })

    on_exit(fn ->
      if Process.alive?(pid), do: GenServer.stop(pid)
    end)

    # Initial :sync_flow and :plan have both run while the flow is not yet materialized;
    # deferred canvas-override slots must stay intact and not be wiped from state.json.
    deferred =
      await_until!(fn ->
        s = :sys.get_state(pid)
        if s.flow_sync_attempts >= 1 and s.plan_deferred == true, do: s
      end)

    assert deferred.flow_synced == false
    assert deferred.saved_schedule == override_schedule
    assert deferred.saved_slots == %{"acme/api" => saved_slot}
    assert JSON.decode!(File.read!(state_file))["slots"] == %{"acme/api" => saved_slot}

    # Restore the flow index entry: the next :sync_flow retry adopts Friday 09:15 and
    # restores saved_slot before running the deferred :plan.
    restore_flow_entry!(flow_entry)

    synced =
      await_until!(fn ->
        s = :sys.get_state(pid)
        if s.flow_synced and s.repositories != [], do: s
      end)

    assert synced.schedule_override == override_schedule
    assert synced.saved_schedule == nil
    assert synced.saved_slots == nil
    assert synced.plan_deferred == false
    assert synced.slots == %{"acme/api" => saved_slot}
  end

  test "releases pending reservations and drains waiting repositories when a run_due caller dies" do
    enable_maintenance!()
    await_flow_loaded!()

    assert {:ok, _} =
             Plugins.handle("saveSettings", %{
               "id" => "maintenance",
               "settings" => %{
                 "repositories" => ["acme/first", "acme/second"],
                 "concurrency" => 1
               }
             })

    assert {:ok, _} =
             Flows.update_node(%{
               "flowId" => @flow_id,
               "nodeId" => "schedule",
               "config" => %{"timeOfDay" => "", "weekdays" => [], "everyMinutes" => 60}
             })

    await_until!(fn ->
      s = :sys.get_state(HalC2Plugins.Maintenance)
      if s.schedule_override == :custom, do: s
    end)

    parent = self()

    caller =
      spawn(fn ->
        reply =
          GenServer.call(
            HalC2Plugins.Maintenance,
            {:plan_due, %{"firedAt" => "2026-04-20T08:00:00Z"}}
          )

        send(parent, {:planned, reply})
        Process.sleep(:infinity)
      end)

    assert_receive {:planned, {:ok, ["acme/first"], _settings}}, 2_000

    reserved = :sys.get_state(HalC2Plugins.Maintenance)
    assert Map.has_key?(reserved.pending, "acme/first")
    assert map_size(reserved.pending_monitors) == 1

    # Kill the caller before it launches acme/first (simulating flow cancellation / exit).
    Process.exit(caller, :kill)

    # The monitor cleans up acme/first from pending and triggers :plan so acme/second runs.
    await_until!(fn ->
      s = :sys.get_state(HalC2Plugins.Maintenance)

      second_failed? =
        Enum.any?(
          s.runs,
          &(&1["repository"] == "acme/second" and &1["trigger"] == "scheduled" and
              &1["status"] == "failed")
        )

      if s.pending == %{} and s.pending_monitors == %{} and second_failed?, do: s
    end)

    # acme/first was not retried into a crash loop.
    runs = GenServer.call(HalC2Plugins.Maintenance, :snapshot)["runs"]
    refute Enum.any?(runs, &(&1["repository"] == "acme/first"))
  end

  test "retries pushing newly saved settings instead of re-adopting an old canvas override after transient failure" do
    enable_maintenance!()
    await_flow_loaded!()

    assert {:ok, _} =
             Plugins.handle("saveSettings", %{
               "id" => "maintenance",
               "settings" => %{"schedule" => "daily", "time" => "06:00"}
             })

    await_schedule_node!(
      &(&1["config"]["timeOfDay"] == "06:00" and &1["config"]["weekdays"] == [])
    )

    # Override on the canvas to Friday 09:15 (clears synced_node_config).
    assert {:ok, _} =
             Flows.update_node(%{
               "flowId" => @flow_id,
               "nodeId" => "schedule",
               "config" => %{"timeOfDay" => "09:15", "weekdays" => [5]}
             })

    await_until!(fn ->
      s = :sys.get_state(HalC2Plugins.Maintenance)

      if s.schedule_override == %{
           "schedule" => "weekly",
           "weekday" => "friday",
           "time" => "09:15"
         } and
           s.synced_node_config == nil,
         do: s
    end)

    # Temporarily hide the flow index entry so Host.edit_flow/3 fails transiently on settings save.
    flow_entry = hide_flow_entry!()

    assert {:ok, _} =
             Plugins.handle("saveSettings", %{
               "id" => "maintenance",
               "settings" => %{"schedule" => "daily", "time" => "08:15"}
             })

    pending = :sys.get_state(HalC2Plugins.Maintenance)
    assert pending.flow_synced == false
    assert pending.pending_push == true

    # Restore the flow index entry (still holding Friday 09:15 override): retry must push
    # daily 08:15 rather than re-adopting Friday 09:15.
    restore_flow_entry!(flow_entry)

    node =
      await_schedule_node!(
        &(&1["config"]["timeOfDay"] == "08:15" and &1["config"]["weekdays"] == [])
      )

    assert node["config"]["timeOfDay"] == "08:15"
    assert node["config"]["weekdays"] == []

    synced =
      await_until!(fn ->
        s = :sys.get_state(HalC2Plugins.Maintenance)
        if s.flow_synced and not s.pending_push, do: s
      end)

    assert synced.schedule_override == nil
    assert synced.settings["time"] == "08:15"
  end

  test "computes nextRunAt for custom flow schedules and clears it for past runAt or webhook" do
    enable_maintenance!()
    await_flow_loaded!()

    assert {:ok, _} =
             Plugins.handle("saveSettings", %{
               "id" => "maintenance",
               "settings" => %{"repositories" => ["acme/api"]}
             })

    # Interval schedule -> future nextRunAt
    assert {:ok, _} =
             Flows.update_node(%{
               "flowId" => @flow_id,
               "nodeId" => "schedule",
               "config" => %{"timeOfDay" => "", "weekdays" => [], "everyMinutes" => 60}
             })

    now_ms = System.system_time(:millisecond)

    snap =
      await_until!(fn ->
        s = GenServer.call(HalC2Plugins.Maintenance, :snapshot)
        repo = Enum.find(s["repositories"], &(&1["repository"] == "acme/api"))

        if match?(%{"schedule" => "custom"}, s["schedule"]) and
             is_integer(repo && repo["nextRunAt"]),
           do: s
      end)

    interval_next = hd(snap["repositories"])["nextRunAt"]
    assert interval_next > now_ms

    # Multi-weekday schedule -> future nextRunAt
    assert {:ok, _} =
             Flows.update_node(%{
               "flowId" => @flow_id,
               "nodeId" => "schedule",
               "config" => %{"timeOfDay" => "06:00", "weekdays" => [1, 3, 5]}
             })

    snap =
      await_until!(fn ->
        s = GenServer.call(HalC2Plugins.Maintenance, :snapshot)

        if get_in(s, ["schedule", "node", "weekdays"]) == [1, 3, 5] and
             is_integer(hd(s["repositories"])["nextRunAt"]),
           do: s
      end)

    assert hd(snap["repositories"])["nextRunAt"] > now_ms

    # Future runAt -> exact UTC ms
    future_iso = "2099-05-01T06:00:00Z"
    {:ok, future_dt, 0} = DateTime.from_iso8601(future_iso)
    expected_ms = DateTime.to_unix(future_dt, :millisecond)

    assert {:ok, _} =
             Flows.update_node(%{
               "flowId" => @flow_id,
               "nodeId" => "schedule",
               "config" => %{"timeOfDay" => "", "weekdays" => [], "runAt" => future_iso}
             })

    snap =
      await_until!(fn ->
        s = GenServer.call(HalC2Plugins.Maintenance, :snapshot)
        if hd(s["repositories"])["nextRunAt"] == expected_ms, do: s
      end)

    assert hd(snap["repositories"])["nextRunAt"] == expected_ms

    # Past runAt -> nil nextRunAt
    assert {:ok, _} =
             Flows.update_node(%{
               "flowId" => @flow_id,
               "nodeId" => "schedule",
               "config" => %{
                 "timeOfDay" => "",
                 "weekdays" => [],
                 "runAt" => "2020-01-01T00:00:00Z"
               }
             })

    snap =
      await_until!(fn ->
        s = GenServer.call(HalC2Plugins.Maintenance, :snapshot)

        if get_in(s, ["schedule", "node", "runAt"]) == "2020-01-01T00:00:00.000Z" and
             is_nil(hd(s["repositories"])["nextRunAt"]),
           do: s
      end)

    assert hd(snap["repositories"])["nextRunAt"] == nil

    # Webhook trigger -> nil nextRunAt, fingerprint does not leak secret
    assert {:ok, _} =
             Flows.update_node(
               %{
                 "flowId" => @flow_id,
                 "nodeId" => "schedule",
                 "config" => %{
                   "timeOfDay" => "",
                   "weekdays" => [],
                   "runAt" => nil,
                   "webhook" => %{"filters" => [], "dedupe" => %{}}
                 }
               },
               webhook: true
             )

    snap =
      await_until!(fn ->
        s = GenServer.call(HalC2Plugins.Maintenance, :snapshot)

        if get_in(s, ["schedule", "node", "webhook"]) == true and
             is_nil(hd(s["repositories"])["nextRunAt"]),
           do: s
      end)

    assert hd(snap["repositories"])["nextRunAt"] == nil
    assert get_in(snap, ["schedule", "node", "webhook"]) == true
  end

  test "clears webhook and non-applicable schedule keys when saving daily or weekly settings" do
    enable_maintenance!()
    await_flow_loaded!()

    # Put the schedule node into webhook mode alongside stale interval/runAt keys,
    # even with timeOfDay/weekdays already matching the daily schedule to be saved.
    assert {:ok, _} =
             Flows.update_node(
               %{
                 "flowId" => @flow_id,
                 "nodeId" => "schedule",
                 "config" => %{
                   "timeOfDay" => "07:30",
                   "weekdays" => [],
                   "everyMinutes" => 30,
                   "everyMs" => 1_800_000,
                   "runAt" => "2099-05-01T06:00:00Z",
                   "webhook" => %{"filters" => [], "dedupe" => %{}}
                 }
               },
               webhook: true
             )

    await_until!(fn ->
      snap = GenServer.call(HalC2Plugins.Maintenance, :snapshot)
      if get_in(snap, ["schedule", "node", "webhook"]) == true, do: snap
    end)

    assert {:ok, _} =
             Plugins.handle("saveSettings", %{
               "id" => "maintenance",
               "settings" => %{"schedule" => "daily", "time" => "07:30"}
             })

    node =
      await_schedule_node!(fn n ->
        n["config"] == %{"timeOfDay" => "07:30", "weekdays" => []}
      end)

    refute Map.has_key?(node["config"], "webhook")
    refute Map.has_key?(node["config"], "everyMinutes")
    refute Map.has_key?(node["config"], "everyMs")
    refute Map.has_key?(node["config"], "runAt")

    assert HalC2.Flows.Nodes.Schedule.schedule(node["config"]) == %{
             "type" => "fixed_time",
             "timeOfDay" => "07:30",
             "weekdays" => []
           }

    snap =
      await_until!(fn ->
        s = GenServer.call(HalC2Plugins.Maintenance, :snapshot)
        if match?(%{"schedule" => "daily", "time" => "07:30"}, s["schedule"]), do: s
      end)

    assert %{"schedule" => "daily", "time" => "07:30"} = snap["schedule"]
    refute Map.has_key?(snap["schedule"], "node")
    assert :sys.get_state(HalC2Plugins.Maintenance).schedule_override == nil

    # Switch from webhook mode to a weekly schedule as well.
    assert {:ok, _} =
             Flows.update_node(
               %{
                 "flowId" => @flow_id,
                 "nodeId" => "schedule",
                 "config" => %{
                   "timeOfDay" => "",
                   "weekdays" => [],
                   "webhook" => %{"filters" => [], "dedupe" => %{}}
                 }
               },
               webhook: true
             )

    await_until!(fn ->
      snap = GenServer.call(HalC2Plugins.Maintenance, :snapshot)
      if get_in(snap, ["schedule", "node", "webhook"]) == true, do: snap
    end)

    assert {:ok, _} =
             Plugins.handle("saveSettings", %{
               "id" => "maintenance",
               "settings" => %{
                 "schedule" => "weekly",
                 "weekday" => "wednesday",
                 "time" => "08:45"
               }
             })

    node =
      await_schedule_node!(fn n ->
        n["config"] == %{"timeOfDay" => "08:45", "weekdays" => [3]}
      end)

    refute Map.has_key?(node["config"], "webhook")

    assert HalC2.Flows.Nodes.Schedule.schedule(node["config"]) == %{
             "type" => "fixed_time",
             "timeOfDay" => "08:45",
             "weekdays" => [3]
           }

    assert :sys.get_state(HalC2Plugins.Maintenance).schedule_override == nil
  end

  # The flake behind CI run 50449856684: the plugin read the schedule node as
  # untouched and pushed its settings to it, and a canvas edit landing between that
  # read and the push's write was overwritten, so the plugin never saw it.
  test "keeps a canvas edit made between the start-up sync's read and its write" do
    enable_maintenance!()
    await_flow_loaded!()
    first = Process.whereis(HalC2Plugins.Maintenance)
    await_until!(fn -> if :sys.get_state(first).flow_synced, do: true end)

    # Restart the plugin and hold its start-up sync on its way to write the node.
    test = self()
    HalC2.Test.Env.put_app(:streams_hook, {__MODULE__, :hold_schedule_push, [test]})
    Process.exit(first, :kill)
    assert_receive {:held_schedule_push, held}, 5_000

    assert {:ok, _} =
             Flows.update_node(
               %{
                 "flowId" => @flow_id,
                 "nodeId" => "schedule",
                 "config" => %{
                   "timeOfDay" => "",
                   "weekdays" => [],
                   "webhook" => %{"filters" => [], "dedupe" => %{}}
                 }
               },
               webhook: true
             )

    send(held, :go)

    snap =
      await_until!(fn ->
        snap = GenServer.call(HalC2Plugins.Maintenance, :snapshot)
        if get_in(snap, ["schedule", "node", "webhook"]) == true, do: snap
      end)

    assert snap["schedule"]["schedule"] == "custom"
    assert is_map(schedule_node()["config"]["webhook"])
  end

  # Found by prop/hal_c2/maintenance_flow_sync_prop_test.exs: a settings save wrote
  # the node, then read it back to remember what it wrote, and a canvas edit landing
  # between the two was taken for the save's own write, so the plugin ignored it and
  # kept showing the settings.
  test "sees a canvas edit made between a settings save's write and its read-back" do
    enable_maintenance!()
    await_flow_loaded!()
    pid = Process.whereis(HalC2Plugins.Maintenance)
    await_until!(fn -> if :sys.get_state(pid).flow_synced, do: true end)

    test = self()
    HalC2.Test.Env.put_app(:streams_hook, {__MODULE__, :hold_schedule_read_back, [test]})

    save =
      Task.async(fn ->
        Plugins.handle("saveSettings", %{
          "id" => "maintenance",
          "settings" => %{"schedule" => "daily", "weekday" => "monday", "time" => "07:30"}
        })
      end)

    # The canvas edit lands while the save is held reading the node back, or right
    # after the save when it reads nothing back.
    held? =
      receive do
        {:held_schedule_read_back, ^pid} ->
          true

        {ref, reply} when ref == save.ref ->
          Process.demonitor(ref, [:flush])
          assert {:ok, _} = reply
          false
      after
        5_000 -> flunk("the settings save neither read the node back nor answered")
      end

    assert {:ok, _} =
             Flows.update_node(%{
               "flowId" => @flow_id,
               "nodeId" => "schedule",
               "config" => %{"timeOfDay" => "08:15", "weekdays" => []}
             })

    if held? do
      send(pid, :go)
      assert {:ok, _} = Task.await(save)
    end

    # The change notices of both writes, and whatever the plugin sent itself.
    settle(pid)

    assert schedule_node()["config"] == %{"timeOfDay" => "08:15", "weekdays" => []}

    assert %{"schedule" => "daily", "time" => "08:15"} =
             GenServer.call(pid, :snapshot)["schedule"]
  end

  # Found by prop/hal_c2/maintenance_flow_sync_prop_test.exs: with `manual` saved, the
  # start-up sync read the node, then read it again to remember it, and a canvas edit
  # landing between the two reads was taken for the node the settings leave alone.
  test "sees a canvas edit made during a manual start-up sync" do
    enable_maintenance!()
    await_flow_loaded!()
    first = Process.whereis(HalC2Plugins.Maintenance)
    await_until!(fn -> if :sys.get_state(first).flow_synced, do: true end)

    assert {:ok, _} =
             Plugins.handle("saveSettings", %{
               "id" => "maintenance",
               "settings" => %{"schedule" => "manual"}
             })

    test = self()
    HalC2.Test.Env.put_app(:streams_hook, {__MODULE__, :hold_schedule_read_back, [test]})
    down = Process.monitor(first)
    Process.exit(first, :kill)
    assert_receive {:DOWN, ^down, :process, _, _}

    pid =
      await_until!(fn ->
        with pid when pid != first <- Process.whereis(HalC2Plugins.Maintenance), do: pid
      end)

    sync = Task.async(fn -> settle(pid) end)

    # The canvas edit lands while the sync is held reading the node again, or right
    # after the sync when it reads the node once.
    held? =
      receive do
        {:held_schedule_read_back, ^pid} ->
          true

        {ref, _} when ref == sync.ref ->
          Process.demonitor(ref, [:flush])
          false
      after
        5_000 -> flunk("the start-up sync neither read the node again nor finished")
      end

    assert {:ok, _} =
             Flows.update_node(%{
               "flowId" => @flow_id,
               "nodeId" => "schedule",
               "config" => %{"timeOfDay" => "08:15", "weekdays" => [1, 5]}
             })

    if held? do
      send(pid, :go)
      Task.await(sync)
    end

    settle(pid)

    assert schedule_node()["config"] == %{"timeOfDay" => "08:15", "weekdays" => [1, 5]}
    assert %{"schedule" => "custom"} = GenServer.call(pid, :snapshot)["schedule"]
  end

  # #3020: with `manual` saved, the plugin took a node whose config was what it last
  # saw for the node the settings leave alone, so a canvas edit undone before the
  # plugin read the node went unseen. The user touched the canvas: its schedule wins.
  test "sees a canvas edit undone before it reads the node, with manual settings" do
    enable_maintenance!()
    await_flow_loaded!()
    pid = Process.whereis(HalC2Plugins.Maintenance)
    await_until!(fn -> if :sys.get_state(pid).flow_synced, do: true end)

    assert {:ok, _} =
             Plugins.handle("saveSettings", %{
               "id" => "maintenance",
               "settings" => %{"schedule" => "manual"}
             })

    settle(pid)
    assert %{"schedule" => "manual"} = GenServer.call(pid, :snapshot)["schedule"]

    # Both edits land before the plugin reads the node for either.
    :sys.suspend(pid)
    edit_schedule_node!(%{"timeOfDay" => "07:30", "weekdays" => []})
    edit_schedule_node!(%{"timeOfDay" => "06:00", "weekdays" => [1]})
    :sys.resume(pid)
    settle(pid)

    assert schedule_node()["config"] == %{"timeOfDay" => "06:00", "weekdays" => [1]}

    assert %{"schedule" => "weekly", "weekday" => "monday", "time" => "06:00"} =
             GenServer.call(pid, :snapshot)["schedule"]
  end

  # #3020, across a restart: the start-up sync took a node whose config was what the
  # plugin last saw for the node the settings leave alone.
  test "sees a canvas edit undone while it was off, with manual settings" do
    enable_maintenance!()
    await_flow_loaded!()
    pid = Process.whereis(HalC2Plugins.Maintenance)
    await_until!(fn -> if :sys.get_state(pid).flow_synced, do: true end)

    assert {:ok, _} =
             Plugins.handle("saveSettings", %{
               "id" => "maintenance",
               "settings" => %{"schedule" => "manual"}
             })

    settle(pid)
    assert {:ok, _} = Plugins.handle("disable", %{"id" => "maintenance"})
    edit_schedule_node!(%{"timeOfDay" => "07:30", "weekdays" => []})
    edit_schedule_node!(%{"timeOfDay" => "06:00", "weekdays" => [1]})
    enable_maintenance!()

    pid = await_until!(fn -> Process.whereis(HalC2Plugins.Maintenance) end)
    await_until!(fn -> if :sys.get_state(pid).flow_synced, do: true end)
    settle(pid)

    assert %{"schedule" => "weekly", "weekday" => "monday", "time" => "06:00"} =
             GenServer.call(pid, :snapshot)["schedule"]
  end

  # #3022: the save made while off was lost to the canvas schedule adopted before it.
  test "pushes settings saved while it was off when it comes back on" do
    enable_maintenance!()
    await_flow_loaded!()
    pid = Process.whereis(HalC2Plugins.Maintenance)
    await_until!(fn -> if :sys.get_state(pid).flow_synced, do: true end)

    edit_schedule_node!(%{"timeOfDay" => "08:15", "weekdays" => [1, 5]})

    await_until!(fn ->
      if GenServer.call(pid, :snapshot)["schedule"]["schedule"] == "custom", do: true
    end)

    settle(pid)
    assert {:ok, _} = Plugins.handle("disable", %{"id" => "maintenance"})

    assert {:ok, _} =
             Plugins.handle("saveSettings", %{
               "id" => "maintenance",
               "settings" => %{"schedule" => "daily", "time" => "06:00"}
             })

    enable_maintenance!()

    pid = await_until!(fn -> Process.whereis(HalC2Plugins.Maintenance) end)
    await_schedule_node!(&(&1["config"]["timeOfDay"] == "06:00"))
    settle(pid)

    assert %{"timeOfDay" => "06:00", "weekdays" => []} = schedule_node()["config"]

    assert %{"schedule" => "daily", "time" => "06:00"} =
             GenServer.call(pid, :snapshot)["schedule"]
  end

  test "does not start a repository twice concurrently while it is still pending under overlapping custom triggers" do
    enable_maintenance!()
    await_flow_loaded!()

    assert {:ok, _} =
             Plugins.handle("saveSettings", %{
               "id" => "maintenance",
               "settings" => %{
                 "repositories" => ["acme/first", "acme/second"],
                 "concurrency" => 3
               }
             })

    assert {:ok, _} =
             Flows.update_node(%{
               "flowId" => @flow_id,
               "nodeId" => "schedule",
               "config" => %{"timeOfDay" => "", "weekdays" => [], "everyMinutes" => 60}
             })

    await_until!(fn ->
      s = :sys.get_state(HalC2Plugins.Maintenance)
      if s.schedule_override == :custom, do: s
    end)

    parent = self()

    caller1 =
      spawn(fn ->
        reply =
          GenServer.call(
            HalC2Plugins.Maintenance,
            {:plan_due, %{"firedAt" => "2026-04-20T08:00:00Z"}}
          )

        send(parent, {:planned1, reply})
        Process.sleep(:infinity)
      end)

    on_exit(fn ->
      if Process.alive?(caller1), do: Process.exit(caller1, :kill)
    end)

    assert_receive {:planned1, {:ok, ["acme/first", "acme/second"], _settings}}, 2_000

    reserved = :sys.get_state(HalC2Plugins.Maintenance)
    assert Map.keys(reserved.pending) |> Enum.sort() == ["acme/first", "acme/second"]
    assert map_size(reserved.pending_monitors) == 1

    # Concurrency is 3 with 2 pending (room = 1), yet an overlapping custom trigger must
    # not re-select either repository while its first start is still pending.
    assert {:ok, [], _settings} =
             GenServer.call(
               HalC2Plugins.Maintenance,
               {:plan_due, %{"firedAt" => "2026-04-20T09:00:00Z"}}
             )

    after_overlap = :sys.get_state(HalC2Plugins.Maintenance)
    assert after_overlap.pending == reserved.pending
    assert map_size(after_overlap.pending_monitors) == 1

    # Free acme/second while keeping acme/first pending (room = 2).
    now_ms = System.system_time(:millisecond)

    send(
      HalC2Plugins.Maintenance,
      {:scheduled_failed,
       %{
         "id" => "fail-second",
         "repository" => "acme/second",
         "trigger" => "scheduled",
         "status" => "failed",
         "createdAt" => now_ms,
         "finishedAt" => now_ms,
         "error" => "no project"
       }}
    )

    state_one_pending =
      await_until!(fn ->
        s = :sys.get_state(HalC2Plugins.Maintenance)
        if Map.keys(s.pending) == ["acme/first"], do: s
      end)

    first_pending_value = state_one_pending.pending["acme/first"]

    # Another overlapping custom trigger must skip the pending acme/first and start
    # only the unheld acme/second, keeping concurrency and pending accounting exact.
    caller2 =
      spawn(fn ->
        reply =
          GenServer.call(
            HalC2Plugins.Maintenance,
            {:plan_due, %{"firedAt" => "2026-04-20T10:00:00Z"}}
          )

        send(parent, {:planned2, reply})
        Process.sleep(:infinity)
      end)

    on_exit(fn ->
      if Process.alive?(caller2), do: Process.exit(caller2, :kill)
    end)

    assert_receive {:planned2, {:ok, ["acme/second"], _settings}}, 2_000

    final_state = :sys.get_state(HalC2Plugins.Maintenance)
    assert Map.keys(final_state.pending) |> Enum.sort() == ["acme/first", "acme/second"]
    assert final_state.pending["acme/first"] == first_pending_value
    assert map_size(final_state.pending_monitors) == 2
  end

  defp hide_flow_entry! do
    flow = StreamState.get(Streams.state(Flows.index()), "flow")[@flow_id]
    assert flow != nil

    :ok =
      Streams.transact(Flows.index(), :flow, fn _ ->
        {[{"flow", @flow_id, Patch.delete()}], :ok}
      end)

    flow
  end

  defp restore_flow_entry!(flow) do
    :ok =
      Streams.transact(Flows.index(), :flow, fn _ ->
        {[{"flow", @flow_id, Patch.diff(nil, flow)}], :ok}
      end)
  end

  # A `:streams_hook`: holds the Maintenance plugin once, on its way to push its
  # settings to the flow's schedule node (`edit_schedule_node/2`), until the test's go.
  def hold_schedule_push(test, :ensured, "flow:" <> @flow_id) do
    with pid when pid == self() <- Process.whereis(HalC2Plugins.Maintenance),
         {:current_stacktrace, stack} <- Process.info(self(), :current_stacktrace),
         true <- Enum.any?(stack, &match?({_, :edit_schedule_node, _, _}, &1)),
         nil <- Process.put(:held_schedule_push, true) do
      send(test, {:held_schedule_push, self()})

      receive do
        :go -> :ok
      after
        10_000 -> :ok
      end
    end

    :ok
  end

  def hold_schedule_push(_test, _stage, _stream_id), do: :ok

  # A `:streams_hook`: holds the Maintenance plugin once, if a push of its settings
  # reads the schedule node again (after writing it, or after the start-up sync read
  # it), until the test's go.
  def hold_schedule_read_back(test, :ensured, "flow:" <> @flow_id) do
    with pid when pid == self() <- Process.whereis(HalC2Plugins.Maintenance),
         {:current_stacktrace, stack} <- Process.info(self(), :current_stacktrace),
         true <- Enum.any?(stack, &match?({_, :push_settings_to_flow, _, _}, &1)),
         true <- Enum.any?(stack, &match?({_, :flow_schedule_node, _, _}, &1)),
         nil <- Process.put(:held_schedule_read_back, true) do
      send(test, {:held_schedule_read_back, self()})

      receive do
        :go -> :ok
      after
        10_000 -> :ok
      end
    end

    :ok
  end

  def hold_schedule_read_back(_test, _stage, _stream_id), do: :ok

  defp settle(pid) do
    :sys.get_state(pid)

    with {:message_queue_len, n} when n > 0 <- Process.info(pid, :message_queue_len),
         do: settle(pid)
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

  defp edit_schedule_node!(config) do
    assert {:ok, _} =
             Flows.update_node(%{
               "flowId" => @flow_id,
               "nodeId" => "schedule",
               "config" => config
             })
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

      value ->
        value
    end
  end
end
