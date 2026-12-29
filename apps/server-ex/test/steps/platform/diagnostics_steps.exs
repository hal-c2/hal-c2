defmodule HalC2.Steps.Platform.Diagnostics do
  @moduledoc "Steps for features/mc/platform/diagnostics.feature."
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.{Terminal, World}
  alias HalC2.Test.WsClient

  @hour 3_600_000

  # --- helpers ---------------------------------------------------------------------

  defp put_env(key, value), do: World.put_app_env(key, value)

  defp rpc!(context, method, payload \\ %{}) do
    {result, context} = World.call!(context, method, payload)
    {result, context}
  end

  # The services a provider turn, a terminal and the sampler need.
  defp services do
    World.provider_services()
    Mc.ensure(HalC2.Diagnostics)
  end

  defp fake_codex(context) do
    services()
    World.fake_codex(context)
  end

  defp send_message(context, text), do: World.socket_message(context, "main", text)

  defp await_run(context, fun), do: World.await_run(context, "main", fun)

  defp processes(context) do
    {result, context} = rpc!(context, "server.getProcessDiagnostics")
    {result["processes"], context}
  end

  defp provider_process(processes),
    do: Enum.find(processes, &(&1["command"] =~ ~r{/codex\s}))

  # The client's ServerConfig, as the config subscription delivers it.
  defp server_config(context) do
    client =
      World.client(context)
      |> Mc.sub(9, %{"type" => "config", "environment" => context.mc.environment})

    {frame, client} = Mc.await_config(client, 9)
    {frame["config"], World.put_client(context, client)}
  end

  defp snapshot, do: elem(HalC2.Diagnostics.retry(), 1)["snapshot"]

  defp timer_ms do
    %{timer: timer} = :sys.get_state(HalC2.Diagnostics)
    Process.read_timer(timer)
  end

  defp follow(context) do
    client = World.client(context) |> Mc.sub(7, telemetry_shape())
    {frame, client} = Mc.await(client, &(&1["t"] == "resourceTelemetry" and &1["id"] == 7))
    context |> World.put_client(client) |> Map.put(:telemetry, frame["snapshot"])
  end

  defp telemetry_shape, do: %{"type" => "resourceTelemetry", "mc" => Atom.to_string(node())}

  # OTLP JSON for one client span.
  defp otlp_spans(name) do
    now = System.system_time(:nanosecond)

    %{
      "resourceSpans" => [
        %{
          "resource" => %{
            "attributes" => [
              %{"key" => "service.name", "value" => %{"stringValue" => "hal-c2-web"}}
            ]
          },
          "scopeSpans" => [
            %{
              "scope" => %{"name" => "hal-c2-web"},
              "spans" => [
                %{
                  "traceId" => "0af7651916cd43dd8448eb211c80319c",
                  "spanId" => "b7ad6b7169203331",
                  "name" => name,
                  "kind" => 3,
                  "startTimeUnixNano" => Integer.to_string(now - 5_000_000),
                  "endTimeUnixNano" => Integer.to_string(now),
                  "attributes" => [%{"key" => "route", "value" => %{"stringValue" => "/chat"}}],
                  "events" => [],
                  "links" => [],
                  "status" => %{"code" => 1}
                }
              ]
            }
          ]
        }
      ]
    }
  end

  defp post_spans(context, name) do
    response =
      Mc.request(context.mc, :post, "/api/observability/v1/traces",
        bearer: context.access_token,
        json: otlp_spans(name)
      )

    Map.put(context, :response, response)
  end

  defp paired(context) do
    {:ok, access, _expires, _scopes} =
      HalC2.Auth.exchange(HalC2.Auth.create_pairing_token(context.mc.store), %{"label" => "Web"})

    Map.put(context, :access_token, access)
  end

  # A provider process speaking JSON-RPC, scripted in Python, of `thread` if one is named.
  defp scripted_provider(context, script, thread \\ nil) do
    path = Path.join(Mc.tmp_dir(context.mc, "provider"), "provider.py")
    File.write!(path, script)

    {:ok, conn} =
      HalC2.JsonRpc.Connection.start_link(
        cmd: ["python3", "-u", path],
        handler: self(),
        log: "thread-logged",
        durable: thread
      )

    # Linked to the scenario, the connection and its process end with it.
    Map.put(context, :conn, conn)
  end

  defp log_records do
    "thread-logged"
    |> HalC2.ProviderLog.path()
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(fn line ->
      assert [_, json] = Regex.run(~r/^\[[^\]]+\] NTIVE: (.*)$/, line)
      {byte_size(json), JSON.decode!(json)}
    end)
  end

  # --- background ------------------------------------------------------------------

  step "a running MC that started a provider and a terminal", context do
    context =
      context
      |> fake_codex()
      |> World.create_project("widgets")
      |> World.create_thread("main", "widgets")
      |> send_message("wait for me")

    await_run(context, &(&1["status"] == "running"))

    {_snapshot, context} =
      rpc!(context, "terminal.open", %{
        "threadId" => World.thread_id(context, "main"),
        "terminalId" => "default",
        "cwd" => World.project(context, "widgets").root
      })

    # The MC samples what it started.
    snapshot = snapshot()
    categories = Enum.map(snapshot["processes"], & &1["category"])
    assert "provider-root" in categories and "terminal-root" in categories
    context
  end

  # --- sampling --------------------------------------------------------------------

  step "nobody watches the resource monitor", context do
    assert %{watchers: watchers} = :sys.get_state(HalC2.Diagnostics)
    assert watchers == %{}
    context
  end

  step "the MC takes no samples of the processes under it on its own", context do
    assert %{timer: nil} = :sys.get_state(HalC2.Diagnostics)
    assert snapshot()["sampleIntervalMs"] == 0
    context
  end

  step "a client follows the MC's resource telemetry", context do
    follow(context)
  end

  step "the MC samples every two seconds", context do
    assert context.telemetry["sampleIntervalMs"] == 2_000
    assert timer_ms() in 1..2_000
    context
  end

  step "each sample is pushed to the client", context do
    # The next tick of the sampler, without waiting two seconds for it.
    send(HalC2.Diagnostics, :sample)
    client = World.client(context)
    {frame, client} = Mc.await(client, &(&1["t"] == "resourceTelemetry" and &1["id"] == 7))
    assert frame["snapshot"]["readAt"] >= context.telemetry["readAt"]
    assert frame["snapshot"]["processes"] != []
    World.put_client(context, client)
  end

  step "it stops following", context do
    client = World.client(context) |> Mc.unsub(7)
    # The socket handles frames in order, so the pong means the unsubscribe landed.
    client = WsClient.send_json(client, %{"t" => "ping"})
    {_pong, client} = Mc.await(client, &(&1["t"] == "pong"))
    World.put_client(context, client)
  end

  step "the MC stops sampling on its own", context do
    assert %{watchers: watchers, timer: nil} = :sys.get_state(HalC2.Diagnostics)
    assert watchers == %{}
    assert snapshot()["sampleIntervalMs"] == 0
    context
  end

  # --- process list and history ----------------------------------------------------

  step "a client asks for the MC's process diagnostics", context do
    {processes, context} = processes(context)
    Map.put(context, :processes, processes)
  end

  step "it lists the provider and the terminal with their CPU and memory", context do
    provider = provider_process(context.processes)
    assert provider, "no provider in #{inspect(Enum.map(context.processes, & &1["command"]))}"

    shells = ~w(zsh bash fish sh nu)

    terminal =
      Enum.find(context.processes, fn process ->
        process["command"] |> String.split(" ") |> hd() |> Path.basename() |> Kernel.in(shells)
      end)

    assert terminal,
           "no terminal shell in #{inspect(Enum.map(context.processes, & &1["command"]))}"

    for process <- [provider, terminal] do
      assert is_number(process["cpuPercent"])
      assert process["rssBytes"] > 0
      assert process["depth"] > 0
    end

    context
  end

  step "the MC has run for two hours", context do
    now = System.system_time(:millisecond)

    :sys.replace_state(HalC2.Diagnostics, fn %{samples: [{_, rows} | _] = samples} = state ->
      old = for minutes <- 115..5//-10, do: {now - minutes * 60_000, rows}
      %{state | samples: samples ++ Enum.reverse(old)}
    end)

    # Its next sample drops whatever is older than an hour.
    send(HalC2.Diagnostics, :sample)
    assert length(:sys.get_state(HalC2.Diagnostics).samples) > 0
    Map.put(context, :asked_at, now)
  end

  step "a client asks for its resource telemetry history", context do
    {history, context} =
      rpc!(context, "server.getResourceTelemetryHistory", %{
        "windowMs" => 2 * @hour,
        "bucketMs" => 60_000
      })

    Map.put(context, :history, history)
  end

  step "it receives the last hour of samples", context do
    %{samples: samples} = :sys.get_state(HalC2.Diagnostics)
    now = System.system_time(:millisecond)
    assert Enum.all?(samples, fn {at, _} -> now - at <= @hour end)
    assert context.history["retainedSampleCount"] == length(samples)
    # Samples from 5 to 55 minutes ago stayed; those from 65 to 115 minutes ago are gone.
    assert length(samples) >= 6

    {:ok, earliest, _} =
      context.history["buckets"]
      |> Enum.map(& &1["startedAt"])
      |> Enum.min()
      |> DateTime.from_iso8601()

    assert now - DateTime.to_unix(earliest, :millisecond) <= @hour + 60_000
    context
  end

  step "a client asks for one process's resource history", context do
    {history, context} =
      rpc!(context, "server.getProcessResourceHistory", %{
        "windowMs" => @hour,
        "bucketMs" => 60_000
      })

    Map.put(context, :history, history)
  end

  step "it receives that process's samples from the last hour", context do
    provider = Enum.find(context.history["topProcesses"], &(&1["command"] =~ ~r{/codex\s}))
    assert provider, "no provider in #{inspect(context.history["topProcesses"])}"
    assert provider["sampleCount"] >= 1
    {:ok, first, _} = DateTime.from_iso8601(provider["firstSeenAt"])
    assert DateTime.diff(DateTime.utc_now(), first, :millisecond) <= @hour
    assert context.history["windowMs"] == @hour
    context
  end

  step "a client asks for the host's resources", context do
    {host, context} = rpc!(context, "server.getHostResources")
    Map.put(context, :host, host)
  end

  step "it receives the host's CPU count and memory", context do
    assert context.host["cpuCount"] > 0
    assert context.host["totalMemoryBytes"] > 0
    assert context.host["availableMemoryBytes"] in 1..context.host["totalMemoryBytes"]
    context
  end

  step "a client asks the MC to retry resource telemetry", context do
    before = :sys.get_state(HalC2.Diagnostics).samples |> length()
    asked = DateTime.utc_now()
    {result, context} = rpc!(context, "server.retryResourceTelemetry")
    Map.merge(context, %{retry: result, samples_before: before, asked_at: asked})
  end

  step "the MC takes a sample immediately", context do
    assert context.retry["accepted"] == true
    {:ok, read_at, _} = DateTime.from_iso8601(context.retry["snapshot"]["readAt"])
    assert DateTime.compare(read_at, DateTime.truncate(context.asked_at, :second)) != :lt
    assert length(:sys.get_state(HalC2.Diagnostics).samples) == context.samples_before + 1
    context
  end

  step ~r/^a client reads a process sample on a platform that does not count I\/O$/, context do
    put_env(:proc_dir, Mc.tmp_dir(context.mc, "no-proc"))
    {result, context} = rpc!(context, "server.retryResourceTelemetry")
    Map.put(context, :sample, provider_process(result["snapshot"]["processes"]))
  end

  step ~r/^its I\/O is marked unavailable rather than zero$/, context do
    assert context.sample["ioSemantics"] == "unavailable"
    context
  end

  step ~r/^a client reads a process sample on a platform that counts I\/O$/, context do
    {_, context} = rpc!(context, "server.retryResourceTelemetry")
    {result, context} = rpc!(context, "server.retryResourceTelemetry")
    Map.put(context, :sample, provider_process(result["snapshot"]["processes"]))
  end

  step "the sample includes read and write bytes", context do
    sample = context.sample
    assert sample["ioSemantics"] == "storage"

    [_, read] =
      Regex.run(~r/^read_bytes:\s*(\d+)/m, File.read!("/proc/#{sample["identity"]["pid"]}/io"))

    assert sample["ioReadBytes"] <= String.to_integer(read)
    assert is_integer(sample["ioWriteBytes"]) and is_integer(sample["ioReadBytesPerSecond"])
    context
  end

  # --- host CPU ----------------------------------------------------------------------

  # The host's CPU counters `{idle, total, cores}`, read in turn: the sampler's two readings.
  defp counters(context, readings) do
    {:ok, agent} = Agent.start_link(fn -> readings end)

    put_env(:cpu_counters, fn ->
      Agent.get_and_update(agent, fn [reading | rest] -> {{:ok, reading}, rest ++ [reading]} end)
    end)

    context
  end

  step "the host's CPU counters advance between two readings a moment apart", context do
    # 40 of 100 ticks idle.
    counters(context, [{100, 1_000, 8}, {140, 1_100, 8}])
  end

  step "the host's CPU counters did not advance", context do
    counters(context, [{100, 1_000, 8}])
  end

  step "the host's CPU counters belong to a different number of cores than before", context do
    counters(context, [{100, 1_000, 8}, {140, 1_100, 4}])
  end

  step "CPU use is the share of that interval not idle", context do
    assert_in_delta context.host["cpuUtilization"], 0.6, 1.0e-9
    context
  end

  step "CPU use is left blank", context do
    assert context.host["cpuUtilization"] == nil
    context
  end

  # --- history bounds ----------------------------------------------------------------

  @units %{"ms" => 1, "second" => 1_000, "minute" => 60_000, "hour" => 3_600_000}

  defp duration(text) do
    [amount, unit] = String.split(text, " ")

    String.to_integer(amount) *
      Map.fetch!(@units, if(unit == "ms", do: unit, else: String.trim_trailing(unit, "s")))
  end

  step ~r/^a client asks for resource history over (?<window>.+) in buckets of (?<bucket>.+)$/,
       %{args: [window, bucket]} = context do
    {history, context} =
      rpc!(context, "server.getResourceTelemetryHistory", %{
        "windowMs" => duration(window),
        "bucketMs" => duration(bucket)
      })

    Map.put(context, :history, history)
  end

  step ~r/^the history covers (?<window>.+) in buckets of (?<bucket>.+)$/,
       %{args: [window, bucket]} = context do
    assert context.history["windowMs"] == duration(window)
    assert context.history["bucketMs"] == duration(bucket)
    context
  end

  # --- peak, deltas and reused ids ---------------------------------------------------

  # A sampled row of the provider, for seeding samples that were "taken" earlier.
  defp provider_row do
    %{samples: [{_, rows} | _]} = :sys.get_state(HalC2.Diagnostics)
    Enum.find(rows, &(&1.command =~ ~r{/codex\s}))
  end

  defp seed_samples(samples),
    do: :sys.replace_state(HalC2.Diagnostics, &%{&1 | samples: samples})

  @mib 1_048_576

  step "a process whose memory reached 2 GiB an hour ago and has been 300 MiB since",
       context do
    row = provider_row()
    now = System.system_time(:millisecond)
    sized = fn rss -> [%{row | rss: rss * @mib}] end

    seed_samples([
      {now - 60_000, sized.(300)},
      {now - 5 * 60_000, sized.(300)},
      {now - 59 * 60_000, sized.(2048)}
    ])

    context
  end

  step "a client asks for the last ten minutes of resource history", context do
    window = %{"windowMs" => 10 * 60_000, "bucketMs" => 60_000}
    {telemetry, context} = rpc!(context, "server.getResourceTelemetryHistory", window)
    {process, context} = rpc!(context, "server.getProcessResourceHistory", window)
    Map.merge(context, %{history: telemetry, process_history: process})
  end

  step "that process's peak memory for the window is 300 MiB", context do
    codex = &(&1["command"] =~ ~r{/codex\s})
    assert Enum.find(context.history["topProcesses"], codex)["peakRssBytes"] == 300 * @mib
    assert Enum.find(context.process_history["topProcesses"], codex)["maxRssBytes"] == 300 * @mib
    context
  end

  step ~r/^a process with a reading of (?<earlier>\d+) and then a reading of (?<later>\d+) taken (?<apart>\d+) seconds$/,
       %{args: [earlier, later, apart]} = context do
    # Started before the hour asked for: only the interval between its readings is counted.
    now = System.system_time(:millisecond)
    row = %{provider_row() | started: now - 2 * @hour}
    reading = fn bytes -> [%{row | io: {String.to_integer(bytes), 0}}] end

    seed_samples([
      {now, reading.(later)},
      {now - String.to_integer(apart) * 1_000, reading.(earlier)}
    ])

    context
  end

  step ~r/^the interval adds (?<added>\d+|nothing)$/, %{args: [added]} = context do
    {history, _context} =
      rpc!(context, "server.getResourceTelemetryHistory", %{
        "windowMs" => @hour,
        "bucketMs" => @hour
      })

    expected = if added == "nothing", do: 0, else: String.to_integer(added)
    assert history["buckets"] |> Enum.map(& &1["ioReadBytes"]) |> Enum.sum() == expected
    context
  end

  step "a process was sampled and then exited", context do
    # The provider's id, as an earlier process with another start time held it.
    row = provider_row()
    now = System.system_time(:millisecond)
    old = %{row | started: row.started - 60_000, rss: 8_192 * @mib, io: {9_999_999, 9_999_999}}
    seed_samples([{now - 5_000, [old]}])
    Map.put(context, :reused_id, row.pid)
  end

  step "a new process took the same id with a different start time", context do
    # The provider process itself is the new one; the seeded sample above is the old.
    context
  end

  step "the MC takes the next sample", context do
    {result, context} = rpc!(context, "server.retryResourceTelemetry")
    Map.put(context, :snapshot, result["snapshot"])
  end

  step "the new process is counted from zero rather than as a continuation of the old one",
       context do
    process =
      Enum.find(context.snapshot["processes"], &(&1["identity"]["pid"] == context.reused_id))

    assert process
    assert process["peakResidentBytes"] == process["residentBytes"]
    assert process["residentBytes"] < 8_192 * @mib
    assert process["ioReadBytesPerSecond"] == 0
    {:ok, first_seen, _} = DateTime.from_iso8601(process["firstSeenAt"])
    assert DateTime.diff(DateTime.utc_now(), first_seen, :millisecond) < 5_000
    context
  end

  # --- trace file rotation -----------------------------------------------------------

  step "the trace file reaches 10 MiB", context do
    path = HalC2.Traces.path()
    File.mkdir_p!(Path.dirname(path))
    for n <- 1..10, do: File.write!("#{path}.#{n}", "backup-#{n}\n")
    File.write!(path, :binary.copy("x", 10 * @mib))
    context
  end

  step "the trace file's folder holds the file {string} beside the trace file's backups",
       %{args: [name]} = context do
    dir = Path.dirname(HalC2.Traces.path())
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, name), "not a backup\n")
    context
  end

  step ~r/^"(?<name>server\.trace\.ndjson\..+)" is kept$/, %{args: [name]} = context do
    # The next record is what finds the file full and rolls it over.
    HalC2.Traces.finished("trace.rolled", %{}, System.system_time(:millisecond))
    assert File.stat!("#{HalC2.Traces.path()}.1").size == 10 * @mib
    kept = Path.join(Path.dirname(HalC2.Traces.path()), name)
    assert File.read!(kept) == "not a backup\n"
    context
  end

  step "it moves aside as the newest backup and the oldest backup is dropped", context do
    # The next record is what finds the file full.
    HalC2.Traces.finished("trace.rolled", %{}, System.system_time(:millisecond))
    path = HalC2.Traces.path()
    assert File.stat!("#{path}.1").size == 10 * @mib
    assert File.read!("#{path}.2") == "backup-1\n"
    assert File.read!("#{path}.10") == "backup-9\n"
    refute File.exists?("#{path}.11")
    context
  end

  step "the MC keeps writing to a new trace file", context do
    HalC2.Traces.finished("trace.after", %{}, System.system_time(:millisecond))
    lines = HalC2.Traces.path() |> File.read!() |> String.split("\n", trim: true)
    assert Enum.map(lines, &JSON.decode!(&1)["name"]) == ["trace.rolled", "trace.after"]
    context
  end

  # --- signals ---------------------------------------------------------------------

  step "the process list shows a provider process", context do
    {processes, context} = processes(context)
    provider = provider_process(processes)
    assert provider
    Map.put(context, :target, provider)
  end

  step "a client signals that process to terminate", context do
    [{runtime, _}] = Registry.lookup(HalC2.Codex.Registry, World.thread_id(context, "main"))
    conn = :sys.get_state(runtime).conn
    assert HalC2.JsonRpc.Connection.os_pid(conn) == context.target["pid"]
    context = Map.put(context, :conn_ref, Process.monitor(conn))

    {result, context} =
      rpc!(context, "server.signalProcess", %{
        "pid" => context.target["pid"],
        "startTimeMs" => context.target["startTimeMs"],
        "signal" => "SIGKILL"
      })

    Map.put(context, :signal, result)
  end

  step "the process stops", context do
    assert context.signal["signaled"] == true
    # The connection that owns the provider's pipes ends when the process does.
    assert_receive {:DOWN, ref, :process, _, _} when ref == context.conn_ref, 5_000
    {processes, context} = processes(context)
    refute Enum.any?(processes, &(&1["pid"] == context.target["pid"]))
    context
  end

  step "a client signals a process id that is not under the MC", context do
    {result, context} =
      rpc!(context, "server.signalProcess", %{
        "pid" => 1,
        "startTimeMs" => 0,
        "signal" => "SIGKILL"
      })

    Map.put(context, :signal, result)
  end

  step "the MC refuses", context do
    assert context.signal["signaled"] == false

    assert %{"_tag" => "Some", "value" => "That process is not one this MC started."} =
             context.signal["message"]

    context
  end

  # The provider's pid now belongs to a process that started later than the one seen.
  step "a process the client saw has exited and its id was reused", context do
    {processes, context} = processes(context)
    current = provider_process(processes)
    Map.put(context, :target, %{current | "startTimeMs" => current["startTimeMs"] - 60_000})
  end

  step "the client signals it with the start time it saw", context do
    {result, context} =
      rpc!(context, "server.signalProcess", %{
        "pid" => context.target["pid"],
        "startTimeMs" => context.target["startTimeMs"],
        "signal" => "SIGKILL"
      })

    Map.put(context, :signal, result)
  end

  step "the MC refuses because it is no longer the same process", context do
    assert context.signal["signaled"] == false

    assert %{"_tag" => "Some", "value" => "That process has already exited."} =
             context.signal["message"]

    {processes, _} = processes(context)
    assert provider_process(processes)["pid"] == context.target["pid"]
    context
  end

  # --- traces ----------------------------------------------------------------------

  step "a client asks for trace diagnostics", context do
    {result, context} = rpc!(context, "server.getTraceDiagnostics")
    Map.put(context, :traces, result)
  end

  step "the MC answers that it does not record traces", context do
    assert %{
             "_tag" => "Some",
             "value" => %{"kind" => "trace-file-not-found", "message" => message}
           } =
             context.traces["error"]

    assert message == "This MC does not record traces."
    assert context.traces["recordCount"] == 0
    context
  end

  step "a client reads the MC's server config", context do
    {config, context} = server_config(context)
    Map.put(context, :server_config, config)
  end

  step "it names the directory the MC writes its logs to", context do
    assert context.server_config["observability"]["logsDirectoryPath"] ==
             Path.join(context.mc.home, "logs")

    context
  end

  step "it says tracing export is off", context do
    observability = context.server_config["observability"]
    assert observability["otlpTracesEnabled"] == false
    refute Map.has_key?(observability, "otlpTracesUrl")
    context
  end

  step "tracing is enabled on the MC", context do
    put_env(:trace, true)
    Mc.ensure({Registry, keys: :duplicate, name: HalC2.Traces.Registry})
    context
  end

  step "a turn runs", context do
    :ok = HalC2.Traces.subscribe("provider.turn")
    context = send_message(context, "hello")
    run = await_run(context, &(&1["status"] == "completed"))
    # The run completes before its span is written; the span's receipt says it is in the file.
    run_id = run["id"]
    assert_receive {:hal_c2_span, "provider.turn", %{"run.id" => ^run_id}}, 5_000
    Map.put(context, :run, run)
  end

  step "trace diagnostics list the turn's spans", context do
    {traces, _context} = rpc!(context, "server.getTraceDiagnostics")
    assert traces["error"] == %{"_tag" => "None"}
    names = Enum.map(traces["topSpansByCount"], & &1["name"])
    assert "orchestration.dispatchCommand" in names
    assert "provider.turn" in names
    assert "checkpoint.capture" in names
    assert traces["recordCount"] >= 3

    turn =
      context.mc.home
      |> Path.join("logs/server.trace.ndjson")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)
      |> Enum.find(
        &(&1["name"] == "provider.turn" and &1["attributes"]["run.id"] == context.run["id"])
      )

    assert turn["attributes"]["turn.status"] == "completed"
    context
  end

  step "client tracing is on", context do
    put_env(:trace, true)
    paired(context)
  end

  step "a client exports spans to its MC", context do
    post_spans(context, "chat.render")
  end

  step "the MC accepts them instead of answering not found", context do
    assert {204, _, _} = context.response
    {traces, _context} = rpc!(context, "server.getTraceDiagnostics")
    assert "chat.render" in Enum.map(traces["topSpansByCount"], & &1["name"])
    context
  end

  # Forwarding client spans to a collector is the observability plugin's:
  # test/steps/plugins/observability_steps.exs.

  # --- provider event logs ---------------------------------------------------------

  step "provider event logging is on", context do
    put_env(:provider_event_log, true)
    context
  end

  step "a provider sends a response larger than 64 KiB or nested deeper than the log allows",
       context do
    context =
      scripted_provider(context, """
      import json, sys
      def send(m):
          sys.stdout.write(json.dumps(m) + "\\n"); sys.stdout.flush()
      for line in sys.stdin:
          msg = json.loads(line)
          if msg["method"] == "big":
              send({"id": msg["id"], "result": {"threadId": "native-1", "turn": {"id": "turn-1", "status": "completed"}, "blob": "x" * 100000}})
          elif msg["method"] == "deep":
              nested = {"leaf": True}
              for _ in range(20):
                  nested = {"inner": nested}
              send({"method": "item/completed", "params": {"threadId": "native-1", "item": {"type": "agentMessage", "text": "y" * 70000}}})
              send({"id": msg["id"], "error": {"code": -32000, "message": "too deep", "data": nested}})
      """)

    {:ok, big} = HalC2.JsonRpc.Connection.call(context.conn, "big", %{})
    deep = HalC2.JsonRpc.Connection.call(context.conn, "deep", %{})
    Map.merge(context, %{big: big, deep: deep})
  end

  step "its log record is a structural summary of at most 64 KiB", context do
    records = log_records()
    assert length(records) == 3

    for {size, record} <- records do
      assert size <= 64 * 1024
      assert record["truncated"] == true
    end

    Map.put(context, :records, records)
  end

  step "the summary keeps the routing ids, method, status and error fields", context do
    [{_, big}, {_, item}, {_, deep}] = context.records
    assert item["method"] == "item/completed"
    assert item["params"]["threadId"] == "native-1"
    # `item` is not one of the summary fields kept either.
    refute Map.has_key?(item["params"], "item")
    assert big["id"] == 1
    assert big["result"]["threadId"] == "native-1"
    assert big["result"]["turn"]["status"] == "completed"
    refute Map.has_key?(big["result"], "blob")
    assert deep["id"] == 2
    refute Map.has_key?(deep["error"], "data")
    assert deep["error"]["code"] == -32000
    assert deep["error"]["message"] == "too deep"
    context
  end

  step "the provider still receives and handles the full response", context do
    assert byte_size(context.big["blob"]) == 100_000
    assert context.big["turn"]["status"] == "completed"
    assert {:error, %{"message" => "too deep", "data" => nested}} = context.deep
    assert get_in(nested, List.duplicate("inner", 20)) == %{"leaf" => true}

    assert_receive {:json_rpc, _,
                    {:notification, "item/completed", %{"item" => %{"text" => text}}}}

    assert byte_size(text) == 70_000
    context
  end

  step "a provider streams text, command output and plan deltas", context do
    context =
      scripted_provider(context, """
      import json, sys
      def send(m):
          sys.stdout.write(json.dumps(m) + "\\n"); sys.stdout.flush()
      for line in sys.stdin:
          msg = json.loads(line)
          p = {"threadId": "native-1", "turnId": "turn-1"}
          send({"method": "turn/started", "params": p})
          send({"method": "item/agentMessage/delta", "params": {**p, "delta": "Hel"}})
          send({"method": "item/commandExecution/outputDelta", "params": {**p, "delta": "ls\\n"}})
          send({"method": "item/plan/delta", "params": {**p, "delta": "1. look"}})
          send({"method": "item/completed", "params": {**p, "item": {"type": "agentMessage", "text": "Hello"}}})
          send({"method": "turn/completed", "params": {**p, "turn": {"id": "turn-1", "status": "failed", "error": {"message": "boom"}}}})
          if msg["method"] == "run":
              send({"id": msg["id"], "result": {"ok": True}})
          else:
              send({"id": msg["id"], "error": {"code": -32601, "message": "unknown"}})
      """)

    {:ok, _} = HalC2.JsonRpc.Connection.call(context.conn, "run", %{})
    {:error, _} = HalC2.JsonRpc.Connection.call(context.conn, "nope", %{})

    notifications =
      for _ <- 1..12 do
        assert_receive {:json_rpc, _, {:notification, method, _}}, 2_000
        method
      end

    Map.put(context, :handled, notifications)
  end

  step "the log keeps lifecycle events, responses and failures but not the deltas", context do
    logged =
      log_records()
      |> Enum.map(fn {_, record} -> record["method"] || {:response, record["id"]} end)

    assert logged == [
             "turn/started",
             "item/completed",
             "turn/completed",
             {:response, 1},
             "turn/started",
             "item/completed",
             "turn/completed",
             {:response, 2}
           ]

    # The runtime still saw every delta.
    assert Enum.count(context.handled, &String.ends_with?(&1, ["delta", "Delta"])) == 6
    context
  end

  # --- credentials -----------------------------------------------------------------

  @codex_contents %{
    "a value that starts with \"Bearer \"" => ~s({"note": "Bearer sk-live-1"}),
    "a field whose name ends in authorization, apikey, token, password or secret" =>
      ~s({"Authorization": "sk-live-1", "api_key": "sk-live-1", "accessToken": "sk-live-1", "dbPassword": "sk-live-1", "clientSecret": "sk-live-1", "inputTokens": 12}),
    "a credential field that holds an object rather than text" =>
      ~s({"apiKey": {"value": "sk-live-1"}, "authorization": {"type": "bearer", "credentials": "sk-live-1"}}),
    "a bearer token in the middle of a command line or tool output" =>
      ~s({"command": "curl -H 'Authorization: Bearer sk-live-1' https://example.test"}),
    "either of those inside JSON carried as text" =>
      ~s({"text": "{\\"auth\\": \\"Bearer sk-live-1\\", \\"password\\": \\"sk-live-1\\"}"})
  }

  step ~r/^a Codex protocol message carries (?<content>.+)$/, %{args: [content]} = context do
    params = Map.fetch!(@codex_contents, content)

    context =
      scripted_provider(context, """
      import json, sys
      for line in sys.stdin:
          msg = json.loads(line)
          print(json.dumps({"method": "account/updated", "params": json.loads(#{inspect(params)})}), flush=True)
          print(json.dumps({"id": msg["id"], "result": {}}), flush=True)
      """)

    {:ok, _} = HalC2.JsonRpc.Connection.call(context.conn, "go", %{})
    Map.put(context, :secret_content, content)
  end

  step ~s(the log shows "[REDACTED]" in its place), context do
    raw = "thread-logged" |> HalC2.ProviderLog.path() |> File.read!()
    refute raw =~ "sk-live-1"
    assert raw =~ "[REDACTED]"
    [{_, notification}, _] = log_records()
    assert notification["method"] == "account/updated"

    if context.secret_content =~ "field whose name" do
      # Only credentials: a token counter stays a number.
      assert notification["params"]["inputTokens"] == 12
      assert notification["params"]["Authorization"] == "[REDACTED]"
    end

    context
  end

  step "a Claude session starts with the \"hal-c2\" server attached", context do
    script = Path.join(Mc.tmp_dir(context.mc, "claude"), "claude.py")
    File.write!(script, "import sys\nfor line in sys.stdin:\n    pass\n")

    {:ok, session} =
      HalC2.Claude.Session.start_link(
        command: ["python3", "-u", script],
        handler: self(),
        log: "thread-logged",
        model: "claude-sonnet-4-5",
        permission_mode: "acceptEdits",
        cd: context.mc.home,
        env: [{"ANTHROPIC_API_KEY", "sk-live-1"}],
        mcp: %{url: "http://127.0.0.1:1/mcp", authorization: "Bearer sk-live-1"}
      )

    Map.put(context, :session, session)
  end

  step "the logged options name the model, mode and working folder", context do
    assert [{_, options}] = log_records()
    assert options["model"] == "claude-sonnet-4-5"
    assert options["permissionMode"] == "acceptEdits"
    assert options["cwd"] == context.mc.home
    assert options["mcpServers"] == ["hal-c2"]
    context
  end

  step "they hold no environment values and no credential for the \"hal-c2\" server", context do
    raw = "thread-logged" |> HalC2.ProviderLog.path() |> File.read!()
    refute raw =~ "sk-live-1"
    refute raw =~ "ANTHROPIC_API_KEY"
    refute raw =~ "Authorization"
    context
  end

  step "its state folder can be read only by the user the MC runs as", context do
    dir = HalC2.Paths.state_dir()
    mode = File.stat!(dir).mode

    assert Bitwise.band(mode, 0o077) == 0,
           "state folder #{dir} mode is #{Integer.to_string(mode, 8)}"

    context
  end

  # --- available memory ------------------------------------------------------------

  # Memory moves while the MC reads it, so the MC's figure is checked against
  # /proc/meminfo read just before and just after a fresh request, within a margin.
  step "available memory is the figure the operating system reports as available, not merely free",
       context do
    assert context.host["availableMemoryBytes"] > 0

    case :os.type() do
      {:unix, :linux} ->
        # A reading of its own, not the one shared with the request before it.
        put_env(:host_reading_ttl_ms, 0)
        before = meminfo()
        {host, context} = rpc!(context, "server.getHostResources")
        after_ = meminfo()
        slack = 256 * @mib

        {low, high} = Enum.min_max([before.available, after_.available])

        # MemFree sits far below MemAvailable on a host with any page cache, so a
        # figure taken from MemFree falls outside this band.
        assert host["availableMemoryBytes"] in (low - slack)..(high + slack),
               "#{host["availableMemoryBytes"]} is not MemAvailable (#{inspect(before)} .. #{inspect(after_)})"

        context

      _ ->
        context
    end
  end

  defp meminfo do
    info = File.read!("/proc/meminfo")

    kb = fn key ->
      [value] = Regex.run(~r/#{key}:\s+(\d+)/, info, capture: :all_but_first)
      String.to_integer(value) * 1024
    end

    %{available: kb.("MemAvailable"), free: kb.("MemFree")}
  end

  step "it is never above the host's total memory", context do
    assert context.host["availableMemoryBytes"] <= context.host["totalMemoryBytes"]
    context
  end

  # --- provider event log write failure --------------------------------------------

  step "an ACP agent is running a turn", context do
    scripted_provider(context, ~S"""
    import json, sys
    for line in sys.stdin:
        msg = json.loads(line)
        if msg.get("method") == "session/prompt":
            sys.stdout.write(json.dumps({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "acp-1",
                    "update": {"sessionUpdate": "tool_call", "toolCallId": "tc-1", "title": "Read"}
                }
            }) + "\n")
            sys.stdout.flush()
            sys.stdout.write(json.dumps({
                "jsonrpc": "2.0",
                "id": msg["id"],
                "result": {"stopReason": "end_turn"}
            }) + "\n")
            sys.stdout.flush()
    """)
  end

  step "writing one of its events to the log fails", context do
    # A new run of the MC: no failure streak is open.
    HalC2.ProviderLog.prepare()
    path = HalC2.ProviderLog.path("thread-logged")
    File.rm_rf!(path)
    # A directory at the log file path causes File.write!/3 to fail with :eisdir even as root.
    File.mkdir_p!(path)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(path) end)

    {result, log} =
      ExUnit.CaptureLog.with_log(fn ->
        HalC2.JsonRpc.Connection.call(context.conn, "session/prompt", %{"sessionId" => "acp-1"})
      end)

    Map.merge(context, %{
      provider_log_failure: true,
      acp_prompt_result: result,
      provider_log_warning: log
    })
  end

  def turn_carries_on(context) do
    assert {:ok, %{"stopReason" => "end_turn"}} = context.acp_prompt_result

    assert_receive {:json_rpc, _,
                    {:notification, "session/update",
                     %{"update" => %{"sessionUpdate" => "tool_call"}}}},
                   2_000

    assert Process.alive?(context.conn)
    context
  end

  step "the MC logs a warning about the write", context do
    # The turn's two events both fail to write; a streak of failures warns once.
    assert [_] = Regex.scan(~r/Failed to log a provider event:/, context.provider_log_warning)
    context
  end

  # --- credentials in a request's address -------------------------------------------

  # Where each credential rides, as `{path, [parameter names]}`.
  @credentials %{
    "the ticket that opens a connection" => {"/ws", ["wsTicket"]},
    "the proof that binds a request to a device" => {"/ws", ["dpop"]},
    "a pairing token or pairing link" => {"/pair", ["token", "invite"]},
    "an OAuth code, state or challenge" => {"/oauth/callback", ~w(code state code_challenge)}
  }

  defmodule LogCapture do
    @moduledoc "A logger handler that hands every event, after the primary filters, to a test."
    def log(event, %{config: %{pid: pid}}), do: send(pid, {:logged, event})
  end

  # A plugin that exports client spans to the scenario, as the observability plugin
  # exports them to a collector.
  defp span_exporter(context) do
    dir = Path.join([context.mc.home, "plugins", "span-sink"])
    File.mkdir_p!(Path.join(dir, "mc"))

    File.write!(
      Path.join(dir, "plugin.json"),
      JSON.encode!(%{
        "id" => "span-sink",
        "name" => "Span sink",
        "version" => "0.1.0",
        "apiVersion" => 1,
        "description" => "Hands the spans it is given to the scenario.",
        "permissions" => [%{"id" => "observability:export", "reason" => "To see the spans."}]
      })
    )

    File.write!(Path.join([dir, "mc", "span_sink.ex"]), """
    defmodule HalC2Plugins.SpanSink do
      @behaviour HalC2.Plugins.Extension
      use GenServer

      def start_link(settings), do: GenServer.start_link(__MODULE__, settings, name: __MODULE__)
      def init(settings), do: {:ok, settings}

      def export_traces(payload, _context) do
        send(Application.fetch_env!(:hal_c2, :span_sink), {:exported, payload})
        :ok
      end
    end
    """)

    put_env(:span_sink, self())

    context
    |> HalC2.Steps.Plugins.Fixtures.ensure()
    |> HalC2.Steps.Plugins.Fixtures.rescan()
    |> then(fn context ->
      {_, context} =
        World.call!(context, "plugins.enable", %{
          "id" => "span-sink",
          "acceptPermissions" => ["observability:export"]
        })

      assert %{"status" => "running"} = HalC2.Steps.Plugins.Fixtures.entry("span-sink")
      context
    end)
  end

  step ~r/^a request arrives whose address carries (?<credential>.+)$/,
       %{args: [credential]} = context do
    {path, names} = Map.fetch!(@credentials, credential)
    secret = "s3cr3t" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    query = Enum.map_join(names, "&", &"#{&1}=#{secret}") <> "&keep=visible"
    context = context |> paired() |> span_exporter()

    :ok = :logger.add_handler(:diagnostics_capture, LogCapture, %{config: %{pid: self()}})
    ExUnit.Callbacks.on_exit(fn -> :logger.remove_handler(:diagnostics_capture) end)
    :ok = HalC2.Traces.subscribe("http.server GET")

    # One request answered, and one that fails as it is read: its query is not valid.
    Mc.request(context.mc, :get, "#{path}?#{query}")
    assert_receive {:hal_c2_span, "http.server GET", %{"url.path" => ^path}}, 5_000

    Mc.request(context.mc, :get, "#{path}?#{query}&broken=%E9")
    assert_receive {:hal_c2_span, "http.server GET", %{"url.path" => ^path}}, 5_000
    failure = logged_about(path)

    # A client's own span of the same address, which the MC keeps and exports.
    response =
      Mc.request(context.mc, :post, "/api/observability/v1/traces",
        bearer: context.access_token,
        json: otlp_url_span("http://mc.example#{path}?#{query}")
      )

    assert {204, _, _} = response
    assert_receive {:exported, exported}, 5_000

    Map.merge(context, %{
      secret: secret,
      request_path: path,
      logged_failure: failure,
      exported: exported
    })
  end

  step "its traces, exported spans and logged failures show the value replaced by a redaction marker",
       context do
    records =
      HalC2.Traces.path()
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)

    {traces, _context} = rpc!(context, "server.getTraceDiagnostics")
    logged = :logger_formatter.format(context.logged_failure, %{single_line: true})

    for {sink, text} <- [
          trace_file: JSON.encode!(records),
          diagnostics: JSON.encode!(traces),
          exported: JSON.encode!(context.exported),
          log: IO.chardata_to_string(logged),
          log_metadata: inspect(context.logged_failure.meta, limit: :infinity)
        ] do
      refute text =~ context.secret, "#{sink} holds the credential"
    end

    assert JSON.encode!(records) =~ "=[REDACTED]"
    assert JSON.encode!(context.exported) =~ "=[REDACTED]"
    assert IO.chardata_to_string(logged) =~ "=[REDACTED]"
    context
  end

  step "the rest of the request is still traced", context do
    path = context.request_path

    requests =
      HalC2.Traces.path()
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)
      |> Enum.filter(&(&1["attributes"]["url.path"] == path))

    assert [answered, failed] = requests
    assert answered["name"] == "http.server GET"
    assert answered["attributes"]["url.query"] =~ "keep=visible"
    assert answered["attributes"]["url.full"] =~ path
    assert is_integer(answered["attributes"]["http.response.status_code"])
    assert failed["name"] == "http.server GET"
    assert failed["exit"]["_tag"] == "Failure"
    assert failed["attributes"]["url.query"] =~ "keep=visible"

    [client] = for %{"type" => "otlp-span"} = record <- read_records(), do: record
    assert client["attributes"]["url.full"] =~ "keep=visible"
    context
  end

  # The next log event that names `path`, as the handlers see it.
  # --- signed URLs -------------------------------------------------------------------

  # A signed URL the MC issues, and the request a client makes with it: `{method, url, opts}`.
  defp signed_request(context, "a signed asset URL") do
    # A folder outside the MC's home: files under it are never served.
    cwd = Path.join(System.tmp_dir!(), "signed-asset-#{System.unique_integer([:positive])}")
    File.mkdir_p!(cwd)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(cwd) end)
    File.write!(Path.join(cwd, "notes.txt"), "hello")
    resource = %{"_tag" => "draft-workspace-file", "cwd" => cwd, "path" => "notes.txt"}

    {%{"relativeUrl" => url}, _context} =
      rpc!(context, "assets.createUrl", %{"resource" => resource})

    {:get, url, []}
  end

  defp signed_request(context, "an attachment upload URL") do
    input = %{
      "type" => "file",
      "name" => "notes.txt",
      "mimeType" => "text/plain",
      "sizeBytes" => 5
    }

    {%{"relativeUrl" => url}, _context} = rpc!(context, "attachments.createUploadUrl", input)
    {:post, url, [body: "hello"]}
  end

  # A scheduled task's webhook. The delivery is one its filter leaves out, so nothing runs.
  defp signed_request(context, "a webhook URL") do
    context = context |> fake_codex() |> World.create_project("api")
    Mc.ensure(HalC2.ScheduledTasks)

    task = %{
      "title" => "Triage",
      "prompt" => "Look at the new issue.",
      "enabled" => true,
      "schedule" => %{
        "type" => "webhook",
        "filters" => [%{"path" => "body.action", "op" => "equals", "value" => "opened"}]
      },
      "projectId" => World.project(context, "api").id,
      "threadId" => nil,
      "workspaceStrategy" => %{"type" => "root"},
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "runtimeMode" => "full-access",
      "interactionMode" => "default"
    }

    {%{"task" => %{"id" => id}}, context} = rpc!(context, "scheduledTasks.upsert", task)
    {%{"path" => path}, _context} = rpc!(context, "scheduledTasks.webhookUrl", %{"id" => id})
    {:post, path, [json: %{"action" => "closed"}]}
  end

  step ~r/^a client uses (?<url>a signed asset URL|an attachment upload URL|a webhook URL)$/,
       %{args: [url]} = context do
    {method, url, opts} = signed_request(context, url)

    [_, token] =
      Regex.run(
        ~r{^/(?:api/assets|api/attachments/upload|hooks/scheduled-tasks/[^/]+)/([^/]+)},
        url
      )

    span = "http.server #{method |> Atom.to_string() |> String.upcase()}"
    :ok = HalC2.Traces.subscribe(span)

    {status, _, _} = Mc.request(context.mc, method, url, opts)
    assert status in [200, 202, 204], "the signed URL answered #{status}"
    assert_receive {:hal_c2_span, ^span, _}, 5_000
    path = String.replace(URI.parse(url).path, token, "[REDACTED]")
    Map.merge(context, %{signed_token: token, signed_span: span, signed_path: path})
  end

  step "no recorded trace holds that URL's token", context do
    {traces, _context} = rpc!(context, "server.getTraceDiagnostics")
    records = read_records()

    for {sink, text} <- [trace_file: JSON.encode!(records), diagnostics: JSON.encode!(traces)] do
      refute text =~ context.signed_token, "#{sink} holds the signed URL's token"
    end

    # The request is traced, with its token replaced.
    assert Enum.any?(
             records,
             &(&1["name"] == context.signed_span and
                 &1["attributes"]["url.path"] == context.signed_path)
           )

    context
  end

  defp logged_about(path) do
    receive do
      {:logged, event} ->
        text = IO.chardata_to_string(:logger_formatter.format(event, %{single_line: true}))
        if text =~ path, do: event, else: logged_about(path)
    after
      5_000 -> flunk("nothing was logged about #{path}")
    end
  end

  defp read_records do
    HalC2.Traces.path()
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
  end

  defp otlp_url_span(url) do
    spans = otlp_spans("fetch")
    [resource] = spans["resourceSpans"]
    [scope] = resource["scopeSpans"]
    [span] = scope["spans"]
    attribute = %{"key" => "url.full", "value" => %{"stringValue" => url}}
    span = Map.put(span, "attributes", [attribute | span["attributes"]])

    %{
      "resourceSpans" => [
        %{resource | "scopeSpans" => [%{scope | "spans" => [span]}]}
      ]
    }
  end

  # --- provider event log files ----------------------------------------------------------

  @day 24 * 3600

  # A file `size` bytes long without writing them: its size is what the limits read.
  defp sized(path, size, age_s \\ 0) do
    File.mkdir_p!(Path.dirname(path))
    {:ok, fd} = :file.open(path, [:write, :raw, :binary])
    {:ok, _} = :file.position(fd, size)
    :ok = :file.truncate(fd)
    :ok = :file.close(fd)
    aged(path, age_s)
  end

  defp aged(path, age_s) do
    File.touch!(path, System.os_time(:second) - age_s)
    path
  end

  defp provider_event(thread_id, method),
    do: HalC2.ProviderLog.native(thread_id, JSON.encode!(%{"method" => method, "params" => %{}}))

  defp logged_methods(path) do
    path
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(fn line ->
      [_, json] = Regex.run(~r/^\[[^\]]+\] NTIVE: (.*)$/, line)
      JSON.decode!(json)
    end)
  end

  defp retention do
    Mc.ensure(HalC2.ProviderLog.Retention)
    :ok
  end

  step "a thread's provider log passes 10 MiB", context do
    path = HalC2.ProviderLog.path("thread-rotated")
    File.mkdir_p!(Path.dirname(path))
    for n <- 1..9, do: File.write!("#{path}.#{n}", "backup-#{n}\n")
    sized(path, 10 * @mib)
    provider_event("thread-rotated", "turn/started")
    Map.put(context, :rotated, path)
  end

  step "the log continues in a new file for that thread", context do
    path = context.rotated
    assert [%{"method" => "turn/started"}] = logged_methods(path)
    assert File.stat!("#{path}.1").size == 10 * @mib
    context
  end

  step "at most ten files are kept for that thread, the oldest dropped first", context do
    path = context.rotated
    dir = Path.dirname(path)
    files = dir |> File.ls!() |> Enum.filter(&String.starts_with?(&1, Path.basename(path)))
    assert length(files) == 10
    for n <- 2..9, do: assert(File.read!("#{path}.#{n}") == "backup-#{n - 1}\n")
    refute File.exists?("#{path}.10")
    context
  end

  step "{string} delegated two tasks whose thread IDs share a prefix longer than a log name holds",
       %{args: [parent]} = context do
    prefix = parent <> "-delegated-" <> String.duplicate("0123456789", 30)
    Map.put(context, :delegated, [prefix <> "-first", prefix <> "-second"])
  end

  step "both delegated threads run", context do
    for id <- context.delegated,
        do: provider_event(id, "turn/started/" <> String.slice(id, -6..-1))

    context
  end

  step "each writes its events to a provider log of its own", context do
    paths = Enum.map(context.delegated, &HalC2.ProviderLog.path/1)
    assert length(Enum.uniq(paths)) == 2

    for {id, path} <- Enum.zip(context.delegated, paths) do
      # Room for a backup's suffix in a 255-byte file name.
      assert byte_size(Path.basename(path) <> ".10") <= 255
      assert [%{"method" => method}] = logged_methods(path)
      assert String.ends_with?(id, String.replace_prefix(method, "turn/started/", ""))
    end

    context
  end

  step "a thread with a short ID keeps its log's name", context do
    assert Path.basename(HalC2.ProviderLog.path("thread-1")) == "events.thread-1.log"
    context
  end

  step "the provider logs hold files older than 14 days and more than 512 MiB in all",
       context do
    retention()
    dir = HalC2.ProviderLog.dir()
    # The file a thread is writing, older than any limit allows.
    provider_event("thread-current", "turn/started")
    current = aged(HalC2.ProviderLog.path("thread-current"), 20 * @day)

    files = %{
      old: dir |> Path.join("events.thread-old.log") |> sized(1024, 15 * @day),
      oldest_big: dir |> Path.join("events.thread-a.log") |> sized(300 * @mib, 3 * @day),
      newer_big: dir |> Path.join("events.thread-b.log") |> sized(300 * @mib, 2 * @day),
      current: current
    }

    Map.put(context, :log_files, files)
  end

  step "the MC checks the provider logs", context do
    Map.put(context, :removed, HalC2.ProviderLog.Retention.check())
  end

  step "files older than 14 days are removed", context do
    refute File.exists?(context.log_files.old)
    assert context.log_files.old in context.removed
    context
  end

  step "the oldest files are removed until the logs fit in 512 MiB", context do
    refute File.exists?(context.log_files.oldest_big)
    assert File.exists?(context.log_files.newer_big)
    dir = HalC2.ProviderLog.dir()
    total = dir |> File.ls!() |> Enum.map(&File.stat!(Path.join(dir, &1)).size) |> Enum.sum()
    assert total <= 512 * @mib
    context
  end

  step "the file a thread is still writing to is kept", context do
    assert File.exists?(context.log_files.current)
    refute context.log_files.current in context.removed
    context
  end

  step "a thread wrote its provider log and has written nothing since the last check",
       context do
    retention()
    provider_event("thread-finished", "turn/completed")
    path = HalC2.ProviderLog.path("thread-finished")
    # The check after the write spares it, as the log a thread is writing.
    assert path not in HalC2.ProviderLog.Retention.check()
    assert File.exists?(path)
    Map.put(context, :finished_log, path)
  end

  step "the MC checks the provider logs again without restarting", context do
    aged(context.finished_log, 15 * @day)
    Map.put(context, :removed, HalC2.ProviderLog.Retention.check())
  end

  step "that thread's log is removed like any other once it is older than 14 days", context do
    assert context.finished_log in context.removed
    refute File.exists?(context.finished_log)
    context
  end

  step "it counts as removable when the logs pass 512 MiB", context do
    path = context.finished_log
    provider_event("thread-finished", "turn/completed")
    assert path not in HalC2.ProviderLog.Retention.check()
    aged(path, @day)
    newer = HalC2.ProviderLog.dir() |> Path.join("events.thread-newer.log") |> sized(512 * @mib)

    assert [^path] = HalC2.ProviderLog.Retention.check()
    assert File.exists?(newer)
    context
  end

  step "a provider sends an event that belongs to no thread", context do
    path = Path.join(Mc.tmp_dir(context.mc, "provider"), "unthreaded.py")

    File.write!(path, """
    import json, sys
    sys.stdout.write(json.dumps({"method": "account/updated", "params": {}}) + "\\n")
    sys.stdout.flush()
    sys.stdin.read()
    """)

    {:ok, conn} =
      HalC2.JsonRpc.Connection.start_link(cmd: ["python3", "-u", path], handler: self())

    # Logged before it is handed on.
    assert_receive {:json_rpc, ^conn, {:notification, "account/updated", _}}, 5_000
    context
  end

  step "the event is written to the shared provider log", context do
    path = HalC2.ProviderLog.path(nil)
    assert Path.basename(path) == "events._global.log"
    assert [%{"method" => "account/updated"}] = logged_methods(path)
    context
  end

  # Claude's frames for a turn that thinks, as its session hands each line to the log.
  step "a Claude turn thinks and finishes", context do
    frames = [
      %{"type" => "system", "subtype" => "init", "session_id" => "s-1"},
      %{"type" => "system", "subtype" => "thinking_tokens", "tokens" => 12},
      %{"type" => "system", "subtype" => "thinking_tokens", "tokens" => 40},
      %{
        "type" => "stream_event",
        "event" => %{"type" => "message_delta", "usage" => %{"output_tokens" => 90}}
      },
      %{"type" => "system", "subtype" => "thinking_tokens", "tokens" => 77},
      %{
        "type" => "result",
        "subtype" => "success",
        "usage" => %{"output_tokens_details" => %{"thinking_tokens" => 77}}
      }
    ]

    for frame <- frames, do: HalC2.ProviderLog.native("thread-claude", JSON.encode!(frame))
    Map.put(context, :claude_log, logged_methods(HalC2.ProviderLog.path("thread-claude")))
  end

  step "the log has no thinking-token counter updates", context do
    refute Enum.any?(context.claude_log, &(&1["subtype"] == "thinking_tokens"))
    context
  end

  step "it keeps Claude's usage and result records", context do
    assert [
             %{"subtype" => "init"},
             %{"event" => %{"type" => "message_delta"}},
             %{"type" => "result"}
           ] = context.claude_log

    context
  end

  # --- request spans -------------------------------------------------------------------

  # Each with a payload it accepts; the signal is refused, pid 1 is not under the MC.
  @diagnostic_reads [
    {"server.getTraceDiagnostics", %{}},
    {"server.getProcessDiagnostics", %{}},
    {"server.getProcessResourceHistory", %{"windowMs" => 60_000, "bucketMs" => 5_000}},
    {"server.signalProcess", %{"pid" => 1, "startTimeMs" => 0, "signal" => "SIGINT"}}
  ]

  # A request answered over the client's socket, waited on by its span's receipt.
  defp traced_request(context, method) do
    :ok = HalC2.Traces.subscribe("ws.rpc." <> method)
    {_, context} = World.call!(context, method)
    assert_receive {:hal_c2_span, "ws.rpc." <> ^method, _}, 5_000
    context
  end

  defp rpc_spans do
    for %{"name" => "ws.rpc." <> _} = record <- read_records(), do: record
  end

  step "a client makes a request over its connection", context do
    context |> traced_request("server.getSettings") |> Map.put(:rpc_method, "server.getSettings")
  end

  step "trace diagnostics list a span {string} for it", %{args: [name]} = context do
    name = String.replace(name, "<method>", context.rpc_method)
    {traces, context} = rpc!(context, "server.getTraceDiagnostics")
    assert name in Enum.map(traces["topSpansByCount"], & &1["name"])
    context
  end

  step "the span says the request came over a websocket", context do
    name = "ws.rpc." <> context.rpc_method
    assert [span | _] = Enum.filter(rpc_spans(), &(&1["name"] == name))
    assert span["attributes"]["rpc.transport"] == "websocket"
    assert span["attributes"]["rpc.method"] == context.rpc_method
    context
  end

  step "a client reads trace diagnostics, process diagnostics or a process's resource history, or signals a process",
       context do
    services()

    context =
      Enum.reduce(@diagnostic_reads, context, fn {method, payload}, context ->
        {_reply, context} = World.call!(context, method, payload)
        context
      end)

    # A request after them, so theirs were done before it was.
    traced_request(context, "server.getSettings")
  end

  step "those requests leave no spans", context do
    names = Enum.map(rpc_spans(), & &1["name"])
    for {method, _} <- @diagnostic_reads, do: refute(("ws.rpc." <> method) in names)
    context
  end

  step "other requests still do", context do
    assert "ws.rpc.server.getSettings" in Enum.map(rpc_spans(), & &1["name"])
    context
  end

  # --- request metrics, shared host readings, history windows, starts and exits -----

  # `event`'s measurements and metadata, sent to the scenario as `{:metric, event, m, meta}`.
  defp metrics(context, event) do
    test = self()
    handler = "diagnostics-metrics-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        event,
        fn event, measurements, meta, _ -> send(test, {:metric, event, measurements, meta}) end,
        nil
      )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler) end)
    context
  end

  @request [:hal_c2, :request, :stop]

  step ~r/^a client's request (?<ending>.+)$/, %{args: [ending]} = context do
    context |> metrics(@request) |> request(ending)
  end

  defp request(context, "is answered") do
    {_, context} = rpc!(context, "server.getSettings")
    Map.put(context, :request, {:rpc, "server.getSettings"})
  end

  defp request(context, "fails") do
    {{:error, "unknown environment", _}, client} =
      Mc.call(World.client(context), "env-missing", "server.getSettings")

    context |> World.put_client(client) |> Map.put(:request, {:rpc, "server.getSettings"})
  end

  defp request(context, "is stopped because the client left") do
    context
    |> follow()
    |> World.disconnect()
    |> Map.put(:request, {:subscription, "resourceTelemetry"})
  end

  defp request(context, "is a subscription that ends with an error") do
    client =
      World.client(context) |> Mc.sub(11, %{"type" => "config", "environment" => "env-missing"})

    {%{"reason" => "unknown environment"}, client} =
      Mc.await(client, &(&1["t"] == "error" and &1["id"] == 11))

    context |> World.put_client(client) |> Map.put(:request, {:subscription, "config"})
  end

  # A git action that commits a change: its last event ends the subscription.
  defp request(context, "is a subscription that ends in success") do
    Mc.ensure(
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Vcs.Registry},
        id: HalC2.Vcs.Registry
      )
    )

    Mc.ensure({DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one})
    root = World.git_repo(context, "counted")
    File.write!(Path.join(root, "counted.txt"), "counted\n")

    input = %{
      "actionId" => "counted-action",
      "cwd" => root,
      "action" => "commit",
      "commitMessage" => "Counted"
    }

    shape = %{"type" => "gitAction", "mc" => Atom.to_string(node()), "input" => input}
    client = World.client(context) |> Mc.sub(12, shape)
    last = &(&1["id"] == 12 and &1["event"]["kind"] in ~w(action_finished action_failed))
    {%{"event" => %{"kind" => "action_finished"}}, client} = Mc.await(client, last, 10_000)
    context |> World.put_client(client) |> Map.put(:request, {:subscription, "gitAction"})
  end

  step "the MC counts it with the outcome {string}", %{args: [outcome]} = context do
    {kind, method} = context.request

    assert_receive {:metric, @request, %{duration: duration},
                    %{kind: ^kind, method: ^method} = meta},
                   5_000

    assert meta.outcome == outcome
    Map.put(context, :duration, duration)
  end

  step "its duration is recorded", context do
    assert is_integer(context.duration) and context.duration >= 0
    context
  end

  @turn [:hal_c2, :provider, :turn, :stop]

  step "a turn runs on the model {string}", %{args: [model]} = context do
    context =
      context
      |> metrics(@turn)
      |> World.create_thread("modelled", "widgets", %{
        "modelSelection" => %{"instanceId" => "codex", "model" => model}
      })

    assert World.finish_turn(context, "modelled", "hello")["status"] == "completed"
    context
  end

  step "its metrics carry the model label {string}", %{args: [label]} = context do
    assert_receive {:metric, @turn, %{duration: _}, meta}, 5_000
    assert meta.model_family == label
    assert meta.provider == "codex"
    context
  end

  step "three clients ask for the host's resources within five seconds", context do
    # Every read of the host's CPU counters, counted; one reading reads them twice.
    {:ok, reads} = Agent.start_link(fn -> 0 end)

    put_env(:cpu_counters, fn ->
      n = Agent.get_and_update(reads, &{&1, &1 + 1})
      {:ok, {100 + n * 40, 1_000 + n * 100, 8}}
    end)

    ask = fn context, name ->
      id = System.unique_integer([:positive])

      client =
        World.client(context, name)
        |> Mc.rpc(context.mc.environment, id, "server.getHostResources", %{})

      {World.put_client(context, name, client), id}
    end

    answer = fn context, name, id ->
      {frame, client} =
        Mc.await(World.client(context, name), &(&1["t"] == "rpc.result" and &1["id"] == id))

      {frame["result"], World.put_client(context, name, client)}
    end

    # Two ask while the host is being read; the third asks after they have their answer.
    {context, first} = ask.(context, "first")
    {context, second} = ask.(context, "second")
    {one, context} = answer.(context, "first", first)
    {two, context} = answer.(context, "second", second)
    {context, third} = ask.(context, "third")
    {three, context} = answer.(context, "third", third)
    Map.merge(context, %{host_reads: reads, readings: [one, two, three]})
  end

  step "the host is read once and all three get that reading", context do
    assert Agent.get(context.host_reads, & &1) == 2
    assert [reading, reading, reading] = context.readings
    assert reading["cpuUtilization"] == 0.6
    context
  end

  # Processes around the window's start (`from`), each a copy of the provider's row, all
  # started before the window but "started": "before" did most of its work before the
  # window, "straddling" has a reading on either side of its start, "absent" is missing
  # from the sample between two of its readings, and "started" began in the window and
  # was first read more than a minute later.
  @window 10 * 60_000
  @pids %{before: 90_000_001, straddling: 90_000_002, absent: 90_000_003, started: 90_000_005}

  step "a process whose counters were read before and during the window", context do
    from = System.system_time(:millisecond) - @window
    row = %{provider_row() | started: from - @window}

    read = fn name, cpu_ms, read_mib ->
      %{row | pid: @pids[name], cpu_time: cpu_ms, io: {read_mib * @mib, 0}}
    end

    fresh = fn cpu_ms, read_mib ->
      %{read.(:started, cpu_ms, read_mib) | started: from + 5_000}
    end

    seed_samples([
      {from + 100_000, [fresh.(800, 5)]},
      {from + 90_000, [fresh.(700, 4)]},
      {from + 40_000, [read.(:before, 5_600, 6), read.(:absent, 1_600, 3)]},
      {from + 20_000, [read.(:straddling, 2_000, 10)]},
      {from + 10_000, [read.(:before, 5_000, 5), read.(:absent, 1_000, 1)]},
      {from - 20_000, [read.(:straddling, 1_000, 0)]},
      {from - 30_000, [read.(:before, 5_000, 5)]},
      {from - 50_000, [read.(:before, 0, 0)]}
    ])

    context
  end

  step "a client asks for resource history over that window", context do
    {history, context} =
      rpc!(context, "server.getResourceTelemetryHistory", %{
        "windowMs" => @window,
        "bucketMs" => 60_000
      })

    # Every byte a process is counted with is in one of the buckets too.
    counted = fn key -> history[key] |> Enum.map(& &1["ioReadBytes"]) |> Enum.sum() end
    assert counted.("buckets") == counted.("topProcesses")
    Map.put(context, :history, history)
  end

  defp windowed(context, name) do
    process =
      Enum.find(context.history["topProcesses"], &(&1["identity"]["pid"] == @pids[name]))

    assert process, "no #{name} process in #{inspect(context.history["topProcesses"])}"
    {process["cpuTimeMs"], process["ioReadBytes"]}
  end

  step "what the process did before the window started is not attributed to the window",
       context do
    assert windowed(context, :before) == {600, @mib}
    context
  end

  step "a reading that straddles the window's start is shared out by the time that falls inside",
       context do
    # Half its interval falls inside the window, less the moments the request took to arrive.
    {cpu, read} = windowed(context, :straddling)
    assert_in_delta cpu, 500, 25
    assert_in_delta read, 5 * @mib, div(@mib, 4)
    context
  end

  step "a process missing from one sample keeps its earlier reading as its baseline for the next",
       context do
    assert windowed(context, :absent) == {600, 2 * @mib}
    context
  end

  step "a process that started inside the window counts what it did before its first reading",
       context do
    # Its counters started at zero inside the window, so all of them count, though its
    # first reading came more than a minute after it started.
    assert windowed(context, :started) == {800, 5 * @mib}
    # One started before the window is counted only from its first reading in it.
    assert windowed(context, :absent) == {600, 2 * @mib}
    context
  end

  step "the MC saw an agent process start and exit between two samples", context do
    # The sample before this one had an agent that has since exited, and not the provider.
    {_, context} = rpc!(context, "server.retryResourceTelemetry")
    %{samples: [{at, rows} | _]} = :sys.get_state(HalC2.Diagnostics)
    provider = provider_row()
    exited = %{provider | pid: 90_000_004, started: provider.started - 60_000}
    earlier = [exited | List.delete(rows, provider)]

    :sys.replace_state(
      HalC2.Diagnostics,
      &Map.merge(&1, %{samples: [{at, earlier}], lifecycle: {0, 0}})
    )

    context
  end

  step "a client reads the resource telemetry", context do
    follow(context)
  end

  step "the backend group shows one start and one exit", context do
    group = context.telemetry["groups"]["backend"]
    assert {group["processStarts"], group["processExits"]} == {1, 1}
    context
  end

  step "the total across everything HAL-C2 runs shows them too", context do
    group = context.telemetry["groups"]["allHalC2"]
    assert {group["processStarts"], group["processExits"]} == {1, 1}
    context
  end

  step "the MC started a provider that started two helpers", context do
    provider_with_helpers(context, nil)
  end

  # The helpers read their stdin, so they end with the provider that holds it.
  defp provider_with_helpers(context, thread) do
    context =
      scripted_provider(
        context,
        ~S"""
        import json, subprocess, sys
        helpers = [subprocess.Popen(["cat"], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL) for _ in range(2)]
        sys.stdout.write(json.dumps({"jsonrpc": "2.0", "method": "helpers", "params": {}}) + "\n")
        sys.stdout.flush()
        for line in sys.stdin:
            pass
        """,
        thread
      )

    conn = context.conn
    assert_receive {:json_rpc, ^conn, {:notification, "helpers", _}}, 10_000
    Map.put(context, :helpers_parent, HalC2.JsonRpc.Connection.os_pid(conn))
  end

  step "the agent of one thread started two helpers", context do
    context = World.create_thread(context, "helped", "widgets")
    provider_with_helpers(context, World.thread_id(context, "helped"))
  end

  step "a program runs in the terminal of another thread", context do
    context = World.create_thread(context, "typed", "widgets")
    input = %{"threadId" => World.thread_id(context, "typed"), "terminalId" => "term-1"}
    {%{"pid" => shell}, context} = Terminal.open!(context, input)
    {_, context} = Terminal.attach!(context, "default", input)
    context = Terminal.write(context, "default", "sh -c 'echo running''_now; read _'\n")
    {_, _, context} = Terminal.await_output(context, "default", "running_now")
    Map.put(context, :typed_shell, shell)
  end

  step "the agent and its helpers are listed under its thread", context do
    # The agent, and the two it started.
    assert length(under(context, context.helpers_parent)) == 3
    assert listed_threads(context, context.helpers_parent) == [World.thread_id(context, "helped")]
    context
  end

  step "the terminal's shell and the program in it are listed under the other thread", context do
    assert length(under(context, context.typed_shell)) >= 2
    assert listed_threads(context, context.typed_shell) == [World.thread_id(context, "typed")]
    context
  end

  step "the MC's own process is listed under no thread", context do
    assert [%{"depth" => 0} = mc | _] = context.processes
    refute Map.has_key?(mc, "threadId")
    context
  end

  # The listed process `pid` and all those below it.
  defp under(context, pid) do
    process = Enum.find(context.processes, &(&1["pid"] == pid))
    assert process, "#{pid} is not listed"
    [process | Enum.flat_map(process["childPids"], &under(context, &1))]
  end

  defp listed_threads(context, pid),
    do: context |> under(pid) |> Enum.map(& &1["threadId"]) |> Enum.uniq()

  step "each process is listed right after its parent, followed by that process's own children",
       context do
    # Walked in order, a process's parent is the last one listed a level up.
    Enum.reduce(context.processes, [], fn process, above ->
      above = Enum.drop(above, length(above) - process["depth"])
      assert length(above) == process["depth"]
      if above != [], do: assert(process["ppid"] == hd(above)["pid"])
      [process | above]
    end)

    pids = Enum.map(context.processes, & &1["pid"])
    at = Enum.find_index(pids, &(&1 == context.helpers_parent))
    parent = Enum.at(context.processes, at)
    assert length(parent["childPids"]) == 2
    assert Enum.slice(pids, at + 1, 2) == parent["childPids"]
    context
  end

  step "a process's children are ordered by id", context do
    for process <- context.processes do
      children = for child <- context.processes, child["ppid"] == process["pid"], do: child["pid"]
      assert children == Enum.sort(children)
      assert process["childPids"] == children
    end

    context
  end

  step "the list starts at the MC's own process", context do
    assert [%{"depth" => 0, "pid" => pid} | rest] = context.processes
    assert pid == String.to_integer(System.pid())
    refute Enum.any?(rest, &(&1["depth"] == 0))
    context
  end

  # --- provider event logging: start-up, HAL-C2's events, settled tools, frames ------

  # Every record of a log, `{stream, record}`, in order: "NTIVE" as the provider sent it,
  # "CANON" what HAL-C2 made of it.
  defp streams(path) do
    path
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(fn line ->
      assert [_, stream, json] = Regex.run(~r/^\[[^\]]+\] (NTIVE|CANON): (.*)$/, line)
      {stream, JSON.decode!(json)}
    end)
  end

  defp prompt(context) do
    reply =
      HalC2.JsonRpc.Connection.call(context.conn, "session/prompt", %{"sessionId" => "acp-1"})

    assert {:ok, %{"stopReason" => "end_turn"}} = reply
    context
  end

  step "the provider log folder cannot be created", context do
    # Running, with its folder there, so the MC's restart starts it again.
    Mc.ensure(HalC2.ProviderLog.Retention)
    dir = HalC2.ProviderLog.dir()
    File.rm_rf!(dir)
    # A file where the folder goes: no folder can be made there, even as root.
    File.mkdir_p!(Path.dirname(dir))
    File.write!(dir, "")
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(dir) end)
    World.capture_log(context)
  end

  step "the MC starts without provider event logging", context do
    assert Process.alive?(Process.whereis(HalC2.ProviderLog.Retention))
    refute HalC2.ProviderLog.enabled?()
    provider_event("thread-unlogged", "turn/started")
    refute File.exists?(HalC2.ProviderLog.path("thread-unlogged"))
    context
  end

  step "a warning says why", context do
    logged = World.logged(context)
    # A regular file stands where the folder goes.
    assert logged =~
             "Provider event logging is off: its folder #{HalC2.ProviderLog.dir()} cannot be created (not a directory)"

    # The hourly check has no folder to look in: it does not run, so the folder's warning stands alone.
    refute logged =~ "Failed to check the provider logs"
    assert [_] = Regex.scan(~r/Provider event logging is off/, logged)

    context
  end

  step "a provider runs a turn", context do
    context =
      context
      |> World.create_thread("logged", "widgets")
      |> World.socket_message("logged", "say hello")

    World.await_run(context, "logged", &(&1["status"] == "completed"))
    Map.put(context, :logged, HalC2.ProviderLog.path(World.thread_id(context, "logged")))
  end

  step "the log holds the events as the provider sent them", context do
    methods = for {"NTIVE", %{"method" => method}} <- streams(context.logged), do: method
    assert "turn/started" in methods
    assert "item/completed" in methods
    assert "turn/completed" in methods
    context
  end

  step "the events HAL-C2 made of them", context do
    records = Enum.with_index(streams(context.logged))

    assert Enum.any?(records, fn {{stream, record}, _} ->
             stream == "CANON" and record["kind"] == "message" and is_map(record["patch"])
           end)

    # The run ends after the provider said its turn ended, made of what it said.
    [ended] = for {{"NTIVE", %{"method" => "turn/completed"}}, at} <- records, do: at

    assert Enum.any?(records, fn
             {{"CANON", %{"kind" => "run", "patch" => %{"s" => %{"status" => "completed"}}}}, at} ->
               at > ended

             _ ->
               false
           end)

    context
  end

  step "a provider reports a tool's output growing while the tool runs", context do
    context
    |> scripted_provider(~S"""
    import json, sys
    def update(u):
        sys.stdout.write(json.dumps({"jsonrpc": "2.0", "method": "session/update",
            "params": {"sessionId": "acp-1", "update": u}}) + "\n")
    for line in sys.stdin:
        msg = json.loads(line)
        if msg.get("method") == "session/prompt":
            update({"sessionUpdate": "tool_call", "toolCallId": "tc-grow", "title": "Run",
                    "status": "pending"})
            for n in range(1, 4):
                update({"sessionUpdate": "tool_call_update", "toolCallId": "tc-grow",
                        "status": "in_progress",
                        "content": [{"type": "content",
                                     "content": {"type": "text", "text": "line\n" * n}}]})
            update({"sessionUpdate": "tool_call_update", "toolCallId": "tc-grow",
                    "status": "completed",
                    "content": [{"type": "content",
                                 "content": {"type": "text", "text": "line\n" * 4}}]})
            sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": msg["id"],
                "result": {"stopReason": "end_turn"}}) + "\n")
            sys.stdout.flush()
    """)
    |> prompt()
  end

  defp tool_records do
    for {_, %{"params" => %{"update" => %{"toolCallId" => "tc-grow"} = update}}} <-
          log_records(),
        do: update
  end

  step "the log keeps the tool's start and its final result", context do
    assert [
             %{"sessionUpdate" => "tool_call", "status" => "pending"},
             %{"sessionUpdate" => "tool_call_update", "status" => "completed"} = final
           ] = tool_records()

    assert [%{"content" => %{"text" => "line\nline\nline\nline\n"}}] = final["content"]
    context
  end

  step "not each intermediate snapshot", context do
    refute Enum.any?(tool_records(), &(&1["status"] == "in_progress"))
    context
  end

  step "a provider's raw frame is decoded", context do
    context
    |> scripted_provider(~S"""
    import json, sys
    for line in sys.stdin:
        msg = json.loads(line)
        if msg.get("method") == "session/prompt":
            sys.stdout.write('{"jsonrpc": "2.0", "method": "session/update", "params": {"apiKey": "sk-cut\n')
            sys.stdout.write(json.dumps({"jsonrpc": "2.0", "method": "session/update",
                "params": {"sessionId": "acp-1",
                           "update": {"sessionUpdate": "plan", "entries": []}}}) + "\n")
            sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": msg["id"],
                "result": {"stopReason": "end_turn"}}) + "\n")
            sys.stdout.flush()
    """)
    |> prompt()
  end

  step "the log keeps the decoded frame", context do
    assert Enum.any?(log_records(), fn {_, record} ->
             match?(%{"params" => %{"update" => %{"sessionUpdate" => "plan"}}}, record)
           end)

    # Decoded, never as the text it came in.
    refute Enum.any?(log_records(), fn {_, record} -> is_binary(record) end)
    context
  end

  step "a frame that failed to decode is logged as a failure", context do
    assert [failure] = for({_, %{"stage" => "decode_failed"} = r} <- log_records(), do: r)
    assert failure["frame"] =~ ~s("method": "session/update")
    assert failure["frame"] =~ ~s("apiKey": "[REDACTED]")
    refute failure["frame"] =~ "sk-cut"
    assert failure["byteLength"] > 0
    context
  end

  # --- git status without a remote -----------------------------------------------------

  step "a project's repository has no remote", context do
    put_env(:trace, true)
    Mc.ensure({Registry, keys: :duplicate, name: HalC2.Traces.Registry})
    context = World.create_project(context, "unshared")
    assert World.git!(World.project(context, "unshared").root, ["remote"]) == ""
    context
  end

  step "its git status refreshes", context do
    :ok = HalC2.Traces.subscribe("ws.rpc.vcs.refreshStatus")
    cwd = World.project(context, "unshared").root
    {status, context} = rpc!(context, "vcs.refreshStatus", %{"cwd" => cwd})
    assert %{"isRepo" => true, "refName" => "main"} = status
    assert_receive {:hal_c2_span, "ws.rpc.vcs.refreshStatus", _}, 5_000
    context
  end

  step "diagnostics count no failure for it", context do
    {traces, context} = rpc!(context, "server.getTraceDiagnostics")

    assert %{"count" => 1, "failureCount" => 0} =
             Enum.find(traces["topSpansByCount"], &(&1["name"] == "ws.rpc.vcs.refreshStatus"))

    assert traces["failureCount"] == 0
    context
  end

  # --- a full disk under the log output ----------------------------------------------

  @full_disk :hal_c2_full_disk

  step "the filesystem holding the MC's log output becomes completely full", context do
    device = HalC2.Test.FullDevice.start()
    # A handler as the MC's console is at boot, moved as `HalC2.LogFile.install/0` moves it.
    :ok = :logger.add_handler(@full_disk, :logger_std_h, %{config: %{type: {:device, device}}})
    ExUnit.Callbacks.on_exit(fn -> :logger.remove_handler(@full_disk) end)
    :ok = HalC2.LogOutput.guard(@full_disk)
    assert {:ok, %{module: HalC2.LogOutput}} = :logger.get_handler_config(@full_disk)
    context
  end

  # A request handler's process that logs a line and ends: how it ended.
  defp logging_request(line) do
    {pid, ref} = spawn_monitor(fn -> require(Logger) && Logger.warning(line) end)
    assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 5_000
    reason
  end

  step "the MC writes log lines while handling requests", context do
    handler = Process.whereis(:"#{HalC2.LogOutput}_#{@full_disk}")
    ref = Process.monitor(handler)
    first = logging_request("a log line on a full disk")
    # The failed write ends the handler's process, as a full disk does.
    assert_receive {:DOWN, ^ref, :process, ^handler, _}, 5_000
    later = for n <- 1..3, do: logging_request("log line #{n} on a full disk")
    {_, context} = rpc!(context, "server.getSettings")
    Map.put(context, :logging_requests, [first | later])
  end

  step "the MC absorbs the log-write failure and stays running instead of crashing", context do
    assert Enum.all?(context.logging_requests, &(&1 == :normal))
    # The handler stays as it is, its lines lost. Removing it is what crashes: `:logger`
    # reports the removal on stderr from the process that logged, and on a full disk
    # that report raises there.
    assert {:ok, %{module: HalC2.LogOutput}} = :logger.get_handler_config(@full_disk)
    {_, context} = rpc!(context, "server.getSettings")
    context
  end

  # --- triage ------------------------------------------------------------------------

  # The agent CLIs are `fake_triage_agent.sh` copied in as `claude` and `codex`, or
  # absolute paths to nothing for one that is not installed. A scenario that names no
  # agent has neither: never this machine's.
  @fake_agent Path.expand("../../support/fake_triage_agent.sh", __DIR__)

  defp triage_agents(context, installed, exit_status \\ 0) do
    bin = Mc.tmp_dir(context.mc, "triage-bin")

    for {name, key} <- [{"claude", :claude_command}, {"codex", :codex_command}] do
      path = Path.join(bin, name)

      if name in installed do
        File.cp!(@fake_agent, path)
        File.chmod!(path, 0o755)
        File.write!(path <> ".exit", "#{exit_status}\n")
      end

      put_env(key, if(key == :codex_command, do: [path, "app-server"], else: [path]))
    end

    Map.put(context, :triage_bin, bin)
  end

  # The fake records its `$PWD`, which resolves links in the scenario's TMPDIR.
  defp same_dir?(a, b), do: File.stat!(a).inode == File.stat!(b).inode

  defp triage_call(context, name) do
    [cwd, args] =
      String.split(File.read!(Path.join(context.triage_bin, name <> ".call")), "\n", parts: 2)

    {cwd, String.split(args, <<0>>, trim: true)}
  end

  defp triage_folders do
    case File.ls(HalC2.Triage.reports_dir()) do
      {:ok, names} -> MapSet.new(names)
      {:error, _} -> MapSet.new()
    end
  end

  @doc "`hal-c2 triage [args]` as the operator types it (`the operator runs {string}`)."
  def run_triage(context, line) do
    ["hal-c2", "triage" | args] = OptionParser.split(line)
    context = if context[:triage_bin], do: context, else: triage_agents(context, [])
    before = triage_folders()

    opts = [
      tty?: context[:triage_tty] || false,
      launched_as: "hal-c2-service triage"
    ]

    output =
      ExUnit.CaptureIO.capture_io(context[:triage_input] || "", fn ->
        send(self(), {:triage_result, HalC2.Triage.command(args, opts)})
      end)

    assert_received {:triage_result, result}

    session =
      case MapSet.to_list(MapSet.difference(triage_folders(), before)) do
        [name] -> session(Path.join(HalC2.Triage.reports_dir(), name))
        [] -> nil
      end

    Map.merge(context, %{triage: result, triage_output: output, triage_session: session})
  end

  defp session(dir),
    do: %{dir: dir, context: Path.join(dir, "context.md"), prompt: Path.join(dir, "prompt.md")}

  defp triage_context(context), do: File.read!(context.triage_session.context)

  step "a new folder under the triage reports holds {string} and {string}",
       %{args: names} = context do
    assert %{dir: dir} = context.triage_session
    assert Path.dirname(dir) == Path.join(HalC2.Paths.state_dir(), "triage")
    assert Enum.sort(File.ls!(dir)) == Enum.sort(names)
    context
  end

  step "the context names the HAL-C2 version, its release tag, the operating system and the launch command",
       context do
    text = triage_context(context)
    version = HalC2.Upgrade.version()
    assert text =~ "- HAL-C2 version: #{version}\n"
    assert text =~ "- Release tag: v#{version} "
    {_family, os} = :os.type()
    assert text =~ ~r/- OS: \w+\/#{os} /
    assert text =~ "- Launched as: hal-c2-service triage\n"
    context
  end

  # The scenario's MC is running and its runtime record says so; a record whose
  # process has exited is then named as stale.
  step "the context says whether an MC is running, naming the dead process when its state file is stale",
       context do
    path = HalC2.RuntimeRecord.path()
    record = File.read!(path)
    assert triage_context(context) =~ "- MC: running (pid #{System.pid()}, http"

    {pid, 0} = System.cmd("sh", ["-c", "echo $$"])
    pid = String.to_integer(String.trim(pid))
    File.write!(path, JSON.encode!(%{"pid" => pid, "origin" => "http://127.0.0.1:3773"}))
    context = run_triage(context, "hal-c2 triage")
    File.write!(path, record)

    assert triage_context(context) =~
             "- MC: not running (server-runtime.json is stale: pid #{pid} is dead; last at http://127.0.0.1:3773)"

    context
  end

  step "the context lists the folders HAL-C2 keeps its files in", context do
    text = triage_context(context)
    dirs = HalC2.Paths.dirs()

    for dir <- [dirs.config, dirs.data, dirs.state, dirs.cache, Path.join(dirs.state, "logs")],
        do: assert(text =~ dir)

    assert text =~ "- MC log: #{HalC2.LogFile.path()}\n"
    assert text =~ "- Trace file (ndjson): #{HalC2.Traces.path()}\n"
    assert text =~ "- Provider logs: #{HalC2.ProviderLog.dir()}\n"
    assert text =~ "- Secrets (NEVER read this): "

    assert text =~
             "- Source checkouts (clone the source here, one folder per tag): #{HalC2.Triage.source_dir()}\n"

    context
  end

  step "only the Claude command-line agent is installed", context do
    triage_agents(context, ["claude"])
  end

  step "only the Codex command-line agent is installed", context do
    triage_agents(context, ["codex"])
  end

  step "both Claude and Codex are installed", context do
    triage_agents(context, ["claude", "codex"])
  end

  # "Codex is not installed" is updates_steps.exs': `:codex_command` names nothing,
  # and `run_triage/2` leaves Claude uninstalled too.

  step "neither Claude nor Codex is installed", context do
    triage_agents(context, [])
  end

  step "Codex or Claude is installed but exits with a non-zero status when started", context do
    triage_agents(context, ["codex"], 3)
  end

  # Picks the first agent listed when asked.
  step "the operator is at a terminal", context do
    Map.merge(context, %{triage_tty: true, triage_input: "1\n"})
  end

  step "there is no terminal to ask on", context do
    Map.put(context, :triage_tty, false)
  end

  # The agent runs on the operator's terminal (it gets this process's stdio) with the
  # prompt as its only argument: no print or exec mode.
  step "Claude opens interactively in the triage folder with the prompt", context do
    assert {cwd, args} = triage_call(context, "claude")
    assert same_dir?(cwd, context.triage_session.dir)
    assert args == [HalC2.Triage.launch_prompt(context.triage_session.prompt)]
    context
  end

  step "the triage command exits with Claude's exit status", context do
    assert File.read!(Path.join(context.triage_bin, "claude.exit")) == "0\n"
    assert context.triage == {:ok, 0}
    context
  end

  step "Codex opens with the model {string}", %{args: [model]} = context do
    assert {cwd, args} = triage_call(context, "codex")
    assert same_dir?(cwd, context.triage_session.dir)
    assert args == ["--model", model, HalC2.Triage.launch_prompt(context.triage_session.prompt)]
    context
  end

  step "the operator is asked which agent to use", context do
    assert context.triage_output =~ "Run triage with:\n  [1] Claude\n  [2] Codex\n> "
    assert {_cwd, _args} = triage_call(context, "claude")
    refute File.exists?(Path.join(context.triage_bin, "codex.call"))
    assert context.triage == {:ok, 0}
    context
  end

  step "the command fails saying to re-run with an agent named", context do
    assert {:error, message} = context.triage
    assert message =~ "there is no terminal to ask which to use"
    assert message =~ "Run it again with --agent claude or --agent codex."
    refute File.exists?(Path.join(context.triage_bin, "claude.call"))
    context
  end

  step "the command fails saying {string} is not installed or was not found on the path",
       %{args: [agent]} = context do
    assert context.triage == {:error, "#{agent} is not installed or was not found on the PATH."}
    context
  end

  step "the command says where {string} and {string} were written", %{args: names} = context do
    assert context.triage == {:ok, 0}

    for name <- names,
        do: assert(context.triage_output =~ "  #{Path.join(context.triage_session.dir, name)}\n")

    context
  end

  step "it says to paste the prompt into an agent of the operator's choice", context do
    assert context.triage_output =~ "Paste the prompt into an agent of your choice"
    context
  end

  step "the command exits with the agent's status and prints which agent exited and its exit code",
       context do
    assert context.triage == {:ok, 3}
    assert context.triage_output =~ "Codex exited with code 3.\n"
    context
  end

  step "it prints the paths to {string} and {string} along with the launch prompt so the operator can run an agent manually",
       %{args: names} = context do
    output = context.triage_output
    for name <- names, do: assert(output =~ Path.join(context.triage_session.dir, name))
    assert output =~ HalC2.Triage.launch_prompt(context.triage_session.prompt)
    context
  end

  # What the prompt tells the agent: the playbook's own rules.
  step "the agent follows the triage prompt", context do
    context = run_triage(context, "hal-c2 triage")
    Map.put(context, :triage_prompt, File.read!(context.triage_session.prompt))
  end

  step "it asks the user what went wrong before looking", context do
    prompt = context.triage_prompt
    assert prompt =~ "starting by asking the user what went wrong"

    assert prompt =~
             "your first message asks what went wrong, in\ntheir own words, before you look at anything"

    context
  end

  step "it reads the source at the installed release tag, not the latest source", context do
    prompt = context.triage_prompt

    assert prompt =~
             "Read the source at the release tag the context file names, not the latest source"

    assert triage_context(context) =~
             "- Release tag: v#{HalC2.Upgrade.version()} (read the source at this tag)"

    context
  end

  step "it does not patch the installed source", context do
    assert context.triage_prompt =~ "Never patch the installed source."
    context
  end

  step "it files a report only after the user explicitly agrees", context do
    prompt = context.triage_prompt
    assert prompt =~ "Never file, post or comment anywhere"
    assert prompt =~ "explicitly said yes to posting it"
    context
  end

  # --- triage from a client ----------------------------------------------------------

  # The source the MC fetches: a repository with this version's release tag.
  defp triage_source(context) do
    repo = World.git_repo(context, "hal-c2-source")
    World.git!(repo, ["tag", HalC2.Triage.release_tag(HalC2.Upgrade.version())])
    put_env(:triage_source_url, repo)
    put_env(:triage_source_notify, self())
    context
  end

  defp prepare_triage(context) do
    {result, context} =
      World.call(context, "server.prepareTriage", %{"client" => %{"label" => "Desktop"}})

    case result do
      {:ok, %{"prompt" => prompt}} ->
        [_, path] = Regex.run(~r/\ARead \[prompt\.md\]\(([^)]+)\) and follow it\. \z/, prompt)
        session = session(Path.dirname(URI.decode(path)))
        Map.merge(context, %{triage: result, triage_session: session, triage_draft: prompt})

      _ ->
        Map.put(context, :triage, result)
    end
  end

  step "a client asks the MC to prepare triage", context do
    context |> triage_source() |> prepare_triage()
  end

  step "the context file and the prompt are written as {string} writes them", context do
    assert Enum.sort(File.ls!(context.triage_session.dir)) == ["context.md", "prompt.md"]
    text = triage_context(context)
    assert text =~ "- Release tag: v#{HalC2.Upgrade.version()} "
    assert text =~ "- Provider logs: #{HalC2.ProviderLog.dir()}\n"
    assert text =~ "- Started from: Desktop "
    assert File.read!(context.triage_session.prompt) =~ HalC2.Triage.playbook()
    context
  end

  step "the source of the MC's version is fetched into the triage source checkouts in the background",
       context do
    tag = HalC2.Triage.release_tag(HalC2.Upgrade.version())
    dir = Path.join(HalC2.Triage.source_dir(), tag)

    assert triage_context(context) =~
             "The MC is fetching the source of #{tag} into:\n\n    #{dir}\n"

    assert_receive {:hal_c2_triage_source, ^dir, :ok}, 30_000
    assert File.read!(Path.join(dir, "README.md")) == "# hal-c2-source\n"
    context
  end

  step "the context tells the agent it runs inside the MC it checks, so it gives restart steps instead of restarting",
       context do
    text = triage_context(context)
    assert text =~ "## This session runs inside the MC it checks"
    assert text =~ "give the user the exact steps and let them do it"
    assert text =~ "- MC: running (pid #{System.pid()}); this session runs inside it"
    context
  end

  # The client's half: the palette entry, the thread it opens and its "What went
  # wrong?" placeholder. The MC's: the triage files and a thread under no project.
  step "the user chooses {string} in the command palette", context do
    context = prepare_triage(context)
    World.create_thread(context, "Triage", nil, %{"projectId" => nil})
  end

  step "a thread under {string} opens on the machine on screen, asking {string}", context do
    assert %{"projectId" => nil} = World.thread(context, "Triage")
    context
  end

  step "its draft links the triage playbook", context do
    assert context.triage_draft =~ "[prompt.md](#{URI.encode(context.triage_session.prompt)})"
    assert File.read!(context.triage_session.prompt) =~ HalC2.Triage.playbook()
    context
  end

  step "the user can pick any provider, describe the problem and send it", context do
    text = context.triage_draft <> "The sidebar is empty after an update."
    context = World.send_turn(context, "Triage", text)
    World.await_run(context, "Triage", &(&1["status"] == "completed"))
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(World.thread_id(context, "Triage")))

    assert [text] ==
             for(
               m <- HalC2.StreamState.list(state, "message"),
               m["role"] == "user",
               do: m["text"]
             )

    assert [_ | _] = World.replies(context, "Triage")
    context
  end

  # The draft and its move are the clients'. The MC's half: the destination answers its
  # own triage files, as a link the client puts in place of the old one.
  step "the user moves an unsent triage draft to another machine", context do
    origin = "Read [prompt.md](/elsewhere/triage/prompt.md) and follow it. "
    context |> Map.put(:triage_origin, origin) |> prepare_triage()
  end

  step "the destination prepares its own context and playbook", context do
    assert Path.dirname(context.triage_session.dir) == HalC2.Triage.reports_dir()
    assert File.read!(context.triage_session.prompt) =~ HalC2.Triage.playbook()
    assert File.exists?(context.triage_session.context)
    context
  end

  step "the draft links the new playbook while preserving edits made during the move", context do
    assert {:ok, %{"prompt" => prompt}} = context.triage

    assert prompt ==
             "Read [prompt.md](#{URI.encode(context.triage_session.prompt)}) and follow it. "

    refute prompt == context.triage_origin
    context
  end

  # Triage's folder is a file, so the destination cannot write its triage files.
  step "the destination cannot prepare triage", context do
    File.mkdir_p!(HalC2.Paths.state_dir())
    File.write!(HalC2.Triage.reports_dir(), "")
    context
  end

  step "the user moves a triage draft there", context do
    prepare_triage(context)
  end

  step "the draft stays on the original machine and the user sees the reason", context do
    assert {:error, message, %{"_tag" => "ServerPrepareTriageError"}} = context.triage

    assert message =~ "Could not write the triage files: "
    assert message =~ HalC2.Triage.reports_dir()
    File.rm!(HalC2.Triage.reports_dir())
    context
  end
end
