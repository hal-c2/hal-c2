defmodule HalC2.Vcs.UntrackedFailures do
  @moduledoc """
  Checkouts whose untracked files failed to list one by one (`git status
  --untracked-files=all` printed past its limit or ran past its time), so status reads
  do not walk the whole untracked tree again on every refresh (upstream #34460).

  `HalC2.Vcs` remembers such a failure with the untracked roots git showed when it
  listed them collapsed (`--untracked-files=normal`), and with the markers of other MCs'
  directories found then (`HalC2.Workspace.other_markers/2`), which only another walk of
  the tree would find again. Until the retry time it reads
  status collapsed; other roots list again at once, and a listing that works forgets the
  failure. The markers are for the retry too (`markers/1`), which finds none itself when it
  runs past its time. The retry waits a minute, doubling up to 30 minutes. At most
  `@max_entries` checkouts are remembered, the soonest to retry dropped first.

  Status reads are a hot path, so reading the memory sends no message: `held/2` and the
  check in `listed/1` read this server's protected ETS table directly. Only changes go
  through the server, its one writer.

  Without this server running (a test that starts only part of an MC) nothing is
  remembered and every read lists.
  """

  use GenServer

  @first_delay 60_000
  @max_delay 30 * 60_000
  @max_entries 256

  @doc """
  What is remembered for `cwd` while its listing waits to be retried at `now`: `{roots,
  markers}`, or nil.
  """
  def held(cwd, now) do
    case lookup(cwd) do
      {:ok, {_found, retry_at, _delay}} when now >= retry_at -> nil
      {:ok, {found, _retry_at, _delay}} -> found
      :none -> nil
    end
  end

  @doc "The markers remembered with `cwd`'s last failure, its retry time come or not."
  def markers(cwd) do
    case lookup(cwd) do
      {:ok, {{_roots, markers}, _retry_at, _delay}} -> markers
      :none -> []
    end
  end

  @doc """
  Listing `cwd`'s untracked files failed at `now`; git showed these collapsed `roots`, with
  what is in the other MCs' directories that have `markers` left out.
  """
  def failed(cwd, roots, markers, now), do: call({:failed, cwd, {Enum.sort(roots), markers}, now})

  @doc "Listing `cwd`'s untracked files worked: its failure is forgotten."
  def listed(cwd) do
    # Most checkouts never failed: they cost a table read, not a call.
    if lookup(cwd) == :none, do: :ok, else: call({:listed, cwd})
  end

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # The table is gone while the server is down or restarting: nothing is remembered. Nor is
  # it by a row from before the markers were, `{cwd, roots, retry_at, delay}`, as an upgrade
  # in place keeps the table. Forgetting those in `code_change/3` would leave some: status
  # reads the table while the server is suspended for the upgrade, and a failure the old code
  # sent it then is remembered after.
  defp lookup(cwd) do
    case :ets.lookup(__MODULE__, cwd) do
      [{^cwd, {_roots, _markers} = found, retry_at, delay}] -> {:ok, {found, retry_at, delay}}
      _ -> :none
    end
  rescue
    ArgumentError -> :none
  end

  defp call(message) do
    if server = GenServer.whereis(__MODULE__),
      do: GenServer.call(server, message),
      else: :ok
  end

  # --- the memory, rows of {cwd, found, retry_at, delay} -------------------------------

  defp remember(cwd, found, now) do
    delay =
      case lookup(cwd) do
        {:ok, {_found, _retry_at, delay}} -> min(delay * 2, @max_delay)
        :none -> @first_delay
      end

    :ets.insert(__MODULE__, {cwd, found, now + delay, delay})
    bound()
  end

  defp bound do
    if :ets.info(__MODULE__, :size) > @max_entries do
      {cwd, _retry_at} =
        :ets.foldl(
          fn {cwd, _found, at, _delay}, {_, soonest} = acc ->
            if at < soonest, do: {cwd, at}, else: acc
          end,
          {nil, :infinity},
          __MODULE__
        )

      :ets.delete(__MODULE__, cwd)
    end
  end

  @impl true
  def init(nil) do
    :ets.new(__MODULE__, [:named_table, :protected, :set, read_concurrency: true])
    {:ok, nil}
  end

  @impl true
  def handle_call({:failed, cwd, found, now}, _from, state) do
    remember(cwd, found, now)
    {:reply, :ok, state}
  end

  def handle_call({:listed, cwd}, _from, state) do
    :ets.delete(__MODULE__, cwd)
    {:reply, :ok, state}
  end
end
