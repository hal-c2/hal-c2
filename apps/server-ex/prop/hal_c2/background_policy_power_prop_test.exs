defmodule HalC2.BackgroundPolicyPowerPropTest do
  @moduledoc """
  Which host power reading `HalC2.BackgroundPolicy` holds, under client reports
  stamped by a clock skewed from the MC's, the MC's own probes, and restarts. A
  client report always replaces the MC's own reading (the `unknown` placeholder or a
  `node-linux` probe), whatever its stamp. Between two client reports, which share
  the client's clock, an older one is dropped. A probe never replaces a client report,
  and a restart forgets it.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.BackgroundPolicy

  @moduletag timeout: :infinity

  property "a client's report wins over the MC's reading, and only a newer one replaces it",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        home = HalC2.Prop.scratch_home("background_policy_power")
        supply = Path.join(home, "power_supply/AC")
        File.mkdir_p!(supply)
        File.write!(Path.join(supply, "type"), "Mains\n")
        File.write!(Path.join(supply, "online"), "1\n")
        HalC2.Prop.put_env(:power_supply_dir, Path.dirname(supply))
        HalC2.Prop.put_env(:os_type, {:unix, :linux})
        # Client stamps count from here; the MC stamps its readings with its own clock.
        Process.put(:base, DateTime.utc_now())

        HalC2.Prop.start_services([HalC2.Settings, BackgroundPolicy])
        {history, state, result} = run_commands(__MODULE__, cmds)
        HalC2.Prop.stop_services()

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      end
    end
  end

  # `held` is `:mc` or the skew (minutes from the base) of the client report held.
  def initial_state, do: %{held: :mc}

  def command(_state) do
    frequency([
      {5, {:call, __MODULE__, :client_report, [integer(-5, 5)]}},
      {2, {:call, __MODULE__, :probe, []}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(%{held: :mc} = state, _result, {:call, _, :client_report, [skew]}),
    do: %{state | held: skew}

  def next_state(%{held: held} = state, _result, {:call, _, :client_report, [skew]}),
    do: %{state | held: max(held, skew)}

  def next_state(state, _result, {:call, _, :restart, []}), do: %{state | held: :mc}
  def next_state(state, _result, _call), do: state

  def postcondition(state, call, power) do
    expected = next_state(state, nil, call).held

    case expected do
      :mc -> power["source"] in ["unknown", "node-linux"]
      skew -> power["source"] == "desktop" and power["updatedAt"] == stamp(skew)
    end
  end

  def client_report(skew) do
    BackgroundPolicy.report_host_power(%{
      "source" => "desktop",
      "stale" => false,
      "suspended" => false,
      "locked" => "false",
      "onBattery" => "false",
      "lowPowerMode" => "false",
      "thermalState" => "nominal",
      "updatedAt" => stamp(skew)
    })

    held()
  end

  def probe do
    send(BackgroundPolicy, :probe_power)
    held()
  end

  def restart do
    :ok = HalC2.Prop.restart_service(BackgroundPolicy)
    held()
  end

  # A call after a cast or a message is answered after it is handled.
  defp held, do: BackgroundPolicy.snapshot()["hostPower"]

  defp stamp(skew), do: Process.get(:base) |> DateTime.add(skew * 60) |> DateTime.to_iso8601()
end
