defmodule HalC2.ProviderLog.Retention do
  @moduledoc """
  Keeps the provider event logs (`HalC2.ProviderLog`) within 14 days and 512 MiB in all.

  Every hour, and when asked with `check/0`, it removes the files older than 14 days, then
  the oldest until the rest fit. A file written since the previous check, or within the
  last hour, is a thread's current log and is spared; one that has not been written since
  falls under the limits like any other, so a finished thread's log is reclaimed without a
  restart.

  Writes never wait on the service and never call it. A write runs inside `writing/2`, which
  counts it in for its file in a public table, `{path, writers, writes}`, and out again
  after. The table belongs to the supervisor that starts the service (`start_link/1` runs
  there), so a restarted service, its first check included, sees the writes under way and
  those made while it was down. A check removes a file only once it has claimed it: an
  atomic swap from no writers and no writes since the check began to
  `{:removing, check_pid}`, held across one `File.rm/1`. A write that finds its file claimed
  yields until the claim is gone, which is one unlink of a file in the folder it is about to
  write in, or until the claiming process has died; it then writes a fresh file. So no check
  removes a file being written.

  Before removing a claimed file, the check also looks at it again: one whose size, time or
  inode moved since the check listed it stays. That covers the one write the table cannot
  count, which began before the table existed (while the MC starts).
  """
  use GenServer

  require Logger

  @table __MODULE__
  @every :timer.hours(1)
  @max_age_s 14 * 24 * 3600
  @max_total 512 * 1024 * 1024

  @doc """
  Starts the service, whose first check runs before this returns. `before_removal: fun`
  runs in that check between its plan and its removals; `removing: fun` runs with each
  path the check has claimed, just before it removes it. A test's write lands there.

  Runs in the supervisor, which owns the writers' table and so keeps it across restarts.
  """
  def start_link(opts) do
    if :ets.whereis(@table) == :undefined,
      do: :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])

    hooks = {Keyword.get(opts, :before_removal), Keyword.get(opts, :removing)}
    GenServer.start_link(__MODULE__, hooks, name: __MODULE__)
  end

  @doc """
  Runs `fun`, which writes `path`, counted in as one of its writers, and returns its
  result. No check removes `path` while `fun` runs, nor `path` written since that check
  began. Never calls the service: when the table is not there (the MC is starting or
  stopping, and nothing removes files) `fun` runs uncounted.
  """
  def writing(path, fun) do
    counted = count_in(path)

    try do
      fun.()
    after
      if counted, do: count_out(path)
    end
  end

  defp count_in(path) do
    :ets.update_counter(@table, path, [{2, 1}, {3, 1}], {path, 0, 0})
    true
  rescue
    # Not a count: a check holds the file, or the table is gone.
    ArgumentError -> claimed(path)
  end

  defp claimed(path) do
    case :ets.lookup(@table, path) do
      [{^path, {:removing, check}, writes} = claim] ->
        if Process.alive?(check) do
          :erlang.yield()
        else
          # The check died holding it: its removal is never coming.
          :ets.select_replace(@table, [{claim, [], [{{path, 0, writes}}]}])
        end

        count_in(path)

      _released ->
        count_in(path)
    end
  rescue
    ArgumentError -> false
  end

  defp count_out(path) do
    :ets.update_counter(@table, path, {2, -1})
  rescue
    # The table went, and the one there now never counted this write.
    ArgumentError -> :ok
  end

  @doc "Checks the logs now; returns the files removed."
  def check, do: GenServer.call(__MODULE__, :check, 60_000)

  @doc """
  Which of `files` (`{path, modified_s, size}`) to remove at `now_s`: those older than the
  age limit, then the oldest until the rest fit in `max_total`, never one in `spared`.
  """
  def plan(files, now_s, spared, max_age_s \\ @max_age_s, max_total \\ @max_total) do
    {old, kept} =
      Enum.split_with(files, fn {path, modified, _size} ->
        not MapSet.member?(spared, path) and now_s - modified > max_age_s
      end)

    total = kept |> Enum.map(&elem(&1, 2)) |> Enum.sum()

    {excess, _total} =
      kept
      |> Enum.reject(fn {path, _, _} -> MapSet.member?(spared, path) end)
      |> Enum.sort_by(fn {path, modified, _} -> {modified, path} end)
      |> Enum.reduce({[], total}, fn {path, _, size}, {removed, total} ->
        if total > max_total, do: {[path | removed], total - size}, else: {removed, total}
      end)

    Enum.map(old, &elem(&1, 0)) ++ Enum.reverse(excess)
  end

  @impl true
  def init({before_removal, removing}) do
    # Only this service claims files: whatever is claimed now, an earlier one died holding.
    :ets.select_replace(@table, [
      {{:"$1", {:removing, :_}, :"$2"}, [], [{{:"$1", 0, :"$2"}}]}
    ])

    sweep(before_removal || fn -> :ok end, removing)
    Process.send_after(self(), :check, @every)
    {:ok, nil}
  end

  @impl true
  def handle_call(:check, _from, state), do: {:reply, sweep(), state}

  @impl true
  def handle_info(:check, state) do
    sweep()
    Process.send_after(self(), :check, @every)
    {:noreply, state}
  end

  @doc false
  # One check, run by the service. `before_removal` runs between the plan and the removals,
  # `removing` with each claimed path just before it is removed: a test's write lands there.
  def sweep(before_removal \\ fn -> :ok end, removing \\ nil) do
    # What was written up to now is spared this once; written again, it is spared again.
    noted = :ets.select(@table, [{{:"$1", :_, :"$2"}, [{:>, :"$2", 0}], [{{:"$1", :"$2"}}]}])
    now = System.os_time(:second)
    listed = listing()

    spared =
      for({path, modified, _size, _inode} <- listed, modified >= now - div(@every, 1000)) do
        path
      end
      |> MapSet.new()
      |> MapSet.union(MapSet.new(noted, &elem(&1, 0)))

    candidates = plan(Enum.map(listed, &Tuple.delete_at(&1, 3)), now, spared)
    before_removal.()
    removed = Enum.filter(candidates, &remove(&1, listed, removing || fn _path -> :ok end))
    Enum.each(noted, fn {path, seen} -> forget(path, seen) end)
    removed
  end

  defp forget(path, seen) do
    :ets.update_counter(@table, path, {3, -seen})
  rescue
    ArgumentError -> :ok
  end

  # Removes `path` if no write is under way and none came since the check began or since it
  # was listed. Writers wait out the claim, so none starts between the look and the removal.
  defp remove(path, listed, removing) do
    {^path, modified, size, inode} = List.keyfind(listed, path, 0)

    claim(path) and
      try do
        if match?({:ok, %{mtime: ^modified, size: ^size, inode: ^inode}}, stat(path)) do
          removing.(path)
          File.rm(path) == :ok
        else
          false
        end
      after
        :ets.delete(@table, path)
      end
  end

  defp claim(path) do
    claim = {:removing, self()}

    :ets.insert_new(@table, {path, claim, 0}) or
      :ets.select_replace(@table, [{{path, 0, 0}, [], [{{path, {:const, claim}, 0}}]}]) == 1
  rescue
    ArgumentError -> false
  end

  defp stat(path), do: File.stat(path, time: :posix)

  defp listing do
    dir = HalC2.ProviderLog.dir()

    for name <- File.ls!(dir),
        String.starts_with?(name, "events."),
        path = Path.join(dir, name),
        {:ok, %{type: :regular, mtime: mtime, size: size, inode: inode}} <- [stat(path)],
        do: {path, mtime, size, inode}
  rescue
    error in File.Error ->
      if error.reason != :enoent,
        do: Logger.warning("Failed to check the provider logs: #{Exception.message(error)}")

      []
  end
end
