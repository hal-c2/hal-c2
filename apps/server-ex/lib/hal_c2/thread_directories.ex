defmodule HalC2.ThreadDirectories do
  @moduledoc """
  The directories an agent registered to its thread, such as a build target on another
  drive (issue #3996), so something knows whose they are and when they may go. A thread's
  worktree and temporary folder are its own without registering (`HalC2.StorageCleanup`
  and `HalC2.Scratch` see to those).

  A registration is a row of the store's `meta` table, by the directory's real path. It
  keeps the directory's device and inode: another directory at the same path later is not
  the one the agent named, and stays.

  With `storageCleanup.threadDirectoriesOnMerge` on (it is off by default), `sweep/0`
  deletes a registered directory once every pull request linked to its thread is merged or
  closed and nothing goes on in the thread, its subagents or its side chats. `judge/2` is
  the one answer to whether it goes: the list an agent reads and the sweep both ask it, and
  the sweep asks again right before it deletes. A doubt keeps the directory. Nothing here
  deletes a directory no thread registered.

  Known limit: only this thread's work and HAL-C2's terminals are seen, so a directory that
  other threads or programs also use, such as a shared build cache, must not be registered.
  """

  require Logger

  alias HalC2.{Paths, Shell, StreamState, WorkspaceLease}
  alias HalC2.Projection.PullRequests, as: Links

  @prefix "thread_directory:"
  @finished ~w(completed failed interrupted cancelled rolled_back)
  # How long the sweep may look through one directory; a list has less (`judge/2`).
  @look_ms :timer.minutes(5)
  @delete_ms :timer.minutes(30)
  @not_there "there is no directory there now"
  @other_drive "another drive is mounted in it"

  @type registration :: %{
          path: String.t(),
          thread_id: String.t(),
          device: integer,
          inode: integer
        }

  @doc """
  Registers the directory at `path` to `thread_id`: its real path, or why not. Registering
  it again changes nothing, unless another directory has taken its place: that one is
  registered then.
  """
  @spec register(String.t(), term) :: {:ok, String.t()} | {:error, String.t()}
  def register(thread_id, path) do
    with {:ok, path} <- absolute(path) do
      path = place(path)

      WorkspaceLease.with_lease(path, fn ->
        with {:ok, stat} <- directory(path),
             nil <- refusal(path, stat, thread_id),
             :ok <- HalC2.Store.put_meta(@prefix <> path, encode(thread_id, stat)) do
          {:ok, path}
        else
          {:error, reason} when is_binary(reason) -> {:error, reason}
          {:error, _} -> {:error, "it could not be saved"}
          reason -> {:error, reason}
        end
      end)
    end
  end

  @doc "Takes back `thread_id`'s registration of `path`. The directory stays as it is."
  @spec unregister(String.t(), term) :: {:ok, String.t()} | {:error, String.t()}
  def unregister(thread_id, path) do
    with {:ok, path} <- absolute(path) do
      # As it is now, or as it was registered: a link may have taken its place since.
      case Enum.find(of(thread_id), &(&1.path in [place(path), path])) do
        nil ->
          {:error, "this thread has not registered it"}

        %{path: path} ->
          case WorkspaceLease.with_lease(path, fn ->
                 HalC2.Store.delete_meta(@prefix <> path)
               end) do
            :ok -> {:ok, path}
            {:error, _} -> {:error, "it could not be saved"}
          end
      end
    end
  end

  @doc "Every registration on this MC, by path."
  @spec all() :: [registration]
  def all do
    for {@prefix <> path, json} <- Enum.sort(HalC2.Store.metas(HalC2.Store.path(), @prefix)) do
      %{"threadId" => id, "device" => device, "inode" => inode} = JSON.decode!(json)
      %{path: path, thread_id: id, device: device, inode: inode}
    end
  end

  @doc "The registrations of `thread_id`."
  def of(thread_id), do: Enum.filter(all(), &(&1.thread_id == thread_id))

  @doc """
  The directory of a thread that `path` is in or is: `{:registered, record}`, or
  `{:worktree | :temporary, thread_id, directory}`. Nil when no thread is known to have it.
  """
  def holder(path) do
    path = place(path)
    registered = Enum.find(all(), &within?(path, &1.path))
    # Asking every thread for its temporary folder is only worth it for a path in one.
    temporary? = Enum.any?(HalC2.Scratch.roots(), &within?(path, place(&1)))

    if registered do
      {:registered, registered}
    else
      Enum.find_value(threads(), fn thread ->
        dirs = if temporary?, do: own(thread), else: worktree(thread)

        with {kind, dir} <- Enum.find(dirs, &within?(path, elem(&1, 1))),
             do: {kind, thread["id"], dir}
      end)
    end
  end

  @doc "The worktree and temporary folder of the thread of sidebar row `row`, by kind."
  def own(%{"id" => id} = row),
    do: worktree(row) ++ [temporary: place(HalC2.Scratch.thread_dir(id))]

  defp worktree(%{"worktreePath" => "/" <> _ = path}), do: [worktree: place(path)]
  defp worktree(_row), do: []

  @doc "The bytes in `path`, or nil when it cannot all be read by `deadline` (monotonic ms)."
  def size(path, deadline) do
    case look(path, deadline) do
      %{late: true} -> nil
      seen -> seen.bytes
    end
  end

  @typedoc "A directory of a thread: one of its own by kind, or one it registered."
  @type directory ::
          {:worktree | :temporary, String.t(), String.t()} | {:registered, registration}

  @doc "The directories of the thread of sidebar row `row` that are there, and those it registered."
  @spec kept(map) :: [directory]
  def kept(%{"id" => id} = row) do
    own = for {kind, path} <- own(row), File.dir?(path), do: {kind, id, path}
    own ++ for(record <- of(id), do: {:registered, record})
  end

  @doc """
  What looking through a directory tells: its bytes, nil when it was not all read by
  `deadline` (monotonic ms), and what in a registered one keeps it (`kept_because/2`).
  """
  @spec measure(directory, integer) :: {non_neg_integer | nil, String.t() | nil}
  def measure({:registered, %{path: path}}, deadline) do
    seen = look(path, deadline)
    {if(not seen.late, do: seen.bytes), contents(path, seen)}
  end

  def measure({_kind, _id, path}, deadline), do: {size(path, deadline), nil}

  @doc """
  Why a registered directory stays now, as `judge/2` tells it, given what in it kept it when
  it was last looked through (`measure/2`).
  """
  @spec kept_because(registration, String.t() | nil) :: String.t() | nil
  def kept_because(record, in_it), do: standing(record) || in_it || if(not on?(), do: off())

  @doc """
  The size of a registered directory and why it stays, nil when the next sweep deletes it:
  `{bytes | nil, reason | nil}`. Looks no further than `deadline` (monotonic ms).
  """
  @spec judge(registration, integer) :: {non_neg_integer | nil, String.t() | nil}
  def judge(record, deadline) do
    standing = standing(record)

    if standing == @not_there do
      {0, standing}
    else
      seen = look(record.path, deadline)
      reason = standing || contents(record.path, seen) || if(not on?(), do: off())
      {if(not seen.late, do: seen.bytes), reason}
    end
  end

  @doc """
  Deletes the registered directories nothing keeps (`judge/2`), and forgets those that are
  gone from a drive that is still there.
  """
  def sweep do
    # An empty sidebar has not been read yet, and knows of no work and no project.
    if Shell.query(limit: 1) != [], do: Enum.each(all(), &sweep/1)
  end

  defp sweep(record) do
    cond do
      gone?(record) -> HalC2.Store.delete_meta(@prefix <> record.path)
      not on?() or standing(record) != nil -> :ok
      true -> WorkspaceLease.with_lease(record.path, fn -> clear(record) end)
    end
  end

  # Holding the lease, so no terminal starts in it. Looking through it takes time, so what
  # can change meanwhile is asked once more when that is done; tests change it at the event.
  defp clear(record) do
    deadline = System.monotonic_time(:millisecond) + @look_ms

    with {_bytes, nil} <- judge(record, deadline),
         :ok <- :telemetry.execute([:hal_c2, :thread_directories, :judged], %{}, record),
         true <- on?() and record in all(),
         nil <- standing(record) do
      case delete(record.path) do
        :ok ->
          HalC2.Store.delete_meta(@prefix <> record.path)
          Logger.info("deleted #{record.path}, registered by the finished #{record.thread_id}")

        {:error, reason} ->
          Logger.warning("could not delete the registered #{record.path}: #{reason}")
      end
    else
      _kept -> :ok
    end
  end

  # The system's `rm` stays on one filesystem, does not follow links, and opens each folder
  # from its parent, so one swapped for a link meanwhile leads nowhere. A folder the thread
  # made read-only stops it, hence the second try.
  defp delete(path) do
    one_drive = if :os.type() == {:unix, :darwin}, do: "-x", else: "--one-file-system"
    remove = fn -> run("rm", ["-rf", one_drive, "--", path]) end
    remove.()

    if match?({:ok, _}, lstat(path)) do
      run("find", [path] ++ ~w(-xdev -type d -exec chmod u+rwx {} +))
      remove.()
    end

    if lstat(path) == {:error, :enoent}, do: :ok, else: {:error, "part of it is left"}
  end

  defp run(command, args),
    do: HalC2.Command.run(command, args, timeout: @delete_ms, output: :truncate)

  # --- why a directory stays -------------------------------------------------------------

  defp on?, do: HalC2.Settings.settings()["storageCleanup"]["threadDirectoriesOnMerge"] == true
  defp off, do: "the rule is off: the user can turn on deleting registered directories"

  # What can be told without looking through the directory.
  defp standing(%{path: path, thread_id: id} = record) do
    case lstat(path) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        cond do
          {stat.major_device, stat.inode} != {record.device, record.inode} or place(path) != path ->
            "another directory took its place"

          reason = refusal(path, stat, id) ->
            reason

          terminal?(path) ->
            "a terminal is open in it"

          true ->
            unfinished(id)
        end

      {:ok, _} ->
        "it is no longer a directory"

      {:error, reason} when reason in [:enoent, :enotdir] ->
        @not_there

      {:error, _} ->
        "it cannot be read"
    end
  end

  # An unmounted drive takes its directories along, and brings them back.
  defp gone?(record) do
    with {:error, :enoent} <- lstat(record.path),
         {:ok, stat} <-
           Enum.find_value(
             above(record.path),
             &with({:ok, _} = ok <- lstat(&1), do: ok, else: (_ -> nil))
           ) do
      stat.major_device == record.device
    else
      _ -> false
    end
  end

  defp terminal?(path) do
    Enum.any?(HalC2.Terminal.Hub.summaries(), fn terminal ->
      terminal["status"] in ["starting", "running"] and
        Enum.any?(
          [terminal["cwd"], terminal["worktreePath"]],
          &(is_binary(&1) and within?(place(&1), path))
        )
    end)
  end

  defp unfinished(id) do
    threads = threads()

    cond do
      not Enum.any?(threads, &(&1["id"] == id)) -> "its thread is not on this machine"
      reason = open_links(id) -> reason
      Enum.any?(family(id, threads), &working?/1) -> "the thread still has work"
      true -> nil
    end
  end

  defp open_links(id) do
    case links(id) do
      :unreadable ->
        "the thread's pull requests cannot be read"

      [] ->
        "the thread has no linked pull request"

      links ->
        if not Enum.all?(links, &(get_in(&1, ["snapshot", "state"]) in ~w(merged closed))),
          do: "a linked pull request is not merged or closed"
    end
  end

  # A subagent's pull requests go to its caller as its task ends, and leave a mark on it
  # (`HalC2.Orchestration.Delegation.hand_over_pull_requests/2`): those are read there.
  defp links(id, depth \\ 0) do
    thread = StreamState.get(HalC2.Streams.state(id), "thread")[id] || %{}
    stored = Links.stored(thread)

    if Links.readable?(stored) do
      visible = Links.visible(stored)
      handed = MapSet.new(stored -- visible, &Links.key/1)

      case thread["lineage"] do
        %{"relationshipToParent" => "subagent", "parentThreadId" => parent}
        when is_binary(parent) and depth < 16 ->
          with theirs when is_list(theirs) <- links(parent, depth + 1),
               do: visible ++ Enum.filter(theirs, &(Links.key(&1) in handed))

        _ ->
          visible
      end
    else
      :unreadable
    end
  end

  # The thread and every subagent and side chat under it.
  defp family(id, threads) do
    children =
      Enum.group_by(threads, fn
        %{"lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => id}} -> id
        %{"lineage" => %{"sideChat" => true, "parentThreadId" => id}} -> id
        _ -> nil
      end)

    Enum.filter(threads, &(&1["id"] == id)) ++ below([id], children, MapSet.new([id]))
  end

  defp below([], _children, _seen), do: []

  defp below([id | rest], children, seen) do
    found = Enum.reject(children[id] || [], &(&1["id"] in seen))
    ids = Enum.map(found, & &1["id"])
    found ++ below(rest ++ ids, children, MapSet.union(seen, MapSet.new(ids)))
  end

  # Its runs are read from its stream: the sidebar row trails them.
  defp working?(%{"id" => id} = row) do
    now = System.system_time(:millisecond)

    row["activeRunId"] != nil or row["pendingRuntimeRequest"] != nil or
      Enum.any?(~w(runningBackgroundTasks pendingBackgroundTasks), &(row[&1] not in [nil, []])) or
      row["owedResults"] == true or row["goalWaits"] == true or
      HalC2.Orchestration.Settlement.queued_turn_start?(row, now) or
      HalC2.Orchestration.LimitRecovery.pending?(row, HalC2.Settings.settings(), now) or
      HalC2.StorageCleanup.session?(id) or
      Enum.any?(
        StreamState.list(HalC2.Streams.state(id), "run"),
        &(&1["status"] not in @finished)
      )
  end

  # --- what is in it --------------------------------------------------------------------

  defp contents(_path, %{problem: problem}) when is_binary(problem), do: problem

  defp contents(path, seen) do
    around(path) || Enum.find_value(seen.checkouts, &checkout/1) ||
      Enum.find_value(seen.git_dirs, &repository/1)
  end

  @look %{bytes: 0, late: false, problem: nil, checkouts: [], git_dirs: [], linked: MapSet.new()}

  # Goes through the directory once, following no link and entering no other drive: its
  # bytes, the git checkouts and repositories in it, and a problem that keeps it.
  defp look(root, deadline) do
    mounted = Enum.any?(mounts(), &(&1 != root and within?(&1, root)))
    seen = if mounted, do: %{@look | problem: @other_drive}, else: @look

    case lstat(root) do
      {:ok, stat} -> look([root], seen, {stat.major_device, stat.uid, deadline})
      {:error, _} -> %{seen | problem: "part of it cannot be read"}
    end
  end

  defp look([], seen, _in), do: seen

  defp look([path | rest], seen, {device, uid, deadline} = within) do
    if System.monotonic_time(:millisecond) >= deadline do
      %{seen | late: true, problem: seen.problem || "it is too big to look through in time"}
    else
      case lstat(path) do
        {:ok, %File.Stat{major_device: other}} when other != device ->
          look(rest, problem(seen, @other_drive), within)

        {:ok, %File.Stat{uid: other}} when other != uid ->
          look(rest, problem(seen, "it holds files of another user"), within)

        {:ok, %File.Stat{type: :directory}} ->
          {names, seen} = names(path, seen)

          look(
            Enum.map(names, &Path.join(path, &1)) ++ rest,
            repositories(seen, path, names),
            within
          )

        {:ok, %File.Stat{type: :regular} = stat} ->
          look(rest, count(seen, stat), within)

        {:error, reason} when reason != :enoent ->
          look(rest, problem(seen, "part of it cannot be read"), within)

        _ ->
          look(rest, seen, within)
      end
    end
  end

  defp problem(seen, problem), do: %{seen | problem: seen.problem || problem}

  # A name that is not UTF-8 comes back as bytes, and is left to the user.
  defp names(path, seen) do
    with {:ok, names} <- :file.list_dir_all(path),
         true <- Enum.all?(names, &is_list/1) do
      {Enum.map(names, &List.to_string/1), seen}
    else
      {:error, :enoent} -> {[], seen}
      _ -> {[], problem(seen, "part of it cannot be read")}
    end
  end

  defp repositories(seen, path, names) do
    seen = if ".git" in names, do: update_in(seen.checkouts, &[path | &1]), else: seen
    seen = if git_dir?(names), do: update_in(seen.git_dirs, &[path | &1]), else: seen

    if HalC2.HomeMarker.name() in names,
      do: problem(seen, "it holds a folder of HAL-C2"),
      else: seen
  end

  defp git_dir?(names), do: Enum.all?(~w(HEAD objects refs), &(&1 in names))

  # Build tools link one file into many places; it takes its bytes once.
  defp count(seen, %{links: 1, size: size}), do: update_in(seen.bytes, &(&1 + size))

  defp count(seen, %{inode: inode, size: size}) do
    if inode in seen.linked,
      do: seen,
      else: %{seen | bytes: seen.bytes + size, linked: MapSet.put(seen.linked, inode)}
  end

  @uninspected "a git checkout in it could not be inspected"

  # Files of a checkout the directory is in that git does not ignore, tracked or new.
  defp around(path) do
    if Enum.any?(above(path), &File.exists?(Path.join(&1, ".git"))) do
      listing =
        ~w(ls-files --cached --others --exclude-standard --) ++
          [":(literal)" <> Path.basename(path)]

      case HalC2.Git.ok(Path.dirname(path), listing) do
        {:ok, ""} -> nil
        {:ok, _} -> "it holds files of the git checkout around it"
        {:error, _} -> "the git checkout around it could not be inspected"
      end
    end
  end

  # `ls-files -v` names the files whose changes `status` was told not to show.
  defp checkout(path) do
    with {:ok, ""} <-
           HalC2.Git.ok(
             path,
             ~w(-c core.fsmonitor=false status --porcelain --untracked-files=normal)
           ),
         {:ok, files} <- HalC2.Git.ok(path, ~w(ls-files -v)),
         false <- files =~ ~r/^[a-zS] /m do
      unpushed(path, ~w(rev-list --max-count=1 HEAD))
    else
      {:error, _} -> @uninspected
      _ -> "a git checkout in it has changes"
    end
  end

  defp repository(git_dir) do
    case File.ls(Path.join(git_dir, "worktrees")) do
      {:ok, [_ | _]} ->
        "a git repository in it has worktrees elsewhere"

      _ ->
        unpushed(git_dir, ["--git-dir", git_dir | ~w(rev-list --max-count=1 HEAD)] ++ all_refs())
    end
  end

  # Checkpoints are HAL-C2's own refs, and nobody's work.
  defp all_refs do
    for(prefix <- HalC2.Checkpoint.ref_prefixes(), do: "--exclude=#{prefix}/*") ++
      ~w(--all --reflog)
  end

  defp unpushed(path, commits) do
    case HalC2.Git.ok(path, commits ++ ~w(--not --remotes)) do
      {:ok, ""} -> nil
      {:ok, _} -> "a git checkout in it has unpushed commits"
      {:error, _} -> @uninspected
    end
  end

  # --- what may be registered -----------------------------------------------------------

  defp absolute(path) do
    if is_binary(path) and String.valid?(path) and not String.contains?(path, <<0>>) and
         Path.type(path) == :absolute,
       do: {:ok, Path.expand(path)},
       else: {:error, "it is not an absolute path"}
  end

  defp directory(path) do
    case lstat(path) do
      {:ok, %File.Stat{type: :directory} = stat} -> {:ok, stat}
      _ -> {:error, "it is not a directory"}
    end
  end

  # Why `path`, a real path, is not `thread_id`'s to have deleted. Nil when it may be. A
  # place that was fine when it was registered is asked about again before it goes.
  defp refusal(path, stat, thread_id) do
    home = place(Paths.user_home())
    threads = threads()
    {mine, others} = Enum.split_with(threads, &(&1["id"] == thread_id))
    mine = for thread <- mine, {_kind, dir} <- own(thread), do: dir

    cond do
      Path.dirname(path) == path -> "it is the root of the filesystem"
      path == home -> "it is a home folder"
      within?(home, path) -> "it holds a home folder"
      Enum.any?(mine, &within?(path, &1)) -> "it is already one of the thread's directories"
      reason = hal_c2(path, home) -> reason
      reason = project(path) -> reason
      inside_git?(path) -> "it is part of a git repository"
      mount?(path, stat) -> "it is a mount point"
      Integer.to_string(stat.uid) != HalC2.Service.uid() -> "it belongs to another user"
      Enum.any?(mine, &within?(&1, path)) -> "it holds the thread's own worktree"
      taken?(path, thread_id, threads, others) -> "it overlaps a directory of another thread"
      true -> nil
    end
  end

  # This MC's folders, those of the installed and the development HAL-C2, and the homes
  # they migrated from. Another MC's are known by the marker in them.
  defp hal_c2(path, home) do
    env = System.get_env()

    folders =
      Map.values(Paths.dirs()) ++
        Enum.flat_map(~w(hal-c2 hal-c2-dev), fn app ->
          Map.values(Paths.app_dirs(nil, env, home, Paths.platform(), app))
        end) ++
        Paths.legacy_candidates(env, home) ++
        HalC2.WorktreeLocation.roots() ++ HalC2.Scratch.roots()

    folders = folders |> Enum.uniq() |> Enum.map(&place/1)

    marked =
      [path | above(path)] ++ Enum.map(~w(config data state cache), &Path.join(path, &1))

    cond do
      Enum.any?(folders, &within?(path, &1)) -> "it belongs to HAL-C2"
      Enum.any?(folders, &within?(&1, path)) -> "it holds a folder of HAL-C2"
      Enum.any?(marked, &HalC2.HomeMarker.in?/1) -> "it belongs to HAL-C2"
      true -> nil
    end
  end

  # Those of deleted projects too: the checkout is still the user's.
  defp project(path) do
    checkouts =
      for {_, {"project", %{"workspaceRoot" => root}}} when is_binary(root) <-
            Shell.query(mc: :local, kind: "project"),
          do: place(root)

    cond do
      path in checkouts -> "it is a project's checkout"
      Enum.any?(checkouts, &within?(&1, path)) -> "it holds a project's checkout"
      Enum.any?(checkouts, &within?(path, &1)) -> "it is inside a project's checkout"
      true -> nil
    end
  end

  defp inside_git?(path) do
    Path.basename(path) == ".git" or
      Enum.any?(above(path), fn dir ->
        Enum.all?(~w(HEAD objects refs), &File.exists?(Path.join(dir, &1)))
      end)
  end

  defp mount?(path, stat) do
    path in mounts() or
      not match?(
        {:ok, %{major_device: device}} when device == stat.major_device,
        File.stat(Path.dirname(path))
      )
  end

  # A registration whose thread is gone holds nothing from anyone.
  defp taken?(path, thread_id, threads, others) do
    standing = for %{"deletedAt" => nil, "id" => id} <- threads, into: MapSet.new(), do: id

    registered =
      for record <- all(),
          record.thread_id != thread_id,
          record.thread_id in standing,
          do: record.path

    # Their temporary folders are in a folder of HAL-C2, refused already.
    owned = for thread <- others, {_kind, dir} <- worktree(thread), do: dir
    Enum.any?(registered ++ owned, &(within?(&1, path) or within?(path, &1)))
  end

  # --- helpers --------------------------------------------------------------------------

  defp threads do
    for {{_mc, id}, {"thread", row}} <- Shell.query(mc: :local, kind: "thread"),
        do: Map.put(row, "id", id)
  end

  # Tests put a mount in a directory with `:thread_directories_mounts`, a list of paths.
  defp mounts,
    do:
      HalC2.MachineFiles.Helper.mount_points() ++
        Application.get_env(:hal_c2, :thread_directories_mounts, [])

  # The path as the disk has it, links followed as far as it is there.
  defp place(path) do
    path = Path.expand(path)
    Paths.on_disk(Paths.canonical(path) || path)
  end

  # Every folder `path` is in, the nearest first.
  defp above(path) do
    case Path.dirname(path) do
      ^path -> []
      parent -> [parent | above(parent)]
    end
  end

  defp within?(path, dir), do: HalC2.Workspace.within?(dir, path)

  # Raw: a build directory holds hundreds of thousands of files.
  defp lstat(path) do
    with {:ok, info} <- :file.read_link_info(path, [:raw, time: :posix]),
         do: {:ok, File.Stat.from_record(info)}
  end

  defp encode(thread_id, stat) do
    JSON.encode!(%{
      "threadId" => thread_id,
      "device" => stat.major_device,
      "inode" => stat.inode,
      "registeredAt" => DateTime.to_iso8601(DateTime.utc_now())
    })
  end
end
