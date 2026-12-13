defmodule HalC2.Streams.View do
  @moduledoc """
  What one client holds of a stream, and so what it is sent.

  A client names the entities it folds with `kinds`: a map from entity kind to the
  field values an entity of that kind must have, such as
  `%{"turn-item" => %{}, "message" => %{"role" => "user"}}`. Without one it holds
  every entity.

  A client may also hold only the end of a thread, a `window`. Turn items, messages
  and nodes belong to a run; the client holds those of runs whose ordinal is at
  least the window's `floor`, plus the few that belong to no run, and never those of
  a rolled-back run, which no timeline shows. A run waiting in the queue has not run
  yet, so it is held whatever its ordinal: a queue held for long keeps runs older
  than the window, and the composer lists them by their message. Every other kind
  (the thread, its runs, checkpoints, requests) is small and held whole. A `floor`
  of `nil` is a window that reaches the start of the thread.

  Whatever is left out here is never sent as an event either, so a client is never
  handed a patch to an entity it does not have. An entity that comes to be held
  (a field its kind is chosen by changed) is sent whole in place of the patch, and
  one that stops being held is deleted for the client. A run that moves in or out
  of the window (rolled back, or leaving or rejoining the queue below the floor)
  takes every item of the run with it.
  """

  alias HalC2.StreamState
  alias HalC2.Web.Wire

  @windowed ~w(turn-item message node)
  @tools ~w(command_execution file_change file_search web_search dynamic_tool)
  # The turn items whose earlier events in a commit the wire reads (`running_at/6`).
  @folded ~w(subagent dynamic_tool)

  @type kinds :: %{String.t() => %{String.t() => term}} | nil
  @type window :: %{floor: integer | nil} | nil
  @type t :: %{kinds: kinds, window: window}

  @doc "Whether the view holds this entity. A deleted entity (`nil`) passes by its kind."
  @spec holds?(t, StreamState.t(), String.t(), map | nil) :: boolean
  def holds?(view, stream, kind, entity),
    do: kind?(view.kinds, kind, entity) and in_window?(view.window, stream, kind, entity)

  defp kind?(nil, _kind, _entity), do: true

  defp kind?(kinds, kind, entity) do
    case kinds do
      %{^kind => where} -> entity == nil or Enum.all?(where, fn {k, v} -> entity[k] == v end)
      _ -> false
    end
  end

  defp in_window?(nil, _stream, _kind, _entity), do: true
  defp in_window?(_window, _stream, _kind, nil), do: true

  defp in_window?(%{floor: floor}, stream, kind, entity) when kind in @windowed do
    case StreamState.get(stream, "run")[entity["runId"]] do
      nil -> true
      %{"status" => "rolled_back"} -> false
      %{"status" => "queued"} -> true
      run -> floor == nil or ordinal(run) >= floor
    end
  end

  defp in_window?(_window, _stream, _kind, _entity), do: true

  @doc """
  The floor of a window over the newest runs that together hold at least `items`
  turn items: `nil` when that is every run.
  """
  @spec tail(StreamState.t(), pos_integer) :: integer | nil
  def tail(stream, items) do
    {_taken, floor} = take_runs(stream, nil, items)
    floor
  end

  @doc """
  The runs before `floor` that together hold at least `items` turn items, newest
  first, as `{run_ids, floor}` with the floor a window has once it holds them too.
  """
  @spec take_runs(StreamState.t(), integer | nil, pos_integer) :: {MapSet.t(), integer | nil}
  def take_runs(stream, before, items) do
    # The cold rows are counted only for a walk that reaches below the hot floor.
    hot = stream |> StreamState.get("turn-item") |> Enum.frequencies_by(&elem(&1, 1)["runId"])
    all = fn -> StreamState.item_counts(stream) end

    runs =
      for {id, run} <- StreamState.get(stream, "run"),
          run["status"] != "rolled_back",
          before == nil or ordinal(run) < before,
          do: {ordinal(run), id}

    runs = Enum.sort(runs, :desc)

    {taken, rest, _count, _counts} =
      Enum.reduce_while(runs, {[], runs, 0, {:hot, hot}}, fn {ordinal, id} = run,
                                                             {taken, [_ | rest], count, counts} ->
        counts =
          case counts do
            {:hot, _} -> if cold?(stream, ordinal), do: {:all, all.()}, else: counts
            all -> all
          end

        count = count + Map.get(elem(counts, 1), id, 0)
        acc = {[run | taken], rest, count, counts}
        if count >= items, do: {:halt, acc}, else: {:cont, acc}
      end)

    floor =
      case {taken, rest} do
        {[], _} -> nil
        {_, []} -> nil
        {[{ordinal, _} | _], _} -> ordinal
      end

    {MapSet.new(taken, &elem(&1, 1)), floor}
  end

  defp ordinal(run), do: run["ordinal"] || 0

  # Whether a run's entities may be in the cold table.
  defp cold?(%{floor: floor}, ordinal), do: floor != nil and ordinal < floor

  @doc """
  The view's rows as they go to the client, in creation order, lazily: a window
  reads the cold table only for its runs below the hot floor.
  """
  @spec rows(t, StreamState.t()) :: Enumerable.t({String.t(), String.t(), map})
  def rows(view, stream) do
    kinds = view.kinds && Map.keys(view.kinds)

    stream
    |> StreamState.rows(kinds: kinds, cold_runs: cold_runs(view, stream))
    |> Stream.filter(fn {kind, _id, entity} -> holds?(view, stream, kind, entity) end)
    |> Stream.map(fn {kind, id, entity} -> {kind, id, Wire.entity(kind, entity)} end)
  end

  @doc "The windowed rows of `runs` as they go to the client, in creation order."
  @spec page(t, StreamState.t(), MapSet.t()) :: Enumerable.t({String.t(), String.t(), map})
  def page(view, stream, runs) do
    for {kind, id, entity} <- StreamState.run_rows(stream, runs),
        kind?(view.kinds, kind, entity),
        do: {kind, id, Wire.entity(kind, entity)}
  end

  @doc """
  A commit's events as they go to the view's client, trimmed. `before` is the
  stream as it was before them, which says what the client held until now. An
  event that only reports a running tool call's progress is marked `progress: true`.
  """
  @spec events(t, StreamState.t(), StreamState.t(), [HalC2.Store.event()]) ::
          [HalC2.Store.event()]
  def events(view, stream, before, events) do
    {sent, {settled, _running}} =
      Enum.flat_map_reduce(events, {MapSet.new(), %{}}, fn event, {settled, running} = acc ->
        %{kind: kind, entity: id, patch: patch} = event
        was = StreamState.get(before, kind)[id]
        now = StreamState.get(stream, kind)[id]
        held? = was != nil and holds?(view, before, kind, was)
        holds? = now != nil and holds?(view, stream, kind, now)

        cond do
          StreamState.void?(event) or MapSet.member?(settled, {kind, id}) ->
            {[], acc}

          # Held all along, or made by this commit: its patches are all there is to say.
          holds? and (held? or was == nil) ->
            {at, running} = running_at(running, kind, id, was, now, patch)

            case Wire.patch(kind, patch, now["type"], at) do
              nil ->
                {[], {settled, running}}

              patch ->
                {[mark_progress(%{event | patch: patch}, kind, was, now)], {settled, running}}
            end

          holds? ->
            {[%{event | patch: replacement(kind, now)}],
             {MapSet.put(settled, {kind, id}), running}}

          held? ->
            {[%{event | patch: HalC2.Patch.delete()}], {MapSet.put(settled, {kind, id}), running}}

          true ->
            {[], acc}
        end
      end)

    sent ++ rolled(view, stream, before, events, settled)
  end

  # A running tool call that is still running after the commit only reports
  # progress: the socket may hold it a moment and send its latest state.
  defp mark_progress(event, "turn-item", %{"status" => "running"}, %{
         "status" => "running",
         "type" => type
       })
       when type in @tools,
       do: Map.put(event, :progress, true)

  # A flow run going before and after only moves its nodes along: the socket may send
  # only its latest state too. Where it starts and how it ends always go out.
  defp mark_progress(event, "flowRun", %{"status" => was}, %{"status" => now})
       when was in ~w(running waiting) and now in ~w(running waiting),
       do: Map.put(event, :progress, true)

  defp mark_progress(event, _kind, _was, _now), do: event

  # What a subagent or tool item was just before an event of the commit, for the wire
  # to read what the client holds: how much of a subagent's text, and a tool's output
  # an append grows (sent as `Wire.compact_output/1` of the whole text). Only those
  # kinds of item need the commit's earlier events folded into `before`, and an
  # event's patch is applied only when a later event of the commit is to the same
  # item (kept raw until then). What is folded is the item's basis, the part of it
  # the wire reads: for a subagent its `Wire.cut_basis/1` and the patch's
  # `Wire.cut_basis_patch/1`, so each view's fold stays within the wire's limit
  # however long the text or an append is; for a tool its output.
  # It goes by the item's type at the end of the commit or the type a patch in it
  # sets, as `Wire.patch/4` does. The two agree for everything the item's writers
  # make today because an item's type is fixed at creation: it is set once by
  # `HalC2.Orchestration.TurnWriter.ensure_item/4`, a no-op for an item already known
  # (`HalC2.Orchestration.NativeSubagent` and `HalC2.Orchestration.Delegation` each
  # create their item typed — Delegation's by its `Entities.turn_item/7` with
  # `"subagent"` — and merge fields other than `type` after, Delegation in its
  # `settle/8`), so a set of `"type"` alone never re-types one. An adapter that
  # ever did re-type an item mid-commit must revisit this; matching a patch that
  # sets the type (the second clause) keeps the fold on the wire's side of that
  # change in the meantime.
  defp running_at(running, "turn-item", id, was, %{"type" => type}, patch) when type in @folded,
    do: item_at(running, type, id, was, patch)

  defp running_at(running, "turn-item", id, was, _now, %{"s" => %{"type" => type}} = patch)
       when type in @folded,
       do: item_at(running, type, id, was, patch)

  defp running_at(running, _kind, _id, was, _now, _patch), do: {was, running}

  defp item_at(running, type, id, was, patch) do
    # A patch that touches nothing of the basis (and does not replace the item)
    # cannot change it, and the wire does not read `was` to trim it, so it
    # neither needs the fold nor leaves anything for a later event to fold.
    if changes_basis?(type, patch) do
      at =
        case running do
          %{^id => {base, last}} ->
            basis(type, HalC2.Patch.apply(base, basis_patch(type, last)))

          _ ->
            basis(type, was)
        end

      # The raw patch is kept (the events list already retains it for the fold);
      # its basis is taken only if a later event to this item folds it, which a
      # commit's common one event per item never does.
      {at, Map.put(running, id, {at, patch})}
    else
      {was, running}
    end
  end

  defp changes_basis?("subagent", patch), do: Wire.changes_cut_text?(patch)

  defp changes_basis?("dynamic_tool", patch) do
    patch["d"] == true or "output" in List.wrap(patch["u"]) or
      (is_map(patch["s"]) and is_map_key(patch["s"], "output")) or
      (is_map(patch["a"]) and is_map_key(patch["a"], "output"))
  end

  defp basis("subagent", item), do: Wire.cut_basis(item)
  defp basis("dynamic_tool", nil), do: nil
  defp basis("dynamic_tool", item), do: Map.take(item, ["output"])

  defp basis_patch("subagent", patch), do: Wire.cut_basis_patch(patch)
  defp basis_patch("dynamic_tool", patch), do: patch

  # A run that moves in or out of the window takes its items with it, without an
  # event to any of them: the ones the client held go, the ones it comes to hold
  # are sent whole.
  defp rolled(%{window: nil}, _stream, _before, _events, _settled), do: []

  defp rolled(view, stream, before, events, settled) do
    runs =
      for %{kind: "run"} = event <- Enum.uniq_by(Enum.reverse(events), & &1.entity), do: event

    items = of_runs(stream, runs)

    for %{entity: run} = event <- runs,
        {kind, id, entity} <- Map.get(items, run, []),
        not MapSet.member?(settled, {kind, id}),
        kind?(view.kinds, kind, entity),
        move =
          moving(view.window, before, stream, kind, was(before, stream, kind, id, entity), entity),
        move != :stays,
        do: %{event | kind: kind, entity: id, patch: moved(kind, entity, move == :joins)}
  end

  # What an entity of a run was before the commit. One the commit touched was
  # brought to memory before it (`HalC2.StreamState.promote/2`), so one in neither
  # copy is cold and as it was, and one only in the new copy the commit made.
  defp was(before, stream, kind, id, entity) do
    case StreamState.get(before, kind) do
      %{^id => was} -> was
      _ -> if Map.has_key?(StreamState.get(stream, kind), id), do: nil, else: entity
    end
  end

  # Whether a commit's change to its run moves an entity into the window or out.
  # One made by the commit itself was not held before, whatever its run said.
  defp moving(window, before, stream, kind, was, entity) do
    held? = was != nil and in_window?(window, before, kind, was)

    case {held?, in_window?(window, stream, kind, entity)} do
      {false, true} when was != nil -> :joins
      {true, false} -> :leaves
      _ -> :stays
    end
  end

  defp moved(kind, entity, true), do: replacement(kind, entity)
  defp moved(_kind, _entity, false), do: HalC2.Patch.delete()

  # The windowed entities of each run that `events` touch, by run id, from one pass
  # over the stream: a thread holds far more items than a resume touches runs, and
  # scanning them all per run kept a long thread's stream busy past every timeout.
  # An older run's are read from the cold table.
  defp of_runs(stream, events) do
    runs = MapSet.new(for %{kind: "run", entity: run} <- events, do: run)

    if MapSet.size(runs) == 0 do
      %{}
    else
      stream
      |> StreamState.run_rows(runs)
      |> Enum.group_by(fn {_kind, _id, entity} -> entity["runId"] end)
    end
  end

  defp replacement(kind, entity), do: %{"d" => true, "s" => Wire.entity(kind, entity)}

  @doc """
  The log's events since a client's offset as they go to it, trimmed. `events` are
  merged per entity (`HalC2.Web.Protocol.coalesce/1`), one patch each from the
  offset to now. What the client held at its offset is not known here, only what it
  holds now, so an entity held now is taken to have been held then. A run out of the
  window deletes its items, and one waiting in the queue, which may have rejoined
  it, sends its message again: all it holds before it runs. An item sent whole that
  way is as it is now, so its own later patch is not sent too: applied after it, an
  append would show twice.
  """
  @spec replayed(t, StreamState.t(), [HalC2.Store.event()]) :: [HalC2.Store.event()]
  def replayed(view, stream, events) do
    items = if view.window, do: of_runs(stream, events), else: %{}
    # What a run that settled since left in memory may have gone cold.
    entities = StreamState.lookup(stream, for(%{kind: k, entity: id} <- events, do: {k, id}))

    events
    |> Enum.flat_map_reduce(MapSet.new(), fn %{kind: kind, entity: id, patch: patch} = event,
                                             settled ->
      entity = entities[{kind, id}]

      sent =
        if StreamState.void?(event) or MapSet.member?(settled, {kind, id}) or
             not holds?(view, stream, kind, entity) do
          []
        else
          # `Wire.replay_patch/3` decides replacement against trimmed patch: the
          # empty base a replay trims against is its call to make, not this one's.
          case Wire.replay_patch(kind, patch, entity) do
            :replacement -> [%{event | patch: replacement(kind, entity)}]
            nil -> []
            {:patch, patch} -> [%{event | patch: patch}]
          end
        end

      # Whether or not the client holds runs: its items are what it is owed.
      rolled = rolled_since(view, stream, items, event)
      {sent ++ rolled, Enum.into(rolled, settled, &{&1.kind, &1.entity})}
    end)
    |> elem(0)
  end

  defp rolled_since(%{window: window} = view, stream, items, %{kind: "run", entity: run} = event)
       when window != nil do
    queued? = StreamState.get(stream, "run")[run]["status"] == "queued"

    for {kind, id, entity} <- Map.get(items, run, []),
        kind?(view.kinds, kind, entity),
        queued? or not in_window?(window, stream, kind, entity),
        do: %{event | kind: kind, entity: id, patch: moved(kind, entity, queued?)}
  end

  defp rolled_since(_view, _stream, _items, _event), do: []

  @doc """
  What a copy of the view as of `offset` lacks, as events that replace each entity
  changed since and delete each one gone, or `:unknown` when the stream no longer
  knows (`HalC2.StreamState.changed_since/2`).
  """
  @spec changed_since(t, StreamState.t(), non_neg_integer) ::
          Enumerable.t(HalC2.Store.event()) | :unknown
  def changed_since(view, stream, offset) do
    with {upserts, deletes} <-
           StreamState.changed_since(stream, offset, cold_runs: cold_runs(view, stream)) do
      # When each one changed is not kept; clients only need a time to show.
      at = stream.updated_at || 0

      items =
        if view.window,
          do:
            of_runs(
              stream,
              for(
                id <- StreamState.changed_ids(stream, "run", offset),
                do: %{kind: "run", entity: id}
              )
            ),
          else: %{}

      upserts =
        Stream.flat_map(upserts, fn {seq, kind, id, entity} ->
          event = %{seq: seq, kind: kind, entity: id, patch: replacement(kind, entity), at: at}
          sent = if holds?(view, stream, kind, entity), do: [event], else: []
          # Whether or not the client holds runs: its items are what it is owed.
          sent ++ rolled_since(view, stream, items, event)
        end)

      deletes =
        for {seq, kind, id} <- deletes, holds?(view, stream, kind, nil) do
          %{seq: seq, kind: kind, entity: id, patch: HalC2.Patch.delete(), at: at}
        end

      merge_by_seq(upserts, deletes)
    end
  end

  # The runs whose cold entities a view holds: those of its window below the hot
  # floor, or all of them without a window.
  defp cold_runs(%{window: %{floor: floor}}, stream) when floor != nil do
    for {id, run} <- StreamState.get(stream, "run"),
        run["status"] == "queued" or ordinal(run) >= floor,
        cold?(stream, ordinal(run)),
        do: id
  end

  defp cold_runs(_view, _stream), do: :all

  # A lazy list of events in seq order and a short one, merged in seq order: the
  # short one's go before the first of the other that comes later.
  defp merge_by_seq(events, []), do: events

  defp merge_by_seq(events, short) do
    Stream.transform(
      events,
      fn -> short end,
      fn event, short ->
        {before, rest} = Enum.split_while(short, &(&1.seq < event.seq))
        {before ++ [event], rest}
      end,
      fn short -> {short, []} end,
      fn _ -> :ok end
    )
  end
end
