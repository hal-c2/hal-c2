defmodule HalC2.ScheduledTasks.Zone do
  @moduledoc """
  The short name of this machine's time zone, the one a daily task's time is in
  (`HalC2.ScheduledTasks`), for a client in another.
  """

  @doc """
  What `zone` (this machine's, unless named) is called at `at`, such as "PDT", or nil when
  that cannot be told: a name whose clock is not the one runs are aimed by is not given.
  """
  def short_name(at, zone \\ local()) do
    with {:ok, shifted} <- DateTime.shift_zone(at, zone, Tz.TimeZoneDatabase),
         true <- local_time(at) == shifted |> DateTime.to_naive() |> NaiveDateTime.to_erl() do
      shifted.zone_abbr
    else
      _ -> nil
    end
  end

  defp local_time(at),
    do:
      at
      |> DateTime.to_naive()
      |> NaiveDateTime.to_erl()
      |> :calendar.universal_time_to_local_time()

  # The zone the VM took its clock from: `TZ`, else the system's.
  defp local do
    case System.get_env("TZ") do
      nil -> system()
      ":" <> zone -> zone
      zone -> zone
    end
  end

  defp system do
    with {:ok, target} <- File.read_link("/etc/localtime"),
         [_, zone] <- String.split(target, "zoneinfo/", parts: 2) do
      zone
    else
      _ -> "Etc/UTC"
    end
  end
end
