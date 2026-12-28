defmodule HalC2.VcsCheckoutLockPropTest do
  @moduledoc """
  One git operation at a time per checkout (`HalC2.Vcs.CheckoutLock`, upstream #24473):
  each checkout's queue is first come first served, never two operations in it at once,
  and a commit action pushes the branch it committed on, however branch switches,
  finishes and crashes interleave. Two paths into one checkout share its queue. A
  holder or waiter that dies leaves the queue. What a repository's worktrees share has a
  queue of its own (`CheckoutLock.repository/3`), one for all of them and apart from
  each one's: an operation there waits for no operation in a checkout, nor the reverse.

  A restart forgets the queue: its waiters' calls exit, and its holders run on outside
  it (orphans). An operation that gets a checkout while an orphan still runs there may
  share it, so the model counts orphans into who is inside and does not hold it to the
  push promise.

  Operations here stand in for the MC's: a switch sets the checkout's branch when it
  starts, an action reads it when it starts (its commit) and when it finishes (its push).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Vcs.CheckoutLock

  @moduletag timeout: :infinity

  # Two checkouts, one of them reached by two paths and the other a worktree of its
  # repository, and a repository beside them. A place is the lock asked for and the path it
  # is asked at; its queue is the checkout's or, spelled `.git`, the repository's.
  @places %{
    {:run, "a"} => "a",
    {:run, "a/src"} => "a",
    {:run, "b"} => "b",
    {:repository, "a/src"} => "a.git",
    {:repository, "b"} => "a.git",
    {:repository, "c"} => "c.git"
  }

  property "operations in a checkout take turns, and an action pushes where it committed",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("vcs-checkout-lock")
            checkouts(home)
            HalC2.Prop.start_services([CheckoutLock])
            handler = "checkout-lock-prop-#{System.unique_integer([:positive])}"
            test = self()

            :telemetry.attach(
              handler,
              CheckoutLock.event(),
              fn _, _, meta, _ -> send(test, {:lock, meta.event, meta.op}) end,
              nil
            )

            {history, state, result} = run_commands(__MODULE__, cmds)
            :telemetry.detach(handler)
            for {{:pid, _}, pid} <- Process.get(), do: Process.exit(pid, :kill)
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

  defp checkouts(home) do
    for {{:pid, _} = key, _} <- Process.get(), do: Process.delete(key)

    git = fn dir, args -> {_, 0} = System.cmd("git", ["-C", dir | args]) end

    for repository <- ["a", "c"] do
      dir = Path.join(home, repository)
      File.mkdir_p!(Path.join(dir, "src"))
      git.(dir, ~w(init -q))
      git.(dir, ~w(-c user.name=t -c user.email=t@t commit -q --allow-empty -m first))
    end

    git.(Path.join(home, "a"), ["worktree", "add", "-q", "--detach", Path.join(home, "b")])

    for {{lock, path} = place, queue} <- @places do
      dir = Path.join(home, path)
      Process.put({:dir, place}, dir)
      Process.put({:key, key(lock, dir)}, queue)
    end

    Process.put(:table, :ets.new(:checkouts, [:public]))
  end

  defp key(:run, dir), do: CheckoutLock.key(dir)
  defp key(:repository, dir), do: CheckoutLock.repository_key(dir)

  # --- the calls --------------------------------------------------------------------

  # Operation `id` asks for the checkout or repository at `place`, from a process of its own that stays
  # inside until told to go. Returns who got a checkout meanwhile, and the queues.
  def request(id, {lock, _} = place, kind, target) do
    test = self()
    table = Process.get(:table)
    at = {lock, Process.get({:dir, place})}
    checkout = @places[place]
    pid = spawn(fn -> operation(test, table, id, at, checkout, kind, target) end)
    Process.put({:pid, id}, pid)
    receipt(:queued, id)
    settled()
  end

  defp operation(test, table, id, {lock, dir}, checkout, kind, target) do
    result =
      apply(CheckoutLock, lock, [
        dir,
        id,
        fn ->
          inside = :ets.update_counter(table, {:inside, checkout}, 1, {{:inside, checkout}, 0})
          :ets.insert(table, {{:in, id}, checkout})
          if kind == :switch, do: :ets.insert(table, {{:branch, checkout}, target})
          commit = branch(table, checkout)
          send(test, {:running, id, inside})

          receive do
            :go -> :ok
          after
            600_000 -> :ok
          end

          push = branch(table, checkout)
          :ets.update_counter(table, {:inside, checkout}, -1)
          :ets.delete(table, {:in, id})
          {kind, commit, push}
        end
      ])

    send(test, {:done, id, result})
  end

  defp branch(table, checkout) do
    case :ets.lookup(table, {:branch, checkout}) do
      [{_, branch}] -> branch
      [] -> "main"
    end
  end

  # Operation `id` finishes. Returns what it saw of its branch, who got a checkout
  # next, and the queues.
  def finish(id) do
    queued? = queued?(id)
    send(Process.get({:pid, id}), :go)

    done =
      receive do
        {:done, ^id, result} -> result
      after
        5_000 -> :never_finished
      end

    if queued?, do: receipt(:released, id)
    {acquired, queues} = settled()
    {done, acquired, queues}
  end

  # Operation `id` dies where it is, holding or waiting.
  def crash(id) do
    queued? = queued?(id)
    holder? = Enum.any?(queues(), fn {_, [first | _]} -> first == id end)
    pid = Process.get({:pid, id})
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    after
      5_000 -> throw({:still_running, id})
    end

    # What it would have undone on its way out.
    table = Process.get(:table)

    case :ets.take(table, {:in, id}) do
      [{_, checkout}] -> :ets.update_counter(table, {:inside, checkout}, -1)
      [] -> :ok
    end

    if queued?, do: receipt(if(holder?, do: :released, else: :left), id)
    settled()
  end

  # The lock restarts. Its waiters' calls exit; its holders run on.
  def restart do
    table = Process.get(:table)
    HalC2.Prop.restart_service(CheckoutLock)

    for {{:pid, id}, pid} <- Process.get(), :ets.lookup(table, {:in, id}) == [] do
      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      after
        5_000 -> throw({:waiter_still_waiting, id})
      end
    end

    queues()
  end

  defp receipt(event, id) do
    receive do
      {:lock, ^event, ^id} -> :ok
    after
      5_000 -> throw({:no_receipt, event, id})
    end
  end

  # Who got a checkout meanwhile, and the queues. The lock answers for its queues only
  # once it has sent the `:acquired` that follows a `:queued` or `:released`, so asking
  # for them first is what makes sure it is here.
  defp settled do
    queues = queues()
    {acquired(), queues}
  end

  # Who got a checkout since the last call, each with how many were inside it then.
  defp acquired do
    receive do
      {:lock, :acquired, id} ->
        inside =
          receive do
            {:running, ^id, inside} -> inside
          after
            5_000 -> :never_ran
          end

        [{id, inside} | acquired()]
    after
      0 -> []
    end
  end

  defp queued?(id), do: Enum.any?(queues(), fn {_, ids} -> id in ids end)

  defp queues do
    for {key, entries} <- CheckoutLock.queues(),
        into: %{},
        do: {Process.get({:key, key}), Enum.map(entries, &elem(&1, 0))}
  end

  # --- model ------------------------------------------------------------------------

  # queues: checkout -> operation ids, holder first. ops: id -> {checkout, kind}.
  # orphans: id -> checkout, holders a restart left running. tainted: ids that may have
  # shared their checkout with an orphan.
  def initial_state, do: %{queues: %{}, ops: %{}, orphans: %{}, tainted: MapSet.new(), next: 1}

  def command(state) do
    queued = for {_, ids} <- state.queues, id <- ids, do: id
    finishable = for({_, [id | _]} <- state.queues, do: id) ++ Map.keys(state.orphans)

    frequency(
      [
        {5,
         {:call, __MODULE__, :request,
          [
            state.next,
            elements(Map.keys(@places)),
            elements([:switch, :action]),
            elements(["main", "feature/tax"])
          ]}},
        {1, {:call, __MODULE__, :restart, []}}
      ] ++
        if(finishable == [],
          do: [],
          else: [{5, {:call, __MODULE__, :finish, [elements(finishable)]}}]
        ) ++
        if(queued ++ Map.keys(state.orphans) == [],
          do: [],
          else: [{2, {:call, __MODULE__, :crash, [elements(queued ++ Map.keys(state.orphans))]}}]
        )
    )
  end

  def precondition(state, {:call, _, :request, [id | _]}),
    do: id >= state.next

  def precondition(state, {:call, _, :finish, [id]}),
    do: holder?(state, id) or Map.has_key?(state.orphans, id)

  def precondition(state, {:call, _, :crash, [id]}),
    do: queued?(state, id) or Map.has_key?(state.orphans, id)

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :request, [id, place, kind, _]}) do
    checkout = @places[place]
    queue = Map.get(state.queues, checkout, [])

    %{
      state
      | queues: Map.put(state.queues, checkout, queue ++ [id]),
        ops: Map.put(state.ops, id, {checkout, kind}),
        next: id + 1
    }
    |> taint_holders(if(queue == [], do: [id], else: []))
  end

  def next_state(state, _result, {:call, _, kind, [id]}) when kind in [:finish, :crash] do
    if Map.has_key?(state.orphans, id) do
      %{state | orphans: Map.delete(state.orphans, id)}
    else
      {checkout, _} = state.ops[id]
      [first | _] = queue = state.queues[checkout]
      rest = List.delete(queue, id)
      state = %{state | queues: put_queue(state.queues, checkout, rest)}

      case rest do
        [next | _] when first == id -> taint_holders(state, [next])
        _ -> state
      end
    end
  end

  def next_state(state, _result, {:call, _, :restart, []}) do
    holders = for {checkout, [id | _]} <- state.queues, into: %{}, do: {id, checkout}

    %{
      state
      | queues: %{},
        orphans: Map.merge(state.orphans, holders),
        tainted: MapSet.union(state.tainted, MapSet.new(Map.keys(holders)))
    }
  end

  def postcondition(state, {:call, _, :request, _} = call, {acquired, queues}),
    do: settled?(state, call, acquired, queues)

  def postcondition(state, {:call, _, :finish, [id]} = call, {done, acquired, queues}) do
    pushed_where_committed? =
      case done do
        {:action, commit, push} -> commit == push or MapSet.member?(state.tainted, id)
        {:switch, _, _} -> true
        _ -> false
      end

    pushed_where_committed? and settled?(state, call, acquired, queues)
  end

  def postcondition(state, {:call, _, :crash, _} = call, {acquired, queues}),
    do: settled?(state, call, acquired, queues)

  def postcondition(_state, {:call, _, :restart, []}, queues), do: queues == %{}

  # The queues are the model's, and whoever got a checkout found only the orphans
  # still running there beside it.
  defp settled?(state, call, acquired, queues) do
    next = next_state(state, nil, call)
    before = holders(state.queues)

    expected =
      for {checkout, [id | _]} <- next.queues, id not in before do
        {id, 1 + Enum.count(next.orphans, fn {_, at} -> at == checkout end)}
      end

    queues == next.queues and Enum.sort(acquired) == Enum.sort(expected)
  end

  defp holders(queues), do: for({_, [id | _]} <- queues, do: id)
  defp holder?(state, id), do: id in holders(state.queues)
  defp queued?(state, id), do: Enum.any?(state.queues, fn {_, ids} -> id in ids end)

  defp put_queue(queues, checkout, []), do: Map.delete(queues, checkout)
  defp put_queue(queues, checkout, queue), do: Map.put(queues, checkout, queue)

  # An operation let into a checkout where an orphan runs may share it with one.
  defp taint_holders(state, ids) do
    shared =
      for id <- ids,
          {checkout, _} = state.ops[id],
          Enum.any?(state.orphans, fn {_, at} -> at == checkout end),
          do: id

    %{state | tainted: MapSet.union(state.tainted, MapSet.new(shared))}
  end
end
