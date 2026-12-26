defmodule HalC2.MachineFiles.Share do
  @moduledoc """
  This machine's files, as the other MCs of its cluster see them
  (`HalC2.MachineFiles` on theirs calls these over the cluster link with `:erpc`).

  Only paths under this MC's live projects' roots and its threads' worktrees are
  answered, by the rules a client's reads follow (`HalC2.Workspace.real/1`): a path
  that resolves outside every root once symlinks resolve, or into the MC's own
  directories (`HalC2.Workspace.mc_protected?/1`), a `.` or `..` component, or
  anything else reads as `:enoent`, as if it were not there. The directories
  above a root are shown with only the names that lead to roots, so a member's
  folder mirrors this machine's absolute paths and nothing beside them.

  Symlinks are followed and never shown as links: one that stays inside a root
  reads as what it points at, one that leaves every root is not listed.

  Each call opens, reads or writes, and closes. Every function takes an absolute
  path and answers `{:ok, value}` or `{:error, posix}`.

  The one thing kept is a file another MC has open (`open/2`, `create/4`): a pin, a
  process here that holds it open until that MC is done with it (`:release`) or
  gone. Its id then names the pin too, so a file that took its inode number once
  it was removed is never taken for it.

  A call that names a file in a directory may take the id that directory had when
  the other MC reached it (`dir`), and is `:estale` once the directory's path names
  another, as when a symlink to it is pointed elsewhere or it is renamed and made
  again: what a process there opened or stands in stays that directory.
  """

  alias HalC2.Workspace

  # A pin no one claims, as when the call that made it timed out, is let go by then.
  @unclaimed 60_000
  # A read never returns more than this, whatever it asks for.
  @max_read 1_048_576
  # The directories above the roots: listed and entered, never changed.
  @synthetic_mode 0o040555

  @typedoc """
  A file's attributes. `id` tells files apart across calls: `{device, inode}`, or
  `{:dir, path}` for a directory above the roots. A file opened with an owner may
  also have its `pin`: pass `{id, pin}` as the id of the calls that use it.
  """
  @type attr :: %{
          optional(:pin) => pid,
          type: :directory | :regular | :other,
          mode: non_neg_integer,
          size: non_neg_integer,
          nlink: non_neg_integer,
          uid: non_neg_integer,
          gid: non_neg_integer,
          atime: integer,
          mtime: integer,
          ctime: integer,
          id: term
        }

  @doc "The roots this MC shares: its live projects' and its threads' worktrees, expanded."
  @spec roots() :: [String.t()]
  def roots do
    if :ets.whereis(HalC2.Shell) == :undefined do
      []
    else
      mc = node()

      # Only the roots are copied out of the sidebar, not its rows.
      live_project = [
        {:is_binary, {:map_get, "workspaceRoot", :"$1"}},
        {:orelse, {:not, {:is_map_key, "deletedAt", :"$1"}},
         {:==, {:map_get, "deletedAt", :"$1"}, nil}}
      ]

      worktree = [
        {:is_map_key, "worktreePath", :"$1"},
        {:is_binary, {:map_get, "worktreePath", :"$1"}},
        {:orelse, {:not, {:is_map_key, "deletedAt", :"$1"}},
         {:==, {:map_get, "deletedAt", :"$1"}, nil}}
      ]

      :ets.select(HalC2.Shell, [
        {{{mc, :_}, {"project", :"$1"}}, live_project, [{:map_get, "workspaceRoot", :"$1"}]},
        {{{mc, :_}, {"thread", :"$1"}}, worktree, [{:map_get, "worktreePath", :"$1"}]}
      ])
      |> Enum.map(&Path.expand/1)
      |> Enum.uniq()
    end
  end

  @doc """
  Walks from `path` through `names`: the attributes of each step as far as it got,
  or the error of the first when it got nowhere.
  """
  @spec walk(String.t(), [String.t()], term) :: {:ok, [attr]} | {:error, atom}
  def walk(path, names, dir \\ nil) when is_binary(path) and is_list(names) do
    roots = roots()

    with :ok <- still_dir(path, dir, roots) do
      case walk(path, names, roots, []) do
        {[], reason} when reason != nil -> {:error, reason}
        {attrs, _} -> {:ok, attrs}
      end
    end
  end

  defp walk(_at, [], _roots, acc), do: {Enum.reverse(acc), nil}

  defp walk(at, [name | rest], roots, acc) do
    next = child(at, name)

    case stat(next, roots) do
      {:ok, attr} -> walk(next, rest, roots, [attr | acc])
      {:error, reason} -> {Enum.reverse(acc), reason}
    end
  end

  @doc "The attributes of `path`."
  @spec stat(String.t()) :: {:ok, attr} | {:error, atom}
  def stat(path) when is_binary(path), do: stat(path, roots())

  @doc """
  The attributes of `path`, held open for `owner` when it is a file: its `pin` is
  let go once told `:release`, when `owner` exits, or unless told `:claim` soon.
  A file that cannot be read is not held.
  """
  @spec open(String.t(), pid | nil) :: {:ok, attr} | {:error, atom}
  def open(path, owner) when is_binary(path) and (is_pid(owner) or owner == nil),
    do: open(path, owner, roots())

  defp open(path, owner, roots) do
    with {:ok, attr} <- stat(path, roots) do
      if attr.type == :regular and owner != nil,
        do: {:ok, with({:ok, pinned} <- pin(path, owner, nil), do: pinned, else: (_ -> attr))},
        else: {:ok, attr}
    end
  end

  @doc "The entries of the directory `path` as `{name, type, id}`."
  @spec list(String.t(), term) :: {:ok, [{String.t(), atom, term}]} | {:error, atom}
  def list(path, dir \\ nil) when is_binary(path) do
    roots = roots()

    with :ok <- still_dir(path, dir, roots), do: list(path, classify(path, roots), roots)
  end

  defp list(path, classified, roots) do
    case classified do
      {:synthetic, names} ->
        entries =
          for name <- Enum.sort(names),
              {:ok, attr} <- [stat(child(path, name), roots)],
              do: {name, attr.type, attr.id}

        {:ok, entries}

      {:real, real_root} ->
        with {:ok, names} <- :prim_file.list_dir(path) do
          names = Enum.map(names, &IO.chardata_to_string/1)
          # A git may run in here, and git's start goes through the file server: only for a
          # folder marked as another MC's, with a time limit, and no MC mounts its own share.
          protected? = Workspace.mc_protected_check(Enum.map(names, &child(path, &1)))

          {:ok,
           for(
             name <- Enum.sort(names),
             not protected?.(child(path, name)),
             entry = entry(path, name, real_root),
             do: entry
           )}
        end

      :none ->
        {:error, :enoent}
    end
  end

  @doc """
  Up to `count` bytes of the file `path` from `offset`; empty at its end. With an
  `id`, `:estale` when `path` is no longer that file.
  """
  @spec read(String.t(), non_neg_integer, non_neg_integer, term) ::
          {:ok, binary} | {:error, atom}
  def read(path, offset, count, id \\ nil)
      when is_binary(path) and offset >= 0 and count >= 0 do
    opened(path, id, [:read], fn fd ->
      case :file.pread(fd, offset, min(count, @max_read)) do
        {:ok, data} -> {:ok, data}
        :eof -> {:ok, ""}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc """
  Writes `data` into the existing file `path` at `offset`; the bytes written. With
  an `id`, `:estale` when `path` is no longer that file.
  """
  @spec write(String.t(), non_neg_integer, binary, term) ::
          {:ok, non_neg_integer} | {:error, atom}
  def write(path, offset, data, id \\ nil)
      when is_binary(path) and offset >= 0 and is_binary(data) do
    opened(path, id, [:read, :write], fn fd ->
      with :ok <- :file.pwrite(fd, offset, data), do: {:ok, byte_size(data)}
    end)
  end

  @doc """
  Appends `data` to the existing file `path`, at its end as it is now even when
  someone on this machine wrote to it since; the bytes written. With an `id`,
  `:estale` when `path` is no longer that file.
  """
  @spec append(String.t(), binary, term) :: {:ok, non_neg_integer} | {:error, atom}
  def append(path, data, id \\ nil) when is_binary(path) and is_binary(data) do
    opened(path, id, [:append], fn fd ->
      with :ok <- :file.write(fd, data), do: {:ok, byte_size(data)}
    end)
  end

  @doc "Flushes the file `path`, if it is still the file `id`, to its disk."
  @spec fsync(String.t(), term) :: :ok | {:error, atom}
  def fsync(path, id) when is_binary(path), do: opened(path, id, [:read], &:file.sync/1)

  @doc "Creates the file `path`, which must not exist yet, with `mode`; opened as `open/2`."
  @spec create(String.t(), non_neg_integer, term, pid | nil) :: {:ok, attr} | {:error, atom}
  def create(path, mode, dir \\ nil, owner \\ nil) when is_binary(path) and is_integer(mode) do
    roots = roots()

    with {:ok, _} <- under_root(path, roots),
         :ok <- still_dir(Path.dirname(path), dir, roots),
         {:ok, fd} <- :file.open(path, [:write, :exclusive, :raw]) do
      :file.close(fd)
      # Its creator writes it through the fid that made it, even with a mode it may
      # not write: until no fid holds it, it is also its owner's to read and write.
      _ = chmod(path, Bitwise.bor(mode, 0o600))

      with {:error, _} <- if(owner, do: pin(path, owner, mode), else: {:error, :unowned}) do
        _ = chmod(path, mode)
        stat(path, roots)
      end
    end
  end

  @doc "Creates the directory `path` with `mode`."
  @spec mkdir(String.t(), non_neg_integer, term) :: {:ok, attr} | {:error, atom}
  def mkdir(path, mode, dir \\ nil) when is_binary(path) and is_integer(mode) do
    roots = roots()

    with {:ok, _} <- under_root(path, roots),
         :ok <- still_dir(Path.dirname(path), dir, roots),
         :ok <- :prim_file.make_dir(path) do
      _ = chmod(path, mode)
      stat(path, roots)
    end
  end

  @doc "Removes the file (`:file`) or empty directory (`:dir`) `path`; never a root."
  @spec remove(String.t(), :file | :dir, term) :: :ok | {:error, atom}
  def remove(path, kind, dir \\ nil) when is_binary(path) and kind in [:file, :dir] do
    roots = roots()

    with {:ok, _} <- under_root(path, roots),
         :ok <- still_dir(Path.dirname(path), dir, roots) do
      if kind == :dir, do: :prim_file.del_dir(path), else: :prim_file.delete(path)
    end
  end

  @doc """
  Renames `from` to `to`, both under a root and neither one, from the directory
  `from_dir` to `to_dir`.
  """
  @spec rename(String.t(), String.t(), term, term) :: :ok | {:error, atom}
  def rename(from, to, from_dir \\ nil, to_dir \\ nil) when is_binary(from) and is_binary(to) do
    roots = roots()

    with {:ok, _} <- under_root(from, roots),
         {:ok, _} <- under_root(to, roots),
         :ok <- still_dir(Path.dirname(from), from_dir, roots),
         :ok <- still_dir(Path.dirname(to), to_dir, roots),
         do: :prim_file.rename(from, to)
  end

  @doc """
  Changes what `changes` names of `path`: `:size` truncates or extends it, `:mode`
  sets its permissions, `:atime` and `:mtime` set its times, each to a POSIX time
  or `:now`. The new attributes. With an `id`, `:estale` when `path` is no longer
  that file.
  """
  @spec setattr(String.t(), map, term) :: {:ok, attr} | {:error, atom}
  def setattr(path, changes, id \\ nil) when is_binary(path) and is_map(changes) do
    roots = roots()

    with {:ok, _} <- real(path, roots),
         :ok <- still(path, id),
         :ok <- truncate(path, changes[:size], id),
         :ok <- chmod(path, changes[:mode]),
         :ok <- touch(path, changes[:atime], changes[:mtime]),
         do: stat(path, roots)
  end

  # --- the rules ---------------------------------------------------------------------

  # Where a path stands: under a root (with that root's real path), above some roots
  # (with the names leading on to them), or nowhere the share answers for.
  defp classify(path, roots) do
    if clean?(path) do
      under = for root <- roots, Workspace.within?(root, path), do: Workspace.real(root)

      cond do
        under != [] ->
          real = Workspace.real(path)

          case Enum.find(under, &Workspace.within?(&1, real)) do
            nil -> :none
            real_root -> if Workspace.mc_protected?(real), do: :none, else: {:real, real_root}
          end

        (names = toward(path, roots)) != [] ->
          {:synthetic, names}

        true ->
          :none
      end
    else
      :none
    end
  end

  # An absolute path with no empty, `.` or `..` component: what a member asks for.
  defp clean?("/"), do: true

  defp clean?("/" <> rest) do
    not String.contains?(rest, <<0>>) and
      Enum.all?(String.split(rest, "/"), &(&1 not in ["", ".", ".."]))
  end

  defp clean?(_path), do: false

  # The names under `path` that lead to roots below it.
  defp toward(path, roots) do
    prefix = if path == "/", do: "/", else: path <> "/"

    for root <- roots,
        root != path,
        String.starts_with?(root, prefix),
        uniq: true,
        do: root |> binary_part(byte_size(prefix), byte_size(root) - byte_size(prefix)) |> first()
  end

  defp first(relative), do: relative |> String.split("/", parts: 2) |> hd()

  defp child("/", name), do: "/" <> name
  defp child(path, name), do: path <> "/" <> name

  defp stat(path, roots) do
    case classify(path, roots) do
      {:real, _} -> real_stat(path)
      {:synthetic, _} -> {:ok, synthetic(path)}
      :none -> {:error, :enoent}
    end
  end

  # Under a root: its real path. The directories above the roots are not changed.
  defp real(path, roots) do
    case classify(path, roots) do
      {:real, real_root} -> {:ok, real_root}
      {:synthetic, _} -> {:error, :eacces}
      :none -> {:error, :enoent}
    end
  end

  # A path under a root that may not exist yet, and is not a root itself.
  defp under_root(path, roots) do
    if path in roots, do: {:error, :eacces}, else: real(path, roots)
  end

  # A directory entry, unless it is a symlink that leaves the root or leads nowhere.
  defp entry(dir, name, real_root) do
    path = child(dir, name)

    case lstat(path) do
      {:ok, %File.Stat{type: :symlink}} ->
        with true <- Workspace.within?(real_root, Workspace.real(path)),
             {:ok, attr} <- real_stat(path),
             do: {name, attr.type, attr.id},
             else: (_ -> nil)

      {:ok, stat} ->
        attr = attr(stat)
        {name, attr.type, attr.id}

      {:error, _} ->
        nil
    end
  end

  # `fun` with `path` open, once it is under a root, a regular file, and the file
  # `id` names if there is one.
  defp opened(path, id, modes, fun) do
    with {:ok, _} <- real(path, roots()),
         :ok <- regular(path),
         {:ok, fd} <- :file.open(path, [:binary, :raw | modes]) do
      try do
        with :ok <- same(fd, id), do: fun.(fd)
      after
        :file.close(fd)
      end
    end
  end

  # The directory `path` is still the one `id` names, if one is named.
  defp still_dir(_path, nil, _roots), do: :ok

  defp still_dir(path, id, roots) do
    case stat(path, roots) do
      {:ok, %{type: :directory, id: ^id}} -> :ok
      _ -> {:error, :estale}
    end
  end

  defp still(_path, nil), do: :ok

  defp still(path, id) do
    with {:ok, stat} <- file_stat(path), do: is(stat, id)
  end

  defp same(_fd, nil), do: :ok

  defp same(fd, id) do
    with {:ok, info} <- :file.read_file_info(fd, [:raw]), do: is(File.Stat.from_record(info), id)
  end

  # While its pin holds the file, no other can have its inode number.
  defp is(stat, {{_, _} = id, pin}), do: with(:ok <- is(stat, id), do: held(pin))

  defp is(stat, id),
    do: if({stat.major_device, stat.inode} == id, do: :ok, else: {:error, :estale})

  # A pin of this MC before it restarted is not of this node any more.
  defp held(pin) do
    if node(pin) == node() and Process.alive?(pin), do: :ok, else: {:error, :estale}
  rescue
    ArgumentError -> {:error, :estale}
  end

  # The file `path` held open by a new process, with the attributes of what it holds.
  defp pin(path, owner, mode) do
    caller = self()
    {pin, ref} = spawn_monitor(fn -> hold(path, owner, caller, mode) end)

    receive do
      {^pin, answer} ->
        Process.demonitor(ref, [:flush])
        answer

      {:DOWN, ^ref, :process, ^pin, _reason} ->
        {:error, :eio}
    end
  end

  # A file just created holds its own `mode` back until it is let go (`create/4`),
  # and takes it then unless someone changed its mode since.
  defp hold(path, owner, caller, mode) do
    with {:ok, fd} <- :file.open(path, [:read, :raw, :binary]),
         {:ok, info} <- :file.read_file_info(fd, [:raw, time: :posix]) do
      ref = Process.monitor(owner)
      held = attr(File.Stat.from_record(info))
      send(caller, {self(), {:ok, Map.put(held, :pin, self())}})
      wait(ref, @unclaimed)

      with true <- mode != nil,
           {:ok, now} <- real_stat(path),
           true <- now.id == held.id and now.mode == held.mode,
           do: chmod(path, mode)
    else
      error -> send(caller, {self(), error})
    end
  end

  # Until it is released or its owner exits; only so long until it is claimed.
  defp wait(ref, timeout) do
    receive do
      :claim -> wait(ref, :infinity)
      :release -> :ok
      {:DOWN, ^ref, :process, _owner, _reason} -> :ok
    after
      timeout -> :ok
    end
  end

  # Only regular files are read and written: opening a fifo or a device would wait
  # for someone else, or do something other than read a file.
  defp regular(path) do
    case file_stat(path) do
      {:ok, %File.Stat{type: :regular}} -> :ok
      {:ok, %File.Stat{type: :directory}} -> {:error, :eisdir}
      {:ok, _other} -> {:error, :eacces}
      {:error, reason} -> {:error, reason}
    end
  end

  defp real_stat(path) do
    with {:ok, stat} <- file_stat(path), do: {:ok, attr(stat)}
  end

  defp attr(%File.Stat{} = stat) do
    %{
      type: if(stat.type in [:directory, :regular], do: stat.type, else: :other),
      mode: stat.mode,
      size: stat.size,
      nlink: stat.links,
      uid: stat.uid,
      gid: stat.gid,
      atime: stat.atime,
      mtime: stat.mtime,
      ctime: stat.ctime,
      id: {stat.major_device, stat.inode}
    }
  end

  defp synthetic(path) do
    %{
      type: :directory,
      mode: @synthetic_mode,
      size: 0,
      nlink: 2,
      uid: 0,
      gid: 0,
      atime: 0,
      mtime: 0,
      ctime: 0,
      id: {:dir, path}
    }
  end

  defp truncate(_path, nil, _id), do: :ok

  defp truncate(path, size, id) when is_integer(size) and size >= 0 do
    opened(path, id, [:read, :write], fn fd ->
      with {:ok, _} <- :file.position(fd, size), do: :file.truncate(fd)
    end)
  end

  defp chmod(_path, nil), do: :ok

  defp chmod(path, mode) when is_integer(mode),
    do: write_info(path, %File.Stat{mode: Bitwise.band(mode, 0o7777)})

  defp touch(_path, nil, nil), do: :ok

  # The OS sets both times at once, so the one not asked for is kept as it is.
  defp touch(path, atime, mtime) do
    with {:ok, stat} <- file_stat(path) do
      write_info(path, %File.Stat{atime: time(atime, stat.atime), mtime: time(mtime, stat.mtime)})
    end
  end

  defp time(nil, kept), do: kept
  defp time(:now, _kept), do: System.os_time(:second)
  defp time(time, _kept) when is_integer(time), do: time

  # Every file call goes straight to the OS (`raw`, `:prim_file`), never through
  # this VM's file server: a process of this VM that reads through a member's folder
  # holds that server until its answer comes, which may be from here.
  defp file_stat(path) do
    with {:ok, info} <- :file.read_file_info(path, [:raw, time: :posix]),
         do: {:ok, File.Stat.from_record(info)}
  end

  defp lstat(path) do
    with {:ok, info} <- :file.read_link_info(path, [:raw, time: :posix]),
         do: {:ok, File.Stat.from_record(info)}
  end

  # The fields `stat` leaves nil are not changed.
  defp write_info(path, stat) do
    info =
      stat
      |> File.Stat.to_record()
      |> Tuple.to_list()
      |> Enum.map(&if(&1 == nil, do: :undefined, else: &1))
      |> List.to_tuple()

    :file.write_file_info(path, info, [:raw, time: :posix])
  end
end
