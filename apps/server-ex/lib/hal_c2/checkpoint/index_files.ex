defmodule HalC2.Checkpoint.IndexFiles do
  @moduledoc """
  The private indexes captures and restores stage into (`hal-c2-checkpoint-index-*` and
  `hal-c2-restore-index-*` in a repository's git directory): what they are named, and the
  sweep that removes those an MC killed outright, or a machine that lost power, left
  behind (hal-c2#3119). An MC that only stops one leaves none: its guard removes them.

  `id/0` names a file's owner, `<machine>-<boot>-<space>-<pid>-<start>-<uuid>`: the
  machine, its boot, the process id space (a container has its own), the MC's process id
  and when that process started. `sweep/1`, called by each capture and restore, has this
  server look through the repository once per MC start, beside the capture:

    * An owner of this boot and process id space is looked up. Its files go only when
      that process is gone, or its id now belongs to one that started at another time.
    * An owner of an earlier boot of this machine is gone, but machine ids get cloned, so
      its files go once nothing has touched them for a week.
    * An owner on another machine, or in a container, cannot be looked up from here: its
      files stay for an MC there to remove.
    * A file with no owner was left by an MC from before names had one, or by one that
      could not tell who it was. It goes once nothing has touched it for a week; each git
      of a capture is stopped after minutes.

  Anything unreadable counts as alive. Start times are `HalC2.Subprocess.Orphans`'s, from
  `/proc` on Linux and `ps` on macOS, where the first process's stands for the boot. Windows
  has no such reading, so files there carry no owner and go by age alone.
  """

  use GenServer

  require Logger

  alias HalC2.Environment.Machine
  alias HalC2.Subprocess.Orphans

  @stale_s 7 * 24 * 60 * 60

  @doc false
  # `stale_s` is how long a file whose owner cannot be looked up goes untouched before it
  # is removed.
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, Keyword.get(opts, :stale_s, @stale_s), name: __MODULE__)

  @doc """
  A new id for a private file of the process `pid`, this MC unless given: its owner and a
  uuid, or the uuid alone where the owner cannot be told. Safe in a file name everywhere.
  """
  @spec id(String.t()) :: String.t()
  def id(pid \\ System.pid()) do
    uuid = HalC2.Environment.uuid4()

    case if(pid == System.pid(), do: me(), else: owner(pid)) do
      nil -> uuid
      me -> Enum.join([me.machine, me.boot, me.space, me.pid, me.start, uuid], "-")
    end
  end

  @doc """
  Has the repository of the git directory `dir` (a linked worktree's own will do) swept in
  the background, the first time since this MC started. Never fails or waits. Each sweep
  ends in `[:hal_c2, :checkpoint, :swept]` with the repository's `dir` and the paths
  `removed`.
  """
  @spec sweep(Path.t()) :: :ok
  def sweep(dir), do: GenServer.cast(__MODULE__, {:sweep, dir})

  @impl true
  def init(stale_s), do: {:ok, %{stale_s: stale_s, swept: MapSet.new()}, {:continue, :me}}

  # Read before a capture needs it: on macOS it runs a few programs.
  @impl true
  def handle_continue(:me, state) do
    me()
    {:noreply, state}
  end

  @impl true
  def handle_cast({:sweep, dir}, state) do
    common = common(dir)

    if common in state.swept do
      {:noreply, state}
    else
      removed = remove_left(common, state.stale_s)
      :telemetry.execute([:hal_c2, :checkpoint, :swept], %{}, %{dir: common, removed: removed})
      {:noreply, update_in(state.swept, &MapSet.put(&1, common))}
    end
  end

  # The directory a repository's worktrees share: a linked worktree's own names it. `dir`
  # is git's own answer for a repository, its links resolved, and `commondir` git's file.
  # sobelow_skip ["Traversal.FileModule"]
  defp common(dir) do
    case File.read(Path.join(dir, "commondir")) do
      {:ok, common} -> Path.expand(String.trim(common), dir)
      {:error, _} -> dir
    end
  end

  # Captures stage in the shared directory, restores in their worktree's own. A failure
  # costs only this sweep.
  defp remove_left(common, stale_s) do
    worktrees = Path.join(common, "worktrees")
    stale_before = System.os_time(:second) - stale_s

    for dir <- [common | Enum.map(entries(worktrees), &Path.join(worktrees, &1))],
        name <- entries(dir),
        owner = named_owner(name),
        path = Path.join(dir, name),
        left?(owner, path, stale_before),
        remove(path),
        do: path
  rescue
    error ->
      Logger.warning(
        "could not look for left private indexes in #{common}: #{Exception.message(error)}"
      )

      []
  end

  # The entries of a directory, none of one a link names. The directories are the
  # repository's own.
  # sobelow_skip ["Traversal.FileModule"]
  defp entries(dir) do
    with {:ok, %{type: :directory}} <- File.lstat(dir),
         {:ok, names} <- File.ls(dir) do
      names
    else
      {:error, reason} when reason != :enoent ->
        Logger.warning("could not look for left private indexes in #{dir}: #{inspect(reason)}")
        []

      _ ->
        []
    end
  end

  # The owner in the name of a private index or git's lock on one, `:none` for a name
  # without one (`i:<uuid>` before names had owners), nil when the file is not ours.
  defp named_owner(name) do
    pattern =
      ~r/\Ahal-c2-(?:checkpoint|restore)-index-(?:i:|([0-9a-f]+|none)-([0-9a-f]+)-([0-9a-f]+)-(\d+)-([0-9a-f]+)-)?[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}(?:\.lock)?\z/

    case Regex.run(pattern, name, capture: :all_but_first) do
      nil -> nil
      [] -> :none
      owner -> Map.new(Enum.zip([:machine, :boot, :space, :pid, :start], owner))
    end
  end

  # The newest of the times counts: a private index is given the modification time of the
  # index it copies, which can be years old.
  # sobelow_skip ["Traversal.FileModule"]
  defp left?(owner, path, stale_before) do
    case File.lstat(path, time: :posix) do
      {:ok, %{type: :regular, mtime: mtime, ctime: ctime}} ->
        case fate(owner, me()) do
          :gone -> true
          :alive -> false
          :by_age -> max(mtime, ctime) <= stale_before
        end

      _ ->
        false
    end
  end

  defp fate(:none, _me), do: :by_age

  defp fate(%{boot: boot, space: space} = owner, %{boot: boot, space: space}),
    do: if(gone?(owner), do: :gone, else: :alive)

  defp fate(%{machine: machine, boot: boot}, %{machine: machine, boot: other})
       when machine != "none" and boot != other,
       do: :by_age

  defp fate(_owner, _me), do: :alive

  # `/proc` can hide other users' processes, which then look gone. The first process
  # always runs, so where it looks gone too nothing is known.
  defp gone?(%{pid: pid, start: start}) do
    if Orphans.gone?(pid) do
      not Orphans.gone?(1)
    else
      started = Orphans.started(pid)
      started != nil and digest(started) != start
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp remove(path) do
    case File.rm(path) do
      :ok ->
        true

      {:error, reason} ->
        if reason != :enoent,
          do:
            Logger.warning("could not remove the left private index #{path}: #{inspect(reason)}")

        false
    end
  end

  # This MC as the owner of its files, the same while it runs; nil, and read again the next
  # time, while it cannot be told.
  defp me do
    with nil <- :persistent_term.get({__MODULE__, :me}, nil),
         %{} = me <- owner(System.pid()) do
      HalC2.PersistentTerm.put({__MODULE__, :me}, me)
      me
    end
  rescue
    # A program that cannot run (macOS) must not fail the capture asking.
    _ -> nil
  end

  defp owner(pid) do
    with {machine, boot, space} <- place(:os.type()),
         started when is_binary(started) <- Orphans.started(pid) do
      %{
        machine: if(machine, do: digest(machine), else: "none"),
        boot: digest(boot),
        space: digest(space),
        pid: pid,
        start: digest(started)
      }
    else
      _ -> nil
    end
  end

  # This machine, its boot and the process id space. Containers share the boot id of the
  # machine they run on, and the first id space has one number on every machine, so it
  # takes both; start times are read in the reader's time space. A `/proc` mounted for
  # another id space knows us by another id, and names no process we could look up.
  defp place({:unix, :linux}) do
    pid = System.pid()

    with {:ok, ^pid} <- File.read_link("/proc/self"),
         {:ok, pids} <- File.read_link("/proc/self/ns/pid"),
         {:ok, boot} when boot != "" <- File.read("/proc/sys/kernel/random/boot_id") do
      times = with {:error, _} <- File.read_link("/proc/self/ns/time"), do: "none"
      {machine_id(), boot, inspect({pids, times})}
    end
  end

  defp place({:unix, :darwin}) do
    with machine when is_binary(machine) <- Machine.id(),
         booted when is_binary(booted) <- Orphans.started(1),
         do: {machine, machine <> booted, "macos"}
  end

  defp place(_os), do: nil

  # Images hold an empty id, or the word "uninitialized", until their first boot.
  defp machine_id do
    with {:ok, text} <- File.read("/etc/machine-id"),
         [id] <- Regex.run(~r/\A[0-9a-f]{32}(?=\s|\z)/, text) do
      id
    else
      _ -> nil
    end
  end

  defp digest(text),
    do: :crypto.hash(:sha256, text) |> binary_part(0, 6) |> Base.encode16(case: :lower)
end
