defmodule HalC2.Workspace do
  @moduledoc """
  A project's files for clients (`projects.searchEntries`, `listEntries`, `readFile`,
  `searchContents`, `writeFile`): the composer's @-mentions, the file tree and
  viewer, and search.

  Entries come from git where the root is a repository (tracked and untracked files
  that are not ignored), else from a bounded walk; at most 25,000, kept a few seconds
  (`invalidate/1` drops them when a turn ends). Content search runs ripgrep. Literal
  search falls back to git grep where ripgrep is missing; regex search then explains
  that it needs ripgrep. Writes, and reads by a relative path, stay inside
  the workspace root, symlinks included; a write by an absolute path only replaces a
  text file already there, as one read by that path is edited.

  That write reaches any such file the MC's user can write (`~/.bashrc` as much as a
  report the agent left in `/tmp`), which is as much as a shell can do, so a session
  needs `terminal:operate` for it. A relative write whose canonical root is not a
  registered project or worktree needs that scope too (`HalC2.Rpc.required_scope/2`).
  Nothing here ties the path to the thread.

  The MC's own directories are the one exception to host-wide reads: they hold the
  credentials every scope is checked against (`access-token`, `secrets/`, the
  cluster key, the databases), so no client file RPC reads, lists, searches or
  writes inside them at any scope (`mc_protected?/1`). Thread worktrees live under
  the data directory and stay usable.
  """

  use GenServer

  @table __MODULE__
  @max_entries 25_000
  @ttl_ms 10_000
  @read_max_bytes 1_048_576
  @image_read_max_bytes 10 * 1_048_576
  @chat_image_extensions ~w(.avif .bmp .gif .jpeg .jpg .png .svg .tif .tiff .webp)
  @image_extensions ~w(.png .jpg .jpeg .gif .webp .svg .bmp .ico .avif .tiff)
  @walk_skip ~w(.git node_modules .hg .svn _build deps target dist .next .convex)

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end

  @doc """
  Forgets a root's cached entries (a turn may have changed its files), and tells the
  Space pages that are files of it to look again (`HalC2.Space.Files`).
  """
  def invalidate(root) do
    HalC2.Space.Files.changed(root)
    forget(root)
  end

  defp forget(root) do
    :ets.delete(@table, Path.expand(root))
    :ok
  rescue
    ArgumentError -> :ok
  end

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

      {:ok, %{"entries" => Enum.take(matches, limit), "truncated" => length(matches) > limit}}
    end
  end

  @doc "`projects.listEntries`: the whole index, or one directory's children."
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
  `projects.readFile`: up to 1 MB of a text file inside the root, or up to 10 MB of
  an image as base64 (`encoding: "base64"`, for attaching it). An absolute path
  reads a file on the host in place (one an agent left elsewhere); it comes back
  under that path, which `write_file/1` writes back.
  """
  def read_file(%{"cwd" => cwd, "relativePath" => relative} = input) do
    error = &file_error("ProjectReadFileError", input, &1, &2)
    base64? = input["encoding"] == "base64"
    max = if base64?, do: @image_read_max_bytes, else: @read_max_bytes

    with {:ok, root} <- root(cwd, "ProjectReadFileError"),
         {:ok, path, shown} <- read_target(root, relative, error),
         {:ok, %File.Stat{type: :regular, size: size}} <- stat(path, error),
         # By what the path resolves to: a link named like an image reads no other file.
         :ok <- if(base64? and not chat_image?(real(path)), do: :binary, else: :ok),
         # An image too large to attach comes back without its bytes.
         {:ok, head} <- read_head(path, if(base64? and size > max, do: 0, else: max), error) do
      contents = if(base64? or size <= max, do: head, else: whole_characters(head))

      cond do
        base64? ->
          {:ok, result(shown, Base.encode64(contents), size, size > max)}

        text?(contents) ->
          {:ok, result(shown, contents, size, size > max)}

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
    windows? = Application.get_env(:hal_c2, :os_type, :os.type()) == {:win32, :nt}

    case path do
      "~/" <> rest -> Path.join(HalC2.Paths.user_home(), rest)
      "~\\" <> rest when windows? -> Path.join(HalC2.Paths.user_home(), slashes(rest))
      _ -> path
    end
  end

  defp slashes(path), do: String.replace(path, "\\", "/")

  defp read_target(root, relative, error) do
    home = home_path(relative)

    if Path.type(home) == :absolute do
      if mc_protected?(home),
        do: error.("workspace_path_outside_root", "'#{relative}' is outside the workspace."),
        else: {:ok, real(home), home}
    else
      with {:ok, path} <- inside_file(root, relative, error),
           do: {:ok, path, normalize(relative)}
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
  """
  def write_file(%{"cwd" => cwd, "relativePath" => relative, "contents" => contents} = input) do
    error = &file_error("ProjectWriteFileError", input, &1, &2)

    with {:ok, root} <- root(cwd, "ProjectWriteFileError"),
         {:ok, path, shown} <- write_target(root, relative, error),
         :ok <- write(path, contents, error) do
      invalidate(root)
      {:ok, %{"relativePath" => shown}}
    end
  end

  defp write_target(root, relative, error) do
    if Path.type(relative) == :absolute do
      if mc_protected?(relative) do
        error.("workspace_path_outside_root", "'#{relative}' is outside the workspace.")
      else
        with {:ok, path} <- existing_text(real(relative), relative, error),
             do: {:ok, path, relative}
      end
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
          {:ok, current} ->
            if text?(current),
              do: {:ok, path},
              else: error.("binary_file", "'#{shown}' is not a text file.")

          failure ->
            failure
        end

      {:ok, %File.Stat{type: :regular}} ->
        error.("operation_failed", "'#{shown}' is larger than 1 MB.")

      {:ok, %File.Stat{}} ->
        error.("path_not_file", "'#{shown}' is not a file.")

      {:error, _} ->
        error.(
          "workspace_path_outside_root",
          "'#{shown}' is outside the workspace, where only a file that is already there can be saved."
        )
    end
  end

  defp text?(contents), do: String.valid?(contents) and not String.contains?(contents, <<0>>)

  @doc "`projects.searchContents`: lines matching a literal or a regex."
  def search_contents(%{"cwd" => cwd, "query" => query} = input) do
    with {:ok, root} <- root(cwd, "ProjectSearchContentsError") do
      regex = input["useRegex"] == true

      case grep(root, query, regex, input) do
        {:ok, matches, truncated} ->
          {:ok, %{"matches" => drop_protected(matches, root), "truncated" => truncated}}

        # A regex that does not compile is searched for literally.
        {:regex_error, message} ->
          with {:ok, matches, truncated} <- grep(root, query, false, input) do
            {:ok,
             %{
               "matches" => drop_protected(matches, root),
               "truncated" => truncated,
               "regexFallbackError" => message
             }}
          end

        {:error, message} ->
          entries_error("ProjectSearchContentsError", cwd, "search_index_search_failed", message)
      end
    end
  end

  defp drop_protected(matches, root) do
    ctx = protection(mc_roots())

    if overlaps_protected?(root, ctx),
      do: Enum.reject(matches, &protected_with?(real(Path.join(root, &1["path"])), ctx)),
      else: matches
  end

  @doc "A path under `root` that stays under it once symlinks resolve (asset URLs)."
  def resolve(root, relative) do
    inside(Path.expand(root), relative, fn _failure, message ->
      {:error, %{"_tag" => "AssetAccessError", "message" => message}}
    end)
  end

  # --- the index -------------------------------------------------------------------

  defp index(root, tag) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, root) do
      [{^root, at, value}] when now - at < @ttl_ms ->
        {:ok, value}

      _ ->
        value = scan(root)
        :ets.insert(@table, {root, now, value})
        {:ok, value}
    end
  rescue
    error -> entries_error(tag, root, "search_index_create_failed", Exception.message(error))
  end

  defp scan(root) do
    files =
      case HalC2.Git.run(
             root,
             ~w(-c core.fsmonitor=false ls-files -z --cached --others --exclude-standard)
           ) do
        {:ok, %{status: 0, out: out}} ->
          files = out |> String.split(<<0>>, trim: true) |> Enum.uniq()
          ignored = tracked_ignored(root)
          Enum.reject(files, &(&1 in ignored))

        _ ->
          walk(root)
      end

    files = Enum.reject(files, &String.starts_with?(&1, ".git/"))

    # Names only here, so the lexical path decides: no per-file symlink walk over a
    # whole checkout, and reads re-check resolved paths.
    ctx = protection(mc_roots())

    files =
      if overlaps_protected?(root, ctx),
        do: Enum.reject(files, &protected_with?(Path.expand(Path.join(root, &1)), ctx)),
        else: files

    # A link is the one name that does not say where it leads, so a link into the MC's
    # directories goes here, once a scan, and the cached index never holds one. Git and
    # the walk never enter a linked folder: only a listed file can be a link.
    files = Enum.reject(files, &linked_protected?(Path.join(root, &1), ctx))

    directories =
      files
      |> Enum.flat_map(fn file -> file |> Path.dirname() |> ancestors() end)
      |> Enum.uniq()
      |> Enum.sort()

    entries =
      Enum.map(directories, &%{"path" => &1, "kind" => "directory"}) ++
        Enum.map(Enum.sort(files), &%{"path" => &1, "kind" => "file"})

    {Enum.take(entries, @max_entries), length(entries) > @max_entries}
  end

  defp linked_protected?(path, ctx),
    do: match?({:ok, _}, :prim_file.read_link(path)) and protected_with?(real(path), ctx)

  defp ancestors("."), do: []
  defp ancestors(dir), do: [dir | ancestors(Path.dirname(dir))]

  # Outside git: the tree minus the usual build and dependency folders.
  defp walk(root), do: root |> walk("", {[], 0}) |> elem(0)

  # Stops one past the limit, so the index can tell it was cut short.
  defp walk(root, relative, acc) do
    case File.ls(Path.join(root, relative)) do
      {:ok, names} ->
        Enum.reduce(Enum.sort(names), acc, fn name, {files, count} = acc ->
          path = if relative == "", do: name, else: "#{relative}/#{name}"
          full = Path.join(root, path)

          cond do
            count > @max_entries -> acc
            name in @walk_skip -> acc
            File.dir?(full) and not symlink?(full) -> walk(root, path, acc)
            File.regular?(full) -> {[path | files], count + 1}
            true -> acc
          end
        end)

      {:error, _} ->
        acc
    end
  end

  defp symlink?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  # Fuzzy ranking: a name that starts with the query, then one that contains it, then
  # a path containing it, then the query's letters in order; shorter paths first.
  # An empty query browses: the most recently changed entries first, by modification
  # frecency.
  defp rank(entries, root, "") do
    Enum.sort_by(
      entries,
      fn entry ->
        case File.stat(Path.join(root, entry["path"]), time: :posix) do
          {:ok, %File.Stat{mtime: mtime}} -> mtime
          {:error, _} -> 0
        end
      end,
      :desc
    )
  end

  defp rank(entries, _root, query) do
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

  defp image?(path), do: String.downcase(Path.extname(path)) in @image_extensions

  defp trim_leading_dots(query), do: String.replace(query, ~r{^[./]+}, "")

  # --- one directory ---------------------------------------------------------------

  defp list_directory(root, directory) do
    error = fn message ->
      entries_error("ProjectListEntriesError", root, "directory_list_failed", message)
    end

    relative = normalize(directory)

    with {:ok, path} <- inside(root, relative, fn _, message -> error.(message) end),
         :ok <-
           if(".git" in Path.split(relative),
             do: error.("The .git folder is not listed."),
             else: :ok
           ),
         {:ok, names} <- File.ls(path) do
      protected? = mc_protected_check()

      entries =
        for name <- Enum.sort(names),
            name != ".git",
            full = Path.join(path, name),
            File.dir?(full) or File.regular?(full),
            listed?(root, path, full),
            not protected?.(full) do
          %{
            "path" => if(relative in ["", "."], do: name, else: "#{relative}/#{name}"),
            "kind" => if(File.dir?(full), do: "directory", else: "file")
          }
        end

      ignored = ignored(root, Enum.map(entries, & &1["path"]))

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

  # A link is listed as what it points to, unless following it would leave the
  # project, enter git's folders, or loop back into the folder being listed.
  defp listed?(root, dir_path, full) do
    if symlink?(full) do
      root_real = real(root)
      target = real(full)

      within?(root_real, target) and
        not (File.dir?(full) and within?(target, real(dir_path))) and
        ".git" not in Path.split(Path.relative_to(target, root_real))
    else
      true
    end
  end

  # Tracked files an ignore rule has since come to cover (`--cached --ignored`);
  # untracked ones are already left out by the scan's own `--exclude-standard`.
  defp tracked_ignored(root) do
    case HalC2.Git.run(
           root,
           ~w(-c core.fsmonitor=false ls-files -z --cached --ignored --exclude-standard)
         ) do
      {:ok, %{status: 0, out: out}} -> out |> String.split(<<0>>, trim: true) |> MapSet.new()
      _ -> MapSet.new()
    end
  end

  # What git would ignore; nothing outside a repository.
  defp ignored(_root, []), do: MapSet.new()

  defp ignored(root, paths) do
    input = Enum.map_join(paths, "", &(&1 <> <<0>>))

    case HalC2.Git.run(root, ~w(-c core.fsmonitor=false check-ignore -z --stdin), input: input) do
      {:ok, %{status: status, out: out}} when status in [0, 1] ->
        out |> String.split(<<0>>, trim: true) |> MapSet.new()

      _ ->
        MapSet.new()
    end
  end

  # --- content search --------------------------------------------------------------

  defp grep(root, query, regex, input) do
    # `:ripgrep` names the executable; nil searches with git grep (tests).
    rg = Application.get_env(:hal_c2, :ripgrep, "rg")

    if rg = rg && System.find_executable(rg),
      do: ripgrep(rg, root, query, regex, input),
      else: git_grep(root, query, regex, input)
  end

  # Matching lines kept from one file, so one noisy file cannot fill a search.
  @content_max_per_file 100

  defp ripgrep(rg, root, query, regex, input) do
    args =
      ["--json", "--max-count", "#{@content_max_per_file}", "--max-filesize", "1M"] ++
        if(input["caseSensitive"] == true, do: ["--case-sensitive"], else: ["--ignore-case"]) ++
        if(input["wholeWord"] == true, do: ["--word-regexp"], else: []) ++
        if(regex, do: [], else: ["--fixed-strings"]) ++ ["-e", query, "."]

    case run([rg | args], root) do
      {:ok, 2, _out, err} ->
        if regex, do: {:regex_error, String.trim(err)}, else: {:error, String.trim(err)}

      {:ok, _status, out, _err} ->
        {matches, truncated} =
          out
          |> String.split("\n", trim: true)
          |> Stream.map(&JSON.decode!/1)
          |> Stream.filter(&match?(%{"type" => "match", "data" => %{}}, &1))
          |> Stream.map(& &1["data"])
          |> Stream.map(&ripgrep_match/1)
          |> Stream.reject(&is_nil/1)
          |> take_matches(input["limit"] || 100)

        {:ok, matches, truncated}

      {:error, message} ->
        {:error, message}
    end
  end

  defp ripgrep_match(data) do
    case get_in(data, ["lines", "text"]) do
      text when is_binary(text) ->
        content = String.trim_trailing(text, "\n")

        %{
          "path" => data |> get_in(["path", "text"]) |> String.trim_leading("./"),
          "lineNumber" => data["line_number"],
          "lineContent" => content,
          "matchRanges" =>
            for %{"start" => s, "end" => e} <- data["submatches"] || [] do
              # ripgrep counts bytes; clients count characters.
              %{"start" => chars(text, s), "end" => chars(text, e)}
            end
        }

      _ ->
        nil
    end
  end

  defp git_grep(_root, _query, true, _input),
    do: {:error, "Regex search needs ripgrep installed on this environment."}

  defp git_grep(root, query, false, input) do
    in_repo = match?({:ok, _}, HalC2.Git.ok(root, ~w(rev-parse --git-dir)))
    limit = input["limit"] || 100

    args =
      ["grep", "-z", "-n", "--column", "-o", "-I", "--untracked", "-m", to_string(limit + 1)] ++
        if(in_repo, do: [], else: ["--no-index"]) ++
        if(input["caseSensitive"] == true, do: [], else: ["-i"]) ++
        if(input["wholeWord"] == true, do: ["-w"], else: []) ++
        ["-F", "-e", query, "--"]

    case HalC2.Git.run(root, args, max_bytes: 10_000_000) do
      {:ok, %{status: status, out: out}} when status in [0, 1] ->
        {matches, truncated} =
          out
          |> String.split("\n", trim: true)
          |> Stream.flat_map(fn line ->
            case String.split(line, <<0>>, parts: 4) do
              [path, number, column, matched] ->
                [{path, String.to_integer(number), String.to_integer(column), matched}]

              _ ->
                []
            end
          end)
          |> Stream.chunk_by(fn {path, _number, _column, _matched} -> path end)
          |> Stream.flat_map(&git_file_matches(root, &1))
          |> take_matches(limit)

        {:ok, matches, truncated}

      {:ok, %{err: err}} ->
        {:error, String.trim(err)}

      {:error, message} ->
        {:error, message}
    end
  end

  defp git_file_matches(root, [{path, _number, _column, _matched} | _] = matches) do
    full = Path.join(root, path)

    with {:ok, %File.Stat{type: :regular, size: size}} when size <= 1_048_576 <- File.stat(full),
         {:ok, contents} <- read_head(full, @read_max_bytes, fn _, _ -> :unreadable end) do
      lines = String.split(contents, "\n")

      matches
      |> Enum.chunk_by(fn {_path, number, _column, _matched} -> number end)
      |> Enum.take(@content_max_per_file)
      |> Enum.map(fn [{_path, number, _column, _matched} | _] = line_matches ->
        content = Enum.at(lines, number - 1, "")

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

  defp run(cmd, cd) do
    {out, err, status} =
      Exile.stream(cmd, cd: cd, stderr: :consume, ignore_epipe: true)
      |> Enum.reduce_while({[], [], nil}, fn
        {:stdout, data}, {out, err, status} ->
          # Enough for the limit many times over; the rest is dropped.
          if IO.iodata_length(out) > 20_000_000,
            do: {:halt, {out, err, status}},
            else: {:cont, {[out, data], err, status}}

        {:stderr, data}, {out, err, status} ->
          {:cont, {out, [err, data], status}}

        {:exit, {:status, status}}, {out, err, _} ->
          {:cont, {out, err, status}}

        {:exit, other}, {out, err, _} ->
          {:cont, {out, err, other}}
      end)

    {:ok, status, IO.iodata_to_binary(out), IO.iodata_to_binary(err)}
  rescue
    error -> {:error, Exception.message(error)}
  end

  # --- paths -----------------------------------------------------------------------

  @doc "Whether `cwd` canonicalizes to a project or worktree root on this MC."
  def project_root?(cwd) when is_binary(cwd) do
    root = canonical_root(cwd)
    Enum.any?(HalC2.Projects.roots(), &(canonical_root(&1) == root))
  end

  def project_root?(_cwd), do: false

  defp canonical_root(cwd), do: cwd |> Path.expand() |> real()

  defp root(cwd, tag) do
    root = canonical_root(cwd)

    case File.stat(root) do
      {:ok, %File.Stat{type: :directory}} ->
        if mc_protected?(root),
          do:
            entries_error(
              tag,
              cwd,
              "workspace_root_not_found",
              "'#{cwd}' does not exist."
            ),
          else: {:ok, root}

      {:ok, _} ->
        entries_error(tag, cwd, "workspace_root_not_directory", "'#{cwd}' is not a folder.")

      {:error, _} ->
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
  """
  # Only a path inside an MC directory needs the projects and worktrees that may
  # sit there, so most paths are told apart by the MC's directories alone.
  def mc_protected?(path) when is_binary(path) do
    mc = mc_roots()
    resolved = real(path)
    Enum.any?(mc.roots, &within?(&1, resolved)) and protected_with?(resolved, protection(mc))
  end

  def mc_protected?(_path), do: false

  @doc """
  `mc_protected?/1` as a function, for checking many paths (a folder's children,
  a search's results) against the MC's directories found once.
  """
  def mc_protected_check do
    ctx = protection(mc_roots())
    &protected_with?(real(&1), ctx)
  end

  @doc "Whether `path` is an MC directory itself, or inside its credential files."
  def mc_own_dir?(path) when is_binary(path) do
    ctx = protection(mc_roots())
    resolved = real(path)
    resolved in ctx.roots or hard_with?(resolved, ctx)
  end

  def mc_own_dir?(_path), do: false

  @doc "Whether `path` resolves to the MC's credential material itself."
  def mc_credential?(path) when is_binary(path), do: hard_with?(real(path), mc_roots())
  def mc_credential?(_path), do: false

  @doc """
  What git is to leave alone in the repository around `cwd`: the MC's directories
  inside it, so none of their files is listed, shown, stored, committed or written
  over. Every git command that names files to a client, stages or restores takes its
  pathspecs from here:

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
  """
  def git_scope(cwd) do
    cwd = real(cwd)
    top = repository_top(cwd)
    {held, project} = if top, do: held_in(top, cwd), else: {[], nil}
    exclude = Enum.flat_map(held, &exclusion/1)
    whole = if project, do: ":(top,literal)" <> below(top, project), else: ":(top)"

    %{
      all: if(held == [], do: [], else: [whole | exclude]),
      exclude: exclude,
      held: Enum.map(held, &(":(top,literal)" <> &1)),
      clean: Enum.flat_map(held, &["-e", clean_pattern(&1)])
    }
  end

  # Read from the disk rather than asked of git, which would cost every repository a run.
  defp repository_top(dir) do
    git = Path.join(dir, ".git")

    cond do
      File.regular?(git) or File.exists?(Path.join(git, "HEAD")) -> dir
      Path.dirname(dir) == dir -> nil
      true -> repository_top(Path.dirname(dir))
    end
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

  # A gitignore pattern for `path` alone, from the repository's top.
  defp clean_pattern(""), do: "/*"
  defp clean_pattern(path), do: "/" <> String.replace(path, ~r/[\\\[\]*?! ]/, "\\\\\\0")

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
  defp inside(root, relative, error) do
    relative = normalize(relative)

    cond do
      Path.type(relative) != :relative or ".." in Path.split(relative) ->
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
    case :prim_file.read_link(next) do
      {:ok, target} ->
        target = IO.chardata_to_string(target)
        real(Path.split(target) ++ rest, acc, links + 1)

      {:error, _} ->
        real(rest, next, links)
    end
  end

  defp normalize(relative) do
    relative
    |> String.replace("\\", "/")
    |> String.trim_leading("./")
    |> String.trim_trailing("/")
  end

  defp stat(path, error) do
    case File.stat(path) do
      {:ok, stat} -> {:ok, stat}
      {:error, reason} -> error.("operation_failed", "Could not read '#{path}': #{reason}")
    end
  end

  defp read_head(_path, 0, _error), do: {:ok, ""}

  defp read_head(path, max, error) do
    case File.open(path, [:read, :binary], &IO.binread(&1, max)) do
      {:ok, data} when is_binary(data) -> {:ok, data}
      {:ok, :eof} -> {:ok, ""}
      _ -> error.("operation_failed", "Could not read '#{path}'.")
    end
  end

  defp mkdir(dir, error) do
    case File.mkdir_p(dir) do
      :ok -> :ok
      {:error, reason} -> error.("operation_failed", "Could not create '#{dir}': #{reason}")
    end
  end

  defp write(path, contents, error) do
    case File.write(path, contents) do
      :ok -> :ok
      {:error, reason} -> error.("operation_failed", "Could not write '#{path}': #{reason}")
    end
  end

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
