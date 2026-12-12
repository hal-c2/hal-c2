defmodule HalC2.ProviderLog.Retention do
  @moduledoc """
  Keeps the provider event logs (`HalC2.ProviderLog`) within 14 days and 512 MiB in all.

  Every hour, and when asked with `check/0`, it removes the files older than 14 days, then
  the oldest until the rest fit. A file written since the previous check is a thread's
  current log and is spared; one that has not been written since falls under the limits like
  any other, so a finished thread's log is reclaimed without a restart.
  """
  use GenServer

  require Logger

  @table __MODULE__
  @every :timer.hours(1)
  @max_age_s 14 * 24 * 3600
  @max_total 512 * 1024 * 1024

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Notes that `path` was written, so the next check spares it."
  def written(path) do
    :ets.insert(@table, {path})
    :ok
  rescue
    # Not running (the MC is starting or stopping): nothing to spare it from.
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
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    # The first check is done before anything is written, so it cannot miss a write.
    run()
    Process.send_after(self(), :check, @every)
    {:ok, nil}
  end

  @impl true
  def handle_call(:check, _from, state), do: {:reply, run(), state}

  @impl true
  def handle_info(:check, state) do
    run()
    Process.send_after(self(), :check, @every)
    {:noreply, state}
  end

  defp run do
    # What was written up to now is spared once; written again, it is spared again.
    spared = @table |> :ets.tab2list() |> MapSet.new(&elem(&1, 0))
    :ets.delete_all_objects(@table)
    dir = HalC2.ProviderLog.dir()

    files =
      for name <- File.ls!(dir),
          String.starts_with?(name, "events."),
          path = Path.join(dir, name),
          {:ok, %{type: :regular, mtime: mtime, size: size}} <- [File.stat(path, time: :posix)],
          do: {path, mtime, size}

    removed = plan(files, System.os_time(:second), spared)
    Enum.each(removed, &File.rm/1)
    removed
  rescue
    error in File.Error ->
      if error.reason != :enoent,
        do: Logger.warning("Failed to check the provider logs: #{Exception.message(error)}")

      []
  end
end
