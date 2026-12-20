defmodule HalC2.ImportV2UnreadablePropTest do
  @moduledoc """
  A property of `HalC2.Import.V2` over an earlier install's log with payloads that
  cannot be read (not JSON, or JSON that is not an object) mixed in anywhere, in any
  of its threads (upstream #35884: one stopped the whole upgrade).

  The promise: such a payload never stops the events after it, in its thread or in
  later ones. The import stores exactly what an import of the same log without those
  events stores, and its report names exactly them, by stream, sequence and type.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias Exqlite.Sqlite3

  @moduletag timeout: :infinity
  @streams ~w(t1 t2 t3)
  # 2026-09-01T00:00:00Z; each event a second after the one before.
  @start 1_788_220_800_000

  property "a payload that cannot be read is left out and named, and never stops the rest",
    numtests: HalC2.Prop.numtests(40) do
    forall events <- resize(20, list(event())) do
      trap_exit(check(events))
    end
  end

  # `{stream, type, payload}`, where a payload of `{:raw, text}` is stored as it is.
  defp event do
    let [stream <- oneof(@streams), n <- integer(1, 3), damage <- damage()] do
      {type, payload} = readable(stream, n)
      {stream, type, damage || payload}
    end
  end

  defp readable(stream, n) do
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

  # Mostly nothing; otherwise a payload cut short, not JSON at all, or not an object.
  defp damage do
    frequency([
      {3, nil},
      {1, oneof([{:raw, ~s({"id": )}, {:raw, "not json"}, {:raw, "null"}, {:raw, "[1, 2]"}])}
    ])
  end

  defp check(events) do
    home = HalC2.Prop.scratch_home("import-v2-unreadable")
    timed = Enum.with_index(events, fn event, i -> {event, @start + i * 1_000} end)
    readable = Enum.reject(timed, fn {{_, _, payload}, _} -> match?({:raw, _}, payload) end)

    expected =
      Enum.sort(
        for {{{stream, type, {:raw, _}}, _}, sequence} <- Enum.with_index(timed, 1),
            do: {stream, sequence, type}
      )

    sup =
      HalC2.Prop.start_services([
        Supervisor.child_spec({HalC2.Store, path: Path.join(home, "damaged.sqlite"), name: nil},
          id: :damaged
        ),
        Supervisor.child_spec({HalC2.Store, path: Path.join(home, "whole.sqlite"), name: nil},
          id: :whole
        )
      ])

    stores = Map.new(Supervisor.which_children(sup), fn {id, pid, _, _} -> {id, pid} end)

    try do
      {:ok, damaged} = import(home, "damaged", timed, stores.damaged)
      {:ok, _} = import(home, "whole", readable, stores.whole)

      # Listed stream by stream, as the streams are imported (by first activity).
      left_out = Enum.sort(for e <- damaged.unreadable, do: {e.stream, e.sequence, e.type})
      differ = for s <- @streams, changes(stores.damaged, s) != changes(stores.whole, s), do: s

      (left_out == expected and differ == [])
      |> when_fail(
        IO.inspect(%{left_out: left_out, expected: expected, streams_differ: differ},
          label: "import"
        )
      )
    after
      HalC2.Prop.stop_services()
    end
  end

  defp import(home, name, events, store) do
    source = Path.join(home, "#{name}-state.sqlite")
    write_log(source, events)
    HalC2.Import.V2.run(source, store)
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
        occurred_at, application_event_version) VALUES ('thread', ?1, ?2, ?3, ?4, 2)
      """)

    for {{stream, type, payload}, at} <- events do
      json =
        case payload do
          {:raw, text} -> text
          payload -> JSON.encode!(payload)
        end

      occurred = at |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
      :ok = Sqlite3.bind(stmt, [stream, type, json, occurred])
      :done = Sqlite3.step(db, stmt)
    end

    :ok = Sqlite3.release(db, stmt)
    :ok = Sqlite3.close(db)
  end
end
