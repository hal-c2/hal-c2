defmodule HalC2.CheckpointRestoresPropTest do
  @moduledoc """
  The registry of checkouts a rollback is restoring (`HalC2.Checkpoint.Restores`,
  upstream #23671). A turn awaiting a checkout waits exactly while a restore holds one
  overlapping it: the same folder, one inside it or one around it, reached through any
  chain of symlinks. A hold ends when its restore returns or its process dies, and that
  wakes every turn no other hold still blocks, never one it does; a turn that gave up
  waiting is forgotten with the rest. A registry that restarts holds nothing and lets
  every waiting turn go.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Checkpoint.Restores

  @moduletag timeout: :infinity

  # Each name, and the folder it really is. Links: "ab" -> w/a/b (absolute), "ab2" ->
  # "ab" (a link to a link), "wl" -> "w" (a linked parent), "wd" -> "wl/d" (a link
  # through a linked parent).
  @canon %{
    "w" => "w",
    "w/a" => "w/a",
    "w/a/b" => "w/a/b",
    "w/d" => "w/d",
    "ab" => "w/a/b",
    "ab2" => "w/a/b",
    "wl/a" => "w/a",
    "wd" => "w/d"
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

            HalC2.Prop.start_services([Restores])
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            :telemetry.detach(handler)
            stop_all()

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

  # holds: a running restore's folder, and whether the registry still knows it (a
  # restart forgets it). waiters: a waiting turn's folder, and whether its process lives.
  def initial_state, do: %{next: 0, holds: %{}, waiters: %{}}

  def command(state) do
    names = elements(Map.keys(@canon))
    holds = Map.keys(state.holds)
    alive = for {w, %{alive: true}} <- state.waiters, do: w

    frequency(
      [
        {4, {:call, __MODULE__, :hold, [state.next, names]}},
        {4, {:call, __MODULE__, :await, [state.next, names]}},
        {1, {:call, __MODULE__, :restart, []}}
      ] ++
        if(holds == [],
          do: [],
          else: [
            {3, {:call, __MODULE__, :finish, [elements(holds)]}},
            {2, {:call, __MODULE__, :crash, [elements(holds)]}}
          ]
        ) ++
        if(alive == [], do: [], else: [{3, {:call, __MODULE__, :abandon, [elements(alive)]}}])
    )
  end

  def precondition(state, {:call, _, op, [h]}) when op in [:finish, :crash],
    do: Map.has_key?(state.holds, h)

  def precondition(state, {:call, _, :abandon, [w]}),
    do: match?(%{alive: true}, state.waiters[w])

  def precondition(state, {:call, _, op, [id, _name]}) when op in [:hold, :await],
    do: id == state.next

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :hold, [h, name]}) do
    %{state | next: h + 1, holds: Map.put(state.holds, h, %{path: @canon[name], live: true})}
  end

  def next_state(state, _result, {:call, _, :await, [w, name]}) do
    path = @canon[name]
    state = %{state | next: w + 1}

    if blocked?(state, path),
      do: put_in(state.waiters[w], %{path: path, alive: true}),
      else: state
  end

  def next_state(state, _result, {:call, _, op, [h]}) when op in [:finish, :crash] do
    state = %{state | holds: Map.delete(state.holds, h)}

    %{
      state
      | waiters: Map.filter(state.waiters, fn {_w, %{path: path}} -> blocked?(state, path) end)
    }
  end

  def next_state(state, _result, {:call, _, :abandon, [w]}),
    do: put_in(state.waiters[w].alive, false)

  def next_state(state, _result, {:call, _, :restart, []}) do
    holds = Map.new(state.holds, fn {h, hold} -> {h, %{hold | live: false}} end)
    %{state | holds: holds, waiters: %{}}
  end

  def postcondition(_state, {:call, _, :hold, _}, result), do: result == :ok

  def postcondition(state, {:call, _, :await, [_w, name]}, result),
    do: result == if(blocked?(state, @canon[name]), do: :blocked, else: :returned)

  def postcondition(state, {:call, _, op, [_h]} = call, result) when op in [:finish, :crash] do
    after_state = next_state(state, nil, call)

    woken =
      for {w, %{alive: true}} <- state.waiters, not Map.has_key?(after_state.waiters, w), do: w

    result == {:ok, MapSet.new(woken), map_size(after_state.waiters)}
  end

  def postcondition(_state, {:call, _, :abandon, _}, result), do: result == :ok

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

  # A restore holding `name`: its process says so once the hold is registered.
  def hold(h, name) do
    test = self()
    path = Path.join(Process.get(:root), name)

    pid =
      spawn(fn ->
        Restores.hold(path, fn ->
          send(test, {:held, h})

          # A restore outlives any case; the case ends it.
          receive do
            :go -> :ok
          after
            :timer.minutes(10) -> :ok
          end
        end)
      end)

    Process.put(:holders, Map.put(Process.get(:holders), h, %{pid: pid, live: true}))

    receive do
      {:held, ^h} -> :ok
    after
      @receipt_ms -> :no_hold
    end
  end

  # A turn awaiting `name`: it either returns at once or the registry says it waits.
  def await(w, name) do
    test = self()
    path = Path.join(Process.get(:root), name)

    pid =
      spawn(fn ->
        :ok = Restores.await(path)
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

  def finish(h), do: end_hold(h, fn pid -> send(pid, :go) end)

  def crash(h), do: end_hold(h, fn pid -> Process.exit(pid, :kill) end)

  # Ends the restore `h`; once the registry says its hold is gone, the turns it woke
  # report back, and the rest are still registered.
  defp end_hold(h, stop) do
    {%{pid: pid, live: live}, holders} = Map.pop(Process.get(:holders), h)
    Process.put(:holders, holders)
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
    registered = for {{pid, _tag}, _path} <- :sys.get_state(Restores).waiters, do: pid

    {free, waiting} =
      Enum.split_with(Process.get(:waiters), fn {_w, pid} -> pid not in registered end)

    Process.put(:waiters, Map.new(waiting))
    {released, woken(free), length(registered)}
  end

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
    for {_h, %{pid: pid}} <- Process.get(:holders), do: Process.exit(pid, :kill)
    for {_w, pid} <- Process.get(:waiters), do: Process.exit(pid, :kill)
  end
end
