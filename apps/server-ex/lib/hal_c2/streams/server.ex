defmodule HalC2.Streams.Server do
  @moduledoc """
  Owns the live state of one stream and its subscribers.

  A *client* subscription (`subscribe/4` with a view) is what a socket holds for a
  client. Its messages carry entities as clients see them (`HalC2.Web.Wire`), and
  only those of its `HalC2.Streams.View`. It receives, in order:

    * what it lacks, one of
      * `{:snapshot, seq, updated_at, rows, :more | :done, %{handle: h, floor: f}}`
        chunks when it starts fresh, where `rows` is a list of `{kind, id, entity}`
        and `floor` is its window's (absent without a window), with its `cut` when it
        has one,
      * `{:events, events, seq}` chunks when it resumes from an offset: the log's
        events since, merged per entity, or one event replacing each entity changed
        since (`HalC2.StreamState.changed_since/2`) when the log holds more than
        `@max_replay` of them or they do not fit one chunk,
    * `{:live, seq, handle}` once it is caught up, then
    * `{:events, events, seq}` for every later commit that touches its view, and
    * `{:page, seq, rows, floor, :more | :done}` chunks answering `more/4`, with the
      window's `cut` (nil once it has none) as a sixth element for a `partial` client.

  Each arrives as `{:hal_c2_stream, stream_id, message}`, or as
  `{:hal_c2_stream, {stream_id, tag}, message}` when the client gave a `tag`: a
  subscriber that follows the stream again tells the messages of the subscription it
  left, still on their way, from those of the new one. A client resumes only with
  the `handle/0` its offset came from; any other starts fresh. A tagged subscription
  whose relay fails, or that another subscription of its subscriber replaces, is
  ended with `:resync`, and the client follows the stream again.

  A plain subscription (`subscribe/3`) is for this MC's own processes: whole
  entities, as `{:snapshot, seq, updated_at, rows, :more | :done}` or
  `{:events, events}`, then `{:live, seq}` and `{:events, events}`. `watch/2` asks
  for none of the state: `{:live, seq}`, then `{:changed, seq}` after every commit.

  Messages are split into chunks of about `@chunk_bytes` because a subscriber may be
  on another MC, and one large message would stall every other message on that
  MC connection until it finished. Such a subscriber is sent everything through its
  own `HalC2.Streams.Relay`, so a slow connection holds up nobody else, and what it
  starts from is put together there too, not in the stream.

  Replay reads the log, not memory, so a reconnecting client costs one query rather
  than a buffered copy of the thread. Loading, deciding, catch-up and paging churn
  far more than the state they leave behind, and sweeps across the MC read streams
  on staggered timers, so an idle stream rarely sits quiet long enough for
  `hibernate_after` alone: once a burst is handled and nothing is queued behind it,
  a heap grown well past what the state needs is collected there and then
  (`handle_continue(:release_memory, _)`), a hot stream with work queued never
  pays for it, and hibernation is only the backstop. The process stops after
  `@idle_stop` with no subscribers; it writes a snapshot on the way out when
  enough events accumulated since the last one.
  """

  # Temporary: a restarted stream would hold no subscribers, and `HalC2.Streams.ensure/1`
  # starts one on demand anyway. Restarting counted crashes toward the supervisor's
  # intensity, so a burst of failing streams took every stream down.
  use GenServer, restart: :temporary

  require Logger

  alias HalC2.{Store, StreamState}
  alias HalC2.Streams.{Relay, View}

  @state_version 4
  @idle_stop :timer.minutes(5)
  @snapshot_every 500
  # A subscriber further behind than this is not replayed the log.
  @max_replay 2_000
  @chunk_bytes 256 * 1024
  # While a thread streams, its sidebar row is recomputed at most this often.
  @shell_debounce 250
  # A handled burst is collected at once only past both of these (in words, about
  # 256 KB and 1 MB at 8 bytes): under them the next minor collection is cheaper.
  @gc_min_words 32_768
  @gc_slack_words 131_072

  @typedoc "A command's receipt to record with a commit (`HalC2.Store.append/4`), or none."
  @type receipt :: {String.t(), String.t()} | nil

  @typedoc """
  What a client asks for: the `handle` its offset came from, the `kinds` it folds
  (`HalC2.Streams.View`), and its `window`, either `{:items, n}` to start with the
  newest runs holding `n` turn items or `{:floor, f}` to keep the window it has. One
  that understands a run held in part says so with `partial`, and names the `cut` of
  the window it keeps. Any other is only ever sent whole runs.
  """
  @type client :: %{
          optional(:handle) => String.t() | nil,
          optional(:kinds) => View.kinds(),
          optional(:window) => {:items, pos_integer} | {:floor, integer | nil} | nil,
          optional(:partial) => boolean,
          optional(:cut) => View.cut() | nil,
          optional(:tag) => term
        }

  @doc "How long a stream without subscribers stays up."
  def idle_stop, do: @idle_stop

  @doc """
  Names what a client's copy is a copy of: this store's log, as this version trims
  it, of the `kinds` the client asked for. Offsets count this store's events, and
  what was left out of a copy by its kinds was never sent, so a client resumes from
  an offset only while all three still hold.
  """
  @spec handle(View.kinds()) :: String.t()
  def handle(kinds \\ nil) do
    log = "#{Store.id()}.#{HalC2.Web.Wire.version()}"
    if kinds, do: "#{log}.#{digest(kinds)}", else: log
  end

  # The same for the same kinds on any MC and version, and not for any other.
  defp digest(kinds) do
    :crypto.hash(:sha256, :erlang.term_to_binary(kinds, [:deterministic, minor_version: 2]))
    |> binary_part(0, 8)
    |> Base.encode16(case: :lower)
  end

  def start_link(stream_id),
    do:
      GenServer.start_link(__MODULE__, stream_id,
        name: {:via, Registry, {HalC2.Streams.Registry, stream_id}},
        # A backstop only: the garbage of a burst goes with the burst (see the
        # moduledoc), and 15 quiet seconds are more than the MC's staggered
        # 30-60 s sweeps leave an idle stream between one read and the next.
        hibernate_after: 5_000
      )

  @spec subscribe(String.t(), pid, non_neg_integer | nil) :: :ok
  def subscribe(stream_id, pid, offset \\ nil),
    do:
      HalC2.Streams.with_server(
        stream_id,
        &GenServer.call(&1, {:subscribe, pid, offset, :plain}, :infinity)
      )

  @spec subscribe(String.t(), pid, non_neg_integer | nil, client) :: :ok
  def subscribe(stream_id, pid, offset, %{} = client) do
    {:ok, _server} = follow(stream_id, pid, offset, client)
    :ok
  end

  @doc """
  Subscribes a client as `subscribe/4` does, and returns the stream's server for
  the subscriber to monitor: a stream that stops takes its subscriptions with it.
  """
  @spec follow(String.t(), pid, non_neg_integer | nil, client) :: {:ok, pid}
  def follow(stream_id, pid, offset, %{} = client) do
    HalC2.Streams.with_server(stream_id, fn server ->
      :ok = GenServer.call(server, {:subscribe, pid, offset, client}, :infinity)
      {:ok, server}
    end)
  end

  @spec watch(String.t(), pid) :: :ok
  def watch(stream_id, pid),
    do:
      HalC2.Streams.with_server(
        stream_id,
        &GenServer.call(&1, {:subscribe, pid, nil, :watch}, :infinity)
      )

  @doc """
  Sends a client the runs before its window's floor that together hold at least
  `items` turn items, and moves the floor down to hold them.

  Returns once the page is sent, as `subscribe/4` does with what a client starts
  from: a subscriber on this MC has it by then, so one that subscribes again next
  takes it as the old subscription's, never as the start of the new one.

  Given a `tag`, only the subscription `pid` followed with that tag is paged: a
  `more` on its way while `pid` left that subscription and followed again must
  not page the new one, whenever it arrives.
  """
  @spec more(String.t(), pid, pos_integer, term) :: :ok
  def more(stream_id, pid, items, tag \\ nil) do
    message = if tag == nil, do: {:more, pid, items}, else: {:more, pid, items, tag}

    case Registry.lookup(HalC2.Streams.Registry, stream_id) do
      [{server, _}] -> GenServer.call(server, message, :infinity)
      [] -> :ok
    end
  catch
    # A stream that stopped took the subscription with it: there is nothing to page.
    :exit, _ -> :ok
  end

  @doc """
  Ends `pid`'s subscription. Given a `tag`, only the subscription it followed with
  that tag: one that stopped following a stream and followed it again may still be
  telling it to end the one before.
  """
  @spec unsubscribe(String.t(), pid, term) :: :ok
  def unsubscribe(stream_id, pid, tag \\ nil) do
    case Registry.lookup(HalC2.Streams.Registry, stream_id) do
      [{server, _}] when tag == nil -> GenServer.cast(server, {:unsubscribe, pid})
      [{server, _}] -> GenServer.cast(server, {:unsubscribe, pid, tag})
      [] -> :ok
    end
  end

  # Every call to a stream waits as long as it takes, as the store's writes do: a
  # stream answers between commits, so on a slow disk a read waits behind a write.
  # A caller that gave up sooner would be wrong about what landed, and a turn would
  # die over a slow disk (hal-c2/hal-c2#644). A stream that stops still ends the call.
  @spec commit(GenServer.server(), Store.stream_kind(), [Store.change()]) ::
          {:ok, non_neg_integer}
  def commit(server, stream_kind, changes),
    do: server |> commit(stream_kind, changes, nil) |> elem(0)

  @doc """
  `commit/3` that records a command's receipt (`HalC2.Store.append/4`) with the
  changes, and says whether it did: changes that write nothing carry no receipt. A
  receipt already recorded throws `{:hal_c2_receipt_taken, receipt}`, the changes
  left unwritten.
  """
  @spec commit(GenServer.server(), Store.stream_kind(), [Store.change()], receipt) ::
          {{:ok, non_neg_integer}, boolean}
  def commit(server, stream_kind, changes, receipt) do
    case GenServer.call(server, {:commit, stream_kind, changes, receipt}, :infinity) do
      {:ok, last, carried?} -> {{:ok, last}, carried?}
      {:error, {:receipt_taken, taken}} -> throw({:hal_c2_receipt_taken, taken})
      # Changes that do not apply are the caller's own bug, never a store to try again.
      {:error, {:misfit, error}} -> raise(error)
      # A store that could not record the changes recorded none of them: the
      # failure is the caller's, and the stream stays as it was.
      {:error, error} -> raise_commit(error)
    end
  end

  defp raise_commit(error), do: raise(HalC2.Streams.Unrecorded.of(error))

  @doc "The stream's sequence: answering a command reads no history to get it."
  @spec sequence(GenServer.server()) :: non_neg_integer
  def sequence(server), do: GenServer.call(server, :sequence, :infinity)

  @doc "One entity of the stream by kind and id, without copying its state."
  @spec get(GenServer.server(), String.t(), String.t()) :: map | nil
  def get(server, kind, id), do: GenServer.call(server, {:get, kind, id}, :infinity)

  @doc """
  Runs `fun` against the stream's current state inside the stream process and
  commits the changes it returns, so a decision and its effects are atomic with
  respect to other commits. `fun` returns `{changes, reply}`; an empty change list
  commits nothing.
  """
  @spec transact(GenServer.server(), Store.stream_kind(), (StreamState.t() ->
                                                             {[Store.change()], reply})) ::
          reply
        when reply: term
  def transact(server, stream_kind, fun),
    do: server |> transact(stream_kind, fun, nil) |> elem(0)

  @doc """
  `transact/3` whose commit carries a command's receipt, as `commit/4` does, and
  says whether it did.
  """
  @spec transact(
          GenServer.server(),
          Store.stream_kind(),
          (StreamState.t() ->
             {[Store.change()], reply}),
          receipt
        ) ::
          {reply, boolean}
        when reply: term
  def transact(server, stream_kind, fun, receipt) do
    case GenServer.call(server, {:transact, stream_kind, fun, receipt}, :infinity) do
      {:transacted, reply, carried?} -> {reply, carried?}
      {:raised, kind, reason, stack} -> :erlang.raise(kind, reason, stack)
    end
  end

  @doc """
  The stream's state as of now. Its cold rows are read as the store holds them when
  they are read, which a commit since may have changed: a lookup by key
  (`HalC2.StreamState.fetch/3`) is fine, but whatever walks them takes `read/1`.
  """
  @spec state(GenServer.server()) :: StreamState.t()
  def state(server), do: GenServer.call(server, :state, :infinity)

  @doc """
  The stream's state as of now, its cold rows pinned to it (`HalC2.StreamState.pin/1`),
  for `HalC2.StreamState.read/2`.
  """
  @spec read(GenServer.server()) :: StreamState.t()
  def read(server), do: GenServer.call(server, :read, :infinity)

  @doc """
  Returns once the stream's cold rows are all on disk: at once, unless it is still
  migrating an older MC's snapshot (`HalC2.StreamState.load/3`). Its own process
  waits for the migration's message; any other asks the stream.
  """
  @spec await_cold(pid) :: :ok
  def await_cold(pid) when pid == self() do
    migration =
      case Process.get(:hal_c2_migration) do
        migrator when is_pid(migrator) ->
          migrator

        nil ->
          {path, id, plan} = Process.get(:hal_c2_migration_plan)
          migrator = migrate(path, id, plan)
          Process.put(:hal_c2_migration, migrator)
          migrator
      end

    receive do
      {:hal_c2_cold_migrated, ^migration} = done ->
        # Still the stream's to handle, once the caller is done with this message.
        send(self(), done)
        :ok

      {:hal_c2_cold_migration_failed, ^migration, "database is locked"} ->
        Process.delete(:hal_c2_migration)
        await_cold(pid)

      {:hal_c2_cold_migration_failed, ^migration, reason} ->
        Process.delete(:hal_c2_migration)
        exit({:migration_failed, reason})

      {:EXIT, ^migration, reason} when reason != :normal ->
        exit({:migration_failed, reason})
    end
  end

  def await_cold(pid), do: GenServer.call(pid, :await_cold, :infinity)

  @doc "Puts the stream's sidebar row now instead of after the debounce."
  @spec flush_shell(GenServer.server()) :: :ok
  def flush_shell(server), do: GenServer.call(server, :flush_shell, :infinity)

  @doc """
  Puts the stream's sidebar row from its state, whether or not a write is due: the stored
  row is missing or behind the log (`HalC2.Store.stale_shell/1`). The stream writes it, so
  it never lands over a newer one.
  """
  @spec remake_shell(GenServer.server()) :: :ok
  def remake_shell(server), do: GenServer.call(server, :remake_shell, :infinity)

  @impl true
  def init(stream_id) do
    # An MC stopping still writes the pending sidebar row (`terminate/2`), which is
    # what boot recovery reads to find the turns it cut off. One killed cannot, and its
    # next boot makes the row first (`remake_shell/1`).
    Process.flag(:trap_exit, true)
    path = Store.path()
    state = StreamState.load(path, stream_id, store: Store)

    state =
      ensure_migrating(%{
        v: @state_version,
        id: stream_id,
        path: path,
        stream: state,
        snapshot_seq: state.seq,
        # How far this stream has told the message index of its log (`HalC2.Search.index/5`).
        searched: state.seq,
        # The process writing an older MC's cold rows (`migrate/3`), and who waits on it.
        migration: nil,
        cold_waiters: [],
        # Readers of the migrating state, sent its pin once the migration is done.
        pins: [],
        # Memory holds this many turn items before the stream tries to demote some.
        demote_at: 2 * StreamState.hot_items(),
        # Heap words the state itself needed at the last release (`timeout/1`).
        gc_floor: 0,
        # The pending sidebar row write: its timer's ref, or false.
        shell_scheduled: false,
        # pid => %{ref: monitor, view: View.t() | :plain | :watch}
        subscribers: %{},
        # pid => the relay of a subscriber on another MC
        relays: %{}
        # Folding the snapshot and the log is the heaviest burst of all: what it
        # churned goes before the first message is served, and the continue
        # leaves the idle timeout armed behind it.
      })

    {:ok, state, {:continue, :release_memory}}
  end

  @impl true
  def handle_call({:subscribe, pid, offset, client}, _from, state) do
    # One this replaces may be what its subscriber follows now: a follow that gave up
    # can be taken after the next one.
    resync(state, pid)
    state = state |> drop(pid) |> ensure_migrating()
    {view, initial} = initial(state, pid, offset, client)

    state =
      if node(pid) == node() do
        initial.(state.stream)
        state
      else
        # Its relay reads the cold rows after the stream moved on: pinned to now.
        stream = StreamState.pin(state.stream)
        relay = Relay.start(pid, fn -> StreamState.read(stream, initial) end)
        %{state | relays: Map.put(state.relays, pid, relay)} |> pinned(stream, relay)
      end

    sub = %{
      ref: Process.monitor(pid),
      view: view,
      name: name(state.id, client),
      partial: partial?(client)
    }

    state = %{state | subscribers: Map.put(state.subscribers, pid, sub)}
    {:reply, :ok, state, timeout(state)}
  end

  # Nothing to write is nothing to tell anyone; the stream stays where it is.
  def handle_call({:commit, _stream_kind, [], _receipt}, _from, state),
    do: {:reply, {:ok, state.stream.seq, false}, state, timeout(state)}

  def handle_call({:commit, stream_kind, changes, receipt}, _from, state) do
    # A change whose patch is `Patch.diff/2`'s `:unchanged` writes nothing:
    # dropped here, whatever callback diffed an entity against a fresh read,
    # instead of crashing in `StreamState.apply_event/2` on the atom. A list
    # of only those is the no-commit above.
    changes =
      Enum.reject(changes, fn
        {_, _, :unchanged} -> true
        {_, _, :unchanged, _} -> true
        _ -> false
      end)

    if changes == [] do
      {:reply, {:ok, state.stream.seq, false}, state, timeout(state)}
    else
      commit_changes(stream_kind, changes, state, receipt)
    end
  end

  # A `fun` that fails fails its caller, not the stream and everyone subscribed to it.
  def handle_call({:transact, stream_kind, fun, receipt}, from, state) do
    state = ensure_migrating(state)

    case run(fun, state.stream) do
      {[], reply} ->
        {:reply, {:transacted, reply, false}, state, timeout(state)}

      {changes, reply} ->
        case handle_call({:commit, stream_kind, changes, receipt}, from, state) do
          {:reply, {:ok, _last, carried?}, state, _} ->
            {:reply, {:transacted, reply, carried?}, state, timeout(state)}

          {:reply, {:error, {:receipt_taken, taken}}, state, _} ->
            {:reply, {:raised, :throw, {:hal_c2_receipt_taken, taken}, []}, state, timeout(state)}

          {:reply, {:error, {:misfit, error}}, state, _} ->
            {:reply, {:raised, :error, error, []}, state, timeout(state)}

          {:reply, {:error, error}, state, _} ->
            {:reply, {:raised, :error, HalC2.Streams.Unrecorded.of(error), []}, state,
             timeout(state)}
        end

      {:raised, _kind, _reason, _stack} = raised ->
        {:reply, raised, state, timeout(state)}
    end
  end

  def handle_call({:more, pid, items}, _from, state) do
    {:noreply, state, _} = handle_cast({:more, pid, items}, state)
    {:reply, :ok, state, timeout(state)}
  end

  def handle_call({:more, pid, items, tag}, _from, state) do
    {:noreply, state, _} = handle_cast({:more, pid, items, tag}, state)
    {:reply, :ok, state, timeout(state)}
  end

  def handle_call(:state, _from, state), do: {:reply, state.stream, state, timeout(state)}

  def handle_call(:read, {pid, _}, state) do
    state = ensure_migrating(state)
    stream = StreamState.pin(state.stream)
    state = pinned(state, stream, pid)
    {:reply, stream, state, timeout(state)}
  end

  def handle_call(:await_cold, from, state) do
    case ensure_migrating(state) do
      %{migration: pid} = state when is_pid(pid) ->
        {:noreply, %{state | cold_waiters: [from | state.cold_waiters]}, timeout(state)}

      state ->
        {:reply, :ok, state, timeout(state)}
    end
  end

  def handle_call(:sequence, _from, state),
    do: {:reply, state.stream.seq, state, timeout(state)}

  def handle_call({:get, kind, id}, _from, state) do
    state = ensure_migrating(state)
    {:reply, StreamState.fetch(state.stream, kind, id), state, timeout(state)}
  end

  def handle_call(:flush_shell, from, %{shell_scheduled: scheduled} = state) do
    if scheduled do
      handle_call(:remake_shell, from, state)
    else
      HalC2.Shell.sync()
      {:reply, :ok, state, timeout(state)}
    end
  end

  def handle_call(:remake_shell, _from, state) do
    {:noreply, state, _} = handle_info(:shell, state)

    # The row went to the shell from this process, so this call is handled after it:
    # the caller can read the row back.
    HalC2.Shell.sync()
    {:reply, :ok, state, timeout(state)}
  end

  # Changes that do not apply are a bug of whoever made them: refused before the log has
  # them, where every later load would meet them.
  defp commit_changes(stream_kind, changes, state, receipt) do
    state = ensure_migrating(state)

    case StreamState.misfit(state.stream, changes) do
      nil ->
        append_changes(stream_kind, changes, state, receipt)

      {kind, id} ->
        error =
          ArgumentError.exception(
            "a change to #{kind} #{id} of stream #{state.id} does not apply to it"
          )

        Logger.error("refused a commit, nothing of it was stored: #{Exception.message(error)}")
        {:reply, {:error, {:misfit, error}}, state, timeout(state)}
    end
  end

  defp append_changes(stream_kind, changes, state, receipt) do
    # One time for the log and this process, so a restart reads back the same `at`.
    at = System.os_time(:millisecond)

    # Whatever wrote them, a thread's changes keep what it runs on counted.
    changes =
      if stream_kind == :thread,
        do: HalC2.Orchestration.Selection.stamp(state.stream, changes),
        else: changes

    appended =
      if receipt == nil,
        do: Store.append(Store, [{stream_kind, state.id, changes}], at),
        else: Store.append(Store, [{stream_kind, state.id, changes}], at, receipt)

    case appended do
      {:ok, last} ->
        if stream_kind == :thread, do: log_made(state, changes)
        {:reply, {:ok, last}, state, timeout} = commit_events(state, changes, at, last)
        {:reply, {:ok, last, receipt != nil}, state, timeout}

      {:error, error} ->
        {:reply, {:error, error}, state, timeout(state)}
    end
  end

  # The log of the provider the thread runs on once `changes` are in: what it may keep of
  # them is the provider's to say (`HalC2.ProviderLog.for_agent/2`).
  defp log_made(state, changes) do
    if HalC2.ProviderLog.enabled?() do
      thread = StreamState.get(state.stream, "thread")[state.id] || %{}

      agent =
        Enum.find_value(changes, get_in(thread, ["modelSelection", "instanceId"]), fn change ->
          if elem(change, 0) == "thread" and elem(change, 1) == state.id,
            do: get_in(elem(change, 2), ["s", "modelSelection", "instanceId"])
        end)

      HalC2.ProviderLog.made(HalC2.ProviderLog.for_agent(state.id, agent), changes)
    end
  end

  defp commit_events(state, changes, at, last) do
    first = last - length(changes) + 1

    events =
      changes
      |> Enum.with_index(first)
      |> Enum.map(fn {change, seq} ->
        {kind, entity, patch, change_at} =
          case change do
            {kind, entity, patch} -> {kind, entity, patch, at}
            {_, _, _, _} = timed -> timed
          end

        %{seq: seq, kind: kind, entity: entity, patch: patch, at: change_at}
      end)

    state = ensure_migrating(state)

    # The cold entities the commit touches come back to memory first, so every
    # event applies to what its entity is, and `before` says what each was.
    before = StreamState.promote(state.stream, for(e <- events, do: {e.kind, e.entity}))
    stream = Enum.reduce(events, before, &StreamState.apply_event(&2, &1))
    searched = HalC2.Search.index(state.id, events, before, stream, state.searched)
    broadcast(%{state | stream: before}, stream, events)
    state = schedule_shell(compact(%{state | stream: stream, searched: searched}))
    {:reply, {:ok, last}, state, timeout(state)}
  end

  # Memory keeps the hot part of the stream: past `demote_at` turn items, the older
  # runs' go to the cold table with a snapshot. A run too long to leave anything
  # behind is tried again only once memory holds twice as much. While a legacy
  # migration runs `StreamState.compact/2` demotes nothing on purpose, which is
  # not that case: `demote_at` stays, and the migration's completion demotes
  # what accumulated.
  defp compact(%{stream: stream} = state) do
    held = map_size(StreamState.get(stream, "turn-item"))

    if held > state.demote_at and not match?({:migrating, _, _, _, _}, stream.src) do
      case StreamState.try_compact(stream, Store) do
        {:ok, compacted} ->
          now = map_size(StreamState.get(compacted, "turn-item"))
          demote_at = max(2 * StreamState.hot_items(), if(now == held, do: 2 * held, else: 0))

          demoted? = compacted.floor != stream.floor or now != held
          snapshot_seq = if demoted?, do: compacted.seq, else: state.snapshot_seq

          state = %{state | stream: compacted, demote_at: demote_at, snapshot_seq: snapshot_seq}

          # The floor was the heap of a state that held what just went cold: left
          # standing, it would hold the release off until the heap grows half as
          # much again. Zero makes this commit's `timeout/1` schedule the release,
          # which records the floor of what remains.
          if demoted?, do: Map.put(state, :gc_floor, 0), else: state

        {:error, _reason} ->
          # A refused snapshot leaves memory as it was, and `demote_at` stays so
          # the next commit (whose append already proved the lock cleared) tries again.
          state
      end
    else
      state
    end
  end

  @impl true
  def handle_continue(:release_memory, state) do
    # Work queued behind the burst is served first: it may be the same burst.
    state =
      if queued?() do
        state
      else
        :erlang.garbage_collect()
        floor = heap_words()

        # The receipt that the collection ran and what it left: a caller of the
        # burst was answered before this continue, so nothing else says it did.
        :telemetry.execute(
          [:hal_c2, :streams, :release_memory],
          %{heap_words: floor},
          %{stream: state.id, server: self()}
        )

        Map.put(state, :gc_floor, floor)
      end

    {:noreply, state, idle_timeout(state)}
  end

  @impl true
  def handle_cast({:unsubscribe, pid}, state) do
    state = drop(state, pid)
    {:noreply, state, timeout(state)}
  end

  def handle_cast({:unsubscribe, pid, tag}, state) do
    case state.subscribers do
      %{^pid => %{name: {_id, ^tag}}} -> handle_cast({:unsubscribe, pid}, state)
      _ -> {:noreply, state, timeout(state)}
    end
  end

  # By its tag, so it pages no subscription that follows, whenever it arrives.
  def handle_cast({:more, pid, items, tag}, state) do
    case state.subscribers do
      %{^pid => %{name: {_id, ^tag}}} -> handle_cast({:more, pid, items}, state)
      _ -> {:noreply, state, timeout(state)}
    end
  end

  # `more/3` calls; a cast is what one queued before an upgrade in place still is.
  def handle_cast({:more, pid, items}, state) do
    state =
      case state.subscribers do
        %{^pid => %{view: %{window: window} = view} = sub}
        when window.floor != nil or is_map_key(window, :cut) ->
          state = ensure_migrating(state)
          partial? = partial?(sub)
          {runs, window} = View.take(state.stream, view.window, items, partial?)
          paged = %{view | window: window}

          # By the way its events go, so it arrives after the ones it follows.
          to = Map.get(state.relays, pid, pid)

          send_chunks(View.page(paged, view.window, state.stream, runs), fn rows, more ->
            page = page(state.stream.seq, rows, window, more, partial?)
            send(to, {:hal_c2_stream, sub.name, page})
          end)

          sub = %{sub | view: paged}
          %{state | subscribers: Map.put(state.subscribers, pid, sub)}

        # Nothing lies before a window that reaches the start, or before no window.
        %{^pid => %{view: %{}, name: name} = sub} ->
          to = Map.get(state.relays, pid, pid)
          page = page(state.stream.seq, [], %{floor: nil}, :done, partial?(sub))
          send(to, {:hal_c2_stream, name, page})
          state

        _ ->
          state
      end

    {:noreply, state, timeout(state)}
  end

  defp page(seq, rows, window, more, false), do: {:page, seq, rows, window.floor, more}

  defp page(seq, rows, window, more, true),
    do: {:page, seq, rows, window.floor, more, window[:cut]}

  # A client's request, or a subscription, which one made before this was kept lacks.
  defp partial?(client_or_sub), do: match?(%{partial: true}, client_or_sub)

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _}, state) do
    state = drop(state, pid)
    {:noreply, state, timeout(state)}
  end

  # A timer a flush or an earlier write overtook: the row it was for is written.
  def handle_info({:shell, ref}, %{shell_scheduled: scheduled} = state) when ref != scheduled,
    do: {:noreply, state, timeout(state)}

  def handle_info({:shell, _ref}, state), do: handle_info(:shell, state)

  # Writes the row now. A timer set before its ref was sent this.
  def handle_info(:shell, state) do
    with {_kind, _row} = kind_row <- HalC2.Projection.row(state.path, state.id, state.stream) do
      with {:error, reason} <- Store.put_shell(state.id, state.stream.seq, kind_row) do
        Logger.warning(
          "HalC2.Streams.Server skipped shell row for #{state.id} at seq #{state.stream.seq}: #{inspect(reason)}"
        )
      end

      # A refused write costs the stored copy only, which the next boot makes again.
      HalC2.Shell.put_row(state.id, kind_row)
    end

    state = %{state | shell_scheduled: false}
    {:noreply, state, timeout(state)}
  end

  def handle_info(:timeout, state), do: {:stop, :normal, state}

  # The cold rows are on disk: the hot snapshot written with them makes them the
  # stream's, and the older MC's snapshot goes.
  def handle_info({:hal_c2_cold_migrated, pid}, state) do
    if pid != nil and (pid == state.migration or pid == Process.get(:hal_c2_migration)) do
      # Its readers' pins, before the snapshot changes what they read.
      for reader <- state.pins, do: send(reader, {:hal_c2_pin, self(), Store.pin(state.path)})
      stream = StreamState.migrated(state.stream)
      {snapshot, cold} = StreamState.snapshot(stream, [], false)

      {stream, snapshot_seq, wrote?} =
        case Store.put_snapshot(Store, state.id, stream.seq, snapshot, cold) do
          :ok ->
            {StreamState.written(stream), stream.seq, true}

          {:error, reason} ->
            Logger.warning(
              "HalC2.Streams.Server skipped migration snapshot for #{state.id} at seq #{stream.seq}: #{inspect(reason)}"
            )

            {stream, state.snapshot_seq, false}
        end

      Process.delete(:hal_c2_migration)
      Process.delete(:hal_c2_migration_plan)
      for from <- state.cold_waiters, do: GenServer.reply(from, :ok)

      state = %{
        state
        | stream: stream,
          snapshot_seq: snapshot_seq,
          migration: nil,
          cold_waiters: [],
          pins: []
      }

      # Demoting resets the release floor, which the timeout reads.
      state = if wrote?, do: compact(state), else: state
      {:noreply, state, timeout(state)}
    else
      {:noreply, state, timeout(state)}
    end
  end

  # A cold migration whose `Store.put_cold/4` was refused (e.g. a lock that
  # outlasted its retries): the stream stays up with its older MC's snapshot
  # intact, retries at once if anyone is waiting on cold rows, and otherwise
  # waits for the next trigger.
  def handle_info({:hal_c2_cold_migration_failed, pid, reason}, state) do
    if pid != nil and (pid == state.migration or pid == Process.get(:hal_c2_migration)) do
      Process.delete(:hal_c2_migration)
      state = %{state | migration: nil}

      cond do
        state.cold_waiters == [] and state.pins == [] ->
          {:noreply, state, timeout(state)}

        reason == "database is locked" ->
          {:noreply, ensure_migrating(state), timeout(state)}

        true ->
          {:stop, {:migration_failed, reason}, state}
      end
    else
      {:noreply, state, timeout(state)}
    end
  end

  # Linked processes still take the stream down with them, as before it trapped exits,
  # except a relay: a failed one costs its subscriber alone, as when it was unlinked.
  def handle_info({:EXIT, _pid, :normal}, state), do: {:noreply, state, timeout(state)}

  # A relay that failed took its subscription with it, and its subscriber is told.
  def handle_info({:EXIT, pid, reason}, state) do
    case Enum.find(state.relays, fn {_sub, relay} -> relay == pid end) do
      {sub, _relay} ->
        relay_failed(state, sub)
        {:noreply, drop(state, sub), timeout(state)}

      nil ->
        {:stop, reason, state}
    end
  end

  @impl true
  def terminate(_reason, state) do
    # One still sending what a subscriber starts from would not see the stream go.
    for {_pid, relay} <- state.relays, do: Process.exit(relay, :kill)

    if state.shell_scheduled, do: handle_info(:shell, state)
    HalC2.Search.caught_up(state.id, state.stream, state.searched)

    # A migration not finished leaves the older MC's snapshot to the next start.
    if migration = Process.get(:hal_c2_migration) || Map.get(state, :migration),
      do: Process.exit(migration, :kill)

    if Map.get(state, :migration) == nil and StreamState.migration(state.stream) == nil and
         (state.stream.seq - state.snapshot_seq >= @snapshot_every or state.stream.dirty != %{}) do
      {snapshot, cold} = StreamState.snapshot(state.stream)

      case Store.put_snapshot(Store, state.id, state.stream.seq, snapshot, cold) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "HalC2.Streams.Server skipped final snapshot for #{state.id} at seq #{state.stream.seq}: #{inspect(reason)}"
          )
      end
    end
  end

  @impl true
  def code_change(_old_vsn, state, _extra) do
    # Before version 3 a subscriber was only its monitor, and sockets trimmed what
    # they were sent themselves. They take a client's messages now, and this MC's
    # own waiters only ever count them. Before version 4 every subscription was sent
    # its messages under the stream's id.
    subscribers =
      Map.new(state.subscribers, fn
        {pid, ref} when is_reference(ref) ->
          {pid, %{ref: ref, view: %{kinds: nil, window: nil}, name: state.id}}

        {pid, sub} ->
          {pid, Map.put_new(sub, :name, state.id)}
      end)

    {:ok,
     state
     |> Map.put_new_lazy(:relays, fn -> relays(subscribers) end)
     |> Map.put_new(:gc_floor, 0)
     |> Map.put_new(:demote_at, 2 * StreamState.hot_items())
     |> Map.put_new(:migration, nil)
     |> Map.put_new(:cold_waiters, [])
     |> Map.put_new(:pins, [])
     |> Map.put_new(:searched, state.stream.seq)
     |> Map.merge(%{
       v: @state_version,
       # A stream still migrating keeps its marker: its cold rows are not all written.
       stream:
         if(StreamState.migration(state.stream),
           do: %{StreamState.migrate(state.stream) | src: state.stream.src},
           else: %{StreamState.migrate(state.stream) | src: {state.path, state.id}}
         ),
       subscribers: subscribers
     })}
  end

  # Relays for subscribers a version without them was sending to itself. They are
  # live already, so there is nothing to start them from.
  defp relays(subscribers) do
    for {pid, _sub} <- subscribers, node(pid) != node(), into: %{} do
      {pid, Relay.start(pid, fn -> :ok end)}
    end
  end

  # Forgets a subscriber. Its relay is killed, not left to finish: what it still
  # holds is no longer wanted, and would mix with what a new subscription is sent.
  defp drop(state, pid) do
    {sub, subscribers} = Map.pop(state.subscribers, pid)
    if sub, do: Process.demonitor(sub.ref, [:flush])
    {relay, relays} = Map.pop(state.relays, pid)

    # Unlinked first: its exit is no failure of the stream's. An exit it sent before
    # is in the mailbox already, and would stop the stream as a stranger's does.
    if relay do
      Process.unlink(relay)

      receive do
        {:EXIT, ^relay, _} -> :ok
      after
        0 -> :ok
      end

      Process.exit(relay, :kill)
    end

    %{state | subscribers: subscribers, relays: relays}
  end

  # Only a tagged subscriber is told a subscription another replaced has ended: an
  # untagged one would take the `:resync` for the new subscription's.
  defp resync(state, pid) do
    case state.subscribers do
      %{^pid => %{name: {_id, _tag} = name}} -> send(pid, {:hal_c2_stream, name, :resync})
      _ -> :ok
    end
  end

  # A client's subscription whose relay failed is told, tagged or (followed before an
  # upgrade in place) not: nothing follows it. This MC's own plain and watching
  # subscribers hear nothing.
  defp relay_failed(state, pid) do
    case state.subscribers do
      %{^pid => %{view: view, name: name}} when view not in [:plain, :watch] ->
        send(pid, {:hal_c2_stream, name, :resync})

      _ ->
        :ok
    end
  end

  # What a subscription's messages carry for the stream.
  defp name(id, %{tag: tag}), do: {id, tag}
  defp name(id, _client), do: id

  # What a new subscriber is sent from now on, and what sends it the state it
  # starts from, for the stream or the subscriber's relay to run with the stream as
  # it is now. Only the log is read here, so that it ends where the stream stands;
  # the rest is put together by whoever runs it.
  defp initial(%{id: id}, pid, _offset, :watch),
    do: {:watch, fn stream -> send(pid, {:hal_c2_stream, id, {:live, stream.seq}}) end}

  defp initial(%{id: id} = state, pid, offset, :plain) do
    # It names no log, as below.
    replay = if state.stream.damaged == [], do: replay(state, offset), else: :too_many

    {:plain,
     fn stream ->
       case replay do
         events when is_list(events) ->
           events = Enum.reject(events, &StreamState.void?/1)
           send(pid, {:hal_c2_stream, id, {:events, events}})

         :too_many ->
           send_chunks(StreamState.rows(stream), fn rows, more ->
             send(
               pid,
               {:hal_c2_stream, id, {:snapshot, stream.seq, stream.updated_at, rows, more}}
             )
           end)
       end

       send(pid, {:hal_c2_stream, id, {:live, stream.seq}})
     end}
  end

  defp initial(%{stream: stream} = state, pid, offset, client) do
    id = name(state.id, client)
    log = handle_of(stream, client[:kinds])
    partial? = partial?(client)
    # Named apart, so that an MC from before runs were held in part, which would take the
    # copy to hold all of its floor's run, sends it whole instead of resuming it.
    handle = if partial?, do: log <> ".cut", else: log
    # A client that names no log is taken to have this one, unless rows of it were damaged:
    # it may hold what they said.
    same_log? =
      client[:handle] in [log, handle] or (client[:handle] == nil and stream.damaged == [])

    # An offset from another log, or a window that was never set, resumes nothing.
    resumes? = same_log? and not match?({:items, _}, client[:window])

    window =
      case client[:window] do
        {:items, items} ->
          stream |> View.take(nil, items, partial?) |> elem(1)

        {:floor, floor} ->
          # A cut names places in one log, and says nothing of another.
          if cut = partial? && same_log? && client[:cut],
            do: %{floor: floor, cut: cut},
            else: %{floor: floor}

        nil ->
          nil
      end

    view = %{kinds: client[:kinds], window: window}
    replay = resumes? && replay(state, offset)

    # How far a replay reaches, whatever of it is sent: an event left out because one
    # sent whole holds it must not come again to a client cut off before `live`.
    through =
      case replay do
        [_ | _] -> List.last(replay).seq
        _ -> offset
      end

    {view,
     fn stream ->
       missed =
         case replay do
           events when is_list(events) ->
             # A patch that sets nothing has nothing to merge with.
             merged =
               events
               |> Enum.reject(&StreamState.void?/1)
               |> HalC2.Web.Protocol.coalesce()
               |> then(&View.replayed(view, stream, &1))

             # Sent in parts it could be cut off part-way, and a client that had
             # applied the first of them would be sent them again. A patch applied
             # twice appends its text twice; a whole entity is the same either way.
             if :erlang.external_size(merged) > @chunk_bytes,
               do: View.changed_since(view, stream, offset),
               else: merged

           :too_many when is_integer(offset) and offset <= stream.seq ->
             View.changed_since(view, stream, offset)

           _ ->
             :unknown
         end

       case missed do
         :unknown ->
           meta = Map.put(window || %{}, :handle, handle)

           send_chunks(View.rows(view, stream), fn rows, more ->
             send(
               pid,
               {:hal_c2_stream, id, {:snapshot, stream.seq, stream.updated_at, rows, more, meta}}
             )
           end)

         events ->
           # A client cut off part-way resumes from where it was, so only the last
           # chunk moves its offset. Nothing missed is nothing to send.
           send_chunks(
             events,
             fn chunk, more ->
               seq = if more == :done, do: max(List.last(chunk).seq, through), else: offset
               send(pid, {:hal_c2_stream, id, {:events, chunk, seq}})
             end,
             false
           )
       end

       send(pid, {:hal_c2_stream, id, {:live, stream.seq, handle}})
     end}
  end

  # The handle of a copy of `stream`. One whose log lost rows to damage is no copy of the
  # log as it was with them, nor as it is once they are restored.
  defp handle_of(%{damaged: []}, kinds), do: handle(kinds)
  defp handle_of(%{damaged: damaged}, kinds), do: "#{handle(kinds)}.damaged-#{digest(damaged)}"

  # The log's events after `offset`, oldest first, or `:too_many` when there are more
  # than a replay carries or `offset` is not one this stream reached. Events with a damaged
  # row among them are no replay either: it was damaged since the stream loaded (a client
  # that was here before a load met one has another handle), and the state has what it said.
  defp replay(state, offset) when is_integer(offset) and offset <= state.stream.seq do
    events =
      state.path
      |> Store.reduce_stream(state.id, offset, [], &[&1 | &2], limit: @max_replay + 1)
      |> Enum.reverse()

    # Counted before the events that change nothing are left out, or a replay cut
    # short by the limit could pass for a whole one.
    if length(events) > @max_replay or StreamState.damaged?(events),
      do: :too_many,
      else: events
  end

  defp replay(_state, _offset), do: :too_many

  # Calls `fun.(chunk, :more | :done)` for `items` in chunks of about `@chunk_bytes`,
  # walking them lazily: a whole thread read from the cold table is never all in
  # memory. Called once with nothing when there are none and `empty?` is true, so
  # whoever waits for `:done` gets it.
  defp send_chunks(items, fun, empty? \\ true) do
    last =
      items
      |> Stream.chunk_while(
        {[], 0},
        fn item, {current, size} ->
          item_size = :erlang.external_size(item)

          if current != [] and size + item_size > @chunk_bytes,
            do: {:cont, Enum.reverse(current), {[item], item_size}},
            else: {:cont, {[item | current], size + item_size}}
        end,
        fn
          {[], _} -> {:cont, {[], 0}}
          {current, _} -> {:cont, Enum.reverse(current), {[], 0}}
        end
      )
      |> Enum.reduce(nil, fn chunk, previous ->
        if previous, do: fun.(previous, :more)
        chunk
      end)

    cond do
      last -> fun.(last, :done)
      empty? -> fun.([], :done)
      true -> :ok
    end
  end

  # Who waits for the pin of a state handed over while it migrates (`StreamState.pin/1`).
  defp pinned(state, %{src: {:pin_pending, _, _}}, reader),
    do: %{state | pins: [reader | state.pins]}

  defp pinned(state, _stream, _reader), do: state

  # The timer carries a ref, so one a flush overtook writes nothing when it fires.
  defp schedule_shell(%{shell_scheduled: false} = state) do
    ref = make_ref()
    Process.send_after(self(), {:shell, ref}, @shell_debounce)
    %{state | shell_scheduled: ref}
  end

  defp schedule_shell(state), do: state

  # Clients with the same view are sent the same events, trimmed and filtered once.
  # One on another MC is sent them through its relay.
  defp broadcast(state, stream, events) do
    seq = List.last(events).seq

    Enum.reduce(state.subscribers, %{}, fn {pid, %{view: view, name: name}}, by_view ->
      to = Map.get(state.relays, pid, pid)

      case view do
        :plain ->
          send(to, {:hal_c2_stream, name, {:events, events}})
          by_view

        :watch ->
          send(to, {:hal_c2_stream, name, {:changed, seq}})
          by_view

        view ->
          by_view =
            Map.put_new_lazy(by_view, view, fn ->
              View.events(view, stream, state.stream, events)
            end)

          # A commit that touches nothing the client holds is not news to it.
          if by_view[view] != [],
            do: send(to, {:hal_c2_stream, name, {:events, by_view[view], seq}})

          by_view
      end
    end)
  end

  # What a callback returns in its timeout place. A burst just handled left
  # garbage beside the state it kept: with nothing queued behind it, a heap
  # grown by more than the larger of `@gc_slack_words` and half the heap the
  # state itself needed at the last release is collected before the next
  # message (`handle_continue(:release_memory, _)`), which arms the plain
  # idle timeout behind it. A stream with work queued, or a heap that is
  # mostly its own state, waits as it always did.
  defp timeout(state) do
    if bloated?(state) and not queued?(),
      do: {:continue, :release_memory},
      else: idle_timeout(state)
  end

  defp bloated?(state) do
    heap = heap_words()
    floor = Map.get(state, :gc_floor, 0)
    heap > @gc_min_words and heap > floor + max(@gc_slack_words, div(floor, 2))
  end

  defp heap_words, do: elem(Process.info(self(), :total_heap_size), 1)
  defp queued?, do: elem(Process.info(self(), :message_queue_len), 1) > 0

  # A migrating stream stays up until its migration is done.
  defp idle_timeout(%{migration: pid}) when is_pid(pid), do: :infinity
  defp idle_timeout(%{subscribers: subs}) when map_size(subs) == 0, do: @idle_stop
  defp idle_timeout(_state), do: :infinity

  defp ensure_migrating(%{migration: nil} = state) do
    case StreamState.migration(state.stream) do
      nil ->
        state

      plan ->
        pid = migrate(state.path, state.id, plan)
        Process.put(:hal_c2_migration, pid)
        Process.put(:hal_c2_migration_plan, {state.path, state.id, plan})
        %{state | migration: pid}
    end
  end

  defp ensure_migrating(state), do: state

  # Writes the cold rows of an older MC's snapshot that `StreamState.load/3` left to
  # it, at low priority and one stream at a time (`HalC2.Streams.Migrations`), so
  # migrations at boot neither hold up the streams serving clients nor pile up in
  # memory. A refused `Store.put_cold/4` reports back and exits normally so the
  # stream stays up and tries again; any other crash takes the stream down.
  defp migrate(path, stream_id, plan) do
    stream = self()

    spawn_link(fn ->
      Process.flag(:priority, :low)
      :ok = HalC2.Streams.Migrations.turn()
      {_seq, blob} = Store.legacy_blob(path, stream_id)

      # The first batch clears what an earlier, interrupted migration left.
      put = fn rows ->
        reset? = Process.put(:hal_c2_cold_written, true) == nil

        case Store.put_cold(Store, stream_id, rows, reset?) do
          :ok -> :ok
          {:error, reason} -> throw({:hal_c2_put_cold_error, reason})
        end
      end

      try do
        :ok = HalC2.StreamState.Legacy.cold(blob, plan, 500, put)
        if Process.get(:hal_c2_cold_written) == nil, do: put.([])
        send(stream, {:hal_c2_cold_migrated, self()})
      catch
        {:hal_c2_put_cold_error, reason} ->
          Logger.warning(
            "HalC2.Streams.Server skipped cold migration for #{stream_id}: #{inspect(reason)}"
          )

          send(stream, {:hal_c2_cold_migration_failed, self(), reason})
      end
    end)
  end

  defp run(fun, stream) do
    fun.(stream)
  catch
    kind, reason -> {:raised, kind, reason, __STACKTRACE__}
  end
end
