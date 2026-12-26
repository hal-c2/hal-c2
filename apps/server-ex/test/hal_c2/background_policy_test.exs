defmodule HalC2.BackgroundPolicyTest do
  use ExUnit.Case, async: false

  alias HalC2.BackgroundPolicy

  @scope %{"type" => "vcs-status", "cwd" => "/repo"}

  @moduletag :tmp_dir

  # Settings read and write under the home, which the module before may have left
  # holding a settings.json that cannot be read. The MC's own power probe reads no
  # supplies but the ones a test makes: the host's own come and go (a USB-C source).
  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    # Put back, not deleted: without config/test.exs's nil, later tests read the host's.
    previous = Application.fetch_env!(:hal_c2, :power_supply_dir)
    on_exit(fn -> Application.put_env(:hal_c2, :power_supply_dir, previous) end)
    Application.put_env(:hal_c2, :power_supply_dir, Path.join(dir, "no-power-supplies"))
    start_supervised!(HalC2.Settings)
    start_supervised!(BackgroundPolicy)
    :ok
  end

  defp report(pid, fields) do
    lease =
      Map.merge(
        %{
          "clientId" => "tab-1",
          "clientKind" => "web",
          "visible" => true,
          "focused" => true,
          "recentlyInteracted" => false,
          "scopes" => [@scope],
          "observedAt" => "2026-09-24T00:00:00.000Z"
        },
        fields
      )

    BackgroundPolicy.report_client_activity("session-1", pid, lease)
  end

  defp power(fields) do
    BackgroundPolicy.report_host_power(
      Map.merge(
        %{
          "source" => "electron-main",
          "stale" => false,
          "suspended" => false,
          "locked" => "false",
          "onBattery" => "false",
          "lowPowerMode" => "false",
          "thermalState" => "nominal",
          "updatedAt" => DateTime.to_iso8601(DateTime.utc_now())
        },
        fields
      )
    )
  end

  test "work for no one scope runs while any client is in front and nothing is constrained" do
    refute BackgroundPolicy.run_work?()

    report(self(), %{"visible" => false, "focused" => false})
    refute BackgroundPolicy.run_work?()

    report(self(), %{"scopes" => []})
    assert BackgroundPolicy.run_work?()

    power(%{"locked" => "true"})
    refute BackgroundPolicy.run_work?()

    # An MC without the policy (tools, tests) does its work.
    :ok = stop_supervised(BackgroundPolicy)
    assert BackgroundPolicy.run_work?()
  end

  test "work for a scope runs only while a client in front shows it" do
    refute BackgroundPolicy.run_scope_work?(@scope)

    report(self(), %{})
    assert BackgroundPolicy.run_scope_work?(@scope)
    refute BackgroundPolicy.run_scope_work?(%{"type" => "vcs-status", "cwd" => "/other"})

    report(self(), %{"focused" => false})
    refute BackgroundPolicy.run_scope_work?(@scope)

    assert %{"activeForegroundLeaseCount" => 0, "activeScopeKeys" => ["vcs-status:/repo"]} =
             BackgroundPolicy.snapshot()
  end

  test "a locked host pauses it, and a closed socket takes its leases along" do
    client = spawn(fn -> Process.sleep(:infinity) end)
    report(client, %{})
    assert BackgroundPolicy.run_scope_work?(@scope)

    power(%{"locked" => "true"})
    refute BackgroundPolicy.run_scope_work?(@scope)
    power(%{"locked" => "false"})
    assert BackgroundPolicy.run_scope_work?(@scope)

    ref = Process.monitor(client)
    Process.exit(client, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    assert %{"leases" => []} = BackgroundPolicy.snapshot()
  end

  # #2205: the held reading is the MC's own, stamped with the MC's clock, and the
  # desktop's clock lags it by a minute.
  test "a desktop's report replaces the MC's reading even when the desktop's clock lags",
       %{tmp_dir: dir} do
    ago = &DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), -&1, :second))

    assert %{"hostPower" => %{"source" => "unknown"}} = BackgroundPolicy.snapshot()
    power(%{"locked" => "true", "updatedAt" => ago.(60)})
    assert %{"hostPower" => %{"source" => "electron-main"}} = BackgroundPolicy.snapshot()

    supply = Path.join(dir, "power_supply/AC")
    File.mkdir_p!(supply)
    File.write!(Path.join(supply, "type"), "Mains\n")
    File.write!(Path.join(supply, "online"), "1\n")
    Application.put_env(:hal_c2, :power_supply_dir, Path.dirname(supply))
    Application.put_env(:hal_c2, :os_type, {:unix, :linux})

    on_exit(fn -> Application.delete_env(:hal_c2, :os_type) end)

    stop_supervised!(BackgroundPolicy)
    start_supervised!(BackgroundPolicy)
    assert %{"hostPower" => %{"source" => "node-linux"}} = BackgroundPolicy.snapshot()

    power(%{"locked" => "true", "updatedAt" => ago.(60)})

    assert %{"hostPower" => %{"source" => "electron-main", "locked" => "true"}} =
             BackgroundPolicy.snapshot()

    # Two reports share the desktop's clock, so an older one is still dropped.
    power(%{"locked" => "false", "updatedAt" => ago.(120)})
    assert %{"hostPower" => %{"locked" => "true"}} = BackgroundPolicy.snapshot()
  end

  # Upstream #13253: coming back to the window reads a watched checkout's local status
  # again (the test stands in for its watcher), and only on the way to the front.
  test "a client coming to the front has the checkouts it shows read again" do
    start_supervised!({Registry, keys: :unique, name: HalC2.Vcs.Registry})
    {:ok, _} = Registry.register(HalC2.Vcs.Registry, "/repo", nil)

    report(self(), %{"focused" => false})
    BackgroundPolicy.snapshot()
    refute_received {:"$gen_cast", :refresh}

    report(self(), %{})
    BackgroundPolicy.snapshot()
    assert_received {:"$gen_cast", :refresh}

    report(self(), %{})
    BackgroundPolicy.snapshot()
    refute_received {:"$gen_cast", :refresh}

    report(self(), %{"focused" => false})
    report(self(), %{"recentlyInteracted" => true, "focused" => false})
    BackgroundPolicy.snapshot()
    assert_received {:"$gen_cast", :refresh}
  end

  # The report's stamp is the desktop's clock; staleness is judged from when the MC received
  # it, so a desktop whose clock is ten minutes off either way reads fresh, not stale forever.
  test "a report stamped ten minutes off the MC's clock, received now, reads fresh" do
    # The MC's own reading has no receive age.
    assert {%{"source" => "unknown"}, nil} = BackgroundPolicy.host_power()

    for minutes <- [-10, 10] do
      stop_supervised!(BackgroundPolicy)
      start_supervised!(BackgroundPolicy)
      at = DateTime.utc_now() |> DateTime.add(minutes, :minute) |> DateTime.to_iso8601()
      power(%{"updatedAt" => at})

      assert {%{"source" => "electron-main"} = held, age} = BackgroundPolicy.host_power()
      assert age in 0..1_000
      assert %{"stale" => false} = HalC2.Diagnostics.power_view(held, age), "#{minutes} min"
      assert %{"stale" => true} = HalC2.Diagnostics.power_view(held, 151_000)
    end
  end

  # A report may carry the MC's own sources; the probe then replaces it, and the reading it
  # holds is the MC's, with no receive age.
  test "a probe that replaces a reported reading gives it no receive age", %{tmp_dir: dir} do
    power(%{"source" => "unknown"})
    assert {%{"source" => "unknown"}, age} = BackgroundPolicy.host_power()
    assert is_integer(age)

    supply = Path.join(dir, "power_supply/AC")
    File.mkdir_p!(supply)
    File.write!(Path.join(supply, "type"), "Mains\n")
    File.write!(Path.join(supply, "online"), "1\n")
    Application.put_env(:hal_c2, :power_supply_dir, Path.dirname(supply))
    Application.put_env(:hal_c2, :os_type, {:unix, :linux})

    on_exit(fn -> Application.delete_env(:hal_c2, :os_type) end)

    send(BackgroundPolicy, :probe_power)
    assert {%{"source" => "node-linux"}, nil} = BackgroundPolicy.host_power()
  end

  test "the battery saver profile turns automatic fetches off" do
    {_, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(%{"backgroundActivity" => %{"profile" => "battery-saver"}}, version)

    assert %{"automaticGitFetchInterval" => 0, "pauseWhenOnBattery" => true} =
             BackgroundPolicy.settings()
  end
end
