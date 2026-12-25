defmodule HalC2.CheckpointRestoresPropTest do
  @moduledoc """
  The registry of checkouts a rollback is restoring (`HalC2.Checkpoint.Restores`,
  upstream #23671). A turn awaiting a checkout waits exactly while a restore holds one
  overlapping it: the same folder, one inside it or one around it, reached through any
  chain of symlinks, and through a `..` after a link. A hold ends when its restore
  returns or its owner dies, and that wakes every turn no other hold still blocks, never
  one it does; a turn that gave up waiting is forgotten with the rest. A restore held for
  its guard (`HalC2.Checkpoint.restore/2`) whose caller is killed holds on until the
  guard has stopped its writer. A registry that restarts holds nothing and lets every
  waiting turn go.

  A rewind claims a checkout (#3168): it is told every thread whose latest turn was let go
  in an overlapping one, with that turn's run, and every overlapping hold, so no turn is at
  work there unseen; the turns that come after wait. An upgrade in place from either older
  version keeps every hold and waiting turn.

  A registry that restarted, or came from the version that wrote no turns down, has the
  turns under way read by the claims after it: each is told where its run went to work,
  never where its thread's row has moved to since, and a thread whose stream does not
  answer is named to every claim until it can be read, ends its run or begins another.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Checkpoint.Restores

  @moduletag timeout: :infinity

  @threads ~w(t1 t2 t3)

  defmodule Scope do
    @moduledoc "A thread's stream, as far as the registry asks it: its checkpoint scope."
    use GenServer

    def child_spec(id), do: %{id: {__MODULE__, id}, start: {__MODULE__, :start_link, [id]}}

    def start_link(id),
      do: GenServer.start_link(__MODULE__, nil, name: {:via, Registry, {registry(), id}})

    def put(id, scope), do: GenServer.call({:via, Registry, {registry(), id}}, {:put, scope})
    def registry, do: HalC2.Streams.Registry

    @impl true
    def init(nil), do: {:ok, nil}

    @impl true
    def handle_call({:put, scope}, _from, _scope), do: {:reply, :ok, scope}
    def handle_call({:get, "checkpoint-scope", _id}, _from, scope), do: {:reply, scope, scope}
  end

  # Each name, and the folder it really is. Links: "ab" -> w/a/b (absolute), "ab2" ->
  # "ab" (a link to a link), "wl" -> "w" (a linked parent), "wd" -> "wl/d" (a link
  # through a linked parent), "up" -> "ab/../.." (a `..` stepping out of where a link
  # led: w/a/b, then w/a, then w, never the folder the link sits in).
  @canon %{
    "w" => "w",
    "w/a" => "w/a",
    "w/a/b" => "w/a/b",
    "w/d" => "w/d",
    "ab" => "w/a/b",
    "ab2" => "w/a/b",
    "wl/a" => "w/a",
    "wd" => "w/d",
    "up" => "w",
    "up/d" => "w/d",
    "ab/../../d" => "w/d"
  }

  # How long a receipt the registry owes may take before the case fails instead of hanging.
  @receipt_ms 5_000

  property "turns wait exactly while an overlapping restore holds their checkout",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            root = HalC2.Prop.scratch_home("restores")
            for dir <- ["w/a/b", "w/d"], do: File.mkdir_p!(Path.join(root, dir))
            File.ln_s!(Path.join(root, "w/a/b"), Path.join(root, "ab"))
            File.ln_s!("ab", Path.join(root, "ab2"))
            File.ln_s!("w", Path.join(root, "wl"))
            File.ln_s!("wl/d", Path.join(root, "wd"))
            File.ln_s!("ab/../..", Path.join(root, "up"))
            Process.put(:root, root)
            Process.put(:holders, %{})
            Process.put(:waiters, %{})

            handler = {__MODULE__, make_ref()}

            :ok =
              :telemetry.attach_many(
                handler,
                [
                  [:hal_c2, :checkpoint, :restore_wait],
                  [:hal_c2, :checkpoint, :restore_released]
                ],
                &__MODULE__.relay/4,
                self()
              )

            # The sidebar's rows, which this process writes.
            :ets.new(HalC2.Shell, [:named_table])
            streams = [{Registry, keys: :unique, name: Scope.registry()}]
            HalC2.Prop.start_services(streams ++ for(t <- @threads, do: {Scope, t}) ++ [Restores])
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            :telemetry.detach(handler)
            stop_all()
            :ets.delete(HalC2.Shell)
            Application.delete_env(:hal_c2, :streams_hook)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  @doc false
  def relay([:hal_c2, :checkpoint, event], _measurements, %{path: path}, pid),
    do: send(pid, {event, path})

  # --- the model ----------------------------------------------------------------------

  # holds: a running restore's folder, whether the registry still knows it (a restart
  # forgets it), whether it is held for a guard (`guarded`) and whether the restore's
  # process still runs (`running`; a killed one's guard may still be stopping its git).
  # waiters: a waiting turn's folder and thread, and whether its process lives.
  # turns: the run and folder of each thread's latest turn, once let go or read.
  # running: the run each thread's row says is under way, and where it went to work.
  # stuck: the threads whose stream does not answer. unread: whether a run may be under way
  # that the registry has not read.
  def initial_state do
    %{
      next: 0,
      holds: %{},
      waiters: %{},
      turns: %{},
      running: %{},
      stuck: MapSet.new(),
      unread: true
    }
  end

  def command(state) do
    names = elements(Map.keys(@canon))
    running = for {h, %{running: true}} <- state.holds, do: h
    orphaned = for {h, %{running: false}} <- state.holds, do: h
    alive = for {w, %{alive: true}} <- state.waiters, do: w

    frequency(
      [
        {4, {:call, __MODULE__, :hold, [state.next, names, boolean()]}},
        {3, {:call, __MODULE__, :claim, [state.next, names]}},
        {4, {:call, __MODULE__, :await, [state.next, names, elements(@threads)]}},
        {1, {:call, __MODULE__, :restart, []}},
        {1, {:call, __MODULE__, :upgrade, [elements([1, 2])]}},
        {2, {:call, __MODULE__, :stick, [elements(@threads), boolean()]}}
      ] ++
        if(state.running == %{},
          do: [],
          else: [{1, {:call, __MODULE__, :end_run, [elements(Map.keys(state.running))]}}]
        ) ++
        if(running == [],
          do: [],
          else: [
            {3, {:call, __MODULE__, :finish, [elements(running)]}},
            {2, {:call, __MODULE__, :crash, [elements(running)]}}
          ]
        ) ++
        if(orphaned == [],
          do: [],
          else: [{3, {:call, __MODULE__, :stop_writer, [elements(orphaned)]}}]
        ) ++
        if(alive == [], do: [], else: [{3, {:call, __MODULE__, :abandon, [elements(alive)]}}])
    )
  end

  def precondition(state, {:call, _, op, [h]}) when op in [:finish, :crash],
    do: match?(%{running: true}, state.holds[h])

  def precondition(state, {:call, _, :stop_writer, [h]}),
    do: match?(%{running: false}, state.holds[h])

  def precondition(state, {:call, _, :abandon, [w]}),
    do: match?(%{alive: true}, state.waiters[w])

  def precondition(state, {:call, _, :end_run, [thread]}),
    do: is_map_key(state.running, thread)

  def precondition(state, {:call, _, :hold, [id, _name, _guarded]}), do: id == state.next
  def precondition(state, {:call, _, :claim, [id, _name]}), do: id == state.next
  def precondition(state, {:call, _, :await, [id, _name, _thread]}), do: id == state.next

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :hold, [h, name, guarded]}) do
    hold = %{path: @canon[name], live: true, guarded: guarded, running: true}
    %{state | next: h + 1, holds: Map.put(state.holds, h, hold)}
  end

  def next_state(state, result, {:call, mod, :claim, [h, name]}),
    do: next_state(read(state), result, {:call, mod, :hold, [h, name, false]})

  # The thread's turn before is over, whether it was let go or still waits.
  def next_state(state, _result, {:call, _, :await, [w, name, thread]}) do
    path = @canon[name]

    state = %{
      state
      | next: w + 1,
        turns: Map.delete(state.turns, thread),
        running: Map.put(state.running, thread, {w, path})
    }

    if blocked?(state, path),
      do: put_in(state.waiters[w], %{path: path, alive: true, thread: thread}),
      else: put_in(state.turns[thread], {w, path})
  end

  # A guarded restore's caller killed: its guard still holds while it stops the git.
  def next_state(state, _result, {:call, _, :crash, [h]} = call) do
    if state.holds[h].guarded,
      do: put_in(state.holds[h].running, false),
      else: ends(state, call)
  end

  def next_state(state, _result, {:call, _, op, [_h]} = call) when op in [:finish, :stop_writer],
    do: ends(state, call)

  def next_state(state, _result, {:call, _, :abandon, [w]}),
    do: put_in(state.waiters[w].alive, false)

  def next_state(state, _result, {:call, _, :restart, []}) do
    holds = Map.new(state.holds, fn {h, hold} -> {h, %{hold | live: false}} end)
    %{state | holds: holds, waiters: %{}, turns: %{}, unread: true}
  end

  # The second version had the turns it had read, all of them.
  def next_state(%{unread: false} = state, _result, {:call, _, :upgrade, [2]}), do: state

  # The state before named no thread for a waiting turn.
  def next_state(state, _result, {:call, _, :upgrade, [_version]}) do
    waiters = Map.new(state.waiters, fn {w, waiter} -> {w, %{waiter | thread: nil}} end)
    %{state | waiters: waiters, turns: %{}, unread: true}
  end

  def next_state(state, _result, {:call, _, :stick, [thread, stuck]}) do
    change = if stuck, do: &MapSet.put/2, else: &MapSet.delete/2
    %{state | stuck: change.(state.stuck, thread)}
  end

  def next_state(state, _result, {:call, _, :end_run, [thread]}),
    do: %{state | running: Map.delete(state.running, thread)}

  # What a claim reads: every run under way the registry knows no turn of the thread of.
  defp read(state) do
    {unplaced, read} = state |> unread() |> Map.split(MapSet.to_list(state.stuck))
    %{state | turns: Map.merge(state.turns, read), unread: unplaced != %{}}
  end

  defp unread(%{unread: false}), do: %{}

  defp unread(state) do
    waiting = for {_w, %{thread: thread}} <- state.waiters, do: thread
    Map.drop(state.running, Map.keys(state.turns) ++ waiting)
  end

  defp ends(state, {:call, _, _, [h]}) do
    state = %{state | holds: Map.delete(state.holds, h)}
    {waiting, free} = Map.split_with(state.waiters, fn {_w, w} -> blocked?(state, w.path) end)

    let_go =
      for {w, %{thread: thread, path: path}} <- free,
          thread != nil and latest?(state, w, thread),
          into: %{},
          do: {thread, {w, path}}

    %{state | waiters: waiting, turns: Map.merge(state.turns, let_go)}
  end

  defp latest?(state, w, thread) do
    not Map.has_key?(state.turns, thread) and
      not Enum.any?(state.waiters, fn {other, waiter} -> other > w and waiter.thread == thread end)
  end

  def postcondition(_state, {:call, _, :hold, _}, result), do: result == :ok

  def postcondition(state, {:call, _, :claim, [_h, name]}, result) do
    path = @canon[name]
    unplaced = for {thread, _run} <- unread(state), thread in state.stuck, do: thread
    state = read(state)

    turns =
      for {thread, {run, at}} <- state.turns, overlap?(at, path), do: {thread, "run-#{run}", at}

    holds = for {_h, %{live: true, path: at}} <- state.holds, overlap?(at, path), do: at
    result == {:ok, Enum.sort(turns), Enum.sort(holds), Enum.sort(unplaced)}
  end

  def postcondition(state, {:call, _, :await, [_w, name, _thread]}, result),
    do: result == if(blocked?(state, @canon[name]), do: :blocked, else: :returned)

  def postcondition(state, {:call, _, op, [h]} = call, result)
      when op in [:finish, :crash, :stop_writer] do
    after_state = next_state(state, nil, call)
    ended = if Map.has_key?(after_state.holds, h), do: :held, else: :ok

    woken =
      for {w, %{alive: true}} <- state.waiters, not Map.has_key?(after_state.waiters, w), do: w

    result == {ended, MapSet.new(woken), map_size(after_state.waiters)}
  end

  def postcondition(_state, {:call, _, op, _}, result)
      when op in [:abandon, :upgrade, :stick, :end_run],
      do: result == :ok

  def postcondition(state, {:call, _, :restart, []}, result) do
    woken = for {w, %{alive: true}} <- state.waiters, do: w
    result == {:ok, MapSet.new(woken)}
  end

  defp blocked?(state, path) do
    Enum.any?(state.holds, fn {_h, hold} -> hold.live and overlap?(hold.path, path) end)
  end

  defp overlap?(a, b),
    do: a == b or String.starts_with?(a, b <> "/") or String.starts_with?(b, a <> "/")

  # --- the commands -------------------------------------------------------------------

  # A restore holding `name`: its process says so once the hold is registered. A
  # guarded one holds for its writer (a guard that stops the restore's git), which the
  # restore stops once it returns, as `HalC2.Checkpoint`'s guard is.
  def hold(h, name, guarded) do
    test = self()
    path = Path.join(Process.get(:root), name)
    # The writer outlives any case; the case ends it.
    writer =
      if guarded,
        do:
          spawn(fn ->
            receive do
              :never -> :ok
            after
              :timer.minutes(10) -> :ok
            end
          end)

    pid =
      spawn(fn ->
        Restores.hold(
          path,
          fn ->
            send(test, {:held, h})

            # A restore outlives any case; the case ends it.
            receive do
              :go -> :ok
            after
              :timer.minutes(10) -> :ok
            end
          end,
          writer || self()
        )

        if writer, do: Process.exit(writer, :kill)
      end)

    holder = %{pid: pid, writer: writer, live: true}
    Process.put(:holders, Map.put(Process.get(:holders), h, holder))

    receive do
      {:held, ^h} -> :ok
    after
      @receipt_ms -> :no_hold
    end
  end

  # A rewind claiming `name`: what it is told overlaps, in the model's names.
  def claim(h, name) do
    test = self()
    path = Path.join(Process.get(:root), name)

    pid =
      spawn(fn ->
        Restores.claim(path, fn others ->
          send(test, {:claimed, h, others})

          # As a held restore, it outlives any case; the case ends it.
          receive do
            :go -> :ok
          after
            :timer.minutes(10) -> :ok
          end
        end)
      end)

    holder = %{pid: pid, writer: nil, live: true}
    Process.put(:holders, Map.put(Process.get(:holders), h, holder))
    root = Restores.real(Process.get(:root))

    receive do
      {:claimed, ^h, %{turns: turns, holds: holds, unplaced: unplaced}} ->
        turns = for t <- turns, do: {t.thread, t.run, Path.relative_to(t.path, root)}
        holds = Enum.map(holds, &Path.relative_to(&1, root))
        {:ok, Enum.sort(turns), Enum.sort(holds), Enum.sort(unplaced)}
    after
      @receipt_ms -> :no_claim
    end
  end

  # A turn of `thread` awaiting `name`: it either returns at once or the registry says it
  # waits. Its scope says where it goes to work; its thread's row has moved on.
  def await(w, name, thread) do
    test = self()
    path = Path.join(Process.get(:root), name)
    :ok = Scope.put(thread, %{"runId" => "run-#{w}", "cwd" => path})
    row(thread, "run-#{w}")

    pid =
      spawn(fn ->
        :ok = Restores.await(path, {thread, "run-#{w}"})
        send(test, {:awaited, w})
      end)

    receive do
      {:awaited, ^w} ->
        :returned

      {:restore_wait, _path} ->
        Process.put(:waiters, Map.put(Process.get(:waiters), w, pid))
        :blocked
    after
      @receipt_ms -> :no_receipt
    end
  end

  def finish(h), do: end_hold(h, :pid, fn pid -> send(pid, :go) end)

  # A guarded restore's caller killed: the registry hears nothing, its writer still runs.
  def crash(h) do
    case Process.get(:holders)[h] do
      %{writer: nil} ->
        end_hold(h, :pid, fn pid -> Process.exit(pid, :kill) end)

      %{pid: pid} ->
        ref = Process.monitor(pid)
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^ref, :process, _, _} -> :ok
        after
          @receipt_ms -> :ok
        end

        # Anything the registry did on the death reaches this process before its reply.
        _ = :sys.get_state(Restores)

        held =
          receive do
            {:restore_released, _path} -> :released_early
          after
            0 -> :held
          end

        {held, woken(%{}), length(registered())}
    end
  end

  # The guard of a restore whose caller was killed has stopped its git.
  def stop_writer(h), do: end_hold(h, :writer, fn pid -> Process.exit(pid, :kill) end)

  # Ends the restore `h` by stopping its `key` process; once the registry says its hold
  # is gone, the turns it woke report back, and the rest are still registered.
  defp end_hold(h, key, stop) do
    {%{live: live} = holder, holders} = Map.pop(Process.get(:holders), h)
    Process.put(:holders, holders)
    pid = Map.fetch!(holder, key)
    ref = Process.monitor(pid)
    stop.(pid)

    released =
      if live do
        receive do
          {:restore_released, _path} -> :ok
        after
          @receipt_ms -> :no_release
        end
      else
        receive do
          {:DOWN, ^ref, :process, _, _} -> :ok
        after
          @receipt_ms -> :holder_stuck
        end
      end

    Process.demonitor(ref, [:flush])
    registered = registered()

    {free, waiting} =
      Enum.split_with(Process.get(:waiters), fn {_w, pid} -> pid not in registered end)

    Process.put(:waiters, Map.new(waiting))
    {released, woken(free), length(registered)}
  end

  defp registered,
    do: for({{pid, _tag}, _path, _turn} <- :sys.get_state(Restores).waiters, do: pid)

  # A turn that stops waiting (its effect cancelled) dies where it waits.
  def abandon(w) do
    {pid, waiters} = Map.pop(Process.get(:waiters), w)
    Process.put(:waiters, waiters)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      @receipt_ms -> :waiter_stuck
    end
  end

  # The registry restarts (a crash or an upgrade): the restores still running go on
  # unregistered, and every waiting turn goes.
  def restart do
    :ok = HalC2.Prop.restart_service(Restores)
    holders = Map.new(Process.get(:holders), fn {h, holder} -> {h, %{holder | live: false}} end)
    Process.put(:holders, holders)
    waiting = Process.get(:waiters)
    Process.put(:waiters, %{})
    {:ok, woken(waiting)}
  end

  # An upgrade in place, with the state that `version` had.
  def upgrade(version) do
    :sys.replace_state(Restores, &older(&1, version))
    :ok = :sys.suspend(Restores)
    :ok = :sys.change_code(Restores, Restores, "#{version}", [])
    :sys.resume(Restores)
  end

  defp older(state, 1),
    do: %{holds: state.holds, waiters: for({from, path, _} <- state.waiters, do: {from, path})}

  # It read the turns at its first call: until then it had only what the first left it.
  defp older(%{unread: true} = state, 2) do
    waiters = for {from, path, _} <- state.waiters, do: {from, path, nil}
    %{holds: state.holds, waiters: waiters, turns: nil}
  end

  defp older(state, 2), do: Map.delete(state, :unread)

  # The thread's stream stops answering, or answers again.
  def stick(thread, stuck) do
    {_, _, [threads]} = Application.get_env(:hal_c2, :streams_hook, {nil, nil, [[]]})
    threads = if stuck, do: [thread | threads], else: Enum.reject(threads, &(&1 == thread))
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :stuck, [threads]})
  end

  @doc false
  def stuck(threads, _stage, thread), do: if(thread in threads, do: exit(:stuck))

  def end_run(thread), do: row(thread, nil)

  defp row(thread, run) do
    folder = Path.join(Process.get(:root), "elsewhere")
    row = %{"activeRunId" => run, "worktreePath" => folder}
    :ets.insert(HalC2.Shell, {{node(), thread}, {"thread", row}})
    :ok
  end

  defp woken(waiters) do
    for {w, _pid} <- waiters, into: MapSet.new() do
      receive do
        {:awaited, ^w} -> w
      after
        @receipt_ms -> {:never_woke, w}
      end
    end
  end

  defp stop_all do
    for {_h, holder} <- Process.get(:holders),
        pid <- [holder.pid, holder.writer],
        pid != nil,
        do: Process.exit(pid, :kill)

    for {_w, pid} <- Process.get(:waiters), do: Process.exit(pid, :kill)
  end
end
