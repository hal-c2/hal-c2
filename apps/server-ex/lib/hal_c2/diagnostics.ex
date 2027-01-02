defmodule HalC2.Diagnostics do
  @moduledoc """
  What the MC and the processes it started are doing (Settings → Diagnostics).

  A sampler reads the process tree under the MC with `ps` every 2 seconds while a client
  watches the resource monitor (5 on battery, 15 in low power mode, locked, suspended or
  throttled, by the host power a desktop reported), and otherwise only when asked (a client starting to watch, or
  `server.retryResourceTelemetry`): its interval then reads 0, "On demand". The interval shown is
  the one the next sample is scheduled at, so a change in host power shows from the next sample
  on. It keeps an hour of samples; older ones are dropped whenever they are read or a sample is
  taken. From those come the process list (`server.getProcessDiagnostics`),
  the resource monitor's live snapshots and timeline (`subscribeResourceTelemetry`,
  `server.getResourceTelemetryHistory`) and the process history
  (`server.getProcessResourceHistory`). `server.signalProcess` only signals a
  process under the MC that is still the one a client saw. Each process's I/O
  comes from `/proc/<pid>/io` (storage bytes) where the platform has it, and is
  reported as unavailable elsewhere; the MC's own writes by operation are
  `HalC2.Diagnostics.Attribution`. Traces are recorded only while `HalC2.Traces`
  is on. Host power is what a desktop reported to `HalC2.BackgroundPolicy`; it reads as stale
  once the MC received no newer report within the reporting interval plus a grace period.

  Watchers get `{:hal_c2_resource_telemetry, mc, snapshot}` after every sample.
  """

  use GenServer

  alias HalC2.Diagnostics.Cgroup

  @watched_every 2_000
  @battery_every 5_000
  @constrained_every 15_000
  # A desktop reports at least every two minutes (every 30 seconds while the user is at it).
  @power_every 120_000
  @power_grace 30_000
  @keep :timer.hours(1)
  @min_window 1_000
  # A counter that moved over a longer gap than this is not attributed to the gap: the process
  # was probably not watched for part of it.
  @max_delta_gap 60_000
  # How long a host reading is shared with the clients asking after it.
  @host_ttl 5_000
  @host_table HalC2.Diagnostics.Host
  @providers ~w(codex claude opencode grok cursor-agent pi-acp node devin gemini muse)
  @shells ~w(zsh bash fish sh nu)

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "`server.getProcessDiagnostics`."
  def processes(_input \\ %{}) do
    root = os_pid()
    base = %{"serverPid" => root, "readAt" => now(), "agentScopes" => agent_scopes()}

    case tree(root) do
      {:ok, rows} ->
        threads = threads(rows, thread_programs())

        {:ok,
         Map.merge(base, %{
           "processCount" => length(rows),
           "totalRssBytes" => rows |> Enum.map(& &1.rss) |> Enum.sum(),
           "totalCpuPercent" => rows |> Enum.map(& &1.cpu) |> Enum.sum(),
           "processes" =>
             for(row <- rows, do: Map.merge(diagnostics_entry(row), thread_id(threads[row.pid]))),
           "error" => none()
         })}

      {:error, message} ->
        {:ok,
         Map.merge(base, %{
           "processCount" => 0,
           "totalRssBytes" => 0,
           "totalCpuPercent" => 0,
           "processes" => [],
           "error" => some(%{"message" => message})
         })}
    end
  end

  defp thread_id(nil), do: %{}
  defp thread_id(thread), do: %{"threadId" => thread}

  # The agents and terminal shells the MC runs, each with its thread: nil for a program
  # that names none, or that several threads share.
  defp thread_programs do
    host = HalC2.LocalServers.Host.module()

    (host.agents() ++ host.shells())
    |> Enum.group_by(& &1.pid, & &1.thread)
    |> Map.new(fn {pid, threads} ->
      case Enum.uniq(threads) do
        [thread] -> {pid, thread}
        _ -> {pid, nil}
      end
    end)
  end

  @doc """
  The thread of each process of a tree, by process id: that of the nearest program in
  `programs` (process id to thread, or nil for one of no thread) at or above it. `rows`
  list a process after its parent; one under none of the programs has nil.
  """
  @spec threads([%{pid: pos_integer, ppid: integer}], %{pos_integer => String.t() | nil}) ::
          %{pos_integer => String.t() | nil}
  def threads(rows, programs) do
    Enum.reduce(rows, %{}, fn row, found ->
      Map.put(found, row.pid, Map.get(programs, row.pid, found[row.ppid]))
    end)
  end

  defp agent_scopes do
    case HalC2.Subprocess.Scopes.status() do
      {:active, slice} ->
        %{"active" => true, "slice" => some(slice), "reason" => none()}

      {:inactive, reason} ->
        %{"active" => false, "slice" => none(), "reason" => some(reason)}
    end
  end

  @doc "`server.signalProcess`: only a process under this MC, and only the one that was seen."
  def signal(%{"pid" => pid, "startTimeMs" => started, "signal" => signal})
      when is_integer(pid) and pid > 0 and is_integer(started) and started >= 0 do
    result = %{"pid" => pid, "signal" => signal}
    # The contract's two signals only: the name reaches `kill` as its flag.
    name =
      if is_binary(signal), do: signal |> String.trim() |> String.trim_leading("SIG"), else: ""

    with {:ok, rows} <- tree(os_pid()),
         %{started: seen} <- Enum.find(rows, &(&1.pid == pid)) || :not_ours,
         true <- pid != os_pid() || :server,
         true <- abs(seen - started) < 2_000 || :replaced,
         true <- name in ["INT", "KILL"] || :bad_signal,
         {_, 0} <- stop_process(name, pid, rows) do
      {:ok, Map.merge(result, %{"signaled" => true, "message" => none()})}
    else
      reason ->
        message =
          case reason do
            :bad_signal -> "Only SIGINT and SIGKILL can be sent from here."
            :not_ours -> "That process is not one this MC started."
            :server -> "The MC itself cannot be signalled from here."
            :replaced -> "That process has already exited."
            {:error, message} -> message
            {out, _} -> String.trim(out)
          end

        {:ok, Map.merge(result, %{"signaled" => false, "message" => some(message)})}
    end
  end

  def signal(_input), do: {:error, "server.signalProcess needs a pid, startTimeMs and signal"}

  # Codex is told first which of its commands the user is stopping: it can report the exit
  # before anything after the signal runs.
  defp stop_process(name, pid, rows) do
    command = codex_command(rows, pid)
    if command, do: HalC2.Codex.ThreadRuntime.command_stop(command, :sent)
    result = HalC2.Executable.cmd("kill", ["-#{name}", "#{pid}"], stderr_to_stdout: true)

    if command && not match?({_, 0}, result),
      do: HalC2.Codex.ThreadRuntime.command_stop(command, :failed)

    result
  end

  # The Codex command `pid` is part of, by its item id: Codex starts each command as the
  # leader of a process group, with the id in its environment. A job the command moved to a
  # group of its own only inherited the id, and stopping that job does not end the command.
  defp codex_command(rows, pid) do
    by_pid = Map.new(rows, &{&1.pid, &1})

    with %{pgid: group} <- by_pid[pid],
         %{ppid: parent} <- by_pid[group],
         {:ok, id} when id != nil <- codex_command_id(group),
         {:ok, other} when other != id <- codex_command_id(parent) do
      id
    else
      _ -> nil
    end
  end

  # The variable in the environment `pid` was started with, or nil; `:error` when that
  # cannot be read. `ps -E` is macOS's way to show it, after the command.
  # sobelow_skip ["Traversal.FileModule"]
  # The path is /proc and a pid from `ps`.
  defp codex_command_id(pid) do
    environment =
      with {:error, _} <- File.read("/proc/#{pid}/environ"),
           {:unix, :darwin} <- :os.type(),
           {out, 0} <-
             HalC2.Executable.cmd("ps", ~w(-E -ww -o command= -p #{pid}), stderr_to_stdout: true) do
        {:ok, String.replace(out, ~r/\s+/, <<0>>)}
      end

    with {:ok, environment} <- environment do
      {:ok,
       environment
       |> :binary.split(<<0>>, [:global])
       |> Enum.find_value(fn
         "CODEX_TOOL_CALL_ID=" <> id when id != "" -> id
         _ -> nil
       end)}
    else
      _ -> :error
    end
  end

  @doc "`server.getTraceDiagnostics`: the trace files while tracing is on (`HalC2.Traces`)."
  def traces(_input \\ %{}) do
    if HalC2.Traces.enabled?(), do: {:ok, HalC2.Traces.diagnostics()}, else: {:ok, untraced()}
  end

  defp untraced do
    %{
      "traceFilePath" => Path.join([HalC2.Paths.state_dir(), "logs", "server.trace.ndjson"]),
      "scannedFilePaths" => [],
      "readAt" => now(),
      "recordCount" => 0,
      "parseErrorCount" => 0,
      "firstSpanAt" => none(),
      "lastSpanAt" => none(),
      "failureCount" => 0,
      "interruptionCount" => 0,
      "slowSpanThresholdMs" => 1_000,
      "slowSpanCount" => 0,
      "logLevelCounts" => %{},
      "topSpansByCount" => [],
      "slowestSpans" => [],
      "commonFailures" => [],
      "latestFailures" => [],
      "latestWarningAndErrorLogs" => [],
      "partialFailure" => none(),
      "error" =>
        some(%{
          "kind" => "trace-file-not-found",
          "message" => "This MC does not record traces."
        })
    }
  end

  @doc """
  `server.getHostResources`: CPU use comes from two readings of the CPU counters 200ms apart.
  A reading is shared: clients asking while one is taken, or within five seconds of its
  end (`:host_reading_ttl_ms`), get that one. Nothing reads the host when nobody asks. A
  fresh reading is read from a table, without waiting on the sampler.
  """
  def host(_input \\ %{}) do
    cond do
      reading = cached_host() ->
        {:ok, reading}

      Process.whereis(__MODULE__) ->
        {:ok, GenServer.call(__MODULE__, :host, 15_000) || read_host()}

      true ->
        {:ok, read_host()}
    end
  catch
    # The sampler went away mid-call: this client reads for itself.
    :exit, _ -> {:ok, read_host()}
  end

  @doc """
  The host's resources for a placement offer (`HalC2.LoadBalancing`), which has a deadline:
  a fresh shared reading (`host/1`), or one read here, never waiting on the sampler.
  """
  def host_reading, do: cached_host() || read_host()

  # The shared reading while it is fresh, by when it was taken; nil otherwise.
  defp cached_host do
    fresh = Application.get_env(:hal_c2, :host_reading_ttl_ms, @host_ttl)

    case :ets.lookup(@host_table, :host) do
      [{:host, at, reading}] -> if System.monotonic_time(:millisecond) - at < fresh, do: reading
      [] -> nil
    end
  rescue
    # No sampler, so no table.
    ArgumentError -> nil
  end

  # In a container the machine's own numbers are cut to what the container may use.
  defp read_host do
    limits = Cgroup.limits(host_root())
    {total, available} = memory()
    {cpu, count} = cpu(limits.cpu)
    memory = limits.memory || %{total: total, available: available}

    %{
      "sampledAt" => System.system_time(:millisecond),
      "cpuUtilization" => cpu,
      "cpuCount" => count,
      "availableMemoryBytes" => min(available, memory.available),
      "totalMemoryBytes" => min(total, memory.total)
    }
  end

  # The folder `/proc` and `/sys` are in, a test's own in tests.
  defp host_root, do: Application.get_env(:hal_c2, :host_root, "/")

  defp processors(which \\ :logical_processors) do
    case :erlang.system_info(which) do
      count when is_integer(count) -> count
      _ -> System.schedulers_online()
    end
  end

  @doc "`server.getProcessResourceHistory`."
  def history(%{"windowMs" => window, "bucketMs" => bucket}),
    do: {:ok, GenServer.call(__MODULE__, {:history, :process, window, bucket})}

  def history(_input), do: missing_window("server.getProcessResourceHistory")

  @doc "`server.getResourceTelemetryHistory`."
  def telemetry_history(%{"windowMs" => window, "bucketMs" => bucket}),
    do: {:ok, GenServer.call(__MODULE__, {:history, :telemetry, window, bucket})}

  def telemetry_history(_input), do: missing_window("server.getResourceTelemetryHistory")

  # A history request without its window is refused, as a bad request, not crashed on.
  defp missing_window(method), do: {:error, "#{method} needs a windowMs and a bucketMs"}

  @doc "`server.retryResourceTelemetry`: samples now."
  def retry(_input \\ %{}),
    do: {:ok, %{"accepted" => true, "snapshot" => GenServer.call(__MODULE__, :sample_now)}}

  @doc """
  A history request held to what the MC keeps: a window of one second to an hour, in buckets
  of one second up to the window.
  """
  def history_bounds(window, bucket) do
    window = window |> whole() |> max(@min_window) |> min(@keep)
    {window, bucket |> whole() |> max(1_000) |> min(window)}
  end

  # A fraction of a millisecond is no bucket: truncated, and anything else counts as nothing.
  defp whole(value) when is_integer(value), do: value
  defp whole(value) when is_float(value), do: trunc(value)
  defp whole(_value), do: 0

  @doc """
  What a cumulative counter adds between two readings `gap_ms` apart: the difference, or nothing
  when it went backwards or the readings are too far apart to attribute.
  """
  def counter_delta(earlier, later, gap_ms)
      when later >= earlier and gap_ms >= 0 and gap_ms <= @max_delta_gap,
      do: later - earlier

  def counter_delta(_earlier, _later, _gap_ms), do: 0

  @doc "The latest resource sample as a `ResourceTelemetrySnapshot`, without sampling again."
  def snapshot, do: GenServer.call(__MODULE__, :snapshot)

  def subscribe(pid, ref \\ nil), do: GenServer.call(__MODULE__, {:subscribe, pid, ref})
  def unsubscribe(pid, ref \\ nil), do: GenServer.cast(__MODULE__, {:unsubscribe, pid, ref})

  # --- sampler -----------------------------------------------------------------

  # Kept beside the samples: the processes seen to start and exit (`lifecycle/2`), counted as
  # samples are taken, and the host reading being taken for clients (`host/1`),
  # `{monitor_ref, waiting_callers}`. The reading shared with them is `{:host, at, reading}`
  # in `@host_table`, `at` the monotonic time it was taken.
  @added %{lifecycle: {0, 0}, host_read: nil}

  @impl true
  def init(nil) do
    HalC2.Diagnostics.Attribution.create()
    host_table()
    {:ok, Map.merge(%{samples: [], watchers: %{}, timer: nil, interval: 0}, @added)}
  end

  defp host_table do
    if :ets.whereis(@host_table) == :undefined,
      do: :ets.new(@host_table, [:named_table, :protected, :set, read_concurrency: true])
  end

  @impl true
  def handle_call(:sample_now, _from, state) do
    power = reported_power()
    state = sample(state, power)
    {:reply, snapshot(state, power), state}
  end

  def handle_call(:snapshot, _from, state) do
    state = retained(state)
    {:reply, snapshot(state, reported_power()), state}
  end

  def handle_call({:subscribe, pid, ref}, _from, state) do
    watchers = HalC2.Watchers.add(state.watchers, pid, ref)
    power = reported_power()
    state = sample(%{state | watchers: watchers}, power)
    {:reply, {:ok, snapshot(state, power)}, state}
  end

  def handle_call({:history, kind, window, bucket}, _from, state) do
    state = retained(state)
    {window, bucket} = history_bounds(window, bucket)
    at = System.system_time(:millisecond)

    {:reply, history(kind, Enum.reverse(state.samples), at - window, window, bucket, state),
     state}
  end

  # Replies nil when the reading failed: the caller reads for itself.
  def handle_call(:host, from, state) do
    case cached_host() do
      nil -> read_host(state, from)
      reading -> {:reply, reading, state}
    end
  end

  @impl true
  def handle_cast({:unsubscribe, pid, ref}, state) do
    watchers = HalC2.Watchers.remove(state.watchers, pid, ref)
    {:noreply, unwatched(%{state | watchers: watchers})}
  end

  # A sample already on its way when the last watcher left is dropped.
  @impl true
  def handle_info(:sample, %{watchers: watchers} = state) when watchers == %{},
    do: {:noreply, state}

  def handle_info(:sample, state) do
    power = reported_power()
    state = sample(%{state | timer: nil}, power)

    HalC2.Watchers.notify(
      state.watchers,
      {:hal_c2_resource_telemetry, node(), snapshot(state, power)}
    )

    {:noreply, state}
  end

  # The host reading ended (`read_host/2`): shared from when it was taken, not from now.
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{host_read: {ref, waiting}} = state) do
    reading =
      case reason do
        {:shutdown, {:host_reading, at, reading}} ->
          :ets.insert(@host_table, {:host, at, reading})
          reading

        _failed ->
          nil
      end

    for from <- waiting, do: GenServer.reply(from, reading)
    {:noreply, %{state | host_read: nil}}
  end

  def handle_info({:DOWN, _ref, :process, pid, _}, state),
    do: {:noreply, unwatched(%{state | watchers: Map.delete(state.watchers, pid)})}

  # Anything else, such as what a process of another version of this sampler sent, is dropped.
  def handle_info(_message, state), do: {:noreply, state}

  # A sampler from before it kept its armed interval: a running timer is armed again at the
  # watched cadence, which the next sample corrects for the host power. It asks nothing of
  # `HalC2.BackgroundPolicy`, which may be suspended by the same upgrade.
  # One from before it counted starts and exits or shared host readings counts from its
  # next sample and reads the host on the next ask.
  @impl true
  def code_change(_old, state, _extra) do
    host_table()
    {:ok, Map.merge(@added, Map.delete(armed(state), :host))}
  end

  defp armed(%{interval: _} = state), do: state
  defp armed(%{timer: nil} = state), do: Map.put(state, :interval, 0)

  defp armed(state) do
    Process.cancel_timer(state.timer)
    timer = Process.send_after(self(), :sample, @watched_every)
    Map.merge(state, %{timer: timer, interval: @watched_every})
  end

  # A client asking while the host is being read waits for that reading; otherwise one is
  # taken, off this process (it takes 200ms), and shared with whoever asks meanwhile. The
  # reading comes back as its process's exit, with the monotonic time it was taken: a
  # monitor's `:DOWN` is a message every version of this sampler handles, so one left
  # over a release downgrade is dropped rather than crashing the older sampler.
  defp read_host(%{host_read: {ref, waiting}} = state, from),
    do: {:noreply, %{state | host_read: {ref, [from | waiting]}}}

  defp read_host(state, from) do
    {_pid, ref} =
      spawn_monitor(fn ->
        reading = read_host()
        exit({:shutdown, {:host_reading, System.monotonic_time(:millisecond), reading}})
      end)

    {:noreply, %{state | host_read: {ref, [from]}}}
  end

  # `power` is the host power as shown, resolved once per sample (`reported_power/0`).
  defp sample(state, power) do
    if state.timer, do: Process.cancel_timer(state.timer)
    at = System.system_time(:millisecond)

    {samples, lifecycle} =
      case {tree(os_pid()), state.samples} do
        {{:ok, rows}, [{_, before} | _]} ->
          {starts, exits} = lifecycle(before, rows)
          {seen_starts, seen_exits} = state.lifecycle
          {[{at, rows} | state.samples], {seen_starts + starts, seen_exits + exits}}

        {{:ok, rows}, []} ->
          {[{at, rows}], state.lifecycle}

        _ ->
          {state.samples, state.lifecycle}
      end

    # 0 is "On demand": nobody watches, so nothing samples on its own.
    interval = if state.watchers == %{}, do: 0, else: watched_interval(power)

    retained(%{
      state
      | samples: samples,
        lifecycle: lifecycle,
        timer: if(interval > 0, do: Process.send_after(self(), :sample, interval)),
        interval: interval
    })
  end

  @doc """
  The processes that started and exited between two samples' rows: `{starts, exits}`. A
  process is the same only by pid and start time, so a reused id is one exit and one start.
  """
  def lifecycle(before, rows) do
    earlier = MapSet.new(before, &key/1)
    later = MapSet.new(rows, &key/1)

    {MapSet.size(MapSet.difference(later, earlier)),
     MapSet.size(MapSet.difference(earlier, later))}
  end

  # Samples an hour old and older are gone.
  defp retained(state) do
    at = System.system_time(:millisecond)
    %{state | samples: Enum.take_while(state.samples, fn {t, _} -> at - t <= @keep end)}
  end

  # The last watcher leaving stops the sampling.
  defp unwatched(%{watchers: watchers, timer: timer} = state) when watchers == %{} do
    if timer, do: Process.cancel_timer(timer)
    %{state | timer: nil, interval: 0}
  end

  defp unwatched(state), do: state

  @doc """
  How often a watched monitor samples given the host power a desktop reported: every 5 seconds
  on battery, every 15 in low power mode, locked, suspended or thermally throttled, every 2
  otherwise, and every 2 for power that is stale or unknown.
  """
  def watched_interval(%{"stale" => true}), do: @watched_every
  def watched_interval(%{"source" => source}) when source in ["unknown", nil], do: @watched_every

  def watched_interval(power) do
    cond do
      power["suspended"] == true or power["locked"] == "true" or
        power["lowPowerMode"] == "true" or power["thermalState"] in ["serious", "critical"] ->
        @constrained_every

      power["onBattery"] == "true" ->
        @battery_every

      true ->
        @watched_every
    end
  end

  @doc """
  The reported host power as shown, `age_ms` after the MC received it: stale once that is
  longer than the reporting interval plus a grace period, when the MC never received it
  (`nil`), or when the report says so. The report's own `updatedAt` is the client's clock and
  is not compared with the MC's.
  """
  def power_view(power, age_ms) do
    fresh? =
      power["stale"] != true and is_integer(age_ms) and age_ms <= @power_every + @power_grace

    Map.put(power, "stale", not fresh?)
  end

  # The host power as shown: what a desktop reported, or unknown. The MC's own probe
  # (`node-linux`) is not a report. One call to `HalC2.BackgroundPolicy`.
  defp reported_power do
    case HalC2.BackgroundPolicy.host_power() do
      {%{"source" => source} = power, age} when source not in ["unknown", "node-linux", nil] ->
        power_view(power, age)

      _ ->
        unknown_power()
    end
  end

  # --- telemetry ---------------------------------------------------------------

  # `ResourceTelemetrySnapshot` from the latest sample, with the host power as shown.
  defp snapshot(state, power) do
    {at, rows} = List.first(state.samples, {System.system_time(:millisecond), []})
    first_seen = first_seen(state.samples)

    previous = previous_sample(state.samples)

    processes =
      for row <- rows do
        {io_read, io_write, semantics} = io(row)
        {read_rate, write_rate} = io_rates(row, at, previous)

        %{
          "identity" => identity(row),
          "ppid" => row.ppid,
          "childPids" => row.children,
          "depth" => row.depth,
          "name" => row.name,
          "command" => row.command,
          "status" => row.stat,
          "category" => category(row),
          "cpuPercent" => row.cpu,
          "cpuTimeMs" => row.cpu_time,
          "residentBytes" => row.rss,
          "peakResidentBytes" => peak_rss(state.samples, key(row)),
          "virtualBytes" => row.vsz,
          "ioReadBytes" => io_read,
          "ioWriteBytes" => io_write,
          "ioReadBytesPerSecond" => read_rate,
          "ioWriteBytesPerSecond" => write_rate,
          "ioSemantics" => semantics,
          "runTimeMs" => max(at - row.started, 0),
          "firstSeenAt" => iso(Map.get(first_seen, key(row), at)),
          "lastSeenAt" => iso(at)
        }
      end

    backend = aggregate(rows, state.samples, state.lifecycle)
    empty = aggregate([], [], {0, 0})

    %{
      "readAt" => iso(at),
      "sampleIntervalMs" => state.interval,
      "processes" => processes,
      "groups" => %{
        "backend" => backend,
        "electron" => empty,
        "monitor" => empty,
        "allHalC2" => backend
      },
      "power" => power,
      "speedLimitPercent" => none(),
      "attribution" => %{
        "readAt" => iso(at),
        "entries" => HalC2.Diagnostics.Attribution.entries()
      },
      "health" => health(state, length(rows))
    }
  end

  # `{starts, exits}` are the processes seen to start and exit since the sampler started.
  defp aggregate(rows, samples, {starts, exits}) do
    %{
      "processCount" => length(rows),
      "currentCpuPercent" => rows |> Enum.map(& &1.cpu) |> Enum.sum(),
      "cpuTimeMs" => rows |> Enum.map(& &1.cpu_time) |> Enum.sum(),
      "currentRssBytes" => rows |> Enum.map(& &1.rss) |> Enum.sum(),
      "peakRssBytes" =>
        samples
        |> Enum.map(fn {_, rows} -> rows |> Enum.map(& &1.rss) |> Enum.sum() end)
        |> Enum.max(fn -> 0 end),
      "ioReadBytes" => rows |> Enum.map(&elem(io(&1), 0)) |> Enum.sum(),
      "ioWriteBytes" => rows |> Enum.map(&elem(io(&1), 1)) |> Enum.sum(),
      "ioReadBytesPerSecond" => 0,
      "ioWriteBytesPerSecond" => 0,
      "processStarts" => starts,
      "processExits" => exits
    }
  end

  defp health(state, count) do
    %{
      "native" => %{
        "status" => if(state.samples == [], do: "starting", else: "healthy"),
        "lastSampleAt" =>
          case state.samples do
            [{at, _} | _] -> some(iso(at))
            [] -> none()
          end,
        "lastError" => none()
      },
      "desktop" => %{"status" => "unavailable", "lastSampleAt" => none(), "lastError" => none()},
      "sidecarVersion" => none(),
      "sidecarPid" => none(),
      "restartCount" => 0,
      "collectionDurationMicros" => 0,
      "scannedProcessCount" => count,
      "retainedProcessCount" => count,
      "inaccessibleProcessCount" => 0
    }
  end

  defp unknown_power do
    %{
      "source" => "unknown",
      "idle" => "unknown",
      "idleSeconds" => nil,
      "locked" => "unknown",
      "suspended" => false,
      "onBattery" => "unknown",
      "lowPowerMode" => "unknown",
      "thermalState" => "unknown",
      "stale" => true,
      "updatedAt" => now()
    }
  end

  defp category(%{depth: 0}), do: "server"

  defp category(row) do
    cond do
      row.name in @shells ->
        "terminal-root"

      Enum.any?(@providers, &(row.name == &1 or String.starts_with?(row.name, &1 <> "-"))) ->
        "provider-root"

      true ->
        "server-child"
    end
  end

  # --- history -----------------------------------------------------------------

  # `samples` are every sample kept, oldest first; the window is those taken from `from` on.
  # Chosen as `window_added/2` chooses them, which they are paired with: after the clock
  # stepped back, a sample older than `from` can follow one inside the window.
  defp history(kind, samples, from, window, bucket, state) do
    in_window = Enum.filter(samples, fn {t, _} -> t >= from end)
    # Each sample in the window beside what its processes added.
    added = Enum.zip(in_window, window_added(samples, from))

    buckets =
      added
      |> Enum.group_by(fn {{t, _}, _} -> div(t, bucket) end)
      |> Enum.sort()
      |> Enum.map(fn {index, in_bucket} ->
        io =
          for {_, moved} <- in_bucket, {_, read, write} <- Map.values(moved), reduce: {0, 0} do
            {sum_read, sum_write} -> {sum_read + read, sum_write + write}
          end

        bucket(kind, index, bucket, Enum.map(in_bucket, &elem(&1, 0)), io)
      end)

    root = os_pid()

    top =
      added
      |> Enum.flat_map(fn {{t, rows}, moved} ->
        Enum.map(rows, &{t, &1, Map.get(moved, key(&1), {0, 0, 0})})
      end)
      |> Enum.group_by(fn {_, row, _} -> key(row) end)
      |> Enum.map(fn {key, seen} ->
        {first, _, _} = hd(seen)
        {last, latest, _} = List.last(seen)
        cpu = Enum.map(seen, fn {_, row, _} -> row.cpu end)
        peak = seen |> Enum.map(fn {_, row, _} -> row.rss end) |> Enum.max()

        counted =
          for {_, _, {cpu, read, write}} <- seen, reduce: {0, 0, 0} do
            {sum_cpu, sum_read, sum_write} -> {sum_cpu + cpu, sum_read + read, sum_write + write}
          end

        stats = %{
          "avgCpuPercent" => Enum.sum(cpu) / length(cpu),
          "maxCpuPercent" => Enum.max(cpu),
          "sampleCount" => length(seen)
        }

        {elem(counted, 0), summary(kind, key, latest, stats, {first, last, peak, counted}, root)}
      end)
      |> Enum.sort_by(&elem(&1, 0), :desc)
      |> Enum.take(20)
      |> Enum.map(&elem(&1, 1))

    base = %{
      "readAt" => now(),
      "windowMs" => window,
      "bucketMs" => bucket,
      "sampleIntervalMs" => state.interval,
      "retainedSampleCount" => length(state.samples),
      "buckets" => buckets,
      "topProcesses" => top
    }

    case kind do
      :telemetry ->
        latest = in_window |> List.last({0, []}) |> elem(1)
        Map.put(base, "health", health(state, length(latest)))

      :process ->
        Map.merge(base, %{
          "totalCpuSecondsApprox" => top |> Enum.map(& &1["cpuSecondsApprox"]) |> Enum.sum(),
          "error" => none()
        })
    end
  end

  defp bucket(kind, index, size, samples, {io_read, io_write}) do
    cpu = for {_, rows} <- samples, do: rows |> Enum.map(& &1.cpu) |> Enum.sum()

    %{
      "startedAt" => iso(index * size),
      "endedAt" => iso((index + 1) * size),
      "avgCpuPercent" => Enum.sum(cpu) / length(cpu),
      "maxCpuPercent" => Enum.max(cpu),
      "maxRssBytes" =>
        samples
        |> Enum.map(fn {_, rows} -> rows |> Enum.map(& &1.rss) |> Enum.sum() end)
        |> Enum.max(),
      "maxProcessCount" => samples |> Enum.map(fn {_, rows} -> length(rows) end) |> Enum.max()
    }
    |> then(
      &if(kind == :telemetry,
        do: Map.merge(&1, %{"ioReadBytes" => io_read, "ioWriteBytes" => io_write}),
        else: &1
      )
    )
  end

  @doc """
  The CPU time and storage bytes each process added in the window from `from` on: for every
  sample taken then (`samples` are `{at, rows}`, oldest first), in order, `%{key => {cpu_ms,
  read, write}}` with what each process's counters moved since its last reading
  (`counter_delta/3`). A process missing from a sample keeps its last reading as the baseline.
  A reading that straddles `from` counts only the share of its interval that falls inside, so
  the windows on either side of any instant add up to the whole; a process is the same only
  by pid and start time. A process first seen in the window that started in it counts all its
  counters hold, however long before its first reading it started; one that started before
  the window is counted from its first reading on.
  """
  def window_added(samples, from) do
    {_baselines, added} =
      Enum.reduce(samples, {%{}, []}, fn {at, rows}, {baselines, added} ->
        moved =
          for row <- rows,
              at >= from,
              since when since != nil <- [since(baselines, row, from)],
              into: %{} do
            {key(row), moved(since, row, at, from)}
          end

        baselines = Enum.reduce(rows, baselines, &Map.put(&2, key(&1), {at, &1}))
        {baselines, if(at >= from, do: [moved | added], else: added)}
      end)

    Enum.reverse(added)
  end

  # What a process's counters are counted from: its last reading, `{at, row}`, or its start in
  # the window, `{:started, at}`; nil for a process first seen in the window that started before.
  defp since(baselines, row, from) do
    cond do
      since = baselines[key(row)] -> since
      row.started >= from -> {:started, row.started}
      true -> nil
    end
  end

  # Counters count up from zero at a process's start: all of them were added in the window.
  defp moved({:started, _at}, later, _at_now, _from) do
    {read, write} =
      case Map.get(later, :io) do
        {read, write} -> {max(read, 0), max(write, 0)}
        nil -> {0, 0}
      end

    {max(later.cpu_time, 0), read, write}
  end

  defp moved({before, earlier}, later, at, from), do: moved(earlier, later, before, at, from)

  # A process's I/O counts only where both readings have it.
  defp moved(earlier, later, before, at, from) do
    inside = &inside(counter_delta(&1, &2, at - before), before, at, from)

    {read, write} =
      case {Map.get(earlier, :io), Map.get(later, :io)} do
        {{read0, write0}, {read, write}} -> {inside.(read0, read), inside.(write0, write)}
        _ -> {0, 0}
      end

    {inside.(earlier.cpu_time, later.cpu_time), read, write}
  end

  @doc """
  The share of `amount`, added evenly from `before` to `at`, that falls at or after `from`.
  Taken as `amount` less the share before `from`, rounded down, so shares on either side of
  an instant add up to `amount` exactly.
  """
  def inside(amount, before, at, from) when from > before and at > before,
    do: amount - div(amount * (min(from, at) - before), at - before)

  def inside(amount, _before, _at, _from), do: amount

  # `counted` is what the process added inside the window: `{cpu_ms, read, write}`.
  defp summary(:telemetry, _key, row, stats, {first, last, peak, {cpu, read, write}}, _root) do
    Map.merge(stats, %{
      "identity" => identity(row),
      "ppid" => row.ppid,
      "depth" => row.depth,
      "name" => row.name,
      "command" => row.command,
      "category" => category(row),
      "firstSeenAt" => iso(first),
      "lastSeenAt" => iso(last),
      "currentCpuPercent" => row.cpu,
      "cpuTimeMs" => cpu,
      "currentRssBytes" => row.rss,
      "peakRssBytes" => peak,
      "ioReadBytes" => read,
      "ioWriteBytes" => write,
      "ioSemantics" => elem(io(row), 2)
    })
  end

  defp summary(:process, key, row, stats, {first, last, peak, {cpu, _read, _write}}, root) do
    Map.merge(stats, %{
      "processKey" => key,
      "pid" => row.pid,
      "ppid" => row.ppid,
      "command" => row.command,
      "depth" => row.depth,
      "isServerRoot" => row.pid == root,
      "firstSeenAt" => iso(first),
      "lastSeenAt" => iso(last),
      "currentCpuPercent" => row.cpu,
      "cpuSecondsApprox" => cpu / 1000,
      "currentRssBytes" => row.rss,
      "maxRssBytes" => peak
    })
  end

  defp first_seen(samples) do
    samples
    |> Enum.reverse()
    |> Enum.reduce(%{}, fn {t, rows}, seen ->
      Enum.reduce(rows, seen, &Map.put_new(&2, key(&1), t))
    end)
  end

  defp peak_rss(samples, key) do
    for({_, rows} <- samples, row <- rows, key(row) == key, do: row.rss) |> Enum.max(fn -> 0 end)
  end

  defp key(row), do: "#{row.pid}:#{row.started}"

  # `{read, write, semantics}` for a sampled row; rows without counters read as unavailable.
  defp io(row) do
    case Map.get(row, :io) do
      {read, write} -> {read, write, "storage"}
      nil -> {0, 0, "unavailable"}
    end
  end

  defp previous_sample([_latest, {at, rows} | _]), do: {at, Map.new(rows, &{key(&1), &1})}
  defp previous_sample(_), do: nil

  defp io_rates(row, at, {before, rows}) when at > before do
    with {read, write} <- Map.get(row, :io),
         %{io: {read_before, write_before}} <- rows[key(row)] do
      per_second = &round(counter_delta(&2, &1, at - before) * 1000 / (at - before))
      {per_second.(read, read_before), per_second.(write, write_before)}
    else
      _ -> {0, 0}
    end
  end

  defp io_rates(_row, _at, _previous), do: {0, 0}
  defp identity(row), do: %{"pid" => row.pid, "startTimeMs" => max(row.started, 0)}

  defp diagnostics_entry(row) do
    %{
      "pid" => row.pid,
      "startTimeMs" => max(row.started, 0),
      "ppid" => row.ppid,
      "pgid" => if(row.pgid, do: some(row.pgid), else: none()),
      "status" => row.stat,
      "cpuPercent" => row.cpu,
      "rssBytes" => row.rss,
      "elapsed" => row.etime,
      "command" => row.command,
      "depth" => row.depth,
      "childPids" => row.children
    }
  end

  # --- process tree --------------------------------------------------------------

  # Every process under `root`, root first, with its depth and children.
  defp tree(root) do
    format = "pid=,ppid=,pgid=,stat=,%cpu=,rss=,vsz=,time=,etime=,lstart=,command="

    case HalC2.Executable.cmd("ps", ["-axo", format],
           stderr_to_stdout: true,
           env: [{"LC_ALL", "C"}]
         ) do
      {out, 0} ->
        # `ps` is a child of the MC and lists itself; its row is not a process the MC started.
        rows =
          for line <- String.split(out, "\n", trim: true),
              row = row(line),
              not String.ends_with?(row.command, " -axo " <> format),
              do: row

        children = Enum.group_by(rows, & &1.ppid)

        case Enum.find(rows, &(&1.pid == root)) do
          nil -> {:error, "The MC's own process was not found."}
          row -> {:ok, row |> walk(0, children) |> Enum.map(&Map.put(&1, :io, proc_io(&1.pid)))}
        end

      {out, _} ->
        {:error, String.trim(out)}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp row(line) do
    case String.split(String.trim(line), ~r/\s+/, parts: 15) do
      [pid, ppid, pgid, stat, cpu, rss, vsz, time, etime, _day, month, date, clock, year, command] ->
        command =
          if(command == "", do: "?", else: command |> redact_command() |> String.slice(0, 500))

        %{
          pid: String.to_integer(pid),
          ppid: String.to_integer(ppid),
          pgid:
            case Integer.parse(pgid) do
              {pgid, _} -> pgid
              :error -> nil
            end,
          stat: stat,
          cpu: parse_float(cpu),
          rss: String.to_integer(rss) * 1024,
          vsz: String.to_integer(vsz) * 1024,
          cpu_time: cpu_time_ms(time),
          etime: etime,
          command: command,
          name: command |> String.split(" ") |> hd() |> Path.basename(),
          started: started_ms(month, date, clock, year)
        }

      _ ->
        nil
    end
  end

  defp redact_command(command) do
    command
    |> String.replace(
      ~r/(authorization["']?\s*[:=]\s*["']?(?:bearer|basic|token)?\s*)[^\s"',\}]+/i,
      "\\1[REDACTED]"
    )
    |> String.replace(
      ~r/((?<!\S)--authorization\s+["']?(?:(?:bearer|basic|token)\s+)?)(?!-)[^\s"',\}]+/i,
      "\\1[REDACTED]"
    )
    |> String.replace(~r/\bbearer\s+[^\s"',\}]+/i, "Bearer [REDACTED]")
    # `ps` joins argv with spaces, so an unquoted value (`--password correct
    # horse`) runs to the next option or the end: over-masking is the safe side.
    |> String.replace(
      ~r/\b(token|password|passwd|api[-_]?key|api[-_]?token)(["']?\s*[:=]\s*["'])[^"']*/i,
      "\\1\\2[REDACTED]"
    )
    |> String.replace(
      ~r/\b(token|password|passwd|api[-_]?key|api[-_]?token)(["']?\s*[:=]\s*)(?!["']|\[REDACTED\](?:\s+--?[A-Za-z]|\z)).*?(?=\s+--?[A-Za-z]|\z)/i,
      "\\1\\2[REDACTED]"
    )
    |> String.replace(
      ~r/((?<!\S)--(?:token|password|passwd|api[-_]?key|api[-_]?token)\s+["']?)(?!-|\[REDACTED\](?:\s+--?[A-Za-z]|\z)).*?(?=\s+--?[A-Za-z]|\z)/i,
      "\\1[REDACTED]"
    )
  end

  # Each process right after its parent, then its own children, in order of id.
  defp walk(row, depth, children) do
    kids = children |> Map.get(row.pid, []) |> Enum.sort_by(& &1.pid)
    row = Map.merge(row, %{depth: depth, children: Enum.map(kids, & &1.pid)})
    [row | Enum.flat_map(kids, &walk(&1, depth + 1, children))]
  end

  # Storage bytes from `/proc/<pid>/io` (Linux), or nil where there is none to read.
  defp proc_io(pid) do
    with {:ok, text} <-
           File.read(
             Path.join([Application.get_env(:hal_c2, :proc_dir, "/proc"), "#{pid}", "io"])
           ),
         [_, read] <- Regex.run(~r/^read_bytes:\s*(\d+)/m, text),
         [_, write] <- Regex.run(~r/^write_bytes:\s*(\d+)/m, text) do
      {String.to_integer(read), String.to_integer(write)}
    else
      _ -> nil
    end
  end

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  # `ps` start time (`lstart`, local time, whole seconds) as unix ms.
  defp started_ms(month, date, clock, year) do
    [hour, minute, second] = clock |> String.split(":") |> Enum.map(&String.to_integer/1)
    month = Enum.find_index(@months, &(&1 == month)) + 1
    local = {{String.to_integer(year), month, String.to_integer(date)}, {hour, minute, second}}

    case :calendar.local_time_to_universal_time_dst(local) do
      [utc | _] -> (:calendar.datetime_to_gregorian_seconds(utc) - 62_167_219_200) * 1000
      [] -> 0
    end
  rescue
    _ -> 0
  end

  @doc "`ps`'s cumulative CPU time, `[[dd-]hh:]mm:ss[.cc]`, in milliseconds; 0 when unreadable."
  def cpu_time_ms(time) do
    {days, clock} =
      case String.split(time, "-") do
        [days, clock] -> {String.to_integer(days), clock}
        [clock] -> {0, clock}
      end

    seconds =
      clock
      |> String.split(":")
      |> Enum.map(&parse_float/1)
      |> Enum.reduce(0, &(&2 * 60 + &1))

    round((days * 86_400 + seconds) * 1000)
  rescue
    _ -> 0
  end

  defp parse_float(text) do
    case Float.parse(String.replace(text, ",", ".")) do
      {value, _} -> value
      :error -> 0.0
    end
  end

  # Busy share of all CPUs (0..1) between two readings of /proc/stat; nil where there is none,
  # where the counters did not advance, or where the core count changed between readings.
  # `:cpu_counters` (a zero-arity function) replaces the /proc/stat read in tests.
  defp cpu_utilization do
    reader = Application.get_env(:hal_c2, :cpu_counters, &cpu_times/0)

    with {:ok, first} <- reader.(),
         :ok <- Process.sleep(200),
         {:ok, second} <- reader.() do
      cpu_share(first, second)
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc """
  The machine's load over the last minute, to a tenth, or nil where the system does not say,
  and its CPU count.
  """
  # Reviewed: a constant path; `:host_root` is a test's.
  # sobelow_skip ["Traversal.FileModule"]
  @spec load() :: {float | nil, pos_integer}
  def load do
    text =
      case :os.type() do
        {:unix, :darwin} -> HalC2.Command.run("sysctl", ["-n", "vm.loadavg"], timeout: 2_000)
        _ -> File.read(Path.join(host_root(), "proc/loadavg"))
      end

    text =
      case text do
        {:ok, %{stdout: out}} -> String.trim_leading(out, "{ ")
        {:ok, out} -> out
        _ -> ""
      end

    case Float.parse(text) do
      {load, _} -> {Float.round(load, 1), processors()}
      :error -> {nil, processors()}
    end
  end

  # The CPU use and count of the machine, or of what a cgroup's limit leaves of it.
  defp cpu(nil), do: {cpu_utilization(), processors()}

  defp cpu(%{cpus: quota, dir: dir}) do
    cpus = min(quota, processors(:logical_processors_available))
    from = System.monotonic_time(:microsecond)
    before = Cgroup.cpu_used(dir)
    machine = cpu_utilization()
    used = Cgroup.cpu_used(dir)
    elapsed = System.monotonic_time(:microsecond) - from
    own = if before && used && elapsed > 0, do: (used - before) / elapsed

    {limited_cpu_use(cpus, own, machine && processors() * (1 - machine)), max(trunc(cpus), 1)}
  end

  @doc """
  The busy share (0..1) of a cgroup's `cpus`: of what the cgroup leaves of them and what is
  `idle` on the whole machine, the smaller is what a new program would get. `used` is in CPUs
  too, and either is nil when it could not be read.
  """
  @spec limited_cpu_use(number, number | nil, number | nil) :: float | nil
  def limited_cpu_use(cpus, used, idle) do
    case Enum.filter([used && cpus - used, idle], & &1) do
      [] -> nil
      free -> (1 - Enum.min(free) / cpus) |> max(0.0) |> min(1.0)
    end
  end

  @doc false
  def cpu_share({idle1, total1, cores}, {idle2, total2, cores}) do
    total = total2 - total1
    idle = idle2 - idle1

    if total > 0 and idle >= 0, do: min(1.0, max(0.0, 1 - idle / total)), else: nil
  end

  def cpu_share(_, _), do: nil

  defp cpu_times do
    with {:ok, stat} <- File.read("/proc/stat"),
         ["cpu" <> _ | fields] <- stat |> String.split("\n", parts: 2) |> hd() |> String.split() do
      [user, nice, system, idle, iowait, irq, softirq, steal | _] =
        fields |> Enum.map(&String.to_integer/1) |> Kernel.++(List.duplicate(0, 8))

      cores = for "cpu" <> n <- String.split(stat, ~r/\s/), n != "", do: n

      {:ok,
       {idle + iowait, user + nice + system + idle + iowait + irq + softirq + steal,
        length(cores)}}
    else
      _ -> :error
    end
  end

  # Total and available memory, in bytes.
  # Reviewed: a constant path; `:host_root` is a test's.
  # sobelow_skip ["Traversal.FileModule"]
  defp memory do
    case :os.type() do
      {:unix, :darwin} ->
        page = sysctl("hw.pagesize")
        {out, _} = HalC2.Executable.cmd("vm_stat", [])

        pages =
          for name <- ["Pages free", "Pages inactive", "Pages speculative"],
              [_, count] <- [Regex.run(~r/#{name}:\s+(\d+)/, out)],
              do: String.to_integer(count)

        {sysctl("hw.memsize"), Enum.sum(pages) * page}

      _ ->
        info = File.read!(Path.join(host_root(), "proc/meminfo"))

        kb = fn key ->
          [value] = Regex.run(~r/#{key}:\s+(\d+)/, info, capture: :all_but_first)
          String.to_integer(value) * 1024
        end

        {kb.("MemTotal"), kb.("MemAvailable")}
    end
  rescue
    _ -> {0, 0}
  end

  defp sysctl(key) do
    {out, 0} = HalC2.Executable.cmd("sysctl", ["-n", key])
    String.to_integer(String.trim(out))
  end

  defp os_pid, do: String.to_integer(System.pid())

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp some(value), do: %{"_tag" => "Some", "value" => value}
  defp none, do: %{"_tag" => "None"}
end
