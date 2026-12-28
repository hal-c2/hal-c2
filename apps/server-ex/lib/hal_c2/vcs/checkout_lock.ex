defmodule HalC2.Vcs.CheckoutLock do
  @moduledoc """
  One git operation at a time in a checkout, first come first served: a git action
  (`HalC2.GitActions`, from staging through its generated message to the push and pull
  request) and anything that moves the checkout's branch or HEAD (`vcs.switchRef`,
  `vcs.pull`, a pull request checked out in place) wait for each other, so a commit
  never lands on, or pushes, a branch another client switched to meanwhile (upstream
  #24473). A checkout is its worktree root: two paths into one share it.

  What a repository's checkouts share, its branches and remotes, has a queue of its own
  (`repository/3`): a pull request's checkout picks a branch no one has, fetches into it
  and records whose it is, and the next one there, from whichever worktree, picks after.
  An operation that needs both takes its checkout first.

  A holder or waiter that dies leaves the queue. A restart of this server forgets the
  queue: its waiters' calls exit, and only what comes after is ordered. Without this
  server running (a test that starts only part of an MC) the work runs at once.

  Each step is a receipt, `[:hal_c2, :vcs, :checkout_lock]` telemetry with
  `%{event: :queued | :acquired | :released | :left, key:, op:, pid:}` metadata (`:left`:
  a waiter went before its turn), sent from this server in the order it happened.
  """

  use GenServer

  alias HalC2.Git

  @event [:hal_c2, :vcs, :checkout_lock]

  @doc "The telemetry event each queue step is sent as."
  def event, do: @event

  @doc """
  Runs `fun` once the checkout at `cwd` is this caller's, and returns what it returns.
  `op` names the operation in receipts. A caller already holding the checkout runs it at once.
  """
  def run(cwd, op, fun), do: hold(key(cwd), op, fun)

  @doc "`run/3` for the repository `cwd` is a checkout of, all of its worktrees together."
  def repository(cwd, op, fun), do: hold(repository_key(cwd), op, fun)

  defp hold(key, op, fun) do
    held = Process.get(__MODULE__, MapSet.new())
    server = GenServer.whereis(__MODULE__)

    if server == nil or MapSet.member?(held, key) do
      fun.()
    else
      :ok = GenServer.call(server, {:acquire, key, op}, :infinity)
      Process.put(__MODULE__, MapSet.put(held, key))

      try do
        fun.()
      after
        Process.put(__MODULE__, held)
        GenServer.cast(server, {:release, key, self()})
      end
    end
  end

  @doc "The checkout `cwd` is in: its worktree root as git resolves it, else the expanded path."
  def key(cwd) do
    case Git.ok(cwd, ~w(rev-parse --show-toplevel)) do
      {:ok, root} when root != "" -> Git.path(root)
      _ -> Path.expand(cwd)
    end
  end

  @doc "The repository `cwd` is in: the git directory its worktrees share, else the expanded path."
  def repository_key(cwd) do
    case Git.ok(cwd, ~w(rev-parse --path-format=absolute --git-common-dir)) do
      {:ok, dir} when dir != "" -> Git.path(dir)
      _ -> Path.expand(cwd)
    end
  end

  @doc "Each checkout's and repository's queue, holder first, as `[{op, pid}]`: for tests and diagnostics."
  def queues, do: GenServer.call(__MODULE__, :queues)

  # --- server ---------------------------------------------------------------------------

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts), do: {:ok, %{}}

  # The state is each key's queue, the holder first: `%{pid, ref, op}` entries.
  @impl true
  def handle_call({:acquire, key, op}, {pid, _} = from, queues) do
    entry = %{pid: pid, ref: Process.monitor(pid), op: op}
    queue = Map.get(queues, key, [])
    receipt(:queued, key, entry)

    if queue == [] do
      receipt(:acquired, key, entry)
      {:reply, :ok, Map.put(queues, key, [entry])}
    else
      {:noreply, Map.put(queues, key, queue ++ [Map.put(entry, :from, from)])}
    end
  end

  def handle_call(:queues, _from, queues) do
    {:reply, Map.new(queues, fn {key, queue} -> {key, Enum.map(queue, &{&1.op, &1.pid})} end),
     queues}
  end

  @impl true
  def handle_cast({:release, key, pid}, queues) do
    {:noreply, leave(queues, key, &(&1.pid == pid))}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, queues) do
    case Enum.find(queues, fn {_key, queue} -> Enum.any?(queue, &(&1.ref == ref)) end) do
      {key, _} -> {:noreply, leave(queues, key, &(&1.ref == ref))}
      nil -> {:noreply, queues}
    end
  end

  def handle_info(_other, queues), do: {:noreply, queues}

  # Takes the entry `match?` finds out of `key`'s queue; when it was the holder, the
  # next in line gets it.
  defp leave(queues, key, match?) do
    case Enum.split_with(Map.get(queues, key, []), match?) do
      {[], _} ->
        queues

      {[gone | _], rest} ->
        Process.demonitor(gone.ref, [:flush])
        holder? = hd(queues[key]) == gone
        receipt(if(holder?, do: :released, else: :left), key, gone)

        case rest do
          [] ->
            Map.delete(queues, key)

          [next | _] when holder? ->
            GenServer.reply(next.from, :ok)
            receipt(:acquired, key, next)
            Map.put(queues, key, rest)

          _ ->
            Map.put(queues, key, rest)
        end
    end
  end

  defp receipt(event, key, entry),
    do: :telemetry.execute(@event, %{}, %{event: event, key: key, op: entry.op, pid: entry.pid})
end
