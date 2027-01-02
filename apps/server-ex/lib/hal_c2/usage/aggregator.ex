defmodule HalC2.Usage.Aggregator do
  @moduledoc """
  Folds transcript records (`HalC2.Usage.Transcripts`) into the contract's
  `(day, hourStart?, provider, model)` usage buckets, priced with
  `HalC2.Usage.Pricing`. Build one with `new/1`, `add/3` every record, then `finish/1`.

  De-duplication spans the whole scan, not one file: Claude Code copies a message's
  records forward when a session is resumed or forked, so one dedupe key shows up in
  several transcripts. A copy can hold less than the request used in the end, so the
  copies are merged (`merge/2`) and a request is priced once all of them are read, in
  `finish/1`. Until then one small tuple is held for each key. Days are wall-clock days in
  the requested IANA zone (UTC when the zone is unknown).

  A record's model is its id, or `{id, rate_id}` when the price table may list its rates
  under another name. The id is what the filter, the mapping, a custom price and the bucket
  go by, and what prices it when the table does not list `rate_id`.

  A bucket's `"costParts"` split its `"costUsd"` by the speed each request ran at and by
  token type, and name what is known only as a total (`"unsplitUsd"`). Only parts that cost
  something are there.
  """

  alias HalC2.Usage.{Models, Pricing, Transcripts}

  @hour_ms 60 * 60 * 1000
  # As `HalC2.Usage.Pricing.price/8` orders a cost's parts.
  @cost_parts ~w(uncachedInputUsd cachedInputUsd cacheCreationUsd outputUsd)
  # Every zone's offset and transitions fall on quarter hours, so days are cached per
  # quarter hour rather than resolved per record.
  @slot_ms 15 * 60 * 1000

  @doc """
  `opts`: `:time_zone`, `:since_day`, `:until_day` (ISO dates), `:rates` and
  `:overrides` (`HalC2.Usage.Pricing` tables), `:asked_tiers` (the tier HAL-C2 asked
  for, by Codex turn id, for records whose rollout recorded none), `:filter` and
  `:aliases` (`HalC2.Usage.Models`), and for hourly buckets `:window` as
  `{since_ms, until_ms}`.
  """
  def new(opts) do
    zone = opts[:time_zone]

    zone =
      case DateTime.shift_zone(DateTime.utc_now(), zone, Tz.TimeZoneDatabase) do
        {:ok, _} -> zone
        _ -> "Etc/UTC"
      end

    %{
      zone: zone,
      since: opts[:since_day],
      until: opts[:until_day],
      window: opts[:window],
      rates: opts[:rates],
      overrides: opts[:overrides] || %{},
      asked_tiers: opts[:asked_tiers] || %{},
      filter: opts[:filter],
      aliases: opts[:aliases] || %{},
      days: %{},
      # `{bucket key, record, count}` by dedupe key, or nil for one outside the window.
      seen: %{},
      buckets: %{}
    }
  end

  @doc """
  One record of two copies of a request: the most of each kind of token and the higher
  reported cost, with `held`'s time, model, session and speed.
  """
  def merge(held, copy) do
    {ts, model, session, totals, reported, key, speed, one_hour} = held
    {_, _, _, copied, copied_cost, _, _, copied_hour} = copy

    totals =
      Enum.zip_with(Tuple.to_list(totals), Tuple.to_list(copied), &max/2) |> List.to_tuple()

    reported =
      if reported && copied_cost, do: max(reported, copied_cost), else: reported || copied_cost

    {ts, model, session, totals, reported, key, speed, max(one_hour, copied_hour)}
  end

  @doc """
  Folds one record in; `{contributed?, acc}`, true for the first copy of a request in the
  window whose model is counted. `count` is how many responses it stands for: 1 for a
  transcript's, more for a plugin's already summed hour.
  """
  def add(acc, provider, record, count \\ 1) do
    if Models.keep?(acc.filter, provider, id(elem(record, 1))),
      do: fold(acc, provider, mapped(acc, record), count),
      else: {false, acc}
  end

  defp fold(acc, provider, record, count) do
    {ts, model, _session, _totals, _reported, key, speed, _one_hour} = record

    # A Codex turn whose rollout recorded no tier runs at the one HAL-C2 asked for.
    record =
      case speed do
        {:asked, turn} -> put_elem(record, 6, acc.asked_tiers[turn])
        _ -> record
      end

    case acc.seen do
      %{^key => nil} ->
        {false, acc}

      %{^key => {bucket, held, held_count}} ->
        {false, put_in(acc.seen[key], {bucket, merge(held, record), held_count})}

      _ ->
        {place, acc} = place(acc, ts)
        bucket = with {day, hour} <- place, do: {day, hour, provider, id(model)}

        cond do
          key != nil ->
            {bucket != nil, put_in(acc.seen[key], bucket && {bucket, record, count})}

          bucket == nil ->
            {false, acc}

          true ->
            {true, put(acc, {bucket, record, count})}
        end
    end
  end

  defp id({id, _rate_id}), do: id
  defp id(id), do: id

  # A mapped model's usage counts as the other model's, at that model's price.
  defp mapped(%{aliases: aliases}, record) when aliases == %{}, do: record

  defp mapped(acc, record) do
    case acc.aliases[record |> elem(1) |> id() |> String.trim()] do
      nil -> record
      model -> record |> put_elem(1, model) |> put_elem(4, nil)
    end
  end

  # The `{day, hour | nil}` a record made at `ts` belongs to, nil outside the window.
  defp place(%{window: {since, until}} = acc, ts) when ts < since or ts >= until, do: {nil, acc}

  # An hour sits on the day it starts in, even when a record in it is past midnight; one
  # hour is one bucket.
  defp place(%{window: {since, _}} = acc, ts) do
    hour = since + div(ts - since, @hour_ms) * @hour_ms
    {day, acc} = day(acc, hour)
    {{day, iso(hour)}, acc}
  end

  defp place(acc, ts) do
    case day(acc, ts) do
      {day, acc} when day == nil or day < acc.since or day > acc.until -> {nil, acc}
      {day, acc} -> {{day, nil}, acc}
    end
  end

  @doc "What `provider`'s `record`, as `add/4` takes it, costs at the aggregator's rates."
  def cost(acc, provider, record, count),
    do: acc |> price(provider, mapped(acc, record), count) |> elem(0)

  defp price(acc, provider, record, count) do
    {_ts, model, _session, totals, reported, _key, speed, one_hour} = record

    model =
      case model do
        {id, _rate_id} when is_map_key(acc.overrides, id) -> id
        {id, rate_id} -> if Pricing.lookup(acc.rates, rate_id), do: rate_id, else: id
        id -> id
      end

    # Grok reports a turn's usage as one sum, without how many requests it took.
    requests = if provider != "grok", do: count
    Pricing.price(acc.rates, acc.overrides, model, totals, reported, speed, one_hour, requests)
  end

  defp put(acc, {{_day, _hour, provider, _model} = bucket_key, record, count}) do
    {cost, source, savings, parts} = price(acc, provider, record, count)
    session = elem(record, 2)
    totals = elem(record, 3)
    unpriced? = source == "unpriced"

    bucket =
      Map.get(acc.buckets, bucket_key, %{
        totals: {0, 0, 0, 0, 0},
        cost: 0,
        parts: %{},
        unsplit: 0,
        savings: 0,
        records: 0,
        unpriced: 0,
        unpriced_tokens: 0,
        reported: 0,
        sessions: MapSet.new()
      })

    bucket = %{
      bucket
      | totals: add_totals(bucket.totals, totals),
        cost: bucket.cost + cost,
        parts: add_parts(bucket.parts, elem(record, 6), parts),
        unsplit: bucket.unsplit + if(parts, do: 0, else: cost),
        savings: bucket.savings + savings,
        records: bucket.records + count,
        unpriced: bucket.unpriced + if(unpriced?, do: count, else: 0),
        unpriced_tokens:
          bucket.unpriced_tokens + if(unpriced?, do: Transcripts.total(totals), else: 0),
        reported: bucket.reported + if(source == "providerReported", do: count, else: 0),
        sessions:
          if(session == "", do: bucket.sessions, else: MapSet.put(bucket.sessions, session))
    }

    %{acc | buckets: Map.put(acc.buckets, bucket_key, bucket)}
  end

  defp add_totals({a1, a2, a3, a4, a5}, {b1, b2, b3, b4, b5}),
    do: {a1 + b1, a2 + b2, a3 + b3, a4 + b4, a5 + b5}

  defp add_parts(by_speed, _speed, nil), do: by_speed

  defp add_parts(by_speed, speed, parts) do
    speed = if speed in ["fast", "ultrafast"], do: speed, else: "standard"

    Map.update(by_speed, speed, parts, fn {a1, a2, a3, a4} ->
      {b1, b2, b3, b4} = parts
      {a1 + b1, a2 + b2, a3 + b3, a4 + b4}
    end)
  end

  # The contract's `UsageCostParts`, without what cost nothing.
  defp cost_parts(by_speed, unsplit) do
    speeds =
      for {speed, parts} <- by_speed,
          costs =
            for(
              {name, usd} <- Enum.zip(@cost_parts, Tuple.to_list(parts)),
              usd != 0,
              into: %{},
              do: {name, usd}
            ),
          costs != %{},
          into: %{},
          do: {speed, costs}

    if unsplit == 0, do: speeds, else: Map.put(speeds, "unsplitUsd", unsplit)
  end

  defp day(acc, ts) do
    slot = Integer.floor_div(ts, @slot_ms)

    case acc.days do
      %{^slot => day} ->
        {day, acc}

      days ->
        with {:ok, at} <- DateTime.from_unix(ts, :millisecond),
             {:ok, at} <- DateTime.shift_zone(at, acc.zone, Tz.TimeZoneDatabase) do
          day = at |> DateTime.to_date() |> Date.to_iso8601()
          {day, %{acc | days: Map.put(days, slot, day)}}
        else
          _ -> {nil, acc}
        end
    end
  end

  @doc "The contract's buckets, ordered by day, hour, provider, and model."
  def finish(acc) do
    acc =
      for {_key, held} when held != nil <- acc.seen, reduce: acc do
        acc -> put(acc, held)
      end

    acc.buckets
    |> Enum.sort_by(fn {{day, hour, provider, model}, _} ->
      {day, hour || "", provider, model}
    end)
    |> Enum.map(fn {{day, hour, provider, model}, b} ->
      {uncached, cached, creation, output, reasoning} = b.totals

      bucket = %{
        "day" => day,
        "provider" => provider,
        "model" => model,
        "totals" => %{
          "uncachedInputTokens" => uncached,
          "cachedInputTokens" => cached,
          "cacheCreationTokens" => creation,
          "outputTokens" => output,
          "reasoningTokens" => reasoning
        },
        "costUsd" => b.cost,
        "cacheSavingsUsd" => b.savings,
        # The weakest provenance in a bucket wins, so the page never overstates it.
        "costSource" =>
          cond do
            b.unpriced == b.records -> "unpriced"
            b.reported == b.records -> "providerReported"
            true -> "modelPriced"
          end,
        "records" => b.records,
        "unpricedRecords" => b.unpriced,
        "unpricedTokens" => b.unpriced_tokens,
        "sessions" => MapSet.size(b.sessions)
      }

      bucket =
        case cost_parts(b.parts, b.unsplit) do
          parts when parts == %{} -> bucket
          parts -> Map.put(bucket, "costParts", parts)
        end

      if hour, do: Map.put(bucket, "hourStart", hour), else: bucket
    end)
  end

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
