defmodule HalC2.FreezesPropTest do
  @moduledoc """
  What the MC says of its freezes (`HalC2.Freezes`) while it runs, freezes for any time,
  the computer sleeps, an upgrade holds it still and the service restarts, in any order:
  the last freeze of 5 seconds or more, for 5 minutes by the clock on the wall, and never
  a sleep or an upgrade.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Freezes
  alias HalC2.Test.FakeClock

  @moduletag timeout: :infinity
  @moduletag :capture_log

  property "the last long freeze is reported for five minutes",
    numtests: HalC2.Prop.numtests(200),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("freezes")
            clock = FakeClock.new()
            Process.put(:clock, clock)
            HalC2.Prop.start_services([{Freezes, FakeClock.options(clock)}])

            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # wall: milliseconds passed on the wall; last: when the last long freeze ended there,
  # and how long it was.
  def initial_state, do: %{wall: 0, last: nil}

  def command(_state) do
    frequency([
      {4, {:call, __MODULE__, :pass, [oneof([1, 60, 299, 300, 301])]}},
      {6,
       {:call, __MODULE__, :freeze, [oneof([0, 4_999, 5_000, integer(1, 400_000)]), boolean()]}},
      {2, {:call, __MODULE__, :sleep, [oneof([60_000, 299_999, 300_001, 7_200_000])]}},
      {1, {:call, __MODULE__, :upgrade, [oneof([1_000, 30_000])]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :pass, [seconds]}),
    do: %{state | wall: state.wall + seconds * 1_000}

  def next_state(state, _result, {:call, _, :freeze, [ms, _looks]}) do
    wall = state.wall + 1_000 + ms
    %{state | wall: wall, last: if(ms >= 5_000, do: {wall, ms}, else: state.last)}
  end

  def next_state(state, _result, {:call, _, :sleep, [ms]}), do: %{state | wall: state.wall + ms}

  def next_state(state, _result, {:call, _, :upgrade, [ms]}),
    do: %{state | wall: state.wall + 1_000 + ms}

  def next_state(state, _result, {:call, _, :restart, []}), do: %{state | last: nil}

  def postcondition(state, call, reported) do
    case next_state(state, nil, call) do
      %{last: {at, ms}, wall: wall} when wall - at <= 300_000 -> reported["durationMs"] == ms
      _ -> reported == nil
    end
  end

  # Each returns what a client that connects then is told. One may be there before the
  # service looks for itself.

  def pass(seconds) do
    FakeClock.pass(Process.get(:clock), seconds)
    Freezes.latest()
  end

  def freeze(ms, looks) do
    FakeClock.freeze(Process.get(:clock), ms)
    if looks, do: FakeClock.look()
    Freezes.latest()
  end

  def sleep(ms) do
    FakeClock.sleep(Process.get(:clock), ms)
    Freezes.latest()
  end

  def upgrade(ms) do
    :ok = :sys.suspend(Freezes)
    FakeClock.freeze(Process.get(:clock), ms)
    :ok = :sys.change_code(Freezes, Freezes, nil, [])
    :ok = :sys.resume(Freezes)
    Freezes.latest()
  end

  def restart do
    :ok = HalC2.Prop.restart_service(Freezes)
    Freezes.latest()
  end
end
