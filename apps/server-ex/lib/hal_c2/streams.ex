defmodule HalC2.Streams do
  @moduledoc """
  Runs one `HalC2.Streams.Server` per active stream on this MC.

  A stream process starts on first use and stops after it has been idle with no
  subscribers, so inactive threads cost nothing but a row in the shell index.
  """

  use Supervisor

  require Logger

  alias HalC2.{Patch, StreamState}
  alias HalC2.Streams.Server

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    Supervisor.init(
      [
        HalC2.Streams.Tasks,
        {Registry, keys: :unique, name: HalC2.Streams.Registry},
        {DynamicSupervisor, name: HalC2.Streams.Supervisor, strategy: :one_for_one}
      ],
      strategy: :rest_for_one
    )
  end

  @doc "The stream's server, started if needed."
  @spec ensure(String.t()) :: pid
  def ensure(stream_id) do
    # The registry forgets a stream a moment after it stops: one found there that
    # has stopped is started again, as one not found is.
    with [{pid, _}] <- Registry.lookup(HalC2.Streams.Registry, stream_id),
         true <- Process.alive?(pid) do
      pid
    else
      _ ->
        case DynamicSupervisor.start_child(HalC2.Streams.Supervisor, {Server, stream_id}) do
          {:ok, pid} -> pid
          {:error, {:already_started, pid}} -> pid
        end
    end
  end

  @doc """
  Stops the stream's server if one runs, so its next use loads the stream from the
  store. For a writer that appended to the store behind it (an import): a server that
  held the stream from before would apply its next commit over the events it never
  saw, and snapshot that.
  """
  @spec stop(String.t()) :: :ok
  def stop(stream_id) do
    if Process.whereis(HalC2.Streams.Registry) do
      for {pid, _} <- Registry.lookup(HalC2.Streams.Registry, stream_id),
          do: DynamicSupervisor.terminate_child(HalC2.Streams.Supervisor, pid)
    end

    :ok
  end

  @tries 3

  # The receipt waiting for this process's commit (`with_receipt/4`).
  @receipt :hal_c2_command_receipt

  @doc """
  Calls `fun` with the stream's server, started if needed.

  A stream can stop between `ensure/1` and the call: the call then exits `:noproc`,
  or `:normal` (its idle timeout) or `:shutdown` (`stop/1`) if it was queued as the
  stream stopped. Either way it was not read, so `fun` asks again for a server, a few
  times.
  """
  def with_server(stream_id, fun, tries \\ @tries) do
    server = ensure(stream_id)
    hook(:ensured, stream_id)
    fun.(server)
  catch
    :exit, {reason, {GenServer, :call, _}}
    when reason in [:noproc, :normal, :shutdown] and tries > 1 ->
      with_server(stream_id, fun, tries - 1)
  end

  # Tests stop a stream at a stage: `{module, function, args}`, called with the stage
  # and the stream id.
  defp hook(stage, stream_id) do
    case Application.get_env(:hal_c2, :streams_hook) do
      {m, f, a} -> apply(m, f, a ++ [stage, stream_id])
      nil -> :ok
    end
  end

  @doc """
  Subscribes `pid` to a stream. Delivers either the full state or, when `offset` is
  recent enough, only the events after it; see `HalC2.Streams.Server`.
  """
  defdelegate subscribe(stream_id, pid, offset), to: Server

  @doc "Subscribes `pid` for a client, which is sent only what its view of the stream lacks."
  defdelegate subscribe(stream_id, pid, offset, client), to: Server

  @doc "See `HalC2.Streams.Server.follow/4`."
  defdelegate follow(stream_id, pid, offset, client), to: Server

  @doc "Tells `pid` whenever the stream changes, without sending it the stream."
  defdelegate watch(stream_id, pid), to: Server

  @doc "See `HalC2.Streams.Server.more/4`."
  defdelegate more(stream_id, pid, items, tag \\ nil), to: Server

  @doc "See `HalC2.Streams.Server.unsubscribe/3`."
  defdelegate unsubscribe(stream_id, pid, tag \\ nil), to: Server

  @doc """
  See `HalC2.Streams.Server.transact/3`. Inside `unrecorded/2` for the stream, `fun`
  decides against the stream as it stands with this process's dropped changes, and
  its changes are dropped too; for another stream, changes the store refuses are
  dropped the same way, and so are that stream's from then on.
  """
  def transact(stream_id, stream_kind, fun) do
    if unrecorded?(stream_id) do
      dry_transact(stream_id, fun)
    else
      with_server(stream_id, fn server ->
        carry(stream_id, &Server.transact(server, stream_kind, fun, &1))
      end)
    end
  rescue
    error in HalC2.Streams.Unrecorded ->
      if dry?(),
        do: refused(stream_id, error, fn -> dry_transact(stream_id, fun) end),
        else: reraise(error, __STACKTRACE__)
  end

  defp dry_transact(stream_id, fun) do
    state = state(stream_id)
    {changes, reply} = fun.(state)
    drop(stream_id, state, changes)
    reply
  end

  @doc """
  Runs `fun` with this process's commits to `stream_id` dropped, not recorded: for a
  provider runtime whose turn the store failed to record (`HalC2.Orchestration.Unrecorded`),
  which goes on driving the turn to its end while what ends it is recorded apart. A
  commit to another stream (a subagent's thread) the store refuses meanwhile is dropped
  too, with that stream's later ones, so it cannot keep the runtime from stopping the
  turn or handing over its end. What the process reads of a stream it dropped changes
  to (`state/1`, `read/2`, `get/3`, a transaction) has them, so it goes on as if they
  were recorded, until `forget_unrecorded/0`.
  """
  def unrecorded(stream_id, fun) do
    previous = Process.put(:hal_c2_unrecorded_stream, stream_id)

    try do
      fun.()
    after
      if previous,
        do: Process.put(:hal_c2_unrecorded_stream, previous),
        else: Process.delete(:hal_c2_unrecorded_stream)
    end
  end

  @doc """
  Drops this process's changes to `stream_id` too, as those the store refused are
  (`unrecorded/2`), when its changes to `with` are dropped: for what one stream says of
  another's work, which means nothing recorded alone (a subagent resumed in `with`, at
  work in its own thread).
  """
  def unrecorded_with(stream_id, with) do
    if unrecorded?(with) do
      none = %{entities: %{}, ends: MapSet.new()}
      Process.put(:hal_c2_dropped, Map.put_new(dropped(), stream_id, none))
    end

    :ok
  end

  @doc """
  The turn items, nodes and subagents of `stream_id` that this process's dropped
  changes ended, as `{kind, id}`, forgotten as they are taken: what a runtime whose
  turn went unrecorded ended of its work, as against what it keeps running
  (`HalC2.Orchestration.TurnWriter.abandon/5`'s `ended:`).
  """
  def take_unrecorded_ends(stream_id) do
    case dropped() do
      %{^stream_id => %{ends: ends} = stream} ->
        Process.put(
          :hal_c2_dropped,
          Map.put(dropped(), stream_id, %{stream | ends: MapSet.new()})
        )

        ends

      _ ->
        MapSet.new()
    end
  end

  @doc "Forgets the changes this process dropped (`unrecorded/2`), its turn over."
  def forget_unrecorded do
    Process.delete(:hal_c2_dropped)
    :ok
  end

  defp unrecorded?(stream_id),
    do:
      Process.get(:hal_c2_unrecorded_stream) == stream_id or
        (dry?() and is_map_key(dropped(), stream_id))

  defp dry?, do: Process.get(:hal_c2_unrecorded_stream) != nil

  defp refused(stream_id, error, dropped) do
    Logger.warning("dropped changes to #{stream_id} the store refused: #{error.message}")
    dropped.()
  end

  @ends ~w(completed failed interrupted cancelled)

  defp dropped, do: Process.get(:hal_c2_dropped, %{})

  # Keeps what `changes` make of the entities they change, decided against `state`,
  # and the work they end (`take_unrecorded_ends/1`).
  defp drop(stream_id, state, changes) do
    %{entities: entities, ends: ends} =
      Map.get(dropped(), stream_id, %{entities: %{}, ends: MapSet.new()})

    {entities, ends} =
      for change <- changes, is_tuple(change), reduce: {entities, ends} do
        {entities, ends} ->
          {kind, id, patch} = {elem(change, 0), elem(change, 1), elem(change, 2)}

          before =
            case entities do
              %{{^kind, ^id} => entity} -> entity
              _ -> StreamState.fetch(state, kind, id)
            end

          ends =
            case patch do
              %{"s" => %{"status" => status}}
              when kind in ~w(turn-item node subagent) and status in @ends ->
                MapSet.put(ends, {kind, id})

              _ ->
                ends
            end

          {Map.put(entities, {kind, id}, Patch.apply(before, patch)), ends}
      end

    Process.put(:hal_c2_dropped, Map.put(dropped(), stream_id, %{entities: entities, ends: ends}))
  end

  # The stream as this process left it: with the changes it dropped. What they
  # change is brought back from cold storage first, so its cold row is stale and a
  # deletion hides it from the reads that go through to the cold rows.
  defp with_dropped(state, stream_id) do
    case dry?() and dropped() do
      %{^stream_id => %{entities: dropped}} ->
        state = StreamState.promote(state, Map.keys(dropped))

        Enum.reduce(dropped, state, fn
          {{kind, id}, nil}, state ->
            update_in(
              state.entities,
              &Map.update(&1, kind, %{}, fn by_id -> Map.delete(by_id, id) end)
            )

          {{kind, id}, entity}, state ->
            update_in(
              state.entities,
              &Map.update(&1, kind, %{id => entity}, fn by_id -> Map.put(by_id, id, entity) end)
            )
        end)

      _ ->
        state
    end
  end

  @doc """
  The stream's current state, started if needed. What walks its cold rows (a whole
  thread's rows, a kind's entities, the changes since an offset) takes `read/2`.
  """
  def state(stream_id),
    do: stream_id |> with_server(&Server.state/1) |> with_dropped(stream_id)

  @doc """
  Runs `fun` with the stream's current state, started if needed, its cold rows read
  as they were when the state was taken however the stream moves on
  (`HalC2.StreamState.read/2`). `fun` returns nothing that still reads them.
  """
  @spec read(String.t(), (StreamState.t() -> result)) :: result when result: term
  def read(stream_id, fun),
    do:
      stream_id
      |> with_server(&Server.read/1)
      |> StreamState.read(&fun.(with_dropped(&1, stream_id)))

  @doc "See `HalC2.Streams.Server.sequence/1`."
  def sequence(stream_id), do: with_server(stream_id, &Server.sequence/1)

  @doc "See `HalC2.Streams.Server.get/3`."
  def get(stream_id, kind, id) do
    case dry?() and dropped() do
      %{^stream_id => %{entities: %{{^kind, ^id} => entity}}} -> entity
      _ -> with_server(stream_id, &Server.get(&1, kind, id))
    end
  end

  @doc "See `HalC2.Streams.Server.flush_shell/1`."
  def flush_shell(stream_id), do: with_server(stream_id, &Server.flush_shell/1)

  @doc "See `HalC2.Streams.Server.remake_shell/1`."
  def remake_shell(stream_id), do: with_server(stream_id, &Server.remake_shell/1)

  @doc "Commits changes to a stream and fans them out to its subscribers."
  @spec commit(String.t(), HalC2.Store.stream_kind(), [HalC2.Store.change()]) ::
          {:ok, non_neg_integer}
  def commit(stream_id, stream_kind, changes) do
    if unrecorded?(stream_id) do
      drop(stream_id, state(stream_id), changes)
      {:ok, sequence(stream_id)}
    else
      with_server(stream_id, fn server ->
        carry(stream_id, &Server.commit(server, stream_kind, changes, &1))
      end)
    end
  rescue
    error in HalC2.Streams.Unrecorded ->
      if dry?(),
        do:
          refused(stream_id, error, fn ->
            drop(stream_id, state(stream_id), changes)
            {:ok, sequence(stream_id)}
          end),
        else: reraise(error, __STACKTRACE__)
  end

  @doc """
  Runs `fun` with a command's receipt waiting for this process's first commit to
  `stream_id` (any stream, given `nil`) that writes something, which records it in
  the same transaction (`HalC2.Store.append/4`). Returns `fun`'s result and whether
  a commit carried the receipt. A commit that finds a receipt under `key` already
  throws `{:hal_c2_receipt_taken, receipt}` out of `fun`, its changes unwritten.
  """
  @spec with_receipt(String.t() | nil, String.t(), String.t(), (-> result)) :: {result, boolean}
        when result: term
  def with_receipt(stream_id, key, value, fun) do
    outer = Process.put(@receipt, {stream_id, key, value})

    try do
      result = fun.()
      {result, Process.get(@receipt) == :carried}
    after
      restore(@receipt, outer)
    end
  end

  @doc "Runs `fun` with this process's waiting receipt (`with_receipt/4`) kept from its commits."
  def without_receipt(fun) do
    outer = Process.delete(@receipt)

    try do
      fun.()
    after
      restore(@receipt, outer)
    end
  end

  defp restore(key, nil), do: Process.delete(key)
  defp restore(key, value), do: Process.put(key, value)

  # The commit `call` makes carries the receipt waiting for this stream, if any.
  defp carry(stream_id, call) do
    case Process.get(@receipt) do
      {target, key, value} when target in [nil, stream_id] ->
        {result, carried?} = call.({key, value})
        if carried?, do: Process.put(@receipt, :carried)
        result

      _ ->
        call.(nil) |> elem(0)
    end
  end
end
