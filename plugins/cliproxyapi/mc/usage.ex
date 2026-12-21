defmodule HalC2Plugins.CliProxyApi.Usage do
  @moduledoc """
  What the proxy's accounts used, summed per UTC hour × account × model from the
  records its usage queue hands out (`GET /v8/management/observability/usage/queue`),
  as plain functions over a map `%{{hour, account, model} => totals}`, `hour` as
  `"2026-12-17T10"`. The plugin's page reads it per day (`rows/4`); HAL-C2's usage
  page reads it per hour (`records/2`), so its 24-hour view and the user's time zone
  have hours to work with, and per account, so it can say what each one used.

  It stays bounded: only the last `@days` days are kept, so it holds at most hours ×
  accounts × models rows however many requests there were. A record names its account
  by `auth_id`, or failing that `source` (an API key's group), and its model by
  `alias` or else `model`.
  """

  @days 30
  @fields ~w(requests failed inputTokens outputTokens cachedTokens reasoningTokens totalTokens latencyMs latencySamples estimatedCostUsd costedRequests)

  @doc "Days of usage kept, today included."
  def days, do: @days

  @doc "No usage yet."
  def new, do: %{}

  @doc """
  `usage` with `records` added and anything older than `@days` days before `today`
  (a `Date`) dropped. A record that is not a map, or has no timestamp it can read, is
  left out.
  """
  def add(usage, records, today) when is_list(records) do
    records
    |> Enum.reduce(usage, fn record, usage ->
      case key(record) do
        nil -> usage
        key -> Map.update(usage, key, totals(record), &sum(&1, totals(record)))
      end
    end)
    |> prune(today)
  end

  def add(usage, _records, today), do: prune(usage, today)

  @doc "`usage` without the days older than `@days` days before `today`."
  def prune(usage, today) do
    oldest = today |> Date.add(1 - @days) |> Date.to_iso8601()
    Map.filter(usage, fn {{hour, _, _}, _} -> hour >= oldest end)
  end

  @doc """
  The rows of the last `days` days, newest day first and each day's busiest first:
  `%{"day", "account", "model", "requests", "failed", "inputTokens", ...}`, with
  `account` the label `labels` gives the account id (its email, say), else the id.
  """
  def rows(usage, today, days, labels \\ %{}) do
    oldest = today |> Date.add(1 - days) |> Date.to_iso8601()

    usage
    |> Enum.filter(fn {{hour, _, _}, _} -> hour >= oldest end)
    |> Enum.group_by(
      fn {{hour, account, model}, _} -> {day(hour), account, model} end,
      &elem(&1, 1)
    )
    |> Enum.map(fn {key, totals} -> {key, Enum.reduce(totals, &sum/2)} end)
    |> Enum.sort_by(fn {{day, account, model}, totals} ->
      {day, -totals["totalTokens"], -totals["requests"], account, model}
    end)
    |> Enum.sort_by(fn {{day, _, _}, _} -> day end, :desc)
    |> Enum.map(fn {{day, account, model}, totals} ->
      samples = totals["latencySamples"]

      totals
      |> Map.merge(%{
        "day" => day,
        "account" => Map.get(labels, account, account),
        "model" => model,
        "tokens" => totals["totalTokens"],
        "avgLatencyMs" => if(samples == 0, do: 0.0, else: totals["latencyMs"] / samples),
        "estimatedCostUsd" => Float.round(totals["estimatedCostUsd"] * 1.0, 6)
      })
      |> Map.drop(["latencyMs", "latencySamples", "costedRequests"])
    end)
  end

  @doc """
  The hours as `HalC2.Plugins.UsageSource` records: one per hour, account and model,
  `at` the hour's start and `account` the label `labels` gives the account id, else
  the id, so HAL-C2's usage page can say what each account used. The proxy counts
  cached tokens within its input, so `inputTokens` is what was left uncached. A cost
  goes along only when every request of the row reported one, so a partial sum is
  never taken as the whole.
  """
  def records(usage, labels \\ %{}) do
    for {{hour, account, model}, t} <- Enum.sort(usage) do
      %{
        "at" => hour <> ":00:00Z",
        "account" => Map.get(labels, account, account),
        "model" => model,
        "requests" => t["requests"],
        "inputTokens" => max(t["inputTokens"] - t["cachedTokens"], 0),
        "cachedInputTokens" => t["cachedTokens"],
        "outputTokens" => t["outputTokens"],
        "reasoningTokens" => t["reasoningTokens"],
        "costUsd" => if(t["costedRequests"] == t["requests"], do: t["estimatedCostUsd"])
      }
    end
  end

  @doc """
  The names `rows/4` and `records/2` give the accounts, by account id: those `known`
  before, with each of the proxy's `accounts` (its credentials) named by its email,
  else its name. Accounts of one email (a Claude and a Codex sign-in, say) are told
  apart by their provider. Names of accounts neither listed nor in `usage` are
  dropped, so the map stays as small as the accounts there are; a removed account
  keeps its name while its usage is kept.
  """
  def labels(accounts, known, usage) do
    named =
      for %{"id" => id} = account <- accounts,
          is_binary(id),
          label = text(account["email"]) || text(account["name"]),
          label != nil,
          do: {id, label, text(account["provider"])}

    shared = Enum.frequencies_by(named, &elem(&1, 1))

    fresh =
      Map.new(named, fn
        {id, label, provider} when provider != nil ->
          if shared[label] > 1,
            do: {id, "#{label} (#{String.capitalize(provider)})"},
            else: {id, label}

        {id, label, nil} ->
          {id, label}
      end)

    live = for({{_, account, _}, _} <- usage, into: MapSet.new(Map.keys(fresh)), do: account)

    known
    |> Map.merge(fresh)
    |> Map.filter(fn {id, _} -> MapSet.member?(live, id) end)
  end

  @doc "`labels/3` as JSON read it back: anything that is not a name of an id is left out."
  def load_labels(%{} = labels),
    do: for({id, label} <- labels, is_binary(label) and label != "", into: %{}, do: {id, label})

  def load_labels(_other), do: %{}

  @doc "The map kept on disk: a list of rows, as JSON holds them."
  def dump(usage) do
    for {{hour, account, model}, totals} <- Enum.sort(usage),
        do: Map.merge(totals, %{"hour" => hour, "account" => account, "model" => model})
  end

  @doc """
  `dump/1` read back; anything that is not such a row is left out. A row kept per
  day, before usage was kept per hour, counts at that day's first hour.
  """
  def load(rows) when is_list(rows) do
    for %{"account" => account, "model" => model} = row <- rows,
        hour = row["hour"] || (is_binary(row["day"]) && row["day"] <> "T00"),
        is_binary(hour) and is_binary(account) and is_binary(model),
        into: %{},
        do: {{hour, account, model}, load_row(row)}
  end

  def load(_other), do: %{}

  defp load_row(row) do
    samples =
      cond do
        is_number(row["latencySamples"]) -> count(row["latencySamples"])
        is_number(row["latencyMs"]) -> count(row["requests"])
        true -> 0
      end

    Map.new(@fields, fn
      "latencySamples" -> {"latencySamples", samples}
      field -> {field, number(row[field])}
    end)
  end

  defp key(%{"timestamp" => at} = record) when is_binary(at) do
    with {:ok, time, _} <- DateTime.from_iso8601(at) do
      account = text(record["auth_id"]) || text(record["source"]) || "unknown"
      model = text(record["alias"]) || text(record["model"]) || "unknown"
      {time |> DateTime.to_iso8601() |> String.slice(0, 13), account, model}
    else
      _ -> nil
    end
  end

  defp key(_record), do: nil

  defp totals(record) do
    tokens = if is_map(record["tokens"]), do: record["tokens"], else: %{}
    input = count(tokens["input_tokens"] || tokens["inputTokens"])
    output = count(tokens["output_tokens"] || tokens["outputTokens"])
    latency = number_or_nil(record["latency_ms"] || record["latencyMs"])
    cost = cost_usd(record)

    %{
      "requests" => 1,
      "failed" => if(failed?(record), do: 1, else: 0),
      "inputTokens" => input,
      "outputTokens" => output,
      "cachedTokens" => count(tokens["cached_tokens"] || tokens["cachedTokens"]),
      "reasoningTokens" => count(tokens["reasoning_tokens"] || tokens["reasoningTokens"]),
      # A record without a total counts what went in and came out.
      "totalTokens" =>
        case count(tokens["total_tokens"] || tokens["totalTokens"]) do
          0 -> input + output
          total -> total
        end,
      "latencyMs" => latency || 0,
      "latencySamples" => if(latency != nil, do: 1, else: 0),
      "estimatedCostUsd" => cost || 0,
      "costedRequests" => if(cost != nil, do: 1, else: 0)
    }
  end

  defp failed?(record) do
    failure = if is_map(record["fail"]), do: record["fail"], else: %{}

    status =
      number_or_nil(
        record["status_code"] || record["statusCode"] ||
          failure["status_code"] || failure["statusCode"]
      )

    record["failed"] == true or
      (is_number(status) and status >= 400) or
      text(failure["code"] || record["error_code"] || record["errorCode"]) != nil or
      text(failure["message"] || failure["error"] || record["error"]) != nil
  end

  defp cost_usd(record) do
    number_or_nil(record["estimated_cost_usd"] || record["estimatedCostUsd"]) ||
      cost_from_details(record["cost_details"] || record["costDetails"])
  end

  defp cost_from_details(%{} = details) do
    number_or_nil(details["cost"]) ||
      ticks_to_usd(details["cost_in_usd_ticks"] || details["costInUsdTicks"]) ||
      number_or_nil(details["upstream_inference_cost"] || details["upstreamInferenceCost"]) ||
      sum_upstream_costs(
        number_or_nil(
          details["upstream_inference_prompt_cost"] || details["upstreamInferencePromptCost"]
        ),
        number_or_nil(
          details["upstream_inference_completions_cost"] ||
            details["upstreamInferenceCompletionsCost"]
        )
      )
  end

  defp cost_from_details(_details), do: nil

  defp ticks_to_usd(value) when is_number(value) and value >= 0,
    do: Float.round(value / 10_000_000_000, 6)

  defp ticks_to_usd(_value), do: nil

  defp sum_upstream_costs(nil, nil), do: nil

  defp sum_upstream_costs(prompt, completions),
    do: Float.round((prompt || 0) + (completions || 0) * 1.0, 6)

  defp sum(a, b), do: Map.new(@fields, &{&1, a[&1] + b[&1]})

  defp day(hour), do: String.slice(hour, 0, 10)

  defp count(n), do: trunc(number(n))

  defp number(n) when is_number(n) and n >= 0, do: n
  defp number(_n), do: 0

  defp number_or_nil(n) when is_number(n) and n >= 0, do: n
  defp number_or_nil(_n), do: nil

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_value), do: nil
end
