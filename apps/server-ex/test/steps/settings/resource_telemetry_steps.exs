defmodule HalC2.Steps.Settings.ResourceTelemetry do
  @moduledoc """
  The resource monitor on an MC: the `resourceTelemetry` socket shape streams a
  snapshot after every sample (every 2s while watched, only on request otherwise), and the
  sampler keeps an hour of samples (`HalC2.Diagnostics`).
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Test.WsClient

  @hour 60 * 60_000

  step "the user watches the resource monitor", context do
    watch(context)
  end

  defp watch(context) do
    Mc.ensure(HalC2.Diagnostics)

    client =
      context
      |> World.client("monitor")
      |> Mc.sub(1, %{"type" => "resourceTelemetry", "mc" => Atom.to_string(node())})

    {%{"snapshot" => snapshot}, client} = Mc.await(client, &(&1["t"] == "resourceTelemetry"))
    context |> World.put_client("monitor", client) |> Map.put(:snapshot, snapshot)
  end

  step "a fresh snapshot of the process tree arrives every few seconds", context do
    assert context.snapshot["sampleIntervalMs"] == 2_000

    {%{"snapshot" => next}, client} =
      Mc.await(World.client(context, "monitor"), &(&1["t"] == "resourceTelemetry"), 3_000)

    assert next["readAt"] > context.snapshot["readAt"]
    assert [%{"category" => "server", "depth" => 0} | _] = next["processes"]
    World.put_client(context, "monitor", client)
  end

  step "no client watches the resource monitor", context do
    Mc.ensure(HalC2.Diagnostics)
    assert :sys.get_state(HalC2.Diagnostics).watchers == %{}
    context
  end

  step "the MC takes no samples on its own", context do
    assert %{timer: nil} = :sys.get_state(HalC2.Diagnostics)
    context
  end

  step "the monitor's interval reads \"On demand\"", context do
    assert HalC2.Diagnostics.snapshot()["sampleIntervalMs"] == 0
    context
  end

  step "a client starts watching the resource monitor", context do
    watch(context)
  end

  step "the MC samples at the watched cadence", context do
    assert context.snapshot["sampleIntervalMs"] == 2_000
    assert %{timer: timer} = :sys.get_state(HalC2.Diagnostics)
    assert is_reference(timer)
    context
  end

  step "the last client stops watching", context do
    client = context |> World.client("monitor") |> Mc.unsub(1)
    # The socket handles frames in order, so the pong means the unsubscribe landed.
    client = WsClient.send_json(client, %{"t" => "ping"})
    {_pong, client} = Mc.await(client, &(&1["t"] == "pong"))
    World.put_client(context, "monitor", client)
  end

  step "the MC stops sampling again", context do
    assert %{watchers: watchers, timer: nil} = :sys.get_state(HalC2.Diagnostics)
    assert watchers == %{}
    assert HalC2.Diagnostics.snapshot()["sampleIntervalMs"] == 0
    context
  end

  # Samples an hour and more old are dropped when the next sample is taken.
  step "it keeps at most one hour of samples", context do
    {{:ok, %{"retainedSampleCount" => before}}, context} = history(context, 3 * @hour)
    World.add_resource_samples([@hour - 60_000, @hour + 60_000, 2 * @hour])
    {{:ok, _}, context} = World.call(context, "server.retryResourceTelemetry")

    {{:ok, %{"retainedSampleCount" => after_retry, "buckets" => buckets}}, context} =
      history(context, 3 * @hour)

    assert after_retry == before + 2
    oldest = System.system_time(:millisecond) - @hour - 60_000

    for bucket <- buckets do
      {:ok, ended, _} = DateTime.from_iso8601(bucket["endedAt"])
      assert DateTime.to_unix(ended, :millisecond) >= oldest
    end

    context
  end

  step "the user retries the resource monitor", context do
    Mc.ensure(HalC2.Diagnostics)
    asked = DateTime.utc_now() |> DateTime.truncate(:millisecond)
    {reply, context} = World.call(context, "server.retryResourceTelemetry")
    Map.merge(context, %{reply: reply, asked: asked})
  end

  step "a new snapshot is taken immediately", context do
    assert {:ok, %{"accepted" => true, "snapshot" => snapshot}} = context.reply
    {:ok, read, _} = DateTime.from_iso8601(snapshot["readAt"])
    assert DateTime.compare(read, context.asked) != :lt
    assert snapshot["processes"] != []
    context
  end

  step "host power state is shown as unavailable", context do
    snapshot = context.snapshot
    assert %{"source" => "unknown", "onBattery" => "unknown", "stale" => true} = snapshot["power"]
    assert snapshot["health"]["desktop"]["status"] == "unavailable"
    assert snapshot["processes"] != []
    context
  end

  step "a client reported the host's power state to the MC", context do
    report_power(%{})
    context
  end

  # The MC's stamp of when the report arrived is the clock: it is moved back past the
  # reporting interval plus the grace period, so no time is waited.
  step "no newer report arrives for longer than the reporting interval plus a grace period",
       context do
    Mc.ensure(HalC2.BackgroundPolicy)

    :sys.replace_state(HalC2.BackgroundPolicy, fn state ->
      %{state | power_received: state.power_received - (120 + 30 + 1) * 1_000}
    end)

    context
  end

  step "the MC's resource snapshots give the host power as stale rather than current", context do
    Mc.ensure(HalC2.Diagnostics)
    {:ok, %{"snapshot" => %{"power" => power}}} = HalC2.Diagnostics.retry()
    assert %{"source" => "electron-main", "stale" => true} = power
    context
  end

  step "the host is on battery or in low power mode or thermally throttled", context do
    report_power(%{"onBattery" => "true"})
    context
  end

  step "samples arrive every five seconds on battery", context do
    assert context.snapshot["sampleIntervalMs"] == 5_000
    assert read_timer() in 2_001..5_000
    context
  end

  step "every fifteen seconds when the host is in low power mode, locked, suspended or thermally throttled",
       context do
    for fields <- [
          %{"lowPowerMode" => "true"},
          %{"locked" => "true"},
          %{"suspended" => true},
          %{"thermalState" => "serious"}
        ] do
      report_power(fields)
      {:ok, %{"snapshot" => snapshot}} = HalC2.Diagnostics.retry()
      assert snapshot["sampleIntervalMs"] == 15_000, inspect(fields)
      assert read_timer() in 5_001..15_000
    end

    context
  end

  defp report_power(fields) do
    Mc.ensure(HalC2.Settings)
    Mc.ensure(HalC2.BackgroundPolicy)

    HalC2.BackgroundPolicy.report_host_power(
      Map.merge(
        %{
          "source" => "electron-main",
          "idle" => "false",
          "idleSeconds" => 0,
          "locked" => "false",
          "suspended" => false,
          "onBattery" => "false",
          "lowPowerMode" => "false",
          "thermalState" => "nominal",
          "stale" => false,
          "updatedAt" => World.iso_from_now(0)
        },
        fields
      )
    )

    # A call after the cast: the report has landed.
    HalC2.BackgroundPolicy.snapshot()
  end

  defp read_timer do
    %{timer: timer} = :sys.get_state(HalC2.Diagnostics)
    Process.read_timer(timer)
  end

  # Through the MC's own writers: a span while tracing is on, and a provider's
  # line while provider event logging is on.
  step "the MC has written trace records and provider event logs", context do
    Mc.ensure(HalC2.Diagnostics)
    World.put_app_env(:trace, true)
    World.put_app_env(:provider_event_log, true)

    for _ <- 1..2,
        do: HalC2.Traces.finished("monitor.test", %{}, System.system_time(:millisecond))

    line = JSON.encode!(%{"method" => "turn/completed", "params" => %{"turnId" => "turn-1"}})
    HalC2.ProviderLog.native("thread-1", line)
    context
  end

  # Application I/O is the instrumented, per-operation attribution. The storage
  # counters each process reports from /proc/<pid>/io are separate
  # (mc/platform/diagnostics.feature, "The MC reports per-process I/O").
  step "logical bytes read and written are shown per operation", context do
    entries = context.snapshot["attribution"]["entries"]

    trace = Enum.find(entries, &(&1["component"] == "server-trace"))
    provider = Enum.find(entries, &(&1["component"] == "provider-event-log"))

    # Every record appended to the trace file: the two spans written above, and whatever
    # else the MC traced meanwhile (the monitor's own socket upgrade is an HTTP request).
    records = HalC2.Traces.path() |> File.read!() |> String.split("\n", trim: true)
    assert Enum.count(records, &(JSON.decode!(&1)["name"] == "monitor.test")) == 2
    count = length(records)
    assert %{"operation" => "append", "count" => ^count, "logicalReadBytes" => 0} = trace
    assert %{"operation" => "native.append", "count" => 1} = provider

    assert trace["logicalWriteBytes"] == File.stat!(HalC2.Traces.path()).size
    assert provider["logicalWriteBytes"] == File.stat!(HalC2.ProviderLog.path("thread-1")).size

    # The most written first.
    writes = Enum.map(entries, & &1["logicalWriteBytes"])
    assert writes == Enum.sort(writes, :desc)
    context
  end

  defp history(context, window) do
    World.call(context, "server.getResourceTelemetryHistory", %{
      "windowMs" => window,
      "bucketMs" => 60_000
    })
  end
end
