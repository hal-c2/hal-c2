defmodule HalC2.Migration do
  @moduledoc """
  The one-shot copy from an old home into the MC's own directories
  (`features/mc/platform/storage-migration.feature`).

  A user coming from T3 Code has `~/.t3`, an early HAL-C2 user `~/.hal-c2`. The first
  time the MC starts with no database of its own and no migration record, it copies
  what the user cannot get back from `<old home>/elixir` into its config, data and
  state directories (`HalC2.Paths`). The old home is chosen by
  `HalC2.Paths.legacy_candidates/3`, first one that exists.

  The old home is only read, never changed: the database is copied with `VACUUM INTO`
  from a read-only (and, with no writer, immutable) connection, so a T3 Code still
  running against it is undisturbed and the copy is a consistent snapshot. Caches,
  downloaded tools and worktrees are not copied; threads keep working in the worktrees
  where they are.

  Everything is copied into `<dir>.migrating-<pid>` beside each directory and moved
  into place only when the whole copy succeeded, the database last. A copy that fails
  leaves nothing behind, logs a warning and the MC starts fresh; one cut short by a
  crash leaves a staging directory the next start removes before copying again. Only
  one whose MC is surely gone: its pid has no process now, or one that is no MC. A copy
  that cannot be removed is logged and left.

  `<state>/migrated-from.json` records the source, when it ran and what was copied, so
  the migration runs once. `HAL_C2_NO_MIGRATE=1` records a skipped migration instead.
  """

  require Logger

  alias Exqlite.Sqlite3
  alias HalC2.Paths
  alias HalC2.Subprocess.Orphans

  @config ~w(settings.json keybindings.json themes)
  @data ~w(environment-id access-token secrets attachments provider-auth plugins cluster
           scheduled-tasks.json providers device upgrades)
  @state ~w(logs)
  @databases ~w(hal-c2.sqlite t3.sqlite)

  @doc """
  Migrates when there is something to migrate from and nothing migrated yet:
  `{:migrated, source}`, `:skipped` (`HAL_C2_NO_MIGRATE`), `:no_source`,
  `:not_needed`, or `{:failed, source, reason}`.

  Options: `:dirs` (default `HalC2.Paths.dirs/0`), `:env` (default the process
  environment), `:user_home`, and `:copy_file`, the `(from, to -> :ok)` that copies
  one file.
  """
  def run(opts \\ []) do
    dirs = opts[:dirs] || Paths.dirs()
    env = opts[:env] || System.get_env()
    user_home = opts[:user_home] || Paths.user_home()
    record = record_path(dirs)

    cond do
      File.exists?(Path.join(dirs.data, "hal-c2.sqlite")) or File.exists?(record) ->
        :not_needed

      env["HAL_C2_NO_MIGRATE"] == "1" ->
        write_record(record, %{"source" => nil, "skipped" => true, "at" => now()})
        :skipped

      source = Enum.find(Paths.legacy_candidates(env, user_home), &File.dir?/1) ->
        migrate(source, dirs, record, opts[:copy_file] || (&copy_file/2))

      true ->
        :no_source
    end
  end

  @doc "Where the migration is recorded: `<state>/migrated-from.json`."
  def record_path(dirs \\ Paths.dirs()), do: Path.join(dirs.state, "migrated-from.json")

  defp migrate(source, dirs, record, copy) do
    old = Path.join(source, "elixir")
    stage = "migrating-#{System.pid()}"
    kinds = [config: @config, state: @state, data: @data]

    # A copy an earlier start was cut off in is never used.
    for {kind, _} <- kinds, do: remove_unfinished(dirs[kind])

    stagings = for {kind, _} <- kinds, into: %{}, do: {kind, "#{dirs[kind]}.#{stage}"}

    try do
      # The database first, into staging: it is never at its final path half-copied.
      database =
        case Enum.find(@databases, &regular?(Path.join(old, &1))) do
          nil ->
            []

          name ->
            Paths.mkdir_private!(stagings.data)
            snapshot(Path.join(old, name), Path.join(stagings.data, "hal-c2.sqlite"))
            ["elixir/" <> name]
        end

      copied =
        for {kind, names} <- kinds, name <- names, from = Path.join(old, name), regular?(from) do
          Paths.mkdir_private!(stagings[kind])
          copy_tree(from, Path.join(stagings[kind], name), copy)
          "elixir/" <> name
        end

      # Into place, the database last.
      for {kind, _} <- kinds, File.dir?(stagings[kind]), do: commit(stagings[kind], dirs[kind])
      write_record(record, %{"source" => source, "at" => now(), "copied" => copied ++ database})
      Logger.info("Migrated from #{source}: copied #{length(copied ++ database)} items")
      {:migrated, source}
    rescue
      error ->
        for {_, staging} <- stagings, do: File.rm_rf(staging)
        reason = Exception.message(error)
        Logger.warning("Migrating from #{source} failed, starting fresh: #{reason}")
        {:failed, source, reason}
    end
  end

  # The copies earlier starts left beside `dir`, named as `migrate/4` names them. Any
  # other file or folder there is not the MC's to remove, a link least of all.
  # `dir` is one of the MC's own directories, never a caller's input.
  # sobelow_skip ["Traversal.FileModule"]
  defp remove_unfinished(dir) do
    parent = Path.dirname(dir)

    name =
      Regex.compile!("\\A" <> Regex.escape(Path.basename(dir)) <> "\\.migrating-([1-9]\\d*)\\z")

    for entry <- ls(parent),
        [_, pid] <- [Regex.run(name, entry)],
        copy = Path.join(parent, entry),
        match?({:ok, %{type: :directory}}, File.lstat(copy)),
        owner_gone?(pid),
        {:error, reason, path} <- [File.rm_rf(copy)] do
      # What it says of a folder with something in it that could not be removed.
      why = if reason == :eexist, do: "it could not be emptied", else: :file.format_error(reason)
      Logger.warning("Could not remove the unfinished copy #{copy}: #{path}: #{why}")
    end
  end

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      {:error, _} -> []
    end
  end

  # This MC has copied nothing yet, so a copy under its own pid is an earlier start's (in
  # a container every start may get the same pid). A process that runs under the pid now
  # is the owner only if it is an Erlang VM; one that cannot be read may be.
  defp owner_gone?(pid) do
    pid == System.pid() or Orphans.gone?(String.to_integer(pid)) or
      command(pid) not in [nil, "beam"]
  end

  # "beam" for any build of the VM (`beam.smp`, `beam.debug.smp`), nil when unreadable.
  # `ps` runs with fixed arguments and a pid of digits, never through a shell.
  # sobelow_skip ["CI.System"]
  defp command(pid) do
    with ps when ps != nil <- HalC2.Executable.find("ps"),
         {out, 0} <- System.cmd(ps, ["-o", "comm=", "-p", pid], stderr_to_stdout: true),
         [name | _] <- out |> String.trim() |> Path.basename() |> String.split(".", parts: 2) do
      if name != "", do: name
    else
      _ -> nil
    end
  end

  # A file or directory, not a link: nothing copied may point back into the old home.
  defp regular?(path),
    do: match?({:ok, %{type: type}} when type in [:regular, :directory], File.lstat(path))

  defp copy_tree(from, to, copy) do
    %File.Stat{type: type, mode: mode} = File.lstat!(from)

    case type do
      :directory ->
        File.mkdir!(to)

        for name <- File.ls!(from),
            child = Path.join(from, name),
            regular?(child),
            do: copy_tree(child, Path.join(to, name), copy)

        # Secrets stay private whatever the old home allowed.
        File.chmod!(to, if(Path.basename(to) == "secrets", do: 0o700, else: mode_of(mode)))

      :regular ->
        :ok = copy.(from, to)
        File.chmod!(to, mode_of(mode))
    end
  end

  defp mode_of(mode), do: Bitwise.band(mode, 0o7777)

  defp copy_file(from, to) do
    File.copy!(from, to)
    :ok
  end

  @doc """
  Writes a consistent copy of the database `from`, which another process may have open
  for writing, to `to`: a file that is not there, or an empty one. With no write-ahead
  log the source is opened immutable, which reads it without creating any file beside
  it; with one, a read-only connection reads through the log. The copy is written so the
  MC can give space back to the disk while it runs, which one made with the source's own
  setting may never do (`HalC2.Store.reclaim/2`). Raises when it could not be written.
  """
  @spec snapshot(Path.t(), Path.t()) :: :ok
  def snapshot(from, to) do
    path = URI.encode(from, &(URI.char_unreserved?(&1) or &1 == ?/))

    uri =
      if File.exists?(from <> "-wal"),
        do: "file:#{path}?mode=ro",
        else: "file:#{path}?immutable=1"

    {:ok, db} = Sqlite3.open(uri, mode: :readonly)

    try do
      with :ok <- Sqlite3.execute(db, "PRAGMA busy_timeout = 10000"),
           # Refused on a read-only source that has a mode already, though the copy gets it.
           _ = Sqlite3.execute(db, "PRAGMA auto_vacuum = INCREMENTAL"),
           :ok <- Sqlite3.execute(db, "VACUUM INTO '#{String.replace(to, "'", "''")}'") do
        :ok
      else
        {:error, reason} -> raise "could not copy the database #{from}: #{reason}"
      end
    after
      Sqlite3.close(db)
    end
  end

  # Moves each staged entry into `dir` unless it is there already, then drops the staging.
  defp commit(staging, dir) do
    Paths.mkdir_private!(dir)
    names = File.ls!(staging)
    {db, rest} = Enum.split_with(names, &(&1 == "hal-c2.sqlite"))

    for name <- rest ++ db,
        target = Path.join(dir, name),
        not File.exists?(target),
        do: File.rename!(Path.join(staging, name), target)

    File.rm_rf!(staging)
  end

  defp write_record(path, record) do
    Paths.mkdir_private!(Path.dirname(path))
    File.write!(path, JSON.encode!(record))
  end

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
