defmodule HalC2.ImportV2UnreadablePropTest do
  @moduledoc """
  A property of `HalC2.Import.V2` over an earlier install's log with records that cannot
  be read mixed in anywhere, in any of its threads: payloads that are not JSON, not an
  object or missing (upstream #35884: one stopped the whole upgrade), and times that are
  not times or missing. Two of the threads are version 2, with details from before they
  were migrated; the third has only version 1 events.

  The promise: no such record stops the events after it, in its thread or in later ones.
  The import stores exactly what an import of the same log stores without the unreadable
  payloads and with the time before it (or its own payload's) for each unreadable time.
  Its report names exactly those, once each and in order. An import of the log's start
  continued over all of it stores and reports the same.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias Exqlite.Sqlite3

  @moduletag timeout: :infinity
  @streams ~w(t1 t2 t3)
  @legacy "t3"
  # 2026-09-01T00:00:00Z; each event a second after the one before.
  @start 1_788_220_800_000
  # What the payloads that name a time say: before every event's own.
  @payload_time 1_788_134_400_000

  property "a record that cannot be read is named and never stops the rest",
    numtests: HalC2.Prop.numtests(40) do
    forall [events, cut] <- [resize(20, list(event())), integer(0, 20)] do
      trap_exit(check_import(events, cut))
    end
  end

  # `%{stream, version, type, payload, at}`: a payload of `{:raw, text}` is stored as it
  # is, and so is a time of `{:raw, text}`; a time of `:good` is the event's own.
  defp event do
    let [
      stream <- oneof(@streams),
      version <- oneof([1, 2, 2]),
      n <- integer(1, 4),
      dated <- boolean(),
      damage <- damage(),
      at <- frequency([{3, :good}, {1, oneof([{:raw, nil}, {:raw, "soon"}, {:raw, ""}])}])
    ] do
      version = if stream == @legacy, do: 1, else: version
      {type, payload} = readable(version, stream, n)

      payload =
        if dated, do: Map.put(payload, "createdAt", iso(@payload_time + n)), else: payload

      %{stream: stream, version: version, type: type, payload: damage || payload, at: at}
    end
  end

  defp readable(2, stream, n) do
    Enum.at(
      [
        {"thread.created", %{"id" => stream, "projectId" => "p", "title" => "T#{n}"}},
        {"thread.visited", %{"id" => stream, "projectId" => "p", "title" => "V#{n}"}},
        {"message.updated",
         %{"id" => "m#{n}", "threadId" => stream, "role" => "user", "text" => "x#{n}"}}
      ],
      rem(n, 3)
    )
  end

  defp readable(1, stream, n) do
    Enum.at(
      [
        {"thread.created", %{"threadId" => stream, "projectId" => "p", "title" => "O#{n}"}},
        {"thread.pinned", %{"threadId" => stream, "pinnedAt" => iso(@payload_time + n)}},
        {"thread.snoozed", %{"threadId" => stream, "snoozedUntil" => iso(@payload_time + n)}},
        {"thread.meta-updated", %{"threadId" => stream, "title" => "R#{n}"}}
      ],
      rem(n, 4)
    )
  end

  # Mostly nothing; otherwise no payload, one cut short, not JSON at all, or not an object.
  defp damage do
    raw = for text <- [nil, ~s({"id": ), "not json", "null", "[1, 2]"], do: {:raw, text}
    frequency([{3, nil}, {1, oneof(raw)}])
  end

  defp check_import(events, cut) do
    home = HalC2.Prop.scratch_home("import-v2-unreadable")

    # A version 2 thread has its older history first, then an event marking it migrated,
    # which cannot be read either: it is in every log, so all take the thread for one.
    {old, new} = Enum.split_with(events, &(&1.version == 1 and &1.stream != @legacy))

    marks =
      for stream <- @streams -- [@legacy],
          do: %{stream: stream, version: 2, type: "mark", payload: {:raw, "{"}, at: :good}

    log =
      (old ++ marks ++ new)
      |> Enum.with_index(1)
      |> Enum.map(fn {event, n} -> Map.merge(event, %{sequence: n, own: @start + n * 1_000}) end)

    prefix = Enum.take(log, length(old ++ marks) + cut)
    {whole, unreadable, retimed} = model(log)

    sup =
      HalC2.Prop.start_services(
        for name <- [:damaged, :whole, :resumed] do
          Supervisor.child_spec({HalC2.Store, path: Path.join(home, "#{name}.sqlite"), name: nil},
            id: name
          )
        end
      )

    stores = Map.new(Supervisor.which_children(sup), fn {id, pid, _, _} -> {id, pid} end)

    try do
      {:ok, damaged} = import(home, "damaged", log, stores.damaged)
      {:ok, _} = import(home, "whole", whole, stores.whole)
      {:ok, _} = import(home, "prefix", prefix, stores.resumed)
      path = HalC2.Store.path(stores.resumed)

      resume =
        for s <- @streams,
            {n, _} = tail when n > 0 <- [HalC2.Store.stream_tail(path, s)],
            do: {s, tail}

      {:ok, resumed} = import(home, "all", log, stores.resumed, resume: Map.new(resume))

      named = fn report, key -> Map.new(@streams, &{&1, sequences(report, key, &1)}) end
      stored = fn store -> Map.new(@streams, &{&1, changes(store, &1)}) end
      expected = {unreadable, retimed, stored.(stores.whole)}

      results =
        for {report, store} <- [{damaged, stores.damaged}, {resumed, stores.resumed}],
            do: {named.(report, :unreadable), named.(report, :retimed), stored.(store)}

      Enum.all?(results, &(&1 == expected))
      |> when_fail(
        IO.inspect(%{expected: expected, one_run_and_resumed: results}, label: "import")
      )
    after
      HalC2.Prop.stop_services()
    end
  end

  # The same log as it would be had it been readable, and by stream the sequences of the
  # events left out and of those kept with another time.
  defp model(log) do
    empty = Map.new(@streams, &{&1, []})

    {whole, _last, unreadable, retimed} =
      Enum.reduce(log, {[], %{}, empty, empty}, fn event, {whole, last, unreadable, retimed} ->
        detail? = event.version == 1 and event.stream != @legacy
        name = fn lists -> Map.update!(lists, event.stream, &(&1 ++ [event.sequence])) end

        case event do
          %{type: "mark"} ->
            {[event | whole], last, name.(unreadable), retimed}

          %{payload: {:raw, _}} ->
            {whole, last, name.(unreadable), retimed}

          # Its time is used for nothing.
          %{} when detail? ->
            {[%{event | at: :good} | whole], last, unreadable, retimed}

          %{at: :good} ->
            {[event | whole], Map.put(last, event.stream, event.own), unreadable, retimed}

          %{payload: payload} ->
            at = last[event.stream] || payload_time(payload) || 0
            event = %{event | at: :good, own: at}
            {[event | whole], Map.put(last, event.stream, at), unreadable, name.(retimed)}
        end
      end)

    {Enum.reverse(whole), unreadable, retimed}
  end

  defp payload_time(%{"createdAt" => iso}) do
    {:ok, at, _} = DateTime.from_iso8601(iso)
    DateTime.to_unix(at, :millisecond)
  end

  defp payload_time(_), do: nil

  defp sequences(report, key, stream),
    do: for(%{stream: ^stream, sequence: n} <- Map.fetch!(report, key), do: n)

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp import(home, name, events, store, opts \\ []) do
    source = Path.join(home, "#{name}-state.sqlite")
    write_log(source, events)
    HalC2.Import.V2.run(source, store, opts)
  end

  # The stored changes of a stream, in order, without their store-local sequences.
  defp changes(store, stream) do
    HalC2.Store.path(store)
    |> HalC2.Store.reduce_stream(stream, 0, [], &[{&1.kind, &1.entity, &1.patch, &1.at} | &2])
    |> Enum.reverse()
  end

  defp write_log(path, events) do
    {:ok, db} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(db, """
      CREATE TABLE orchestration_events (
        sequence INTEGER PRIMARY KEY AUTOINCREMENT, aggregate_kind TEXT, stream_id TEXT,
        event_type TEXT, payload_json TEXT, occurred_at TEXT, application_event_version INTEGER)
      """)

    {:ok, stmt} =
      Sqlite3.prepare(db, """
      INSERT INTO orchestration_events (aggregate_kind, stream_id, event_type, payload_json,
        occurred_at, application_event_version) VALUES ('thread', ?1, ?2, ?3, ?4, ?5)
      """)

    for event <- events do
      json = with %{} = payload <- event.payload, do: {:raw, JSON.encode!(payload)}
      at = with :good <- event.at, do: {:raw, iso(event.own)}
      {{:raw, json}, {:raw, at}} = {json, at}
      :ok = Sqlite3.bind(stmt, [event.stream, event.type, json, at, event.version])
      :done = Sqlite3.step(db, stmt)
    end

    :ok = Sqlite3.release(db, stmt)
    :ok = Sqlite3.close(db)
  end
end
