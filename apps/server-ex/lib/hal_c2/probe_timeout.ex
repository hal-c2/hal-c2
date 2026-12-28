defmodule HalC2.ProbeTimeout do
  @moduledoc """
  How long a provider's readiness check may take, on a machine where the default is too
  short. `HAL_C2_<PROVIDER>_PROBE_TIMEOUT_MS`, among the variables of the provider instance
  or else in the MC's own environment, gives that provider's checks longer
  (pingdotgg/t3code#33275).

  It only ever extends: a phase of a check keeps a default that is longer than the
  variable says, as phases run inside one another.
  """

  # The longest a client's timer takes too; the default stands for anything over it.
  @longest_ms 2_147_483_647

  @doc """
  The deadline of a phase of `instance`'s check that has `default` milliseconds: the
  longer one its variable gives it, or `default` when that is unset, no whole number of
  milliseconds, or out of range.
  """
  @spec ms(driver :: String.t(), instance :: String.t(), default :: non_neg_integer) ::
          non_neg_integer
  def ms(driver, instance, default) do
    name = variable(driver)
    said = HalC2.Settings.instance_env(instance)[name] || System.get_env(name)

    case is_binary(said) && Integer.parse(String.trim(said)) do
      {ms, ""} when ms > default and ms <= @longest_ms -> ms
      _ -> default
    end
  end

  @doc "The variable that extends the checks of `driver`."
  @spec variable(String.t()) :: String.t()
  def variable("claudeAgent"), do: "HAL_C2_CLAUDE_PROBE_TIMEOUT_MS"

  def variable(driver),
    do: "HAL_C2_#{driver |> Macro.underscore() |> String.upcase()}_PROBE_TIMEOUT_MS"
end
