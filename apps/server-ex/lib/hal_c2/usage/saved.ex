defmodule HalC2.Usage.Saved do
  @moduledoc """
  The totals of finished usage scans, kept so that a request which asks for
  `"provisional"` totals is answered at once, before a scan and across restarts. Working
  them out again from the parsed transcripts takes seconds on a long history, so what is
  kept is the answer, in `<cache>/usage-summaries.json`.

  `HalC2.Usage` puts every finished scan here (`put/3`), whatever its sources read, and
  callers read it in their own process (`answer/2`), so no scan holds them up. There is
  one entry for each time zone, model filter, model mapping, price override and
  resolution. A daily entry holds every day that scans have covered without a gap, so a
  shorter period is answered from a longer one; an hourly entry holds the last scan.
  """

  alias HalC2.Usage.Models

  @version 1
  @entries 8
  @hour_ms 60 * 60 * 1000
  # No scan reads further back (`HalC2.Usage`).
  @days 90

  @doc "Keeps the `summary` a scan of `window` under `settings` gave."
  def put(window, settings, summary) do
    key = key(window, settings)
    {held, others} = Enum.split_with(entries(), &(&1["key"] == key))
    entry = entry(window, summary) |> join(List.first(held)) |> Map.put("key", key)
    write(Enum.take([entry | others], @entries))
  end

  @doc """
  The saved totals for `window` under `settings`, every source marked `"refreshing"`, or
  nil when no saved scan reaches back to its start.
  """
  def answer(window, settings) do
    key = key(window, settings)

    with %{} = entry <- Enum.find(entries(), &(&1["key"] == key)),
         {since, until} = range(window),
         true <- entry["since"] <= since and entry["until"] >= since,
         buckets = window |> buckets(entry["buckets"]) |> Enum.map(&with_cost_parts/1),
         [_ | _] = sources <- sources(entry, span(since, until), buckets) do
      entry["summary"]
      |> Map.merge(%{
        "sinceDay" => window.since,
        "untilDay" => window.until,
        "buckets" => buckets,
        "sources" => sources
      })
    else
      _ -> nil
    end
  rescue
    # A file edited into another shape.
    _ -> nil
  end

  @doc false
  def path, do: Path.join(HalC2.Paths.cache_dir(), "usage-summaries.json")

  # Totals made under other settings are of other models or prices.
  defp key(window, settings) do
    {window.zone, window.filter, window.hours != nil, Models.aliases(settings),
     HalC2.Usage.Pricing.overrides(settings)}
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.url_encode64(padding: false)
  end

  # The window's bounds: ISO days, the last one included, or milliseconds.
  defp range(%{hours: nil} = window), do: {window.since, window.until}
  defp range(%{hours: {since, until}}), do: {since, until}

  # How long a window is, in days or milliseconds.
  defp span(since, until) when is_integer(since), do: until - since
  defp span(since, until), do: Date.diff(Date.from_iso8601!(until), Date.from_iso8601!(since))

  defp entry(window, summary) do
    {since, until} = range(window)
    {taken, summary} = Map.split(summary, ["buckets", "sources"])

    %{
      "since" => since,
      "until" => until,
      "buckets" => taken["buckets"],
      # What a source reports of its sessions and accounts is of the whole window.
      "sources" => [%{"span" => span(since, until), "sources" => taken["sources"]}],
      "summary" => summary
    }
  end

  # The new scan's days replace the held ones; days only an earlier scan covered stay
  # while the two overlap.
  defp join(%{"since" => since, "until" => until} = new, %{"since" => from, "until" => to} = held)
       when is_binary(since) and since <= to and until >= from do
    last = max(until, to)
    oldest = last |> Date.from_iso8601!() |> Date.add(-@days) |> Date.to_iso8601()
    first = min(since, max(from, oldest))

    kept =
      Enum.filter(held["buckets"], fn %{"day" => day} ->
        day >= first and (day < since or day > until)
      end)

    [%{"span" => span} = sources] = new["sources"]
    older = Enum.reject(held["sources"], &(&1["span"] == span))

    %{
      new
      | "since" => first,
        "until" => last,
        "buckets" => Enum.sort_by(kept ++ new["buckets"], & &1["day"]),
        "sources" => Enum.take([sources | older], @entries)
    }
  rescue
    _ -> new
  end

  defp join(new, _held), do: new

  defp buckets(%{hours: nil} = window, buckets),
    do: Enum.filter(buckets, &(&1["day"] >= window.since and &1["day"] <= window.until))

  # The window has moved on since, and its hours start at its own start: each saved hour
  # becomes the one it began in, and those begun before the window are left out.
  defp buckets(%{hours: {since, _until}, zone: zone}, buckets) do
    for bucket <- buckets,
        {:ok, start, _} = DateTime.from_iso8601(bucket["hourStart"]),
        start = DateTime.to_unix(start, :millisecond),
        start >= since do
      hour =
        DateTime.from_unix!(since + div(start - since, @hour_ms) * @hour_ms, :millisecond)

      day =
        case DateTime.shift_zone(hour, zone, Tz.TimeZoneDatabase) do
          {:ok, local} -> local
          _ -> hour
        end

      %{
        bucket
        | "hourStart" => DateTime.to_iso8601(hour),
          "day" => day |> DateTime.to_date() |> Date.to_iso8601()
      }
    end
  end

  # Totals an older MC saved have no parts, and are of too little detail to work them out.
  defp with_cost_parts(%{"costUsd" => cost} = bucket) when cost != 0,
    do: Map.put_new(bucket, "costParts", %{"unsplitUsd" => cost})

  defp with_cost_parts(bucket), do: bucket

  # The sources as the last scan of a window this long found them, else those of the next
  # longer one, whose sessions are at most those the buckets here can hold.
  defp sources(entry, span, buckets) do
    exact = Enum.find(entry["sources"], &(&1["span"] == span))
    {longer, shorter} = Enum.split_with(entry["sources"], &(&1["span"] > span))

    found =
      exact || Enum.min_by(longer, & &1["span"], fn -> Enum.max_by(shorter, & &1["span"]) end)

    sessions = Enum.group_by(buckets, & &1["provider"], & &1["sessions"])

    sources =
      for source <- found["sources"] do
        most = Enum.sum(sessions[source["fingerprint"]["provider"]] || [])
        source = Map.update!(source, "distinctSessions", &min(&1, most))
        source = if exact, do: source, else: Map.delete(source, "accounts")

        # A folder that was not there has nothing to read again.
        if source["status"] == "missing",
          do: source,
          else: Map.put(source, "refreshing", true)
      end

    if Enum.any?(sources, & &1["refreshing"]), do: sources, else: []
  end

  # `path/0` is this MC's own cache file.
  # sobelow_skip ["Traversal.FileModule"]
  defp entries do
    with {:ok, text} <- File.read(path()),
         {:ok, %{"version" => @version, "entries" => entries}} when is_list(entries) <-
           JSON.decode(text) do
      Enum.filter(entries, &is_map/1)
    else
      _ -> []
    end
  end

  # A cache: totals that could not be saved are worked out again when next asked for.
  # sobelow_skip ["Traversal.FileModule"]
  defp write(entries) do
    path = path()
    tmp = path <> ".tmp"

    json =
      HalC2.TextJSON.encode_to_iodata!(
        %{"version" => @version, "entries" => entries},
        "saved usage totals"
      )

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, json),
         do: File.rename(tmp, path)

    :ok
  end
end
