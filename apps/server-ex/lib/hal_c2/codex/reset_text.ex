defmodule HalC2.Codex.ResetText do
  @moduledoc """
  The reset Codex writes into a usage limit's error text, in its own local time: "Try
  again at 3:37 PM." for today, else "try again at Nov 11th, 2026 3:37 PM.". It is the
  only reset left when a proxy such as CLIProxyAPI strips the rate-limit snapshot
  (upstream #32188).
  """

  @reset ~r/[Tt]ry again at (?:([A-Z][a-z]{2}) (\d{1,2})(?:st|nd|rd|th), (\d{4}) )?(\d{1,2}):(\d{2}) ([AP]M)\./
  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  @doc """
  The reset `message` names, as an ISO 8601 UTC time, read in `zone` against
  `failed_at` (when Codex reported it), which dates today's form. Codex prints no
  seconds, so the reset is the minute after; a repeated hour takes its later instant.
  `nil` with no reset text, or one already passed.
  """
  def reset_at(message, %DateTime{} = failed_at, zone) when is_binary(message) do
    with [_ | parts] <- Regex.run(@reset, message),
         {:ok, date} <- date(parts, failed_at, zone),
         {:ok, time} <- time(parts),
         {:ok, local} <- local(date, time, zone),
         resets = local |> DateTime.shift_zone!("Etc/UTC") |> DateTime.add(60, :second),
         :gt <- DateTime.compare(resets, failed_at) do
      DateTime.to_iso8601(resets)
    else
      _ -> nil
    end
  end

  def reset_at(_message, _failed_at, _zone), do: nil

  @doc "The zone Codex prints reset times in: its `TZ`, else this machine's, else UTC."
  def zone(env \\ System.get_env()) do
    [String.replace_prefix(env["TZ"] || "", ":", ""), local_zone()]
    |> Enum.find("Etc/UTC", &valid_zone?/1)
  end

  defp local_zone do
    case File.read_link("/etc/localtime") do
      {:ok, path} -> path |> String.split("zoneinfo/") |> List.last()
      _ -> ""
    end
  end

  defp valid_zone?(""), do: false

  defp valid_zone?(zone),
    do: match?({:ok, _}, DateTime.shift_zone(DateTime.utc_now(), zone, Tz.TimeZoneDatabase))

  defp date(["", _, _ | _], failed_at, zone) do
    with {:ok, there} <- DateTime.shift_zone(failed_at, zone, Tz.TimeZoneDatabase),
         do: {:ok, DateTime.to_date(there)}
  end

  defp date([month, day, year | _], _failed_at, _zone) do
    case Enum.find_index(@months, &(&1 == month)) do
      nil -> :error
      index -> Date.new(String.to_integer(year), index + 1, String.to_integer(day))
    end
  end

  defp time([_, _, _, hour, minute, meridiem]) do
    hour = rem(String.to_integer(hour), 12) + if(meridiem == "PM", do: 12, else: 0)
    Time.new(hour, String.to_integer(minute), 0)
  end

  defp local(date, time, zone) do
    case DateTime.new(date, time, zone, Tz.TimeZoneDatabase) do
      {:ok, at} -> {:ok, at}
      {:ambiguous, _first, later} -> {:ok, later}
      {:gap, _before, after_gap} -> {:ok, after_gap}
      error -> error
    end
  end
end
