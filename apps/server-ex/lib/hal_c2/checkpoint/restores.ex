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
  A registry that starts while turns run (it crashed, or an upgrade brought this in)
  takes them from the sidebar rows and the turn watch, and where each went to work from
  its thread's checkpoint scope.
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
  it, each its thread's latest and perhaps over, and the folders other restores hold.
  """
  @type others :: %{
          turns: [%{thread: String.t(), run: String.t(), path: Path.t()}],
          holds: [Path.t()]
        }

  @doc """
  `hold/2`, with `fun` given what overlapped the checkout as the hold began (`t:others/0`),
  for it to decide whether to go on. Turns that come after wait until it returns. Of two
  claims that overlap, the later one is given the earlier one's folder.
  """
  @spec claim(Path.t(), (others -> result)) :: result | {:error, String.t()} when result: var
  def claim(cwd, fun) do
    case register({:claim, real(cwd), self()}) do
      nil -> fun.(%{turns: [], holds: []})
      :restarting -> {:error, @restarting}
      {server, {ref, others}} -> held(server, ref, fn -> fun.(others) end)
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

  @impl true
  def init(nil), do: {:ok, %{holds: %{}, waiters: [], turns: running()}}

  # The version before wrote no turns down. The turn watch and the streams are suspended by
  # the same upgrade and cannot be asked, so the turns are read (nil until then) at the
  # first call, which every turn that begins after makes before it is written down.
  @impl true
  def code_change(_old, %{turns: _} = state, _extra), do: {:ok, state}

  def code_change(_old, %{waiters: waiters} = state, _extra) do
    waiters = for {from, path} <- waiters, do: {from, path, nil}
    {:ok, Map.merge(state, %{waiters: waiters, turns: nil})}
  end

  # The runs under way on this MC, by thread. One waiting for a restore as this starts is
  # among them: it no longer waits, or is let go with the rest. A row follows its thread a
  # moment later, so the turn watch adds the turns a process already drives. The row names
  # the folder its thread has now, but the thread or its project may have moved since the
  # run began, so `went_to/1` is asked first.
  defp running do
    rows = HalC2.Shell.query(mc: :local)
    roots = for {{_mc, id}, {"project", row}} <- rows, into: %{}, do: {id, row["workspaceRoot"]}
    [drivers] = ask([:drivers], fn _ -> HalC2.Orchestration.TurnWatch.drivers() end)
    driven = Map.new(drivers || [], fn {run, thread, _pid} -> {thread, run} end)

    runs =
      for {{_mc, id}, {"thread", row}} <- rows,
          run = driven[id] || row["activeRunId"],
          do: {id, run, row["worktreePath"] || roots[row["projectId"]]}

    for {{id, run, folder}, went_to} <- Enum.zip(runs, ask(runs, &went_to/1)),
        cwd = went_to || folder,
        into: %{},
        do: {id, {run, real(cwd)}}
  end

  # What `fun` gives for each, all asked at once; nil for one that takes too long (a process
  # suspended or stuck), which must keep neither the MC from starting nor a caller waiting.
  @ask_ms 1_500
  defp ask(things, fun) do
    things
    |> Task.async_stream(fun,
      max_concurrency: max(length(things), 1),
      timeout: @ask_ms,
      on_timeout: :kill_task
    )
    |> Enum.map(fn
      {:ok, answer} -> answer
      {:exit, _} -> nil
    end)
  end

  # The folder the run was started in, which its thread's root scope keeps for its latest
  # run; nil when the stream cannot be read.
  defp went_to({thread, run, _folder}) do
    case HalC2.Streams.get(thread, "checkpoint-scope", HalC2.Checkpoint.scope_id(thread)) do
      %{"runId" => ^run, "cwd" => cwd} -> cwd
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @impl true
  def handle_call(request, from, %{turns: nil} = state),
    do: handle_call(request, from, %{state | turns: running()})

  def handle_call({:hold, path, pid}, _from, state) do
    ref = Process.monitor(pid)
    {:reply, ref, put_in(state.holds[ref], path)}
  end

  def handle_call({:claim, path, pid}, from, state) do
    turns =
      for {thread, {run, at}} <- state.turns,
          overlap?(at, path),
          do: %{thread: thread, run: run, path: at}

    holds = state.holds |> Map.values() |> Enum.filter(&overlap?(&1, path))
    {:reply, ref, state} = handle_call({:hold, path, pid}, from, state)
    {:reply, {ref, %{turns: turns, holds: holds}}, state}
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
