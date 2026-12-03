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

  # --- export -----------------------------------------------------------------------

  @doc """
  Posts `payload` as OTLP JSON to `url` with `headers`. `:ok` when the collector
  took it (any 2xx), `{:error, message}` naming the redacted address otherwise.
  """
  def post(url, headers, payload) do
    request_headers =
      for {key, value} <- headers,
          do: {String.to_charlist(key), String.to_charlist(value)}

    request =
      {String.to_charlist(url), request_headers, ~c"application/json", JSON.encode!(payload)}

    case :httpc.request(:post, request, [timeout: 10_000], body_format: :binary) do
      {:ok, {{_, status, _}, _, _}} when status in 200..299 ->
        :ok

      {:ok, {{_, status, _}, _, _}} ->
        {:error, "The collector at #{redacted(url)} answered #{status}."}

      {:error, reason} ->
        {:error, "The collector at #{redacted(url)} could not be reached: #{inspect(reason)}."}
    end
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
