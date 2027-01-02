defmodule HalC2.Store do
  @moduledoc """
  The MC's durable event log, in one SQLite file.

  A *stream* is a project or a thread, addressed by its string id and stored under a
  small integer key. Every event is a `HalC2.Patch` to one entity of one stream, and its
  `seq` is the mc-wide offset clients resume from. Snapshots are a cache of folded
  stream state and can always be rebuilt from events.

  All writes go through this process. Reads open their own read-only connection, so
  a slow reader never blocks appends.

  Patches larger than `@compress_over` bytes (mostly command output) are stored
  zstd-compressed behind a zero byte, which a JSON document can never start with.

  The writer never checkpoints the WAL itself: a checkpoint syncs the database file,
  which can take seconds on a busy disk, and every write queued behind it would wait
  for it. A linked process checkpoints from its own connection instead, which SQLite
  runs alongside writes.

  A write has no timeout: a slow store slows its writers down, and a running turn with
  them, rather than exiting them mid-turn (hal-c2/hal-c2#644). A write that has waited
  `:store_slow_write_ms` (10 s) logs one warning and goes on waiting. A store that
  dies still ends the call, as any `GenServer.call/3` does.

  A store made by this MC gives the pages it frees back to the disk a little at a time
  (`reclaim/2`, `PRAGMA auto_vacuum = INCREMENTAL`); one made before cannot until
  the doctor rewrites it (`HalC2.Doctor`). Events the log no longer needs are
  removed by `HalC2.Store.Compaction`, through `compact/2`.

  The meta table records the schema version the file was written with. An MC
  refuses to open a store from a newer schema rather than misread it. It also holds
  the store's `id/1`, which names this log: offsets are only comparable within it.
  """

  use GenServer

  require Logger

  alias Exqlite.Sqlite3
  alias HalC2.Patch

  @schema_version 1
  @compress_over 1024
  # How long a stop waits for the store to finish the calls it holds.
  @shutdown 60_000
  # How long a write waits before it says the store is slow (it keeps waiting).
  @slow_write 10_000
  # How long a write waits for the store to restart, and how often it looks.
  @restart_wait 5_000
  @restart_poll 5
  @checkpoint_every :timer.seconds(10)
  # The largest SQLite integer: a read with no `:through`.
  @no_seq_limit 9_223_372_036_854_775_807

  @schema [
    "CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
    """
    CREATE TABLE IF NOT EXISTS streams (
      key INTEGER PRIMARY KEY,
      kind TEXT NOT NULL,
      id TEXT NOT NULL UNIQUE
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS events (
      seq INTEGER PRIMARY KEY,
      stream INTEGER NOT NULL REFERENCES streams(key),
      kind TEXT NOT NULL,
      entity TEXT NOT NULL,
      patch TEXT NOT NULL,
      at INTEGER NOT NULL
    )
    """,
    "CREATE INDEX IF NOT EXISTS events_stream_seq ON events(stream, seq)",
    "CREATE INDEX IF NOT EXISTS events_shell ON events(stream, seq) WHERE kind IN ('thread', 'project')",
    """
    CREATE TABLE IF NOT EXISTS shell (
      stream INTEGER PRIMARY KEY REFERENCES streams(key),
      seq INTEGER NOT NULL,
      kind TEXT NOT NULL,
      row TEXT NOT NULL
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS snapshots (
      stream INTEGER PRIMARY KEY REFERENCES streams(key),
      seq INTEGER NOT NULL,
      state BLOB NOT NULL
    )
    """,
    # A stream's state as of `seq`, less what `cold` holds. `snapshots` holds the
    # whole-stream state an older MC wrote, read only to migrate it.
    """
    CREATE TABLE IF NOT EXISTS hot_snapshots (
      stream INTEGER PRIMARY KEY REFERENCES streams(key),
      seq INTEGER NOT NULL,
      state BLOB NOT NULL
    )
    """,
    # The turn items, messages and nodes of a stream's older runs, which its hot
    # snapshot leaves out (`HalC2.StreamState`): one row per entity as of the hot
    # snapshot, written in the same transaction.
    """
    CREATE TABLE IF NOT EXISTS cold (
      stream INTEGER NOT NULL REFERENCES streams(key),
      kind TEXT NOT NULL,
      id TEXT NOT NULL,
      run TEXT,
      created INTEGER NOT NULL,
      changed INTEGER NOT NULL,
      entity BLOB NOT NULL,
      PRIMARY KEY (stream, kind, id)
    )
    """,
    "CREATE INDEX IF NOT EXISTS cold_created ON cold(stream, created)",
    "CREATE INDEX IF NOT EXISTS cold_changed ON cold(stream, changed)",
    "CREATE INDEX IF NOT EXISTS cold_run ON cold(stream, run)",
    # Finished user and assistant messages, for thread search and counting turns.
    # Derived from events. `typed` is NULL on a row an older MC wrote (`Search.backfill/0`).
    """
    CREATE TABLE IF NOT EXISTS messages (
      stream INTEGER NOT NULL REFERENCES streams(key),
      id TEXT NOT NULL,
      role TEXT NOT NULL,
      text TEXT NOT NULL,
      created_at TEXT,
      typed INTEGER,
      folded TEXT,
      PRIMARY KEY (stream, id)
    )
    """
  ]

  @type stream_kind :: :project | :thread | :space | :flow
  @typedoc "A patch to one entity, optionally with its own time (unix ms)."
  @type change ::
          {kind :: String.t(), entity :: String.t(), HalC2.Patch.t()}
          | {kind :: String.t(), entity :: String.t(), HalC2.Patch.t(), at :: integer}
  @typedoc """
  A stored change. `damaged: true` marks one whose row no reader can use: its patch is
  the void one, whatever the row holds (`reduce_stream/6`, `readable/4`).
  """
  @type event :: %{
          required(:seq) => pos_integer,
          required(:kind) => String.t(),
          required(:entity) => String.t(),
          required(:patch) => HalC2.Patch.t(),
          required(:at) => integer,
          optional(:damaged) => true
        }

  # The shutdown is a minute, not the 5s default: a stop waits for the call in hand
  # (`init/1` traps exits), which on a busy disk can take seconds, and a shorter cap
  # would have the supervisor kill the store mid-transaction instead. The budget
  # covers more than one call: the calls already queued ahead of the supervisor's
  # exit signal are answered first, so a deep backlog can still spend it and be
  # killed mid-queue; those callers exit `:killed` and are not retried.
  def child_spec(opts),
    do: %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      shutdown: @shutdown
    }

  @doc """
  Starts the store of the file at `path:`, registered as `name:` (this module otherwise).
  With `read_only: true` the file is never written: reads find it by the store's name as
  they do any other, and every write answers `{:error, :read_only}`. That is for a tool
  beside a running MC (`HalC2.StoreGuard.reading/2`), and the file must be in this
  release's format already.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts) do
    path = Keyword.fetch!(opts, :path)

    GenServer.start_link(__MODULE__, if(opts[:read_only], do: {:read_only, path}, else: path),
      name: Keyword.get(opts, :name, __MODULE__)
    )
  end

  @doc """
  Appends changes to a stream in one transaction, creating the stream on first use.
  Each entry is `{stream_kind, stream_id, changes}`; a stream keeps the kind it was
  created with. Returns the last `seq` written, or the end of the log when the call
  writes no changes.

  `at` stamps the changes that carry no time of their own. It is only accepted with an
  explicit store, so `append(batches, at)` is a `FunctionClauseError` rather than a
  call that takes `batches` for the store.
  """
  @spec append(GenServer.server(), [{stream_kind, String.t(), [change]}], integer) ::
          {:ok, non_neg_integer} | {:error, term}
  def append(batches) when is_list(batches), do: append(__MODULE__, batches)

  def append(store, batches) when is_list(batches),
    do: append(store, batches, System.os_time(:millisecond))

  def append(store, batches, at) when is_list(batches) and is_integer(at),
    do: write(store, {:append, batches, at})

  @doc """
  `append/3` that also records a command's receipt (`{key, value}` in `meta`) in the
  same transaction, so the change and the receipt for it land together or not at all.
  A receipt already there for `key` refuses the whole append with
  `{:error, {:receipt_taken, value}}`: the command was answered already.
  """
  @spec append(GenServer.server(), [{stream_kind, String.t(), [change]}], integer, {
          String.t(),
          String.t()
        }) :: {:ok, non_neg_integer} | {:error, term}
  def append(store, batches, at, {key, value} = receipt)
      when is_list(batches) and is_integer(at) and is_binary(key) and is_binary(value),
      do: write(store, {:append, batches, at, receipt})

  @typedoc "A cold entity: `{kind, id, run id, created seq, changed seq, entity}`."
  @type cold_row ::
          {String.t(), String.t(), String.t() | nil, non_neg_integer, non_neg_integer, map}

  @doc """
  Caches a stream's folded state as of `seq`. The stream must already have events:
  nothing here knows its kind, so it cannot create one.
  """
  @spec put_snapshot(GenServer.server(), String.t(), non_neg_integer, term) ::
          :ok | {:error, :unknown_stream | String.t()}
  def put_snapshot(store \\ __MODULE__, stream_id, seq, state),
    do: put_snapshot(store, stream_id, seq, state, [])

  @doc """
  Caches a stream's hot state as of `seq` and brings its cold rows to the same seq,
  in one transaction: with `reset: true` every cold row of the stream goes first,
  then the `delete:` keys' rows, then the `put:` rows are written. The whole-stream
  snapshot an older MC wrote goes too: it is stale from here on.

  Everything is encoded by the caller, so a large write costs the writer only SQL.
  """
  @spec put_snapshot(GenServer.server(), String.t(), non_neg_integer, term, keyword) ::
          :ok | {:error, :unknown_stream | String.t()}
  def put_snapshot(store, stream_id, seq, state, cold) do
    rows =
      for {kind, id, run, created, changed, entity} <- Keyword.get(cold, :put, []),
          do: [kind, id, run, created, changed, {:blob, encode_term(entity)}]

    write(
      store,
      {:put_snapshot, stream_id, seq, {:blob, encode_term(state)},
       %{
         reset: Keyword.get(cold, :reset, false),
         delete: for({kind, id} <- Keyword.get(cold, :delete, []), do: [kind, id]),
         put: rows
       }}
    )
  end

  @doc """
  Writes cold rows for a stream without a snapshot, the way a migration from an
  older MC's snapshot writes them a batch at a time (`HalC2.StreamState.Legacy`):
  with `reset?` every cold row of the stream goes first. They mean nothing until a
  hot snapshot is written with them in mind.
  """
  @spec put_cold(GenServer.server(), String.t(), [cold_row], boolean) ::
          :ok | {:error, :unknown_stream | String.t()}
  def put_cold(store \\ __MODULE__, stream_id, rows, reset?) do
    rows =
      for {kind, id, run, created, changed, entity} <- rows,
          do: [kind, id, run, created, changed, {:blob, encode_term(entity)}]

    write(store, {:put_cold, stream_id, rows, reset?})
  end

  defp encode_term(term), do: :erlang.term_to_binary(term, [:compressed])

  @put_cold "INSERT INTO cold (stream, kind, id, run, created, changed, entity) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7) ON CONFLICT(stream, kind, id) DO UPDATE SET run = excluded.run, created = excluded.created, changed = excluded.changed, entity = excluded.entity"

  @doc """
  Stores a stream's sidebar row (see `HalC2.Projection.row/3`) as of `seq`. The stream
  must already exist, like a snapshot's.
  """
  @spec put_shell(GenServer.server(), String.t(), non_neg_integer, {String.t(), map}) ::
          :ok | {:error, :unknown_stream | String.t()}
  def put_shell(store \\ __MODULE__, stream_id, seq, {kind, row}),
    do: write(store, {:put_shell, stream_id, seq, kind, row})

  # The exits of a write the store never took: no store, or a stop.
  defguardp restartable(reason)
            when reason in [:noproc, :shutdown] or
                   (is_tuple(reason) and tuple_size(reason) == 2 and elem(reason, 0) == :shutdown)

  # A write waits out a restart of a named store: a call that found no store, or that
  # was still queued when the store was stopped (`:shutdown` or `{:shutdown, _}`;
  # `init/1` traps exits), wrote nothing, so it is made again once the store is back.
  # Nothing says when that is, so it looks every few milliseconds. A call the store
  # took and then crashed on may have landed, and fails as it did. (A checkpoint the
  # checkpointer answers may run twice, which does no harm.) A stop for the
  # checkpointer's crash is deliberately not waited out either, though it too
  # lands between calls so its queued writes wrote nothing: they exit with the
  # crash reason, which a caller cannot tell from a crash inside the call it
  # took, so retrying it could replay a write that landed.
  defp write(store, request, deadline \\ nil) do
    call(store, request)
  catch
    :exit, {reason, _} = exit when is_atom(store) and restartable(reason) ->
      deadline = deadline || System.monotonic_time(:millisecond) + @restart_wait

      if System.monotonic_time(:millisecond) < deadline do
        Process.sleep(@restart_poll)
        write(store, request, deadline)
      else
        exit(exit)
      end
  end

  # `GenServer.call(store, request, :infinity)` that logs once when the store is slow.
  # It exits as that call would, so the restart wait above still sees `:noproc` and
  # `:shutdown`.
  defp call(store, request) do
    req = :gen_server.send_request(store, request)

    response =
      with :timeout <- :gen_server.wait_response(req, slow_write()) do
        Logger.warning(
          "a store #{kind(request)} has waited #{slow_write()} ms, which is slow; " <>
            "it keeps waiting"
        )

        :gen_server.receive_response(req, :infinity)
      end

    case response do
      {:reply, reply} -> reply
      {:error, {reason, _}} -> exit({reason, {GenServer, :call, [store, request, :infinity]}})
    end
  end

  defp kind(request) when is_tuple(request), do: elem(request, 0)
  defp kind(request), do: request

  defp slow_write, do: Application.get_env(:hal_c2, :store_slow_write_ms, @slow_write)

  @doc """
  The milliseconds the store registered as `name` has spent on calls and casts since it
  first started, the one in hand included; 0 for a store that never ran. Two readings
  give the store's share of the time between them, which a caller waiting on a process
  that may itself wait on the store does not count against its own budget
  (`HalC2.RuntimeStop`).
  """
  @spec busy_ms(atom) :: non_neg_integer
  def busy_ms(name \\ __MODULE__) do
    case :persistent_term.get({__MODULE__, :busy, name}, nil) do
      nil -> 0
      busy -> busy |> high_water(busy_reading(fn -> :atomics.get(busy, 1) end, &clock/0))
    end
  end

  # The highest reading yet, kept beside the clock: the store takes a call's end from
  # the clock and only then adds it, so a reading in between counts the call to its
  # own time, a few ms past the end added next, and the reading after would count
  # less. Readings stay monotonic, a few ms ahead of the store's true total at most
  # (as long as the store paused between the two), which only extends a stop's wait
  # on the store by that much (`HalC2.RuntimeStop`), within its try's limit.
  defp high_water(busy, reading) do
    case :atomics.get(busy, 2) do
      high when high >= reading ->
        high

      high ->
        case :atomics.compare_exchange(busy, 2, high, reading) do
          :ok -> reading
          _ -> high_water(busy, reading)
        end
    end
  end

  @doc false
  # The busy time from the clock's value (`get`) and the time (`now`). The clock is one
  # number, so a reader never sees half of a call's bookkeeping: the total between
  # calls, and `total - since` (below 0, as `since` exceeds every total before it) while
  # a call is in hand. A value the same on both sides of `now` was in place at `now`, so
  # a call in hand then was still running and is counted up to `now`, not past its end
  # (a call ending between one read and `now`) nor short of `total` (one starting
  # between `now` and the read). A call ending and the next starting within the same
  # millisecond leave the same value, and `value + now` is right for that too.
  @spec busy_reading((-> integer), (-> integer)) :: non_neg_integer
  def busy_reading(get, now) do
    value = get.()
    at = now.()

    case get.() do
      ^value when value < 0 -> value + at
      ^value -> value
      _ -> busy_reading(get, now)
    end
  end

  # The registered store's busy clock, made once and kept across restarts so readings
  # stay monotonic; a restart counts the call it died in up to the restart.
  defp busy_clock do
    case Process.info(self(), :registered_name) do
      {:registered_name, name} ->
        key = {__MODULE__, :busy, name}

        busy =
          with nil <- :persistent_term.get(key, nil) do
            # The clock, and the highest reading of it (`high_water/2`).
            busy = :atomics.new(2, signed: true)
            HalC2.PersistentTerm.put(key, busy)
            busy
          end

        if :atomics.get(busy, 1) < 0, do: :atomics.add(busy, 1, clock())
        busy

      _ ->
        nil
    end
  end

  defp busy(work) do
    case Process.get(:busy_clock) do
      nil ->
        work.()

      busy ->
        :atomics.sub(busy, 1, clock())

        try do
          work.()
        after
          :atomics.add(busy, 1, clock())
        end
    end
  end

  # Milliseconds since the VM started, from 1, so a call's start exceeds every busy total before it.
  defp clock,
    do:
      System.monotonic_time(:millisecond) -
        System.convert_time_unit(:erlang.system_info(:start_time), :native, :millisecond) + 1

  @doc "Every stored sidebar row as `{stream_id, kind, row}`."
  @spec list_shell(String.t()) :: [{String.t(), String.t(), map}]
  def list_shell(path) do
    with_query(
      path,
      "SELECT s.id, h.kind, h.row FROM shell h JOIN streams s ON s.key = h.stream",
      fn db, stmt ->
        step_reduce(db, stmt, [], fn [id, kind, row], acc ->
          [{id, kind, JSON.decode!(row)} | acc]
        end)
      end
    )
  end

  @doc """
  The provider instances threads here ran on, deleted threads' too, by the stored
  sidebar rows; and whether every thread has a row to say so (a store from before rows
  were kept gets them while the MC runs, `HalC2.Shell`).
  """
  @spec used_providers(String.t()) :: {[String.t()], boolean}
  def used_providers(path) do
    used = """
    SELECT DISTINCT used.value FROM shell h, json_each(h.row, '$.providerInstanceHistory') used
    WHERE h.kind = 'thread' AND used.type = 'text'
    """

    missing = """
    SELECT 1 FROM streams s LEFT JOIN shell h ON h.stream = s.key
    WHERE s.kind = 'thread' AND h.stream IS NULL LIMIT 1
    """

    # Asked first: a row stored between the two reads is then in the second.
    complete? =
      with_query(path, missing, fn db, stmt ->
        step_reduce(db, stmt, true, fn _, _ -> false end)
      end)

    {with_query(path, used, fn db, stmt ->
       step_reduce(db, stmt, [], fn [id], ids -> [id | ids] end)
     end), complete?}
  end

  @doc """
  Every sidebar row as stored, `{id, kind, seq, json}` with the row's JSON undecoded,
  for checking the rows against the log (`HalC2.Projection.Check`).
  """
  @spec shell_entries(String.t()) :: [{String.t(), String.t(), non_neg_integer, String.t()}]
  def shell_entries(path) do
    sql = "SELECT s.id, h.kind, h.seq, h.row FROM shell h JOIN streams s ON s.key = h.stream"

    with_query(path, sql, fn db, stmt ->
      step_reduce(db, stmt, [], fn [id, kind, seq, row], acc -> [{id, kind, seq, row} | acc] end)
    end)
  end

  @doc """
  The projects and threads whose stored sidebar row is not the one of their last event,
  as `{behind, missing}`: those with a row made before it, and those with none. Read from
  the indexes alone. A stream that stopped by itself wrote its row, so after a clean stop
  there are none; an MC killed outright leaves those it had just committed to.
  """
  @spec stale_shell(String.t()) :: {[String.t()], [String.t()]}
  def stale_shell(path) do
    sql = """
    SELECT s.id, h.seq FROM streams s LEFT JOIN shell h ON h.stream = s.key
    WHERE s.kind IN ('project', 'thread')
      AND COALESCE(h.seq, 0) < (SELECT MAX(e.seq) FROM events e WHERE e.stream = s.key)
    """

    with_query(path, sql, fn db, stmt ->
      step_reduce(db, stmt, {[], []}, fn
        [id, nil], {behind, missing} -> {behind, [id | missing]}
        [id, _seq], {behind, missing} -> {[id | behind], missing}
      end)
    end)
  end

  @doc """
  Forgets what was derived from a stream's log: its snapshot, cold rows, sidebar row
  and indexed messages, so its next load derives them again. Only for a stream no
  process has loaded (`HalC2.Projection.Check.rebuild/2`).
  """
  @spec drop_projections(GenServer.server(), String.t()) ::
          :ok | {:error, :unknown_stream | String.t()}
  def drop_projections(store \\ __MODULE__, stream_id),
    do: write(store, {:drop_projections, stream_id})

  @doc """
  Records finished messages of a stream, as `{id, role, text, created_at, typed?}`, and
  forgets those given as `{id, :deleted}`. A recorded message is found by search until
  `{id, :hidden, true}` says the transcript no longer shows it. Asynchronous, and ignored
  for a stream that has no events. A call to the store from the same process afterwards
  (`:sys.get_state/1`, say) returns once they are indexed.

  `range` is what of the log the messages are, and lands with them or not at all:
  `{from, to}` for the changes after seq `from` up to `to`, `{nil, to}` for all of the
  stream up to `to`, which replaces every message it had. The index is then known to have
  the stream up to `to`, unless changes before `from` never reached it (`unread_threads/1`).
  """
  @spec index_messages(GenServer.server(), String.t(), [tuple], nil | {nil | seq, seq}) :: :ok
        when seq: non_neg_integer
  def index_messages(store \\ __MODULE__, stream_id, messages, range \\ nil),
    do: GenServer.cast(store, {:index_messages, stream_id, messages, range})

  @doc """
  The threads whose messages, turn items or runs changed after what the index has of them, as
  `{id, seq}`: `seq` is how far it has them, `nil` if this version never read the thread or an
  older MC has written its messages since.
  """
  @spec unread_threads(String.t()) :: [{String.t(), non_neg_integer | nil}]
  def unread_threads(path) do
    sql = """
    SELECT s.id, s.searched FROM streams s
    WHERE s.kind = 'thread' AND (s.searched IS NULL OR EXISTS (
      SELECT 1 FROM events e WHERE e.stream = s.key AND e.seq > s.searched
      AND e.kind IN ('message', 'turn-item', 'run')))
    """

    with_query(path, sql, fn db, stmt ->
      step_reduce(db, stmt, [], fn row, acc -> [List.to_tuple(row) | acc] end)
    end)
  end

  @doc """
  Indexed messages, but for hidden ones, whose folded text (`HalC2.TextFold`) contains
  every `LIKE` pattern in `patterns` (one per folded query word, escaped with `!`), newest
  first, as `{stream_id, message_id, role, text, created_at}`. `patterns` is never empty.
  """
  def search_messages(path, patterns, limit) do
    patterns = List.wrap(patterns)

    where =
      patterns
      |> Enum.with_index(1)
      |> Enum.map_join(" AND ", fn {_, i} -> "m.folded LIKE ?#{i} ESCAPE '!'" end)

    n = length(patterns) + 1

    sql = """
    SELECT s.id, m.id, m.role, m.text, m.created_at FROM messages m
    JOIN streams s ON s.key = m.stream
    WHERE #{where} AND m.hidden IS NOT 1 ORDER BY m.created_at DESC LIMIT ?#{n}
    """

    with_query(path, sql, patterns ++ [limit], fn db, stmt ->
      db
      |> step_reduce(stmt, [], fn row, acc -> [List.to_tuple(row) | acc] end)
      |> Enum.reverse()
    end)
  end

  @doc "The messages typed since `since` (an ISO date), as `{stream_id, day, count}`."
  def typed_messages_since(path, since) do
    sql = """
    SELECT s.id, substr(m.created_at, 1, 10), COUNT(*)
    FROM messages m JOIN streams s ON s.key = m.stream
    WHERE m.typed = 1 AND m.created_at >= ?1
    GROUP BY m.stream, 2
    """

    with_query(path, sql, [since], fn db, stmt ->
      step_reduce(db, stmt, [], fn [id, day, count], acc -> [{id, day, count} | acc] end)
    end)
  end

  @doc "A value from the store's `meta` table."
  def meta(path, key) do
    with_query(path, "SELECT value FROM meta WHERE key = ?1", [key], fn db, stmt ->
      case Sqlite3.step(db, stmt) do
        {:row, [value]} -> value
        :done -> nil
      end
    end)
  end

  @doc "The `meta` entries whose key starts with `prefix`, as `%{key => value}`, in one read."
  def metas(path, prefix) do
    sql = "SELECT key, value FROM meta WHERE key >= ?1 AND key < ?2"

    # The keys from `prefix` up to `prefix` and a 0xFF byte, which no UTF-8 holds, so
    # exactly the keys that start with it: a seek on the key's index, not a scan.
    with_query(path, sql, [prefix, prefix <> <<0xFF>>], fn db, stmt ->
      step_reduce(db, stmt, %{}, fn [key, value], acc -> Map.put(acc, key, value) end)
    end)
  end

  @doc "Puts one `meta` entry, or answers why the disk took no write of it."
  @spec put_meta(GenServer.server(), String.t(), String.t()) :: :ok | {:error, String.t()}
  def put_meta(store \\ __MODULE__, key, value),
    do: write(store, {:put_meta, key, value})

  @doc "Deletes one `meta` entry, or answers why the disk took no write, and it stays."
  @spec delete_meta(GenServer.server(), String.t()) :: :ok | {:error, String.t()}
  def delete_meta(store \\ __MODULE__, key), do: write(store, {:delete_meta, key})

  @doc """
  Puts and deletes `meta` entries in one transaction: `{key, value}` puts, `{key, nil}`
  deletes. Every change lands, or `{:error, reason}` and none does.
  """
  def change_metas(store \\ __MODULE__, changes) when is_list(changes),
    do: write(store, {:change_metas, changes})

  @doc """
  Records a command's outcome under `key`, unless another outcome is there already:
  it replaces only `provisional`, the receipt its own commit carried (`append/4`).
  Answers `{:error, reason}` when the disk took no write.
  """
  def put_receipt(store \\ __MODULE__, key, value, provisional),
    do: write(store, {:put_receipt, key, value, provisional})

  @doc """
  Copies the WAL back into the database now rather than at the next periodic
  checkpoint. Returns the frames the WAL held and how many of them were copied, or
  `{:error, :busy}` when another checkpoint held the lock and nothing ran.
  """
  @spec checkpoint(GenServer.server()) ::
          {:ok, %{log: integer, checkpointed: integer}} | {:error, term}
  def checkpoint(store \\ __MODULE__), do: write(store, :checkpoint)

  @doc """
  Applies a batch of a compaction (`HalC2.Store.Compaction`) in one transaction:
  `{:rewrite, seq, kind, entity, patch}` replaces an event's patch, and only that
  entity's, and `{:delete, seq}` removes an event. Returns how many events it removed.
  """
  @spec compact(GenServer.server(), [
          {:rewrite, pos_integer, String.t(), String.t(), HalC2.Patch.t()}
          | {:delete, pos_integer}
        ]) :: {:ok, non_neg_integer} | {:error, term}
  def compact(store \\ __MODULE__, ops), do: write(store, {:compact, ops})

  @doc """
  Gives up to `pages` free pages back to the disk, for a store that frees them while
  running. Returns how many bytes it still holds free, or why the disk took no write.
  """
  @spec reclaim(GenServer.server(), pos_integer) ::
          {:ok, non_neg_integer} | {:error, String.t()}
  def reclaim(store \\ __MODULE__, pages), do: write(store, {:reclaim, pages})

  @doc """
  How big the store is and how much of it is free, in bytes, and whether it gives free
  pages back while running (`:incremental`) or only to a `VACUUM` (`:none`).
  """
  @spec space(String.t() | reference) :: %{
          size: non_neg_integer,
          free: non_neg_integer,
          vacuum: :none | :full | :incremental
        }
  def space(path) do
    with_reader(path, fn db -> space_of(db) end)
  end

  @doc false
  def space_of(db) do
    [page_size, pages, free, mode] =
      for pragma <- ~w(page_size page_count freelist_count auto_vacuum),
          do: db |> run_sql("PRAGMA " <> pragma) |> hd() |> hd()

    %{
      size: page_size * pages,
      free: page_size * free,
      vacuum: Enum.at([:none, :full, :incremental], mode)
    }
  end

  @doc "The MC's database in its data directory, which the application and mix tasks open."
  def home_path, do: Path.join(HalC2.Paths.data_dir(), "hal-c2.sqlite")

  @doc "The store schema version this MC writes; stores with a newer one are refused."
  def schema_version, do: @schema_version

  # What SQLite says of a file that is not a database (SQLITE_NOTADB) or one whose pages
  # are damaged (SQLITE_CORRUPT).
  @damaged ["file is not a database", "database disk image is malformed"]

  @doc """
  Reads the store at `path` once, read-only, before the MC starts on it: `{:error,
  message}` when the file is damaged or not an SQLite database, the message naming
  it and how to recover, and `:ok` otherwise. Any other failure (no file yet, one it
  cannot open) is left to the store's own start. The file is never written.
  """
  @spec check_file(String.t()) :: :ok | {:error, String.t()}
  def check_file(path) do
    result =
      with {:ok, db} <- Sqlite3.open(path, mode: :readonly) do
        read = Sqlite3.execute(db, "SELECT count(*) FROM sqlite_schema")
        Sqlite3.close(db)
        read
      end

    case result do
      {:error, reason} when reason in @damaged -> {:error, damaged(Path.expand(path), reason)}
      _ -> :ok
    end
  end

  defp damaged(path, reason) do
    "The MC's state database #{path} is damaged or is not an SQLite database (#{reason}). " <>
      "Quit HAL-C2, then move #{path} and its -wal and -shm files aside, " <>
      "or restore them from a backup, and start HAL-C2 again."
  end

  @doc """
  The file a store on this node writes. Read without a call to the store, so a
  reader opening its own connection never waits behind queued writes.
  """
  @spec path(pid | atom) :: String.t()
  def path(store \\ __MODULE__) do
    with pid when is_pid(pid) <- GenServer.whereis(store),
         key when key != nil <- path_key(pid),
         path when path != nil <- :persistent_term.get(key, nil) do
      path
    else
      _ -> exit({:noproc, {__MODULE__, :path, [store]}})
    end
  end

  @doc """
  The id this store was created with. A client that kept an offset resumes from it
  only against the store the offset came from (`HalC2.Streams.Server.handle/0`).
  """
  @spec id(pid | atom) :: String.t()
  def id(store \\ __MODULE__) do
    with pid when is_pid(pid) <- GenServer.whereis(store),
         {_, _} = key <- path_key(pid) do
      # A store that was running before it kept an id (the MC took this version's
      # code in place) reads it the first time it is asked.
      :persistent_term.get({:id, key}, nil) || call(pid, :id)
    else
      _ -> exit({:noproc, {__MODULE__, :id, [store]}})
    end
  end

  # A named store keeps its path under its name, so a restart replaces the entry
  # instead of leaving one behind for each process it has been.
  defp path_key(pid) do
    case Process.info(pid, :registered_name) do
      {:registered_name, name} when is_atom(name) -> {__MODULE__, name}
      {:registered_name, []} -> {__MODULE__, pid}
      nil -> nil
    end
  end

  @doc """
  Folds a stream's events after `after_seq` in order, reading from a private
  connection.

  Options: `:limit` caps how many events are read; `:kinds` reads only those entity
  kinds (`["thread", "project"]` is indexed for building the shell); `:entities` only
  the entities with those ids; `:through` stops after that `seq`.

  An event whose stored patch is damaged comes with the void patch, `damaged: true`. That
  is told from the row alone; whoever folds the events asks `readable/4` as well.
  """
  @spec reduce_stream(String.t(), String.t(), non_neg_integer, acc, (event, acc -> acc), keyword) ::
          acc
        when acc: term
  def reduce_stream(path, stream_id, after_seq, acc, fun, opts \\ []) do
    kinds = Keyword.get(opts, :kinds)

    kind_filter =
      if kinds,
        do: "AND e.kind IN (#{Enum.map_join(kinds, ", ", &"'#{safe_kind!(&1)}'")})",
        else: ""

    entities = Keyword.get(opts, :entities)

    entity_filter =
      if entities, do: "AND e.entity IN (SELECT value FROM json_each(?5))", else: ""

    sql = """
    SELECT e.seq, e.kind, e.entity, e.patch, e.at FROM events e
    JOIN streams s ON s.key = e.stream
    WHERE s.id = ?1 AND e.seq > ?2 AND e.seq <= ?4 #{kind_filter} #{entity_filter}
    ORDER BY e.seq LIMIT ?3
    """

    args =
      [
        stream_id,
        after_seq,
        Keyword.get(opts, :limit, -1),
        Keyword.get(opts, :through, @no_seq_limit)
      ] ++ if(entities, do: [JSON.encode!(Enum.to_list(entities))], else: [])

    with_query(path, sql, args, fn db, stmt ->
      step_reduce(db, stmt, acc, fn [seq, kind, entity, patch, at], acc ->
        event = %{seq: seq, kind: kind, entity: entity, patch: nil, at: at}
        fun.(read_patch(event, patch, path, stream_id), acc)
      end)
    end)
  end

  @doc """
  `event`, read from the log at `path`, as it folds onto `entity`, what the events before
  it made of its entity: itself, or damaged (the void patch) when it appends to
  something that is not text. Its row can be whole and still not apply, when it or one
  before it was changed on disk, so every fold of stored events asks this before
  `HalC2.Patch.apply/2`, which stays strict. That way each voids the same rows.
  """
  @spec readable(event, HalC2.Patch.entity() | nil, String.t() | reference, String.t()) :: event
  def readable(%{patch: patch} = event, entity, path, stream_id) do
    if Patch.applies?(entity, patch),
      do: event,
      else: damaged(event, path, stream_id, "it appends to what is not text")
  end

  @doc """
  How many events a stream holds and the last of them as `{kind, entity, patch, at}`
  (`nil` when it has none), without reading the rest.
  """
  def stream_tail(path, stream_id) do
    count_sql = """
    SELECT count(*), max(e.seq) FROM events e JOIN streams s ON s.key = e.stream
    WHERE s.id = ?1
    """

    {count, seq} =
      with_query(path, count_sql, [stream_id], fn db, stmt ->
        {:row, [count, seq]} = Sqlite3.step(db, stmt)
        {count, seq}
      end)

    tail_sql = "SELECT kind, entity, patch, at FROM events WHERE seq = ?1"

    tail =
      with_query(path, tail_sql, [seq], fn db, stmt ->
        case Sqlite3.step(db, stmt) do
          {:row, [kind, entity, patch, at]} ->
            event = %{seq: seq, kind: kind, entity: entity, patch: nil, at: at}
            {kind, entity, read_patch(event, patch, path, stream_id).patch, at}

          :done ->
            nil
        end
      end)

    {count, tail}
  end

  @doc "Which of `stream_ids` are streams here, as a `MapSet`, in one read of the stream index."
  def streams_present(path, stream_ids) do
    sql = "SELECT id FROM streams WHERE id IN (SELECT value FROM json_each(?1))"

    with_query(path, sql, [JSON.encode!(stream_ids)], fn db, stmt ->
      step_reduce(db, stmt, MapSet.new(), fn [id], acc -> MapSet.put(acc, id) end)
    end)
  end

  @doc "Latest hot snapshot of a stream (`put_snapshot/5`), if any."
  @spec get_snapshot(String.t(), String.t()) :: {non_neg_integer, term} | nil
  def get_snapshot(path, stream_id) do
    sql =
      "SELECT n.seq, n.state FROM hot_snapshots n JOIN streams s ON s.key = n.stream WHERE s.id = ?1"

    with_query(path, sql, [stream_id], fn db, stmt ->
      case Sqlite3.step(db, stmt) do
        {:row, [seq, state]} -> {seq, :erlang.binary_to_term(state)}
        :done -> nil
      end
    end)
  end

  @doc "The seq a stream's snapshot is of, 0 with none: a load reads the log after it."
  @spec snapshot_seq(String.t() | reference, String.t()) :: non_neg_integer
  def snapshot_seq(path, stream_id) do
    sql = """
    SELECT coalesce(h.seq, n.seq, 0) FROM streams s
    LEFT JOIN hot_snapshots h ON h.stream = s.key
    LEFT JOIN snapshots n ON n.stream = s.key WHERE s.id = ?1
    """

    with_query(path, sql, [stream_id], fn db, stmt ->
      case Sqlite3.step(db, stmt) do
        {:row, [seq]} -> seq
        :done -> 0
      end
    end)
  end

  @doc """
  The whole-stream snapshot an older MC wrote, if any: `{seq, state}`, or
  `{:too_big, seq}` when it takes more than `max_bytes` stored, so whoever reads it
  need not hold the whole of a long thread to find that out.
  """
  @spec legacy_snapshot(String.t(), String.t(), pos_integer) ::
          {non_neg_integer, term} | {:too_big, non_neg_integer} | nil
  def legacy_snapshot(path, stream_id, max_bytes) do
    sql = """
    SELECT n.seq, CASE WHEN length(n.state) <= ?2 THEN n.state END
    FROM snapshots n JOIN streams s ON s.key = n.stream WHERE s.id = ?1
    """

    with_query(path, sql, [stream_id, max_bytes], fn db, stmt ->
      case Sqlite3.step(db, stmt) do
        {:row, [seq, nil]} -> {:too_big, seq}
        {:row, [seq, state]} -> {seq, :erlang.binary_to_term(state)}
        :done -> nil
      end
    end)
  end

  @doc "The whole-stream snapshot an older MC wrote, still encoded: `{seq, blob}`, or `nil`."
  @spec legacy_blob(String.t(), String.t()) :: {non_neg_integer, binary} | nil
  def legacy_blob(path, stream_id) do
    sql =
      "SELECT n.seq, n.state FROM snapshots n JOIN streams s ON s.key = n.stream WHERE s.id = ?1"

    with_query(path, sql, [stream_id], fn db, stmt ->
      case Sqlite3.step(db, stmt) do
        {:row, [seq, state]} -> {seq, state}
        :done -> nil
      end
    end)
  end

  @doc """
  The streams with no hot snapshot whose older MC's snapshot takes more than
  `min_bytes` stored, the most recently changed first: those whose first load
  migrates a long thread.
  """
  @spec legacy_streams(String.t(), non_neg_integer) :: [String.t()]
  def legacy_streams(path, min_bytes) do
    sql = """
    SELECT s.id FROM snapshots n JOIN streams s ON s.key = n.stream
    WHERE length(n.state) > ?1
      AND NOT EXISTS (SELECT 1 FROM hot_snapshots h WHERE h.stream = n.stream)
    ORDER BY n.seq DESC
    """

    with_query(path, sql, [min_bytes], fn db, stmt ->
      db |> step_reduce(stmt, [], fn [id], acc -> [id | acc] end) |> Enum.reverse()
    end)
  end

  @doc """
  Opens a read transaction on the store at `path` and takes its snapshot now: reads
  through it (`cold_rows/3`, `cold_page/6`) see the store as it is at this call,
  whatever is written after. A stream pins one where it hands its state to a reader
  in another process. `unpin/1` ends it; until then the WAL cannot be checkpointed
  past it.
  """
  @spec pin(String.t()) :: reference
  def pin(path) do
    {:ok, db} = Sqlite3.open(path, mode: :readonly)
    :ok = Sqlite3.execute(db, "BEGIN")
    # A read transaction takes its snapshot at its first read, not at BEGIN.
    {:ok, stmt} = Sqlite3.prepare(db, "SELECT 1 FROM cold LIMIT 1")
    {_, _} = Sqlite3.multi_step(db, stmt, 1)
    :ok = Sqlite3.release(db, stmt)
    db
  end

  @doc "Ends a read `pin/1` began."
  @spec unpin(reference) :: :ok
  def unpin(db) do
    Sqlite3.execute(db, "ROLLBACK")
    Sqlite3.close(db)
  end

  @doc """
  The cold rows of `keys` (`{kind, id}`) that a stream holds, in no order. `source`
  is the store's path, or a read `pin/1` began.
  """
  @spec cold_rows(String.t() | reference, String.t(), [{String.t(), String.t()}]) ::
          [cold_row]
  def cold_rows(_path, _stream_id, []), do: []

  def cold_rows(path, stream_id, keys) do
    sql = """
    SELECT c.kind, c.id, c.run, c.created, c.changed, c.entity
    FROM cold c JOIN streams s ON s.key = c.stream
    WHERE s.id = ?1 AND (c.kind, c.id) IN
      (SELECT value ->> 0, value ->> 1 FROM json_each(?2))
    """

    keys = JSON.encode!(for {kind, id} <- keys, do: [kind, id])

    with_query(path, sql, [stream_id, keys], fn db, stmt ->
      step_reduce(db, stmt, [], &[cold_row(&1) | &2])
    end)
  end

  @doc """
  Up to `limit` of a stream's cold rows, ordered by `order` (`:created` or
  `:changed`), then kind and id, from after `after`: a seq (the rows after it) or
  the `{seq, kind, id}` of the last row of the page before, since rows can share a
  seq (an entity from an old snapshot has none of its own). `:kinds` and `:runs`
  narrow them to those kinds and run ids. A page at a time, so a caller can walk a
  long thread's rows in bounded memory. `source` is as for `cold_rows/3`.
  """
  @spec cold_page(
          String.t() | reference,
          String.t(),
          :created | :changed,
          integer | {integer, String.t(), String.t()},
          pos_integer,
          keyword
        ) ::
          [cold_row]
  def cold_page(path, stream_id, order, after_seq, limit, opts \\ [])
      when order in [:created, :changed] do
    kinds = Keyword.get(opts, :kinds)
    runs = Keyword.get(opts, :runs)

    kind_filter =
      if kinds, do: "AND c.kind IN (SELECT value FROM json_each(?4))", else: "AND ?4 IS NULL"

    run_filter =
      if runs, do: "AND c.run IN (SELECT value FROM json_each(?5))", else: "AND ?5 IS NULL"

    {after_seq, after_kind, after_id} =
      with seq when is_integer(seq) <- after_seq, do: {seq, nil, nil}

    sql = """
    SELECT c.kind, c.id, c.run, c.created, c.changed, c.entity
    FROM cold c JOIN streams s ON s.key = c.stream
    WHERE s.id = ?1
      AND (c.#{order} > ?2 OR (c.#{order} = ?2 AND ?6 IS NOT NULL AND (c.kind, c.id) > (?6, ?7)))
      #{kind_filter} #{run_filter}
    ORDER BY c.#{order}, c.kind, c.id LIMIT ?3
    """

    args = [
      stream_id,
      after_seq,
      limit,
      kinds && JSON.encode!(kinds),
      runs && JSON.encode!(Enum.to_list(runs)),
      after_kind,
      after_id
    ]

    with_query(path, sql, args, fn db, stmt ->
      db |> step_reduce(stmt, [], &[cold_row(&1) | &2]) |> Enum.reverse()
    end)
  end

  defp cold_row([kind, id, run, created, changed, entity]),
    do: {kind, id, run, created, changed, :erlang.binary_to_term(entity)}

  @doc """
  The streams of `kind` with an event after `after_seq`, and the seq of their last
  event, read from the index alone.
  """
  @spec stream_ends(String.t(), String.t(), non_neg_integer) :: [{String.t(), pos_integer}]
  def stream_ends(path, kind, after_seq \\ 0) do
    sql = """
    SELECT id, last FROM (
      SELECT s.id, (SELECT MAX(e.seq) FROM events e WHERE e.stream = s.key) AS last
      FROM streams s WHERE s.kind = ?1
    ) WHERE last > ?2 ORDER BY id
    """

    with_query(path, sql, [kind, after_seq], fn db, stmt ->
      db |> step_reduce(stmt, [], fn [id, last], acc -> [{id, last} | acc] end) |> Enum.reverse()
    end)
  end

  @doc "All streams with their latest seq, for building indexes."
  @spec list_streams(String.t()) :: [%{id: String.t(), kind: String.t(), seq: non_neg_integer}]
  def list_streams(path) do
    sql = """
    SELECT s.id, s.kind, COALESCE(MAX(e.seq), 0) FROM streams s
    LEFT JOIN events e ON e.stream = s.key GROUP BY s.key ORDER BY s.key
    """

    with_query(path, sql, fn db, stmt ->
      step_reduce(db, stmt, [], fn [id, kind, seq], acc ->
        [%{id: id, kind: kind, seq: seq} | acc]
      end)
      |> Enum.reverse()
    end)
  end

  # --- server ------------------------------------------------------------------

  @impl true
  def init({:read_only, path}) do
    HalC2.PersistentTerm.put(path_key(self()), path)
    {:ok, db} = Sqlite3.open(path, mode: :readonly)
    :ok = Sqlite3.execute(db, "PRAGMA busy_timeout = 5000")

    case stored_version(db) do
      found when found > @schema_version ->
        Sqlite3.close(db)
        {:stop, newer_schema(path, found)}

      _ ->
        case stored_id(db) do
          nil -> :ok
          id -> HalC2.PersistentTerm.put({:id, path_key(self())}, id)
        end

        {:ok, %{path: path, db: db, checkpointer: nil, read_only: true}}
    end
  end

  # `path` is the store's configured location (`HalC2.Paths`), never client input.
  # sobelow_skip ["Traversal.FileModule"]
  def init(path) do
    # A stop (a supervisor restarting the store) then ends it between calls. The
    # supervisor's exit signal queues as a message: the call in hand and any calls
    # already queued ahead of it are answered first, and the ones queued behind it
    # exit `:shutdown` having written nothing, which `write/3` makes again.
    Process.flag(:trap_exit, true)
    # First, so a reader that finds this store by name finds its path too.
    HalC2.PersistentTerm.put(path_key(self()), path)
    Process.put(:busy_clock, busy_clock())
    File.mkdir_p!(Path.dirname(path))
    {:ok, db} = Sqlite3.open(path)

    # The wait for a lock first, so opening has it too: the store before this one can
    # still be folding its WAL in as its last connection closes, with the file to itself.
    # `auto_vacuum` before any table exists, or it has no effect: a new store frees
    # pages as it runs.
    for pragma <- [
          "busy_timeout = 5000",
          "auto_vacuum = INCREMENTAL",
          "journal_mode = WAL",
          "synchronous = NORMAL",
          "foreign_keys = ON",
          "wal_autocheckpoint = 0"
        ],
        do: :ok = Sqlite3.execute(db, "PRAGMA " <> pragma)

    :ok = Sqlite3.execute(db, hd(@schema))

    # The store and its WAL hold every thread: readable by their owner alone,
    # including files an earlier, wider home left (`HalC2.Paths.ensure!/0` makes
    # the directories 0700; this holds even if a directory is widened by hand).
    for file <- [path, path <> "-wal", path <> "-shm"], do: File.chmod(file, 0o600)

    case stored_version(db) do
      found when found > @schema_version ->
        Sqlite3.close(db)
        {:stop, newer_schema(path, found)}

      _ ->
        open(path, db)
    end
  end

  defp newer_schema(path, found) do
    {:newer_schema,
     "#{path} was written with store schema version #{found}; " <>
       "this MC reads up to version #{@schema_version}. Upgrade the MC to open it."}
  end

  @doc """
  Creates in `db` every table, index, trigger and column of this release's store that it
  lacks, one migration at a time: each commits on its own, so one cut short leaves those
  before it done and the next open goes on from there. `HalC2.StoreGuard` asks it what
  that format is.
  """
  @spec ensure_schema(reference) :: :ok
  def ensure_schema(db) do
    pending = pending(db)
    # A new store has nobody waiting on it: only one with threads says how far it is.
    log? = made?(db)

    for {{name, _needs, run}, n} <- Enum.with_index(pending, 1) do
      if log?, do: Logger.info("store migration #{n} of #{length(pending)}: #{name}")
      run.(db)
    end

    if log? and pending != [], do: Logger.info("store migrations finished")
    :ok
  end

  @doc """
  The migrations the store at `path` still needs, by name, in the order its next open runs
  them: `[]` for one that is not there yet or cannot be read, which is left to that open.
  Only reads it.
  """
  # The store's own path (`HalC2.Paths`), never client input.
  # sobelow_skip ["Traversal.FileModule"]
  @spec pending_migrations(Path.t()) :: [String.t()]
  def pending_migrations(path) do
    with {:ok, db} <- Sqlite3.open(path, mode: :readonly) do
      try do
        if made?(db), do: for({name, _, _} <- pending(db), do: name), else: []
      rescue
        _ -> []
      after
        Sqlite3.close(db)
      end
    else
      _ -> []
    end
  end

  # What brings a store to this release's format, in order: `{name, needs, run}`, with the
  # tables, indexes, triggers (a name) and columns (`{table, column}`) it leaves behind.
  # Whether one is still to run is read from the store, never remembered.
  defp migrations do
    made =
      for sql <- @schema do
        [_, kind, name] = Regex.run(~r/CREATE (TABLE|INDEX) IF NOT EXISTS (\w+)/, sql)
        run = &(:ok = Sqlite3.execute(&1, sql))
        {"adding the #{name} #{String.downcase(kind)}", [name], run}
      end

    made ++
      [
        {"marking the messages the user typed", [{"messages", "typed"}, "messages_typed"],
         &add_typed/1},
        {"preparing messages for search",
         [{"messages", "folded"}, "messages_unfolded", "messages_refold"], &add_folded/1},
        {"marking the messages the transcript hides", [{"messages", "hidden"}], &add_hidden/1},
        {"noting how far search has read",
         [{"streams", "searched"}, "searched_inserted", "searched_updated"], &add_searched/1}
      ]
  end

  defp pending(db) do
    has = has(db)
    unfolded? = "messages_unfolded" in has and unfolded?(db)

    for {_, needs, _} = migration <- migrations(),
        Enum.any?(needs, &(&1 not in has)) or (unfolded? and "messages_unfolded" in needs),
        do: migration
  end

  # The names of everything in the store, and its tables' columns as `{table, column}`.
  defp has(db) do
    rows =
      all(db, """
      SELECT made.name, field.name FROM sqlite_schema made
      LEFT JOIN pragma_table_info(made.name) field ON made.type = 'table'
      """)

    for [name, column] <- rows, one <- [name, {name, column}], into: MapSet.new(), do: one
  end

  defp unfolded?(db), do: all(db, "SELECT 1 FROM messages WHERE folded IS NULL LIMIT 1") != []

  # Whether an MC finished opening this store once.
  defp made?(db) do
    all(db, "SELECT 1 FROM sqlite_schema WHERE name = 'meta'") != [] and stored_version(db) > 0
  end

  defp all(db, sql) do
    {:ok, stmt} = Sqlite3.prepare(db, sql)
    {:ok, rows} = Sqlite3.fetch_all(db, stmt)
    :ok = Sqlite3.release(db, stmt)
    rows
  end

  defp open(path, db) do
    ensure_schema(db)

    :ok =
      Sqlite3.execute(
        db,
        "INSERT OR IGNORE INTO meta VALUES ('schema_version', '#{@schema_version}')"
      )

    read_id(db)

    store = self()
    checkpointer = spawn_link(fn -> checkpointer(path, store) end)

    {:ok, stream_key} = Sqlite3.prepare(db, "SELECT key FROM streams WHERE id = ?1")

    {:ok, insert_event} =
      Sqlite3.prepare(
        db,
        "INSERT INTO events (stream, kind, entity, patch, at) VALUES (?1, ?2, ?3, ?4, ?5) RETURNING seq"
      )

    {:ok,
     %{
       path: path,
       db: db,
       checkpointer: checkpointer,
       stmts: %{
         stream_key: stream_key,
         insert_stream: prepare_insert_stream(db),
         insert_event: insert_event
       },
       # Stream keys never change, so they are cached for the life of the process.
       keys: %{}
     }}
  end

  # The index has nothing of a new stream yet, and that is all there is of it.
  defp prepare_insert_stream(db) do
    {:ok, stmt} =
      Sqlite3.prepare(
        db,
        "INSERT INTO streams (kind, id, searched) VALUES (?1, ?2, 0) RETURNING key"
      )

    stmt
  end

  # Copies the WAL back into the database every `@checkpoint_every` until the store
  # stops. A passive checkpoint with nothing to copy does no I/O.
  defp checkpointer(path, store) do
    ref = Process.monitor(store)
    {:ok, db} = Sqlite3.open(path)
    __MODULE__.checkpoint_loop(db, ref)
  end

  # Loops by name, so a release upgrade moves the checkpointer to new code at
  # its next tick: a local call would keep it on the version it started with, and that
  # version could never be purged.
  @doc false
  def checkpoint_loop(db, ref) do
    receive do
      {:DOWN, ^ref, :process, _, _} ->
        Sqlite3.close(db)

      {:checkpoint, from} ->
        GenServer.reply(from, wal_checkpoint(db))
        __MODULE__.checkpoint_loop(db, ref)
    after
      @checkpoint_every ->
        wal_checkpoint(db)
        __MODULE__.checkpoint_loop(db, ref)
    end
  end

  # A failed checkpoint is retried at the next tick; the warning repeats until one
  # succeeds, since the WAL grows until then.
  defp wal_checkpoint(db) do
    result =
      with {:ok, stmt} <- Sqlite3.prepare(db, "PRAGMA wal_checkpoint(PASSIVE)") do
        rows = Sqlite3.fetch_all(db, stmt)
        Sqlite3.release(db, stmt)
        rows
      end

    case result do
      # Another checkpoint or a recovery held the lock: nothing ran, and SQLite reports
      # -1 frames for both counts.
      {:ok, [[1, _, _]]} ->
        {:error, :busy}

      {:ok, [[_busy, log, checkpointed]]} ->
        {:ok, %{log: log, checkpointed: checkpointed}}

      {:error, reason} ->
        Logger.warning("the store could not checkpoint its WAL: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # The store's id, made the first time it is read, and kept where `id/1` finds it
  # without a call.
  defp read_id(db) do
    :ok =
      Sqlite3.execute(
        db,
        "INSERT OR IGNORE INTO meta VALUES ('store_id', lower(hex(randomblob(8))))"
      )

    id = stored_id(db)
    HalC2.PersistentTerm.put({:id, path_key(self())}, id)
    id
  end

  defp stored_id(db) do
    {:ok, stmt} = Sqlite3.prepare(db, "SELECT value FROM meta WHERE key = 'store_id'")
    row = Sqlite3.step(db, stmt)
    :ok = Sqlite3.release(db, stmt)
    with {:row, [id]} <- row, do: id, else: (:done -> nil)
  end

  # A column an older MC ignores, so the schema version stays and it can still open this
  # store. The index holds what a count reads, so it never touches a message's text.
  defp add_typed(db) do
    {:ok, stmt} =
      Sqlite3.prepare(db, "SELECT 1 FROM pragma_table_info('messages') WHERE name = 'typed'")

    missing? = Sqlite3.step(db, stmt) == :done
    :ok = Sqlite3.release(db, stmt)
    if missing?, do: :ok = Sqlite3.execute(db, "ALTER TABLE messages ADD COLUMN typed INTEGER")

    :ok =
      Sqlite3.execute(
        db,
        "CREATE INDEX IF NOT EXISTS messages_typed ON messages(created_at, stream) WHERE typed = 1"
      )
  end

  # Whether the transcript hides the message, a column an older MC ignores as it does `typed`.
  defp add_hidden(db) do
    {:ok, stmt} =
      Sqlite3.prepare(db, "SELECT 1 FROM pragma_table_info('messages') WHERE name = 'hidden'")

    missing? = Sqlite3.step(db, stmt) == :done
    :ok = Sqlite3.release(db, stmt)

    if missing?,
      do:
        :ok =
          Sqlite3.execute(db, "ALTER TABLE messages ADD COLUMN hidden INTEGER")
  end

  # How far into its log a stream is in the message index, NULL for one this version has not
  # read. An older MC's streams are, as it leaves the column out. The threads it only adds to
  # are read on from here, and those it writes messages of are read whole again: it says
  # nothing of what is hidden. It replaces a row, or updates one it finds, which this version
  # never does to `created_at`. When what is indexed changes, a column of its own for that
  # has every thread read again (`HalC2.Search.backfill/0`).
  defp add_searched(db) do
    {:ok, stmt} =
      Sqlite3.prepare(db, "SELECT 1 FROM pragma_table_info('streams') WHERE name = 'searched'")

    missing? = Sqlite3.step(db, stmt) == :done
    :ok = Sqlite3.release(db, stmt)
    if missing?, do: :ok = Sqlite3.execute(db, "ALTER TABLE streams ADD COLUMN searched INTEGER")

    :ok =
      Sqlite3.execute(db, """
      CREATE TRIGGER IF NOT EXISTS searched_inserted AFTER INSERT ON messages
      WHEN NEW.hidden IS NULL
      BEGIN UPDATE streams SET searched = NULL WHERE key = NEW.stream; END;
      CREATE TRIGGER IF NOT EXISTS searched_updated AFTER UPDATE OF created_at ON messages
      BEGIN UPDATE streams SET searched = NULL WHERE key = NEW.stream; END;
      """)
  end

  # The text search compares (`HalC2.TextFold`), added beside `text`. Rows an older MC wrote
  # have none, and are filled from their text on every open, a batch per transaction, until
  # none are left: an open cut short leaves the rest for the next one, never a row that
  # search can no longer find. The partial index holds only those rows, so a filled store
  # answers at once. An older MC's upsert changes `text` and leaves `folded` as it was, so
  # the trigger clears it for the next open to fill again. This MC's writes replace the row
  # (`index_message/3`), so the trigger never sees them.
  @fold_batch 1_000
  defp add_folded(db) do
    {:ok, stmt} =
      Sqlite3.prepare(db, "SELECT 1 FROM pragma_table_info('messages') WHERE name = 'folded'")

    missing? = Sqlite3.step(db, stmt) == :done
    :ok = Sqlite3.release(db, stmt)
    if missing?, do: :ok = Sqlite3.execute(db, "ALTER TABLE messages ADD COLUMN folded TEXT")

    :ok =
      Sqlite3.execute(
        db,
        "CREATE INDEX IF NOT EXISTS messages_unfolded ON messages(stream) WHERE folded IS NULL"
      )

    :ok =
      Sqlite3.execute(db, """
      CREATE TRIGGER IF NOT EXISTS messages_refold AFTER UPDATE OF text ON messages
      WHEN NEW.text IS NOT OLD.text AND NEW.folded IS OLD.folded
      BEGIN UPDATE messages SET folded = NULL WHERE rowid = NEW.rowid; END
      """)

    fill_folded(db)
  end

  defp fill_folded(db) do
    {:ok, read} =
      Sqlite3.prepare(
        db,
        "SELECT rowid, text FROM messages WHERE folded IS NULL LIMIT #{@fold_batch}"
      )

    rows = read_rows(db, read, [])
    :ok = Sqlite3.release(db, read)

    if rows != [] do
      :ok = Sqlite3.execute(db, "BEGIN IMMEDIATE")

      for {rowid, text} <- rows,
          do:
            :ok =
              exec(db, "UPDATE messages SET folded = ?1 WHERE rowid = ?2", [
                HalC2.TextFold.fold(text),
                rowid
              ])

      :ok = Sqlite3.execute(db, "COMMIT")
      fill_folded(db)
    end
  end

  defp read_rows(db, stmt, acc) do
    case Sqlite3.step(db, stmt) do
      {:row, [rowid, text]} -> read_rows(db, stmt, [{rowid, text} | acc])
      :done -> acc
    end
  end

  # The schema version a store was written with, or 0 for a new file.
  defp stored_version(db) do
    {:ok, stmt} = Sqlite3.prepare(db, "SELECT value FROM meta WHERE key = 'schema_version'")

    result =
      case Sqlite3.step(db, stmt) do
        {:row, [value]} -> String.to_integer(value)
        :done -> 0
      end

    :ok = Sqlite3.release(db, stmt)
    result
  end

  # `BEGIN IMMEDIATE` against a database another connection holds the write
  # lock on, retried with a bound: each try already waited out the 5 s
  # `busy_timeout` inside SQLite. Past the bound the caller is answered
  # `{:error, "database is locked"}` instead of the match taking this process
  # (and, for an append, its stream) down. Any other error is answered at once.
  # Each retry logs a warning, which is also what a test waits on.
  @begin_attempts 3
  defp begin_immediate(db, attempts \\ @begin_attempts) do
    case Sqlite3.execute(db, "BEGIN IMMEDIATE") do
      :ok ->
        :ok

      {:error, "database is locked"} when attempts > 1 ->
        Logger.warning(
          "the store found the database locked by another writer; trying again " <>
            "(#{attempts - 1} more #{if attempts == 2, do: "try", else: "tries"})"
        )

        begin_immediate(db, attempts - 1)

      {:error, _} = error ->
        error
    end
  end

  # Every call is timed into `busy_ms/1`, the one way a caller can tell the
  # store's share of a wait from the rest of it (`HalC2.RuntimeStop`).
  @impl true
  def handle_call(_request, _from, %{read_only: true} = state),
    do: {:reply, {:error, :read_only}, state}

  def handle_call(request, from, state), do: busy(fn -> handle_write(request, from, state) end)

  defp handle_write({:append, batches, at}, from, state),
    do: handle_write({:append, batches, at, nil}, from, state)

  defp handle_write({:append, batches, at, receipt}, _from, state) do
    case begin_immediate(state.db) do
      :ok -> append_batches(state, batches, at, receipt)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp handle_write({:put_cold, stream_id, rows, reset?}, _from, state) do
    with_existing_stream(state, stream_id, fn key ->
      case begin_immediate(state.db) do
        :ok ->
          try do
            if reset?, do: :ok = exec(state.db, "DELETE FROM cold WHERE stream = ?1", [key])
            each(state.db, @put_cold, [key], rows)
            :ok = Sqlite3.execute(state.db, "COMMIT")
          rescue
            error ->
              Sqlite3.execute(state.db, "ROLLBACK")
              {:error, error}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  defp handle_write({:put_snapshot, stream_id, seq, blob, cold}, _from, state) do
    with_existing_stream(state, stream_id, fn key ->
      case begin_immediate(state.db) do
        :ok ->
          try do
            if cold.reset, do: :ok = exec(state.db, "DELETE FROM cold WHERE stream = ?1", [key])

            each(
              state.db,
              "DELETE FROM cold WHERE stream = ?1 AND kind = ?2 AND id = ?3",
              [key],
              cold.delete
            )

            each(state.db, @put_cold, [key], cold.put)

            :ok =
              exec(
                state.db,
                "INSERT INTO hot_snapshots (stream, seq, state) VALUES (?1, ?2, ?3) ON CONFLICT(stream) DO UPDATE SET seq = excluded.seq, state = excluded.state",
                [key, seq, blob]
              )

            :ok = exec(state.db, "DELETE FROM snapshots WHERE stream = ?1", [key])
            :ok = Sqlite3.execute(state.db, "COMMIT")
          rescue
            error ->
              Sqlite3.execute(state.db, "ROLLBACK")
              {:error, error}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  defp handle_write({:put_shell, stream_id, seq, kind, row}, _from, state) do
    with_existing_stream(state, stream_id, fn key ->
      case begin_immediate(state.db) do
        :ok ->
          try do
            :ok =
              exec(
                state.db,
                "INSERT INTO shell (stream, seq, kind, row) VALUES (?1, ?2, ?3, ?4) ON CONFLICT(stream) DO UPDATE SET seq = excluded.seq, kind = excluded.kind, row = excluded.row",
                [key, seq, kind, IO.iodata_to_binary(JSON.encode_to_iodata!(row))]
              )

            :ok = Sqlite3.execute(state.db, "COMMIT")
          rescue
            error ->
              Sqlite3.execute(state.db, "ROLLBACK")
              {:error, error}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  defp handle_write({:drop_projections, stream_id}, _from, state) do
    with_existing_stream(state, stream_id, fn key ->
      case begin_immediate(state.db) do
        :ok ->
          guarded(fn ->
            try do
              for table <- ~w(hot_snapshots cold shell messages),
                  do: :ok = exec(state.db, "DELETE FROM #{table} WHERE stream = ?1", [key])

              :ok = exec(state.db, "UPDATE streams SET searched = NULL WHERE key = ?1", [key])
              :ok = Sqlite3.execute(state.db, "COMMIT")
            rescue
              error ->
                Sqlite3.execute(state.db, "ROLLBACK")
                reraise error, __STACKTRACE__
            end
          end)

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  defp handle_write({:compact, ops}, _from, state) do
    case begin_immediate(state.db) do
      :ok -> compact_ops(state, ops)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp handle_write({:reclaim, pages}, _from, state) when is_integer(pages) and pages > 0 do
    answer =
      guarded(fn ->
        :ok = Sqlite3.execute(state.db, "PRAGMA incremental_vacuum(#{pages})")
        {:ok, space_of(state.db).free}
      end)

    {:reply, answer, state}
  end

  defp handle_write(:id, _from, state), do: {:reply, read_id(state.db), state}

  defp handle_write(:checkpoint, from, state) do
    send(state.checkpointer, {:checkpoint, from})
    {:noreply, state}
  end

  defp handle_write({:delete_meta, key}, _from, state) do
    {:reply, guarded(fn -> exec(state.db, "DELETE FROM meta WHERE key = ?1", [key]) end), state}
  end

  defp handle_write({:put_receipt, key, value, provisional}, _from, state) do
    sql =
      "INSERT INTO meta (key, value) VALUES (?1, ?2) ON CONFLICT(key) DO UPDATE SET value = excluded.value WHERE meta.value = ?3"

    {:reply, guarded(fn -> exec(state.db, sql, [key, value, provisional]) end), state}
  end

  defp handle_write({:change_metas, changes}, _from, state) do
    case begin_immediate(state.db) do
      :ok -> {:reply, change_metas_in(state.db, changes), state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp handle_write({:put_meta, key, value}, _from, state) do
    sql =
      "INSERT INTO meta (key, value) VALUES (?1, ?2) ON CONFLICT(key) DO UPDATE SET value = excluded.value"

    {:reply, guarded(fn -> exec(state.db, sql, [key, value]) end), state}
  end

  # What `write` answers, or `{:error, reason}` when SQLite refuses it (a full or a
  # read-only disk): the store carries on for the reads and the writes that still work.
  # The log names no key or value, which can hold a user's own.
  defp guarded(write) do
    write.()
  rescue
    error in MatchError ->
      case error.term do
        {:error, reason} when is_binary(reason) ->
          Logger.warning("the store refused a write: #{reason}")
          {:error, reason}

        _ ->
          reraise error, __STACKTRACE__
      end
  end

  defp append_batches(state, batches, at, receipt) do
    try do
      {last, state} =
        Enum.reduce(batches, {nil, state}, fn {stream_kind, stream_id, changes}, {last, state} ->
          {key, state} = stream_key(state, stream_kind, stream_id)

          last =
            Enum.reduce(changes, last, fn change, _ ->
              hook(:append_change, stream_id)
              {kind, entity, patch, change_at} = with_time(change, at)

              [[seq]] =
                run(state.db, state.stmts.insert_event, [
                  key,
                  kind,
                  entity,
                  encode_patch(patch),
                  change_at
                ])

              seq
            end)

          {last, state}
        end)

      case put_new_receipt(state.db, receipt) do
        :ok ->
          last = last || log_end(state.db)
          :ok = Sqlite3.execute(state.db, "COMMIT")
          {:reply, {:ok, last}, state}

        {:taken, value} ->
          Sqlite3.execute(state.db, "ROLLBACK")
          {:reply, {:error, {:receipt_taken, value}}, %{state | keys: %{}}}
      end
    rescue
      error ->
        Sqlite3.execute(state.db, "ROLLBACK")
        # Keys created inside the failed transaction were rolled back too.
        {:reply, {:error, error}, %{state | keys: %{}}}
    end
  end

  defp change_metas_in(db, changes) do
    Enum.each(changes, fn {key, value} ->
      hook(:change_meta, key)

      :ok =
        if value == nil,
          do: exec(db, "DELETE FROM meta WHERE key = ?1", [key]),
          else:
            exec(
              db,
              "INSERT INTO meta (key, value) VALUES (?1, ?2) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
              [key, value]
            )
    end)

    :ok = Sqlite3.execute(db, "COMMIT")
  rescue
    error ->
      Sqlite3.execute(db, "ROLLBACK")
      {:error, error}
  end

  defp put_new_receipt(_db, nil), do: :ok

  defp put_new_receipt(db, {key, value}) do
    {:ok, stmt} = Sqlite3.prepare(db, "SELECT value FROM meta WHERE key = ?1")
    taken = run(db, stmt, [key])
    :ok = Sqlite3.release(db, stmt)

    case taken do
      [] -> exec(db, "INSERT INTO meta (key, value) VALUES (?1, ?2)", [key, value])
      [[value]] -> {:taken, value}
    end
  end

  defp compact_ops(state, ops) do
    try do
      removed =
        Enum.reduce(ops, 0, fn
          {:rewrite, seq, kind, entity, patch}, removed ->
            :ok =
              exec(
                state.db,
                "UPDATE events SET patch = ?2 WHERE seq = ?1 AND kind = ?3 AND entity = ?4",
                [seq, encode_patch(patch), kind, entity]
              )

            removed

          {:delete, seq}, removed ->
            :ok = exec(state.db, "DELETE FROM events WHERE seq = ?1", [seq])
            {:ok, n} = Sqlite3.changes(state.db)
            removed + n
        end)

      :ok = Sqlite3.execute(state.db, "COMMIT")
      {:reply, {:ok, removed}, state}
    rescue
      error ->
        Sqlite3.execute(state.db, "ROLLBACK")
        {:reply, {:error, error}, state}
    end
  end

  # Tests break a recording at a stage: `{module, function, args}`, called with
  # the stage and the stream id, inside the append transaction (or with
  # `:change_meta` and the key, inside `change_metas/2`'s).
  defp hook(stage, stream_id) do
    case Application.get_env(:hal_c2, :store_hook) do
      {m, f, a} -> apply(m, f, a ++ [stage, stream_id])
      nil -> :ok
    end
  end

  @impl true
  def handle_cast({:index_messages, id, messages, range}, state),
    do: busy(fn -> index_batch(id, messages, range, state) end)

  # What a version before `range` sent, still in the mailbox after an upgrade in place.
  def handle_cast({:index_messages, id, messages}, state),
    do: busy(fn -> index_batch(id, messages, nil, state) end)

  defp index_batch(stream_id, messages, range, state) do
    {:reply, result, state} =
      with_existing_stream(state, stream_id, fn key ->
        # One transaction, so a search sees a batch whole or not at all.
        case begin_immediate(state.db) do
          :ok ->
            try do
              if match?({nil, _}, range),
                do: :ok = exec(state.db, "DELETE FROM messages WHERE stream = ?1", [key])

              for message <- messages, do: :ok = index_message(state.db, key, message)
              :ok = searched(state.db, key, range)
              :ok = Sqlite3.execute(state.db, "COMMIT")
            rescue
              error ->
                Sqlite3.execute(state.db, "ROLLBACK")
                {:error, error}
            end

          {:error, reason} ->
            {:error, reason}
        end
      end)

    if result != :ok,
      do: Logger.warning("the store ignored messages of #{stream_id}: #{inspect(result)}")

    {:noreply, state}
  end

  # Only from where the index is: a batch before this one that was refused, or never sent,
  # leaves the stream where it was, for the next start to read on from. It can move back too,
  # to what a slower reader just wrote over newer messages, and that reader reads on.
  defp searched(_db, _key, nil), do: :ok

  defp searched(db, key, {nil, to}),
    do: exec(db, "UPDATE streams SET searched = ?2 WHERE key = ?1", [key, to])

  defp searched(db, key, {from, to}) do
    exec(db, "UPDATE streams SET searched = ?2 WHERE key = ?1 AND searched >= ?3", [key, to, from])
  end

  defp index_message(db, key, {id, :deleted}),
    do: exec(db, "DELETE FROM messages WHERE stream = ?1 AND id = ?2", [key, id])

  defp index_message(db, key, {id, :hidden, hidden?}) do
    hidden = if hidden?, do: 1, else: 0
    exec(db, "UPDATE messages SET hidden = ?3 WHERE stream = ?1 AND id = ?2", [key, id, hidden])
  end

  # A REPLACE, not an upsert: it writes every column anyway, and as it updates nothing the
  # `messages_refold` trigger skips it, which would clear the fold of a text changed only in
  # case or accents. An older MC's upsert still updates, so the trigger still sees its writes.
  defp index_message(db, key, {id, role, text, created_at, typed?}) do
    exec(
      db,
      "INSERT OR REPLACE INTO messages (stream, id, role, text, created_at, typed, folded, hidden) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 0)",
      [key, id, role, text, created_at, if(typed?, do: 1, else: 0), HalC2.TextFold.fold(text)]
    )
  end

  # A linked process (the checkpointer) takes the store down as it did before the store
  # trapped exits. An EXIT naming anyone else was not signalled by the checkpointer,
  # and is ignored like any other message. One naming the checkpointer cannot be
  # told from a signalled one, sent or not; within one node that is no boundary —
  # any local process could exit the store directly — so it is taken as its death.
  @impl true
  def handle_info({:EXIT, pid, reason} = message, state) do
    cond do
      pid != state.checkpointer -> unexpected(message, state)
      reason == :normal -> {:noreply, state}
      true -> {:stop, reason, state}
    end
  end

  # Anything else is ignored, as GenServer's default does.
  def handle_info(message, state), do: unexpected(message, state)

  defp unexpected(message, state) do
    # Bounded: a stray message can carry an arbitrarily large term, and the
    # diagnostic is not worth a multi-megabyte log line in the store process.
    Logger.warning(
      "the store ignored an unexpected message: #{inspect(message, limit: 10, printable_limit: 200)}"
    )

    {:noreply, state}
  end

  # A connection with a live statement stays open, and locks the file as it closes, until
  # the statement is collected: a moment after this process is gone, or longer on a slow
  # disk. (A store opened to read has none.)
  @impl true
  def terminate(_reason, state) do
    for {_name, stmt} <- Map.get(state, :stmts, %{}), do: Sqlite3.release(state.db, stmt)
    Sqlite3.close(state.db)
  end

  # A store updated in place by a release upgrade does not run `init/1` again, and one from
  # before it trapped exits does not trap them yet: callers already retry a
  # `:shutdown` on the assumption that a taken call always finishes first. Only the
  # trap arrives this way: the supervisor keeps the child spec it started the store
  # with, so `child_spec/1`'s longer shutdown applies only from the next restart.
  # The busy clock `init/1` starts is started here too, for a store from before it.
  @impl true
  def code_change(_old, state, _extra) do
    Process.flag(:trap_exit, true)
    if Process.get(:busy_clock) == nil, do: Process.put(:busy_clock, busy_clock())
    add_hidden(state.db)
    add_searched(state.db)
    {:ok, put_in(state.stmts.insert_stream, prepare_insert_stream(state.db))}
  end

  defp stream_key(state, kind, id) do
    case state.keys do
      %{^id => key} ->
        {key, state}

      _ ->
        key =
          case run(state.db, state.stmts.stream_key, [id]) do
            [[key]] -> key
            [] -> hd(hd(run(state.db, state.stmts.insert_stream, [Atom.to_string(kind), id])))
          end

        {key, %{state | keys: Map.put(state.keys, id, key)}}
    end
  end

  # Derived rows are written for streams that exist: only an append knows the kind a
  # new stream must be created with.
  defp with_existing_stream(state, stream_id, fun) do
    case state.keys do
      %{^stream_id => key} ->
        {:reply, fun.(key), state}

      _ ->
        case run(state.db, state.stmts.stream_key, [stream_id]) do
          [[key]] ->
            {:reply, fun.(key), %{state | keys: Map.put(state.keys, stream_id, key)}}

          [] ->
            {:reply, {:error, :unknown_stream}, state}
        end
    end
  end

  defp log_end(db), do: db |> run_sql("SELECT COALESCE(MAX(seq), 0) FROM events") |> hd() |> hd()

  defp run_sql(db, sql) do
    {:ok, stmt} = Sqlite3.prepare(db, sql)
    {:ok, rows} = Sqlite3.fetch_all(db, stmt)
    :ok = Sqlite3.release(db, stmt)
    rows
  end

  defp run(db, stmt, args) do
    :ok = Sqlite3.bind(stmt, args)
    {:ok, rows} = Sqlite3.fetch_all(db, stmt)
    rows
  end

  # One statement run for each of `rows`, its arguments `prefix ++ row`.
  defp each(_db, _sql, _prefix, []), do: :ok

  defp each(db, sql, prefix, rows) do
    {:ok, stmt} = Sqlite3.prepare(db, sql)

    try do
      Enum.each(rows, fn row ->
        :ok = Sqlite3.bind(stmt, prefix ++ row)
        :done = Sqlite3.step(db, stmt)
        :ok = Sqlite3.reset(stmt)
      end)
    after
      Sqlite3.release(db, stmt)
    end
  end

  defp exec(db, sql, args) do
    {:ok, stmt} = Sqlite3.prepare(db, sql)

    try do
      :ok = Sqlite3.bind(stmt, args)
      :done = Sqlite3.step(db, stmt)
      :ok
    after
      Sqlite3.release(db, stmt)
    end
  end

  defp with_time({kind, entity, patch}, at), do: {kind, entity, patch, at}
  defp with_time({_, _, _, _} = change, _at), do: change

  # A patch no reader could use is refused here, by the append it would damage the log with.
  defp encode_patch(patch) do
    if not Patch.valid?(patch),
      do: raise(ArgumentError, "a change of the wrong shape was not stored")

    json = IO.iodata_to_binary(JSON.encode_to_iodata!(patch))

    if byte_size(json) > @compress_over,
      do: {:blob, IO.iodata_to_binary([0 | :zstd.compress(json)])},
      else: json
  end

  # `event` with the patch its row holds. A row that holds none (torn or hand-edited)
  # is damaged.
  defp read_patch(event, stored, path, stream_id) do
    case decode_patch(stored) do
      {:ok, %{} = patch} ->
        if Patch.valid?(patch),
          do: %{event | patch: patch},
          else: damaged(event, path, stream_id, "not the shape of a patch")

      other ->
        damaged(event, path, stream_id, unreadable(other))
    end
  end

  # A damaged row reads as the void patch (`HalC2.StreamState.void?/1`), which every reader
  # of the log already skips, and is logged: one bad row must not stop its stream loading,
  # and with it the MC starting (upstream #36898). The row stays in the log as it was, so
  # every replay across it reads it again (resumes, compaction, rollback, paging): it is
  # logged once per database and seq for the MC's run, keyed in `:persistent_term`,
  # since such rows are rare and the key is written once and never replaced.
  defp damaged(%{seq: seq, kind: kind, entity: entity} = event, path, stream_id, why) do
    # The file, which a path and a pinned read of it (`pin/1`) both name.
    [[_, _, file] | _] = with_reader(path, &run_sql(&1, "PRAGMA database_list"))
    key = {__MODULE__, :unreadable, file, seq}

    if :persistent_term.get(key, false) == false do
      HalC2.PersistentTerm.put(key, true)

      Logger.error(
        "unreadable patch at seq #{seq} of stream #{stream_id} " <>
          "(#{kind} #{entity}), read as changing nothing: #{why}"
      )
    end

    event |> Map.put(:patch, %{"s" => nil}) |> Map.put(:damaged, true)
  end

  defp decode_patch(<<0, compressed::binary>>) do
    compressed |> :zstd.decompress() |> IO.iodata_to_binary() |> JSON.decode()
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp decode_patch(json) when is_binary(json), do: JSON.decode(json)
  defp decode_patch(_stored), do: {:error, "not text"}

  defp unreadable({:ok, _not_an_object}), do: "not a JSON object"
  defp unreadable({:error, reason}) when is_binary(reason), do: reason
  defp unreadable({:error, reason}), do: inspect(reason)

  # Entity kinds are interpolated into SQL, so only plain identifiers are allowed.
  defp safe_kind!(kind) do
    if kind =~ ~r/\A[a-z][a-z-]*\z/,
      do: kind,
      else: raise(ArgumentError, "bad entity kind #{inspect(kind)}")
  end

  # A read on its own connection. Every statement `fun` prepares must be released
  # before it returns: `Sqlite3.close/1` cannot close a connection with a live
  # statement, which keeps its file handles and page cache until the caller's next
  # garbage collection, and a busy caller piled up hundreds of them.
  # A read pinned already (`pin/1`) goes through its transaction.
  defp with_reader(db, fun) when is_reference(db), do: fun.(db)

  defp with_reader(path, fun) do
    {:ok, db} = Sqlite3.open(path, mode: :readonly)

    try do
      fun.(db)
    after
      Sqlite3.close(db)
    end
  end

  # A read of one statement, `sql` bound to `args`, released before the connection closes.
  defp with_query(path, sql, args \\ [], fun) do
    with_reader(path, fn db ->
      {:ok, stmt} = Sqlite3.prepare(db, sql)

      try do
        if args != [], do: :ok = Sqlite3.bind(stmt, args)
        fun.(db, stmt)
      after
        Sqlite3.release(db, stmt)
      end
    end)
  end

  defp step_reduce(db, stmt, acc, fun) do
    case Sqlite3.multi_step(db, stmt, 500) do
      {:rows, rows} -> step_reduce(db, stmt, Enum.reduce(rows, acc, fun), fun)
      {:done, rows} -> Enum.reduce(rows, acc, fun)
    end
  end
end
