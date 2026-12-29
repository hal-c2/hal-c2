defmodule HalC2.StorePropTest do
  @moduledoc """
  `HalC2.Store` against a model of the event log: a list of events per stream, the
  snapshots, sidebar rows, indexed messages and meta values last put (and not deleted;
  a batch of meta changes lands whole or, when one cannot be written, not at all),
  the store's id,
  and the next `seq`. Commands append batches (some of which fail and must leave no
  trace), read streams back in every way the MC reads them, put the derived rows,
  search the indexed messages, hold an append up at a store too slow to take it (it
  waits, however long, and lands once), index messages with and without saying what of the
  log they are, in any order and some refused (what is left to read of each thread is what
  no batch in order brought), write what an older MC does, damage a stored event's patch
  behind the store's back (it reads back as the void patch, changing nothing, and the
  rest of its stream as it was), and restart the store, which must lose nothing it
  acknowledged, nor when it comes back in an older format and is ended between any two of
  its migrations: the next open runs the ones left and no other. The time the store reports busy (`Store.busy_ms/0`)
  never goes back, never grows faster than the clock, and counts a write the store is
  still in, read while a write is held in it. `HalC2.StoreParallelPropTest` runs the same model with concurrent
  appenders and readers, and `HalC2.StoreRestartPropTest` with concurrent writers and
  restarts, both with every write counted slow, so each waits the way a write to a
  slow store does.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  import HalC2.Prop.Generators
  import HalC2.Prop.PatchGenerators, only: [damaged_patch: 0]

  alias HalC2.Store
  alias HalC2.Test.HeldMigrations

  # What an older release's store has not, and this one's open makes again: three migrations.
  @older """
  DROP INDEX events_shell;
  DROP INDEX messages_typed;
  DROP TRIGGER messages_refold;
  DROP INDEX messages_unfolded;
  ALTER TABLE messages DROP COLUMN folded;
  """

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  property "the store reads back exactly what it acknowledged",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("store")
            HalC2.Prop.start_services([{Store, path: Store.home_path()}])
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ------------------------------------------------------------------

  # streams: id => %{kind: "thread" | "project", events: [event] oldest first}
  # shell: id => {kind, row, the seq it was made at}
  # messages: stream id => %{message id => {role, text, created_at, typed?}}, typed? nil
  # on one only an older MC wrote.
  # searched: stream id => how far into its log it is indexed, nil for what this version
  # has not read or an older MC wrote over.
  # unfolded: {stream id, message id} => the folded text the store holds for a message
  # when it is not its text's (nil for none): an older MC's writes, until a restart
  # fills them from the text.
  # hidden: the {stream id, message id} of the messages search passes over.
  # clock numbers message creation times, which search orders by.
  def initial_state,
    do: %{
      seq: 0,
      streams: %{},
      snapshots: %{},
      meta: %{},
      shell: %{},
      messages: %{},
      searched: %{},
      unfolded: %{},
      hidden: MapSet.new(),
      clock: 0,
      store_id: nil,
      busy: nil
    }

  def command(state), do: commands_for(state, :sequential)

  @doc """
  The commands a state allows. Concurrent callers (`:parallel`) leave out the one that
  stops the store; concurrent callers around restarts (`:restarting`, which restarts the
  store itself) leave out the calls that rightly fail while no store runs: a cast to it,
  asking it for its id, and resolving its file through it (`Store.path/0`).
  """
  def commands_for(state, mode) do
    frequency(
      [
        {6, {:call, __MODULE__, :append, [batches(state), at()]}},
        {1,
         {:call, __MODULE__, :append_failing,
          [batches(state), oneof([:first, :last]), stream_id(), unwritable()]}},
        {2, {:call, __MODULE__, :put_meta, [meta_key(), utf8()]}},
        {1, {:call, __MODULE__, :delete_meta, [meta_key()]}},
        {1,
         {:call, __MODULE__, :change_metas,
          [resize(4, list({meta_key(), oneof([utf8(), nil])})), oneof([:none, :first, :last])]}},
        {1, {:call, __MODULE__, :meta, [meta_key()]}},
        {1, {:call, __MODULE__, :metas, [oneof(["k", "p.", "p", "p.\u{10FFFF}"])]}},
        {2, {:call, __MODULE__, :stream_tail, [stream_id()]}},
        {1, {:call, __MODULE__, :streams_present, [resize(4, list(stream_id()))]}},
        {1, {:call, __MODULE__, :list_streams, []}},
        {1, {:call, __MODULE__, :checkpoint, []}},
        {4, {:call, __MODULE__, :reduce_stream, [stream_id(), after_seq(state), read_opts()]}},
        {2,
         {:call, __MODULE__, :put_snapshot,
          [stream_id(), integer(0, max(state.seq, 1)), json_value()]}},
        {1, {:call, __MODULE__, :get_snapshot, [stream_id()]}},
        {2,
         {:call, __MODULE__, :put_shell,
          [stream_id(), integer(0, max(state.seq, 1)), oneof(["thread", "project"]), entity()]}},
        {1, {:call, __MODULE__, :list_shell, []}},
        {2, {:call, __MODULE__, :stale_shell, []}},
        {3, {:call, __MODULE__, :search_messages, [needle(), integer(1, 6)]}},
        {2, {:call, __MODULE__, :typed_messages_since, []}},
        {2, {:call, __MODULE__, :unread_threads, []}}
      ] ++
        if(mode == :restarting,
          do: [],
          else:
            [
              {1, {:call, __MODULE__, :store_id, []}},
              {1, {:call, __MODULE__, :store_path, []}},
              {5,
               {:call, __MODULE__, :index_messages,
                [stream_id(), messages(), indexed_range(state), state.clock]}},
              {1,
               {:call, __MODULE__, :refused_messages,
                [stream_id(), messages(), indexed_range(state), state.clock]}}
            ] ++ refolded(state)
        ) ++
        if(mode == :sequential,
          do: [
            {1, {:call, __MODULE__, :restart, []}},
            {1, {:call, __MODULE__, :migrations_cut_short, [integer(0, 2)]}},
            {1, {:call, __MODULE__, :busy, []}},
            {1, {:call, __MODULE__, :held_busy, [batches(state), at()]}},
            {1, {:call, __MODULE__, :stalled_append, [batches(state), at()]}},
            {1, {:call, __MODULE__, :locked_append, [batches(state), at()]}},
            {1, {:call, __MODULE__, :briefly_locked_append, [batches(state), at()]}},
            {1,
             {:call, __MODULE__, :locked_put_snapshot,
              [stream_id(), integer(0, max(state.seq, 1)), json_value()]}},
            {1, {:call, __MODULE__, :locked_put_cold, [stream_id(), boolean()]}},
            {3,
             {:call, __MODULE__, :disk_refuses,
              [
                oneof([:full, :read_only]),
                oneof([:put_meta, :delete_meta, :put_receipt, :reclaim, :append, :drop]),
                meta_key(),
                stream_id()
              ]}},
            {1,
             {:call, __MODULE__, :locked_put_shell,
              [stream_id(), integer(0, max(state.seq, 1)), oneof(["thread", "project"]), entity()]}},
            {1,
             {:call, __MODULE__, :older_mc_indexes,
              [stream_id(), oneof(["m1", "m2", "m3"]), text(), state.clock]}},
            {1,
             {:call, __MODULE__, :older_mc_replaces,
              [stream_id(), oneof(["m1", "m2", "m3"]), text(), state.clock]}},
            {1, {:call, __MODULE__, :older_mc_creates, [stream_id()]}},
            {1, {:call, __MODULE__, :read?, []}},
            {3, {:call, __MODULE__, :corrupt, [integer(1, max(state.seq, 1)), damage()]}}
          ],
          else: []
        )
    )
  end

  # A change the store refuses: a value that is no JSON, or an object that is no patch.
  defp unwritable, do: oneof([{:not_json}, damaged_patch()])

  # A stream keeps the kind it was created with, so a batch names a new stream's kind
  # and repeats an existing one's.
  defp batches(state) do
    resize(
      4,
      list(
        let {id, kind, changes} <-
              {stream_id(), oneof([:thread, :project]), resize(6, list(change()))} do
          case state.streams do
            %{^id => %{kind: existing}} -> {String.to_existing_atom(existing), id, changes}
            _ -> {kind, id, changes}
          end
        end
      )
    )
  end

  defp change do
    oneof([
      {entity_kind(), entity_id(), patch()},
      {entity_kind(), entity_id(), patch(), at()}
    ])
  end

  defp at, do: integer(1_700_000_000_000, 1_800_000_000_000)

  # Keys that share prefixes, down to the last code point.
  defp meta_key, do: oneof(["k1", "k2", "p.1", "p.2", "p_3", "p.\u{10FFFF}x", "p/"])
  defp after_seq(state), do: oneof([0, integer(0, state.seq + 1)])

  defp read_opts do
    oneof([
      [],
      [limit: integer(0, 5)],
      [kinds: list(entity_kind())],
      [limit: integer(1, 5), kinds: list(entity_kind())]
    ])
  end

  # Texts are built from words that exercise LIKE's wildcards and escape, and mixed case.
  @words ["alpha", "Beta", "a%b", "c_d", "bang!", " ", "Éclair", "naïve", "don’t", "ОШИБКА"]
  defp messages do
    resize(
      3,
      list(
        oneof([
          {oneof(["m1", "m2", "m3"]), oneof(["user", "assistant"]), text(), boolean()},
          {oneof(["m1", "m2", "m3"]), :hidden, boolean()},
          {oneof(["m1", "m2", "m3"]), :deleted}
        ])
      )
    )
  end

  # What of the log a batch says it is, from anywhere in it, or that it is all of a stream.
  defp indexed_range(state) do
    let [a <- integer(0, state.seq), b <- integer(0, state.seq)] do
      oneof([nil, {min(a, b), max(a, b)}, {0, max(a, b)}, {nil, a}])
    end
  end

  # An indexed message again, its text changed only in case or accents: the MC's own
  # write keeps it findable (#2505).
  defp refolded(state) do
    case for {id, messages} <- state.messages, {mid, row} <- messages, do: {id, mid, row} do
      [] ->
        []

      rows ->
        [
          {5,
           let [
             {id, mid, {role, text, _, typed?}} <- oneof(rows),
             variant <- oneof([:upcase, :downcase, :accented])
           ] do
             {:call, __MODULE__, :index_messages,
              [id, [{mid, role, respelled(variant, text), typed? == true}], nil, state.clock]}
           end}
        ]
    end
  end

  @accents %{"e" => "é", "E" => "É", "i" => "ï", "a" => "à"}
  defp respelled(:upcase, text), do: String.upcase(text)
  defp respelled(:downcase, text), do: String.downcase(text)
  defp respelled(:accented, text), do: String.replace(text, Map.keys(@accents), &@accents[&1])

  defp text, do: let(words <- resize(3, list(oneof(@words))), do: Enum.join(words))

  defp needle,
    do:
      oneof([
        "alpha",
        "beta",
        "BETA",
        "a%b",
        "c_d",
        "d!",
        "a",
        " ",
        "x",
        "eclair",
        "ÉCLAIR",
        "naive",
        "don't",
        "ошибка"
      ])

  def precondition(state, {:call, _, :corrupt, [seq, _damage]}), do: seq <= state.seq
  def precondition(_state, _call), do: true

  def next_state(state, result, {:call, mod, call, args})
      when call in [:stalled_append, :briefly_locked_append],
      do: next_state(state, result, {:call, mod, :append, args})

  # The busy time read last, held opaquely: the result of `busy/0` or `held_busy/2`.
  def next_state(state, result, {:call, _, :busy, []}), do: %{state | busy: result}

  def next_state(state, result, {:call, mod, :held_busy, args}),
    do: %{next_state(state, result, {:call, mod, :append, args}) | busy: result}

  def next_state(state, _result, {:call, _, :append, [batches, at]}) do
    Enum.reduce(batches, state, fn {kind, id, changes}, state ->
      stream = Map.get(state.streams, id, %{kind: Atom.to_string(kind), events: []})

      {events, seq} =
        Enum.map_reduce(changes, state.seq, fn change, seq ->
          {kind, entity, patch, at} = with_time(change, at)
          {%{seq: seq + 1, kind: kind, entity: entity, patch: patch, at: at}, seq + 1}
        end)

      # The store creates a stream on first use, even for an empty batch.
      stream = %{stream | events: stream.events ++ events}

      %{
        state
        | seq: seq,
          streams: Map.put(state.streams, id, stream),
          searched: Map.put_new(state.searched, id, 0)
      }
    end)
  end

  # Derived rows are only kept for streams that have events or were appended to.
  def next_state(state, _result, {:call, _, :put_snapshot, [id, seq, value]}),
    do: if(known?(state, id), do: put_in(state.snapshots[id], {seq, value}), else: state)

  def next_state(state, _result, {:call, _, :put_shell, [id, seq, kind, row]}),
    do: if(known?(state, id), do: put_in(state.shell[id], {kind, row, seq}), else: state)

  # All of a stream replaces what was indexed of it. How far it is indexed follows a batch
  # only from where it is.
  def next_state(state, result, {:call, mod, :index_messages, [id, messages, {nil, to}, clock]}) do
    state =
      if known?(state, id),
        do: %{
          state
          | messages: Map.delete(state.messages, id),
            hidden: MapSet.reject(state.hidden, &(elem(&1, 0) == id)),
            searched: Map.put(state.searched, id, to)
        },
        else: state

    next_state(state, result, {:call, mod, :index_messages, [id, messages, nil, clock]})
  end

  def next_state(state, result, {:call, mod, :index_messages, [id, messages, {from, to}, clock]}) do
    at = state.searched[id]
    state = if at != nil and at >= from, do: put_in(state.searched[id], to), else: state
    next_state(state, result, {:call, mod, :index_messages, [id, messages, nil, clock]})
  end

  def next_state(state, _result, {:call, _, :index_messages, [id, messages, nil, clock]}) do
    if known?(state, id) do
      {indexed, unfolded, hidden} =
        messages
        |> Enum.with_index(clock)
        |> Enum.reduce({Map.get(state.messages, id, %{}), state.unfolded, state.hidden}, fn
          {{mid, :deleted}, _n}, {acc, unfolded, hidden} ->
            {Map.delete(acc, mid), unfolded, hidden}

          {{mid, :hidden, hidden?}, _n}, {acc, unfolded, hidden} ->
            change = if hidden?, do: &MapSet.put/2, else: &MapSet.delete/2
            {acc, unfolded, if(acc[mid], do: change.(hidden, {id, mid}), else: hidden)}

          {{mid, role, text, typed?}, n}, {acc, unfolded, hidden} ->
            {Map.put(acc, mid, {role, text, created_at(n, id, mid), typed?}),
             Map.delete(unfolded, {id, mid}), MapSet.delete(hidden, {id, mid})}
        end)

      %{
        state
        | messages: Map.put(state.messages, id, indexed),
          unfolded: unfolded,
          hidden: hidden,
          clock: clock + length(messages)
      }
    else
      %{state | clock: clock + length(messages)}
    end
  end

  # An older MC's row says nothing of whether it is hidden, so its thread is read again.
  def next_state(state, _result, {:call, _, :older_mc_replaces, [id, mid, text, clock]}) do
    indexed = {:call, __MODULE__, :index_messages, [id, [{mid, "user", text, true}], nil, clock]}
    unread(next_state(state, :ok, indexed), id)
  end

  # One older still upserts, and does not name `typed`: what a row said of it stays.
  def next_state(state, _result, {:call, _, :older_mc_indexes, [id, mid, text, clock]}) do
    state = %{state | clock: clock + 1}

    if known?(state, id) do
      messages = Map.get(state.messages, id, %{})

      typed? =
        case messages do
          %{^mid => {_, _, _, typed?}} -> typed?
          _ -> nil
        end

      row = {"user", text, created_at(clock, id, mid), typed?}

      # It names no folded text: a new row has none, and a changed one has the trigger
      # clear what it had.
      unfolded =
        case messages do
          %{^mid => {_, ^text, _, _}} -> state.unfolded
          _ -> Map.put(state.unfolded, {id, mid}, nil)
        end

      hidden = if messages[mid], do: state.hidden, else: MapSet.delete(state.hidden, {id, mid})

      unread(
        %{
          state
          | messages: Map.put(state.messages, id, Map.put(messages, mid, row)),
            unfolded: unfolded,
            hidden: hidden
        },
        id
      )
    else
      state
    end
  end

  # An older MC leaves out how far a stream it makes is indexed.
  def next_state(state, _result, {:call, _, :older_mc_creates, [id]}) do
    if known?(state, id),
      do: state,
      else: unread(put_in(state.streams[id], %{kind: "thread", events: []}), id)
  end

  # Opening the store fills every folded text it lacks.
  def next_state(state, _result, {:call, _, :restart, []}), do: %{state | unfolded: %{}}

  def next_state(state, _result, {:call, _, :migrations_cut_short, [_ran]}),
    do: %{state | unfolded: %{}}

  # A patch the store cannot read is read as the void patch (`HalC2.StreamState.void?/1`),
  # and says so.
  def next_state(state, _result, {:call, _, :corrupt, [seq, _damage]}) do
    void = fn %{seq: at} = event ->
      if at == seq, do: Map.merge(event, %{patch: %{"s" => nil}, damaged: true}), else: event
    end

    %{
      state
      | streams:
          Map.new(state.streams, fn {id, s} -> {id, %{s | events: Enum.map(s.events, void)}} end)
    }
  end

  def next_state(state, _result, {:call, _, :put_meta, [key, value]}),
    do: put_in(state.meta[key], value)

  def next_state(state, _result, {:call, _, :delete_meta, [key]}),
    do: %{state | meta: Map.delete(state.meta, key)}

  # A batch with a change the store cannot write leaves no trace.
  def next_state(state, _result, {:call, _, :change_metas, [changes, :none]}) do
    meta =
      Enum.reduce(changes, state.meta, fn
        {key, nil}, meta -> Map.delete(meta, key)
        {key, value}, meta -> Map.put(meta, key, value)
      end)

    %{state | meta: meta}
  end

  def next_state(%{store_id: nil} = state, result, {:call, _, :store_id, []}),
    do: %{state | store_id: result}

  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, mod, :stalled_append, args}, result),
    do: postcondition(state, {:call, mod, :append, args}, result)

  def postcondition(state, {:call, _, :busy, []}, read), do: busy_since?(state.busy, read)

  # Read while the store was in the write, the busy time has the write's time so far.
  def postcondition(state, {:call, mod, :held_busy, args}, {result, held_at, read}) do
    {read_from, busy, _} = read

    postcondition(state, {:call, mod, :append, args}, result) and
      busy_since?(state.busy, read) and busy - busy_of(state.busy) >= read_from - held_at
  end

  def postcondition(state, {:call, _, :append, [batches, _]}, result) do
    written = batches |> Enum.map(fn {_, _, changes} -> length(changes) end) |> Enum.sum()
    # The last seq written, or the end of the log when nothing was.
    result == {:ok, state.seq + written}
  end

  # A lock held past one try's wait is waited out: the store tries again, once the
  # other writer lets go, and the append lands as any other does.
  def postcondition(state, {:call, mod, :briefly_locked_append, args}, {result, retried}),
    do: retried == 1 and postcondition(state, {:call, mod, :append, args}, result)

  def postcondition(_state, {:call, _, :append_failing, _}, result),
    do: match?({:error, _}, result)

  # Locked out past its bounded retries, the store answers instead of
  # crashing, and writes nothing (`next_state` leaves the model as it was).
  def postcondition(_state, {:call, _, :migrations_cut_short, [ran]}, {pending, left, last}),
    do: length(pending) == 3 and left == Enum.drop(pending, ran) and last == []

  def postcondition(_state, {:call, _, :locked_append, _}, result),
    do: result == {:error, "database is locked"}

  def postcondition(state, {:call, _, call, [id | _]}, result)
      when call in [:locked_put_snapshot, :locked_put_cold, :locked_put_shell] do
    expected =
      if known?(state, id), do: {:error, "database is locked"}, else: {:error, :unknown_stream}

    result == expected
  end

  def postcondition(state, {:call, _, :reduce_stream, [id, after_seq, opts]}, result) do
    kinds = opts[:kinds]

    expected =
      state.streams
      |> Map.get(id, %{events: []})
      |> Map.fetch!(:events)
      |> Enum.filter(&(&1.seq > after_seq and (kinds == nil or &1.kind in kinds)))
      |> then(&if(opts[:limit], do: Enum.take(&1, opts[:limit]), else: &1))
      |> Enum.map(&%{&1 | patch: json_roundtrip(&1.patch)})

    result == expected
  end

  def postcondition(state, {:call, _, :get_snapshot, [id]}, result),
    do: result == state.snapshots[id]

  def postcondition(state, {:call, _, :put_snapshot, [id | _]}, result),
    do: result == if(known?(state, id), do: :ok, else: {:error, :unknown_stream})

  def postcondition(state, {:call, _, :put_shell, [id | _]}, result),
    do: result == if(known?(state, id), do: :ok, else: {:error, :unknown_stream})

  def postcondition(state, {:call, _, :list_shell, []}, result) do
    expected =
      for {id, {kind, row, _seq}} <- state.shell, do: {id, kind, json_roundtrip(row)}

    Enum.sort(result) == Enum.sort(expected)
  end

  # The rows a boot after a crash makes again: those older than their stream's last event,
  # and those of streams that have events and no row.
  def postcondition(state, {:call, _, :stale_shell, []}, {behind, missing}) do
    last = for {id, %{events: [_ | _] = events}} <- state.streams, do: {id, List.last(events).seq}

    Enum.sort(missing) == for({id, _} <- Enum.sort(last), state.shell[id] == nil, do: id) and
      Enum.sort(behind) ==
        for({id, seq} <- Enum.sort(last), {_, _, at} <- [state.shell[id]], at < seq, do: id)
  end

  # Search finds exactly the indexed texts not hidden that contain the needle, newest
  # first, whatever their case, accents or apostrophes.
  def postcondition(state, {:call, _, :search_messages, [needle, limit]}, result) do
    needle = HalC2.TextFold.fold(needle)

    expected =
      for {id, messages} <- state.messages,
          {mid, {role, text, created_at, _typed?}} <- messages,
          not MapSet.member?(state.hidden, {id, mid}),
          folded = Map.get(state.unfolded, {id, mid}, HalC2.TextFold.fold(text)),
          folded != nil and String.contains?(folded, needle),
          do: {id, mid, role, text, created_at}

    result == expected |> Enum.sort_by(&elem(&1, 4), :desc) |> Enum.take(limit)
  end

  # A count holds what was typed and not deleted since, whatever else was indexed.
  def postcondition(state, {:call, _, :typed_messages_since, []}, result) do
    expected =
      for {id, messages} <- state.messages,
          {_, {_role, _text, created_at, true}} <- messages,
          reduce: %{} do
        counts -> Map.update(counts, {id, String.slice(created_at, 0, 10)}, 1, &(&1 + 1))
      end

    Map.new(result, fn {id, day, count} -> {{id, day}, count} end) == expected and
      length(result) == map_size(expected)
  end

  # Left to read is a thread this version has not, and one with changes to messages past
  # how far it is indexed.
  def postcondition(state, {:call, _, :unread_threads, []}, result),
    do: Enum.sort(result) == Enum.sort(model_unread(state))

  def postcondition(state, {:call, _, :read?, []}, result),
    do: result == not Enum.any?(model_unread(state), &match?({_, nil}, &1))

  def postcondition(state, {:call, _, :meta, [key]}, result), do: result == state.meta[key]

  def postcondition(_state, {:call, _, :change_metas, [_, :none]}, result), do: result == :ok

  def postcondition(_state, {:call, _, :change_metas, _}, result),
    do: match?({:error, _}, result)

  # Refused, by the store that was running, in the words the user is told more by. A
  # stream the store does not know has no projections to drop.
  def postcondition(state, {:call, _, :disk_refuses, [disk, write, _, id]}, {answer, same?}) do
    if disk == :read_only and write == :drop and not known?(state, id),
      do: same? and answer == {:error, :unknown_stream},
      else: same? and match?({:error, _}, answer) and HalC2.StoreFailure.told(answer) != nil
  end

  def postcondition(state, {:call, _, :metas, [prefix]}, result),
    do: result == Map.filter(state.meta, fn {key, _} -> String.starts_with?(key, prefix) end)

  def postcondition(state, {:call, _, :stream_tail, [id]}, result) do
    events = Map.get(state.streams, id, %{events: []}).events

    last =
      with %{} = e <- List.last(events), do: {e.kind, e.entity, json_roundtrip(e.patch), e.at}

    result == {length(events), last}
  end

  def postcondition(state, {:call, _, :streams_present, [ids]}, result),
    do: result == MapSet.new(Enum.filter(ids, &known?(state, &1)))

  def postcondition(state, {:call, _, :store_id, []}, result) do
    if state.store_id,
      do: result == state.store_id,
      else: is_binary(result) and byte_size(result) == 16
  end

  # Resolved through the running store, unlike the reads above, so the model
  # keeps pinning that readers find the live store's file.
  def postcondition(_state, {:call, _, :store_path, []}, result),
    do: result == Store.home_path()

  def postcondition(_state, {:call, _, :checkpoint, []}, result) do
    # A checkpoint that finds another one running does nothing and says so.
    result == {:error, :busy} or
      match?({:ok, %{log: log, checkpointed: done}} when done in 0..log//1, result)
  end

  def postcondition(state, {:call, _, :list_streams, []}, result) do
    expected =
      for {id, stream} <- state.streams,
          do: %{
            id: id,
            kind: stream.kind,
            seq: stream.events |> Enum.map(& &1.seq) |> Enum.max(fn -> 0 end)
          }

    Enum.sort_by(result, & &1.id) == Enum.sort_by(expected, & &1.id)
  end

  def postcondition(_state, _call, result), do: result in [:ok, true]

  defp known?(state, id), do: Map.has_key?(state.streams, id)

  defp unread(state, id),
    do: if(known?(state, id), do: put_in(state.searched[id], nil), else: state)

  defp model_unread(state) do
    for {id, %{kind: "thread", events: events}} <- state.streams,
        {:ok, at} <- [Map.fetch(state.searched, id)],
        at == nil or
          Enum.any?(events, &(&1.seq > at and &1.kind in ["message", "turn-item", "run"])),
        do: {id, at}
  end

  defp with_time({kind, entity, patch}, at), do: {kind, entity, patch, at}
  defp with_time(change, _at), do: change

  # The log stores JSON: a patch comes back as its JSON reading.
  defp json_roundtrip(patch), do: patch |> JSON.encode!() |> JSON.decode!()

  # Distinct messages never share a time, even when concurrent calls start from the same
  # clock, so search has one order to be held to.
  defp created_at(n, stream_id, message_id),
    do: "2026-01-01T00:00:" <> String.pad_leading("#{n}", 8, "0") <> stream_id <> message_id

  # The busy time never goes back, and grows no faster than the clock between the two
  # reads: by no more than from the start of the last read to the end of this one.
  defp busy_since?(last, {_, busy, read_to}) do
    case last_read(last) do
      nil -> busy >= 0
      {last_from, last_busy, _} -> busy >= last_busy and busy - last_busy <= read_to - last_from
    end
  end

  defp busy_of(last), do: with({_, busy, _} <- last_read(last), do: busy, else: (nil -> 0))

  defp last_read({_result, _held_at, {_, _, _} = read}), do: read
  defp last_read(read), do: read

  # --- system under test --------------------------------------------------------

  # The store's busy time, with the clock read before and after it.
  def busy do
    from = System.monotonic_time(:millisecond)
    busy = Store.busy_ms()
    {from, busy, System.monotonic_time(:millisecond)}
  end

  # An append the store holds (its hook waits) while the busy time is read; answers the
  # append's result, when the store reached the hook, and the read. An append of no
  # changes has nothing to hold: it is read after.
  def held_busy(batches, at) do
    if Enum.all?(batches, fn {_, _, changes} -> changes == [] end) do
      result = append(batches, at)
      {from, _, _} = read = busy()
      {result, from, read}
    else
      held_busy(batches, at, self())
    end
  end

  defp held_busy(batches, at, test) do
    Application.put_env(:hal_c2, :store_hook, {__MODULE__, :hold_append, [test]})
    writer = Task.async(fn -> append(batches, at) end)

    {store, held_at} =
      receive do
        {:holding, store, held_at} -> {store, held_at}
      end

    Application.delete_env(:hal_c2, :store_hook)
    read = busy()
    send(store, :go)
    {Task.await(writer, :infinity), held_at, read}
  after
    Application.delete_env(:hal_c2, :store_hook)
  end

  # The store hook (`HalC2.Store`): holds the first change of the append, once.
  def hold_append(test, :append_change, _stream) do
    send(test, {:holding, self(), System.monotonic_time(:millisecond)})
    receive do: (:go -> :ok)
  end

  def hold_append(_test, _stage, _stream), do: :ok

  def append(batches, at), do: Store.append(Store, batches, at)

  # An append the store does not take until it has waited past its slow threshold
  # (none here): it keeps waiting rather than giving up, and lands once (hal-c2/hal-c2#644).
  def stalled_append(batches, at) do
    Application.put_env(:hal_c2, :store_slow_write_ms, 0)
    store = Process.whereis(Store)
    :ok = :sys.suspend(store)
    :erlang.trace(store, true, [:receive])
    writer = Task.async(fn -> append(batches, at) end)
    writer_pid = writer.pid

    receive do
      {:trace, ^store, :receive, {:"$gen_call", {^writer_pid, _}, _}} -> :ok
    end

    :erlang.trace(store, false, [:receive])
    flush_traces(store)
    :ok = :sys.resume(store)
    Task.await(writer, :infinity)
  after
    Application.delete_env(:hal_c2, :store_slow_write_ms)
  end

  # Writes while another connection holds the write lock past the store's
  # bounded retries. The wait inside SQLite is cut to 10 ms a try so retries
  # exhaust promptly instead of after the production 5 s each (hal-c2/hal-c2#1047).
  def locked_append(batches, at), do: under_lock(fn -> append(batches, at) end)

  def locked_put_snapshot(id, seq, value), do: under_lock(fn -> put_snapshot(id, seq, value) end)

  # Another writer holds the lock past the store's first try and lets go as the store
  # says it will try again (`HalC2.Test.StoreLock`). Answers the append's result and
  # how many retries the store logged.
  def briefly_locked_append(batches, at) do
    lock = HalC2.Test.StoreLock.hold_once(Store, Store.home_path())

    try do
      result = append(batches, at)
      {result, count_retries(lock.ref, 0)}
    after
      HalC2.Test.StoreLock.release(lock)
    end
  end

  defp count_retries(ref, n) do
    receive do
      {:store_retried, ^ref} -> count_retries(ref, n + 1)
    after
      0 -> n
    end
  end

  def locked_put_cold(id, reset?) do
    rows = [{"turn-item", "locked-i", "r0", 0, 1, %{"id" => "locked-i"}}]
    under_lock(fn -> Store.put_cold(Store, id, rows, reset?) end)
  end

  # A write while the disk takes no more, or takes no writes at all: what it answers,
  # and whether the store that answered is still the one running. A full disk still
  # takes a write that needs no new page, so there each write is too big for the file.
  def disk_refuses(disk, write, key, id) do
    store = Process.whereis(Store)
    {on, off} = disk_pragmas(disk)
    pragma(store, on)

    try do
      {refused_write(disk, write, key, id), Process.whereis(Store) == store}
    after
      if Process.whereis(Store) == store, do: pragma(store, off)
    end
  end

  defp disk_pragmas(:full), do: {"max_page_count = 1", "max_page_count = 1073741823"}
  defp disk_pragmas(:read_only), do: {"query_only = ON", "query_only = OFF"}

  defp refused_write(:full, :put_receipt, key, _id),
    do: Store.put_receipt(key <> "-receipt", oversized(), "provisional")

  defp refused_write(:full, :append, _key, id) do
    patch = %{"s" => %{"id" => "e1", "text" => oversized()}}
    Store.append([{:thread, id, [{"thread", "e1", patch}]}])
  end

  defp refused_write(:full, _write, key, _id), do: Store.put_meta(key, oversized())
  defp refused_write(:read_only, :put_meta, key, _id), do: Store.put_meta(key, "refused")
  defp refused_write(:read_only, :delete_meta, key, _id), do: Store.delete_meta(key)
  defp refused_write(:read_only, :reclaim, _key, _id), do: Store.reclaim(10)
  defp refused_write(:read_only, :drop, _key, id), do: Store.drop_projections(id)

  defp refused_write(:read_only, :put_receipt, key, _id),
    do: Store.put_receipt(key, "refused", "provisional")

  defp refused_write(:read_only, :append, _key, id),
    do: Store.append([{:thread, id, [{"thread", "e1", %{"s" => %{"id" => "e1"}}}]}])

  # Random, so that no compression makes it fit in the pages a model's few writes free.
  defp oversized, do: Base.encode64(:crypto.strong_rand_bytes(3_000_000))

  defp pragma(store, pragma) do
    :sys.replace_state(store, fn state ->
      :ok = Exqlite.Sqlite3.execute(state.db, "PRAGMA #{pragma}")
      state
    end)
  end

  def locked_put_shell(id, seq, kind, row),
    do: under_lock(fn -> put_shell(id, seq, kind, row) end)

  defp under_lock(fun) do
    store = Process.whereis(Store)
    busy_timeout(store, 10)
    parent = self()

    locker =
      spawn_link(fn ->
        {:ok, db} = Exqlite.Sqlite3.open(Store.home_path())
        :ok = Exqlite.Sqlite3.execute(db, "BEGIN IMMEDIATE")
        send(parent, {:locked, self()})

        receive do
          {:release, from} ->
            :ok = Exqlite.Sqlite3.execute(db, "ROLLBACK")
            Exqlite.Sqlite3.close(db)
            send(from, {:released, self()})
        end
      end)

    receive do: ({:locked, ^locker} -> :ok)

    try do
      fun.()
    after
      send(locker, {:release, self()})
      receive do: ({:released, ^locker} -> :ok)
      busy_timeout(store, 5000)
    end
  end

  defp busy_timeout(store, ms) do
    :sys.replace_state(store, fn state ->
      :ok = Exqlite.Sqlite3.execute(state.db, "PRAGMA busy_timeout = #{ms}")
      state
    end)
  end

  defp flush_traces(store) do
    receive do
      {:trace, ^store, _, _} -> flush_traces(store)
    after
      0 -> :ok
    end
  end

  # A batch the store cannot encode, before or after the others: the whole call rolls
  # back, including a stream it would have created.
  def append_failing(batches, where, stream_id, patch) do
    bad = {:thread, stream_id, [{"thread", "e1", patch}]}
    Store.append(if(where == :first, do: [bad | batches], else: batches ++ [bad]))
  end

  # Reads open the file the case started the store on (`Store.home_path/0`), which
  # needs no store running, so they also run while `HalC2.StoreRestartPropTest`
  # restarts it.
  def reduce_stream(id, after_seq, opts),
    do:
      Store.reduce_stream(Store.home_path(), id, after_seq, [], &[&1 | &2], opts)
      |> Enum.reverse()

  def put_snapshot(id, seq, value), do: Store.put_snapshot(id, seq, value)
  def get_snapshot(id), do: Store.get_snapshot(Store.home_path(), id)
  def put_shell(id, seq, kind, row), do: Store.put_shell(id, seq, {kind, row})
  def list_shell, do: Store.list_shell(Store.home_path())
  def stale_shell, do: Store.stale_shell(Store.home_path())

  # Indexing is a cast; a call to the store from the same process returns after it.
  def index_messages(id, messages, range, clock) do
    indexed =
      messages
      |> Enum.with_index(clock)
      |> Enum.map(fn
        {{mid, :deleted}, _n} -> {mid, :deleted}
        {{mid, :hidden, hidden?}, _n} -> {mid, :hidden, hidden?}
        {{mid, role, text, typed?}, n} -> {mid, role, text, created_at(n, id, mid), typed?}
      end)

    Store.index_messages(Store, id, indexed, range)
    _ = :sys.get_state(Store)
    :ok
  end

  # A batch whose last message the store cannot write: none of it lands.
  def refused_messages(id, messages, range, clock),
    do: index_messages(id, messages ++ [{"m1", "user", nil, true}], range, clock)

  def search_messages(needle, limit) do
    escaped = String.replace(HalC2.TextFold.fold(needle), ["!", "%", "_"], &("!" <> &1))
    Store.search_messages(Store.home_path(), "%" <> escaped <> "%", limit)
  end

  def typed_messages_since, do: Store.typed_messages_since(Store.home_path(), "2026")
  def unread_threads, do: Store.unread_threads(Store.home_path())

  def older_mc_indexes(id, mid, text, clock) do
    older_mc_writes(
      """
      INSERT INTO messages (stream, id, role, text, created_at)
      SELECT key, ?1, 'user', ?2, ?3 FROM streams WHERE id = ?4
      ON CONFLICT(stream, id) DO UPDATE SET
        role = excluded.role, text = excluded.text, created_at = excluded.created_at
      """,
      [mid, text, created_at(clock, id, mid), id]
    )
  end

  def older_mc_replaces(id, mid, text, clock) do
    older_mc_writes(
      """
      INSERT OR REPLACE INTO messages (stream, id, role, text, created_at, typed, folded)
      SELECT key, ?1, 'user', ?2, ?3, 1, ?5 FROM streams WHERE id = ?4
      """,
      [mid, text, created_at(clock, id, mid), id, HalC2.TextFold.fold(text)]
    )
  end

  def older_mc_creates(id),
    do: older_mc_writes("INSERT OR IGNORE INTO streams (kind, id) VALUES ('thread', ?1)", [id])

  # Another connection, as an older MC would be, writing what it writes.
  defp older_mc_writes(sql, args) do
    {:ok, db} = Exqlite.Sqlite3.open(Store.home_path())
    :ok = Exqlite.Sqlite3.execute(db, "PRAGMA busy_timeout = 5000")
    {:ok, stmt} = Exqlite.Sqlite3.prepare(db, sql)
    :ok = Exqlite.Sqlite3.bind(stmt, args)
    :done = Exqlite.Sqlite3.step(db, stmt)
    :ok = Exqlite.Sqlite3.release(db, stmt)
    :ok = Exqlite.Sqlite3.close(db)
  end

  def read?, do: HalC2.Search.read?()

  def put_meta(key, value), do: Store.put_meta(key, value)
  def meta(key), do: Store.meta(Store.home_path(), key)
  def delete_meta(key), do: Store.delete_meta(key)

  # `where` puts a change the store cannot write (a value that is no text) first or
  # last in the batch, or nowhere.
  def change_metas(changes, where) do
    bad = {"bad", {:not_text}}

    Store.change_metas(
      case where do
        :none -> changes
        :first -> [bad | changes]
        :last -> changes ++ [bad]
      end
    )
  end

  def metas(prefix), do: Store.metas(Store.home_path(), prefix)
  def stream_tail(id), do: Store.stream_tail(Store.home_path(), id)
  def streams_present(ids), do: Store.streams_present(Store.home_path(), ids)
  def list_streams, do: Store.list_streams(Store.home_path())
  def store_id, do: Store.id()
  def store_path, do: Store.path()
  def checkpoint, do: Store.checkpoint()

  # Stopping and starting again must keep everything acknowledged.
  def restart, do: HalC2.Prop.restart_service(Store)

  # The store of an older release opens, and its MC ends once `ran` of its migrations
  # have. What was pending before, after that, and after the open that follows.
  def migrations_cut_short(ran) do
    test = self()
    path = Store.home_path()

    HalC2.Prop.restart_service(Store, fn ->
      {:ok, db} = Exqlite.Sqlite3.open(path)
      :ok = Exqlite.Sqlite3.execute(db, @older)
      :ok = Exqlite.Sqlite3.close(db)
      pending = Store.pending_migrations(path)
      HeldMigrations.install(test)

      spawn(fn ->
        Process.flag(:trap_exit, true)
        Store.start_link(path: path)
      end)

      held =
        for _ <- 1..ran//1 do
          {store, _line} = HeldMigrations.next()
          HeldMigrations.go(store)
        end

      {store, _line} = HeldMigrations.next()
      HeldMigrations.cut(store)
      HeldMigrations.uninstall()
      send(test, {:cut_short, length(held), pending, Store.pending_migrations(path)})
    end)

    receive do
      {:cut_short, ^ran, pending, left} -> {pending, left, Store.pending_migrations(path)}
    end
  end

  # Stored patches no MC writes: torn JSON, JSON that is no object or an object no patch
  # is, and a compressed one whose bytes are not zstd or whose JSON is no patch.
  defp damage do
    oneof([
      oneof(["", "{\"s\":", "[1,2]", "42", "null", "\"s\"", :bad_zstd]),
      {oneof([:plain, :zstd]), oneof([[1], damaged_patch()])}
    ])
  end

  # Overwrites the patch of the event at `seq` from a connection of its own.
  def corrupt(seq, damage) do
    bytes =
      case damage do
        :bad_zstd -> {:blob, <<0, 1, 2, 3>>}
        {:plain, value} -> JSON.encode!(value)
        {:zstd, value} -> {:blob, IO.iodata_to_binary([0 | :zstd.compress(JSON.encode!(value))])}
        text -> text
      end

    {:ok, db} = Exqlite.Sqlite3.open(Store.home_path())

    try do
      :ok = Exqlite.Sqlite3.execute(db, "PRAGMA busy_timeout = 5000")
      {:ok, stmt} = Exqlite.Sqlite3.prepare(db, "UPDATE events SET patch = ?1 WHERE seq = ?2")
      :ok = Exqlite.Sqlite3.bind(stmt, [bytes, seq])
      :done = Exqlite.Sqlite3.step(db, stmt)
      :ok = Exqlite.Sqlite3.release(db, stmt)
    after
      Exqlite.Sqlite3.close(db)
    end
  end
end

defmodule HalC2.StoreParallelPropTest do
  @moduledoc """
  The store's model with concurrent callers: appenders, readers and the derived-row
  writers run at once, and some order of them must explain every result. Every write
  counts as slow, so each takes the wait a write to a slow store takes. The store is
  never restarted here, since a call to a stopped store is rightly an exit.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Store
  alias HalC2.StorePropTest, as: Model

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  property "concurrent callers see an order of the acknowledged writes",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall cmds <- parallel_commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("store-parallel")
            Application.put_env(:hal_c2, :store_slow_write_ms, 0)
            HalC2.Prop.start_services([{Store, path: Store.home_path()}])
            {sequential, parallel, result} = run_parallel_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            Application.delete_env(:hal_c2, :store_slow_write_ms)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, sequential, parallel, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defdelegate initial_state, to: Model
  defdelegate precondition(state, call), to: Model
  defdelegate next_state(state, result, call), to: Model
  defdelegate postcondition(state, call, result), to: Model

  def command(state), do: Model.commands_for(state, :parallel)
