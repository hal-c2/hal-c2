defmodule HalC2Plugins.Observability.Exporter do
  @moduledoc """
  The observability plugin's settings as plain data, where its exports go, and the
  resource monitor's grouping. The plugin process (`HalC2Plugins.Observability`)
  does the talking; this module only reads settings and snapshots, so it can be
  checked on its own (`validate/1`, `groups/1`, `status/1`).

  Settings are the plugin's form: `otlpTracesUrl`, `otlpMetricsUrl` and
  `otlpLogsUrl` name the user's own collector per signal (empty sends nothing),
  and `otlpHeaders` is `name=value` pairs joined by commas, values URL-decoded,
  as the `HAL_C2_OTLP_HEADERS` the core exporter took was. Only traces have a
  producer today (the spans clients post to the MC); metrics and logs endpoints
  are kept and shown as configured until the MC produces them.

  `groups/1` groups a resource snapshot's processes by what they are for, as the
  TUI's resource monitor section did: a provider or terminal root and everything
  under it, and the server with the rest.
  """

  @signals [
    {"traces", "otlpTracesUrl", "OTLP traces endpoint"},
    {"metrics", "otlpMetricsUrl", "OTLP metrics endpoint"},
    {"logs", "otlpLogsUrl", "OTLP logs endpoint"}
  ]

  # An export of nothing, which a collector takes as any other.
  @empty_exports %{
    "traces" => %{"resourceSpans" => []},
    "metrics" => %{"resourceMetrics" => []},
    "logs" => %{"resourceLogs" => []}
  }

  # How long a test of an endpoint waits, connecting included.
  @test_ms 5_000

  @groups [
    {"server", "Server"},
    {"provider", "Providers"},
    {"terminal", "Terminals"}
  ]

  # --- settings -------------------------------------------------------------------

  @doc """
  `:ok` when every endpoint is empty or an http(s) address with a host, and the
  headers read as `name=value` pairs; otherwise the first problem, in the
  setting's own words.
  """
  def validate(settings) when is_map(settings) do
    Enum.find_value(@signals, :ok, fn {_signal, key, label} ->
      case endpoint(settings[key]) do
        {:ok, _url} -> nil
        :error -> {:error, "#{label}: give an http:// or https:// address, or leave it empty."}
      end
    end)
    |> case do
      :ok ->
        case headers(settings) do
          {:ok, _headers} -> :ok
          :error -> {:error, "Export headers: give name=value pairs joined by commas."}
        end

      error ->
        error
    end
  end

  def validate(_settings), do: {:error, "The settings are not a map."}

  @doc "The endpoint configured for `signal` (`\"traces\"`, `\"metrics\"`, `\"logs\"`), or nil."
  def endpoint_for(settings, signal) do
    case List.keyfind(@signals, signal, 0) do
      {^signal, key, _label} ->
        case endpoint(settings[key]) do
          {:ok, url} -> url
          :error -> nil
        end

      nil ->
        nil
    end
  end

  # An endpoint to export to: nil when unset, `{:ok, url}` when it names one.
  defp endpoint(value) when value in [nil, ""], do: {:ok, nil}

  defp endpoint(value) when is_binary(value) do
    uri = URI.parse(String.trim(value))

    if uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "",
      do: {:ok, String.trim(value)},
      else: :error
  end

  defp endpoint(_value), do: :error

  @doc """
  The headers every export carries, from the `otlpHeaders` setting: `{:ok, map}`
  with values URL-decoded, or `:error` when a pair names no value.
  """
  def headers(settings) do
    case settings["otlpHeaders"] do
      value when value in [nil, ""] ->
        {:ok, %{}}

      value when is_binary(value) ->
        value
        |> String.split(",")
        |> Enum.reduce_while({:ok, %{}}, fn pair, {:ok, acc} ->
          case String.split(pair, "=", parts: 2) do
            [key, header_value] ->
              key = String.trim(key)

              if key == "",
                do: {:halt, :error},
                else: {:cont, {:ok, Map.put(acc, key, URI.decode(String.trim(header_value)))}}

            _ ->
              {:halt, :error}
          end
        end)

      _ ->
        :error
    end
  end

  @doc """
  `url` safe to show a client or write to a log: no userinfo, and no query
  values, only their names. Collector URLs commonly carry credentials in both,
  under names no list keeps up with (`sig`, `credential`); exports keep using
  the real one.
  """
  def redacted(url) when is_binary(url) do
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

  def redacted(_url), do: nil

  @doc """
  How clients show this MC's export (`HalC2.Plugins.Extension`'s
  `trace_export_status/1`): a signal is on exactly when its endpoint names one,
  with its address redacted.
  """
  def status(settings) do
    Map.new(@signals, fn {signal, _key, _label} ->
      url = endpoint_for(settings, signal)
      {signal, url}
    end)
    |> then(fn urls ->
      %{
        "tracesEnabled" => urls["traces"] != nil,
        "tracesUrl" => redacted(urls["traces"]),
        "metricsEnabled" => urls["metrics"] != nil,
        "metricsUrl" => redacted(urls["metrics"]),
        "logsEnabled" => urls["logs"] != nil,
        "logsUrl" => redacted(urls["logs"])
      }
    end)
  end

  @doc """
  What a value of `OTEL_SDK_DISABLED`, OpenTelemetry's own switch, asks for: `:off`
  is no export, and `:unknown` is a value that is neither true nor false, which
  leaves export on.
  """
  def switch(value) when value in [nil, ""], do: :on

  def switch(value) when is_binary(value) do
    case String.downcase(value) do
      "true" -> :off
      "false" -> :on
      _ -> :unknown
    end
  end

  # --- testing an endpoint ------------------------------------------------------------

  @doc """
  Posts an empty export to `signal`'s endpoint, or to `address` when the user typed
  one, and says how it answered: `connected` with its `latencyMs`, `rejected` with its
  `status` (a redirect too: it is not followed), `unreachable` or `timedOut`.
  """
  def test(settings, signal, address) do
    with {:ok, url, headers} <- test_request(settings, signal, address) do
      started = System.monotonic_time(:millisecond)
      options = [timeout: @test_ms, connect_timeout: @test_ms]
      task = Task.async(fn -> request(url, headers, @empty_exports[signal], options) end)

      # The two limits of the request add up; the test has one.
      answer = Task.yield(task, @test_ms) || Task.shutdown(task, :brutal_kill)
      tested(answer, System.monotonic_time(:millisecond) - started)
    end
  end

  @doc """
  Where a test of `signal` goes and the headers it carries: `{:ok, url, headers}` or
  `{:error, message}`. The export headers go to the signal's own saved endpoint alone,
  so another `address` learns none of them.
  """
  def test_request(settings, signal, address) do
    own = endpoint_for(settings, signal)

    with {^signal, _key, label} <- List.keyfind(@signals, signal, 0),
         {_label, {:ok, url}} when url != nil <- {label, endpoint(address || own)},
         {:ok, headers} <- if(url == own, do: headers(settings), else: {:ok, %{}}) do
      {:ok, url, headers}
    else
      nil -> {:error, "The signals to test are traces, metrics and logs."}
      {label, _none} -> {:error, "#{label}: give an http:// or https:// address to test."}
      :error -> {:error, "The export headers do not read as name=value pairs."}
    end
  end

  # Neither the address nor what the collector wrote is in the answer.
  defp tested({:ok, {:ok, {{_, status, _}, _, _}}}, latency) when status in 200..299,
    do: {:ok, %{"result" => "connected", "latencyMs" => latency}}

  defp tested({:ok, {:ok, {{_, status, _}, _, _}}}, _latency),
    do: {:ok, %{"result" => "rejected", "status" => status}}

  defp tested(nil, _latency), do: {:ok, %{"result" => "timedOut"}}
  defp tested({:ok, {:error, :timeout}}, _latency), do: {:ok, %{"result" => "timedOut"}}

  defp tested({:ok, {:error, {:failed_connect, tried}}}, _latency) do
    timed_out? = Enum.any?(tried, &(is_tuple(&1) and elem(&1, tuple_size(&1) - 1) == :timeout))
    {:ok, %{"result" => if(timed_out?, do: "timedOut", else: "unreachable")}}
  end

  defp tested({:ok, {:error, _reason}}, _latency), do: {:ok, %{"result" => "unreachable"}}

  # --- export -----------------------------------------------------------------------

  @doc """
  Posts `payload` as OTLP JSON to `url` with `headers`. `:ok` when the collector
  took it (any 2xx), `{:error, message}` naming the redacted address otherwise.
  """
  def post(url, headers, payload) do
    case request(url, headers, payload, timeout: 10_000) do
      {:ok, {{_, status, _}, _, _}} when status in 200..299 ->
        :ok

      {:ok, {{_, status, _}, _, _}} ->
        {:error, "The collector at #{redacted(url)} answered #{status}."}

      {:error, reason} ->
        {:error, "The collector at #{redacted(url)} could not be reached: #{inspect(reason)}."}
    end
  end

  # A redirect is an answer, not followed: the payload and the headers are for the
  # address the user gave and no other.
  defp request(url, headers, payload, options) do
    request_headers =
      for {key, value} <- headers,
          do: {String.to_charlist(key), String.to_charlist(value)}

    request =
      {String.to_charlist(url), request_headers, ~c"application/json", JSON.encode!(payload)}

    :httpc.request(:post, request, [autoredirect: false] ++ options, body_format: :binary)
  end

  # --- the resource monitor -----------------------------------------------------------

  @doc """
  A resource snapshot's processes grouped by what they are for, each group with
  its totals, in monitor order. A process belongs to the first of its ancestors
  (itself first) that is a provider or terminal root, and to the server when
  none is; a parent outside the snapshot ends the walk, as does a cycle.
  """
  def groups(%{"processes" => processes}) when is_list(processes) do
    by_pid = Map.new(processes, &{pid(&1), &1})

    for {id, title} <- @groups do
      members = Enum.filter(processes, &(group_of(&1, by_pid) == id))

      %{
        "id" => id,
        "title" => title,
        "processes" => members,
        "count" => length(members),
        "cpuPercent" => members |> Enum.map(&number(&1["cpuPercent"])) |> Enum.sum(),
        "residentBytes" => members |> Enum.map(&number(&1["residentBytes"])) |> Enum.sum()
      }
    end
  end

  def groups(_snapshot), do: for({id, title} <- @groups, do: empty_group(id, title))

  defp empty_group(id, title),
    do: %{
      "id" => id,
      "title" => title,
      "processes" => [],
      "count" => 0,
      "cpuPercent" => 0,
      "residentBytes" => 0
    }

  defp group_of(process, by_pid), do: walk(process, by_pid, MapSet.new())

  defp walk(nil, _by_pid, _seen), do: "server"

  defp walk(process, by_pid, seen) do
    cond do
      MapSet.member?(seen, pid(process)) -> "server"
      process["category"] == "provider-root" -> "provider"
      process["category"] == "terminal-root" -> "terminal"
      true -> walk(by_pid[process["ppid"]], by_pid, MapSet.put(seen, pid(process)))
    end
  end

  defp pid(%{"identity" => %{"pid" => pid}}), do: pid
  defp pid(_process), do: nil

  defp number(value) when is_number(value), do: value
  defp number(_value), do: 0
end
