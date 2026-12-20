defmodule HalC2.HostDiscoveryPropTest do
  @moduledoc """
  `HalC2.HostDiscovery`, what a client's server config reads the host's editors and SSH
  names from, over any run of reads, discoveries that finish, fail or hang, settings and
  keybinding changes, and restarts of the service.

  Each discovery here is held until the case releases it, so the case decides the
  order. The promises: a read starts each discovery that is not running and never a
  second run of one; it answers at once with what was found unless the waited-for one
  (`"a"`) has found nothing yet, and then once that one finishes; a run that finds
  something new tells the config's watchers, and one that finds the same or fails does
  not; when told, what a config built then reads is the latest of everything, the
  settings and keybindings changed meanwhile included.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{HostDiscovery, Keybindings, Settings}

  @moduletag timeout: :infinity

  @keys ["a", "b"]
  # Bounds how long a case waits for what must come, so a bug fails it instead of
  # hanging it; nothing waits this long when the code is right.
  @bound 5_000

  property "a server config reads what was found, and late finds reach its watchers",
    numtests: HalC2.Prop.numtests(150),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("host-discovery")
            HalC2.Prop.put_env(:host_discovery_prop, self())

            HalC2.Prop.put_env(:host_discoveries, [
              {"a", {__MODULE__, :discover, ["a"]}, true},
              {"b", {__MODULE__, :discover, ["b"]}, false}
            ])

            case_pid = self()
            relay = fn _, _, receipt, _ -> send(case_pid, {:found, receipt}) end
            event = [:hal_c2, :host_discovery, :found]
            :ok = :telemetry.attach({__MODULE__, case_pid}, event, relay, nil)

            HalC2.Prop.start_services([Settings, HostDiscovery])
            :ok = Settings.watch(self())
            Process.put(:runs, %{})
            Process.put(:reads, [])

            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            :telemetry.detach({__MODULE__, case_pid})

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ----------------------------------------------------------------------------

  # `found`: each key's latest result; `running`: the keys whose run has not finished;
  # `reads`: the reads waiting for "a"; `setting` and `rules`: the latest of each.
  def initial_state,
    do: %{found: %{}, running: MapSet.new(), reads: 0, setting: nil, rules: []}

  def command(state) do
    running = MapSet.to_list(state.running)

    frequency(
      [
        {4, {:call, __MODULE__, :read, []}},
        {2, {:call, __MODULE__, :change_setting, [boolean()]}},
        {2, {:call, __MODULE__, :change_keybinding, [elements(["mod+1", "mod+2", "mod+3"])]}},
        {1, {:call, __MODULE__, :restart, []}}
      ] ++
        if(running == [],
          do: [],
          else: [
            {6,
             {:call, __MODULE__, :finish,
              [elements(running), oneof([elements([[], ["x"], ["y"]]), exactly(:crash)])]}}
          ]
        )
    )
  end

  def precondition(state, {:call, _, :finish, [key, _]}), do: MapSet.member?(state.running, key)
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :read, []}) do
    reads = if Map.has_key?(state.found, "a"), do: state.reads, else: state.reads + 1
    %{state | running: MapSet.new(@keys), reads: reads}
  end

  def next_state(state, _result, {:call, _, :finish, [key, value]}) do
    found = if value == :crash, do: state.found, else: Map.put(state.found, key, value)
    reads = if key == "a", do: 0, else: state.reads
    %{state | found: found, running: MapSet.delete(state.running, key), reads: reads}
  end

  def next_state(state, _result, {:call, _, :change_setting, [on]}), do: %{state | setting: on}

  def next_state(state, _result, {:call, _, :change_keybinding, [key]}) do
    rule = %{"key" => key, "command" => "diff.toggle"}
    %{state | rules: Enum.reject(state.rules, &(&1 == rule)) ++ [rule]}
  end

  # A restart forgets what was found; the runs end with the service.
  def next_state(state, _result, {:call, _, :restart, []}),
    do: %{state | found: %{}, running: MapSet.new(), reads: 0}

  def postcondition(state, {:call, _, :read, []}, {started, answer, runs}) do
    # Exactly the discoveries that were not running started, and one run of each runs.
    started == Enum.reject(@keys, &MapSet.member?(state.running, &1)) and
      runs == @keys and
      if(Map.has_key?(state.found, "a"),
        do: answer == {:answered, defaults(state.found)},
        else: answer == :waiting
      )
  end

  def postcondition(state, {:call, _, :finish, [key, value]}, {changed, told, reads}) do
    after_call = next_state(state, nil, {:call, __MODULE__, :finish, [key, value]})
    new? = value != :crash and Map.fetch(state.found, key) != {:ok, value}
    latest = {defaults(after_call.found), after_call.setting, after_call.rules}

    changed == new? and
      told == if(new?, do: latest, else: :not_told) and
      reads ==
        if(key == "a", do: List.duplicate(defaults(after_call.found), state.reads), else: [])
  end

  # Reads waiting when the service went: what the new one has, nothing.
  def postcondition(state, {:call, _, :restart, []}, reads),
    do: reads == List.duplicate(defaults(%{}), state.reads)

  def postcondition(_state, _call, result), do: result == :ok

  defp defaults(found), do: Map.new(@keys, &{&1, Map.get(found, &1, [])})

  # --- the held discoveries ---------------------------------------------------------------

  @doc """
  A discovery: tells the case it started, then answers what the case releases. A run
  the case never releases ends with the case's services, long before its bound.
  """
  def discover(key) do
    send(Application.fetch_env!(:hal_c2, :host_discovery_prop), {:started, key, self()})

    receive do
      {:release, :crash} -> exit({:shutdown, {:failed, key}})
      {:release, value} -> value
    after
      60_000 -> exit({:shutdown, {:never_released, key}})
    end
  end

  # --- what the commands do ---------------------------------------------------------------

  # The keys whose run started, whether the read answered or still waits, and the keys
  # of the runs the service holds. The read is `found(:read)`'s call, sent from this
  # process so that the next call here reaches the service after it.
  def read do
    ref = make_ref()
    send(HostDiscovery, {:"$gen_call", {self(), ref}, :read})
    %{running: running} = :sys.get_state(HostDiscovery)
    running = running |> Map.values() |> Enum.sort()
    started = started(running -- Map.keys(Process.get(:runs)))

    answer =
      if answered?(ref) do
        {:answered, HostDiscovery.found(:cached)}
      else
        Process.put(:reads, [ref | Process.get(:reads)])
        :waiting
      end

    {started, answer, running}
  end

  # Whether the run told of a change (its receipt), what a config built when the
  # watchers were told reads (or `:not_told`), and what the reads that waited got.
  def finish(key, value) do
    {pid, runs} = Map.pop!(Process.get(:runs), key)
    Process.put(:runs, runs)
    send(pid, {:release, value})

    changed =
      receive do
        {:found, %{key: ^key, changed: changed}} -> changed
      after
        @bound -> :no_receipt
      end

    # The run's result is in, its cast to the settings sent and handled.
    _ = :sys.get_state(HostDiscovery)
    _ = :sys.get_state(Settings)

    told =
      receive do
        {:hal_c2_discovered, _} ->
          {settings, _} = Settings.get()
          {HostDiscovery.found(:cached), settings["pullRequestWakesEnabled"], Keybindings.rules()}
      after
        0 -> :not_told
      end

    reads = if key == "a", do: answered_reads(), else: []
    {changed, told, reads}
  end

  def change_setting(on) do
    {settings, version} = Settings.get()
    {:ok, _} = Settings.put(Map.put(settings, "pullRequestWakesEnabled", on), version)
    :ok
  end

  def change_keybinding(key) do
    {:ok, _} = Keybindings.upsert(%{"key" => key, "command" => "diff.toggle"})
    :ok
  end

  # What the reads that waited read once the service is back: `found(:read)` reads what
  # was found when its call ends with the service.
  def restart do
    HalC2.Prop.restart_service(HostDiscovery)
    Process.put(:runs, %{})
    flush_started()
    reads = Process.put(:reads, []) || []
    Enum.map(reads, fn _ -> HostDiscovery.found(:cached) end)
  end

  defp started(keys) do
    for key <- Enum.sort(keys) do
      receive do
        {:started, ^key, pid} ->
          Process.put(:runs, Map.put(Process.get(:runs), key, pid))
          key
      after
        @bound -> {:never_started, key}
      end
    end
  end

  # Each waiting read, answered by now, and what it reads.
  defp answered_reads do
    reads = Process.put(:reads, []) || []

    for ref <- Enum.reverse(reads) do
      if answered?(ref), do: HostDiscovery.found(:cached), else: {:still_waiting, ref}
    end
  end

  # Whether the service answered the call `ref` before the last call here returned.
  defp answered?(ref) do
    receive do
      {^ref, :ok} -> true
    after
      0 -> false
    end
  end

  defp flush_started do
    receive do
      {:started, _, _} -> flush_started()
    after
      0 -> :ok
    end
  end
end
