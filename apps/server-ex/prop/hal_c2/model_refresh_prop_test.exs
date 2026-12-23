defmodule HalC2.ModelRefreshPropTest do
  @moduledoc """
  The clock of `HalC2.ModelRefresh` (`schedule/4`), over any run of ticks whose
  checks fail or pass: the lists are read in full at least once an interval, a
  failing check is retried no later than the interval and no sooner than `retry`,
  a failure held back is checked again within 30 seconds and leaves the backoff as it
  was, and a passing check waits for the next full read.

  And its check of signed-out providers, over any order of settings applied and checks
  that end or crash: one runs at a time, and each time settings are applied a check that
  began afterwards follows.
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

  property "applied settings are always followed by a sign-in check, one at a time" do
    forall steps <- list(oneof([:apply, :apply, :finish, :crash])) do
      test = self()
      handler = {__MODULE__, make_ref()}
      event = [:hal_c2, :model_refresh, :sign_ins]
      :telemetry.attach(handler, event, &__MODULE__.checked/4, test)
      opts = [interval: 900_000, retry: 600_000, sign_ins: fn -> check(test) end]
      {:ok, pid} = GenServer.start_link(ModelRefresh, opts)

      try do
        # `nil` while none runs, or the check and whether settings were applied since.
        Enum.reduce_while(steps, nil, fn step, running ->
          case step(step, running, pid) do
            {:ok, next} -> if one?(pid, next), do: {:cont, next}, else: {:halt, :broken}
            :broken -> {:halt, :broken}
          end
        end) != :broken
      after
        :telemetry.detach(handler)
        GenServer.stop(pid)
        flush()
      end
      |> aggregate(steps)
    end
  end

  defp step(:apply, running, pid) do
    send(pid, {:hal_c2_settings, node(), %{}})
    :sys.get_state(pid)

    case running do
      nil -> begun()
      {check, _} -> {:ok, {check, true}}
    end
  end

  defp step(_end, nil, _pid), do: {:ok, nil}

  defp step(how, {check, again}, _pid) do
    ref = Process.monitor(check)
    if how == :crash, do: Process.exit(check, :kill), else: send(check, :end_check)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000

    receive do
      {:checked, ^again} -> if again, do: begun(), else: {:ok, nil}
      {:checked, _} -> :broken
    after
      5_000 -> :broken
    end
  end

  defp begun do
    receive do
      {:checking, check} -> {:ok, {check, false}}
    after
      5_000 -> :broken
    end
  end

  # As many checks run as the model says: the receipt is sent before the next starts, which
  # `:sys.get_state/1` waits out.
  defp one?(pid, running) do
    checks = Task.Supervisor.children(:sys.get_state(pid).tasks)
    Enum.count(checks, &Process.alive?/1) == if running, do: 1, else: 0
  end

  defp check(test) do
    send(test, {:checking, self()})

    receive do
      :end_check -> :ok
    after
      60_000 -> :ok
    end
  end

  def checked(_event, _measurements, %{again: again}, test), do: send(test, {:checked, again})

  defp flush do
    receive do
      {kind, _} when kind in [:checking, :checked] -> flush()
    after
      0 -> :ok
    end
  end
end
