defmodule HalC2Plugins.WebPush.Payload do
  @moduledoc """
  What one push says, worked out from the alerts the MC decided are due (its alert
  event's `due`, `HalC2.Plugins.NotificationChannel`): the one alert a push carries
  for them, the message JSON a phone reads, and its quiet hours. Pure.

  This wording and fitting was the MC's; it is the phone payload's shape, so it
  travels with the channel that sends it. The core still decides *that* an alert
  is due and what the activity card holds.
  """

  @budget 3500
  @refresh_ahead :timer.hours(1)

  @bodies %{
    "completed" => "Agent finished",
    "failed" => "Agent failed",
    "approval" => "Approval needed",
    "input" => "Question for you"
  }

  @doc "The one alert a push carries for `due` (at least one): its own, or a grouped one."
  def alert([one]) do
    one
    |> base()
    |> Map.merge(%{"id" => one["id"], "kind" => one["kind"], "body" => @bodies[one["kind"]]})
  end

  def alert([first | _] = due) do
    count = length(due)
    kinds = MapSet.new(due, & &1["kind"])

    title =
      cond do
        MapSet.equal?(kinds, MapSet.new(["completed"])) -> "#{count} agents finished"
        MapSet.subset?(kinds, MapSet.new(["approval", "input"])) -> "#{count} agents need you"
        true -> "#{count} agent updates"
      end

    id =
      "grouped:" <>
        Base.url_encode64(:crypto.hash(:sha256, Enum.map_join(due, "\n", & &1["id"])),
          padding: false
        )

    first
    |> base()
    |> Map.merge(%{
      "id" => id,
      "kind" => "grouped",
      "title" => title,
      "body" => Enum.map_join(due, "\n", & &1["title"])
    })
  end

  defp base(due),
    do: %{
      "title" => due["title"],
      "link" => "hal-c2://threads/#{due["environmentId"]}/#{due["threadId"]}",
      "environmentId" => due["environmentId"],
      "threadId" => due["threadId"]
    }

  @doc "The card that clears the phone's: no rows, expiring `now`."
  def cleared(now),
    do: %{
      "active" => false,
      "rows" => [],
      "expiresAt" => now,
      "activeCount" => 0,
      "attentionCount" => 0
    }

  @doc "A card without its timestamps, for telling whether it changed."
  def unstamped(nil), do: nil
  def unstamped(activity), do: Map.delete(activity, "expiresAt")

  @doc """
  When `activity` must be sent again though nothing in it changed, or nil: a card
  for work still running would otherwise expire on the phone while the work goes on.
  """
  def refresh_at(%{"active" => true, "expiresAt" => expires_at}),
    do: expires_at - @refresh_ahead

  def refresh_at(_activity), do: nil

  @doc """
  The message JSON for `alert` and `activity` (either may be nil), sent at `now`,
  made to fit in #{@budget} bytes: a grouped alert's body loses titles from its end,
  said in a last line, then the card loses rows from its end (its counts still say
  how many threads there are). A message that is still over, which the core's
  clipped titles should rule out, goes as it is.
  """
  def message(alert, activity, now) do
    titles = if alert && alert["kind"] == "grouped", do: String.split(alert["body"], "\n")
    fit(alert, titles, 0, activity, now)
  end

  defp fit(alert, titles, dropped, activity, now) do
    json = encode(with_titles(alert, titles, dropped), activity, now)
    rows = activity && activity["rows"]

    cond do
      byte_size(json) < @budget ->
        json

      titles not in [nil, []] ->
        fit(alert, Enum.drop(titles, -1), dropped + 1, activity, now)

      is_list(rows) and length(rows) > 1 ->
        fit(alert, titles, dropped, %{activity | "rows" => Enum.drop(rows, -1)}, now)

      true ->
        json
    end
  end

  defp with_titles(alert, nil, _dropped), do: alert
  defp with_titles(alert, titles, 0), do: %{alert | "body" => Enum.join(titles, "\n")}

  defp with_titles(alert, titles, dropped),
    do: %{alert | "body" => Enum.join(titles ++ ["and #{dropped} more"], "\n")}

  defp encode(alert, activity, now) do
    %{"v" => 1, "sentAt" => now}
    |> put_present("alert", alert)
    |> put_present("activity", activity)
    |> JSON.encode!()
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  @doc "Whether `now` (ms) falls in `quiet` hours (nil: never)."
  def quiet?(nil, _now), do: false
  def quiet?(%{"start" => same, "end" => same}, _now), do: false

  def quiet?(%{"start" => start, "end" => stop} = quiet, now) do
    minute = local_minute(quiet, now)
    if start < stop, do: minute >= start and minute < stop, else: minute >= start or minute < stop
  end

  @doc "When the quiet hours `now` falls in end, in ms."
  def quiet_end(%{"end" => stop} = quiet, now) do
    minutes = Integer.mod(stop - local_minute(quiet, now), 1440)
    (div(now, 60_000) + minutes) * 60_000
  end

  defp local_minute(quiet, now),
    do: Integer.mod(div(now, 60_000) + (quiet["utcOffsetMinutes"] || 0), 1440)
end
