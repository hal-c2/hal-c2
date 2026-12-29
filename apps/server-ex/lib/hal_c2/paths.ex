defmodule HalC2.Paths do
  @moduledoc """
  Where the MC keeps its files, and path helpers that must agree across modules
  that guard the filesystem.

  The MC sorts its files into four kinds (`features/mc/platform/storage-layout.feature`):
  config (settings, keybindings, themes), data (what the user cannot get back),
  state (logs, the migration record) and cache (what can be downloaded again). Each
  kind is HAL-C2's directory for that kind plus an `elixir` level, so the MC never
  collides with another server that shares the root
  (`packages/shared/src/xdgDirs.ts` is the twin of `app_dirs/4`).

  The `:home` application env picks the layout:

  - `nil`: the XDG Base Directory layout, `~/.config/hal-c2/elixir` and so on.
  - `:dev`: the same layout in the development profile, `~/.config/hal-c2-dev/elixir`
    and so on, so a dev MC never opens the installed app's files.
  - `{:root, dir}`: one HAL-C2 root, `<dir>/{config,data,state,cache}/elixir`
    (`HAL_C2_HOME`, a checkout's `.hal-c2`, the desktop app's home).
  - `{:mc, dir}`: a root for the MC alone, `<dir>/{config,data,state,cache}`
    (`HAL_C2_MC_HOME`).
  - a directory: every kind in that one directory, the layout tests start MCs in.

  A root that is relative or names an old home (`~/.t3`, `~/.hal-c2`, or a directory
  inside one for `{:mc, dir}`) is ignored: old homes are only ever read by
  `HalC2.Migration`.
  """

  @app "hal-c2"
  @dev_app "hal-c2-dev"
  @mc "elixir"
  @kinds [:config, :data, :state, :cache]
  @legacy [".hal-c2", ".t3"]

  @doc "The old home directory names under a user's home (`~/.hal-c2`, `~/.t3`)."
  def legacy_names, do: @legacy

  @doc "The MC's settings, keybindings and themes."
  def config_dir, do: dirs().config
  @doc "The MC's database, secrets, attachments, worktrees and other data it cannot get back."
  def data_dir, do: dirs().data
  @doc "The MC's logs and the migration record."
  def state_dir, do: dirs().state
  @doc "The MC's downloaded tools and other data it can fetch again."
  def cache_dir, do: dirs().cache

  @doc "The MC's four directories under the configured `:home`, for this process."
  def dirs, do: mc_dirs(Application.get_env(:hal_c2, :home), System.get_env(), user_home())

  @doc """
  Creates the MC's directories that do not exist yet, and the data directory's
  `secrets`, readable only by the user. One an earlier MC or the installer
  left wider is tightened: the MC's folders are its owner's alone (upstream
  #27904), their parents are not touched. Each of the four is marked as an MC's
  (`HalC2.HomeMarker`).
  """
  # The directories are this MC's own, from its configured home.
  # sobelow_skip ["Traversal.FileModule"]
  def ensure!(dirs \\ dirs()) do
    for dir <- Enum.map(@kinds, &Map.fetch!(dirs, &1)) ++ [Path.join(dirs.data, "secrets")] do
      mkdir_private!(dir)
      File.chmod!(dir, 0o700)
    end

    @kinds
    |> Enum.map(&Map.fetch!(dirs, &1))
    |> Enum.uniq()
    |> Enum.each(&HalC2.HomeMarker.write/1)
  end

  @doc """
  Creates `dir` and each missing parent with mode 0700, as the XDG specification asks.
  Directories that exist are left as they are.
  """
  def mkdir_private!(dir) do
    dir = Path.expand(dir)

    unless File.dir?(dir) do
      mkdir_private!(Path.dirname(dir))

      case File.mkdir(dir) do
        :ok -> File.chmod!(dir, 0o700)
        {:error, :eexist} -> :ok
        {:error, reason} -> raise File.Error, reason: reason, action: "make directory", path: dir
      end
    end

    :ok
  end

  @doc """
  Removes `path` and all in it, also folders their owner may not list or write: an agent
  makes such, to keep its files or by unpacking a read-only cache.
  """
  # Callers name a folder of this MC's own. Neither step follows a link inside it.
  # sobelow_skip ["Traversal.FileModule"]
  @spec remove_tree(Path.t()) :: :ok | {:error, File.posix()}
  def remove_tree(path) do
    with {:error, _, _} <- File.rm_rf(path),
         _ = HalC2.Executable.cmd("sh", ["-c", ~S(exec chmod -R u+rwX "$0" 2>/dev/null), path]),
         {:error, reason, _} <- File.rm_rf(path) do
      {:error, reason}
    else
      {:ok, _} -> :ok
    end
  end

  @doc """
  `File.mkdir_p/1` for only the folders that are missing: it makes every parent and
  takes "already exists" for success, but a Windows drive root or share refuses to be
  made with "access denied" (upstream #18265).
  """
  # Callers name a project's workspace root, which passed `HalC2.Projects.mutate/2`'s checks.
  # sobelow_skip ["Traversal.FileModule"]
  def mkdir_missing(dir) do
    parent = Path.dirname(dir)

    if File.dir?(dir) or parent == dir do
      :ok
    else
      with :ok <- mkdir_missing(parent),
           {:error, reason} <- File.mkdir(dir) do
        # Another process can have made it meanwhile.
        if File.dir?(dir), do: :ok, else: {:error, reason}
      end
    end
  end

  @doc """
  Creates an empty file at `path`, readable by its owner alone, unless one is there.
  A file that is there is left as it is, never truncated, so of two writers that both
  find `path` missing, the second does not erase what the first appended.
  """
  # Callers name a file in this MC's own directories.
  # sobelow_skip ["Traversal.FileModule"]
  def create_private!(path) do
    # :exclusive refuses a file already at `path`, so only the writer that created it
    # sets its mode.
    case File.open(path, [:write, :exclusive]) do
      {:ok, file} ->
        File.close(file)
        File.chmod!(path, 0o600)

      {:error, :eexist} ->
        :ok

      {:error, reason} ->
        raise File.Error, reason: reason, action: "create file", path: path
    end
  end

  @doc """
  What the file at `path` holds, at most `max` bytes: `{:error, :too_big}` over that and
  `{:error, :not_regular}` for anything but a file. For files somebody else wrote, such as
  a repository's: a link there can lead to a pipe, which would block its reader, or to a
  device or a file of `/proc`, which can be read without end. Only what `stat` shows as a
  file is opened, and no more than `max` bytes are read whatever size it claims. A file
  swapped for another kind between the two is not caught. Pass `File.lstat/1`'s answer as
  `stat` to refuse a link.
  """
  # Callers name a file of their own choosing, never one a client sent.
  # sobelow_skip ["Traversal.FileModule"]
  @spec read_regular(
          Path.t(),
          non_neg_integer,
          {:ok, File.Stat.t()} | {:error, File.posix()} | nil
        ) ::
          {:ok, binary} | {:error, :too_big | :not_regular | File.posix()}
  def read_regular(path, max, stat \\ nil) do
    case stat || File.stat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size <= max ->
        case File.open(path, [:read, :binary], &IO.binread(&1, max + 1)) do
          {:ok, :eof} -> {:ok, ""}
          {:ok, raw} when is_binary(raw) and byte_size(raw) <= max -> {:ok, raw}
          {:ok, raw} when is_binary(raw) -> {:error, :too_big}
          {:ok, {:error, reason}} -> {:error, reason}
          {:error, reason} -> {:error, reason}
        end

      {:ok, %File.Stat{type: :regular}} ->
        {:error, :too_big}

      {:ok, _} ->
        {:error, :not_regular}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  How many bytes the disk of the folder `dir` has free for this user, or `nil` when the
  machine does not say.
  """
  # `df` answers in kilobyte blocks.
  @spec free_space(Path.t()) :: non_neg_integer | nil
  def free_space(dir) do
    case HalC2.Executable.cmd("df", ["-Pk", dir], stderr_to_stdout: true) do
      {out, 0} ->
        with [_header, line | _] <- String.split(out, "\n", trim: true),
             [_, _, _, avail | _] <- String.split(line),
             {kb, ""} <- Integer.parse(avail),
             do: kb * 1024,
             else: (_ -> nil)

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  @doc """
  Replaces the file at `path` with `content` and `mode`, through a new file beside
  it renamed over it: a reader, or a crash, sees the old file or the new one whole,
  and a link at `path` is replaced rather than written through. The new file is
  created under the umask and set to `mode` before any of `content` is written, so
  `path` never names it under a wider mode; one opened in that moment could still
  read it, so keep a secret in a directory only the MC can enter (`mkdir_private!/1`).
  """
  # Callers name a file in this MC's own directories.
  # sobelow_skip ["Traversal.FileModule"]
  @spec write_replace(Path.t(), iodata, non_neg_integer) :: :ok | {:error, File.posix()}
  def write_replace(path, content, mode) do
    write_replace(path, content, mode, for(_ <- 1..4, do: tmp_name(path)))
  end

  # A name beside `path` no other writer picks, in this OS process or another.
  defp tmp_name(path),
    do: "#{path}.#{Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)}.tmp"

  # Writes through the first of `tmps` (names beside `path`) it can create, trying
  # the next while one is taken. Only a file this call created is removed, and
  # never once it was renamed into place.
  @doc false
  # Callers name a file in this MC's own directories.
  # sobelow_skip ["Traversal.FileModule"]
  def write_replace(path, content, mode, [tmp | rest]) do
    # :exclusive refuses a file, or a link, already at `tmp`.
    case File.open(tmp, [:write, :exclusive, :binary]) do
      {:ok, file} ->
        written =
          try do
            with :ok <- File.chmod(tmp, mode),
                 :ok <- IO.binwrite(file, content),
                 :ok <- :file.sync(file),
                 do: :ok
          after
            File.close(file)
          end

        with :ok <- written, :ok <- File.rename(tmp, path) do
          :ok
        else
          error ->
            File.rm(tmp)
            error
        end

      {:error, :eexist} when rest != [] ->
        write_replace(path, content, mode, rest)

      error ->
        error
    end
  end

  @hold_tries 20
  @hold_wait_ms 100
  @held [:eacces, :ebusy, :eperm]

  @doc """
  Renames `tmp` over `path`. On Windows a program that holds the file open (a virus
  scanner, a sync client) makes that fail for a moment, so there it is tried every
  `@hold_wait_ms` for about two seconds (`@hold_tries`) while the reason is one of
  `held/0`. `check` is asked before each try, and an error it gives is taken as the
  rename's. `tmp` is still there after a failure.

  `config :hal_c2, file_rename:` is the rename (tests make a holder with it),
  `hold_wait_ms:` the wait between tries.
  """
  @spec rename_waiting(Path.t(), Path.t(), (-> :ok | {:error, reason})) :: :ok | {:error, reason}
        when reason: term
  def rename_waiting(tmp, path, check \\ fn -> :ok end),
    do: rename_waiting(tmp, path, check, @hold_tries)

  defp rename_waiting(tmp, path, check, tries_left) do
    rename = Application.get_env(:hal_c2, :file_rename, &File.rename/2)
    windows? = Application.get_env(:hal_c2, :os_type, :os.type()) == {:win32, :nt}

    case with(:ok <- check.(), do: rename.(tmp, path)) do
      {:error, reason} when reason in @held and windows? and tries_left > 0 ->
        Process.sleep(Application.get_env(:hal_c2, :hold_wait_ms, @hold_wait_ms))
        rename_waiting(tmp, path, check, tries_left - 1)

      done ->
        done
    end
  end

  @doc "The reasons a file held open by another program gives on Windows."
  def held, do: @held

  @doc """
  Where the MC keeps disposable files (`HalC2.Scratch`) given the folder the user chose,
  or `HAL_C2_TMPDIR` without one: a folder of this home's own in it, so MCs given the same
  one never meet, or with neither the cache directory.
  """
  def scratch_dir(folder \\ nil) do
    case absolute(folder || System.get_env("HAL_C2_TMPDIR"), platform()) do
      nil ->
        default_scratch_dir()

      dir ->
        home = :crypto.hash(:sha256, data_dir()) |> Base.encode16(case: :lower)
        Path.join(dir, "hal-c2-" <> binary_part(home, 0, 8))
    end
  end

  @doc "Where disposable files go when nothing chooses another place."
  def default_scratch_dir, do: Path.join(cache_dir(), "tmp")

  @doc "The user's home directory: `HOME` when set, as the XDG specification reads it."
  def user_home, do: System.get_env("HOME") || System.user_home!()

  @doc "`:windows` or `:unix`, the path rules `mc_dirs/4` and `app_dirs/4` follow."
  def platform, do: if(match?({:win32, _}, :os.type()), do: :windows, else: :unix)

  @doc """
  The MC's directories for a `:home` spec (see the moduledoc), the environment
  variables `env` (a map), the user's home and the platform.
  """
  def mc_dirs(spec, env, user_home, platform \\ platform())

  def mc_dirs(dir, _env, _user_home, _platform) when is_binary(dir),
    do: Map.new(@kinds, &{&1, dir})

  def mc_dirs({:mc, dir}, env, user_home, platform) do
    dir = expand_home(dir, user_home)

    if root?(dir, :mc, user_home, platform),
      do: Map.new(@kinds, &{&1, join(platform, [dir, Atom.to_string(&1)])}),
      else: mc_dirs(nil, env, user_home, platform)
  end

  def mc_dirs(spec, env, user_home, platform) do
    app =
      case spec do
        {:root, dir} -> app_dirs(expand_home(dir, user_home), env, user_home, platform)
        :dev -> app_dirs(nil, env, user_home, platform, @dev_app)
        nil -> app_dirs(nil, env, user_home, platform)
      end

    Map.new(@kinds, &{&1, join(platform, [Map.fetch!(app, &1), @mc])})
  end

  @doc """
  The `:home` the command-line flags in `args` choose, and the arguments left:
  `{:ok, home | nil, rest}`, or `{:error, message}` for an unknown flag, a flag
  with no directory, both flags, or an old home. `--home-dir <dir>` is a root for
  the MC alone (`{:mc, dir}`, as `HAL_C2_MC_HOME`); `--base-dir <dir>` a HAL-C2
  root (`{:root, dir}`, as `HAL_C2_HOME`). A relative `dir` is from the current
  directory. A flag wins over both variables: the caller puts the home it returns
  in the `:home` env over what config/runtime.exs read. The release's wrapper
  reads the same flags (`rel/overlays/bin/hal-c2-data-dir`).
  """
  def home_flags(args) do
    case OptionParser.parse(args, strict: [home_dir: :string, base_dir: :string]) do
      {[], rest, []} ->
        {:ok, nil, rest}

      {[{flag, dir}], rest, []} ->
        flag_home(flag, dir, rest)

      {[_, _], _, []} ->
        {:error, "Give --home-dir or --base-dir, not both."}

      {_, _, [{flag, _} | _]} when flag in ~w(--home-dir --base-dir) ->
        {:error, "#{flag} needs a directory."}

      {_, _, [{flag, _} | _]} ->
        {:error, "Unknown argument #{flag}."}
    end
  end

  @doc """
  For a command with arguments of its own: takes `--home-dir` and `--base-dir` (and
  their `--flag=dir` forms) out of `args`, wherever they stand, and makes the home
  they choose this VM's (`home_flags/1` reads them). `{:ok, rest}` with the other
  arguments untouched, or `{:error, message}`. The first thing every MC command that
  reads a home does, so `pair`, `doctor` and the rest act on the home the MC runs
  with, not the default.
  """
  def take_home_flags(args) do
    {flags, rest} = split_home_flags(args, [], [])

    with {:ok, home, []} <- home_flags(flags) do
      if home, do: Application.put_env(:hal_c2, :home, home)
      {:ok, rest}
    end
  end

  @home_flags ~w(--home-dir --base-dir)

  defp split_home_flags([], flags, rest), do: {Enum.reverse(flags), Enum.reverse(rest)}

  # `--` ends the options, as in `OptionParser`: what follows is left as it is.
  defp split_home_flags(["--" | _] = tail, flags, rest),
    do: {Enum.reverse(flags), Enum.reverse(rest, tail)}

  defp split_home_flags([flag, dir | tail], flags, rest)
       when flag in @home_flags and is_binary(dir) do
    if String.starts_with?(dir, "-"),
      do: split_home_flags([dir | tail], [flag | flags], rest),
      else: split_home_flags(tail, [dir, flag | flags], rest)
  end

  defp split_home_flags([arg | tail], flags, rest) do
    # A `--flag=dir` stays one token, so a dir that starts with `-` is still its value.
    if arg in @home_flags or String.starts_with?(arg, ["--home-dir=", "--base-dir="]) do
      split_home_flags(tail, [arg | flags], rest)
    else
      split_home_flags(tail, flags, [arg | rest])
    end
  end

  defp flag_home(flag, dir, rest) do
    {kind, name} = if flag == :home_dir, do: {:mc, "--home-dir"}, else: {:root, "--base-dir"}

    # A name may end in a space, so only a blank one is trimmed away.
    if String.trim(dir) == "" do
      {:error, "#{name} needs a directory."}
    else
      dir = Path.expand(dir)

      if root?(dir, kind, user_home()),
        do: {:ok, {kind, dir}, rest},
        else:
          {:error,
           "#{name} #{dir} is an old home (~/.t3 or ~/.hal-c2), which HAL-C2 only copies from. Choose another directory."}
    end
  end

  @doc "The command-line flags that choose `home` (`home_flags/1`): none for any other home."
  def home_args({:mc, dir}), do: ["--home-dir", dir]
  def home_args({:root, dir}), do: ["--base-dir", dir]
  def home_args(_home), do: []

  @doc """
  `dir` with a leading `~` meaning `user_home`, as a shell reads it: `~` and `~/rest`
  (`~\\rest` too). `~name`, another user's home, stays as written, so it is relative.
  A `rest` that ends in a space keeps it.
  """
  def expand_home(dir, user_home) when is_binary(dir) do
    case String.trim_leading(dir) do
      "~/" <> rest -> Path.join(user_home, rest)
      "~\\" <> rest -> Path.join(user_home, rest)
      _ -> if String.trim(dir) == "~", do: user_home, else: dir
    end
  end

  def expand_home(dir, _user_home), do: dir

  @doc """
  HAL-C2's own directories, the ones every client and server shares:
  `%{config, data, state, cache, runtime}`. `root` puts them all under one directory;
  otherwise the XDG variables in `env` (only when absolute) and the platform
  defaults decide, with Windows under `APPDATA\\hal-c2\\config` and
  `LOCALAPPDATA\\hal-c2\\<kind>`; `app` swaps `hal-c2` for a profile such as
  `hal-c2-dev`. A root that is relative or an old home is ignored.
  """
  def app_dirs(root, env, user_home, platform \\ platform(), app \\ @app) do
    if root && root?(root, :root, user_home, platform) do
      state = join(platform, [root, "state"])

      %{
        config: join(platform, [root, "config"]),
        data: join(platform, [root, "data"]),
        state: state,
        cache: join(platform, [root, "cache"]),
        runtime: state
      }
    else
      xdg_dirs(env, user_home, platform, app)
    end
  end

  defp xdg_dirs(env, user_home, :windows, app) do
    app_data =
      absolute(env["APPDATA"], :windows) || join(:windows, [user_home, "AppData", "Roaming"])

    local =
      absolute(env["LOCALAPPDATA"], :windows) || join(:windows, [user_home, "AppData", "Local"])

    # Data, state and cache share one default base on Windows, so there the kind is nested
    # under the app dir. An XDG variable is a base for its kind alone and needs no nesting.
    kind = fn var, default, kind ->
      case absolute(env[var], :windows) do
        nil -> join(:windows, [default, app, kind])
        base -> join(:windows, [base, app])
      end
    end

    state = kind.("XDG_STATE_HOME", local, "state")

    %{
      config: kind.("XDG_CONFIG_HOME", app_data, "config"),
      data: kind.("XDG_DATA_HOME", local, "data"),
      state: state,
      cache: kind.("XDG_CACHE_HOME", local, "cache"),
      runtime: runtime(env, state, :windows, app)
    }
  end

  defp xdg_dirs(env, user_home, :unix, app) do
    kind = fn var, default ->
      join(:unix, [absolute(env[var], :unix) || join(:unix, [user_home | default]), app])
    end

    state = kind.("XDG_STATE_HOME", [".local", "state"])

    %{
      config: kind.("XDG_CONFIG_HOME", [".config"]),
      data: kind.("XDG_DATA_HOME", [".local", "share"]),
      state: state,
      cache: kind.("XDG_CACHE_HOME", [".cache"]),
      runtime: runtime(env, state, :unix, app)
    }
  end

  defp runtime(env, state, platform, app) do
    case absolute(env["XDG_RUNTIME_DIR"], platform) do
      nil -> state
      base -> join(platform, [base, app])
    end
  end

  @doc """
  The old homes the migration may copy from, most specific first: a `HAL_C2_HOME`
  that names an old home (services installed before wrote one), then `T3CODE_HOME`
  and `T3_HOME`, then `~/.hal-c2` and `~/.t3`. The caller keeps the first that exists.
  """
  def legacy_candidates(env, user_home, platform \\ platform()) do
    old_root =
      with root when root != nil <- absolute(env["HAL_C2_HOME"], platform),
           true <- legacy_home?(root, user_home, platform),
           do: root,
           else: (_ -> nil)

    named = [old_root, absolute(env["T3CODE_HOME"], platform), absolute(env["T3_HOME"], platform)]
    homes = for name <- @legacy, do: join(platform, [user_home, name])

    (Enum.reject(named, &is_nil/1) ++ homes)
    |> Enum.uniq_by(&normalize(&1, platform))
  end

  @doc "True when `dir` is `~/.hal-c2` or `~/.t3`: a migration source, never a root."
  def legacy_home?(dir, user_home, platform \\ platform()) do
    dir = normalize(dir, platform)
    Enum.any?(@legacy, &(normalize(join(platform, [user_home, &1]), platform) == dir))
  end

  @doc "A trimmed absolute path, or nil: the XDG specification ignores relative values."
  def absolute(nil, _platform), do: nil

  def absolute(value, platform) do
    value = String.trim(value)

    cond do
      value == "" -> nil
      platform == :windows and value =~ ~r/^([A-Za-z]:)?[\\\/]/ -> value
      platform == :unix and String.starts_with?(value, "/") -> value
      true -> nil
    end
  end

  @doc """
  Whether `dir` may be a root of `kind` (`:root` for `HAL_C2_HOME`, `:mc` for
  `HAL_C2_MC_HOME`): absolute, and not an old home. An MC root inside one is
  refused too, since an MC home an earlier install wrote was `~/.t3/elixir` or `~/.hal-c2/elixir`.
  """
  def root?(dir, kind, user_home, platform \\ platform()) do
    case absolute(dir, platform) do
      nil ->
        false

      dir ->
        normalized = normalize(dir, platform)
        sep = if platform == :windows, do: "\\", else: "/"

        not Enum.any?(@legacy, fn name ->
          legacy = normalize(join(platform, [user_home, name]), platform)

          legacy == normalized or
            (kind == :mc and String.starts_with?(normalized, legacy <> sep))
        end)
    end
  end

  defp join(:unix, parts), do: Path.join(parts)

  defp join(:windows, [first | rest]),
    do: Enum.reduce(rest, first, &(String.trim_trailing(&2, "\\") <> "\\" <> &1))

  defp normalize(dir, :unix), do: dir |> Path.expand() |> String.trim_trailing("/")

  defp normalize(dir, :windows),
    do: dir |> String.replace("/", "\\") |> String.trim_trailing("\\") |> String.downcase()

  @doc """
  The path with every symlink resolved, `{:ok, real}` when it exists, or
  `{:error, reason}`. For containment checks: compare real paths, never the
  requested ones.
  """
  def real(path), do: resolve(Path.split(from_root(path)), "/", 0)

  @doc """
  `path` with every symlink in it resolved, existing or not: the longest prefix
  that exists is resolved and the rest is kept as written. nil past `max_links` links
  (a loop, or more than the system follows; Linux follows 40, pass that to read a path as
  it does). For a path's identity, where two spellings of one directory must agree.
  A `..` leaves what the parts before it resolved to, as the system reads it, so
  `link/..` is the link target's parent, not the link's.
  """
  def canonical(path, max_links \\ 39),
    do: canonical(Path.split(from_root(path)), "/", 0, max_links)

  defp canonical(_parts, _at, depth, max) when depth > max, do: nil
  defp canonical([], at, _depth, _max), do: at
  defp canonical(["/" | rest], _at, depth, max), do: canonical(rest, "/", depth, max)
  defp canonical(["." | rest], at, depth, max), do: canonical(rest, at, depth, max)
  defp canonical([".." | rest], at, depth, max), do: canonical(rest, Path.dirname(at), depth, max)

  defp canonical([part | rest], at, depth, max) do
    next = Path.join(at, part)

    case File.lstat(next) do
      {:ok, %{type: :symlink}} ->
        case :file.read_link_all(next) do
          {:ok, target} ->
            canonical(Path.split(to_string(target)) ++ rest, at, depth + 1, max)

          _ ->
            nil
        end

      {:ok, _} ->
        canonical(rest, next, depth, max)

      # Nothing past here exists, so the rest is read as written. A `..` there can
      # lead back into folders that exist (`new/../link/file`), and links in those
      # are followed too.
      {:error, _} ->
        expanded = Path.expand(Path.join([next | rest]))

        if ".." in rest,
          do: canonical(Path.split(expanded), "/", depth, max),
          else: expanded
    end
  end

  @doc """
  `path`, absolute and free of links (`real/1`), spelled as the disk has it. macOS opens
  `code/EEVEE` when the folder is `code/eevee`, and a tool that compares names then takes
  it for another folder. A part its folder does not list by one other case only is kept as
  written, as is every path on a system whose disks tell case apart.
  """
  def on_disk(path, os \\ Application.get_env(:hal_c2, :os_type, :os.type()))

  def on_disk(path, {:unix, :darwin}) do
    [root | parts] = Path.split(path)
    Enum.reduce(parts, root, &Path.join(&2, listed(&2, &1)))
  end

  def on_disk(path, _os), do: path

  defp listed(dir, name) do
    with {:ok, names} <- File.ls(dir),
         false <- name in names,
         [listed] <- Enum.filter(names, &(folded(&1) == folded(name))) do
      listed
    else
      _ -> name
    end
  end

  defp folded(name), do: name |> String.normalize(:nfc) |> String.downcase()

  defp resolve(_parts, _acc, links) when links > 40, do: {:error, :eloop}

  defp resolve([], acc, _links) do
    if File.exists?(acc), do: {:ok, acc}, else: {:error, :enoent}
  end

  defp resolve(["/" | rest], _acc, links), do: resolve(rest, "/", links)
  defp resolve(["." | rest], acc, links), do: resolve(rest, acc, links)
  defp resolve([".." | rest], acc, links), do: resolve(rest, Path.dirname(acc), links)

  defp resolve([part | rest], acc, links) do
    next = Path.join(acc, part)

    case :file.read_link_all(next) do
      {:ok, target} ->
        resolve(Path.split(to_string(target)) ++ rest, acc, links + 1)

      {:error, :einval} ->
        resolve(rest, next, links)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # `path` made absolute, `~` expanded, with its `.` and `..` left for the walk to
  # resolve after the links before them (`Path.expand/1` would drop `link/..` first).
  defp from_root(path) do
    case Path.split(path) do
      ["~" | rest] -> Path.join([System.user_home!() | rest])
      _ -> Path.absname(path)
    end
  end
end
