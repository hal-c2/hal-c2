defmodule HalC2.Vcs.Fetches do
  @moduledoc """
  The background fetches that keep branch status's behind counts current, one per
  repository and remote however many checkouts and callers ask for it, a few at a time.

  A caller waits on a fetch for as long as it says (`fetch/3`): branch status waits a
  few seconds and then answers from the refs it already has, while the fetch goes on
  (upstream #22107). A pull claims its repository's queued fetch and starts at once
  rather than waiting behind other repositories' fetches, since its own fetch does that
  work; a fetch of its repository already running it waits for, as that fetch holds the
  remote-tracking refs' locks (`claim/2`, `release/3`, upstream #30059).

  A remote that fails to fetch is retried less and less often: the timed fetches of its
  repository (`:tick`) wait 30 s after the first failure, doubling up to 15 minutes, and
  never less than the configured interval. A fetch someone asks for runs whatever that
  says, and the first fetch or pull that succeeds ends it. A failure is remembered by
  repository and remote, so every checkout of it waits; one older than twice the longest
  wait is dropped when another fetch fails.

  Without this server running (a test that starts only part of an MC) a fetch runs in
  the caller.
  """

  use GenServer

  alias HalC2.Git

  # A remote that never answers holds its slot no longer than this.
  @fetch_timeout 300_000
  @slots 4

  @first_retry 30_000
  @longest_retry 900_000

  @doc """
  Fetches `remote` for the checkout `cwd`, sharing a fetch already queued or running for
  its repository: `:ok`, `{:error, reason}` (a sentence saying what to check), or
  `:running` when it has not finished within `wait` ms (`:infinity` waits it out). The
  fetch goes on either way. With a `:timeout`, the git that finds the repository runs
  within it, and one that fails or runs past it is `{:error, reason}` with nothing fetched.

  `tick: {at, interval}` is a timed fetch, due at `at` (`HalC2.Vcs.now/0`) and each
  `interval` ms: `:held` with nothing fetched while the remote's failures are waited out.
  """
  def fetch(cwd, remote, wait, opts \\ []) do
    found =
      if opts[:timeout],
        do: key(cwd, remote, Keyword.take(opts, [:timeout])),
        else: {:ok, key(cwd, remote)}

    with {:ok, key} <- found do
      if server = GenServer.whereis(__MODULE__) do
        try do
          GenServer.call(server, fetch_message(key, cwd, opts[:tick]), wait)
        catch
          # A reply that comes after the wait is dropped (the call's alias is gone).
          :exit, {:timeout, _} -> :running
        end
      else
        run(cwd, remote)
      end
    end
  end

  defp fetch_message(key, cwd, nil), do: {:fetch, key, cwd}
  defp fetch_message(key, cwd, tick), do: {:fetch, key, cwd, tick}

  @doc "Queues a fetch of `remote` for `cwd` without waiting on it."
  def enqueue(cwd, remote) do
    if server = GenServer.whereis(__MODULE__),
      do: GenServer.call(server, {:enqueue, key(cwd, remote), cwd}),
      else: :ok
  end

  @doc """
  Before a pull of `remote` in `cwd`: `:claimed` when a fetch of its repository was
  queued, which the pull now stands in for and must `release/3`; otherwise `:none`,
  once a fetch already running for it has finished.
  """
  def claim(cwd, remote) do
    if server = GenServer.whereis(__MODULE__),
      do: GenServer.call(server, {:claim, key(cwd, remote), self()}, :infinity),
      else: :none
  end

  @doc """
  A pull that claimed a fetch is done. `fetched?` says whether it fetched the whole remote
  (its waiters are answered); otherwise the claimed fetch is queued again.
  """
  def release(cwd, remote, fetched?) do
    if server = GenServer.whereis(__MODULE__),
      do: GenServer.cast(server, {:release, key(cwd, remote), fetched?})

    :ok
  end

  @doc """
  A pull that claimed nothing fetched the whole of `remote`: the remote answers again.
  """
  def fetched(cwd, remote) do
    if server = GenServer.whereis(__MODULE__),
      do: GenServer.cast(server, {:fetched, key(cwd, remote)})

    :ok
  end

  @doc "What is queued, running and claimed, by key: for tests and diagnostics."
  def phases, do: GenServer.call(__MODULE__, :phases)

  @doc "The key fetches of `remote` for `cwd` share: its repository's common git dir."
  def key(cwd, remote) do
    case key(cwd, remote, []) do
      {:ok, key} -> key
      _ -> {Path.expand(cwd), remote}
    end
  end

  defp key(cwd, remote, opts) do
    with {:ok, dir} <- Git.ok(cwd, ~w(rev-parse --path-format=absolute --git-common-dir), opts),
         do: {:ok, {Git.path(dir), remote}}
  end

  # Background fetches leave `FETCH_HEAD` alone: git writes it without a lock, and one
  # written under a user's `git pull` fails that pull (upstream #26568). Unattended: a
  # remote that wants a password fails rather than asking on the MC's machine.
  defp run(cwd, remote) do
    args = ~w(fetch --quiet --no-tags --no-write-fetch-head --) ++ [remote]

    opts = [max_bytes: 64 * 1024, timeout: @fetch_timeout, unattended: true]

    case Git.run(cwd, args, opts) do
      {:ok, %{status: 0}} -> :ok
      {:ok, %{err: err}} -> {:error, failure(err)}
      {:error, reason} -> {:error, reason}
    end
  end

  @failures [
    {~r/cannot lock ref|Unable to create '[^']*\.lock'/i,
     "Git could not update a local reference. Another Git operation or a stale lock may be " <>
       "blocking the fetch; check the repository on the server, then retry."},
    {~r/authentication failed|could not read (username|password)|unable to get password|permission denied \(publickey/i,
     "Git could not authenticate with the remote. Check Git credentials or SSH access on " <>
       "the server, then retry."},
    {~r/could not resolve host|failed to connect to|ssh: connect to host .*(connection (timed out|refused)|network is unreachable|no route to host)/i,
     "Git could not reach the remote. Check the server's network connection and remote " <>
       "host, then retry."},
    {~r/repository not found|repository .+ not found|does not appear to be a git repository/i,
     "Git could not access the remote repository. Check the remote URL and repository " <>
       "permissions on the server."}
  ]

  @doc """
  What to check after a fetch that printed `err`, in one sentence or two of the MC's own:
  git's words can hold the remote's address, with the credentials in it.
  """
  def failure(err) do
    Enum.find_value(@failures, "Git could not fetch from the remote.", fn {pattern, sentence} ->
      err =~ pattern && sentence
    end)
  end

  # --- server ---------------------------------------------------------------------------

  @doc """
  Options: `:slots` (fetches running at once, else `:vcs_fetch_slots` or #{@slots}) and
  `:run` (`fn cwd, remote -> :ok | {:error, reason} end`, the fetch itself).
  """
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    {:ok,
     %{
       slots: opts[:slots],
       # Nil for `run/2`: a capture of it held here would outlive an upgrade.
       run: opts[:run],
       # key => %{phase: :queued | :running | :claimed, cwd:, waiters: [from], ref:, due:}
       entries: %{},
       # The remotes whose last fetch failed: key => %{count:, due:, at:}, how many in a
       # row, when the last one was due and when it failed.
       failed: %{},
       # Queued keys, oldest first.
       queue: []
     }}
  end

  @impl true
  def handle_call({:fetch, key, cwd}, from, state) do
    state = ensure(state, key, cwd, now())
    {:noreply, start_next(add_waiter(state, key, from))}
  end

  def handle_call({:fetch, key, cwd, {at, interval}}, from, state) do
    if not Map.has_key?(state.entries, key) and held?(state.failed[key], at, interval) do
      {:reply, :held, state}
    else
      state = ensure(state, key, cwd, at)
      {:noreply, start_next(add_waiter(state, key, from))}
    end
  end

  def handle_call({:enqueue, key, cwd}, _from, state) do
    {:reply, :ok, start_next(ensure(state, key, cwd, now()))}
  end

  def handle_call({:claim, key, pull}, from, state) do
    case state.entries[key] do
      nil ->
        {:reply, :none, state}

      %{phase: :queued} = entry ->
        ref = Process.monitor(pull)
        entry = %{entry | phase: :claimed, ref: ref}

        {:reply, :claimed,
         %{state | entries: Map.put(state.entries, key, entry), queue: state.queue -- [key]}}

      # Running, or claimed by another pull: this one waits for it.
      _ ->
        {:noreply, add_waiter(state, key, {:claim, from})}
    end
  end

  def handle_call(:phases, _from, state) do
    {:reply, Map.new(state.entries, fn {key, entry} -> {key, entry.phase} end), state}
  end

  @impl true
  def handle_cast({:release, key, fetched?}, state) do
    case state.entries[key] do
      %{phase: :claimed, ref: ref} ->
        Process.demonitor(ref, [:flush])
        {:noreply, released(state, key, fetched?)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_cast({:fetched, key}, state),
    do: {:noreply, %{state | failed: Map.delete(state.failed, key)}}

  # From before failures were remembered. The fetch was held as a capture of the old
  # code's `run/2`, which a second upgrade would purge.
  @impl true
  def code_change(_old, state, _extra) do
    own? = is_function(state.run) and Function.info(state.run, :module) == {:module, __MODULE__}
    state = if own?, do: %{state | run: nil}, else: state
    {:ok, Map.put_new(state, :failed, %{})}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Enum.find(state.entries, fn {_key, entry} -> entry.ref == ref end) do
      {key, %{phase: :running}} ->
        result =
          case reason do
            {:fetched, result} -> result
            other -> {:error, "the fetch stopped: #{inspect(other)}"}
          end

        {:noreply, start_next(finish(state, key, result))}

      # The pull that claimed it is gone without saying: the fetch is still owed.
      {key, %{phase: :claimed}} ->
        {:noreply, released(state, key, false)}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp ensure(state, key, cwd, due) do
    if Map.has_key?(state.entries, key) do
      state
    else
      entry = %{phase: :queued, cwd: cwd, waiters: [], ref: nil, due: due}
      %{state | entries: Map.put(state.entries, key, entry), queue: state.queue ++ [key]}
    end
  end

  defp add_waiter(state, key, from),
    do: update_in(state.entries[key].waiters, &[from | &1])

  defp released(state, key, true), do: finish(state, key, :ok)

  # Queued again ahead of the rest: it was due before them.
  defp released(state, key, false) do
    entry = %{state.entries[key] | phase: :queued, ref: nil}
    start_next(%{state | entries: Map.put(state.entries, key, entry), queue: [key | state.queue]})
  end

  defp finish(state, key, result) do
    # An entry queued before an upgrade does not say when it was due. The time it failed
    # is read before anyone hears of it.
    due = state.entries[key][:due] || now()
    failed = failed(state, key, due, result)

    for waiter <- Enum.reverse(state.entries[key].waiters) do
      case waiter do
        {:claim, from} -> GenServer.reply(from, :none)
        from -> GenServer.reply(from, result)
      end
    end

    %{state | entries: Map.delete(state.entries, key), failed: failed}
  end

  defp failed(state, key, _due, :ok), do: Map.delete(state.failed, key)

  defp failed(state, key, due, _error) do
    now = now()
    count = if(last = state.failed[key], do: last.count, else: 0) + 1

    state.failed
    |> Map.filter(fn {_key, failure} -> now - failure.at < 2 * @longest_retry end)
    |> Map.put(key, %{count: count, due: due, at: now})
  end

  # Counted from when the failed fetch was due, so the first tick after the wait is the
  # one that retries; one that took longer than a tick to fail, from the tick before that.
  defp held?(nil, _at, _interval), do: false

  defp held?(failure, at, interval) do
    doubled = @first_retry * Integer.pow(2, min(failure.count - 1, 10))
    wait = doubled |> min(@longest_retry) |> max(interval)
    at - max(failure.due, failure.at - interval) < wait
  end

  defp now, do: HalC2.Vcs.now()

  defp start_next(%{queue: [key | rest]} = state) do
    if running(state) < (state.slots || Application.get_env(:hal_c2, :vcs_fetch_slots, @slots)) do
      %{cwd: cwd} = entry = state.entries[key]
      {_repository, remote} = key
      run = state.run || (&run/2)
      {_pid, ref} = spawn_monitor(fn -> exit({:fetched, run.(cwd, remote)}) end)
      entry = %{entry | phase: :running, ref: ref}
      start_next(%{state | entries: Map.put(state.entries, key, entry), queue: rest})
    else
      state
    end
  end

  defp start_next(state), do: state

  defp running(state), do: Enum.count(state.entries, fn {_, entry} -> entry.phase == :running end)
end
