defmodule HalC2.Checkpoint.IndexFiles do
  @moduledoc """
  The private files captures and restores work in, what they are named, and the sweep
  that removes those an MC killed outright, or a machine that lost power, left behind
  (hal-c2#3119, hal-c2#3826). An MC that only stops one leaves none: its guard removes
  them. They are the indexes staged into (`hal-c2-checkpoint-index-*` and
  `hal-c2-restore-index-*` in a repository's git directory) and the folders captures
  write their objects to (`hal-c2-checkpoint-objects-*` in its object directory, which
  can lie elsewhere).

  `id/0` names their owner, `<machine>-<boot>-<space>-<pid>-<start>-<uuid>`: the
  machine, its boot, the process id space (a container has its own), the MC's process id
  and when that process started. `sweep/2`, called by each capture and restore, has this
  server look through the repository once per MC start, beside the capture:

    * An owner of this boot and process id space is looked up. Its files go only when
      that process is gone, or its id now belongs to one that started at another time.
      A system can hide other users' processes, which then look gone, so another user's
      go only once nothing has touched them for a week either.
    * An owner of an earlier boot of this machine is gone, but machine ids get cloned, so
      its files go once nothing has touched them for a week.
    * An owner on another machine, or in a container, cannot be looked up from here: its
      files stay for an MC there to remove.
    * A file with no owner was left by an MC from before names had one, or by one that
      could not tell who it was. It goes once nothing has touched it for a week; each git
      of a capture is stopped after minutes.

  A folder was last touched when the newest thing in it was. Anything unreadable counts
  as alive. A sweep that could not read or remove something is done again by the next
  capture or restore, and says so in the log only the first time. What it began to remove
  goes then by its owner alone, since the removal itself touched it.

  Start times are `HalC2.Subprocess.Orphans`'s, from `/proc` on Linux and `ps` on macOS,
  where the first process's stands for the boot. Windows has no such reading, so files
  there carry no owner and go by age alone.
  """

  use GenServer

  require Logger

  alias HalC2.Environment.Machine
  alias HalC2.Subprocess.Orphans

  @stale_s 7 * 24 * 60 * 60

  @doc false
  # `stale_s` is how long a file whose owner cannot be looked up goes untouched before it
  # is removed; `uid` is the user this MC's files belong to.
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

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
  Has the repository of the git directory `dir` (a linked worktree's own will do) and
  the object directory `objects` swept in the background, the first time since this MC
  started and again after a sweep that failed. Never fails or waits. Each sweep ends in
  `[:hal_c2, :checkpoint, :swept]` with the repository's `dir` and the paths `removed`.
  """
  @spec sweep(Path.t(), Path.t()) :: :ok
  def sweep(dir, objects), do: GenServer.cast(__MODULE__, {:sweep, dir, objects})

  @doc false
  # Called by a capture or restore a release upgrade found in the code before object
  # folders were swept. The next one asks.
  def sweep(_dir), do: :ok

  # `swept` holds the repositories done with, `warned` what the log was told, and `begun`
  # the paths whose removal failed, by repository.
  @impl true
  def init(opts) do
    state = %{stale_s: Keyword.get(opts, :stale_s, @stale_s), swept: MapSet.new()}

    {:ok, Map.merge(state, %{uid: nil, warned: MapSet.new(), begun: %{}}),
     {:continue, {:me, opts[:uid]}}}
  end

  # Read before a capture needs it: on macOS it runs a few programs.
  @impl true
  def handle_continue({:me, uid}, state) do
    me()
    {:noreply, %{state | uid: uid || uid(:os.type())}}
  end

  @impl true
  def handle_cast({:sweep, dir, objects}, state) do
    common = common(dir)
    repository = {common, objects}

    if repository in state.swept do
      {:noreply, state}
    else
      begun = Map.get(state.begun, repository, MapSet.new())
      left = remove_left(common, objects, Map.put(state, :begun, begun))
      {failed, removed} = Enum.split_with(left, &is_tuple/1)
      said = MapSet.new(failed, fn {:failed, _what, _path, message} -> message end)
      for message <- MapSet.difference(said, state.warned), do: Logger.warning(message)
      # Last: a receipt that all of the sweep is over.
      :telemetry.execute([:hal_c2, :checkpoint, :swept], %{}, %{dir: common, removed: removed})
      state = update_in(state.warned, &MapSet.union(&1, said))

      if failed == [] do
        state = update_in(state.begun, &Map.delete(&1, repository))
        {:noreply, update_in(state.swept, &MapSet.put(&1, repository))}
      else
        begun = for {:failed, "remove", path, _message} <- failed, into: begun, do: path
        {:noreply, put_in(state.begun[repository], begun)}
      end
    end
  end

  # Asked before a release upgrade; the next capture asks again.
  def handle_cast({:sweep, _dir}, state), do: {:noreply, state}

  # From before folders were swept: the repositories it was done with are swept again.
  @impl true
  def code_change(_old, state, _extra),
    do: {:ok, Map.merge(%{uid: uid(:os.type()), warned: MapSet.new(), begun: %{}}, state)}

  # The directory a repository's worktrees share: a linked worktree's own names it. `dir`
  # is git's own answer for a repository, its links resolved, and `commondir` git's file.
  # sobelow_skip ["Traversal.FileModule"]
  defp common(dir) do
    case File.read(Path.join(dir, "commondir")) do
      {:ok, common} -> Path.expand(HalC2.Git.path_in_file(common), dir)
      {:error, _} -> dir
    end
  end

  # Captures stage in the shared directory, restores in their worktree's own. Answers the
  # paths removed, and a `failed/3` for each that could not be read or removed.
  defp remove_left(common, objects, state) do
    worktrees = [common | entries(Path.join(common, "worktrees"))]
    indexes = worktrees |> each(&entries/1) |> each(&remove_left_path(&1, :index, state))
    # git names the object directory, which may be a link; the folders in it may not.
    indexes ++ (objects |> list() |> each(&remove_left_path(&1, :objects, state)))
  rescue
    error -> [failed("look for left private files in", common, Exception.message(error))]
  end

  # What `fun` answers for each path, and the failures among them as they are.
  defp each(paths, fun),
    do: Enum.flat_map(paths, &if(is_tuple(&1), do: [&1], else: fun.(&1)))

  # The paths in a directory, none of one a link names.
  # sobelow_skip ["Traversal.FileModule"]
  defp entries(dir) do
    case File.lstat(dir) do
      {:ok, %{type: :directory}} -> list(dir)
      {:error, reason} when reason != :enoent -> [failed("read", dir, reason)]
      _ -> []
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp list(dir) do
    case File.ls(dir) do
      {:ok, names} -> Enum.map(names, &Path.join(dir, &1))
      {:error, :enoent} -> []
      {:error, reason} -> [failed("read", dir, reason)]
    end
  end

  defp failed(what, path, reason) do
    reason = if is_atom(reason), do: :file.format_error(reason), else: reason
    {:failed, what, path, "could not #{what} #{path}, sweeping left checkpoint files: #{reason}"}
  end

  @types %{index: :regular, objects: :directory}

  # sobelow_skip ["Traversal.FileModule"]
  defp remove_left_path(path, kind, state) do
    type = @types[kind]
    # Every time there is comes before it for a removal already begun.
    stale_before =
      if path in state.begun, do: :infinity, else: System.os_time(:second) - state.stale_s

    with owner when owner != nil <- named_owner(kind, Path.basename(path)),
         {:ok, %{type: ^type, uid: uid}} <- File.lstat(path),
         :left <- state_of(fate(owner, me()), uid == state.uid, path, stale_before) do
      remove(kind, path)
    else
      {:failed, _what, _path, _message} = failed -> [failed]
      {:error, reason} when reason != :enoent -> [failed("read", path, reason)]
      _ -> []
    end
  end

  @id "(?:i:|([0-9a-f]+|none)-([0-9a-f]+)-([0-9a-f]+)-(\\d+)-([0-9a-f]+)-)?" <>
        "[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"

  # The owner in the name of a private index, git's lock on one, or an object folder;
  # `:none` for a name without one (`i:<uuid>` before names had owners), nil when it is
  # not ours.
  defp named_owner(kind, name) do
    pattern =
      case kind do
        :index -> ~r/\Ahal-c2-(?:checkpoint|restore)-index-#{@id}(?:\.lock)?\z/
        :objects -> ~r/\Ahal-c2-checkpoint-objects-#{@id}\z/
      end

    case Regex.run(pattern, name, capture: :all_but_first) do
      nil -> nil
      [] -> :none
      owner -> Map.new(Enum.zip([:machine, :boot, :space, :pid, :start], owner))
    end
  end

  # Whether a path is `:left` or still `:used`, by its owner's fate; `own?` is whether it
  # belongs to the user this MC runs as.
  defp state_of(:alive, _own?, _path, _stale_before), do: :used
  defp state_of(:gone, true, _path, _stale_before), do: :left
  defp state_of(_gone_or_by_age, _own?, path, stale_before), do: by_age(path, stale_before)

  # Left when nothing at the path, or in it, was touched after `stale_before`. The newest
  # of the times counts: a private index is given the modification time of the index it
  # copies, which can be years old. Something that vanishes meanwhile is in use.
  # sobelow_skip ["Traversal.FileModule"]
  defp by_age(path, stale_before) do
    case File.lstat(path, time: :posix) do
      {:ok, %{mtime: mtime, ctime: ctime}} when mtime > stale_before or ctime > stale_before ->
        :used

      {:ok, %{type: :directory}} ->
        Enum.reduce_while(entries(path), :left, fn entry, :left ->
          case if(is_tuple(entry), do: entry, else: by_age(entry, stale_before)) do
            :left -> {:cont, :left}
            other -> {:halt, other}
          end
        end)

      {:ok, _} ->
        :left

      {:error, :enoent} ->
        :used

      {:error, reason} ->
        failed("read", path, reason)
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
  defp remove(:index, path) do
    case File.rm(path) do
      :ok -> [path]
      {:error, :enoent} -> []
      {:error, reason} -> [failed("remove", path, reason)]
    end
  end

  # A link in the folder goes, not what it names.
  # sobelow_skip ["Traversal.FileModule"]
  defp remove(:objects, path) do
    case File.rm_rf(path) do
      {:ok, []} -> []
      {:ok, _} -> [path]
      {:error, reason, _} -> [failed("remove", path, reason)]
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

  # The user this process's files belong to, as a file's owner reads; nil when it cannot
  # be told, and then every file is another's.
  defp uid({:unix, :linux}) do
    with {:ok, status} <- File.read("/proc/self/status"),
         [uid] <- Regex.run(~r/^Uid:(?:\t\d+){3}\t(\d+)$/m, status, capture: :all_but_first) do
      String.to_integer(uid)
    else
      _ -> nil
    end
  end

  defp uid({:unix, _}) do
    with {uid, 0} <- HalC2.Executable.cmd("id", ["-u"]),
         do: String.to_integer(String.trim(uid)),
         else: (_ -> nil)
  rescue
    _ -> nil
  end

  defp uid(_os), do: nil

  defp digest(text),
    do: :crypto.hash(:sha256, text) |> binary_part(0, 6) |> Base.encode16(case: :lower)
end
