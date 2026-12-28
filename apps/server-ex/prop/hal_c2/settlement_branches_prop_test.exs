defmodule HalC2.SettlementBranchesPropTest do
  @moduledoc """
  A state machine over the branch look-ups of `HalC2.Orchestration.Settlement`: idle
  threads with no known pull request come in batches, on branches of their own whose pull
  requests may merge, the user pins and unpins them, some are told to read their branch
  afresh (`recheck/1`), the service starts again, and the sweeps come, each past every held
  answer (`features/mc/orchestration/auto-settle.feature`, upstream #36371). The model
  checks that

  - a sweep asks the host about at most twenty branches, and about every one it may when
    there are no more than that;
  - it asks about those that waited longest, one never asked about before all, so none is
    passed over for good;
  - a new thread's branch is asked about as the thread comes, however many come;
  - a pinned or settled thread's branch is not asked about, and one unpinned after a sweep
    is asked about before those that have been;
  - a thread told to read its branch afresh has it read at once, or by the first sweep
    after it is unpinned, whatever its turn and beside the twenty;
  - a thread settles when its branch is first found to have merged, and not before.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration
  alias HalC2.Orchestration.Settlement
  alias HalC2.PullRequests.Branches

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @per_sweep 20
  # More than two sweeps' worth.
  @most 50

  property "a sweep asks about a bounded number of branches, the longest unasked first",
    numtests: HalC2.Prop.numtests(40),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            {history, state, result} = run(cmds)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # The walk short random runs rarely take: more threads than three sweeps ask about.
  test "every one of fifty branches is asked about within three sweeps" do
    cmds =
      [
        add: [1, 25],
        add: [26, 25],
        restart: [],
        sweep: [],
        pin: [30],
        merge: [41],
        recheck: [30],
        sweep: [],
        unpin: [30],
        sweep: [],
        sweep: []
      ]
      |> Enum.with_index(1)
      |> Enum.map(fn {{name, args}, n} -> {:set, {:var, n}, {:call, __MODULE__, name, args}} end)

    {history, state, result} = run(cmds)
    assert result == :ok, HalC2.Prop.report(cmds, history, state, result)
  end

  # --- model ----------------------------------------------------------------------

  # turn: counts the commands, for the order threads were asked about in; threads: by
  # number, the turn each was last asked about in (0 for never, or forgotten), whether it
  # is pinned, told to be read afresh and not yet read, its pull request has merged, and it
  # has settled.
  def initial_state, do: %{turn: 1, threads: %{}}

  def command(%{threads: threads}) do
    made = map_size(threads)
    open = for {n, %{settled: false}} <- threads, do: n
    pinned = for n <- open, threads[n].pinned, do: n
    unpinned = open -- pinned

    offered =
      [{6, {:call, __MODULE__, :sweep, []}}, {2, {:call, __MODULE__, :restart, []}}] ++
        for(
          true <- [made < @most],
          do: {4, {:call, __MODULE__, :add, [made + 1, integer(1, min(25, @most - made))]}}
        ) ++
        for(
          {weight, name, [_ | _] = of} <- [
            {2, :pin, unpinned},
            {3, :unpin, pinned},
            {3, :merge, open},
            {3, :recheck, open}
          ],
          do: {weight, {:call, __MODULE__, name, [oneof(of)]}}
        )

    frequency(offered)
  end

  def precondition(_state, {:call, _, name, []}) when name in [:sweep, :restart], do: true

  def precondition(state, {:call, _, :add, [first, count]}),
    do: first == map_size(state.threads) + 1 and first + count - 1 <= @most

  def precondition(state, {:call, _, :pin, [n]}),
    do: match?(%{settled: false, pinned: false}, state.threads[n])

  def precondition(state, {:call, _, :unpin, [n]}),
    do: match?(%{settled: false, pinned: true}, state.threads[n])

  def precondition(state, {:call, _, _, [n]}), do: match?(%{settled: false}, state.threads[n])

  def next_state(state, _res, call) do
    state = change(state, call)
    asked = asked(state, call)

    threads =
      Map.new(state.threads, fn {n, thread} ->
        cond do
          n in asked -> {n, %{thread | asked: state.turn, fresh: false, settled: thread.merged}}
          # A sweep forgets the threads it could not have asked about.
          match?({:call, _, :sweep, _}, call) and not due?(thread) -> {n, %{thread | asked: 0}}
          true -> {n, thread}
        end
      end)

    %{turn: state.turn + 1, threads: threads}
  end

  # What the command itself does to the threads, before the service looks at them.
  defp change(state, {:call, _, :add, [first, count]}) do
    new = %{asked: 0, pinned: false, fresh: false, merged: false, settled: false}
    %{state | threads: Map.merge(state.threads, Map.new(first..(first + count - 1), &{&1, new}))}
  end

  # The service starts over knowing nothing of what it asked, nor what it was told.
  defp change(state, {:call, _, :restart, []}) do
    threads = Map.new(state.threads, fn {n, t} -> {n, %{t | asked: 0, fresh: false}} end)
    %{state | threads: threads}
  end

  defp change(state, {:call, _, :pin, [n]}), do: put(state, n, :pinned, true)
  defp change(state, {:call, _, :unpin, [n]}), do: put(state, n, :pinned, false)
  defp change(state, {:call, _, :merge, [n]}), do: put(state, n, :merged, true)
  defp change(state, {:call, _, :recheck, [n]}), do: put(state, n, :fresh, true)
  defp change(state, {:call, _, :sweep, []}), do: state

  defp put(state, n, key, value), do: put_in(state, [:threads, n, key], value)

  defp due?(thread), do: not thread.settled and not thread.pinned

  # The threads whose branch the command has the service ask about, given `change/2`.
  defp asked(_state, {:call, _, :add, [first, count]}),
    do: Enum.to_list(first..(first + count - 1))

  defp asked(state, {:call, _, :recheck, [n]}),
    do: if(due?(state.threads[n]), do: [n], else: [])

  defp asked(state, {:call, _, :sweep, []}) do
    {fresh, waiting} =
      state.threads
      |> Enum.filter(fn {_n, thread} -> due?(thread) end)
      |> Enum.split_with(fn {_n, thread} -> thread.fresh end)

    turns = waiting |> Enum.sort_by(fn {n, t} -> {t.asked, n} end) |> Enum.take(@per_sweep)
    for {n, _} <- fresh ++ turns, do: n
  end

  defp asked(_state, _call), do: []

  def postcondition(state, call, {asked, settled}) do
    expected = state |> change(call) |> asked(call)
    after_ = next_state(state, nil, call)

    asked == Enum.sort(expected) and
      settled == for({n, %{settled: true}} <- after_.threads, do: n) |> Enum.sort()
  end

  # --- commands -------------------------------------------------------------------

  # Each answers the threads whose branch the host was asked about since the last command,
  # and those that are settled.
  def add(first, count) do
    for n <- first..(first + count - 1) do
      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "thread.create",
          "threadId" => id(n),
          "projectId" => "p1",
          "title" => id(n),
          "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
          "branch" => id(n)
        })
    end

    seen()
  end

  def pin(n), do: organize(n, "thread.pin")
  def unpin(n), do: organize(n, "thread.unpin")

  def merge(n) do
    :ets.insert(
      world(),
      {{:merged, id(n)}, HalC2.Projection.JS.iso(System.system_time(:millisecond))}
    )

    seen()
  end

  # Past any answer read before it, as `recheck/1` says of the time it was told at.
  def recheck(n) do
    pass(1)
    Settlement.recheck(id(n))
    seen()
  end

  # Past every held answer, so each branch asked about reaches the host.
  def sweep do
    pass(6 * 60_000)
    :ok = Settlement.sweep()
    seen()
  end

  def restart do
    :ok = Supervisor.terminate_child(HalC2.Prop.Services, Settlement)
    {:ok, _} = Supervisor.restart_child(HalC2.Prop.Services, Settlement)
    seen()
  end

  # --- the real side ----------------------------------------------------------------

  defp run(cmds) do
    home = HalC2.Prop.scratch_home("settlement-branches")
    world = :ets.new(:world, [:public])
    clock = :atomics.new(1, signed: true)
    HalC2.PersistentTerm.put({__MODULE__, :world}, {world, clock})
    HalC2.Prop.put_env(:github_clock, fn -> :atomics.get(clock, 1) end)

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Settings,
      HalC2.Streams,
      HalC2.Shell,
      {Branches,
       fetch: &fetch/2, fetch_open: fn _, _, _ -> {:ok, %{pulls: [], complete: true}} end},
      {Settlement, interval: nil}
    ])

    root = Path.join(home, "widgets")
    File.mkdir_p!(root)
    git!(root, ~w(init -q -b main))
    git!(root, ~w(remote add origin https://github.com/acme/widgets.git))

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "title" => "widgets",
        "workspaceRoot" => root
      })

    :ok = HalC2.Streams.flush_shell("p1")
    outcome = run_commands(__MODULE__, cmds)
    HalC2.Prop.stop_services()
    :ets.delete(world)
    outcome
  end

  # The host's answer for a branch: its merged pull request, or none.
  defp fetch(_cwd, branch) do
    :ets.insert(world(), {{:asked, branch, make_ref()}})

    case :ets.lookup(world(), {:merged, branch}) do
      [{_, at}] ->
        {:ok,
         %{
           "number" => 1,
           "url" => "https://github.com/acme/widgets/pull/1",
           "state" => "merged",
           "headRef" => branch,
           "mergedAt" => at,
           "closedAt" => at
         }}

      [] ->
        {:ok, nil}
    end
  end

  defp world, do: elem(:persistent_term.get({__MODULE__, :world}), 0)
  defp pass(ms), do: :atomics.add(elem(:persistent_term.get({__MODULE__, :world}), 1), 1, ms)

  # Two digits, so they sort as their numbers do.
  defp id(n), do: "t" <> String.pad_leading(to_string(n), 2, "0")
  defp number("t" <> n), do: String.to_integer(n)

  defp organize(n, type) do
    {:ok, _} = Orchestration.dispatch(%{"type" => type, "threadId" => id(n)})
    seen()
  end

  defp seen do
    settle_down()
    asked = :ets.match(world(), {{:asked, :"$1", :_}})
    :ets.match_delete(world(), {{:asked, :_, :_}})

    settled =
      for {_, {"thread", %{"settledOverride" => "settled"} = row}} <-
            HalC2.Shell.query(mc: :local, kind: "thread"),
          do: number(row["id"])

    {asked |> Enum.map(fn [branch] -> number(branch) end) |> Enum.sort(), Enum.sort(settled)}
  end

  # The rows a command changed reach the service, and the rows of the threads it settled
  # over them the sidebar.
  defp settle_down do
    ids = for %{id: "t" <> _ = id} <- HalC2.Store.list_streams(HalC2.Store.path()), do: id

    for _round <- 1..2 do
      for id <- ids, do: HalC2.Streams.flush_shell(id)
      :ok = GenServer.call(HalC2.Shell, :sync)
      # The rows, then the check the service had it send itself.
      _ = :sys.get_state(Settlement)
      _ = :sys.get_state(Settlement)
    end
  end

  # Git with none of this machine's settings nor a repository the run is in.
  defp git!(cwd, args) do
    {_, 0} =
      System.cmd("git", args,
        cd: cwd,
        env: HalC2.Subprocess.Env.overlay([{"GIT_CONFIG_GLOBAL", "/dev/null"}]),
        stderr_to_stdout: true
      )
  end
end
