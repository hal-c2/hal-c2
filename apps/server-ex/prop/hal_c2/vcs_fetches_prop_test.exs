defmodule HalC2.VcsFetchesPropTest do
  @moduledoc """
  The background fetches behind branch status (`HalC2.Vcs.Fetches`): one per repository
  however often it is asked for, no more running than the slots, queued in order. A pull
  claims its repository's queued fetch, which leaves the queue at once; it gives it back
  ahead of the rest when it fetched only its branch or went away without saying, and
  its waiters are answered when it fetched everything. Callers waiting on a fetch get
  the result it ended with.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Vcs.Fetches

  @moduletag timeout: :infinity

  @slots 2
  @repositories ~w(r1 r2 r3 r4)

  property "fetches run a few at a time, in order, and a pull takes its repository's turn",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("vcs-fetches")

            for name <- @repositories do
              dir = Path.join(home, name)
              File.mkdir_p!(dir)
              Process.put({:dir, name}, dir)
              Process.put({:key, name}, Fetches.key(dir, "origin"))
              Process.delete({:fetching, name})
              Process.delete({:pull, name})
            end

            HalC2.Prop.start_services([{Fetches, slots: @slots, run: run(self())}])
            {history, state, result} = run_commands(__MODULE__, cmds)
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

  # A fetch tells the test it started, and runs until the test says how it ended (or the
  # server is gone, at the end of a case).
  defp run(test) do
    fn cwd, _remote ->
      server = Process.monitor(Fetches)
      send(test, {:fetching, cwd, self()})

      receive do
        {:done, result} -> result
        {:DOWN, ^server, _, _, _} -> exit(:normal)
      after
        600_000 -> {:error, "never finished"}
      end
    end
  end

  # --- the calls --------------------------------------------------------------------

  defp dir(name), do: Process.get({:dir, name})
  defp key(name), do: Process.get({:key, name})

  def enqueue(name) do
    :ok = Fetches.enqueue(dir(name), "origin")
    phases()
  end

  # Ends the running fetch of `name` with `result`, and returns what a caller waiting on
  # it was answered.
  def finish(name, result) do
    fetch = fetch_pid(name)
    waiter = :gen_server.send_request(Fetches, {:fetch, key(name), dir(name)})
    _ = Fetches.phases()
    send(fetch, {:done, result})
    {:reply, answered} = :gen_server.receive_response(waiter, 5_000)
    {answered, phases()}
  end

  # The pull claims from a process of its own, which stays until it releases or goes.
  def claim(name) do
    test = self()
    # Read here: the pull's own process has no dictionary entries.
    dir = dir(name)

    pull =
      spawn(fn ->
        server = Process.monitor(Fetches)
        send(test, {:claimed, name, Fetches.claim(dir, "origin")})

        receive do
          :stop -> :ok
          {:DOWN, ^server, _, _, _} -> :ok
        after
          600_000 -> :ok
        end
      end)

    claimed =
      receive do
        {:claimed, ^name, result} -> result
      after
        5_000 -> :no_answer
      end

    Process.put({:pull, name}, pull)
    {claimed, phases()}
  end

  def release(name, fetched?) do
    :ok = Fetches.release(dir(name), "origin", fetched?)
    send(Process.delete({:pull, name}), :stop)
    phases()
  end

  # The pull goes without releasing: its fetch is queued first again and, a slot being
  # free, runs.
  def pull_gone(name) do
    Process.exit(Process.delete({:pull, name}), :kill)
    Process.put({:fetching, name}, started(name))
    phases()
  end

  defp fetch_pid(name), do: Process.delete({:fetching, name}) || started(name)

  defp started(name) do
    dir = dir(name)

    receive do
      {:fetching, ^dir, pid} -> pid
    after
      5_000 -> nil
    end
  end

  defp phases do
    by_key = Fetches.phases()

    for name <- @repositories, phase = by_key[key(name)], into: %{}, do: {name, phase}
  end

  # --- model ------------------------------------------------------------------------

  # phases: name -> :queued | :running | :claimed; queue: queued names, first due first.
  def initial_state, do: %{phases: %{}, queue: []}

  def command(state) do
    claimed = for {name, :claimed} <- state.phases, do: name
    running = for {name, :running} <- state.phases, do: name

    frequency(
      [
        {4, {:call, __MODULE__, :enqueue, [elements(@repositories)]}},
        {3, {:call, __MODULE__, :claim, [elements(@repositories)]}}
      ] ++
        if(running == [],
          do: [],
          else: [
            {4,
             {:call, __MODULE__, :finish, [elements(running), oneof([:ok, {:error, "refused"}])]}}
          ]
        ) ++
        if(claimed == [],
          do: [],
          else: [
            {3, {:call, __MODULE__, :release, [elements(claimed), boolean()]}},
            {1, {:call, __MODULE__, :pull_gone, [elements(claimed)]}}
          ]
        )
    )
  end

  # A pull of a repository whose fetch is running waits for it: not one this model
  # makes. A pull that goes is seen only when its fetch can start at once.
  def precondition(state, {:call, _, :claim, [name]}), do: state.phases[name] in [nil, :queued]
  def precondition(state, {:call, _, :finish, [name, _]}), do: state.phases[name] == :running
  def precondition(state, {:call, _, :release, [name, _]}), do: state.phases[name] == :claimed

  def precondition(state, {:call, _, :pull_gone, [name]}),
    do: state.phases[name] == :claimed and running(state) < @slots

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :enqueue, [name]}) do
    if Map.has_key?(state.phases, name),
      do: state,
      else:
        start_next(%{
          state
          | phases: Map.put(state.phases, name, :queued),
            queue: state.queue ++ [name]
        })
  end

  def next_state(state, _result, {:call, _, :finish, [name, _]}),
    do: start_next(%{state | phases: Map.delete(state.phases, name)})

  def next_state(state, _result, {:call, _, :claim, [name]}) do
    case state.phases[name] do
      :queued ->
        %{state | phases: Map.put(state.phases, name, :claimed), queue: state.queue -- [name]}

      _ ->
        state
    end
  end

  def next_state(state, _result, {:call, _, :release, [name, true]}),
    do: %{state | phases: Map.delete(state.phases, name)}

  def next_state(state, _result, {:call, _, kind, [name | _]})
      when kind in [:release, :pull_gone],
      do:
        start_next(%{
          state
          | phases: Map.put(state.phases, name, :queued),
            queue: [name | state.queue]
        })

  def postcondition(state, {:call, _, :finish, [_, result]} = call, {answered, phases}),
    do: answered == result and phases == next_state(state, nil, call).phases

  def postcondition(state, {:call, _, :claim, [name]} = call, {claimed, phases}) do
    expected = if state.phases[name] == :queued, do: :claimed, else: :none
    claimed == expected and phases == next_state(state, nil, call).phases
  end

  def postcondition(state, call, phases), do: phases == next_state(state, nil, call).phases

  defp running(state), do: Enum.count(state.phases, fn {_, phase} -> phase == :running end)

  defp start_next(%{queue: [name | rest]} = state) do
    if running(state) < @slots,
      do: start_next(%{state | phases: Map.put(state.phases, name, :running), queue: rest}),
      else: state
  end

  defp start_next(state), do: state
end
