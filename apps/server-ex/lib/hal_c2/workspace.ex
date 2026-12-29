defmodule HalC2.Workspace do
  @moduledoc """
  A project's files for clients (`projects.searchEntries`, `listEntries`,
  `listIgnoredFiles`, `readFile`, `searchContents`, `writeFile`): the composer's
  @-mentions, the file tree and viewer, and search.

  Entries come from git where the root is in a repository (tracked and untracked files
  that are not ignored), else from a bounded walk, as for a root the repository around it
  ignores; at most 25,000, kept a few seconds (`invalidate/1` ends that when a turn
  ends). A link is an entry of its target's kind, and neither the entries nor a content
  search go through one. This process has one task at a time list a root, however many
  callers wait for it; a caller waits a few seconds for a newer list than the last good
  one, then takes that. Content search runs ripgrep, and
  answers with what it found once its time is up. Literal
  search falls back to git grep where ripgrep is missing; regex search then explains
  that it needs ripgrep. Writes, and reads by a relative path, stay inside
  the workspace root, symlinks included; a write by an absolute path only replaces a
  text file already there, as one read by that path is edited. `~/` is this MC's
  home wherever the client runs, so a path that starts with it is an absolute one.

  Names are used as they are: `" draft.txt "` and `draft.txt` are two files.

  That write reaches any such file the MC's user can write (`~/.bashrc` as much as a
  report the agent left in `/tmp`), which is as much as a shell can do, so a session
  needs `terminal:operate` for it. A relative write whose canonical root is not a
  registered project or worktree needs that scope too (`HalC2.Rpc.required_scope/2`).
  Nothing here ties the path to the thread.

  The MC's own directories are the one exception to host-wide reads: they hold the
  credentials every scope is checked against (`access-token`, `secrets/`, the
  cluster key, the databases), so no client file RPC reads, lists, searches or
  writes inside them at any scope (`mc_protected?/1`). Thread worktrees live under
  the data directory and stay usable. The directories of another MC inside a
  repository are kept the same way (`HalC2.Workspace.OtherHomes`).

  On Windows a path on a share is only looked up in a project kept there, whether it is
  the folder asked for or the file (`HalC2.Workspace.NetworkPath`).
  """

  use GenServer

  alias HalC2.Workspace.{NetworkPath, OtherHomes}

  @table __MODULE__
  @max_entries 25_000
  @max_ignored 200
  @ttl_ms 10_000
  # How long a list is good for when none newer can be had, how long a caller that has it
  # waits for one, and how long listing a root may take.
  @stale_ms 5 * 60_000
  @rescan_wait_ms 3_000
  @scan_ms 60_000
  # How long a content search may run: a desktop calls a request slow after 15 s, and a
  # first search of 170,000 files, none of them in the page cache, took 2 s.
  @content_search_ms 10_000
  @read_max_bytes 1_048_576
  @read_chunk_bytes 65_536
  @bom "\uFEFF"
  @image_read_max_bytes 10 * 1_048_576
  @chat_image_extensions ~w(.avif .bmp .gif .jpeg .jpg .png .svg .tif .tiff .webp)
  @image_extensions ~w(.png .jpg .jpeg .gif .webp .svg .bmp .ico .avif .tiff)
  @walk_skip ~w(.git node_modules .hg .svn _build deps target dist .next .convex)

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    state = idle()
    # In a task: a leftover can be on a drive that hangs.
    {:ok, _} = Task.Supervisor.start_child(state.tasks, &HalC2.FileSave.sweep/0)
    {:ok, state}
  end

  defp idle do
    {:ok, tasks} = Task.Supervisor.start_link()
    %{tasks: tasks, scans: %{}}
  end

  # The version before kept no state, and lists of another shape.
  @impl true
  def code_change(_version, nil, _extra) do
    :ets.delete_all_objects(@table)
    {:ok, idle()}
  end

  def code_change(_version, state, _extra), do: {:ok, state}

  @doc """
  Has a root's entries listed again when they are next asked for (a turn may have changed
  its files), and tells the Space pages that are files of it to look again
  (`HalC2.Space.Files`).
  """
  def invalidate(root) do
    HalC2.Space.Files.changed(root)
    changed(root)
  end

  defp changed(root) do
    GenServer.call(__MODULE__, {:changed, canonical_root(root)})
  catch
    :exit, _ -> :ok
  end

  # `scans` holds the task listing each root, with the callers waiting for it. Those that
  # asked after the root changed wait for the scan after it (`next`). One that ran out of
  # time stays, `overdue`, until its task is gone, so a folder that hangs holds one task.
  @impl true
  def handle_call({:scan, root}, from, state) do
    case {state.scans[root], cached(root)} do
      {nil, {:fresh, _value}} -> {:reply, :ok, state}
      {nil, _stale} -> {:noreply, start_scan(state, root, [from])}
      {%{overdue: true}, _} -> {:reply, {:error, overdue()}, state}
      {%{changed: true}, _} -> {:noreply, wait_for(state, root, :next, from)}
      {_scan, _} -> {:noreply, wait_for(state, root, :waiting, from)}
    end
  end

  def handle_call({:changed, root}, _from, state) do
    :ets.update_element(@table, root, {4, false})

    {:reply, :ok, if(state.scans[root], do: put_in(state.scans[root].changed, true), else: state)}
  end

  @impl true
  def handle_info({ref, :ok}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish_scan(state, ref, :ok)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    message =
      case reason do
        {%{__exception__: true} = error, _stack} -> Exception.message(error)
        _ -> "Listing the project's files failed: #{inspect(reason)}"
      end

    {:noreply, finish_scan(state, ref, {:error, message})}
  end

  # Killing the task stops the git it runs (`ls_files/2`).
  def handle_info({:overdue, root, ref}, state) do
    case state.scans[root] do
      %{task: %Task{ref: ^ref, pid: pid}} = scan ->
        Process.exit(pid, :kill)
        for from <- scan.waiting ++ scan.next, do: GenServer.reply(from, {:error, overdue()})
        {:noreply, put_in(state.scans[root], %{scan | overdue: true, waiting: [], next: []})}

      _ ->
        {:noreply, state}
    end
  end

  defp start_scan(state, root, waiting) do
    task =
      Task.Supervisor.async_nolink(state.tasks, fn ->
        value = scan(root, cached(root) != nil)
        # Fresh only once `finish_scan/3` knows the root has not changed since.
        :ets.insert(@table, {root, now(), value, false})
        :ok
      end)

    timer = Process.send_after(self(), {:overdue, root, task.ref}, scan_ms())
    scan = %{task: task, timer: timer, waiting: waiting, next: [], changed: false, overdue: false}
    put_in(state.scans[root], scan)
  end

  defp wait_for(state, root, list, from),
    do: update_in(state.scans[root][list], &[from | &1])

  defp finish_scan(state, ref, reply) do
    case Enum.find(state.scans, fn {_root, scan} -> scan.task.ref == ref end) do
      {root, scan} ->
        Process.cancel_timer(scan.timer)
        if reply == :ok and not scan.changed, do: :ets.update_element(@table, root, {4, true})
        for from <- scan.waiting, do: GenServer.reply(from, reply)
        state = %{state | scans: Map.delete(state.scans, root)}
        if scan.next == [], do: state, else: start_scan(state, root, scan.next)

      nil ->
        state
    end
  end

  defp overdue, do: "Listing the project's files took longer than #{div(scan_ms(), 1_000)} s."

  defp scan_ms, do: Application.get_env(:hal_c2, :workspace_scan_ms, @scan_ms)
  defp now, do: System.monotonic_time(:millisecond)

  @doc """
  The paths of the files under `root` as they are now, relative to it and not cached:
  what the entries list, but only files that are there.
  """
  def files(root) do
    root = Path.expand(root)
    {entries, _truncated} = scan(root)

    for %{"kind" => "file", "path" => path} <- entries,
        File.regular?(Path.join(root, path)),
        do: path
  end

  # --- RPCs ------------------------------------------------------------------------

  @doc "`projects.searchEntries`: files and folders matching a fuzzy query."
  def search_entries(%{"cwd" => cwd} = input) do
    limit = input["limit"] || 50

    with {:ok, root} <- root(cwd, "ProjectSearchEntriesError"),
         {:ok, {entries, _truncated}} <- index(root, "ProjectSearchEntriesError") do
      query =
        input["query"]
        |> to_string()
        |> String.trim()
        |> String.trim_leading("@")
        |> trim_leading_dots()

      matches =
        entries
        # An image search is about the files, whatever kind was also named.
        |> Enum.filter(
          &if(input["imageOnly"] == true,
            do: &1["kind"] == "file",
            else: input["kind"] in [nil, &1["kind"]]
          )
        )
        |> Enum.filter(&(input["imageOnly"] != true or image?(&1["path"])))
        |> rank(root, String.downcase(query))

      matches = nested_worktree_files(root, entries, input) ++ matches
      {:ok, %{"entries" => Enum.take(matches, limit), "truncated" => length(matches) > limit}}
    end
  end

  # The files of ignored worktrees inside the project that the query names in full, from
  # the project or from the worktree: the entries leave those out, and a thread working in
  # one links to them. Only the worktrees git knows of, so no other ignored file is found.
  defp nested_worktree_files(root, entries, input) do
    query = input["query"] |> to_string() |> String.trim_leading("@") |> normalize()

    if String.contains?(query, "/") and Path.type(query) == :relative and
         input["kind"] != "directory" and (input["imageOnly"] != true or image?(query)) and
         not Enum.any?(entries, &String.ends_with?("/" <> &1["path"], "/" <> query)) do
      for worktree <- nested_worktrees(root),
          path <- [query, "#{worktree}/#{query}"],
          within?(worktree, path),
          {:ok, full} <- [inside_file(root, path, fn _, message -> {:error, message} end)],
          not in_git?(root, path) and not in_git?(root, Path.relative_to(real(full), root)),
          target_kind(full) == "file",
          uniq: true,
          do: %{"path" => path, "kind" => "file"}
    else
      []
    end
  end

  defp in_git?(root, path) do
    segments = Path.split(path)
    ".git" in segments or git_folder?(root, segments)
  end

  defp nested_worktrees(root) do
    case HalC2.Git.ok(root, ~w(worktree list --porcelain -z), timeout: 5_000) do
      {:ok, out} ->
        for "worktree " <> rest <- String.split(out, <<0, 0>>),
            worktree = rest |> String.split(<<0>>) |> hd() |> real(),
            worktree != root and within?(root, worktree),
            do: Path.relative_to(worktree, root)

      _ ->
        []
    end
  end

  @doc """
  `projects.listEntries`: the whole index, or one directory's children. An absolute
  `directoryPath` is a folder on the host, whose entries come back under their full
  paths, for the sessions `read_file/1` reads a host file for.
  """
  def list_entries(%{"cwd" => cwd} = input) do
    with {:ok, root} <- root(cwd, "ProjectListEntriesError") do
      case input["directoryPath"] do
        nil ->
          with {:ok, {entries, truncated}} <- index(root, "ProjectListEntriesError"),
               do: {:ok, %{"entries" => entries, "truncated" => truncated}}

        directory ->
          list_directory(root, directory)
      end
    end
  end

  @doc """
  `projects.listIgnoredFiles`: the checkout's gitignored files, which a clone of it on
  another machine lacks (`.env`), in path order. A folder that is ignored itself
  (`node_modules`) is left out whole, as are links. `query` keeps the paths that
  contain it, in any capitals, before the list is cut at #{@max_ignored} (`truncated`), so
  a search reaches every file. A folder outside git has none.
  """
  def list_ignored_files(%{"cwd" => cwd} = input) do
    tag = "ProjectListEntriesError"

    # Not `ls-files --directory`: it folds a folder of only ignored files into one entry.
    args =
      ~w(-c core.fsmonitor=false status --porcelain=v1 -z --ignored=matching
         --untracked-files=normal --no-renames --ignore-submodules=all -- .)

    with {:ok, root} <- root(cwd, tag),
         {:ok, prefix} <- HalC2.Git.run(root, ~w(rev-parse --show-prefix), timeout: 10_000),
         {:ok, git} <- HalC2.Git.run(root, args, timeout: 10_000, max_bytes: 4_000_000) do
      query = input["query"] |> to_string() |> String.trim() |> String.downcase()

      files =
        git
        |> ignored_paths(String.replace_suffix(prefix.out, "\n", ""))
        |> Enum.filter(&String.contains?(String.downcase(&1), query))
        |> Enum.sort()
        |> Stream.chunk_every(@max_ignored)
        |> Stream.flat_map(&ignored_files(root, &1))
        |> Enum.take(@max_ignored + 1)

      {:ok,
       %{
         "files" => Enum.take(files, @max_ignored),
         "truncated" => git.truncated or length(files) > @max_ignored
       }}
    else
      {:error, %{}} = refused -> refused
      {:error, reason} -> entries_error(tag, cwd, "directory_list_failed", reason)
    end
  end

  defp ignored_files(root, paths) do
    protected? = mc_protected_check(Enum.map(paths, &Path.join(root, &1)))

    for path <- paths,
        full = Path.join(root, path),
        {:ok, %File.Stat{type: :regular, size: size}} <- [File.lstat(full)],
        not protected?.(full),
        do: %{"path" => path, "byteLength" => size}
  end

  # Not a repository, or one git will not read: no ignored files to speak of.
  defp ignored_paths(%{status: status, truncated: false}, _prefix) when status != 0, do: []

  # The paths below `prefix`, the root's place in its repository: git names them from the top.
  defp ignored_paths(%{out: out, truncated: truncated}, prefix) do
    entries = String.split(out, <<0>>)
    # Output cut at its limit ends inside a path.
    entries = if truncated, do: Enum.drop(entries, -1), else: entries

    for "!! " <> path <- entries,
        String.valid?(path) and String.starts_with?(path, prefix),
        path = binary_part(path, byte_size(prefix), byte_size(path) - byte_size(prefix)),
        path != "" and not String.ends_with?(path, "/"),
        do: path
  end

  @doc """
  `projects.readFile`: up to 1 MB of a text file inside the root, or up to 10 MB of
  an image as base64 (`encoding: "base64"`, for attaching it). An absolute path
  reads a file on the host in place (one an agent left elsewhere); it comes back
  under that path, which `write_file/1` writes back.

  `truncated` and `byteLength` are about what was read, not the size the filesystem
  gave before it: that is 0 for a file made as it is read (`/proc`, some FUSE), and
  old for one that changed since. A cut file's `byteLength` is the larger of the two.
  """
  def read_file(%{"cwd" => cwd, "relativePath" => relative} = input) do
    error = &file_error("ProjectReadFileError", input, &1, &2)
    base64? = input["encoding"] == "base64"
    max = if base64?, do: @image_read_max_bytes, else: @read_max_bytes

    with {:ok, root} <- root(cwd, "ProjectReadFileError"),
         {:ok, path, shown} <- read_target(cwd, root, relative, error),
         {:ok, %File.Stat{type: :regular, size: size}} <- stat(path, error),
         # By what the path resolves to: a link named like an image reads no other file.
         :ok <- if(base64? and not chat_image?(real(path)), do: :binary, else: :ok),
         # An image too large to attach comes back without its bytes.
         {:ok, head, cut?} <- read_head(path, if(base64? and size > max, do: 0, else: max), error) do
      contents = if(cut? and not base64?, do: whole_characters(head), else: head)
      bytes = if(cut?, do: max(size, byte_size(head) + 1), else: byte_size(head))

      cond do
        base64? ->
          {:ok, result(shown, if(cut?, do: "", else: Base.encode64(head)), bytes, cut?)}

        text?(contents) ->
          {:ok, result(shown, contents, bytes, cut?)}

        String.contains?(contents, <<0>>) ->
          error.("binary_file", "'#{relative}' is not a text file.")

        true ->
          error.("not_utf8", "'#{relative}' is not a text file.")
      end
    else
      :binary -> error.("binary_file", "'#{relative}' is binary and cannot be read as text.")
      {:ok, %File.Stat{}} -> error.("path_not_file", "'#{relative}' is not a file.")
      {:error, _} = failure -> failure
    end
  end

  # The read limit can fall inside a character, which does not make the file
  # any less text.
  defp whole_characters(head) do
    Enum.find_value(0..3, head, fn cut ->
      kept = binary_part(head, 0, max(byte_size(head) - cut, 0))
      if String.valid?(kept), do: kept
    end)
  end

  @doc """
  `path` with a leading `~/` as the user's home, and `~\\` too when the MC runs on Windows
  (`config :hal_c2, os_type:` stands in for the host in tests; a stand-in Windows host
  also reads the backslashes as separators). Any other path is returned as it came.
  """
  def home_path(path) do
    case path do
      "~/" <> rest ->
        Path.join(HalC2.Paths.user_home(), rest)

      "~\\" <> rest ->
        if windows?(), do: Path.join(HalC2.Paths.user_home(), slashes(rest)), else: path

      _ ->
        path
    end
  end

  defp windows?, do: Application.get_env(:hal_c2, :os_type, :os.type()) == {:win32, :nt}

  # A backslash separates folders on Windows and is a character of a name elsewhere.
  defp slashes(path), do: if(windows?(), do: String.replace(path, "\\", "/"), else: path)

  defp read_target(cwd, root, relative, error) do
    home = home_path(relative)

    if host_path?(home) do
      with {:ok, path} <- host_file(cwd, home, relative, error), do: {:ok, path, home}
    else
      with {:ok, path} <- inside_file(root, relative, error),
           do: {:ok, path, normalize(relative)}
    end
  end

  # A network path is a whole path on Windows alone; a stand-in Windows host in tests
  # has the names of the system it runs on.
  defp host_path?(home), do: Path.type(home) == :absolute or NetworkPath.network?(home)

  # What a path of the host's own resolves to, where a client may have it: none of the
  # MC's files, and on a share only the project's.
  defp host_file(cwd, home, relative, error) do
    with true <- NetworkPath.allowed?(home, [cwd]), false <- mc_protected?(home) do
      {:ok, real(home)}
    else
      _ -> error.("workspace_path_outside_root", "'#{relative}' is outside the workspace.")
    end
  end

  defp result(path, contents, size, truncated),
    do: %{
      "relativePath" => path,
      "contents" => contents,
      "byteLength" => size,
      "truncated" => truncated
    }

  defp chat_image?(path),
    do: String.downcase(Path.extname(path)) in @chat_image_extensions

  @doc """
  `projects.writeFile`: writes a file inside the root, creating its folders. An
  absolute path writes back a file on the host that `read_file/1` read in place (one
  an agent left elsewhere): only a text file that is there already and that the
  viewer could read whole, so nothing is created outside the root. That needs a
  session with `terminal:operate` (see the moduledoc).

  A file that starts with a UTF-8 byte-order mark keeps it when `contents` comes
  without one: editors drop it as they load the text. So a save cannot remove it.

  A save that fails leaves the file as it was (`HalC2.FileSave`).
  """
  def write_file(%{"cwd" => cwd, "relativePath" => relative, "contents" => contents} = input) do
    error = &file_error("ProjectWriteFileError", input, &1, &2)

    with {:ok, root} <- root(cwd, "ProjectWriteFileError"),
         {:ok, path, shown} <- write_target(cwd, root, relative, error) do
      saved = write(root, path, shown, keep_bom(path, contents), error)
      # After one that failed too: a list made meanwhile can hold what was beside the file.
      invalidate(root)
      with :ok <- saved, do: {:ok, %{"relativePath" => shown}}
    end
  end

  defp keep_bom(_path, @bom <> _ = contents), do: contents

  defp keep_bom(path, contents) do
    with true <- File.regular?(path),
         {:ok, @bom, _more?} <- read_head(path, byte_size(@bom), fn _, _ -> :unreadable end) do
      @bom <> contents
    else
      _ -> contents
    end
  end

  defp write_target(cwd, root, relative, error) do
    home = home_path(relative)

    if host_path?(home) do
      with {:ok, path} <- host_file(cwd, home, relative, error),
           {:ok, path} <- existing_text(path, relative, error),
           do: {:ok, path, home}
    else
      with {:ok, path} <- inside_file(root, relative, error),
           :ok <- writable_path(root, relative, error),
           :ok <- mkdir(Path.dirname(path), error),
           {:ok, path} <- inside(root, relative, error),
           do: {:ok, path, normalize(relative)}
    end
  end

  # What a save never does: land in git's own folders (a repository's `.git`, or a
  # bare one kept in the project), whether named or reached through a link, or
  # follow a link that points at nothing there.
  defp writable_path(root, relative, error) do
    normalized = normalize(relative)
    segments = Path.split(normalized)
    resolved = Path.join(root, normalized) |> real() |> Path.relative_to(real(root))

    cond do
      git_folder?(root, segments) or git_folder?(real(root), Path.split(resolved)) ->
        error.("operation_failed", "'#{relative}' is inside a git folder.")

      dangling_link?(root, segments) ->
        error.(
          "resolved_path_outside_root",
          "'#{relative}' is through a link to a file that is not there."
        )

      true ->
        :ok
    end
  end

  # Whether a folder on the way to the file is a `.git`, or a bare repository (one
  # that holds `HEAD`, `objects/` and `refs/`, whatever it is named).
  defp git_folder?(base, segments) do
    segments
    |> Enum.drop(-1)
    |> Enum.scan([], &(&2 ++ [&1]))
    |> Enum.any?(fn prefix ->
      dir = Path.join([base | prefix])

      List.last(prefix) == ".git" or
        (File.regular?(Path.join(dir, "HEAD")) and File.dir?(Path.join(dir, "objects")) and
           File.dir?(Path.join(dir, "refs")))
    end)
  end

  defp dangling_link?(root, segments) do
    segments
    |> Enum.scan([], &(&2 ++ [&1]))
    |> Enum.any?(fn prefix ->
      full = Path.join([root | prefix])
      symlink?(full) and not File.exists?(full)
    end)
  end

  # A file outside the root is written only where `read_file/1` would have given the
  # viewer all of it as text.
  defp existing_text(path, shown, error) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size <= @read_max_bytes ->
        case read_head(path, @read_max_bytes, error) do
          {:ok, _head, true} ->
            too_large(shown, error)

          {:ok, current, false} ->
            if text?(current),
              do: {:ok, path},
              else: error.("binary_file", "'#{shown}' is not a text file.")

          failure ->
            failure
        end

      {:ok, %File.Stat{type: :regular}} ->
        too_large(shown, error)

      {:ok, %File.Stat{}} ->
        error.("path_not_file", "'#{shown}' is not a file.")

      {:error, _} ->
        error.(
          "workspace_path_outside_root",
          "'#{shown}' is outside the workspace, where only a file that is already there can be saved."
        )
    end
  end

  defp too_large(shown, error),
    do: error.("operation_failed", "'#{shown}' is larger than 1 MB.")

  defp text?(contents), do: String.valid?(contents) and not String.contains?(contents, <<0>>)

  @doc "`projects.searchContents`: lines matching a literal or a regex."
  def search_contents(%{"cwd" => cwd, "query" => query} = input) do
    with {:ok, root} <- root(cwd, "ProjectSearchContentsError") do
      regex = input["useRegex"] == true

      case grep(root, query, regex, input) do
        {:ok, matches, truncated} ->
          {:ok, %{"matches" => matches, "truncated" => truncated}}

        # A regex that does not compile is searched for literally.
        {:regex_error, message} ->
          with {:ok, matches, truncated} <- grep(root, query, false, input) do
            {:ok,
             %{
               "matches" => matches,
               "truncated" => truncated,
               "regexFallbackError" => message
             }}
          end

        {:error, message} ->
          entries_error("ProjectSearchContentsError", cwd, "search_index_search_failed", message)
      end
    end
  end

  @doc "A path under `root` that stays under it once symlinks resolve (asset URLs)."
  def resolve(root, relative) do
    inside(Path.expand(root), relative, fn _failure, message ->
      {:error, %{"_tag" => "AssetAccessError", "message" => message}}
    end)
  end

  # --- the index -------------------------------------------------------------------

  defp index(root, tag) do
    case cached(root) do
      {:fresh, value} ->
        {:ok, value}

      {:stale, value} ->
        wait = Application.get_env(:hal_c2, :workspace_rescan_wait_ms, @rescan_wait_ms)
        with {:error, _} <- rescan(root, wait), do: {:ok, value}

      nil ->
        with {:error, message} <- rescan(root, :infinity),
             do: entries_error(tag, root, "search_index_create_failed", message)
    end
  end

  # What is known of `root`'s files: `:fresh`, or `:stale` once it may have changed.
  defp cached(root) do
    case :ets.lookup(@table, root) do
      [{^root, at, value, current?}] ->
        age = now() - at

        cond do
          current? and age < @ttl_ms -> {:fresh, value}
          age < @stale_ms -> {:stale, value}
          true -> nil
        end

      _ ->
        nil
    end
  rescue
    ArgumentError -> nil
  end

  # Waits for a scan of `root`, the one running or a new one: the server answers each
  # within its time (`:overdue`).
  defp rescan(root, wait) do
    with :ok <- GenServer.call(__MODULE__, {:scan, root}, wait),
         {_, value} <- cached(root) do
      {:ok, value}
    else
      {:error, message} -> {:error, message}
      nil -> {:error, "The project's files could not be listed."}
    end
  catch
    :exit, _ -> {:error, "The project's files could not be listed."}
  end

  # `keep?` when a good list is there to go on with: git failing in a repository then
  # fails the scan. Without one the walk is better than nothing.
  defp scan(root, keep? \\ false) do
    names =
      case git_sees?(root) && ls_files(root, ~w(--cached --others)) do
        false ->
          walk(root)

        {:ok, %{status: 0, out: out}} ->
          ignored = tracked_ignored(root)
          out |> String.split(<<0>>, trim: true) |> Enum.reject(&(&1 in ignored))

        failure ->
          message = with {_, %{err: err}} <- failure, do: err, else: ({_, reason} -> reason)
          if keep? and not (message =~ "not a git repository"), do: raise(message)
          walk(root)
      end

    # A repository in the project, a submodule or one git lists as `name/`, is a folder.
    paths = Enum.map(names, &String.trim_trailing(&1, "/"))
    listed = listed_kind(root, paths)

    {files, folders} =
      for path <- paths, kind = listed.(path) do
        {path, kind}
      end
      |> Enum.uniq()
      |> Enum.split_with(&match?({_path, "file"}, &1))

    folders = Enum.map(folders, &elem(&1, 0))

    directories =
      Enum.flat_map(files, fn {file, _} -> file |> Path.dirname() |> ancestors() end) ++
        Enum.flat_map(folders, &ancestors/1)

    entries =
      Enum.map(directories |> Enum.uniq() |> Enum.sort(), &%{"path" => &1, "kind" => "directory"}) ++
        Enum.map(Enum.sort(files), fn {file, _} -> %{"path" => file, "kind" => "file"} end)

    {Enum.take(entries, @max_entries), length(entries) > @max_entries}
  end

  # The kind one of the `paths` git or the walk named is listed as, nil for one that is
  # not. A link is the one name that does not say where it leads, so it is resolved and held to what
  # a folder's listing shows (`listed?/3`); git and the walk never enter a linked folder.
  # A name that is not UTF-8 cannot be sent to a client. A deleted file is one until git
  # is told of it.
  defp listed_kind(root, paths) do
    protected? = protected_name(root, paths)

    fn path ->
      full = Path.join(root, path)

      case String.valid?(path) and kind(:file.read_link_info(full, [:raw, time: :posix])) do
        false ->
          nil

        :symlink ->
          if listed?(root, Path.dirname(full), full), do: target_kind(full)

        type ->
          if not protected?.(path), do: if(type == :directory, do: "directory", else: "file")
      end
    end
  end

  # The kind of what `path` leads to, nil when that is neither a folder nor a file.
  defp target_kind(path) do
    case kind(:file.read_file_info(path, [:raw, time: :posix])) do
      :directory -> "directory"
      :regular -> "file"
      _ -> nil
    end
  end

  # Asked with raw calls: the file server is one process for the whole MC, which a file
  # system that hangs would hold up for every thread.
  defp kind({:ok, info}), do: File.Stat.from_record(info).type
  defp kind({:error, _}), do: nil

  # Whether one of `paths`, under the real `root` and through no link, is an MC's own. The
  # name decides, with no symlink walk for every file of a checkout.
  defp protected_name(root, paths) do
    mc = mc_roots()
    ctx = protection(mc)
    others = paths |> Enum.map(&Path.join(root, &1)) |> others_holding(mc)
    ctxs = if overlaps_protected?(root, ctx), do: [ctx | others], else: others

    fn path ->
      full = Path.join(root, path)
      Enum.any?(ctxs, &protected_with?(full, &1))
    end
  end

  defp ancestors("."), do: []
  defp ancestors(dir), do: [dir | ancestors(Path.dirname(dir))]

  # Outside git: the tree minus the usual build and dependency folders.
  defp walk(root), do: root |> walk("", {[], 0}) |> elem(0)

  # Stops one past the limit, so the index can tell it was cut short.
  defp walk(root, relative, acc) do
    case :prim_file.list_dir_all(Path.join(root, relative)) do
      {:ok, names} ->
        # A name that is not text comes as the bytes it is.
        names = Enum.map(names, &if(is_list(&1), do: List.to_string(&1), else: &1))

        Enum.reduce(Enum.sort(names), acc, fn name, {files, count} = acc ->
          path = if relative == "", do: name, else: "#{relative}/#{name}"

          if count > @max_entries or name in @walk_skip do
            acc
          else
            case kind(:file.read_link_info(Path.join(root, path), [:raw, time: :posix])) do
              :directory -> walk(root, path, acc)
              type when type in [:regular, :symlink] -> {[path | files], count + 1}
              _ -> acc
            end
          end
        end)

      {:error, _} ->
        acc
    end
  end

  defp symlink?(path), do: kind(:file.read_link_info(path, [:raw, time: :posix])) == :symlink

  # Fuzzy ranking: a name that starts with the query, then one that contains it, then
  # a path containing it, then the query's letters in order, then a name that has it but
  # for two letters typed the wrong way round; shorter paths first.
  # An empty query browses: the most recently changed entries first, by modification
  # frecency.
  defp rank(entries, root, "") do
    Enum.sort_by(
      entries,
      fn entry ->
        # Raw: a whole project's worth of these would queue up in the file server.
        case :file.read_file_info(Path.join(root, entry["path"]), [:raw, time: :posix]) do
          {:ok, info} -> File.Stat.from_record(info).mtime
          {:error, _} -> 0
        end
      end,
      :desc
    )
  end

  defp rank(entries, _root, query) do
    # In a shorter one it could as well be another word.
    slips? = String.length(query) >= 5

    entries
    |> Enum.flat_map(fn entry ->
      path = String.downcase(entry["path"])
      name = Path.basename(path)

      score =
        cond do
          String.starts_with?(name, query) -> 0
          String.contains?(name, query) -> 1
          String.contains?(path, query) -> 2
          subsequence?(path, query) -> 3
          slips? and swapped?(name, query) -> 4
          true -> nil
        end

      if score, do: [{score, String.length(path), entry}], else: []
    end)
    |> Enum.sort_by(fn {score, length, entry} -> {score, length, entry["path"]} end)
    |> Enum.map(&elem(&1, 2))
  end

  defp subsequence?(_text, ""), do: true
  defp subsequence?("", _query), do: false

  defp subsequence?(<<c::utf8, text::binary>>, <<c::utf8, query::binary>>),
    do: subsequence?(text, query)

  defp subsequence?(<<_::utf8, text::binary>>, query), do: subsequence?(text, query)

  # Whether `name` has `query` in it with two letters next to each other swapped.
  defp swapped?(name, query) when byte_size(name) < byte_size(query), do: false

  defp swapped?(<<_::utf8, rest::binary>> = name, query),
    do: swapped_here?(name, query) or swapped?(rest, query)

  defp swapped_here?(<<c::utf8, name::binary>>, <<c::utf8, query::binary>>),
    do: swapped_here?(name, query)

  defp swapped_here?(<<a::utf8, b::utf8, name::binary>>, <<b::utf8, a::utf8, query::binary>>),
    do: String.starts_with?(name, query)

  defp swapped_here?(_name, _query), do: false

  defp image?(path), do: String.downcase(Path.extname(path)) in @image_extensions

  defp trim_leading_dots(query), do: String.replace(query, ~r{^[./]+}, "")

  # --- one directory ---------------------------------------------------------------

  defp list_directory(root, directory) do
    error = fn message ->
      entries_error("ProjectListEntriesError", root, "directory_list_failed", message)
    end

    with {:ok, path, shown, top} <- list_target(root, directory, error),
         :ok <-
           if(".git" in Path.split(shown),
             do: error.("The .git folder is not listed."),
             else: :ok
           ),
         {:ok, names} <- File.ls(path) do
      protected? = mc_protected_check(Enum.map(names, &Path.join(path, &1)))

      entries =
        for name <- Enum.sort(names),
            name != ".git",
            full = Path.join(path, name),
            File.dir?(full) or File.regular?(full),
            listed?(top, path, full),
            not protected?.(full) do
          %{
            "path" => if(shown in ["", "."], do: name, else: Path.join(shown, name)),
            "kind" => if(File.dir?(full), do: "directory", else: "file")
          }
        end

      ignored = ignored(top || path, Enum.map(entries, & &1["path"]))

      {:ok,
       %{
         "entries" =>
           Enum.map(
             entries,
             &if(&1["path"] in ignored, do: Map.put(&1, "ignored", true), else: &1)
           ),
         "truncated" => false
       }}
    else
      {:error, :enoent} ->
        entries_error(
          "ProjectListEntriesError",
          root,
          "directory_not_found",
          "'#{directory}' does not exist."
        )

      {:error, reason} when is_atom(reason) ->
        error.("Could not list '#{directory}': #{reason}")

      {:error, _} = failure ->
        failure
    end
  end

  # The folder to list, the path its entries are shown under, and the folder their
  # links must stay in: nil for a folder on the host, where a read follows them anywhere.
  defp list_target(root, directory, error) do
    home = home_path(directory)

    cond do
      Path.type(home) != :absolute ->
        shown = normalize(directory)

        # `shown` has a Windows host's backslashes as slashes; one left is part of a name, of a
        # folder called `..\archive` too. Reads and saves are kept from such a name.
        with {:ok, path} <- inside(root, shown, fn _, message -> error.(message) end, ["/"]),
             do: {:ok, path, shown, root}

      ".." in Path.split(home) or mc_protected?(home) ->
        error.("'#{directory}' is outside the workspace.")

      true ->
        {:ok, home, home, nil}
    end
  end

  # A link is listed as what it points to, unless following it would leave `top` (when
  # there is one), enter git's folders, or loop back into the folder being listed.
  defp listed?(top, dir_path, full) do
    if symlink?(full) do
      top = top && real(top)
      target = real(full)

      (top == nil or within?(top, target)) and
        not (target_kind(full) == "directory" and within?(target, real(dir_path))) and
        ".git" not in Path.split(if(top, do: Path.relative_to(target, top), else: target)) and
        not mc_protected?(target)
    else
      true
    end
  end

  # Whether git answers for the project at `root`. Not outside a repository, nor where the
  # one around it ignores the project's own folder: someone who opened that folder wants its
  # files, so it is taken for one without git. A folder with a `.git` is the top of its own
  # repository, which no rule above it covers. When git cannot say, the project is seen.
  defp git_sees?(root) do
    # Asked by its name from the folder above, as git never calls `.` ignored, and without
    # the index, as a file tracked in it would make it not ignored.
    args = ~w(-c core.fsmonitor=false check-ignore --no-index -q --)
    opts = [timeout: content_search_ms(), stop_children: {__MODULE__, make_ref()}]

    kind(:file.read_link_info(Path.join(root, ".git"), [:raw, time: :posix])) != nil or
      case HalC2.Git.run(root, args ++ ["../" <> Path.basename(real(root))], opts) do
        {:ok, %{status: 0}} -> false
        {:ok, %{err: err}} -> not (err =~ "not a git repository")
        {:error, _} -> true
      end
  end

  # Tracked files an ignore rule has since come to cover (`--cached --ignored`);
  # untracked ones are already left out by the scan's own `--exclude-standard`.
  defp tracked_ignored(root) do
    case ls_files(root, ~w(--cached --ignored)) do
      {:ok, %{status: 0, out: out}} -> out |> String.split(<<0>>, trim: true) |> MapSet.new()
      _ -> MapSet.new()
    end
  end

  # Stopped with the scan or search it is for, should that be ended (`:overdue`).
  defp ls_files(root, which) do
    HalC2.Git.run(
      root,
      ~w(-c core.fsmonitor=false ls-files -z --exclude-standard) ++ which,
      stop_children: {__MODULE__, make_ref()}
    )
  end

  # What git would ignore of `paths`, the entries of one folder; nothing in a project it
  # does not see, which is only asked when there is something to mark.
  defp ignored(_root, []), do: MapSet.new()

  defp ignored(root, paths) do
    ignored = check_ignore(root, "", paths)

    if ignored != [] and git_sees?(root), do: MapSet.new(ignored), else: MapSet.new()
  end

  # Asked of the repository in the folder `repo` of `root` (`""` for the project's own). Git
  # refuses paths in a submodule, whose own rules decide there, so those are asked of the
  # next repository on the way down to them. It answers for the paths in a plain clone.
  defp check_ignore(root, repo, [path | _] = paths) do
    input = Enum.map_join(paths, "", &(within_repo(&1, repo) <> <<0>>))
    args = ~w(-c core.fsmonitor=false check-ignore -z --stdin)

    case HalC2.Git.run(Path.join(root, repo), args, input: input) do
      {:ok, %{status: 0, out: out}} ->
        for path <- String.split(out, <<0>>, trim: true),
            do: if(repo == "", do: path, else: Path.join(repo, path))

      {:ok, %{err: err}} ->
        inner = if err =~ "is in submodule", do: inner_repository(root, repo, path)
        if inner, do: check_ignore(root, inner, paths), else: []

      {:error, _} ->
        []
    end
  end

  defp within_repo(path, ""), do: path
  defp within_repo(path, repo), do: String.replace_prefix(path, repo <> "/", "")

  # The outermost folder below `repo` and above `path` that is a repository, or nil.
  defp inner_repository(root, repo, path) do
    path
    |> Path.dirname()
    |> Path.split()
    |> Enum.scan(&Path.join(&2, &1))
    |> Enum.find(fn folder ->
      String.starts_with?(folder, if(repo == "", do: "", else: repo <> "/")) and
        kind(:file.read_link_info(Path.join([root, folder, ".git"]), [:raw, time: :posix])) != nil
    end)
  end

  # --- content search --------------------------------------------------------------

  defp grep(root, query, regex, input) do
    # `:ripgrep` names the executable; nil searches with git grep (tests).
    rg = Application.get_env(:hal_c2, :ripgrep, "rg")

    if rg = rg && HalC2.Executable.find(rg),
      do: ripgrep(rg, root, query, regex, input),
      else: git_grep(root, query, regex, input)
  end

  # Matching lines kept from one file, so one noisy file cannot fill a search.
  @content_max_per_file 100
  # Enough for the limit many times over; a search that prints more is stopped.
  @content_max_bytes 20_000_000

  defp ripgrep(rg, root, query, regex, input) do
    {cwd, prefix, rules, handed_over} = ripgrep_rules(root)

    # No `RIPGREP_CONFIG_PATH`: one that follows links would lead out of the project. Nor
    # the user's git ignore file, which ripgrep would hold a folder without git to.
    args =
      ["--no-config", "--no-ignore-global", "--no-messages", "--json"] ++
        ["--max-count", "#{@content_max_per_file}", "--max-filesize", "1M"] ++
        if(input["caseSensitive"] == true, do: ["--case-sensitive"], else: ["--ignore-case"]) ++
        if(input["wholeWord"] == true, do: ["--word-regexp"], else: []) ++
        if(regex, do: [], else: ["--fixed-strings"]) ++ rules

    what = ["-e", query, "--", String.trim_trailing(prefix, "/")]

    {result, out} =
      with_ignore_file(handed_over, fn file ->
        collect(&stream([rg | args] ++ file ++ what, cwd, &1))
      end)

    case result do
      # It also exits so for a file it cannot read, having searched the others.
      {:ok, {:ok, {2, err}}} when out == "" ->
        if regex, do: {:regex_error, String.trim(err)}, else: {:error, String.trim(err)}

      {:exit, reason} ->
        {:error, "The search stopped: #{inspect(reason)}"}

      _ ->
        out
        |> ripgrep_files(prefix)
        |> found(root, input, not match?({:ok, {:ok, _}}, result), &ripgrep_match/2)
    end
  end

  # Where ripgrep runs for `root`, what it calls the root there, the arguments that have
  # it leave out what the entries do, and further rules for it to be given in a file
  # (`with_ignore_file/2`). It reads every `.gitignore` itself, but of the other rules only
  # some: not a `core.excludesFile` the repository sets, say. So it is given the files git
  # reads, which count from the top of the repository.
  defp ripgrep_rules(root) do
    with true <- git_sees?(root),
         {:ok, out} <- HalC2.Git.ok(root, ~w(rev-parse --show-cdup --git-path info/exclude)) do
      [up, exclude] = String.split(out, "\n", parts: 2)
      top = Path.expand(up, root)
      exclude = Path.expand(String.replace_suffix(exclude, "\n", ""), root)
      # The last one wins, as `info/exclude` does for git.
      files = [global_ignore_file(root, top), exclude]

      if top == root,
        do: {top, "./", ignore_files(files), ""},
        else: ripgrep_rules_below(top, Path.relative_to(root, top), files)
    else
      _ ->
        # ripgrep takes any `.git` above for a repository, one git refuses too, and would
        # go by the `.gitignore` files the walk does not read.
        rules = ["--no-ignore-vcs" | Enum.flat_map(@walk_skip, &["--glob", "!" <> &1])]
        {root, "./", rules, ""}
    end
  end

  # For the project `below` the top of its repository, the rules above it are given too.
  # ripgrep 14 also holds a rule anchored to the top (`/app/a.txt`) to the folder it is
  # asked to search, so that `app/app/a.txt` is missed, and 13 leaves such a rule out.
  defp ripgrep_rules_below(top, below, files) do
    rules = ["--no-ignore-parent", "--no-ignore-exclude"]
    between = below |> Path.dirname() |> ancestors() |> Enum.reverse()

    {top, "./#{below}/", rules ++ ignore_files(files ++ [gitignore(top)]),
     Enum.map_join(between, "", &rules_from_top(top, &1))}
  end

  defp ignore_files(files) do
    for file <- files, file && File.regular?(file), arg <- ["--ignore-file", file], do: arg
  end

  # Git reads none through a link.
  defp gitignore(folder) do
    file = Path.join(folder, ".gitignore")
    if match?({:ok, %{type: :regular}}, File.lstat(file)), do: file
  end

  # The rules in the `.gitignore` of a `folder`, written to count from the top.
  # sobelow_skip ["Traversal.FileModule"]
  defp rules_from_top(top, folder) do
    with file when is_binary(file) <- gitignore(Path.join(top, folder)),
         {:ok, rules} <- File.read(file) do
      # Its name may hold what means something in a pattern. `*` will do, as nothing but
      # what is in this very folder is searched.
      folder = String.replace(folder, ~r{[^/]+}, "*")

      rules
      |> String.replace_prefix("\uFEFF", "")
      |> String.split(["\r\n", "\n"])
      |> Enum.map_join("", &rule_from_top(&1, folder))
    else
      _ -> ""
    end
  end

  defp rule_from_top("#" <> _comment, _folder), do: ""
  defp rule_from_top("!" <> rule, folder), do: rule_from_top(rule, folder, "!")
  defp rule_from_top(rule, folder), do: rule_from_top(rule, folder, "")

  defp rule_from_top(rule, folder, sign) do
    cond do
      # ripgrep reads no further than a line that is not UTF-8.
      not String.valid?(rule) or rule =~ ~r{^[ /]*$} -> ""
      # A slash before the end anchors a rule to its folder.
      rule =~ ~r{/(?! *$)} -> "#{sign}/#{folder}/#{String.replace_prefix(rule, "/", "")}\n"
      true -> "#{sign}/#{folder}/**/#{rule}\n"
    end
  end

  # Runs `fun` with the arguments that give ripgrep `rules`, over those it was given
  # before them.
  defp with_ignore_file("", fun), do: fun.([])

  # sobelow_skip ["Traversal.FileModule"]
  defp with_ignore_file(rules, fun) do
    HalC2.Scratch.with_dir("search", fn dir ->
      file = Path.join(dir, "ignore")
      File.write!(file, rules)
      fun.(["--ignore-file", file])
    end)
  end

  defp global_ignore_file(root, top) do
    case HalC2.Git.ok(root, ~w(config -z --type=path --get core.excludesFile)) do
      {:ok, <<0>>} ->
        nil

      {:ok, out} ->
        Path.expand(String.trim_trailing(out, <<0>>), top)

      _ ->
        config =
          case System.get_env("XDG_CONFIG_HOME") do
            dir when dir in [nil, ""] -> Path.join(HalC2.Paths.user_home(), ".config")
            dir -> dir
          end

        Path.join(config, "git/ignore")
    end
  end

  # `{path, its match lines}` for each file in ripgrep's output, which prints one file's
  # lines together. The last line may be cut short, and a name that is not UTF-8 comes as
  # `bytes`: no client could ask for that file.
  defp ripgrep_files(out, prefix) do
    out
    |> String.split("\n")
    |> Enum.drop(-1)
    |> Enum.reduce([], fn
      ~s({"type":"begin") <> _ = line, files -> [{ripgrep_path(line, prefix), []} | files]
      ~s({"type":"match") <> _ = line, [{path, lines} | files] -> [{path, [line | lines]} | files]
      _line, files -> files
    end)
    |> Enum.flat_map(fn {path, lines} -> if path, do: [{path, Enum.reverse(lines)}], else: [] end)
  end

  defp ripgrep_path(line, prefix) do
    path = get_in(JSON.decode!(line), ["data", "path", "text"])
    path && String.replace_prefix(path, prefix, "")
  end

  defp ripgrep_match(path, lines) do
    Stream.flat_map(lines, fn line ->
      case JSON.decode!(line)["data"] do
        %{"lines" => %{"text" => text}} = data ->
          [
            %{
              "path" => path,
              "lineNumber" => data["line_number"],
              "lineContent" => String.trim_trailing(text, "\n"),
              "matchRanges" =>
                for %{"start" => s, "end" => e} <- data["submatches"] || [] do
                  # ripgrep counts bytes; clients count characters.
                  %{"start" => chars(text, s), "end" => chars(text, e)}
                end
            }
          ]

        _ ->
          []
      end
    end)
  end

  defp git_grep(_root, _query, true, _input),
    do: {:error, "Regex search needs ripgrep installed on this environment."}

  defp git_grep(root, query, false, input) do
    in_repo = git_sees?(root) and match?({:ok, _}, HalC2.Git.ok(root, ~w(rev-parse --git-dir)))
    limit = input["limit"] || 100

    # Where git does not see the project, the folders the walk skips.
    skipped = for name <- @walk_skip, tail <- ["", "/**"], do: ":(exclude,glob)**/#{name}#{tail}"

    args =
      ["grep", "-z", "-n", "--column", "-o", "-I", "-m", to_string(limit + 1)] ++
        [if(in_repo, do: "--untracked", else: "--no-index")] ++
        if(input["caseSensitive"] == true, do: [], else: ["-i"]) ++
        if(input["wholeWord"] == true, do: ["-w"], else: []) ++
        ["-F", "-e", query, "--", "."] ++ if(in_repo, do: [], else: skipped)

    {result, out} =
      collect(fn keep ->
        HalC2.Git.bounded(content_search_ms(), fn ->
          HalC2.Git.run(root, args,
            max_bytes: @content_max_bytes,
            on_stdout: keep,
            stop_children: {__MODULE__, make_ref()}
          )
        end)
      end)

    case result do
      {:ok, {:ok, %{status: status, err: err}}} when status not in [0, 1, :stopped] ->
        {:error, String.trim(err)}

      {:ok, {:error, message}} ->
        {:error, message}

      _ ->
        ignored = if in_repo, do: tracked_ignored(root), else: []

        out
        |> git_hits([])
        |> Enum.chunk_by(&elem(&1, 0))
        |> Enum.map(fn [{path, _, _, _} | _] = hits -> {path, hits} end)
        |> Enum.filter(fn {path, _} -> String.valid?(path) and path not in ignored end)
        |> found(root, input, not match?({:ok, {:ok, %{truncated: false}}}, result), fn _, hits ->
          git_file_matches(root, hits)
        end)
    end
  end

  # `{path, line, column, text}` for each hit git grep printed. Read a field at a time,
  # as a name may have a newline in it; the last hit may be cut short.
  defp git_hits(out, hits) do
    with [path, rest] <- :binary.split(out, <<0>>),
         [line, rest] <- :binary.split(rest, <<0>>),
         [column, rest] <- :binary.split(rest, <<0>>),
         [text, rest] <- :binary.split(rest, "\n") do
      git_hits(rest, [{path, String.to_integer(line), String.to_integer(column), text} | hits])
    else
      _ -> Enum.reverse(hits)
    end
  end

  # The answer from what was found in each file, `matches` reading a file's matches out
  # of it: in the order of the files' names, so a search answers the same way twice, and
  # `partial` when it was stopped before it had seen every file.
  defp found(files, root, input, partial, matches) do
    protected? = protected_name(root, Enum.map(files, &elem(&1, 0)))

    {matches, more} =
      files
      |> Enum.sort_by(&elem(&1, 0))
      |> Stream.reject(fn {path, _} -> protected?.(path) end)
      |> Stream.flat_map(fn {path, found} -> matches.(path, found) end)
      |> take_matches(input["limit"] || 100)

    {:ok, matches, partial or more}
  end

  # What `fun` returns and what it gave the function it is passed: kept here, as a search
  # that is stopped takes the process reading it along.
  defp collect(fun) do
    table = :ets.new(:workspace_search, [:ordered_set, :public])

    try do
      result = fun.(&:ets.insert(table, {System.unique_integer([:monotonic]), &1}))
      {result, table |> :ets.tab2list() |> Enum.map(&elem(&1, 1)) |> IO.iodata_to_binary()}
    after
      :ets.delete(table)
    end
  end

  # Runs a search, giving `keep` its output as it comes: `{:ok, {:ok, {status, stderr}}}`
  # once it ends, `{:ok, :full}` past the most it may print, `:timeout` past its time. It
  # is stopped with all it started in the last two.
  defp stream(argv, cwd, keep) do
    HalC2.Git.stopping(argv, content_search_ms(), fn argv, env ->
      argv
      |> Exile.stream(
        cd: cwd,
        env: HalC2.Subprocess.Env.overlay(env),
        stderr: :consume,
        ignore_epipe: true
      )
      |> Enum.reduce_while({0, []}, fn
        {:stdout, _data}, {size, _err} when size > @content_max_bytes ->
          {:halt, :full}

        {:stdout, data}, {size, err} ->
          keep.(data)
          {:cont, {size + byte_size(data), err}}

        {:stderr, data}, {size, err} ->
          {:cont, {size, [err, data]}}

        {:exit, {:status, status}}, {_size, err} ->
          {:halt, {:ok, {status, IO.iodata_to_binary(err)}}}

        {:exit, reason}, _ ->
          exit(reason)
      end)
    end)
  end

  defp content_search_ms, do: Application.get_env(:hal_c2, :content_search_ms, @content_search_ms)

  defp git_file_matches(root, [{path, _number, _column, _matched} | _] = matches) do
    full = Path.join(root, path)

    with {:ok, %File.Stat{type: :regular, size: size}} when size <= 1_048_576 <- File.stat(full),
         {:ok, contents, _cut?} <- read_head(full, @read_max_bytes, fn _, _ -> :unreadable end) do
      lines = String.split(contents, "\n")

      matches
      |> Enum.chunk_by(fn {_path, number, _column, _matched} -> number end)
      |> Enum.take(@content_max_per_file)
      |> Enum.map(fn [{_path, number, _column, _matched} | _] = line_matches ->
        {Enum.at(lines, number - 1, ""), number, line_matches}
      end)
      # A line that is not UTF-8 cannot be sent to a client.
      |> Enum.filter(fn {content, _number, _matches} -> String.valid?(content) end)
      |> Enum.map(fn {content, number, line_matches} ->
        %{
          "path" => path,
          "lineNumber" => number,
          "lineContent" => content,
          "matchRanges" =>
            for {_path, _number, column, matched} <- line_matches do
              start = column - 1

              %{
                "start" => chars(content, start),
                "end" => chars(content, start + byte_size(matched))
              }
            end
        }
      end)
    else
      _ -> []
    end
  end

  defp take_matches(enumerable, limit) do
    {matches, _count, truncated} =
      Enum.reduce_while(enumerable, {[], 0, false}, fn match, {matches, count, _truncated} ->
        if count < limit,
          do: {:cont, {[match | matches], count + 1, false}},
          else: {:halt, {matches, count, true}}
      end)

    {Enum.reverse(matches), truncated}
  end

  defp chars(text, bytes),
    do: text |> binary_part(0, min(bytes, byte_size(text))) |> String.length()

  # --- paths -----------------------------------------------------------------------

  @doc "Whether `cwd` canonicalizes to a project or worktree root on this MC."
  def project_root?(cwd) when is_binary(cwd) do
    if NetworkPath.known?(cwd) do
      root = canonical_root(cwd)
      Enum.any?(HalC2.Projects.roots(), &(canonical_root(&1) == root))
    else
      false
    end
  end

  def project_root?(_cwd), do: false

  defp canonical_root(cwd), do: cwd |> Path.expand() |> real()

  defp root(cwd, tag) do
    with true <- NetworkPath.known?(cwd),
         root = canonical_root(cwd),
         {:ok, %File.Stat{type: :directory}} <- File.stat(root),
         false <- mc_protected?(root) do
      {:ok, root}
    else
      {:ok, _} ->
        entries_error(tag, cwd, "workspace_root_not_directory", "'#{cwd}' is not a folder.")

      _ ->
        entries_error(tag, cwd, "workspace_root_not_found", "'#{cwd}' does not exist.")
    end
  end

  @doc """
  Whether client file access may never reach `path`: it resolves to one of
  the MC's credential files, or inside the MC's own directories (or a legacy
  home). Thread worktrees under the data directory stay usable, and a project
  the user registered inside an MC directory (the plain-directory layout tests
  run in) keeps its own files — its credential neighbours stay blocked either
  way. A project that contains an MC directory does not open it up.

  The same goes for the directories of another MC inside a repository, as far as
  `HalC2.Workspace.OtherHomes` counts them.
  """
  # Only a path inside an MC directory needs the projects and worktrees that may
  # sit there, so most paths are told apart by the MC's directories alone.
  def mc_protected?(path) when is_binary(path) do
    mc = mc_roots()
    resolved = real(path)

    (Enum.any?(mc.roots, &within?(&1, resolved)) and protected_with?(resolved, protection(mc))) or
      Enum.any?(others_holding([resolved], mc), &protected_with?(resolved, &1))
  end

  def mc_protected?(_path), do: false

  @doc """
  `mc_protected?/1` as a function for the paths given (a folder's children, say),
  which are checked against the MCs' directories found once.
  """
  def mc_protected_check(paths) do
    mc = mc_roots()
    resolved = Map.new(paths, &{&1, real(&1)})
    ctxs = [protection(mc) | others_holding(Map.values(resolved), mc)]
    fn path -> Enum.any?(ctxs, &protected_with?(resolved[path], &1)) end
  end

  @doc "Whether `path` is an MC directory itself, or inside its credential files."
  def mc_own_dir?(path) when is_binary(path) do
    ctx = protection(mc_roots())
    resolved = real(path)
    resolved in ctx.roots or hard_with?(resolved, ctx)
  end

  def mc_own_dir?(_path), do: false

  @doc "Whether `path` resolves to an MC's credential material itself."
  def mc_credential?(path) when is_binary(path) do
    mc = mc_roots()
    resolved = real(path)

    hard_with?(resolved, mc) or
      Enum.any?(others_holding([resolved], mc), &hard_with?(resolved, &1))
  end

  def mc_credential?(_path), do: false

  # The other MCs' directories that hold any of the resolved `paths`, each as
  # `protected_with?/2` takes this MC's: worktrees under one, and projects registered in
  # one, stay open. What is registered matters only where there is one.
  defp others_holding(paths, mc) do
    case OtherHomes.holding(paths, mc.roots) do
      [] ->
        []

      homes ->
        registered = registered_roots()

        for home <- homes,
            do: %{
              roots: [home],
              legacy: [],
              data: home,
              worktrees: [Path.join(home, "worktrees")],
              registered: registered
            }
    end
  end

  @doc """
  What git is to leave alone in the repository around `cwd`: the MC's directories
  inside it, and those of other MCs (`HalC2.Workspace.OtherHomes`), so none of their
  files is listed, shown, stored, committed or written over. Every git command that
  names files to a client, stages or restores takes its pathspecs from here:

    * `all` - the whole repository without them, to put after `--`;
    * `exclude` - the exclusions alone, to follow pathspecs of the caller's own;
    * `held` - pathspecs for the MC's directories themselves;
    * `clean` - options for `git clean`, which deletes a wholly untracked folder
      whatever a pathspec excludes from it.

  Each is empty, and git is asked as if this were not here, unless an MC directory is
  inside the repository. Decided from the MC's directories, never per file. A thread's
  worktree under the data directory is a repository of its own and holds none. For a
  `cwd` in a project registered inside an MC directory, whose files are the user's as
  with `mc_protected?/1`, `all` is that project: what surrounds it is the MC's.

  Other MCs' directories take one git to find, the listing of untracked files a status
  makes, which can take as long as git may run in a large checkout. A caller that has the
  untracked files gives them as `untracked` (`HalC2.Workspace.OtherHomes.in_repository/3`);
  one that asks git for tracked files alone, or for no working tree, asks `own_scope/1`.
  """
  def git_scope(cwd, untracked \\ nil), do: scope(cwd, &other_homes(&1, untracked))

  @doc """
  `git_scope/1` with this MC's directories alone, which lists nothing: for a diff of what
  git tracks. A folder counts as another MC's only while neither the index nor HEAD has a
  file in it, so a diff of the working tree or the index against HEAD names none there. One
  between other commits does only if the files were the project's before the folder was
  marked: that they went is the user's to see.
  """
  def own_scope(cwd), do: git_scope(cwd, [])

  @doc """
  The other MCs' directories `git_scope/1` leaves alone around `cwd`, from the
  repository's top. `untracked` as `HalC2.Workspace.OtherHomes.in_repository/3` takes it.
  """
  def other_homes(cwd, untracked \\ nil) do
    cwd = real(cwd)

    with top when top != nil <- repository_top(cwd),
         [_ | _] = found <- OtherHomes.in_repository(top, mc_roots().roots, untracked),
         homes = Enum.flat_map(found, &around(Path.join(top, &1), cwd)),
         true <- length(homes) <= OtherHomes.most() do
      Enum.map(homes, &below(top, &1))
    else
      _ -> []
    end
  end

  @doc """
  The markers among the untracked files around `cwd`, for `other_homes/2` to take later:
  `HalC2.Workspace.OtherHomes.markers/2`.
  """
  def other_markers(cwd, opts) do
    top = repository_top(real(cwd))
    if top, do: OtherHomes.markers(top, opts), else: []
  end

  # What is held of another MC's directory `home`: all of it, or what is beside the
  # project registered inside it that `cwd` is in. None of it around a `cwd` that is no
  # such project's: a marker above the folder someone works in must not hide that.
  defp around(home, cwd) do
    cond do
      not within?(home, cwd) -> [home]
      project = project_in(home, cwd) -> beside(home, project)
      true -> []
    end
  rescue
    # A folder on the way to the project that cannot be listed.
    File.Error -> []
  end

  defp scope(cwd, others) do
    cwd = real(cwd)
    top = repository_top(cwd)
    {held, project} = if top, do: held_in(top, cwd), else: {[], nil}
    held = held ++ if(top, do: Enum.reject(others.(cwd), &held?(&1, held)), else: [])
    exclude = excluding(held)
    whole = if project, do: ":(top,literal)" <> below(top, project), else: ":(top)"

    %{
      all: if(held == [], do: [], else: [whole | exclude]),
      exclude: exclude,
      held: Enum.map(held, &(":(top,literal)" <> &1)),
      clean: Enum.flat_map(held, &["-e", clean_pattern(&1)])
    }
  end

  # Whether `path` is in one of `held`, both from the repository's top, which "" is.
  defp held?(path, held), do: Enum.any?(held, &(&1 == "" or within?(&1, path)))

  @doc "The top of the repository the real folder `dir` is in, nil outside one."
  # Read from the disk rather than asked of git, which would cost every repository a run.
  def repository_top(dir) do
    cond do
      repository?(dir) -> dir
      Path.dirname(dir) == dir -> nil
      true -> repository_top(Path.dirname(dir))
    end
  end

  @doc "Whether `dir` is the top of a repository, a worktree or a submodule."
  def repository?(dir) do
    git = Path.join(dir, ".git")
    info = &kind(:file.read_file_info(&1, [:raw, time: :posix]))
    info.(git) == :regular or info.(Path.join(git, "HEAD")) != nil
  end

  defp held_in(top, cwd) do
    mc = mc_roots()
    roots = Enum.filter(mc.roots, &within?(top, &1))
    project = Enum.find_value(roots -- mc.legacy, &project_in(&1, cwd))

    held =
      Enum.flat_map(roots, &if(project, do: beside(&1, project), else: [&1])) ++
        Enum.filter(mc_links(), &within?(top, &1))

    {held |> Enum.uniq() |> Enum.map(&below(top, &1)), project}
  end

  defp below(top, path),
    do: path |> String.replace_prefix(top, "") |> String.trim_leading("/")

  # The project registered inside the MC directory `root` that `cwd` is in.
  defp project_in(root, cwd) do
    if within?(root, cwd),
      do:
        Enum.find(registered_roots(), fn project ->
          project != root and within?(root, project) and within?(project, cwd)
        end)
  end

  # Everything at `path` but `project` and the folders leading to it.
  defp beside(project, project), do: []

  # `path` is an MC directory, or a folder in one.
  # sobelow_skip ["Traversal.FileModule"]
  defp beside(path, project) do
    if within?(path, project),
      do:
        for(name <- File.ls!(path), do: Path.join(path, name))
        |> Enum.flat_map(&beside(&1, project)),
      else: [path]
  end

  # The links the MC's directories are reached through: git sees such a link as a file
  # of the repository it is in, and removing it would cut the MC off from its state.
  defp mc_links do
    for dir <- Enum.uniq(Map.values(HalC2.Paths.dirs())),
        path <- dir |> Path.expand() |> Path.split() |> Enum.scan(&Path.join(&2, &1)),
        match?({:ok, _}, :prim_file.read_link(path)),
        uniq: true,
        do: Path.join(real(Path.dirname(path)), Path.basename(path))
  end

  @doc "The pathspecs that leave out `paths`, from the repository's top, and what is in them."
  def excluding(paths), do: Enum.flat_map(paths, &exclusion/1)

  # Pathspecs that leave out `path` and what is in it. `git add` refuses a pathspec whose
  # literal start is inside a submodule, an exclusion too, though the submodule's files
  # are not its to add. As a pattern that starts with an escape, `path` has no literal
  # start, and matches the same files.
  defp exclusion(""), do: [":(top,exclude,literal)"]

  defp exclusion(path) do
    pattern =
      case String.replace(path, ~r/[\\\[\]*?]/, "\\\\\\0") do
        "\\" <> _ = escaped -> escaped
        plain -> "\\" <> plain
      end

    [":(top,exclude,glob)" <> pattern, ":(top,exclude,glob)" <> pattern <> "/**"]
  end

  @doc "A gitignore pattern for `path` alone, named from the repository's top (for `git clean -e`)."
  def clean_pattern(""), do: "/*"
  def clean_pattern(path), do: "/" <> String.replace(path, ~r/[\\\[\]*?! ]/, "\\\\\\0")

  # The roots the checks below compare against, resolved once: a scan or a
  # search filters many files against one of these, never re-resolving the
  # MC's or the registered projects' roots per file.
  defp mc_roots do
    legacy =
      for name <- HalC2.Paths.legacy_names(),
          do: real(Path.join(HalC2.Paths.user_home(), name))

    roots = Enum.uniq(Enum.map(Map.values(HalC2.Paths.dirs()), &real/1) ++ legacy)
    %{roots: roots, legacy: legacy, data: real(HalC2.Paths.data_dir())}
  end

  defp protection(%{roots: roots} = mc) do
    # The folders holding the MC's worktrees that sit inside its own directories (the
    # default always does). One that holds an MC directory, such as a worktree
    # location of `~`, must not open that directory up.
    worktrees =
      for dir <- HalC2.WorktreeLocation.roots(),
          dir = real(dir),
          Enum.any?(roots, &within?(&1, dir)),
          do: dir

    Map.merge(mc, %{worktrees: worktrees, registered: registered_roots()})
  end

  defp protected_with?(resolved, ctx) do
    cond do
      Enum.any?(ctx.worktrees, &within?(&1, resolved)) -> false
      hard_with?(resolved, ctx) -> true
      not Enum.any?(ctx.roots, &within?(&1, resolved)) -> false
      registered_inside_mc?(resolved, ctx) -> false
      true -> true
    end
  end

  # A project registered inside an MC directory keeps its own files there; one
  # that merely contains an MC directory (a project at the user's home) does not
  # open that directory up.
  defp registered_inside_mc?(resolved, ctx) do
    Enum.any?(ctx.registered, fn project ->
      within?(project, resolved) and
        Enum.any?(ctx.roots, &(within?(&1, project) and within?(&1, resolved)))
    end)
  end

  # The credential material itself: blocked even inside a registered project
  # that happens to contain the MC's directories.
  defp hard_with?(resolved, ctx) do
    resolved == Path.join(ctx.data, "access-token") or
      within?(Path.join(ctx.data, "secrets"), resolved) or
      within?(Path.join(ctx.data, "cluster"), resolved) or
      Enum.any?(ctx.legacy, &within?(&1, resolved)) or
      (Path.dirname(resolved) in ctx.roots and
         String.contains?(Path.basename(resolved), ".sqlite"))
  end

  defp registered_roots do
    Enum.map(HalC2.Projects.roots(), &canonical_root/1)
  catch
    :exit, _ -> []
  end

  # Whether any protected root overlaps `root` (inside it, or containing it):
  # the only case where per-file filtering of a scan or search can bite.
  defp overlaps_protected?(root, ctx) do
    resolved = real(root)
    Enum.any?(ctx.roots, &(within?(resolved, &1) or within?(&1, resolved)))
  end

  # A path under the root, which must stay under it once symlinks resolve.
  defp inside(root, relative, error, separators \\ ["/", "\\"]) do
    relative = normalize(relative)

    # A `..` between backslashes is refused where they are part of a name too: what reads
    # the path next may take them for separators.
    cond do
      Path.type(relative) != :relative or ".." in String.split(relative, separators) ->
        error.("workspace_path_outside_root", "'#{relative}' is outside the workspace.")

      not within?(real(root), real(Path.join(root, relative))) ->
        error.("resolved_path_outside_root", "'#{relative}' resolves outside the workspace.")

      mc_protected?(Path.join(root, relative)) ->
        error.("workspace_path_outside_root", "'#{relative}' is outside the workspace.")

      true ->
        {:ok, Path.join(root, relative)}
    end
  end

  # As `inside/3`, for a file: the root's own folder is not one.
  defp inside_file(root, relative, error) do
    if Path.expand(normalize(relative), root) == root,
      do: error.("workspace_path_outside_root", "'#{relative}' is outside the workspace."),
      else: inside(root, relative, error)
  end

  @doc "Whether `path` is `root` or under it; both absolute and normalized."
  def within?(root, path),
    do: path == root or String.starts_with?(path, String.trim_trailing(root, "/") <> "/")

  @doc """
  The real path of `path`, or of its nearest existing ancestor joined with the rest:
  what a path under a root must still be under once symlinks resolve
  (`HalC2.MachineFiles.Share` holds another machine's reads to the same rule).
  Resolved one name at a time as the kernel does: a `..` leaves the directory a
  link led to, not the link's name.
  """
  def real(path), do: real(Path.split(Path.absname(path)), "/", 0)

  # A link loop resolves no further than this.
  defp real(parts, acc, links) when links > 40, do: Path.join([acc | parts])
  defp real([], acc, _links), do: acc
  defp real(["/" | rest], _acc, links), do: real(rest, "/", links)
  defp real(["." | rest], acc, links), do: real(rest, acc, links)
  defp real([".." | rest], acc, links), do: real(rest, Path.dirname(acc), links)

  defp real([part | rest], acc, links) do
    next = Path.join(acc, part)

    # Not through the file server (`HalC2.MachineFiles.Share` runs this).
    # With the names that are not UTF-8, which come as the bytes they are.
    case :prim_file.read_link_all(next) do
      {:ok, target} ->
        target = IO.chardata_to_string(target)
        real(Path.split(target) ++ rest, acc, links + 1)

      {:error, _} ->
        real(rest, next, links)
    end
  end

  defp normalize(relative) do
    relative
    |> slashes()
    |> String.trim_leading("./")
    |> String.trim_trailing("/")
  end

  defp stat(path, error) do
    case File.stat(path) do
      {:ok, stat} -> {:ok, stat}
      {:error, reason} -> error.("operation_failed", "Could not read '#{path}': #{reason}")
    end
  end

  # The file's first `max` bytes, and whether there are more: one byte past `max` is
  # asked for, so that is seen rather than taken from the file's size.
  defp read_head(_path, 0, _error), do: {:ok, "", true}

  defp read_head(path, max, error) do
    case File.open(path, [:read, :binary, :raw], &read_on(&1, max + 1, [])) do
      {:ok, {:ok, data}} when byte_size(data) > max -> {:ok, binary_part(data, 0, max), true}
      {:ok, {:ok, data}} -> {:ok, data, false}
      _ -> error.("operation_failed", "Could not read '#{path}'.")
    end
  end

  # Reads until there is no more or `want` bytes are in, however few come at a time.
  # `:file_read` stands in for the filesystem in tests.
  defp read_on(_file, 0, read), do: {:ok, IO.iodata_to_binary(read)}

  defp read_on(file, want, read) do
    case Application.get_env(:hal_c2, :file_read, &:file.read/2).(
           file,
           min(want, @read_chunk_bytes)
         ) do
      {:ok, data} when data != "" -> read_on(file, want - byte_size(data), [read, data])
      {:error, _} = error -> error
      _end -> {:ok, IO.iodata_to_binary(read)}
    end
  end

  defp mkdir(dir, error) do
    case File.mkdir_p(dir) do
      :ok -> :ok
      {:error, reason} -> failed("create", dir, reason, error)
    end
  end

  # What is beside the file while it is saved is held to the rules the file was: inside the
  # project, unless the file was saved by its full path, and never among the MC's own.
  defp write(root, path, shown, contents, error) do
    in_project? = Path.type(shown) != :absolute

    allowed? = fn beside ->
      (not in_project? or within?(real(root), real(beside))) and not mc_protected?(beside)
    end

    with {:error, reason} <- HalC2.FileSave.write(real(path), contents, allowed?),
         do: failed("write", path, reason, error)
  end

  defp failed(verb, path, reason, error),
    do:
      error.(
        "operation_failed",
        "Could not #{verb} '#{path}': #{HalC2.FileSave.format_error(reason)}"
      )

  defp file_error(tag, input, failure, message) do
    {:error,
     %{
       "_tag" => tag,
       "cwd" => input["cwd"],
       "relativePath" => input["relativePath"],
       "failure" => failure,
       "message" => message
     }}
  end

  defp entries_error(tag, cwd, failure, message) do
    {:error, %{"_tag" => tag, "cwd" => cwd, "failure" => failure, "message" => message}}
  end
end