end

defmodule HalC2.StoreRestartPropTest do
  @moduledoc """
  The store's model with concurrent writers and readers while the store restarts: a
  write waits out a restart (hal-c2/hal-c2#399), so every write is acknowledged once
  and lands once, and some order of the calls explains every result. Every write
  counts as slow, so the restarts also catch writes in the wait a slow store takes.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Store
  alias HalC2.StorePropTest, as: Model

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  property "concurrent writes land once, however the store restarts among them",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall cmds <- parallel_commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("store-restart")
            Application.put_env(:hal_c2, :store_slow_write_ms, 0)
            sup = HalC2.Prop.start_services([{Store, path: Store.home_path()}])
            # The branches run in processes of their own, which do not have the case's
            # process dictionary.
            :persistent_term.put({__MODULE__, :services}, sup)
            {sequential, parallel, result} = run_parallel_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            Application.delete_env(:hal_c2, :store_slow_write_ms)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, sequential, parallel, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defdelegate initial_state, to: Model
  defdelegate precondition(state, call), to: Model
  defdelegate next_state(state, result, call), to: Model
  defdelegate postcondition(state, call, result), to: Model

  def command(state),
    do:
      frequency([
        {12, Model.commands_for(state, :restarting)},
        {1, {:call, __MODULE__, :restart, []}}
      ])

  # Stops the store and starts it again. Another branch may be restarting it too, and
  # have started it first.
  def restart do
    sup = :persistent_term.get({__MODULE__, :services})
    :ok = Supervisor.terminate_child(sup, Store)

    case Supervisor.restart_child(sup, Store) do
      {:ok, _} -> :ok
      {:error, :running} -> :ok
    end
  end
end
