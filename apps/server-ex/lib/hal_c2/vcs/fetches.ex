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

  Without this server running (a test that starts only part of an MC) a fetch runs in
  the caller.
  """

  use GenServer

  alias HalC2.Git

  # A remote that never answers holds its slot no longer than this.
  @fetch_timeout 300_000
  @slots 4

  @doc """
  Fetches `remote` for the checkout `cwd`, sharing a fetch already queued or running for
  its repository: `:ok`, `{:error, reason}`, or `:running` when it has not finished
  within `wait` ms (`:infinity` waits it out). The fetch goes on either way. With a
  `:timeout`, the git that finds the repository runs within it, and one that fails or
  runs past it is `{:error, reason}` with nothing fetched.
  """
  def fetch(cwd, remote, wait, opts \\ []) do
    found = if opts[:timeout], do: key(cwd, remote, opts), else: {:ok, key(cwd, remote)}

    with {:ok, key} <- found do
      if server = GenServer.whereis(__MODULE__) do
        try do
          GenServer.call(server, {:fetch, key, cwd}, wait)
        catch
          # A reply that comes after the wait is dropped (the call's alias is gone).
          :exit, {:timeout, _} -> :running
        end
      else
        run(cwd, remote)
      end
    end
  end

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
         do: {:ok, {String.trim(dir), remote}}
  end

  # Background fetches leave `FETCH_HEAD` alone: git writes it without a lock, and one
  # written under a user's `git pull` fails that pull (upstream #26568).
  defp run(cwd, remote) do
    args = ~w(fetch --quiet --no-tags --no-write-fetch-head --) ++ [remote]

    case Git.run(cwd, args, max_bytes: 64 * 1024, timeout: @fetch_timeout) do
      {:ok, %{status: 0}} -> :ok
      {:ok, %{err: err}} -> {:error, String.trim(err)}
      {:error, reason} -> {:error, reason}
    end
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
       run: opts[:run] || (&run/2),
       # key => %{phase: :queued | :running | :claimed, cwd:, waiters: [from], ref:}
       entries: %{},
       # Queued keys, oldest first.
       queue: []
     }}
  end

  @impl true
  def handle_call({:fetch, key, cwd}, from, state) do
    state = ensure(state, key, cwd)
    {:noreply, start_next(add_waiter(state, key, from))}
  end

  def handle_call({:enqueue, key, cwd}, _from, state) do
    {:reply, :ok, start_next(ensure(state, key, cwd))}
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

  defp ensure(state, key, cwd) do
    if Map.has_key?(state.entries, key) do
      state
    else
      entry = %{phase: :queued, cwd: cwd, waiters: [], ref: nil}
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
    for waiter <- Enum.reverse(state.entries[key].waiters) do
      case waiter do
        {:claim, from} -> GenServer.reply(from, :none)
        from -> GenServer.reply(from, result)
      end
    end

    %{state | entries: Map.delete(state.entries, key)}
  end

  defp start_next(%{queue: [key | rest]} = state) do
    if running(state) < (state.slots || Application.get_env(:hal_c2, :vcs_fetch_slots, @slots)) do
      %{cwd: cwd} = entry = state.entries[key]
      {_repository, remote} = key
      run = state.run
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
