defmodule HalC2.FileSave do
  @moduledoc """
  Saves the text of a user's file, so a save that fails leaves the file as it was.

  The text is written beside the file and renamed over it once it is all on the disk:
  a full disk, or an MC killed half way, leaves the old text whole, and a reader sees
  the old text or the new. What is renamed over the file has its mode, owner, group,
  access list and extended attributes, or the rename is not made.

  A file that a rename would take something from is written in place instead: one with
  other hard links, another owner's, one in a folder this MC cannot write in or with an
  attribute it cannot carry, one another file system is mounted on, and every file that
  is there on Windows (its access list and streams cannot be carried from here). A save
  that fails there puts the old text back. **An MC killed in the middle of one can leave
  part of each text**: nothing that writes in place can prevent it, which is why it is
  only for these.

  `config :hal_c2, file_write:` stands in for the write and `file_rename:` for the
  rename in tests (`HalC2.Paths.rename_waiting/3`).
  """

  alias HalC2.Paths

  # What is beside the file while it is saved, before 16 hex digits: the text of a new
  # file, or a folder holding the text of one that is there.
  @beside ".hal-c2-save."
  @text "text"

  # A save that finds the disk full fails: writing in place would need the room too.
  @full [:enospc, :edquot]
  # A rename refused for what the file or its folder is, not for what went wrong.
  @not_renamed [:eacces, :ebusy, :eperm, :exdev]

  @type reason :: File.posix() | {:not_put_back, File.posix()}

  @doc """
  Makes `contents` the text of `path`, which is the file itself: a link there is refused,
  so a caller that saves through one says where it leads. A file that is not there is
  made; one this fails to save is as it was, or still not there.

  `allowed?` says of a path beside the file whether the caller could save that too (its
  containment checks); a file with nothing allowed beside it is written in place.

  Saves of one file on this MC wait for each other.
  """
  @spec write(Path.t(), binary, (Path.t() -> boolean)) :: :ok | {:error, reason}
  def write(path, contents, allowed? \\ fn _beside -> true end) do
    :global.trans(
      {{__MODULE__, path}, self()},
      fn -> save(path, contents, allowed?) end,
      [node()]
    )
  end

  @doc "What `reason` is to a user: `no space left on device`."
  @spec format_error(reason | term) :: String.t()
  def format_error({:not_put_back, reason}),
    do: "#{format_error(reason)}, and its old text could not all be put back"

  def format_error(reason), do: reason |> :file.format_error() |> to_string()

  # Callers pass a path they checked.
  # sobelow_skip ["Traversal.FileModule"]
  defp save(path, contents, allowed?) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular} = stat} -> replace(path, stat, contents, allowed?)
      {:ok, %File.Stat{type: :symlink}} -> {:error, :eloop}
      # A folder says it is one, and a pipe or a device has no old text to keep.
      {:ok, _other} -> File.write(path, contents)
      {:error, :enoent} -> create(path, contents, allowed?)
      {:error, reason} -> {:error, reason}
    end
  end

  # --- a new file ---------------------------------------------------------------------

  # Staged as a file, not in a folder: made in the same folder, it gets the mode and
  # access list the file itself would have been made with.
  defp create(path, contents, allowed?) do
    beside = beside(path)

    if allowed?.(beside) do
      made =
        staged(beside, &new_file/1, fn ->
          with :ok <- fill(beside, contents), do: Paths.rename_waiting(beside, path)
        end)

      with {:not_made, reason} <- made, do: {:error, reason}
    else
      {:error, :eacces}
    end
  end

  # --- a file that is there -----------------------------------------------------------

  defp replace(path, stat, contents, allowed?) do
    # Opened without emptying it: a file this MC may not write is refused as ever,
    # though it could be renamed over.
    with {:ok, file} <- :file.open(path, [:read, :write, :raw, :binary]) do
      try do
        with :in_place <- rename_over(path, stat, contents, allowed?),
             do: write_in_place(file, contents)
      after
        :file.close(file)
      end
    end
  end

  defp rename_over(path, stat, contents, allowed?) do
    beside = beside(path)

    if stat.links == 1 and not windows?() and allowed?.(beside) do
      text = Path.join(beside, @text)

      made =
        staged(beside, &private_folder/1, fn ->
          with :ok <- new_file(text),
               :ok <- carry(path, text),
               :ok <- fill(text, contents) do
            case Paths.rename_waiting(text, path) do
              {:error, reason} when reason in @not_renamed -> :in_place
              renamed -> renamed
            end
          end
        end)

      case made do
        {:not_made, reason} when reason in @full -> {:error, reason}
        {:not_made, _reason} -> :in_place
        done -> done
      end
    else
      :in_place
    end
  end

  # Nobody else can enter the folder, so the file in it is never open to more people than
  # the one it replaces, not even before it has that one's mode.
  # sobelow_skip ["Traversal.FileModule"]
  defp private_folder(dir) do
    with :ok <- File.mkdir(dir),
         {:error, reason} <- File.chmod(dir, 0o700) do
      File.rmdir(dir)
      {:error, reason}
    end
  end

  # Gives the empty file `text` the mode, owner, group, access list and extended
  # attributes of `path`, and looks whether it has them: `cp` says nothing of an owner it
  # could not set, or of an access list the new file has from its folder.
  defp carry(path, text) do
    with :ok <- copy_attributes(path, text),
         {:ok, seen} <- attributes(path),
         {:ok, ^seen} <- attributes(text) do
      :ok
    else
      _ -> :in_place
    end
  end

  # macOS's `cp` copies a file's attributes only with its text, which `fill/2` replaces.
  # A `cp` that knows no `--attributes-only` fails, and the file is written in place.
  defp copy_attributes(path, text) do
    flags =
      if match?({:unix, :darwin}, os_type()),
        do: ["-p"],
        else: ["--attributes-only", "--preserve=all,xattr"]

    with {:ok, _said} <- run("cp", flags ++ ["--", path, text]), do: :ok
  end

  # `ls` marks a mode that is not all there is to a file's access (`+`, an access list).
  # sobelow_skip ["Traversal.FileModule"]
  defp attributes(path) do
    with {:ok, %File.Stat{mode: mode, uid: uid, gid: gid}} <- File.stat(path),
         {:ok, line} <- run("ls", ["-ldnq", "--", path]) do
      {:ok, {mode, uid, gid, line |> String.split(" ", parts: 2) |> hd()}}
    end
  end

  defp run(program, args) do
    case HalC2.Command.run(program, args, env: [{"LC_ALL", "C"}], timeout: 10_000) do
      {:ok, %{code: 0, stdout: said}} -> {:ok, said}
      _ -> :error
    end
  end

  # --- in place -----------------------------------------------------------------------

  # What can fail for want of room comes first and touches none of the old text: the part
  # past its end. The file is never emptied, so what it has on the disk stays its own, and
  # it is cut to size last, when nothing is left to fail.
  defp write_in_place(file, contents) do
    size = byte_size(contents)

    with {:ok, old_size} <- :file.position(file, :eof),
         shared = min(old_size, size),
         {:ok, old} <- read(file, shared) do
      with {:grown, :ok} <-
             {:grown, put(file, shared, binary_part(contents, shared, size - shared))},
           :ok <- put(file, 0, binary_part(contents, 0, shared)),
           :ok <- sync(file),
           :ok <- cut(file, size) do
        :ok
      else
        {:grown, {:error, reason}} -> put_back(file, "", old_size, reason)
        {:error, reason} -> put_back(file, old, old_size, reason)
      end
    end
  end

  defp put_back(file, old, size, reason) do
    with :ok <- put(file, 0, old),
         :ok <- cut(file, size),
         :ok <- sync(file) do
      {:error, reason}
    else
      _ -> {:error, {:not_put_back, reason}}
    end
  end

  defp read(_file, 0), do: {:ok, ""}

  defp read(file, size) do
    case :file.pread(file, 0, size) do
      {:ok, old} when byte_size(old) == size -> {:ok, old}
      {:error, reason} -> {:error, reason}
      _short -> {:error, :eio}
    end
  end

  # --- writing ------------------------------------------------------------------------

  # Whoever has a file, or a link, at `path` keeps it.
  defp new_file(path) do
    with {:ok, file} <- :file.open(path, [:write, :exclusive, :raw]), do: :file.close(file)
  end

  defp fill(path, contents) do
    with {:ok, file} <- :file.open(path, [:read, :write, :raw, :binary]) do
      written =
        with :ok <- cut(file, 0),
             :ok <- put(file, 0, contents),
             do: sync(file)

      # A network drive can say only here that the text did not fit.
      closed = :file.close(file)
      with :ok <- written, do: closed
    end
  end

  defp put(_file, _at, ""), do: :ok

  defp put(file, at, text) do
    write = Application.get_env(:hal_c2, :file_write, &:file.write/2)
    with {:ok, _at} <- :file.position(file, at), do: write.(file, text)
  end

  defp cut(file, size) do
    with {:ok, _at} <- :file.position(file, size), do: :file.truncate(file)
  end

  # Some file systems have no sync to ask for.
  defp sync(file) do
    case :file.sync(file) do
      {:error, reason} when reason in [:einval, :enotsup] -> :ok
      synced -> synced
    end
  end

  # --- what is beside the file ----------------------------------------------------------

  defp beside(path) do
    hex = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    Path.join(Path.dirname(path), @beside <> hex)
  end

  # `fun`'s answer, with `beside` made for it by `make` and gone after, whatever happens;
  # `{:not_made, reason}` when it could not be made. A note of it is kept meanwhile for
  # `sweep/0`, which nothing depends on: a disk too full for the note fails the save itself.
  # sobelow_skip ["Traversal.FileModule"]
  defp staged(beside, make, fun) do
    note = note(beside)

    case make.(beside) do
      :ok ->
        try do
          fun.()
        after
          if remove(beside) == :ok and note, do: File.rm(note)
        end

      {:error, reason} ->
        if note, do: File.rm(note)
        {:not_made, reason}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp remove(beside) do
    case File.lstat(beside) do
      {:ok, %File.Stat{type: :directory}} ->
        File.rm(Path.join(beside, @text))
        File.rmdir(beside)

      {:ok, %File.Stat{type: :regular}} ->
        File.rm(beside)

      {:error, reason} when reason in [:enoent, :enotdir] ->
        :ok

      other ->
        other
    end
  end

  # The note's name says who saves (the OS process, then the process in it) and ends as
  # the name beside the file does; its text is the path.
  # sobelow_skip ["Traversal.FileModule"]
  defp note(beside) do
    if notes?() do
      @beside <> hex = Path.basename(beside)
      pid = self() |> :erlang.pid_to_list() |> to_string() |> String.trim("<") |> String.trim(">")
      note = Path.join(notes_dir(), "#{System.pid()}-#{pid}-#{hex}")
      File.mkdir(notes_dir())
      if File.write(note, beside, [:exclusive]) == :ok, do: note
    end
  end

  defp notes_dir, do: Path.join(Paths.state_dir(), "saves")

  # Off in tests, which would otherwise note their saves in this machine's own MC.
  defp notes?, do: Application.get_env(:hal_c2, :file_save_notes, true)

  @doc """
  Removes what saves cut off by a kill left beside the files, by the notes they kept, so
  nothing is looked for in a project and no file is taken for one. A save still running,
  in this OS process or another on the same home, keeps its own. What cannot be removed
  now (its drive is away) is left for the next sweep.
  """
  # The notes are this MC's own, and a path in one is removed only with the random name the
  # note itself has.
  # sobelow_skip ["Traversal.FileModule"]
  def sweep do
    names = if notes?(), do: File.ls(notes_dir()), else: {:ok, []}

    for {:ok, names} <- [names],
        name <- names,
        [os_pid, pid, hex] <- [String.split(name, "-")],
        ended?(os_pid, pid),
        note = Path.join(notes_dir(), name),
        {:ok, beside} <- [File.read(note)] do
      # A note cut off itself was written before anything was made.
      swept = if Path.basename(beside) == @beside <> hex, do: remove(beside), else: :ok
      if swept == :ok, do: File.rm(note)
    end

    :ok
  end

  # An id used again only keeps a leftover a while longer.
  defp ended?(os_pid, pid) do
    if os_pid == System.pid(),
      do: not Process.alive?(:erlang.list_to_pid(~c"<#{pid}>")),
      else: HalC2.Subprocess.Orphans.gone?(String.to_integer(os_pid))
  end

  defp windows?, do: match?({:win32, _}, os_type())
  defp os_type, do: Application.get_env(:hal_c2, :os_type, :os.type())
end
