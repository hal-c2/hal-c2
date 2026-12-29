defmodule HalC2.Steps.Connections.ConnectionHealth do
  @moduledoc """
  Steps for `features/connections/connection-health.feature`: what the MC tells a client
  that comes back about the time it was gone.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.{FakeClock, Mc}
  alias HalC2.Test.Mc.World

  # The client's subscription.
  @config 31

  step "a client paired with an environment", context do
    Mc.ensure(HalC2.Settings)
    {_config, client} = config(context)
    World.put_client(context, client)
  end

  step ~r/^"leftbook" froze for (?<length>\d+) seconds (?<ago>\d+) minutes ago$/,
       %{args: [length, ago]} = context do
    [length, ago] = Enum.map([length, ago], &String.to_integer/1)
    clock = FakeClock.new()
    Mc.ensure({HalC2.Freezes, FakeClock.options(clock)})
    context = World.disconnect(context)
    FakeClock.pass(clock, 3)
    FakeClock.freeze(clock, length * 1000)
    FakeClock.look()
    FakeClock.pass(clock, ago * 60)
    Map.put(context, :froze_ms, length * 1000)
  end

  step ~s(a client reconnects to "leftbook"), context do
    {config, client} = config(context)
    context |> World.put_client(client) |> Map.put(:config, config)
  end

  step "the MC reports the freeze", context do
    ms = context.froze_ms
    assert %{"durationMs" => ^ms, "detectedAt" => at, "cpuCount" => cpus} = freeze(context)
    assert {:ok, _, 0} = DateTime.from_iso8601(at)
    assert cpus > 0
    context
  end

  step "the MC does not report the freeze", context do
    assert freeze(context) == nil
    context
  end

  defp freeze(context), do: context.config["lastFreeze"]

  defp config(context) do
    shape = %{"type" => "config", "environment" => context.mc.environment}

    {frame, client} =
      context.mc |> Mc.connect() |> Mc.sub(@config, shape) |> Mc.await_config(@config)

    {frame["config"], client}
  end
end
