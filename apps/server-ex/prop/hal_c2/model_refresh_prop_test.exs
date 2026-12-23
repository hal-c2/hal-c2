defmodule HalC2.ModelRefreshPropTest do
  @moduledoc """
  The clock of `HalC2.ModelRefresh` (`schedule/4`), over any run of ticks whose
  checks fail or pass: the lists are read in full at least once an interval, a
  failing check is retried no later than the interval and no sooner than `retry`,
  a failure held back is checked again within 30 seconds and leaves the backoff as it
  was, and a passing check waits for the next full read.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.ModelRefresh

  property "model lists are read at least once an interval, and failures sooner" do
    forall {interval, retry, outcomes} <-
             {clock(), clock(), list(oneof([true, false, :held]))} do
      interval = interval + 1
      retry = min(retry, interval)
      state = %{interval: interval, retry: retry, full_at: interval, backoff: retry}

      {_, _, _, ok?} =
        Enum.reduce(outcomes, {state, 0, 0, true}, fn failing, {state, now, last_full, ok?} ->
          action = if now >= state.full_at, do: :full, else: :retry
          last_full = if action == :full, do: now, else: last_full
          {delay, next} = ModelRefresh.schedule(state, now, action, failing)

          ok? =
            ok? and delay >= 1 and delay <= interval and
              now + delay - last_full <= interval and
              next.backoff >= retry and next.backoff <= interval and
              case failing do
                :held -> delay <= 30_000 and next.backoff == state.backoff
                true -> delay == min(state.backoff, next.full_at - now)
                false -> now + delay == next.full_at
              end

          {next, now + delay, last_full, ok?}
        end)

      ok?
    end
  end

  # Milliseconds or whole seconds: one wide `integer/2` stays near its low end, and an
  # interval under 30 seconds never meets a held failure's recheck.
  defp clock, do: let({n, unit} <- {integer(1, 900), elements([1, 1_000])}, do: n * unit)
end
