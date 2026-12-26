defmodule HalC2.StoreGuard do
  @moduledoc """
  What a command run from a terminal goes through before it opens a home's store, so it
  leaves alone the store of a running MC, which may be of another release (upstream
  #26763).

  - `rows/3`, for a command that adds or removes only what an MC reads afresh each
    time (pairing links and sessions, `HalC2.Auth`): it runs beside an MC while the store
    has every table, index and column this release makes, and holds the home otherwise.
  - `reading/2`, for one that reads threads: the same, on a store it cannot write.
  - `writing/2`, for one that writes threads, always holds the home: an MC keeps its
    streams in memory and would neither see the new events nor number its own after them.

  Holding the home is the lock an MC takes for its life (`HalC2.HomeLock`), so an MC
  starting meanwhile is kept out too. A command refused it answers `{:refused, message}`
  and has changed nothing.

  Running without the lock needs no second look: a format only gains, so a store that
  lacked nothing when it was checked lacks nothing after another MC opened it.
  """

  alias Exqlite.Sqlite3
  alias HalC2.{HomeLock, Store}

  @type refused :: {:refused, String.t()}

  @doc """
  Runs `fun`, which writes rows of the tables `make` creates in the store at `path`.
  `make` is given a database and brings it to this release's format.
  """
  @spec rows(Path.t(), (reference -> any), (-> result)) :: result | refused when result: any
  def rows(path, make, fun) do
    if pending?(path, make), do: alone(path, &not_ours/2, fun), else: fun.()
  end

  @doc """
  Runs `fun` with a store at `path` answering as `HalC2.Store`, for reading. One already
  running in this VM is used as it is.
  """
  @spec reading(Path.t(), (-> result)) :: result | refused when result: any
  def reading(path, fun) do
    with :start <- running(path, fun) do
      if pending?(path, &Store.ensure_schema/1),
        do: alone(path, &not_ours/2, fn -> started([path: path], fun) end),
        else: started([path: path, read_only: true], fun)
    end
  end

  @doc "`reading/2` for a `fun` that writes threads."
  @spec writing(Path.t(), (-> result)) :: result | refused when result: any
  def writing(path, fun) do
    with :start <- running(path, fun),
         do: alone(path, &stop_it/2, fn -> started([path: path], fun) end)
  end

  @doc """
  Whether the store at `path` lacks a table, index, trigger or column that `make` creates.
  A file that is not there lacks them all. Only reads it.
  """
  # The store's path is the home's, from this MC's configuration or the operator's command.
  # sobelow_skip ["Traversal.FileModule"]
  @spec pending?(Path.t(), (reference -> any)) :: boolean
  def pending?(path, make) do
    not File.exists?(path) or
      not MapSet.subset?(
        with_db(":memory:", [], fn db ->
          make.(db)
          format(db)
        end),
        with_db(path, [mode: :readonly], &format/1)
      )
  end

  defp format(db) do
    # An MC in the middle of a write is waited for.
    :ok = Sqlite3.execute(db, "PRAGMA busy_timeout = 5000")

    {:ok, stmt} =
      Sqlite3.prepare(db, """
      SELECT made.type, made.name, field.name FROM sqlite_schema made
      LEFT JOIN pragma_table_info(made.name) field ON made.type = 'table'
      WHERE made.name NOT LIKE 'sqlite_%'
      """)

    {:ok, rows} = Sqlite3.fetch_all(db, stmt)
    :ok = Sqlite3.release(db, stmt)
    MapSet.new(rows)
  end

  defp with_db(path, opts, fun) do
    case Sqlite3.open(path, opts) do
      {:ok, db} ->
        try do
          fun.(db)
        after
          Sqlite3.close(db)
        end

      {:error, reason} ->
        raise "#{path} could not be opened (#{reason})"
    end
  end

  # An MC's own store in this VM, or one an earlier task (`mix do`) opened.
  defp running(path, fun) do
    cond do
      Process.whereis(Store) == nil ->
        :start

      Path.expand(Store.path()) == Path.expand(path) ->
        fun.()

      true ->
        {:refused,
         "The store open in this VM is #{Store.path()}, not #{path}. " <>
           "Run each home's command on its own."}
    end
  end

  defp started(opts, fun) do
    {:ok, _} = Application.ensure_all_started(:exqlite)
    {:ok, store} = Store.start_link(opts)

    try do
      fun.()
    after
      GenServer.stop(store, :normal, :infinity)
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp alone(path, advice, fun) do
    dir = Path.dirname(path)

    # A home's data is its owner's alone (`HalC2.Paths.ensure!/0`).
    unless File.dir?(dir) do
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
    end

    lock = HomeLock.path(dir)

    # Tagged, as `fun` may answer an error of its own.
    case HomeLock.with_lock(lock, fn -> {:ran, fun.()} end) do
      {:ran, result} -> result
      {:error, :held} -> {:refused, advice.(in_use(dir, HomeLock.holder(lock)), path)}
    end
  end

  defp in_use(dir, holder) do
    process = if holder, do: " (process #{holder})", else: ""
    "The HAL-C2 home #{dir} is in use by a running MC or by the doctor#{process}"
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp not_ours(in_use, path) do
    if File.exists?(path) do
      in_use <>
        ", and its store is in the format of another HAL-C2 version, which this command would " <>
        "change. Nothing was changed. Run the command of the version that MC runs, " <>
        "or stop the MC first and run this one again."
    else
      in_use <>
        " that has not made its store yet. Nothing was changed. " <>
        "Run this command again once it has started."
    end
  end

  defp stop_it(in_use, _path) do
    in_use <>
      ", and this command writes threads to its store. Nothing was changed. " <>
      "Stop the MC first and run this command again."
  end
end
