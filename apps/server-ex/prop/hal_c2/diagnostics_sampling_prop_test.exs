defmodule HalC2.DiagnosticsSamplingPropTest do
  @moduledoc """
  When `HalC2.Diagnostics` samples on its own, over any run of clients starting and stopping
  to watch the resource monitor, crashing, host power reports stamped by a client clock up to
  ten minutes off the MC's, reports going unrenewed past the reporting interval and grace,
  retries and restarts of the sampler. With no watcher nothing is scheduled and the interval reads 0 ("On
  demand"), a retry still samples but schedules nothing, and with a watcher the next sample
  is scheduled at the interval the host's power set when it was armed: 5 seconds on battery, 15
  while constrained (low power, locked, suspended, throttled), 2 otherwise and when the report
  is stale. The interval shown is the armed timer's: a watch or a retry arms it with the power
  held then, and a sample the timer takes in between may arm it with the power held at that
  moment. Staleness is how long ago the MC received the report, never the client's stamp;
  between two reports an older stamp is dropped. A restart forgets its watchers, not the host's
  power.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Diagnostics

  @moduletag timeout: :infinity

  property "samples are scheduled only while someone watches, at the cadence the host sets",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("diagnostics_sampling")
            # Client stamps count from here, skewed by whole minutes.
            Process.put(:base, DateTime.utc_now())
            HalC2.Prop.start_services([HalC2.Settings, HalC2.BackgroundPolicy, Diagnostics])
            {history, state, result} = run_commands(__MODULE__, cmds)
            for {_, pid} <- Process.get(:watchers, %{}), do: Process.exit(pid, :kill)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # `watchers` are the clients watching, `power` the report held as `{cadence, skew}`
  # (`:unknown` before any), `aged` whether the MC received it too long ago, and `armed` the
  # intervals the timer may be armed with.
  def initial_state, do: %{watchers: MapSet.new(), power: :unknown, aged: false, armed: [0]}

  def command(_state) do
    frequency([
      {4, {:call, __MODULE__, :watch, [integer(0, 2)]}},
      {3, {:call, __MODULE__, :unwatch, [integer(0, 2)]}},
      {2, {:call, __MODULE__, :crash, [integer(0, 2)]}},
      {3, {:call, __MODULE__, :report, [oneof(~w(ac battery constrained)a), integer(-10, 10)]}},
      {1, {:call, __MODULE__, :age, []}},
      {2, {:call, __MODULE__, :retry, []}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, op, _} = call) do
    model = held(state, call)

    armed =
      cond do
        MapSet.size(model.watchers) == 0 -> [0]
        # Both sample at once and arm the timer with the power held now.
        op in [:watch, :retry] -> [cadence(model)]
        # A sample the timer takes arms it with the power held then.
        true -> Enum.uniq([cadence(model) | state.armed])
      end

    %{model | armed: armed}
  end

  defp held(state, {:call, _, :watch, [i]}),
    do: %{state | watchers: MapSet.put(state.watchers, i)}

  defp held(state, {:call, _, op, [i]}) when op in [:unwatch, :crash],
    do: %{state | watchers: MapSet.delete(state.watchers, i)}

  # A report stamped before the one held is dropped, however recently either arrived.
  defp held(%{power: {_, held}} = state, {:call, _, :report, [_, skew]}) when skew < held,
    do: state

  defp held(state, {:call, _, :report, [kind, skew]}),
    do: %{state | power: {kind, skew}, aged: false}

  defp held(%{power: {_, _}} = state, {:call, _, :age, []}), do: %{state | aged: true}
  defp held(state, {:call, _, :restart, []}), do: %{state | watchers: MapSet.new()}
  defp held(state, _call), do: state

  # The interval the power held sets for a watched monitor.
  defp cadence(model) do
    cond do
      model.aged -> 2_000
      match?({:battery, _}, model.power) -> 5_000
      match?({:constrained, _}, model.power) -> 15_000
      true -> 2_000
    end
  end

  # What the sampler shows after the command: the interval it reports, and the interval its
  # timer was armed with and how long the timer has left (`false` once it fired, nil if none).
  # `same` says no sample re-armed the timer while it was read, so the interval shown must be
  # the armed one.
  def postcondition(state, call, {shown, armed, remaining, same}) do
    model = next_state(state, nil, call)

    shown in model.armed and armed in model.armed and (not same or shown == armed) and
      if(armed == 0,
        do: remaining == nil,
        else: remaining == false or (is_integer(remaining) and remaining <= armed)
      )
  end

  def watch(i) do
    {:ok, _} = Diagnostics.subscribe(pid(i), i)
    shown()
  end

  def unwatch(i) do
    Diagnostics.unsubscribe(pid(i), i)
    shown()
  end

  # Waits for the sampler to take its monitor's `:DOWN` (a receipt from its own debug hook), so
  # the call after is answered after it; a sampler not watching the pid has no monitor on it.
  def crash(i) do
    pid = pid(i)
    {:monitored_by, by} = Process.info(pid, :monitored_by)

    if Process.whereis(Diagnostics) in by do
      test = self()

      :sys.install(
        Diagnostics,
        {fn
           _, {:in, {:DOWN, _, :process, ^pid, _}}, _ ->
             send(test, {:down_taken, pid})
             :done

           acc, _event, _ ->
             acc
         end, nil}
      )

      Process.exit(pid, :kill)

      receive do
        {:down_taken, ^pid} -> :ok
      end
    else
      Process.exit(pid, :kill)
    end

    Process.put(:watchers, Process.get(:watchers) |> Map.delete(i))
    shown()
  end

  def report(kind, skew) do
    HalC2.BackgroundPolicy.report_host_power(power(kind, skew))
    # From this process, so the sampler's next read of the power comes after the cast landed.
    HalC2.BackgroundPolicy.host_power()
    shown()
  end

  # No report arrives past the reporting interval plus grace: the MC's receive stamp moves
  # back, so no time is waited.
  def age do
    :sys.replace_state(HalC2.BackgroundPolicy, fn
      %{power_received: nil} = state -> state
      state -> %{state | power_received: state.power_received - (120 + 30 + 1) * 1_000}
    end)

    shown()
  end

  def retry do
    {:ok, _} = Diagnostics.retry()
    shown()
  end

  def restart do
    :ok = HalC2.Prop.restart_service(Diagnostics)
    shown()
  end

  # A call after a cast or a message is answered after it is handled.
  # Reads the sampler's state on both sides of the snapshot: a sample between the reads re-arms
  # the timer, and only then may the interval shown differ from the armed one.
  defp shown do
    %{timer: before} = :sys.get_state(Diagnostics)
    shown = Diagnostics.snapshot()["sampleIntervalMs"]
    %{timer: timer, interval: armed} = :sys.get_state(Diagnostics)
    {shown, armed, timer && Process.read_timer(timer), timer == before}
  end

  defp pid(i) do
    watchers = Process.get(:watchers, %{})

    case watchers do
      %{^i => pid} ->
        pid

      _ ->
        pid = spawn(fn -> Process.sleep(:infinity) end)
        Process.put(:watchers, Map.put(watchers, i, pid))
        pid
    end
  end

  defp power(kind, skew) do
    fields =
      case kind do
        :battery -> %{"onBattery" => "true"}
        :constrained -> %{"lowPowerMode" => "true"}
        _ -> %{}
      end

    Map.merge(
      %{
        "source" => "electron-main",
        "idle" => "false",
        "idleSeconds" => 0,
        "locked" => "false",
        "suspended" => false,
        "onBattery" => "false",
        "lowPowerMode" => "false",
        "thermalState" => "nominal",
        "stale" => false,
        "updatedAt" => Process.get(:base) |> DateTime.add(skew, :minute) |> DateTime.to_iso8601()
      },
      fields
    )
  end
end
