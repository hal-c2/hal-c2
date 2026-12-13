defmodule HalC2.ProviderLog.Retention do
  @moduledoc """
  Keeps the provider event logs (`HalC2.ProviderLog`) within 14 days and 512 MiB in all.

  Every hour, and when asked with `check/0`, it removes the files older than 14 days, then
  the oldest until the rest fit. A file written since the previous check, or within the
  last hour (which a restart does not forget), is a thread's current log and is spared; one
  that has not been written since falls under the limits like any other, so a finished
  thread's log is reclaimed without a restart.

  Writes never wait on it: a write notes its file in a public table (`written/1`) before it
  touches it. Just before it removes a file, a check looks again, from no state of its own:
  a file noted since the check began, or whose size, time or inode moved since the check
  listed it, is being written and stays. That holds for the first check of a restarted
  service too, while writes go on without it. What remains is the instant between that
  last look and the removal: a line appended then is lost with a file being removed for its
  age or size anyway, and the next write starts the file again.
  """
  use GenServer

  require Logger

  @table __MODULE__
  @every :timer.hours(1)
  @max_age_s 14 * 24 * 3600
  @max_total 512 * 1024 * 1024

  @doc """
  Starts the service, whose first check runs before this returns. `before_removal: fun`
  runs in that check between its plan and its removals, where a write is most exposed.
  """
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, Keyword.get(opts, :before_removal), name: __MODULE__)

  @doc """
  Notes that `path` is about to be written, so no check under way or next removes it. Call it
  before the write. Never blocks, and does nothing while retention is not running (the MC
  is starting or stopping), when nothing removes files.
  """
  def written(path) do
    :ets.insert(@table, {path, :erlang.unique_integer()})
    :ok
  rescue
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
  def init(before_removal) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    sweep(before_removal || fn -> :ok end)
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
  # One check, run by the service, which owns the table. `before_removal` runs between the
  # plan and the removals: a test's write lands there.
  def sweep(before_removal \\ fn -> :ok end) do
    # What was noted up to now is spared this once; noted again, it is spared again.
    noted = :ets.tab2list(@table)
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
    removed = Enum.filter(candidates, &remove(&1, listed))
    Enum.each(noted, &:ets.delete_object(@table, &1))
    removed
  end

  # A file noted since the check began, or changed since it was listed, is being written.
  defp remove(path, listed) do
    {^path, modified, size, inode} = List.keyfind(listed, path, 0)

    not :ets.member(@table, path) and
      match?({:ok, %{mtime: ^modified, size: ^size, inode: ^inode}}, stat(path)) and
      File.rm(path) == :ok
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
