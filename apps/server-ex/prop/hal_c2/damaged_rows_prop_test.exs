defmodule HalC2.DamagedRowsPropTest do
  @moduledoc """
  A thread whose stored rows were damaged, against a reference fold of its log that skips
  them (hal-c2/hal-c2#3082, hal-c2/hal-c2#3083). A case commits messages, damages some of
  their rows behind the MC's back in every shape a row can be damaged in, and most often
  starts the MC again. Some damage leaves a patch that is whole and changes something else:
  only an append after it, to what is no longer text, says so.

  The laws: the thread opens as the reference has it, whichever part of it a snapshot from
  before the damage holds; a client holds the same, whatever it had and from wherever it
  resumes; search finds nothing the thread does not show, opened since or not, and all that it
  shows once it was (an edit that is lost leaves the text before it, which the index only
  learns then); and with the rows restored, a rebuild of what the doctor names brings all of
  it back.

  A row changed into a patch that fits is no damage anyone can see, so a message with
  nothing else wrong with it is left out of what is asked.
  """

  use ExUnit.Case, async: false
  use PropCheck

  import HalC2.Prop.PatchGenerators, only: [damaged_patch: 0]

  alias Exqlite.Sqlite3
  alias HalC2.{Patch, Search, Store, Streams, StreamState}
  alias HalC2.Projection.Check

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @thread "t1"
  @at "2026-11-01T10:00:00.000Z"

  property "a thread with damaged rows is read as without them, by the MC and its clients",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall {log, damage, restart?} <- {log(), damage(), frequency([{3, true}, {1, false}])} do
      damaged_case(log, damage, fn whole, rows, snapshot ->
        # What a snapshot holds was folded before the damage, as was all a running MC has.
        read = if restart?, do: snapshot, else: length(whole)
        if restart?, do: restart()

        expected = Enum.take(whole, read) ++ Enum.drop(rows, read)
        {entities, voids} = fold(expected)
        state = Streams.state(@thread)

        law(:state, entities(state), entities) and
          law(:damaged, Enum.sort(state.damaged), voids) and
          ((silent(rows) != [] and voids == []) or clients_agree?(whole, entities))
      end)
    end
  end

  property "search finds what a thread with damaged rows shows, and all of it once they are restored",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall {log, damage} <- {log(), damage()} do
      damaged_case(log, damage, fn whole, rows, snapshot ->
        restart()
        read = Enum.take(whole, snapshot) ++ Enum.drop(rows, snapshot)
        {entities, voids} = fold(read)
        asked = words(whole) -- for(id <- silent(read), word <- words(whole, id), do: word)

        shown = shown(entities, asked)
        unopened = found(asked)
        Streams.state(@thread)

        law(:nothing_hidden, unopened -- shown, []) and law(:search, found(asked), shown) and
          (voids == [] or restored?(whole))
      end)
    end
  end

  # --- cases ------------------------------------------------------------------

  # Commits in turn: something said or added to in one of a few messages, or a message
  # deleted, and now and then the MC started again, which leaves a snapshot.
  defp log do
    non_empty(
      list(
        frequency([
          {4, {:say, message_id()}},
          {5, {:append, message_id()}},
          {1, {:delete, message_id()}},
          {1, :restart}
        ])
      )
    )
  end

  defp message_id, do: oneof(~w(m1 m2 m3))

  # What becomes of which rows, counted round the log.
  defp damage do
    non_empty(
      resize(
        4,
        list(
          {non_neg_integer(),
           frequency([
             {2, {:torn, oneof(["", "{\"s\":", "null", "[1]"])}},
             {4, {:json, damaged_patch()}},
             {2, {:json, exactly(%{"s" => %{"text" => 7}})}},
             {1, {:json, oneof([%{"u" => ["text"]}, %{"d" => true}])}}
           ])}
        )
      )
    )
  end

  # Runs `laws` on the log as committed and as damaged, both as `{seq, id, patch}` rows,
  # `:torn` for one that is no JSON object, and the seq its snapshot was of.
  defp damaged_case(log, damage, laws) do
    HalC2.Prop.explain(
      fn ->
        HalC2.Prop.scratch_home("damaged-rows")
        HalC2.Prop.start_services([{Store, path: Store.home_path()}, Streams, HalC2.Shell])

        try do
          commit(log)
          whole = [_thread | messages] = stored()
          snapshot = snapshot_seq()

          rows =
            if messages == [],
              do: whole,
              else:
                damage_rows(
                  whole,
                  for({n, how} <- damage, do: {rem(n, length(messages)) + 2, how})
                )

          laws.(whole, rows, snapshot)
        after
          HalC2.Prop.stop_services()
        end
      end,
      fn -> %{log: log, damage: damage} end
    )
  end

  defp commit(log) do
    thread = %{
      "id" => @thread,
      "projectId" => "p1",
      "title" => "Damaged",
      "createdAt" => @at,
      "updatedAt" => @at
    }

    {:ok, 1} = Streams.commit(@thread, :thread, [{"thread", @thread, %{"s" => thread}}])

    log
    |> Enum.with_index()
    |> Enum.each(fn
      {:restart, _n} ->
        restart()

      {{what, id}, n} ->
        held = StreamState.get(Streams.state(@thread), "message")[id]
        {:ok, _} = Streams.commit(@thread, :thread, [{"message", id, patch(what, id, held, n)}])
    end)

    Streams.flush_shell(@thread)
    _ = :sys.get_state(HalC2.Shell)
    :ok
  end

  # Each word is said once.
  defp patch(:delete, _id, _held, _n), do: Patch.delete()
  defp patch(:append, _id, %{"text" => _}, n), do: %{"a" => %{"text" => " " <> word(n)}}

  defp patch(_say, id, _held, n),
    do: %{"s" => %{"id" => id, "role" => "user", "text" => word(n), "createdAt" => @at}}

  defp word(n), do: "word" <> String.pad_leading("#{n}", 4, "0")

  defp damage_rows(rows, damage) do
    for {seq, id, patch} <- rows do
      case List.keyfind(damage, seq, 0) do
        nil ->
          {seq, id, patch}

        {_, {:torn, text}} ->
          put_patch(seq, text)
          {seq, id, :torn}

        {_, {:json, damaged}} ->
          put_patch(seq, JSON.encode!(damaged))
          {seq, id, damaged |> JSON.encode!() |> JSON.decode!()}
      end
    end
  end

  defp stored do
    for [seq, id, patch] <- sql("SELECT seq, entity, patch FROM events ORDER BY seq"),
        do: {seq, id, JSON.decode!(patch)}
  end

  defp put_patch(seq, patch), do: sql("UPDATE events SET patch = ?1 WHERE seq = ?2", [patch, seq])

  defp snapshot_seq do
    case sql("SELECT seq FROM hot_snapshots") do
      [[seq]] -> seq
      [] -> 0
    end
  end

  defp sql(sql, args \\ []) do
    {:ok, db} = Sqlite3.open(Store.home_path())

    try do
      :ok = Sqlite3.execute(db, "PRAGMA busy_timeout = 5000")
      {:ok, stmt} = Sqlite3.prepare(db, sql)
      :ok = Sqlite3.bind(stmt, args)
      {:ok, rows} = Sqlite3.fetch_all(db, stmt)
      :ok = Sqlite3.release(db, stmt)
      rows
    after
      Sqlite3.close(db)
    end
  end

  defp restart do
    stop()
    start()
  end

  defp stop, do: Enum.each([HalC2.Shell, Streams, Store], &HalC2.Prop.stop_service/1)
  defp start, do: Enum.each([Store, Streams, HalC2.Shell], &HalC2.Prop.start_service/1)

  # --- the reference ------------------------------------------------------------

  # The entities the rows make, and the seqs of those that are damaged.
  defp fold(rows) do
    {entities, voids} =
      Enum.reduce(rows, {%{}, []}, fn {seq, id, patch}, {entities, voids} ->
        if patch?(patch) and appends?(patch, entities[id]) do
          case Patch.apply(entities[id], patch) do
            nil -> {Map.delete(entities, id), voids}
            entity -> {Map.put(entities, id, entity), voids}
          end
        else
          {entities, [seq | voids]}
        end
      end)

    {entities, Enum.sort(voids)}
  end

  # The MC wrote these, or they are the ones `damage/0` names as patches.
  defp patch?(%{"s" => %{"id" => _}} = patch) when map_size(patch) == 1, do: true
  defp patch?(%{"a" => %{"text" => " word" <> _}} = patch) when map_size(patch) == 1, do: true
  defp patch?(patch), do: patch in [%{"s" => %{"text" => 7}}, %{"u" => ["text"]}, %{"d" => true}]

  defp appends?(%{"a" => _}, %{"text" => text}), do: is_binary(text)
  defp appends?(_patch, _entity), do: true

  # The messages a row was changed under into a patch that fits, with no damaged row after
  # it to say so.
  defp silent(rows) do
    {_, voids} = fold(rows)

    rows
    |> Enum.group_by(&elem(&1, 1))
    |> Enum.filter(fn {_id, rows} ->
      changed = for {seq, _, patch} <- rows, changed?(patch), do: seq
      damaged = for {seq, _, _} <- rows, seq in voids, do: seq
      Enum.any?(changed, fn seq -> not Enum.any?(damaged, &(&1 > seq)) end)
    end)
    |> Enum.map(&elem(&1, 0))
  end

  defp changed?(patch),
    do: patch in [%{"s" => %{"text" => 7}}, %{"u" => ["text"]}, %{"d" => true}]

  # --- the laws -----------------------------------------------------------------

  defp entities(state), do: for({_kind, id, e} <- StreamState.rows(state), into: %{}, do: {id, e})

  # From every offset, as a client that applied the rows before they were damaged.
  defp clients_agree?(whole, entities) do
    for offset <- 0..length(whole), meta <- [nil, %{}, %{handle: Streams.Server.handle()}] do
      if meta,
        do: Streams.subscribe(@thread, self(), offset, meta),
        else: Streams.subscribe(@thread, self(), offset)

      {held, _} = whole |> Enum.take(offset) |> fold()
      received = receive_all(held)
      :ok = Streams.unsubscribe(@thread, self())
      law({:client, offset, meta}, received, entities)
    end
    |> Enum.all?()
  end

  defp receive_all(held) do
    receive do
      {:hal_c2_stream, @thread, message} ->
        case message do
          {:events, events} -> events |> replay(held) |> receive_all()
          {:events, events, _seq} -> events |> replay(held) |> receive_all()
          snapshot when elem(snapshot, 0) == :snapshot -> receive_all(rows(elem(snapshot, 3)))
          live when elem(live, 0) == :live -> held
        end
    after
      5_000 -> :never_live
    end
  end

  defp rows(rows), do: for({_kind, id, entity} <- rows, into: %{}, do: {id, entity})

  defp replay(events, held) do
    Enum.reduce(events, held, fn event, held ->
      case Patch.apply(held[event.entity], event.patch) do
        nil -> Map.delete(held, event.entity)
        entity -> Map.put(held, event.entity, entity)
      end
    end)
  end

  defp words(rows, only \\ nil) do
    for {_seq, id, patch} <- rows,
        only in [nil, id],
        [word] <- Regex.scan(~r/word\d{4}/, JSON.encode!(patch)),
        do: word
  end

  defp shown(entities, words) do
    for word <- words,
        Enum.any?(entities, fn {_id, e} -> e["role"] && String.contains?("#{e["text"]}", word) end),
        do: word
  end

  defp found(words) do
    for word <- words,
        {:ok, %{"matches" => [%{"threadId" => @thread}]}} <- [Search.threads(%{"query" => word})],
        do: word
  end

  # The rows are back as they were, from a backup, and the doctor has been run.
  defp restored?(whole) do
    Streams.state(@thread)
    HalC2.Prop.stop_service(HalC2.Shell)
    HalC2.Prop.stop_service(Streams)
    before = Check.run(Store.home_path())
    for {seq, _, patch} <- whole, do: put_patch(seq, JSON.encode!(patch))
    problems = Check.run(Store.home_path())
    rebuilt = Check.rebuild(Store, Check.streams(problems))
    # The rebuild hands the messages to the index without waiting for them to be in it.
    _ = :sys.get_state(Store)
    after_all = Check.run(Store.home_path())
    HalC2.Prop.start_service(Streams)
    HalC2.Prop.start_service(HalC2.Shell)
    {entities, []} = fold(whole)

    law(
      :doctor,
      {before, problems, rebuilt, after_all},
      {[], [{:repaired, @thread}], [@thread], []}
    ) and
      law(:restored, entities(Streams.state(@thread)), entities) and
      law(:restored_search, found(words(whole)), shown(entities, words(whole)))
  end

  defp law(_law, same, same), do: true

  defp law(law, got, expected) do
    IO.puts("law broken: #{inspect(law)}\n  got #{inspect(got)}\n  expected #{inspect(expected)}")
    false
  end
end
