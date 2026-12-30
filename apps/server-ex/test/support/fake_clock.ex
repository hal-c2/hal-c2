defmodule HalC2.Test.FakeClock do
  @moduledoc """
  The two clocks `HalC2.Freezes` reads, moved by a test: the monotonic one, which stands
  still while a computer sleeps, and the one on the wall.

  The service is started on external funs (`&now/0`, `&ignore/2`) reading the clock
  `new/0` last made, so an upgrade's `code_change/3` — which replaces anonymous funs
  of purged code with defaults (`HalC2.Upgrade.kept_fun/1`) — keeps them, and the
  test goes on controlling time. One fake clock at a time: every user runs its
  service non-async.
  """

  alias HalC2.Freezes

  @wall 1_800_000_000_000
  @current {__MODULE__, :current}

  @doc "A clock, for the services started with its `options/1`."
  def new do
    clock = :atomics.new(2, [])
    :atomics.put(clock, 2, @wall)
    :persistent_term.put(@current, clock)
    clock
  end

  @doc "What starts the service on `clock`: it looks only when `pass/2` or a caller has it."
  def options(_clock), do: [clock: &__MODULE__.now/0, schedule: &__MODULE__.ignore/2]

  @doc "The made clock's two readings, as `HalC2.Freezes` asks for them."
  def now do
    clock = :persistent_term.get(@current)
    {:atomics.get(clock, 1), :atomics.get(clock, 2)}
  end

  @doc "A scheduler that never sends: tests have the service look when they say."
  def ignore(_message, _ms), do: :ok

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
