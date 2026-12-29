defmodule HalC2.Freezes do
  @moduledoc """
  When this MC last froze: a computer out of CPU or memory can stop it for seconds, and
  its clients then lose their connection without knowing why. A client's config says so
  for 5 minutes (`latest/0`), so one that comes back can tell its user.

  A freeze is told by a second that took 5 or more too long. Time comes from Erlang's
  monotonic clock, which stands still while the computer sleeps, so closing a laptop is
  not a freeze.
  """

  use GenServer

  require Logger

  @every 1_000
  @long 5_000
  @recent :timer.minutes(5)

  @doc """
  Options, with which tests move the time: `clock` answers the monotonic and the wall
  clock's milliseconds, and `schedule` is called with a message for this service and the
  milliseconds to send it after.
  """
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  The last freeze, as the config's `lastFreeze`, or nil when there was none in the last
  5 minutes. `loadAverage` is left out where the system does not say.
  """
  @spec latest() :: map | nil
  def latest do
    GenServer.call(__MODULE__, :latest)
  catch
    # Not running, or as slow as what it reports: a config does without it.
    :exit, _ -> nil
  end

  @impl true
  def init(opts) do
    clock =
      Keyword.get(opts, :clock, fn ->
        {System.monotonic_time(:millisecond), System.os_time(:millisecond)}
      end)

    schedule = Keyword.get(opts, :schedule, &Process.send_after(self(), &1, &2))
    {seen, _wall} = clock.()
    schedule.(:tick, @every)
    {:ok, %{clock: clock, schedule: schedule, seen: seen, last: nil}}
  end

  @impl true
  def handle_info(:tick, state) do
    state.schedule.(:tick, @every)
    {:noreply, look(state)}
  end

  # A client can be back before the tick that was late.
  @impl true
  def handle_call(:latest, _from, state) do
    state = look(state)
    {_, wall} = state.clock.()

    case state.last do
      {at, freeze} when abs(wall - at) <= @recent -> {:reply, freeze, state}
      _ -> {:reply, nil, state}
    end
  end

  # An upgrade holds this process still while it runs.
  @impl true
  def code_change(_old, state, _extra) do
    {seen, _wall} = state.clock.()
    {:ok, %{state | seen: seen}}
  end

  defp look(state) do
    {now, wall} = state.clock.()
    late = now - state.seen - @every
    state = %{state | seen: now}
    if late >= @long, do: %{state | last: {wall, freeze(late, wall)}}, else: state
  end

  defp freeze(ms, wall) do
    {load, cpus} = HalC2.Diagnostics.load()

    Logger.warning(
      "HAL-C2 froze for #{div(ms, 1000)} s (load #{load || "unknown"} on #{cpus} cores)"
    )

    freeze = %{
      "detectedAt" => wall |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
      "durationMs" => ms,
      "cpuCount" => cpus
    }

    if load, do: Map.put(freeze, "loadAverage", load), else: freeze
  end
end
