defmodule HalC2.CommandTurnsPropTest do
  @moduledoc """
  The turns of the MC's git and `gh` commands (`HalC2.CommandTurns`), asked for by
  callers that end, are killed while they run or wait, or run for too long:

  - at most 8 git and 4 `gh` commands run, at most 2 of each for background work, not
    counting those that run too long;
  - a command waits only while it may not run, and those of a kind go in the order they
    came, somebody's before background work, which 16 at most go before;
  - a command inside another, in a task of it, takes no turn of its own;
  - every command runs once those before it end, and nothing is held after.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.CommandTurns

  @moduletag timeout: :infinity

  @limits %{git: 8, gh: 4}

  property "commands take turns, somebody's before the MC's own, and every turn comes back",
    numtests: HalC2.Prop.numtests(200),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            Process.put(:callers, [])
            Process.put(:ran, [])
            HalC2.Prop.start_services([{CommandTurns, overdue: 600_000}])
            # The receipt that a command has a turn or a place in line.
            :ok = :sys.install(CommandTurns, {:entered, &__MODULE__.entered/3, self()})
            {history, state, result} = run_commands(__MODULE__, cmds)
            left = if result == :ok, do: for(kind <- [:git, :gh], do: finish(kind, :end, 1_000))
            HalC2.Prop.stop_services()

            (result == :ok and List.last(left) == %{git: {[], []}, gh: {[], []}})
            |> when_fail(
              IO.puts([
                HalC2.Prop.report(cmds, history, state, result),
                "\nOnce every command has ended: #{inspect(left)}"
              ])
            )
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  def entered(test, {:in, {:"$gen_call", _from, {:enter, _, _, _}}}, _name) do
    send(test, :entered)
    test
  end

  def entered(test, _event, _name), do: test

  # --- the calls --------------------------------------------------------------------

  # Each returns, per kind, the commands that hold a turn and those in line.

  # `count` callers, numbered from `first`, each run a `kind` command with another in a
  # task of it.
  def ask(first, count, kind, background?) do
    test = self()

    for n <- first..(first + count - 1) do
      command = fn ->
        CommandTurns.run(kind, fn ->
          Task.await(Task.async(fn -> CommandTurns.run(kind, fn -> :ok end) end), :infinity)
          send(test, {:runs, n})
          receive(do: (:end -> :ok))
        end)
      end

      pid = spawn(if background?, do: fn -> CommandTurns.background(command) end, else: command)
      Process.put(:callers, Process.get(:callers) ++ [{n, kind, pid}])
      receive(do: (:entered -> :ok))
    end

    held()
  end

  # The first command that runs ends as `how` says, `count` times.
  def finish(kind, how, count) do
    for _ <- 1..count,
        {n, _, pid} <- Enum.take(running(kind), 1) do
      ref = Process.monitor(pid)
      if how == :end, do: send(pid, :end), else: Process.exit(pid, :kill)
      gone(n, ref)
    end

    held()
  end

  # The last caller in line is killed.
  def leave(kind) do
    pid = List.last(lane(kind).waiting).caller
    {n, _, _} = List.keyfind(Process.get(:callers), pid, 2)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    gone(n, ref)
    held()
  end

  # The first command that holds a turn has had it too long, as its timer says.
  def overdue(kind) do
    turns = Map.new(lane(kind).running, fn {turn, held} -> {held.caller, turn} end)
    {_, _, pid} = Enum.find(running(kind), fn {_, _, pid} -> is_map_key(turns, pid) end)
    send(CommandTurns, {:overdue, turns[pid]})
    held()
  end

  defp gone(n, ref) do
    receive(do: ({:DOWN, ^ref, :process, _, _} -> :ok))
    Process.put(:callers, List.keydelete(Process.get(:callers), n, 0))
    all_run()
  end

  defp lane(kind), do: :sys.get_state(CommandTurns).kinds[kind]

  defp running(kind) do
    waiting = Enum.map(lane(kind).waiting, & &1.caller)
    for {_, ^kind, pid} = caller <- Process.get(:callers), pid not in waiting, do: caller
  end

  # Every command not in line runs, and says so.
  defp all_run do
    for kind <- [:git, :gh], {n, _, _} <- running(kind), n not in Process.get(:ran) do
      receive do
        {:runs, ^n} -> Process.put(:ran, [n | Process.get(:ran)])
      after
        5_000 -> raise "command #{n} has a turn and does not run"
      end
    end
  end

  defp held do
    all_run()
    {:messages, messages} = Process.info(self(), :messages)
    early = for {:runs, n} <- messages, do: n
    if early != [], do: raise("commands #{inspect(early)} run while they wait")

    Map.new([:git, :gh], fn kind ->
      lane = lane(kind)
      numbers = Map.new(Process.get(:callers), fn {n, _, pid} -> {pid, n} end)
      held = for {_, command} <- lane.running, do: numbers[command.caller]
      {kind, {Enum.sort(held), Enum.map(lane.waiting, &numbers[&1.caller])}}
    end)
  end

  # --- model ------------------------------------------------------------------------

  # Per kind, commands as `{n, background?}`: those that hold a turn, those in line, those
  # that ran too long, and how many went before background work in line.
  def initial_state do
    lane = %{held: [], line: [], over: [], passed: 0}
    %{next: 1, git: lane, gh: lane}
  end

  def command(state) do
    kinds = fn key -> for kind <- [:git, :gh], state[kind][key] != [], do: kind end

    frequency(
      [
        {4, {:call, __MODULE__, :ask, [state.next, oneof([1, 3]), kind(), boolean()]}},
        {1, {:call, __MODULE__, :ask, [state.next, 20, kind(), false]}}
      ] ++
        some(kinds.(:held), fn kind ->
          [
            {4, {:call, __MODULE__, :finish, [kind, oneof([:end, :kill]), oneof([1, 2, 20])]}},
            {1, {:call, __MODULE__, :overdue, [kind]}}
          ]
        end) ++
        some(kinds.(:line), fn kind -> [{1, {:call, __MODULE__, :leave, [kind]}}] end)
    )
  end

  defp kind, do: oneof([:git, :gh])

  defp some([], _calls), do: []
  defp some(kinds, calls), do: calls.(oneof(kinds))

  def precondition(state, {:call, _, :ask, [first, _, _, _]}), do: first == state.next
  def precondition(state, {:call, _, :leave, [kind]}), do: state[kind].line != []
  def precondition(state, {:call, _, :overdue, [kind]}), do: state[kind].held != []
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :ask, [first, count, kind, background?]}) do
    lane =
      for n <- first..(first + count - 1), reduce: state[kind] do
        lane -> turns(%{lane | line: lane.line ++ [{n, background?}]}, kind)
      end

    %{state | kind => lane, next: first + count}
  end

  def next_state(state, _result, {:call, _, :finish, [kind, _how, count]}) do
    lane =
      for _ <- 1..count, reduce: state[kind] do
        lane ->
          first = Enum.min(lane.held ++ lane.over, fn -> nil end)
          turns(%{lane | held: lane.held -- [first], over: lane.over -- [first]}, kind)
      end

    %{state | kind => lane}
  end

  def next_state(state, _result, {:call, _, :leave, [kind]}),
    do: update_in(state[kind].line, &Enum.drop(&1, -1))

  def next_state(state, _result, {:call, _, :overdue, [kind]}) do
    lane = state[kind]
    first = Enum.min(lane.held)
    lane = %{lane | held: lane.held -- [first], over: [first | lane.over]}
    %{state | kind => turns(lane, kind)}
  end

  defp turns(lane, kind) do
    background = Enum.find(lane.line, fn {_, background?} -> background? end)
    others = Enum.find(lane.line, fn {_, background?} -> not background? end)
    background_turn? = Enum.count(lane.held, fn {_, background?} -> background? end) < 2

    cond do
      length(lane.held) == @limits[kind] ->
        lane

      background && background_turn? && (others == nil or lane.passed >= 16) ->
        turns(take(lane, background, 0), kind)

      others ->
        turns(take(lane, others, if(background, do: lane.passed + 1, else: 0)), kind)

      true ->
        lane
    end
  end

  defp take(lane, command, passed),
    do: %{lane | held: [command | lane.held], line: lane.line -- [command], passed: passed}

  def postcondition(state, call, held) do
    state = next_state(state, nil, call)

    held ==
      Map.new([:git, :gh], fn kind ->
        numbers = &Enum.map(&1, fn {n, _} -> n end)
        {kind, {Enum.sort(numbers.(state[kind].held)), numbers.(state[kind].line)}}
      end)
  end
end
