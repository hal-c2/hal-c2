defmodule HalC2.Test.FakeClock do
  @moduledoc """
  The two clocks `HalC2.Freezes` reads, moved by a test: the monotonic one, which stands
  still while a computer sleeps, and the one on the wall.
  """

  alias HalC2.Freezes

  @wall 1_800_000_000_000

  @doc "A clock, for the services started with its `options/1`."
  def new do
    clock = :atomics.new(2, [])
    :atomics.put(clock, 2, @wall)
    clock
  end

  @doc "What starts the service on `clock`: it looks only when `pass/2` or a caller has it."
  def options(clock) do
    [
      clock: fn -> {:atomics.get(clock, 1), :atomics.get(clock, 2)} end,
      schedule: fn _message, _ms -> :ok end
    ]
  end

  @doc "Time goes on with the MC running: it looks at the clock every second."
  def pass(clock, seconds) do
    for _ <- 1..seconds//1 do
      freeze(clock, 0)
      look()
    end

    :ok
  end

  @doc "The service's own look, each second."
  def look do
    send(Freezes, :tick)
    :sys.get_state(Freezes)
  end

  @doc "The MC does not run for `ms` after its next look was due."
  def freeze(clock, ms) do
    :atomics.add(clock, 1, 1_000 + ms)
    :atomics.add(clock, 2, 1_000 + ms)
  end

  @doc "The computer sleeps for `ms`."
  def sleep(clock, ms), do: :atomics.add(clock, 2, ms)
end
