defmodule HalC2.Test.Wait do
  @moduledoc """
  The one bound a test puts on a receipt that comes from work behind a real subprocess
  (git, the fake `gh`, a fake provider or sandbox), so every such wait scales together
  (hal-c2/hal-c2#2112). It bounds only a receipt that never comes: a passing test does
  not wait it out.

  It is 15 s times `scale/0`, which test_helper.exs also applies to ExUnit's per-test
  timeout. `HAL_C2_TEST_WAIT_SCALE` sets the scale; without it, a machine whose load
  average is above its scheduler count is given the ratio (1 to 8), as subprocesses
  there start and finish that much later.
  """

  @base 15_000

  @doc "How long to wait on a receipt behind a subprocess, in ms."
  def ms, do: round(@base * scale())

  @doc "The factor every such bound and the per-test timeout are scaled by."
  def scale do
    case :persistent_term.get({__MODULE__, :scale}, nil) do
      nil ->
        scale = read_scale()
        :persistent_term.put({__MODULE__, :scale}, scale)
        scale

      scale ->
        scale
    end
  end

  defp read_scale do
    case System.get_env("HAL_C2_TEST_WAIT_SCALE") do
      nil ->
        load_scale()

      value ->
        case Float.parse(value) do
          {scale, ""} ->
            max(scale, 1.0)

          _ ->
            raise ArgumentError,
                  "HAL_C2_TEST_WAIT_SCALE must be a number, such as 2 or 1.5, not #{inspect(value)}"
        end
    end
  end

  defp load_scale do
    with {:ok, loadavg} <- File.read("/proc/loadavg"),
         [one | _] <- String.split(loadavg),
         {load, _} <- Float.parse(one) do
      (load / System.schedulers_online()) |> max(1.0) |> min(8.0)
    else
      _ -> 1.0
    end
  end
end
