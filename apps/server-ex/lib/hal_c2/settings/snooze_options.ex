defmodule HalC2.Settings.SnoozeOptions do
  @moduledoc """
  The snooze choices every client of an environment offers: `snoozeOptions` in
  settings, typed as `SnoozeOptions` in `packages/contracts`. Each is a span from
  now (`%{"kind" => "after", "minutes" => m}`) or a time on a day (`%{"kind" => "at",
  "day" => "tomorrow", "time" => "09:00"}`). The clients turn them into wake times;
  the MC keeps the list to the shape and length they read, one to eight. A document
  without the key offers the five defaults, so resetting the options removes it.
  """

  @max 8
  @max_minutes 30 * 24 * 60
  @days ~w(today tomorrow monday tuesday wednesday thursday friday saturday sunday)

  @doc "How many snooze options an environment keeps."
  def max, do: @max

  @doc "Why `options` is not a list of snooze options a client can read, or nil."
  def invalid(nil), do: nil

  # An empty list would leave the snooze menu with no choices; a reset removes the key.
  def invalid([]),
    do: "At least one snooze option must be kept; reset them to bring back the defaults."

  def invalid(options) when is_list(options) and length(options) > @max,
    do: "No more than #{@max} snooze options can be kept."

  def invalid(options) when is_list(options), do: Enum.find_value(options, &invalid_option/1)
  def invalid(_options), do: "Snooze options must be a list."

  @doc """
  Whether a list another member shares can be taken up: one with at least one option
  this version reads. Clients skip the options they can't read and show the first eight
  they can (`readSnoozeOptions`), so a list holding a newer version's options, or more
  than eight, is kept whole for the members that read all of it. What this MC saves
  itself is held to `invalid/1`.
  """
  def readable?(options) when is_list(options),
    do: Enum.any?(options, &(invalid_option(&1) == nil))

  def readable?(_options), do: false

  defp invalid_option(%{"kind" => "after", "minutes" => minutes})
       when is_integer(minutes) and minutes in 1..@max_minutes,
       do: nil

  defp invalid_option(%{"kind" => "after"}),
    do: "A snooze option's span must be from 1 minute to 30 days."

  defp invalid_option(%{"kind" => "at", "day" => day, "time" => time})
       when day in @days and is_binary(time) do
    if time =~ ~r/\A([01]\d|2[0-3]):[0-5]\d\z/,
      do: nil,
      else: "A snooze option's time must read HH:MM, not #{inspect(time)}."
  end

  defp invalid_option(%{"kind" => "at"}),
    do: "A snooze option names a day: today, tomorrow or a weekday, and a time."

  defp invalid_option(option),
    do: "#{inspect(option)} is not a snooze option: give a span or a time on a day."
end
