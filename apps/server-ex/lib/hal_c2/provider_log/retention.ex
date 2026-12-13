defmodule HalC2.ProviderLog.Retention do
  @moduledoc """
  Keeps the provider event logs (`HalC2.ProviderLog`) within 14 days and 512 MiB in all.

  Every hour, and when asked with `check/0`, it removes the files older than 14 days, then
  the oldest until the rest fit. A file written since the previous check is a thread's
  current log and is spared; one that has not been written since falls under the limits like
  any other, so a finished thread's log is reclaimed without a restart.

  The writes to the logs run in this process too (`append/2`), so a check and a write never
  overlap: a check cannot remove a file from what it saw before a write to it.
  """
  use GenServer

  require Logger

  @every :timer.hours(1)
  @max_age_s 14 * 24 * 3600
  @max_total 512 * 1024 * 1024

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Runs `write`, which rotates and appends to `path`, between checks, and spares `path` at the
  next one. Returns what `write` returns, and raises what it raises. While retention is not
  running (the MC is starting or stopping) nothing removes files, and `write` runs here.
  """
  def append(path, write) do
    case GenServer.call(__MODULE__, {:append, path, write}, 60_000) do
      {:ok, result} -> result
      {:caught, kind, reason, stacktrace} -> :erlang.raise(kind, reason, stacktrace)
    end
  catch
    :exit, {:noproc, _} -> write.()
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

  # The state is the files written since the last check.
  @impl true
  def init(nil) do
    # Writes wait for init, so this first check cannot remove a file under one.
    run(MapSet.new())
    Process.send_after(self(), :check, @every)
    {:ok, MapSet.new()}
  end

  @impl true
  def handle_call({:append, path, write}, _from, written) do
    reply =
      try do
        {:ok, write.()}
      catch
        kind, reason -> {:caught, kind, reason, __STACKTRACE__}
      end

    {:reply, reply, MapSet.put(written, path)}
  end

  def handle_call(:check, _from, written), do: {:reply, run(written), MapSet.new()}

  @impl true
  def handle_info(:check, written) do
    run(written)
    Process.send_after(self(), :check, @every)
    {:noreply, MapSet.new()}
  end

  # What was written since the last check is spared once; written again, it is spared again.
  defp run(spared) do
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
