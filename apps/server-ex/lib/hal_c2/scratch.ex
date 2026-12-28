defmodule HalC2.Scratch do
  @moduledoc """
  Disposable files, kept apart from the machine's shared temp folder, where they cannot
  collide with another MC's and something knows when they may go.

  They go where the user chose (`storageCleanup.temporaryFilesFolder`, then
  `HAL_C2_TMPDIR`, see `HalC2.Paths.scratch_dir/1`), or to the default while that cannot
  be used, a disk being away, say. A folder holds:

  - `mc`: what the MC itself needs for a moment (`path/2`, `dir/1`). Its owner removes
    each one; `clear_leftovers/0` removes what a crash left behind.
  - `t/<key>`: one thread's, the temp folder its agent sessions are launched with
    (`thread_env/1`). `HalC2.StorageCleanup` removes it once `stale/4` says so.

  The key is short, and so is the rest of the path: programs put unix sockets under
  their temp folder, and a socket path may hold only about 100 bytes.
  """

  require Logger

  alias HalC2.Paths

  @day_ms 86_400_000
  @default_idle_days 7

  @doc "A new path for a scratch file or folder of the MC, not yet created."
  def path(prefix, extension \\ "") do
    dir = Path.join(root(), "mc")
    Paths.mkdir_private!(dir)
    Path.join(dir, "#{prefix}-#{System.pid()}-#{System.unique_integer([:positive])}#{extension}")
  end

  @doc """
  A new scratch folder of the MC, readable by its owner alone. Made here or not at all:
  one already at its path, another's, is never taken for it.
  """
  # `path/1` names a new folder in the MC's own scratch from a caller's fixed prefix.
  # sobelow_skip ["Traversal.FileModule"]
  def dir(prefix) do
    dir = path(prefix)
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    dir
  end

  @doc """
  Runs `fun` with a new scratch folder (`dir/1`) and removes it afterwards, also when the
  calling process is killed: `try/after` does not run then, and `clear_leftovers/0` only
  sees an OS process that ended, so a small process outside the caller removes the folder
  once the caller is gone. The pid in the caller's `:scratch_notify` (a seam for tests, set
  in the process that asks) gets `{:scratch_removed, dir}` when it has.
  """
  # sobelow_skip ["Traversal.FileModule"]
  def with_dir(prefix, fun) do
    dir = dir(prefix)
    owner = self()
    notify = Process.get(:scratch_notify)
    reaper = spawn(fn -> reap(owner, dir, notify) end)

    try do
      fun.(dir)
    after
      # Gone when this returns; the reaper then has nothing left to wait for.
      File.rm_rf(dir)
      send(reaper, :done)
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp reap(owner, dir, notify) do
    ref = Process.monitor(owner)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
      :done -> :ok
    end

    File.rm_rf(dir)
    if notify, do: send(notify, {:scratch_removed, dir})
  end

  @doc """
  Removes what a process that has ended left, read from the OS pid in each name. A
  running one may be another program on this home (`mix hal_c2.thread.import`), and
  a pid used again only keeps a leftover a while longer.
  """
  def clear_leftovers do
    for root <- roots(),
        dir = Path.join(root, "mc"),
        {:ok, names} <- [File.ls(dir)],
        name <- names,
        [_, pid] <- [Regex.run(~r/-(\d+)-\d+(\.[^.]+)?$/, name, capture: [0, 1])],
        HalC2.Subprocess.Orphans.gone?(String.to_integer(pid)) do
      File.rm_rf(Path.join(dir, name))
    end

    :ok
  end

  @doc "The folder for `thread_id`'s temporary files."
  def thread_dir(thread_id), do: Path.join([root(), "t", key(thread_id)])

  @doc """
  Removes `thread_id`'s folder, and the one at `granted` when that is this thread's folder
  in a place used before the user chose another (nil for none).
  """
  def remove_thread_dir(thread_id, granted \\ nil) do
    key = key(thread_id)
    granted = is_binary(granted) && Path.expand(granted)
    mine? = granted && match?([^key, "t" | _], granted |> Path.split() |> Enum.reverse())

    [thread_dir(thread_id) | if(mine?, do: [granted], else: [])]
    |> Enum.uniq()
    |> Enum.map(&Paths.remove_tree/1)
    |> Enum.find(:ok, &(&1 != :ok))
  end

  @doc """
  The variables that send an agent session's temporary files to its thread's folder,
  created here. Claude Code ignores `TMPDIR` and reads only its own variable. Empty when
  the folder cannot be made, which must not stop a session from starting.
  """
  def thread_env(thread_id) do
    dir = thread_dir(thread_id)
    Paths.mkdir_private!(dir)
    for name <- ~w(TMPDIR TMP TEMP CLAUDE_CODE_TMPDIR), do: {name, dir}
  rescue
    error in File.Error ->
      Logger.warning("no temp folder for a thread: #{Exception.message(error)}")
      []
  end

  @doc "Days a thread may sit idle before its folder goes, or nil to keep folders of idle threads."
  def idle_days(settings) do
    case settings["storageCleanup"] do
      %{"threadTempAfterDays" => days} when is_integer(days) and days > 0 -> days
      %{"threadTempAfterDays" => _off} -> nil
      _ -> @default_idle_days
    end
  end

  @doc """
  Which of `keys`, the thread folders on disk, may go: those of no thread here (a deleted
  thread's, one moved to another MC), and those of a thread with nothing running for
  `days` days. `threads` is `{id, last_active_ms, running?}` for this MC's threads that
  are not deleted.
  """
  def stale(keys, threads, days, now) do
    kept =
      for {id, active_at, running?} <- threads,
          running? or days == nil or active_at >= now - days * @day_ms,
          into: MapSet.new(),
          do: key(id)

    Enum.reject(keys, &MapSet.member?(kept, &1))
  end

  @doc """
  Removes the thread folders `stale/4` picks, wherever temporary files have lately gone:
  a folder chosen before this one is the user's to remove, having no record here.
  """
  def sweep(threads, days, now) do
    for root <- roots(), dir = Path.join(root, "t"), {:ok, names} <- [File.ls(dir)] do
      for key <- stale(Enum.filter(names, &(&1 =~ ~r/^[0-9a-f]{8}$/)), threads, days, now) do
        Paths.remove_tree(Path.join(dir, key))
      end
    end

    :ok
  end

  @doc "Every place the MC may have put scratch: the default, `HAL_C2_TMPDIR`, the chosen one."
  def roots, do: Enum.uniq([Paths.default_scratch_dir(), Paths.scratch_dir(), wanted()])

  # The chosen place, by its settings. `get/0` reads a table, so a launch can afford it.
  defp wanted do
    # The MC keeps the document as written, so a hand-edited one may hold anything here.
    chosen =
      case HalC2.Settings.settings()["storageCleanup"] do
        %{"temporaryFilesFolder" => folder} when is_binary(folder) and folder != "" -> folder
        _ -> nil
      end

    Paths.scratch_dir(chosen)
  end

  # The chosen place while it can be used.
  defp root do
    wanted = wanted()
    Paths.mkdir_private!(wanted)
    wanted
  rescue
    error in File.Error ->
      Logger.warning("temporary files go to the default: #{Exception.message(error)}")
      Paths.default_scratch_dir()
  end

  defp key(thread_id) do
    :crypto.hash(:sha256, thread_id) |> Base.encode16(case: :lower) |> binary_part(0, 8)
  end
end
