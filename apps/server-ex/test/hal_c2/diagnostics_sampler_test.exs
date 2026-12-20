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

  defp put_env(key, value) do
    Application.put_env(:hal_c2, key, value)
    on_exit(fn -> Application.delete_env(:hal_c2, key) end)
  end

  # CPU counters that tell the test when a host read starts and hold it until let go.
  defp held_counters do
    test = self()

    put_env(:cpu_counters, fn ->
      unless Process.put(:asked, true) do
        send(test, {:reading, self()})

        # Let go by the test; the bound only keeps a failed test from leaving it behind.
        receive do
          :go -> :ok
        after
          30_000 -> :ok
        end
      end

      {:ok, {0, 100, 1}}
    end)
  end

  test "a host reading is shared from when it was taken, not from when the sampler heard of it" do
    held_counters()
    asking = Task.async(fn -> Diagnostics.host() end)
    assert_receive {:reading, reader}, 5_000
    watch = Process.monitor(reader)

    # The reading finishes while the sampler is busy, and is handled only after.
    :ok = :sys.suspend(Diagnostics)
    send(reader, :go)
    assert_receive {:DOWN, ^watch, :process, ^reader, _}, 5_000
    taken_by = System.monotonic_time(:millisecond)
    :ok = :sys.resume(Diagnostics)

    assert {:ok, reading} = Task.await(asking)
    assert [{:host, at, ^reading}] = :ets.lookup(HalC2.Diagnostics.Host, :host)
    assert at <= taken_by
  end

  test "placing a thread reads the host without waiting on the sampler" do
    {:ok, cached} = Diagnostics.host()
    :ok = :sys.suspend(Diagnostics)

    try do
      # The fresh reading, then one of its own once readings are no longer shared.
      assert Diagnostics.host_reading() == cached
      put_env(:host_reading_ttl_ms, 0)
      assert %{"totalMemoryBytes" => total} = Diagnostics.host_reading()
      assert is_integer(total)
    after
      :sys.resume(Diagnostics)
    end
  end

  # The wall clock stepped back between two samples: the one stamped before the window is
  # not in it, and each sample in the window keeps what its processes added.
  test "a sample the clock put before the window is left out of it, after one inside" do
    {:ok, _} = Diagnostics.retry()
    now = System.system_time(:millisecond)
    %{samples: [{_, [row | _]} | _]} = :sys.get_state(Diagnostics)
    row = %{row | pid: 90_000_010, started: now - 3_600_000}
    read = fn mib -> [%{row | io: {mib * 1_048_576, 0}}] end

    # Newest first, as the sampler keeps them; the third was stamped before the second.
    :sys.replace_state(Diagnostics, fn state ->
      %{
        state
        | samples: [
            {now - 10_000, read.(3)},
            {now - 35_000, read.(1)},
            {now - 20_000, read.(1)},
            {now - 50_000, read.(0)}
          ]
      }
    end)

    {:ok, history} =
      Diagnostics.telemetry_history(%{"windowMs" => 30_000, "bucketMs" => 1_000})

    started = for b <- history["buckets"], do: b["startedAt"]
    from = DateTime.from_unix!(now - 30_000, :millisecond)
    assert length(started) == 2

    assert Enum.all?(
             started,
             &(DateTime.compare(elem(DateTime.from_iso8601(&1), 1), from) == :gt)
           )

    # The last sample's 2 MiB, mostly inside the window, is in a bucket and in the process.
    [process] = Enum.filter(history["topProcesses"], &(&1["identity"]["pid"] == 90_000_010))
    counted = history["buckets"] |> Enum.map(& &1["ioReadBytes"]) |> Enum.sum()
    assert process["ioReadBytes"] > 1_048_576
    assert counted >= process["ioReadBytes"]
  end

  test "a message the sampler does not know, such as a reply meant for older code, is ignored" do
    sampler = Process.whereis(Diagnostics)
    send(Diagnostics, {make_ref(), %{"cpuUtilization" => nil}})
    _ = :sys.get_state(Diagnostics)
    assert Process.whereis(Diagnostics) == sampler
  end
end
