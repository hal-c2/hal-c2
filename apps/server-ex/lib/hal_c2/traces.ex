defmodule HalC2.Traces do
  @moduledoc """
  The MC's local trace file and the client spans it accepts (Settings → Diagnostics).

  While tracing is on (`config :hal_c2, trace: true`, `HAL_C2_TRACE=1`), `span/3` appends
  one `effect-span` record per finished span to `<home>/logs/server.trace.ndjson`,
  rotating at 10 MiB into `.1` … `.10`. Clients post OTLP JSON to
  `/api/observability/v1/traces`; `accept/1` keeps those spans as `otlp-span`
  records and hands the payload to the running trace exporters
  (`HalC2.Plugins.export_traces/1`): sending spans to the user's own collector is
  a plugin's job (the observability plugin), and with no exporter running the MC
  sends nothing anywhere. `diagnostics/0` reads the files back into
  `ServerTraceDiagnosticsResult` (`server.getTraceDiagnostics`).
  """

  require Logger

  @max_bytes 10 * 1024 * 1024
  @max_files 10
  @slow_ms 1_000
  @top 10
  @recent 20
  @severe ~w(warning warn error fatal)

  @doc "Whether this MC records spans."
  def enabled?, do: Application.get_env(:hal_c2, :trace, false) == true

  @doc """
  `url` safe to show a client or write to a log: no userinfo, and no query
  values, only their names. Collector URLs commonly carry credentials in both,
  under names no list keeps up with (`sig`, `credential`); the exporter keeps
  using the real one.
  """
  def redacted_url(url) when is_binary(url) do
    uri = URI.parse(url)

    query =
      case uri.query do
        nil ->
          nil

        query ->
          query
          |> URI.query_decoder()
          |> Enum.map(fn {key, _value} -> {key, "[REDACTED]"} end)
          |> URI.encode_query()
      end

    %URI{uri | userinfo: nil, query: query} |> URI.to_string()
  end

  def redacted_url(_url), do: nil

  def path, do: Path.join([HalC2.Paths.state_dir(), "logs", "server.trace.ndjson"])

  @doc """
  Runs `fun` and, while tracing is on, records it as a span named `name`. A result of
  `{:error, reason}` or a raise records a failure; the result is returned unchanged.
  """
  def span(name, attributes \\ %{}, fun) do
    if enabled?() do
      started = System.system_time(:nanosecond)

      try do
        result = fun.()

        exit =
          case result do
            {:error, reason} -> %{"_tag" => "Failure", "cause" => cause(reason)}
            _ -> %{"_tag" => "Success"}
          end

        record_span(name, attributes, started, System.system_time(:nanosecond), exit)
        result
      rescue
        error ->
          exit = %{"_tag" => "Failure", "cause" => Exception.message(error)}
          record_span(name, attributes, started, System.system_time(:nanosecond), exit)
          reraise error, __STACKTRACE__
      end
    else
      fun.()
    end
  end

  @doc """
  The receipt for a span: the caller is sent `{:hal_c2_span, name, attributes}` once a span named
  `name` is in the trace file, and not for one that could not be written. A no-op where the registry is not running.
  """
  def subscribe(name) do
    if Process.whereis(HalC2.Traces.Registry),
      do: {:ok, _} = Registry.register(HalC2.Traces.Registry, name, nil)

    :ok
  end

  defp notify(name, attributes) do
    if Process.whereis(HalC2.Traces.Registry),
      do:
        Registry.dispatch(HalC2.Traces.Registry, name, fn entries ->
          for {pid, _} <- entries, do: send(pid, {:hal_c2_span, name, attributes})
        end)
  end

  @doc "Records a span that already happened, from `started_ms` until now."
  def finished(name, attributes, started_ms, exit \\ %{"_tag" => "Success"}) do
    if enabled?(),
      do:
        record_span(
          name,
          attributes,
          started_ms * 1_000_000,
          System.system_time(:nanosecond),
          exit
        )

    :ok
  end

  defp record_span(name, attributes, started, ended, exit) do
    if append_span(name, attributes, started, ended, exit) == :ok, do: notify(name, attributes)
    :ok
  end

  defp append_span(name, attributes, started, ended, exit) do
    append(%{
      "type" => "effect-span",
      "name" => name,
      "kind" => "internal",
      "traceId" => hex(16),
      "spanId" => hex(8),
      "sampled" => true,
      "startTimeUnixNano" => Integer.to_string(started),
      "endTimeUnixNano" => Integer.to_string(ended),
      "durationMs" => (ended - started) / 1_000_000,
      "attributes" => attributes,
      "events" => [],
      "links" => [],
      "exit" => exit
    })
  end

  # --- HTTP requests -------------------------------------------------------------------

  @request_events [
    [:bandit, :request, :start],
    [:bandit, :request, :stop],
    [:bandit, :request, :exception]
  ]

  @doc """
  Records each HTTP request the listener serves as an `http.server <method>` span while
  tracing is on, from Bandit's telemetry, and logs a request that raised with its address.
  Credentials in the address are redacted where the record is written. Idempotent.
  """
  def attach do
    case :telemetry.attach_many(__MODULE__, @request_events, &__MODULE__.handle_request/4, nil) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  @doc false
  def handle_request(
        [:bandit, :request, :start],
        _measurements,
        %{telemetry_span_context: ctx},
        _
      ) do
    if enabled?(), do: Process.put({__MODULE__, ctx}, System.system_time(:nanosecond))
    :ok
  end

  def handle_request([:bandit, :request, event], _measurements, metadata, _) do
    case Process.delete({__MODULE__, metadata[:telemetry_span_context]}) do
      nil -> :ok
      started -> request_span(event, metadata, started)
    end

    :ok
  rescue
    # A handler that raises is detached, and no later request would be traced.
    error -> Logger.warning("Failed to trace a request: #{Exception.message(error)}")
  end

  defp request_span(event, metadata, started) do
    conn = metadata[:conn]
    method = if conn, do: conn.method, else: "UNKNOWN"
    url = if conn, do: Plug.Conn.request_url(conn), else: nil

    attributes =
      if conn,
        do: %{
          "http.request.method" => method,
          "url.full" => url,
          "url.path" => conn.request_path,
          "url.query" => conn.query_string,
          "http.response.status_code" => conn.status
        },
        else: %{"http.request.method" => method}

    failure =
      case {event, metadata} do
        {:exception, %{exception: exception}} -> failure_message(exception)
        {:stop, %{error: error}} -> to_string(error)
        {:stop, _} when is_integer(conn.status) and conn.status >= 500 -> "HTTP #{conn.status}"
        _ -> nil
      end

    exit =
      if failure, do: %{"_tag" => "Failure", "cause" => failure}, else: %{"_tag" => "Success"}

    record_span(
      "http.server #{method}",
      attributes,
      started,
      System.system_time(:nanosecond),
      exit
    )

    # Bandit logs a crash without the address it was for.
    if event == :exception, do: Logger.warning("#{method} #{url} failed: #{failure}")
  end

  defp failure_message(exception) when is_exception(exception), do: Exception.message(exception)
  defp failure_message(reason), do: inspect(reason, limit: 20)

  @doc """
  Client spans (an OTLP JSON `TraceData` payload): kept in the trace file while tracing
  is on, and handed to the running trace exporters (`HalC2.Plugins.export_traces/1`).
  `:ok`, or `{:error, :export}` when an exporter refused them.
  """
  def accept(payload) do
    # A client's spans name the addresses it reached, credentials and all.
    payload = HalC2.Redact.term(payload)

    if enabled?() do
      try do
        payload |> decode_otlp() |> Enum.each(&append/1)
      rescue
        error ->
          Logger.warning("Failed to decode client OTLP traces: #{Exception.message(error)}")
      end
    end

    HalC2.Plugins.export_traces(payload)
  end

  # --- OTLP JSON -> otlp-span records (decodeOtlpTraceRecords) -----------------------

  @kinds %{1 => "internal", 2 => "server", 3 => "client", 4 => "producer", 5 => "consumer"}

  defp decode_otlp(%{"resourceSpans" => resource_spans}) do
    for resource_span <- resource_spans,
        resource = attributes(get_in(resource_span, ["resource", "attributes"])),
        scope_span <- resource_span["scopeSpans"] || [],
        scope = scope_span["scope"] || %{},
        span <- scope_span["spans"] || [] do
      started = nanos(span["startTimeUnixNano"])
      ended = nanos(span["endTimeUnixNano"])
      status = span["status"] || %{}

      %{
        "type" => "otlp-span",
        "name" => span["name"],
        "traceId" => span["traceId"],
        "spanId" => span["spanId"],
        "sampled" => true,
        "kind" => Map.get(@kinds, span["kind"], "internal"),
        "startTimeUnixNano" => Integer.to_string(started),
        "endTimeUnixNano" => Integer.to_string(ended),
        "durationMs" => (ended - started) / 1_000_000,
        "attributes" => attributes(span["attributes"]),
        "resourceAttributes" => resource,
        "scope" =>
          %{"attributes" => attributes(scope["attributes"])}
          |> put_present("name", scope["name"])
          |> put_present("version", scope["version"]),
        "events" =>
          for event <- span["events"] || [] do
            %{
              "name" => event["name"],
              "timeUnixNano" => event["timeUnixNano"],
              "attributes" => attributes(event["attributes"])
            }
          end,
        "links" =>
          for link <- span["links"] || [] do
            %{
              "traceId" => link["traceId"],
              "spanId" => link["spanId"],
              "attributes" => attributes(link["attributes"])
            }
          end,
        "status" =>
          %{"code" => to_string(status["code"] || 0)} |> put_present("message", status["message"])
      }
      |> put_present("parentSpanId", span["parentSpanId"])
    end
  end

  defp decode_otlp(_), do: []

  defp put_present(map, _key, value) when value in [nil, ""], do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp attributes(nil), do: %{}
  defp attributes(list), do: Map.new(list, &{&1["key"], value(&1["value"])})

  defp value(%{"stringValue" => v}), do: v
  defp value(%{"boolValue" => v}), do: v
  defp value(%{"intValue" => v}), do: v
  defp value(%{"doubleValue" => v}), do: v
  defp value(%{"bytesValue" => v}), do: v
  defp value(%{"arrayValue" => %{"values" => values}}), do: Enum.map(values, &value/1)
  defp value(%{"kvlistValue" => %{"values" => values}}), do: attributes(values)
  defp value(_), do: nil

  defp nanos(value) when is_integer(value), do: value

  defp nanos(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> n
      _ -> 0
    end
  end

  defp nanos(_), do: 0

  # --- the file --------------------------------------------------------------------

  defp append(record) do
    path = path()
    File.mkdir_p!(Path.dirname(path))
    rotate(path)

    # Traces hold thread and terminal content: a log this MC creates is its
    # owner's alone (a rotated log keeps the mode it was created with).
    HalC2.Paths.create_private!(path)

    # Every record passes here: none keeps a credential from an address (`HalC2.Redact`).
    line = [record |> HalC2.Redact.term() |> JSON.encode!(), ?\n]

    HalC2.Diagnostics.Attribution.write("server-trace", "append", IO.iodata_length(line), fn ->
      File.write!(path, line, [:append])
    end)

    :ok
  rescue
    error ->
      Logger.warning("Failed to write a trace record: #{Exception.message(error)}")
      :error
  end

  @doc """
  Moves `path` aside as `path.1` once it holds `max_bytes`, shifting older backups up and
  dropping `path.<backups>`, so a log keeps at most `backups` older files beside it. The trace
  file and the provider event logs rotate here.
  """
  # `path` is the trace file or a provider log, both named by this MC under its own home.
  # sobelow_skip ["Traversal.FileModule"]
  def rotate(path, max_bytes \\ @max_bytes, backups \\ @max_files) do
    case File.stat(path) do
      {:ok, %{size: size}} when size >= max_bytes ->
        File.rm("#{path}.#{backups}")

        for n <- (backups - 1)..1//-1,
            do: File.rename("#{path}.#{n}", "#{path}.#{n + 1}")

        File.rename(path, "#{path}.1")

      _ ->
        :ok
    end
  end

  # --- diagnostics (aggregateTraceDiagnostics) ---------------------------------------

  @doc "`server.getTraceDiagnostics` for the MC's trace files."
  def diagnostics do
    path = path()
    paths = for(n <- @max_files..1//-1, do: "#{path}.#{n}") ++ [path]
    files = for p <- paths, {:ok, text} <- [File.read(p)], do: {p, text}
    base = empty(path, paths)

    if files == [] do
      Map.put(
        base,
        "error",
        some(%{"kind" => "trace-file-not-found", "message" => "No local trace files were found."})
      )
    else
      aggregate(base, files)
    end
  end

  defp empty(path, paths) do
    %{
      "traceFilePath" => path,
      "scannedFilePaths" => paths,
      "readAt" => iso_now(),
      "recordCount" => 0,
      "parseErrorCount" => 0,
      "firstSpanAt" => none(),
      "lastSpanAt" => none(),
      "failureCount" => 0,
      "interruptionCount" => 0,
      "slowSpanThresholdMs" => @slow_ms,
      "slowSpanCount" => 0,
      "logLevelCounts" => %{},
      "topSpansByCount" => [],
      "slowestSpans" => [],
      "commonFailures" => [],
      "latestFailures" => [],
      "latestWarningAndErrorLogs" => [],
      "partialFailure" => none(),
      "error" => none()
    }
  end

  defp aggregate(base, files) do
    {spans, errors} =
      for {_path, text} <- files,
          line <- String.split(text, ~r/\r?\n/, trim: true),
          reduce: {[], 0} do
        {spans, errors} ->
          case parse(line) do
            {:ok, span} -> {[span | spans], errors}
            :error -> {spans, errors + 1}
          end
      end

    spans = Enum.reverse(spans)
    failures = Enum.filter(spans, &(&1.exit == "Failure"))

    top =
      spans
      |> Enum.group_by(& &1.name)
      |> Enum.map(fn {name, group} ->
        total = group |> Enum.map(& &1.duration) |> Enum.sum()

        %{
          "name" => name,
          "count" => length(group),
          "failureCount" => Enum.count(group, &(&1.exit == "Failure")),
          "totalDurationMs" => total,
          "averageDurationMs" => total / length(group),
          "maxDurationMs" => group |> Enum.map(& &1.duration) |> Enum.max()
        }
      end)
      |> Enum.sort_by(&{-&1["count"], -&1["maxDurationMs"]})
      |> Enum.take(@top)

    common =
      failures
      |> Enum.group_by(&{&1.name, &1.cause})
      |> Enum.map(fn {{name, cause}, group} ->
        latest = Enum.max_by(group, & &1.ended)

        %{
          "name" => name,
          "cause" => cause,
          "count" => length(group),
          "lastSeenAt" => iso(latest.ended),
          "traceId" => latest.trace_id,
          "spanId" => latest.span_id
        }
      end)
      |> Enum.sort(&({&1["count"], &1["lastSeenAt"]} >= {&2["count"], &2["lastSeenAt"]}))
      |> Enum.take(@top)

    logs = for span <- spans, log <- span.logs, do: {span, log}

    %{
      base
      | "recordCount" => length(spans),
        "logLevelCounts" => logs |> Enum.frequencies_by(fn {_, log} -> log.level end),
        "latestWarningAndErrorLogs" =>
          logs
          |> Enum.filter(fn {_, log} -> String.downcase(log.level) in @severe end)
          |> Enum.sort_by(fn {_, log} -> log.seen end, :desc)
          |> Enum.take(@recent)
          |> Enum.map(fn {span, log} ->
            %{
              "spanName" => span.name,
              "level" => log.level,
              "message" => log.message,
              "seenAt" => iso(log.seen),
              "traceId" => span.trace_id,
              "spanId" => span.span_id
            }
          end),
        "parseErrorCount" => errors,
        "firstSpanAt" =>
          spans |> Enum.map(& &1.started) |> Enum.min(fn -> nil end) |> maybe_iso(),
        "lastSpanAt" => spans |> Enum.map(& &1.ended) |> Enum.max(fn -> nil end) |> maybe_iso(),
        "failureCount" => length(failures),
        "interruptionCount" => Enum.count(spans, &(&1.exit == "Interrupted")),
        "slowSpanCount" => Enum.count(spans, &(&1.duration >= @slow_ms)),
        "topSpansByCount" => top,
        "slowestSpans" =>
          spans
          |> Enum.sort_by(& &1.duration, :desc)
          |> Enum.take(@top)
          |> Enum.map(&occurrence/1),
        "commonFailures" => common,
        "latestFailures" =>
          failures
          |> Enum.sort_by(& &1.ended, :desc)
          |> Enum.take(@recent)
          |> Enum.map(&Map.put(occurrence(&1), "cause", &1.cause))
    }
  end

  defp occurrence(span) do
    %{
      "name" => span.name,
      "durationMs" => span.duration,
      "endedAt" => iso(span.ended),
      "traceId" => span.trace_id,
      "spanId" => span.span_id
    }
  end

  # A record written before records were redacted (`append/1`) may hold a credential: it is
  # redacted as it is read too.
  defp parse(line) do
    with {:ok, %{} = record} <- JSON.decode(line),
         record = HalC2.Redact.term(record),
         name when is_binary(name) and name != "" <- record["name"],
         trace_id when is_binary(trace_id) <- record["traceId"],
         span_id when is_binary(span_id) <- record["spanId"],
         duration when is_number(duration) <- record["durationMs"],
         ended when ended > 0 <- nanos(record["endTimeUnixNano"]) do
      {exit, cause} = outcome(record)

      {:ok,
       %{
         name: name,
         trace_id: trace_id,
         span_id: span_id,
         duration: duration,
         started: div(nanos(record["startTimeUnixNano"]), 1_000_000),
         ended: div(ended, 1_000_000),
         exit: exit,
         cause: cause,
         logs: logs(record["events"], div(ended, 1_000_000))
       }}
    else
      _ -> :error
    end
  end

  # The log lines a span holds: events with an `effect.logLevel` attribute, the event's
  # name being the message. `seen` is the span's end when an event has no time of its own.
  defp logs(events, span_ended) when is_list(events) do
    for %{"name" => message, "attributes" => %{"effect.logLevel" => level}} = event <- events,
        is_binary(message) and message != "" and is_binary(level) and level != "" do
      time = nanos(event["timeUnixNano"] || event["startTimeUnixNano"])

      %{
        level: level,
        message: message,
        seen: if(time > 0, do: div(time, 1_000_000), else: span_ended)
      }
    end
  end

  defp logs(_events, _ended), do: []

  # `effect-span` records carry an exit; OTLP spans from clients carry a status,
  # 2 being an error.
  defp outcome(%{"exit" => %{"_tag" => tag} = exit}), do: {tag, failure_cause(exit["cause"])}

  defp outcome(%{"status" => %{"code" => code} = status}) when code in ["2", 2],
    do: {"Failure", failure_cause(status["message"])}

  defp outcome(_), do: {"Success", nil}

  defp failure_cause(text) when is_binary(text) and text != "", do: String.trim(text)
  defp failure_cause(_), do: "Failure"

  defp cause(reason) when is_binary(reason), do: reason
  defp cause(%{"message" => message}) when is_binary(message), do: message
  defp cause(%{"_tag" => tag}), do: tag
  defp cause(reason), do: inspect(reason)

  defp hex(bytes), do: bytes |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
  defp maybe_iso(nil), do: none()
  defp maybe_iso(ms), do: some(iso(ms))
  defp iso_now, do: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
  defp some(value), do: %{"_tag" => "Some", "value" => value}
  defp none, do: %{"_tag" => "None"}
end
