defmodule HalC2.ModelRefreshTest do
  # When the provider model lists are read again (`HalC2.ModelRefresh.schedule/4`).
  use ExUnit.Case, async: true

  alias HalC2.ModelRefresh

  @state %{interval: 900, retry: 60, full_at: 900, backoff: 60}

  test "with nothing failing, the next tick is the next full read" do
    assert {900, %{full_at: 900}} = ModelRefresh.schedule(@state, 0, :retry, false)
    assert {900, %{full_at: 1800}} = ModelRefresh.schedule(@state, 900, :full, false)
  end

  test "a failing check is retried sooner, backing off to the interval" do
    {delays, _} =
      Enum.map_reduce(1..6, {@state, 0}, fn _, {state, now} ->
        action = if now >= state.full_at, do: :full, else: :retry
        {delay, state} = ModelRefresh.schedule(state, now, action, true)
        {delay, {state, now + delay}}
      end)

    # The fourth retry lands on the full read, and full reads keep the interval.
    assert delays == [60, 120, 240, 480, 900, 900]
  end

  test "once the check passes, the backoff starts over" do
    {_, state} = ModelRefresh.schedule(%{@state | backoff: 480}, 0, :retry, false)
    assert state.backoff == 60
  end
end
