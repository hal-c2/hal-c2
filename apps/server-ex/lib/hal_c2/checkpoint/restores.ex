defmodule HalC2.Checkpoint.Restores do
  @moduledoc """
  The checkouts a restore is putting files back in right now, so a turn starting in
  one of them waits for the restore instead of working on files about to change
  under it (upstream #23671), and the checkouts turns went to work in, so a rewind does
  not put files back under one (#3168).

  Checkouts are compared by real path, and one inside another counts as the same: a
  thread reaching the checkout through a symlink, a parent folder or a folder inside it
  waits too. A rollback `hold/2`s its checkout from the restore through the provider's
  rewind, and each `HalC2.Checkpoint.restore/2` holds it for the guard that stops its
  git; a turn `await/1`s its own before its provider starts. A hold ends when its
  function returns or raises, or when its owner dies, so a failed or killed restore
  never leaves a turn waiting, and a restore whose caller was killed holds on until
  its guard has stopped the git still writing files.

  A turn is written down in the step that lets it go, and `claim/2` holds a checkout in
  the step that reads which turns were let go in it: a turn either shows up there or
  waits. What is written down is only where a run went to work, not that it still does:
  the thread's stream says that (`HalC2.Orchestration.run_under_way?/1`), so a run that
  ends, however it ends, has nothing to give back here. One run is kept for each thread.
  A registry that starts while turns run (it crashed, or an upgrade brought this in) does
  not know them. The next claim reads them, from the sidebar rows and the turn watch, and
  where each went to work from its thread's checkpoint scope. It does so itself, with its
  checkout held, so a stream that does not answer keeps nobody else waiting here. What it
  cannot read it is told of, and the claim after it asks for again.
  """

  use GenServer

  @restarting "the checkout could not be marked as being restored (the registry was restarting); try again"

  @doc false
  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Runs `fun` with `cwd` held: turns starting in an overlapping checkout wait until it
  returns, or until `owner` dies if `fun` never returns (its caller killed). With no
  registry running (an MC without one, a test) `fun` runs as it is; a registry that goes
  away as the hold starts (restarting) could not hold it, so `fun` does not run and the
  restore fails saying so, rather than change files under a turn that would not wait.
  """
  @spec hold(Path.t(), (-> result), pid) :: result | {:error, String.t()} when result: var
  def hold(cwd, fun, owner \\ self()) do
    case register({:hold, real(cwd), owner}) do
      nil -> fun.()
      :restarting -> {:error, @restarting}
      {server, ref} -> held(server, ref, fun)
    end
  end

  @typedoc """
  What overlapped a checkout as it was claimed: the turns last let go in one that overlaps
  it, each its thread's latest and perhaps over, the threads whose running turn may be
  anywhere as it could not be read where (nil: nor which turns run), and the folders other
  restores hold.
  """
  @type others :: %{
          turns: [%{thread: String.t(), run: String.t(), path: Path.t()}],
          unplaced: [String.t() | nil],
          holds: [Path.t()]
        }

  @doc """
  `hold/2`, with `fun` given what overlapped the checkout as the hold began (`t:others/0`),
  for it to decide whether to go on. Turns that come after wait until it returns. Of two
  claims that overlap, the later one is given the earlier one's folder.
  """
  @spec claim(Path.t(), (others -> result)) :: result | {:error, String.t()} when result: var
  def claim(cwd, fun) do
    path = real(cwd)

    case register({:claim, path, self()}) do
      nil -> fun.(%{turns: [], unplaced: [], holds: []})
      :restarting -> {:error, @restarting}
      {server, {ref, others}} -> held(server, ref, fn -> told(server, path, others, fun) end)
    end
  end

  # `known` is nil once the turns from before the registry started are all read.
  defp told(_server, _path, %{known: nil} = others, fun),
    do: others |> Map.delete(:known) |> Map.put(:unplaced, []) |> fun.()

  defp told(server, path, %{known: known, holds: holds}, fun) do
    {read, unplaced} = running(known)

    # Another registry than the one that holds the checkout does not hold it.
    case register({:placed, path, read, unplaced}) do
      {^server, {turns, unplaced}} -> fun.(%{turns: turns, unplaced: unplaced, holds: holds})
      _ -> {:error, @restarting}
    end
  end

  defp held(server, ref, fun) do
    fun.()
  after
    GenServer.cast(server, {:release, ref})
  end

  defp register(request) do
    with server when is_pid(server) <- Process.whereis(__MODULE__),
         do: {server, GenServer.call(server, request)}
  catch
    :exit, _ -> :restarting
  end

  @doc """
  Returns once no restore holds a checkout overlapping `cwd`; `turn`, the thread and run
  about to work there, is then what a `claim/2` is told of. A turn that has to wait
  emits `[:hal_c2, :checkpoint, :restore_wait]` with the `path` it waits on; each hold
  that ends emits `[:hal_c2, :checkpoint, :restore_released]` with its `path`, once the
  turns it no longer blocks are on their way. A registry that goes away holds nothing.
  """
  @spec await(Path.t() | nil, {String.t(), String.t()} | nil) :: :ok
  def await(cwd, turn \\ nil)
  def await(nil, _turn), do: :ok

  def await(cwd, turn) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      server -> GenServer.call(server, {:await, real(cwd), turn}, :infinity)
    end
  catch
    :exit, _ -> :ok
  end

  @doc "Whether one of two real paths is the other or a folder inside it."
  @spec overlap?(Path.t(), Path.t()) :: boolean
  def overlap?(a, b), do: a == b or inside?(a, b) or inside?(b, a)

  defp inside?(path, dir), do: String.starts_with?(path, String.trim_trailing(dir, "/") <> "/")

  @doc """
  `path` with its symlinks resolved (macOS temp paths go through /var -> /private/var).
  Components resolve in order as realpath(3) does: a link first, then a `..` after it
  steps out of where the link led.
  """
  @spec real(Path.t()) :: Path.t()
  def real(path), do: path |> Path.absname() |> Path.split() |> walk("/", 40)

  # `hops` is one budget for the whole path, spent on each link followed, so a cycle
  # ends the way the kernel's ELOOP does and links naming links cost one hop each; a
  # link left once it runs out is taken as a folder.
  defp walk([], dir, _hops), do: dir
  defp walk(["/" | rest], _dir, hops), do: walk(rest, "/", hops)
  defp walk(["." | rest], dir, hops), do: walk(rest, dir, hops)
  defp walk([".." | rest], dir, hops), do: walk(rest, Path.dirname(dir), hops)

  defp walk([part | rest], dir, hops) do
    next = Path.join(dir, part)

    case hops > 0 and :file.read_link_all(next) do
      {:ok, target} -> walk(Path.split(to_string(target)) ++ rest, dir, hops - 1)
      _ -> walk(rest, next, hops)
    end
  end

  # `unread`: turns from before this started may run that `turns` has not.
  @impl true
  def init(nil), do: {:ok, %{holds: %{}, waiters: [], turns: %{}, unread: true}}

  # The first version wrote no turns down, and named none for a waiter; the second had nil
  # for turns it had not read yet.
  @impl true
  def code_change(_old, %{unread: _} = state, _extra), do: {:ok, state}

  def code_change(_old, state, _extra) do
    waiters =
      for waiter <- state.waiters,
          do: with({from, path} <- waiter, do: {from, path, nil})

    turns = state[:turns]
    {:ok, Map.merge(state, %{waiters: waiters, turns: turns || %{}, unread: turns == nil})}
  end

  # The runs under way on this MC, by thread, but for the threads in `known`, and the
  # threads whose folder could not be read. A row follows its thread a moment later, so
  # the turn watch adds the turns a process already drives; without it the rows may name a
  # run that is over. The row names the folder its thread has now, but the thread or its
  # project may have moved since the run began, so it is taken only where `went_to/1`
  # finds no folder written down.
  defp running(known) do
    case ask([nil], fn _ -> HalC2.Orchestration.TurnWatch.drivers() end) do
      [{:ok, drivers}] -> placed(under_way(drivers, known))
      [:unread] -> {%{}, [nil]}
    end
  end

  defp under_way(drivers, known) do
    rows = HalC2.Shell.query(mc: :local)
    roots = for {{_mc, id}, {"project", row}} <- rows, into: %{}, do: {id, row["workspaceRoot"]}
    driven = Map.new(drivers, fn {run, thread, _pid} -> {thread, run} end)

    for {{_mc, id}, {"thread", row}} <- rows,
        id not in known,
        run = driven[id] || row["activeRunId"],
        do: {id, run, row["worktreePath"] || roots[row["projectId"]]}
  end

  defp placed(runs) do
    asked = Enum.zip(runs, ask(runs, &went_to/1))

    turns =
      for {{id, run, folder}, {:ok, went_to}} <- asked,
          cwd = went_to || folder,
          into: %{},
          do: {id, {run, real(cwd)}}

    {turns, for({{id, _run, _folder}, :unread} <- asked, do: id)}
  end

  # The folder the run was started in, which its thread's root scope keeps for its latest
  # run; nil when it has none for this one.
  defp went_to({thread, run, _folder}) do
    case HalC2.Streams.get(thread, "checkpoint-scope", HalC2.Checkpoint.scope_id(thread)) do
      %{"runId" => ^run, "cwd" => cwd} -> cwd
      _ -> nil
    end
  end

  @ask_ms 1_500

  @doc """
  What `fun`, which asks another process, gives for each of `things`, all asked at once:
  `:unread` for one that fails or takes too long (a process suspended or stuck).
  """
  @spec ask([thing], (thing -> answer)) :: [{:ok, answer} | :unread]
        when thing: var, answer: var
  def ask(things, fun) do
    things
    |> Task.async_stream(&answer(fun, &1),
      max_concurrency: max(length(things), 1),
      timeout: @ask_ms,
      on_timeout: :kill_task
    )
    |> Enum.map(fn
      {:ok, answer} -> answer
      {:exit, _} -> :unread
    end)
  end

  defp answer(fun, thing) do
    {:ok, fun.(thing)}
  rescue
    _ -> :unread
  catch
    :exit, _ -> :unread
  end

  @impl true
  def handle_call({:hold, path, pid}, _from, state) do
    ref = Process.monitor(pid)
    {:reply, ref, put_in(state.holds[ref], path)}
  end

  def handle_call({:claim, path, pid}, from, state) do
    others = %{
      turns: turns_in(state, path),
      holds: state.holds |> Map.values() |> Enum.filter(&overlap?(&1, path)),
      known: if(state.unread, do: known(state))
    }

    {:reply, ref, state} = handle_call({:hold, path, pid}, from, state)
    {:reply, {ref, others}, state}
  end

  # What a claim of `path` read of the turns from before. A thread that went on since
  # tells where it works itself.
  def handle_call({:placed, path, read, unplaced}, _from, state) do
    known = known(state)
    turns = Map.merge(state.turns, Map.drop(read, known))
    unplaced = unplaced -- known
    state = %{state | turns: turns, unread: state.unread and unplaced != []}
    {:reply, {turns_in(state, path), unplaced}, state}
  end

  # A call a client of the version before sent.
  def handle_call({:await, path}, from, state), do: handle_call({:await, path, nil}, from, state)

  def handle_call({:await, path, turn}, from, state) do
    state = superseded(state, turn)

    if held?(state, path) do
      :telemetry.execute([:hal_c2, :checkpoint, :restore_wait], %{}, %{path: path})
      {:noreply, %{state | waiters: [{from, path, turn} | state.waiters]}}
    else
      {:reply, :ok, let_go(state, path, turn)}
    end
  end

  @impl true
  def handle_cast({:release, ref}, state) do
    Process.demonitor(ref, [:flush])
    {:noreply, release(state, ref)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state),
    do: {:noreply, release(state, ref)}

  defp turns_in(state, path) do
    for {thread, {run, at}} <- state.turns,
        overlap?(at, path),
        do: %{thread: thread, run: run, path: at}
  end

  # The threads whose latest turn went through here, let go or still waiting.
  defp known(state),
    do: Map.keys(state.turns) ++ for({_from, _path, {thread, _run}} <- state.waiters, do: thread)

  defp release(state, ref) do
    case Map.pop(state.holds, ref) do
      {nil, _} ->
        state

      {held, holds} ->
        state = %{state | holds: holds}

        {free, waiting} =
          Enum.split_with(state.waiters, fn {_from, path, _turn} -> not held?(state, path) end)

        state =
          Enum.reduce(free, state, fn {_from, path, turn}, state -> let_go(state, path, turn) end)

        for {from, _path, _turn} <- free, do: GenServer.reply(from, :ok)
        :telemetry.execute([:hal_c2, :checkpoint, :restore_released], %{}, %{path: held})
        %{state | waiters: waiting}
    end
  end

  # A thread runs one turn at a time: the one it had is over, be it let go or still
  # waiting here (one stopped as it waited, which is not to be taken for the latest once
  # the restore ends).
  defp superseded(state, nil), do: state

  defp superseded(state, {thread, _run}) do
    waiters =
      Enum.map(state.waiters, fn
        {from, path, {^thread, _}} -> {from, path, nil}
        waiter -> waiter
      end)

    %{state | waiters: waiters, turns: Map.delete(state.turns, thread)}
  end

  defp let_go(state, _path, nil), do: state
  defp let_go(state, path, {thread, run}), do: put_in(state.turns[thread], {run, path})

  defp held?(state, path), do: Enum.any?(Map.values(state.holds), &overlap?(&1, path))
end
