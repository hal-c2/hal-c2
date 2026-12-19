defmodule HalC2Plugins.CliProxyApi.Requests do
  @moduledoc """
  The recent-request view of CLIProxyAPI's usage queue. Records are reduced to an
  allowlist before they leave the MC: upstream keys, response headers and failure
  bodies never enter the ring buffer or a published topic.
  """

  @limit 100

  def limit, do: @limit

  def add(items, records, limit \\ @limit)

  def add(items, records, limit) when is_list(items) and is_list(records) do
    fresh = for %{} = record <- records, do: sanitize(record)
    Enum.take(items ++ fresh, -limit)
  end

  def add(items, _records, limit), do: Enum.take(items, -limit)

  def sanitize(record) do
    tokens = if is_map(record["tokens"]), do: record["tokens"], else: %{}
    input = count(field(tokens, "input_tokens", "inputTokens"))
    output = count(field(tokens, "output_tokens", "outputTokens"))
    failure = if is_map(record["fail"]), do: record["fail"], else: %{}

    status =
      number(
        field(record, "status_code", "statusCode") || field(failure, "status_code", "statusCode")
      )

    %{
      "id" => text(field(record, "request_id", "requestId") || record["id"]),
      "timestamp" => text(record["timestamp"]),
      "account" => text(record["auth_id"] || record["account"] || record["source"]),
      "provider" => text(record["provider"] || record["type"]),
      "model" => text(record["alias"] || record["model"]),
      "failed" => failed?(record, failure, status),
      "statusCode" => status,
      "latencyMs" => number(field(record, "latency_ms", "latencyMs")),
      "ttftMs" => number(field(record, "ttft_ms", "ttftMs")),
      "reasoningEffort" => text(field(record, "reasoning_effort", "reasoningEffort")),
      "serviceTier" =>
        text(
          field(record, "effective_service_tier", "effectiveServiceTier") ||
            field(record, "service_tier", "serviceTier")
        ),
      "inputTokens" => input,
      "outputTokens" => output,
      "reasoningTokens" => count(field(tokens, "reasoning_tokens", "reasoningTokens")),
      "cachedTokens" => count(field(tokens, "cached_tokens", "cachedTokens")),
      "tokens" => total_tokens(tokens, input, output),
      "estimatedCostUsd" => cost_usd(record),
      "error" => error_summary(record, failure),
      "errorCode" => text(failure["code"] || field(record, "error_code", "errorCode"))
    }
    |> Enum.reject(fn {_key, value} -> value == nil end)
    |> Map.new()
  end

  def summary(items, in_flight \\ 0) do
    requests = length(items)
    failed = Enum.count(items, & &1["failed"])
    latencies = for item <- items, value = item["latencyMs"], is_number(value), do: value
    ttfts = for item <- items, value = item["ttftMs"], is_number(value), do: value

    %{
      "requests" => requests,
      "failed" => failed,
      "successRate" =>
        if(requests == 0, do: nil, else: round_float((requests - failed) * 100 / requests)),
      "tokens" => sum(items, "tokens"),
      "inputTokens" => sum(items, "inputTokens"),
      "outputTokens" => sum(items, "outputTokens"),
      "reasoningTokens" => sum(items, "reasoningTokens"),
      "cachedTokens" => sum(items, "cachedTokens"),
      "avgLatencyMs" => average(latencies),
      "p95LatencyMs" => percentile(latencies, 0.95),
      "avgTtftMs" => average(ttfts),
      "estimatedCostUsd" => round_float(sum(items, "estimatedCostUsd")),
      "inFlight" => count(in_flight)
    }
  end

  # CLIProxyAPI v8 emits `fail: {"status_code": 200, "body": ""}` on normal
  # successful responses, so a non-empty `fail` map alone is not a failure.
  defp failed?(record, failure, status) do
    record["failed"] == true or
      (is_number(status) and status >= 400) or
      text(failure["code"] || field(record, "error_code", "errorCode")) != nil or
      text(failure["message"] || failure["error"] || record["error"]) != nil
  end

  defp cost_usd(record) do
    number(field(record, "estimated_cost_usd", "estimatedCostUsd")) ||
      cost_from_details(field(record, "cost_details", "costDetails"))
  end

  defp cost_from_details(%{} = details) do
    number(details["cost"]) ||
      ticks_to_usd(field(details, "cost_in_usd_ticks", "costInUsdTicks")) ||
      number(field(details, "upstream_inference_cost", "upstreamInferenceCost")) ||
      sum_upstream_costs(
        number(field(details, "upstream_inference_prompt_cost", "upstreamInferencePromptCost")),
        number(
          field(
            details,
            "upstream_inference_completions_cost",
            "upstreamInferenceCompletionsCost"
          )
        )
      )
  end

  defp cost_from_details(_details), do: nil

  defp ticks_to_usd(value) when is_number(value) and value >= 0,
    do: round_float(value / 10_000_000_000)

  defp ticks_to_usd(_value), do: nil

  defp sum_upstream_costs(nil, nil), do: nil

  defp sum_upstream_costs(prompt, completions),
    do: round_float((prompt || 0) + (completions || 0))

  defp error_summary(record, failure) do
    case failure["message"] || failure["error"] || record["error"] do
      message when is_binary(message) -> redact(message)
      _ -> nil
    end
  end

  defp total_tokens(tokens, input, output) do
    case number(field(tokens, "total_tokens", "totalTokens")) do
      value when is_number(value) and value > 0 -> value
      _ -> input + output
    end
  end

  # Error summaries can carry credentials even when the body itself is omitted.
  defp redact(message) do
    message
    |> String.replace(~r/\bBearer\s+[A-Za-z0-9._~+\/=-]+/i, "Bearer [redacted]")
    |> String.replace(~r/(?i)(x-(?:goog-)?api-key\s*[:=]\s*)([^\s,;]+)/, "\\1[redacted]")
    |> String.replace(~r/(?i)(api[_-]?key|access_token|token)=([^\s&]+)/, "\\1=[redacted]")
    |> String.replace(~r/(?i)([?&]key=)([^\s&]+)/, "\\1[redacted]")
    |> String.replace(~r/\bAIza[A-Za-z0-9_-]{10,}/, "[redacted]")
    |> String.replace(~r/\bsk-[A-Za-z0-9_-]+/, "[redacted]")
    |> String.slice(0, 300)
  end

  defp percentile([], _fraction), do: 0

  defp percentile(values, fraction) do
    sorted = Enum.sort(values)
    Enum.at(sorted, max(ceil(length(sorted) * fraction) - 1, 0))
  end

  defp average([]), do: 0.0
  defp average(values), do: round_float(Enum.sum(values) / length(values))

  defp sum(items, key), do: Enum.reduce(items, 0, &((number(&1[key]) || 0) + &2))

  defp round_float(value) when is_integer(value), do: value * 1.0
  defp round_float(value), do: Float.round(value, 6)

  defp field(map, snake, camel), do: map[snake] || map[camel]

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_value), do: nil

  defp count(value) when is_integer(value) and value >= 0, do: value
  defp count(value) when is_float(value) and value >= 0, do: trunc(value)
  defp count(_value), do: 0

  defp number(value) when is_number(value) and value >= 0, do: value
  defp number(_value), do: nil
end
