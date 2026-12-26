defmodule HalC2.VcsFetchesPropTest do
  @moduledoc """
  The background fetches behind branch status (`HalC2.Vcs.Fetches`): one per repository
  however often it is asked for, no more running than the slots, queued in order. A pull
  claims its repository's queued fetch, which leaves the queue at once; it gives it back
  ahead of the rest when it fetched only its branch or went away without saying, and
  its waiters are answered when it fetched everything. Callers waiting on a fetch get
  the result it ended with.

  A timed fetch of a repository that keeps failing is refused for 30 s after the first
  failure, doubling to 15 minutes and never less than its interval, whoever's fetch
  failed; asked for by hand it runs all the same, and one that succeeds ends the wait.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Vcs.Fetches

  @moduletag timeout: :infinity

  @slots 2
  @repositories ~w(r1 r2 r3 r4)
  @longest 900

  setup do
    on_exit(fn -> Application.delete_env(:hal_c2, :vcs_clock) end)
  end

  property "fetches run a few at a time, in order, and a pull takes its repository's turn",
    numtests: HalC2.Prop.numtests(200),
    max_size: 60 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("vcs-fetches")
            clock = :atomics.new(1, signed: true)
            Process.put(:clock, clock)
            Application.put_env(:hal_c2, :vcs_clock, fn -> :atomics.get(clock, 1) end)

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

  # The timed fetch of `name` fires `later` seconds on, set to every `interval` seconds:
  # whether it was refused (a fetch it started or joined answers only when that ends).
  def tick(name, later, interval) do
    at = :atomics.add_get(Process.get(:clock), 1, later * 1_000)
    call = {:fetch, key(name), dir(name), {at, interval * 1_000}}
    request = :gen_server.send_request(Fetches, call)
    phases = phases()

    case :gen_server.receive_response(request, 0) do
      {:reply, answer} -> {answer, phases}
      :timeout -> {:fetching, phases}
    end
  end

  # Ends the running fetch of `name` with `result`, and returns what a caller waiting on
  # it was answered.
  def finish(name, took, result) do
    :atomics.add(Process.get(:clock), 1, took * 1_000)
    fetch = fetch_pid(name)
    waiter = :gen_server.send_request(Fetches, {:fetch, key(name), dir(name)})
    _ = Fetches.phases()
    send(fetch, {:done, result})
    {:reply, answered} = :gen_server.receive_response(waiter, 5_000)
    {answered, phases()}
  end

  # `failures` fetches of `name` asked for by hand fail one after the other, and then one
  # ends with `last`.
  def in_a_row(name, failures, last) do
    for result <- List.duplicate({:error, "refused"}, failures) ++ [last] do
      enqueue(name)
      finish(name, 0, result)
    end

    phases()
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
  # now: seconds; due: name -> when its fetch was asked for; failed: name -> how long its
  # timed fetches wait, since when it was due and when it failed.
  def initial_state, do: %{phases: %{}, queue: [], now: 0, due: %{}, failed: %{}}

  def command(state) do
    claimed = for {name, :claimed} <- state.phases, do: name
    running = for {name, :running} <- state.phases, do: name

    frequency(
      [
        {4, {:call, __MODULE__, :enqueue, [elements(@repositories)]}},
        {3, {:call, __MODULE__, :claim, [elements(@repositories)]}},
        {8, {:call, __MODULE__, :tick, [often_the_first(), later(), elements([30, 300, 1_200])]}},
        {3,
         {:call, __MODULE__, :in_a_row,
          [often_the_first(), integer(0, 7), elements([:ok, {:error, "refused"}])]}}
      ] ++
        if(running == [],
          do: [],
          else: [
            {4,
             {:call, __MODULE__, :finish,
              [
                elements(running),
                elements([0, 1, 300]),
                frequency([{1, :ok}, {4, {:error, "refused"}}])
              ]}}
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

  # So that what follows a run of failures is often a tick of the same repository.
  defp often_the_first, do: frequency([{3, hd(@repositories)}, {2, elements(@repositories)}])

  # Around the waits, and past the time a failure is remembered.
  defp later, do: elements([0, 1, 29, 30, 59, 60, 120, 240, 480, 899, 900, 1_801])

  # A pull of a repository whose fetch is running waits for it: not one this model
  # makes. A pull that goes is seen only when its fetch can start at once.
  def precondition(state, {:call, _, :claim, [name]}), do: state.phases[name] in [nil, :queued]
  def precondition(state, {:call, _, :finish, [name, _, _]}), do: state.phases[name] == :running
  def precondition(state, {:call, _, :release, [name, _]}), do: state.phases[name] == :claimed

  def precondition(state, {:call, _, :pull_gone, [name]}),
    do: state.phases[name] == :claimed and running(state) < @slots

  # Each of its fetches runs at once.
  def precondition(state, {:call, _, :in_a_row, [name, _, _]}),
    do: state.phases[name] == nil and running(state) < @slots

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :enqueue, [name]}), do: ask(state, name)

  def next_state(state, _result, {:call, _, :tick, [name, later, interval]}) do
    state = %{state | now: state.now + later}
    if waiting?(state, name, interval), do: state, else: ask(state, name)
  end

  def next_state(state, _result, {:call, _, :finish, [name, took, result]}) do
    state = %{state | now: state.now + took}
    start_next(ended(%{state | phases: Map.delete(state.phases, name)}, name, result))
  end

  def next_state(state, _result, {:call, _, :in_a_row, [name, failures, last]}) do
    for result <- List.duplicate({:error, "refused"}, failures) ++ [last], reduce: state do
      state -> ended(%{state | due: Map.put(state.due, name, state.now)}, name, result)
    end
  end

  def next_state(state, _result, {:call, _, :claim, [name]}) do
    case state.phases[name] do
      :queued ->
        %{state | phases: Map.put(state.phases, name, :claimed), queue: state.queue -- [name]}

      _ ->
        state
    end
  end

  def next_state(state, _result, {:call, _, :release, [name, true]}),
    do: ended(%{state | phases: Map.delete(state.phases, name)}, name, :ok)

  def next_state(state, _result, {:call, _, kind, [name | _]})
      when kind in [:release, :pull_gone],
      do:
        start_next(%{
          state
          | phases: Map.put(state.phases, name, :queued),
            queue: [name | state.queue]
        })

  def postcondition(state, {:call, _, :tick, [name, later, interval]} = call, {answer, phases}) do
    refused? = waiting?(%{state | now: state.now + later}, name, interval)

    answer == if(refused?, do: :held, else: :fetching) and
      phases == next_state(state, nil, call).phases
  end

  def postcondition(state, {:call, _, :finish, [_, _, result]} = call, {answered, phases}),
    do: answered == result and phases == next_state(state, nil, call).phases

  def postcondition(state, {:call, _, :claim, [name]} = call, {claimed, phases}) do
    expected = if state.phases[name] == :queued, do: :claimed, else: :none
    claimed == expected and phases == next_state(state, nil, call).phases
  end

  def postcondition(state, call, phases), do: phases == next_state(state, nil, call).phases

  defp ask(state, name) do
    if Map.has_key?(state.phases, name),
      do: state,
      else:
        start_next(%{
          state
          | phases: Map.put(state.phases, name, :queued),
            queue: state.queue ++ [name],
            due: Map.put(state.due, name, state.now)
        })
  end

  # A timed fetch joins one under way; else it waits out the failures, counted from when
  # the last was due, or from a tick before it failed when it took longer than that.
  defp waiting?(state, name, interval) do
    case state.failed[name] do
      nil ->
        false

      %{wait: wait, due: due, at: at} ->
        since = max(due, at - interval)
        not Map.has_key?(state.phases, name) and state.now < since + max(wait, interval)
    end
  end

  defp ended(state, name, :ok), do: %{state | failed: Map.delete(state.failed, name)}

  defp ended(state, name, _error) do
    wait =
      case state.failed[name] do
        nil -> 30
        %{wait: wait} -> min(wait * 2, @longest)
      end

    remembered = Map.filter(state.failed, fn {_, failure} -> state.now - failure.at < 1_800 end)
    failure = %{wait: wait, due: state.due[name], at: state.now}
    %{state | failed: Map.put(remembered, name, failure)}
  end

  defp running(state), do: Enum.count(state.phases, fn {_, phase} -> phase == :running end)

  defp start_next(%{queue: [name | rest]} = state) do
    if running(state) < @slots,
      do: start_next(%{state | phases: Map.put(state.phases, name, :running), queue: rest}),
      else: state
  end

  defp start_next(state), do: state
end
