defmodule HalC2.HomeLock do
  @moduledoc """
  One MC per HAL-C2 home. Two MCs on the same files share a database and a node name,
  so a peer's connection flips between them and each undoes the other's work. Boot
  takes `<data dir>/mc.lock` before anything else opens a file there, and holds it
  until the OS process ends.

  The lock is an SQLite exclusive transaction that is never committed: the operating
  system drops it with the process, however that ends, so a crashed MC leaves nothing
  stale behind. It is a file of its own, so tools reading `hal-c2.sqlite` while the
  MC runs are not blocked.
  """
  require Logger
  alias Exqlite.Sqlite3

  # How long a waiting MC sleeps between attempts.
  @retry_ms 1_000

  @doc "The lock file of the HAL-C2 home whose data directory is `data_dir`."
  def path(data_dir \\ HalC2.Paths.data_dir()), do: Path.join(data_dir, "mc.lock")

  @doc """
  Takes the home's lock for this OS process: `:ok`, or `{:error, :held}` when
  another process holds it. With `wait: true` it waits for the lock to be let go
  instead, as the background service does: it takes over once the MC holding the
  files (the desktop app's own) stops.
  """
  def acquire(opts \\ []) do
    path = Keyword.get(opts, :path, path())
    wait = Keyword.get(opts, :wait, false)

    case if(held?(path), do: :mine, else: try_lock(path)) do
      :mine ->
        :ok

      {:ok, db} ->
        # Held for the life of the node: the term keeps the connection from being
        # collected, and with it the lock.
        HalC2.PersistentTerm.put({__MODULE__, path}, db)
        :ok

      :held when wait ->
        waiting(path)
        wait_for(path)

      :held ->
        {:error, :held}
    end
  end

  @doc """
  Runs `fun` holding the home's lock and lets it go after, as a tool that must have
  the home to itself does (`HalC2.Doctor`): `{:error, :held}` while an MC holds it,
  this node included.
  """
  # The lock's path is the home's, from this MC's configuration or the operator's command.
  # sobelow_skip ["Traversal.FileModule"]
  def with_lock(path \\ path(), fun) do
    File.mkdir_p!(Path.dirname(path))

    case if(held?(path), do: :held, else: try_lock(path)) do
      {:ok, db} ->
        try do
          fun.()
        after
          # Closing the connection rolls the transaction back, which lets go of the lock.
          Sqlite3.close(db)
        end

      :held ->
        {:error, :held}
    end
  end

  @doc """
  Whether an MC, this node included, has the lock at `path`, for a command that only
  asks. It reads the file and never takes the lock, so an MC starting meanwhile still
  gets its home and commands asking at once do not see each other. It answers at once,
  a home without a lock file is left without one, and a file that is no lock is
  nobody's.
  """
  def taken?(path) do
    case Sqlite3.open(path, mode: :readonly) do
      {:ok, db} ->
        try do
          # A read is refused while another connection is in `BEGIN EXCLUSIVE`. It shares
          # the file for that one statement, which `try_lock/1` waits out (SQLite's busy
          # timeout). `PRAGMA schema_version` is not refused, so it cannot ask this.
          :ok = Sqlite3.set_busy_timeout(db, 0)
          busy?(Sqlite3.execute(db, "SELECT count(*) FROM sqlite_master"))
        after
          Sqlite3.close(db)
        end

      {:error, _no_file} ->
        false
    end
  end

  @doc "Whether this node holds the lock at `path`."
  def held?(path \\ path()), do: :persistent_term.get({__MODULE__, path}, nil) != nil

  @doc """
  The lock as a service of the MC (`HalC2.Application.children/0`), so an MC that
  moved to this version by a hot update takes it too: boot took it already, and an
  MC updated in place takes it now. Refused, the service fails to start, which asks
  for a restart; the restarted MC waits for the lock at boot.
  """
  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @doc false
  def start_link(opts \\ []) do
    case acquire(Keyword.take(opts, [:path])) do
      :ok -> :ignore
      {:error, :held} -> {:error, :home_held}
    end
  end

  # Says in the log and to the unit's `systemctl status` which process holds the home,
  # so a start that waits on it names what it waits for.
  defp waiting(path) do
    dir = Path.dirname(path)

    holder =
      case holder(path) do
        nil -> "another MC"
        pid -> "another MC (process #{pid})"
      end

    Logger.info("#{holder} is running on #{dir}; waiting for it to stop")
    HalC2.Service.Notify.status("Waiting for #{holder} on #{dir} to stop")
  end

  @doc """
  The OS process holding the lock at `path`, read from `/proc/locks`; nil where there
  is none, or no `/proc` (macOS). Only the inode is compared: btrfs gives `stat` a
  device of the subvolume's own that `/proc/locks` does not show.
  """
  def holder(path \\ path()) do
    with {:ok, %{inode: inode}} <- File.stat(path),
         {:ok, locks} <- File.read("/proc/locks") do
      Enum.find_value(String.split(locks, "\n"), &lock_pid(String.split(&1), ":#{inode}"))
    else
      _ -> nil
    end
  end

  # `1: POSIX ADVISORY WRITE <pid> <major>:<minor>:<inode> <start> <end>`; a waiter's
  # line has a `->` before POSIX, and is not the holder.
  defp lock_pid([_, "POSIX", _, _, pid, file | _], inode) do
    if String.ends_with?(file, inode), do: String.to_integer(pid)
  end

  defp lock_pid(_fields, _inode), do: nil

  defp wait_for(path) do
    Process.sleep(@retry_ms)

    case try_lock(path) do
      {:ok, db} ->
        HalC2.PersistentTerm.put({__MODULE__, path}, db)
        :ok

      :held ->
        wait_for(path)
    end
  end

  # Only a busy database is another MC's lock. Anything else (a file that is not a
  # database) stops the start: two MCs repairing it at once could each unlink the
  # other's live lock, so the user removes it instead.
  defp try_lock(path) do
    {:ok, db} = Sqlite3.open(path)

    case Sqlite3.execute(db, "BEGIN EXCLUSIVE") do
      :ok ->
        {:ok, db}

      {:error, reason} = refused ->
        Sqlite3.close(db)

        if busy?(refused),
          do: :held,
          else:
            raise(
              "#{path} is not a lock (#{reason}). Remove it with no MC running and start again."
            )
    end
  end

  defp busy?({:error, reason}), do: reason =~ ~r/locked|busy/i
  defp busy?(:ok), do: false
end
