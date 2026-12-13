defmodule HalC2.BackgroundPolicyPowerPropTest do
  @moduledoc """
  Which host power reading `HalC2.BackgroundPolicy` holds, under client reports
  stamped by a clock skewed from the MC's, the MC's own probes, and restarts. A
  client report always replaces the MC's own reading (the `unknown` placeholder or a
  `node-linux` probe), whatever its stamp. Between two client reports, which share
  the client's clock, an older one is dropped. A probe never replaces a client report,
  and a restart forgets it. The MC stamps when it received the report it holds by its own
  clock, and the age it gives is that stamp's, whatever the client's stamp: an accepted report
  renews it, a dropped one does not.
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

  # `held` is `:mc` or the skew (minutes from the base) of the client report held; `aged`
  # whether the MC received it longer ago than the reporting interval plus grace.
  def initial_state, do: %{held: :mc, aged: false}

  def command(_state) do
    frequency([
      {5, {:call, __MODULE__, :client_report, [integer(-5, 5)]}},
      {2, {:call, __MODULE__, :probe, []}},
      {1, {:call, __MODULE__, :age, []}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(%{held: held} = state, _result, {:call, _, :client_report, [skew]})
      when held == :mc or skew >= held,
      do: %{state | held: skew, aged: false}

  def next_state(state, _result, {:call, _, :client_report, [_]}), do: state

  def next_state(%{held: held} = state, _result, {:call, _, :age, []}) when held != :mc,
    do: %{state | aged: true}

  def next_state(state, _result, {:call, _, :restart, []}), do: %{state | held: :mc, aged: false}
  def next_state(state, _result, _call), do: state

  def postcondition(state, call, {power, age}) do
    model = next_state(state, nil, call)

    case model.held do
      :mc ->
        power["source"] in ["unknown", "node-linux"] and age == nil

      skew ->
        power["source"] == "electron-main" and power["updatedAt"] == stamp(skew) and
          age > 150_000 == model.aged
    end
  end

  def client_report(skew) do
    BackgroundPolicy.report_host_power(%{
      "source" => "electron-main",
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

  # No report arrives past the reporting interval plus grace: the receive stamp moves back.
  def age do
    :sys.replace_state(BackgroundPolicy, fn
      %{power_received: nil} = state -> state
      state -> %{state | power_received: state.power_received - (120 + 30 + 1) * 1_000}
    end)

    held()
  end

  def restart do
    :ok = HalC2.Prop.restart_service(BackgroundPolicy)
    held()
  end

  # A call after a cast or a message is answered after it is handled.
  defp held, do: BackgroundPolicy.host_power()

  defp stamp(skew), do: Process.get(:base) |> DateTime.add(skew * 60) |> DateTime.to_iso8601()
end
