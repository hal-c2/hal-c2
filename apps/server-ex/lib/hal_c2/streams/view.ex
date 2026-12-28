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

  ## A run held in part

  One turn can run hundreds of tool calls, so a window that only counts whole runs
  sends all of them to show the last. A client that says it understands
  (`partial?`) may hold the run at its floor from some way in, and the window then
  has a `cut`: the `run`, the seq `from` which its rows are held, by when each was
  created, the few older ones to `keep`, and how many turn `items` are left out.
  Without a cut a window is what it always was.

  What decides whether a row of the cut run is held never changes while the cut
  stands: when it was created, its id, and that it is a user's message. A user's
  message is held wherever it lies, also one that waited in the queue and was
  steered into the run after the cut was chosen. So a commit costs no more than it
  did, a row the client lacks stays one it lacks however often it changes, and what
  is held now was held at the offset a client resumes from. `keep` names what the
  client reads out of turn, chosen with the cut: rows still at work (a command in
  the background, an approval that waits), subagents, errors, notices, plans and task
  lists, which a client shows beside the turn's folded work, and the messages, nodes
  and parents of the items it holds.

  `more` first brings the rows before the cut, a page at a time, and only a run held
  whole again lets the floor move to earlier runs (`take/4`). The client keeps the
  cut it was sent and names it when it resumes, so nothing is stored for it here. A
  client's count of a run's rows is of the ones it holds: `items` is what it lacks.
  """

  alias HalC2.StreamState
  alias HalC2.Web.Wire

  @windowed ~w(turn-item message node)
  @tools ~w(command_execution file_change file_search web_search dynamic_tool)
  # The turn items whose earlier events in a commit the wire reads (`running_at/6`).
  @folded ~w(subagent dynamic_tool)
  # The turn items a client shows or reads wherever they lie in a turn it holds in part.
  @standing ~w(subagent error system_notice proposed_plan todo_list)
  @active ~w(pending running waiting)

  @type kinds :: %{String.t() => %{String.t() => term}} | nil
  @type cut :: %{
          run: String.t(),
          from: non_neg_integer,
          keep: [String.t()],
          items: non_neg_integer
        }
  @type window ::
          %{required(:floor) => integer | nil, optional(:cut) => cut} | nil
  @type t :: %{kinds: kinds, window: window}

  @doc """
  Whether the view holds this entity, one in memory. A deleted entity (`nil`) passes
  by its kind.
  """
  @spec holds?(t, StreamState.t(), String.t(), String.t(), map | nil) :: boolean
  def holds?(view, stream, kind, id, entity),
    do: holds_row?(view, stream, {StreamState.created(stream, kind, id), kind, id, entity})

  defp holds_row?(view, stream, {_created, kind, _id, entity} = row),
    do: kind?(view.kinds, kind, entity) and in_window?(view.window, stream, row)

  defp kind?(nil, _kind, _entity), do: true

  defp kind?(kinds, kind, entity) do
    case kinds do
      %{^kind => where} -> entity == nil or Enum.all?(where, fn {k, v} -> entity[k] == v end)
      _ -> false
    end
  end

  defp in_window?(window, stream, {_created, kind, _id, entity} = row),
    do: run_in_window?(window, stream, kind, entity) and not left_out?(window, row)

  defp run_in_window?(%{floor: floor}, stream, kind, %{} = entity) when kind in @windowed do
    case StreamState.get(stream, "run")[entity["runId"]] do
      nil -> true
      %{"status" => "rolled_back"} -> false
      %{"status" => "queued"} -> true
      run -> floor == nil or ordinal(run) >= floor
    end
  end

  defp run_in_window?(_window, _stream, _kind, _entity), do: true

  # Whether a row is of the run held in part, and before what is held of it.
  defp left_out?(%{cut: %{run: run} = cut}, {created, kind, id, %{"runId" => run} = entity})
       when kind in @windowed,
       do: created < cut.from and not users?(kind, entity) and id not in cut.keep

  defp left_out?(_window, _row), do: false

  defp users?("message", entity), do: entity["role"] == "user"
  defp users?("turn-item", entity), do: entity["type"] == "user_message"
  defp users?(_kind, _entity), do: false

  @doc """
  What a window over the newest `items` turn items takes, or with a `window` the next
  `items` before it: the runs whose rows are read, and the window once they are held.
  Runs are taken whole, newest first, until they hold that many. For a client that
  understands a run held in part, one with more than `items` of its own is cut down to
  its newest. Of a run already cut the next ones are taken, and nothing before it.
  """
  @spec take(StreamState.t(), window, pos_integer, boolean) :: {MapSet.t(), window}
  def take(stream, window, items, partial?)

  def take(stream, %{floor: floor, cut: %{run: run} = cut} = window, items, partial?) do
    if StreamState.get(stream, "run")[run]["status"] == "rolled_back" do
      # Nothing of it is held any more.
      take(stream, Map.delete(window, :cut), items, partial?)
    else
      window =
        case cut(stream, run, items, cut) do
          nil -> %{floor: if(runs_before(stream, floor) != [], do: floor)}
          cut -> %{window | cut: cut}
        end

      {MapSet.new([run]), window}
    end
  end

  def take(stream, window, items, partial?) do
    # The cold rows are counted only for a walk that reaches below the hot floor.
    hot = stream |> StreamState.get("turn-item") |> Enum.frequencies_by(&elem(&1, 1)["runId"])
    all = fn -> StreamState.item_counts(stream) end
    runs = runs_before(stream, window && window.floor)

    {taken, rest, count, _counts} =
      Enum.reduce_while(runs, {[], runs, 0, {:hot, hot}}, fn {ordinal, id} = run,
                                                             {taken, [_ | rest], count, counts} ->
        counts =
          case counts do
            {:hot, _} -> if cold?(stream, ordinal), do: {:all, all.()}, else: counts
            all -> all
          end

        own = Map.get(elem(counts, 1), id, 0)
        acc = {[run | taken], rest, count + own, counts}

        cond do
          partial? and own > items -> {:halt, {[run | taken], rest, {:cut, count}, counts}}
          count + own >= items -> {:halt, acc}
          true -> {:cont, acc}
        end
      end)

    cut =
      with {:cut, held} <- count, [{_ordinal, id} | _] = taken, do: cut(stream, id, items - held)

    window =
      case {taken, rest, cut} do
        {[{ordinal, _} | _], _, %{} = cut} -> %{floor: ordinal, cut: cut}
        {[{ordinal, _} | _], [_ | _], _} -> %{floor: ordinal}
        _ -> %{floor: nil}
      end

    {MapSet.new(taken, &elem(&1, 1)), window}
  end

  defp runs_before(stream, before) do
    runs =
      for {id, run} <- StreamState.get(stream, "run"),
          run["status"] != "rolled_back",
          before == nil or ordinal(run) < before,
          do: {ordinal(run), id}

    Enum.sort(runs, :desc)
  end

  # Where a run is cut so that its newest `items` turn items are held, or the next ones
  # before those `held` has; nil once nothing is left out.
  defp cut(stream, run, items, held \\ nil) do
    window = held && %{cut: held}

    # Only what the choice reads: a cold run's rows are walked a page at a time.
    rows =
      for {created, kind, id, entity} = row <- StreamState.created_rows(stream, runs: [run]) do
        points_to = for key <- ~w(messageId nodeId parentItemId), to = entity[key], do: to

        choice =
          cond do
            users?(kind, entity) or (window != nil and not left_out?(window, row)) -> :held
            kind != "turn-item" -> :follows
            entity["type"] in @standing or entity["status"] in @active -> :keep
            true -> :item
          end

        {created, id, choice, points_to}
      end

    behind = for {created, _id, choice, _} <- rows, choice in [:item, :keep], do: created

    case behind |> Enum.reverse() |> Enum.drop(items - 1) do
      [from | [_ | _]] -> cut_at(rows, run, from, held)
      _ -> nil
    end
  end

  defp cut_at(rows, run, from, held) do
    {before, _} = Enum.split_while(rows, fn {created, _, _, _} -> created < from end)
    points = Map.new(rows, fn {_, id, _, points_to} -> {id, points_to} end)
    kept = if held, do: MapSet.new(held.keep), else: MapSet.new()

    # The rows held whatever `from` is, and what every held row points to, in turn.
    named =
      for {created, id, choice, _} <- rows,
          created >= from or choice in [:held, :keep],
          reduce: kept,
          do: (named -> name(named, id, points))

    keep = for {_, id, choice, _} <- before, choice != :held or id in kept, id in named, do: id

    case Enum.count(before, fn {_, id, choice, _} -> choice == :item and id not in named end) do
      0 -> nil
      left_out -> %{run: run, from: from, keep: Enum.uniq(keep), items: left_out}
    end
  end

  defp name(named, id, points) do
    if id in named do
      named
    else
      points |> Map.get(id, []) |> Enum.reduce(MapSet.put(named, id), &name(&2, &1, points))
    end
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
    |> StreamState.created_rows(kinds: kinds, cold_runs: cold_runs(view, stream))
    |> Stream.filter(&holds_row?(view, stream, &1))
    |> Stream.map(&sent/1)
  end

  defp sent({_created, kind, id, entity}), do: {kind, id, Wire.entity(kind, entity)}

  @doc """
  The windowed rows of `runs` that `view` holds as they go to the client, in creation
  order: what a client whose window was `held` lacks. Of a run that was held in part,
  those are the rows before its cut, with the few it has of them, so that it can tell
  where each new one goes.
  """
  @spec page(t, window, StreamState.t(), MapSet.t()) ::
          Enumerable.t({String.t(), String.t(), map})
  def page(view, held, stream, runs) do
    before =
      case held do
        %{cut: %{run: run, from: from}} -> if run in runs, do: from
        _ -> nil
      end

    stream
    |> StreamState.created_rows(runs: runs)
    |> Stream.filter(fn {created, _, _, _} = row ->
      (before == nil or created < before) and holds_row?(view, stream, row)
    end)
    |> Stream.map(&sent/1)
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
        held? = was != nil and holds?(view, before, kind, id, was)
        holds? = now != nil and holds?(view, stream, kind, id, now)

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
  defp basis("dynamic_tool", item), do: Wire.tool_basis(item)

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
        {_created, kind, id, entity} = row <- Map.get(items, run, []),
        not MapSet.member?(settled, {kind, id}),
        kind?(view.kinds, kind, entity),
        move = moving(view.window, before, stream, was(before, stream, kind, id, entity), row),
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
  defp moving(window, before, stream, was, {created, kind, id, _entity} = row) do
    held? = was != nil and in_window?(window, before, {created, kind, id, was})

    case {held?, in_window?(window, stream, row)} do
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
      |> StreamState.created_rows(runs: runs)
      |> Enum.group_by(fn {_created, _kind, _id, entity} -> entity["runId"] end)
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
    left_out = left_out(view, stream)
    # What a run that settled since left in memory may have gone cold.
    entities = StreamState.lookup(stream, for(%{kind: k, entity: id} <- events, do: {k, id}))

    events
    |> Enum.flat_map_reduce(MapSet.new(), fn %{kind: kind, entity: id, patch: patch} = event,
                                             settled ->
      entity = entities[{kind, id}]

      sent =
        if StreamState.void?(event) or MapSet.member?(settled, {kind, id}) or
             MapSet.member?(left_out, {kind, id}) or
             not holds_whole?(view, stream, kind, entity) do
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

    # What a cut leaves out of a run was never the client's, so it is not deleted.
    for {_created, kind, id, entity} = row <- Map.get(items, run, []),
        kind?(view.kinds, kind, entity),
        not left_out?(window, row),
        queued? or not run_in_window?(window, stream, kind, entity),
        do: %{event | kind: kind, entity: id, patch: moved(kind, entity, queued?)}
  end

  defp rolled_since(_view, _stream, _items, _event), do: []

  # The rows a cut leaves out, by key, from one pass over its run: a resume meets cold
  # rows, whose entities do not say when they were created.
  defp left_out(%{window: %{cut: %{run: run}} = window}, stream) do
    for {_created, kind, id, _entity} = row <- StreamState.created_rows(stream, runs: [run]),
        left_out?(window, row),
        into: MapSet.new(),
        do: {kind, id}
  end

  defp left_out(_view, _stream), do: MapSet.new()

  # `holds?/5` but for the cut, which `left_out/2` answers.
  defp holds_whole?(view, stream, kind, entity),
    do: kind?(view.kinds, kind, entity) and run_in_window?(view.window, stream, kind, entity)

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
      left_out = left_out(view, stream)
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

          held? =
            holds_whole?(view, stream, kind, entity) and
              not MapSet.member?(left_out, {kind, id})

          sent = if held?, do: [event], else: []
          # Whether or not the client holds runs: its items are what it is owed.
          sent ++ rolled_since(view, stream, items, event)
        end)

      deletes =
        for {seq, kind, id} <- deletes, kind?(view.kinds, kind, nil) do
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
