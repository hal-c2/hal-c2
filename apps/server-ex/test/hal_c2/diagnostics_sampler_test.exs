defmodule HalC2.DiagnosticsSamplerTest do
  # The sampler is a named process, as is the host power it reads.
  use ExUnit.Case, async: false

  alias HalC2.Diagnostics

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    start_supervised!(HalC2.Settings)
    start_supervised!(HalC2.BackgroundPolicy)
    start_supervised!(Diagnostics)
    watcher = spawn_link(fn -> Process.sleep(:infinity) end)
    %{watcher: watcher}
  end

  defp samples, do: length(:sys.get_state(Diagnostics).samples)

  test "a sample already on its way when the last watcher left is not taken", %{watcher: pid} do
    {:ok, _} = Diagnostics.subscribe(pid)
    taken = samples()

    Diagnostics.unsubscribe(pid)
    # As if the timer fired just before the unsubscribe was handled.
    send(Diagnostics, :sample)

    assert samples() == taken
    assert %{timer: nil, interval: 0} = :sys.get_state(Diagnostics)
  end

  test "samples an hour old are not counted once nobody watches" do
    {:ok, %{"snapshot" => snapshot}} = Diagnostics.retry()
    peak = snapshot["groups"]["backend"]["peakRssBytes"]

    # An hour-old sample with far more memory in use, and no sample since to drop it.
    :sys.replace_state(Diagnostics, fn %{samples: [{_, rows} | _] = samples} = state ->
      old = Enum.map(rows, &%{&1 | rss: &1.rss + 1_000_000_000_000})
      %{state | samples: samples ++ [{System.system_time(:millisecond) - 3_600_001, old}]}
    end)

    assert {:ok, %{"retainedSampleCount" => 1}} =
             Diagnostics.telemetry_history(%{"windowMs" => 3_600_000, "bucketMs" => 60_000})

    assert Diagnostics.snapshot()["groups"]["backend"]["peakRssBytes"] == peak
  end

  test "an upgrade gives a sampler from before the armed interval it shows", %{watcher: pid} do
    idle = %{samples: [], watchers: %{}, timer: nil}
    assert {:ok, %{interval: 0, timer: nil}} = Diagnostics.code_change(nil, idle, [])

    old = Process.send_after(self(), :sample, 15_000)

    assert {:ok, %{interval: 2_000, timer: timer}} =
             Diagnostics.code_change(nil, %{idle | watchers: %{pid => nil}, timer: old}, [])

    assert Process.read_timer(old) == false
    assert Process.read_timer(timer) in 1..2_000
  end

  # The interval shown is the armed timer's until the next sample picks up the new power.
  test "the interval shown is the one the next sample is scheduled at", %{watcher: pid} do
    {:ok, %{"sampleIntervalMs" => 2_000}} = Diagnostics.subscribe(pid)

    HalC2.BackgroundPolicy.report_host_power(%{
      "source" => "electron-main",
      "idle" => "false",
      "idleSeconds" => 0,
      "locked" => "false",
      "suspended" => false,
      "onBattery" => "true",
      "lowPowerMode" => "false",
      "thermalState" => "nominal",
      "stale" => false,
      "updatedAt" => DateTime.to_iso8601(DateTime.utc_now())
    })

    # A call after the cast: the report has landed.
    HalC2.BackgroundPolicy.host_power()

    assert Diagnostics.snapshot()["sampleIntervalMs"] == 2_000
    assert %{timer: timer, interval: 2_000} = :sys.get_state(Diagnostics)
    # Fired already, or due within the 2 seconds it was armed with.
    remaining = Process.read_timer(timer)
    assert remaining == false or remaining <= 2_000

    {:ok, %{"snapshot" => snapshot}} = Diagnostics.retry()
    assert snapshot["sampleIntervalMs"] == 5_000
    assert %{timer: timer, interval: 5_000} = :sys.get_state(Diagnostics)
    assert Process.read_timer(timer) in 2_001..5_000
  end
end
