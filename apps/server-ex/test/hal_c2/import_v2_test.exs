defmodule HalC2.Import.V2Test do
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3

  @tag :tmp_dir
  test "imported streams fold to the same entities as their source log", %{tmp_dir: dir} do
    source = Path.join(dir, "node.sqlite")
    events = node_events()
    write_node_log(source, events)

    store = start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite"), name: nil})
    assert {:ok, report} = HalC2.Import.V2.run(source, store)

    assert report.source_events == length(events)
    # Dropped: the byte-identical re-emit, the update to an unbound session, and the
    # detach of a session that was never attached here.
    assert report.events == length(events) - 3
    assert report.bytes < report.source_bytes

    loaded = HalC2.StreamState.load(HalC2.Store.path(store), "thread-1")
    # ps-1 was attached then detached; ps-2 was only ever updated from another thread.
    assert HalC2.StreamState.get(loaded, "provider-session") == %{}

    for stream <- ["thread-1", "project-1"] do
      expected =
        for {_agg, ^stream, type, payload} <- events,
            not String.starts_with?(type, "provider-session."),
            reduce: %{} do
          acc ->
            {kind, id, entity} = HalC2.Import.V2.entity(type, payload)
            Map.update(acc, kind, %{id => entity}, &Map.put(&1, id, entity))
        end

      assert HalC2.StreamState.load(HalC2.Store.path(store), stream).entities == expected
    end
  end

  @tag :tmp_dir
  test "an event whose payload is not an object is skipped and the import goes on",
       %{tmp_dir: dir} do
    source = Path.join(dir, "node.sqlite")
    thread = %{"id" => "thread-1", "title" => "New thread", "projectId" => "project-1"}
    renamed = Map.put(thread, "title", "Renamed")

    write_node_log(source, [
      {"thread", "thread-1", "thread.created", thread},
      {"thread", "thread-1", "thread.visited", "not an object"},
      {"thread", "thread-1", "turn-item.updated", 3},
      {"thread", "thread-1", "thread.visited", ["a", "list"]},
      {"thread", "thread-1", "thread.visited", nil},
      {"thread", "thread-1", "thread.visited", renamed}
    ])

    store = start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite"), name: nil})
    assert {:ok, report} = HalC2.Import.V2.run(source, store)
    assert report.source_events == 6
    assert report.events == 2

    assert for(%{sequence: n, reason: "its payload is not an object"} <- report.unreadable, do: n) ==
             [2, 3, 4, 5]

    {kind, id, entity} = HalC2.Import.V2.entity("thread.visited", renamed)

    assert HalC2.StreamState.load(HalC2.Store.path(store), "thread-1").entities ==
             %{kind => %{id => entity}}
  end

  # Only the import's own refusals are left unprefixed: a RuntimeError raised while an
  # event is applied (here by the rewrite) still names its stream and event.
  @tag :tmp_dir
  test "a RuntimeError applying an event names its stream and event", %{tmp_dir: dir} do
    source = Path.join(dir, "node.sqlite")
    thread = %{"id" => "thread-1", "title" => "New thread", "projectId" => "project-1"}
    write_node_log(source, [{"thread", "thread-1", "thread.created", thread}])
    store = start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite"), name: nil})

    error =
      assert_raise RuntimeError, fn ->
        HalC2.Import.V2.run(source, store, rewrite: fn _ -> raise "boom" end)
      end

    assert error.message =~
             ~r/^thread-1, event \d+ \(thread.created\) could not be imported: boom/
  end

  # Upstream #35884: one payload that is not JSON stopped the whole upgrade.
  @tag :tmp_dir
  test "an event whose payload is not JSON is left out and named, and the import goes on",
       %{tmp_dir: dir} do
    source = Path.join(dir, "node.sqlite")
    thread = %{"id" => "thread-1", "title" => "New thread", "projectId" => "project-1"}
    renamed = Map.put(thread, "title", "Renamed")
    next = %{"id" => "thread-2", "title" => "Next", "projectId" => "project-1"}

    write_node_log(source, [
      {"thread", "thread-1", "thread.created", thread},
      {"thread", "thread-1", "thread.visited", {:raw, ~s({"id": "thread-1", )}},
      {"thread", "thread-1", "thread.visited", renamed},
      {"thread", "thread-2", "thread.created", next}
    ])

    store = start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite"), name: nil})
    assert {:ok, report} = HalC2.Import.V2.run(source, store)
    assert report.streams == 2

    assert [%{stream: "thread-1", sequence: 2, type: "thread.visited"} = left_out] =
             report.unreadable

    assert HalC2.Import.V2.describe(left_out) =~
             ~r/^thread-1, event 2 \(thread.visited\): its payload is not JSON \(.+\)$/

    for {stream, payload} <- [{"thread-1", renamed}, {"thread-2", next}] do
      {kind, id, entity} = HalC2.Import.V2.entity("thread.visited", payload)

      assert HalC2.StreamState.load(HalC2.Store.path(store), stream).entities ==
               %{kind => %{id => entity}}
    end
  end

  # An event's time only says when its thread last changed, never where the event goes,
  # so one that cannot be read costs the event its time and nothing else. Left out, a
  # message would be lost, and a session's detach would leave it bound for good.
  @tag :tmp_dir
  test "an event whose time cannot be read is kept with the time before it, and named",
       %{tmp_dir: dir} do
    source = Path.join(dir, "node.sqlite")
    thread = %{"id" => "thread-1", "title" => "New thread", "projectId" => "project-1"}
    message = &%{"id" => "m#{&1}", "threadId" => "thread-1", "text" => "text #{&1}"}
    next = %{"id" => "thread-2", "title" => "Next", "projectId" => "project-1"}

    write_node_log(source, [
      {"thread", "thread-1", "thread.created", thread, at: "2026-09-01T12:00:00.000Z"},
      {"thread", "thread-1", "provider-session.attached", %{"id" => "ps-1"},
       at: "2026-09-01T12:00:01.000Z"},
      {"thread", "thread-1", "message.sent", message.(1), at: "not a time"},
      {"thread", "thread-1", "provider-session.detached", %{"providerSessionId" => "ps-1"},
       at: nil},
      # Neither can be read: left out, and named for that alone.
      {"thread", "thread-1", "message.sent", {:raw, "{"}, at: "not a time"},
      {"thread", "thread-1", "message.sent", message.(2), at: "2026-09-01T12:00:02.000Z"},
      {"thread", "thread-2", "thread.created", next, at: "2026-09-01T12:00:03.000Z"}
    ])

    store = start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite"), name: nil})
    assert {:ok, report} = HalC2.Import.V2.run(source, store)

    assert [%{stream: "thread-1", sequence: 5, reason: "its payload is not JSON" <> _}] =
             report.unreadable

    assert for(e <- report.retimed, do: {e.stream, e.sequence, e.type}) == [
             {"thread-1", 3, "message.sent"},
             {"thread-1", 4, "provider-session.detached"}
           ]

    loaded = HalC2.StreamState.load(HalC2.Store.path(store), "thread-1")

    assert HalC2.StreamState.get(loaded, "message") == %{
             "m1" => message.(1),
             "m2" => message.(2)
           }

    assert HalC2.StreamState.get(loaded, "provider-session") == %{}
    assert HalC2.StreamState.load(HalC2.Store.path(store), "thread-2").entities != %{}

    start = DateTime.to_unix(~U[2026-09-01 12:00:00Z], :millisecond)

    assert for({_, _, _, at} <- changes(HalC2.Store.path(store), "thread-1"), do: at - start) ==
             [0, 1_000, 1_000, 1_000, 2_000]
  end

  # With no time before it, an event has the one its payload gives.
  @tag :tmp_dir
  test "a stream whose first times cannot be read has the times its records give",
       %{tmp_dir: dir} do
    source = Path.join(dir, "node.sqlite")
    thread = %{"id" => "thread-1", "projectId" => "p", "createdAt" => "2026-09-01T12:00:00.000Z"}

    write_node_log(source, [
      {"thread", "thread-1", "thread.created", thread, at: "not a time"},
      {"thread", "thread-2", "thread.created", %{"id" => "thread-2"}, at: "not a time"}
    ])

    store = start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite"), name: nil})
    assert {:ok, %{unreadable: [], retimed: [_, _]}} = HalC2.Import.V2.run(source, store)
    path = HalC2.Store.path(store)
    created = DateTime.to_unix(~U[2026-09-01 12:00:00Z], :millisecond)
    assert [{"thread", "thread-1", _, ^created}] = changes(path, "thread-1")
    assert [{"thread", "thread-2", _, 0}] = changes(path, "thread-2")
  end

  # Upstream #30823: every reader of a thread's times would have to survive them.
  @tag :tmp_dir
  test "a thread's own times that cannot be read are its event's, and named", %{tmp_dir: dir} do
    source = Path.join(dir, "node.sqlite")
    at = "2026-09-01T12:00:00.000Z"
    good = "2026-08-01T12:00:00.000Z"

    thread = %{
      "id" => "thread-1",
      "projectId" => "p",
      "createdAt" => good,
      "updatedAt" => "yesterday",
      "archivedAt" => 7,
      "pinnedAt" => nil
    }

    old = %{"threadId" => "thread-2", "projectId" => "p", "createdAt" => "?", "updatedAt" => good}

    write_node_log(source, [
      {"thread", "thread-1", "thread.created", thread, at: at},
      # Named once, for its own time.
      {"thread", "thread-1", "thread.metadata-updated", %{thread | "archivedAt" => nil}, at: "?"},
      # Only a thread's times are read so: a message's is as it was.
      {"thread", "thread-1", "message.sent", %{"id" => "m1", "createdAt" => "yesterday"}, at: at},
      {"thread", "thread-2", "thread.created", old, at: at, version: 1},
      # One moved to v2 without the details of its version 1 events.
      {"thread", "thread-3", "thread.created", %{old | "threadId" => "thread-3"},
       at: at, version: 1},
      {"thread", "thread-3", "thread.snoozed",
       %{"threadId" => "thread-3", "snoozedUntil" => "soon", "snoozedAt" => good},
       at: at, version: 1},
      {"thread", "thread-3", "thread.created",
       %{"id" => "thread-3", "projectId" => "p", "createdAt" => good}, at: at}
    ])

    store = start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite"), name: nil})
    assert {:ok, %{unreadable: [], retimed: retimed}} = HalC2.Import.V2.run(source, store)

    assert for(e <- retimed, do: {e.stream, e.sequence, e.reason}) == [
             {"thread-1", 1, "its updatedAt and archivedAt cannot be read"},
             {"thread-1", 2, "its time cannot be read"},
             {"thread-2", 4, "its createdAt cannot be read"},
             {"thread-3", 5, "its createdAt cannot be read"},
             {"thread-3", 6, "its snoozedUntil cannot be read"}
           ]

    load = &HalC2.StreamState.load(HalC2.Store.path(store), &1)

    assert load.("thread-1").entities["thread"]["thread-1"] ==
             %{thread | "updatedAt" => at, "archivedAt" => nil}

    assert %{"m1" => %{"createdAt" => "yesterday"}} =
             HalC2.StreamState.get(load.("thread-1"), "message")

    assert %{"createdAt" => ^at, "updatedAt" => ^good} =
             load.("thread-2").entities["thread"]["thread-2"]

    assert %{"createdAt" => ^good, "snoozedUntil" => ^at, "snoozedAt" => ^good} =
             load.("thread-3").entities["thread"]["thread-3"]
  end

  # Every later event of a version 1 thread is ignored without its `thread.created`.
  @tag :tmp_dir
  test "a version 1 thread whose events' times cannot be read is imported whole",
       %{tmp_dir: dir} do
    source = Path.join(dir, "node.sqlite")
    created = "2026-09-01T12:00:00.000Z"

    write_node_log(source, [
      {"thread", "thread-1", "thread.created",
       %{
         "threadId" => "thread-1",
         "projectId" => "project-1",
         "title" => "Old",
         "createdAt" => created,
         "updatedAt" => created
       }, at: "not a time", version: 1},
      {"thread", "thread-1", "thread.message-sent",
       %{
         "messageId" => "m1",
         "threadId" => "thread-1",
         "role" => "user",
         "text" => "Hello",
         "createdAt" => created,
         "updatedAt" => created
       }, version: 1},
      {"thread", "thread-1", "thread.activity-appended", %{}, at: "not a time", version: 1}
    ])

    store = start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite"), name: nil})
    assert {:ok, report} = HalC2.Import.V2.run(source, store)
    assert for(e <- report.retimed, do: e.sequence) == [1, 3]

    loaded = HalC2.StreamState.load(HalC2.Store.path(store), "thread-1")
    assert [%{"text" => "Hello"}] = HalC2.StreamState.list(loaded, "message")
    assert %{"title" => "Old", "updatedAt" => ^created} = loaded.entities["thread"]["thread-1"]
  end

  # The details a migrated thread lacks come from its version 1 events; one that cannot
  # be read may have held some.
  @tag :tmp_dir
  test "a version 1 detail event that cannot be read is named once", %{tmp_dir: dir} do
    source = Path.join(dir, "node.sqlite")
    thread = %{"id" => "thread-1", "title" => "Moved", "projectId" => "project-1"}
    created = %{"threadId" => "thread-1", "projectId" => "project-1", "title" => "Old"}
    pinned = %{"threadId" => "thread-1", "pinnedAt" => "2026-09-01T12:00:00.000Z"}

    write_node_log(source, [
      {"thread", "thread-1", "thread.created", created, version: 1},
      {"thread", "thread-1", "thread.pinned", pinned, version: 1, at: "not a time"},
      {"thread", "thread-1", "thread.snoozed", {:raw, ~s({"snoozedUntil": "hush)}, version: 1},
      {"thread", "thread-1", "thread.settled", {:raw, "[]"}, version: 1},
      {"thread", "thread-1", "thread.created", thread},
      {"thread", "thread-1", "thread.visited", nil}
    ])

    store = start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite"), name: nil})
    assert {:ok, report} = HalC2.Import.V2.run(source, store)

    assert for(e <- report.unreadable, do: {e.stream, e.sequence, e.type}) == [
             {"thread-1", 3, "thread.snoozed"},
             {"thread-1", 4, "thread.settled"},
             {"thread-1", 6, "thread.visited"}
           ]

    refute inspect(report) =~ "hush"
    # A detail event's time is used for nothing, so nothing of that one is lost.
    assert report.retimed == []

    loaded = HalC2.StreamState.load(HalC2.Store.path(store), "thread-1")

    assert %{"pinnedAt" => "2026-09-01T12:00:00.000Z", "title" => "Moved"} =
             loaded.entities["thread"]["thread-1"]
  end

  @tag :tmp_dir
  test "a resumed import reports what the stopped one had read, once", %{tmp_dir: dir} do
    source = Path.join(dir, "node.sqlite")
    thread = %{"id" => "thread-1", "title" => "New thread", "projectId" => "project-1"}

    write_node_log(source, [
      {"thread", "thread-1", "thread.created", thread},
      {"thread", "thread-1", "thread.visited", {:raw, "{"}},
      {"thread", "thread-1", "thread.visited", Map.put(thread, "title", "A"), at: "not a time"}
    ])

    store = start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite"), name: nil})
    assert {:ok, _} = HalC2.Import.V2.run(source, store)
    tail = HalC2.Store.stream_tail(HalC2.Store.path(store), "thread-1")
    append_node_log(source, [{"thread", "thread-1", "thread.visited", nil}])

    assert {:ok, report} =
             HalC2.Import.V2.run(source, store, resume: %{"thread-1" => tail})

    assert for(e <- report.unreadable, do: e.sequence) == [2, 4]
    assert for(e <- report.retimed, do: e.sequence) == [3]
  end

  # What stops an import is told to the user and logged, so it names the error and
  # never quotes the record it tripped on.
  @tag :tmp_dir
  test "an import that fails on an event does not quote it", %{tmp_dir: dir} do
    source = Path.join(dir, "node.sqlite")
    text = %{"threadId" => "thread-1", "messageId" => "m1", "role" => "user", "text" => "a"}

    write_node_log(source, [
      {"thread", "thread-1", "thread.created", %{"threadId" => "thread-1"}, version: 1},
      {"thread", "thread-1", "thread.message-sent", Map.put(text, "streaming", true), version: 1},
      {"thread", "thread-1", "thread.message-sent",
       Map.merge(text, %{"streaming" => true, "text" => %{"hush" => 1}}), version: 1}
    ])

    store = start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite"), name: nil})

    error = assert_raise RuntimeError, fn -> HalC2.Import.V2.run(source, store) end
    assert error.message =~ ~r/^thread-1, event 3 \(thread.message-sent\) could not be imported: /
    refute error.message =~ "hush"
  end

  @tag :tmp_dir
  test "a resumed import whose stream is written during the replay is refused", %{tmp_dir: dir} do
    source = Path.join(dir, "node.sqlite")
    first = Enum.take(node_events(), 3)
    write_node_log(source, first)

    store = start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite"), name: nil})
    assert {:ok, _} = HalC2.Import.V2.run(source, store)
    tail = HalC2.Store.stream_tail(HalC2.Store.path(store), "thread-1")

    # More of the thread's history since, and a write here while the resume replays
    # (the progress report runs before anything after the skipped changes is stored).
    append_node_log(source, Enum.drop(node_events(), 3))
    foreign = HalC2.Patch.diff(nil, %{"id" => "item-foreign", "text" => "written here"})

    write_here = fn _read, _total ->
      unless Process.get(:foreign_written) do
        Process.put(:foreign_written, true)

        {:ok, _} =
          HalC2.Store.append(store, [
            {:thread, "thread-1", [{"turn-item", "item-foreign", foreign, 1}]}
          ])
      end
    end

    assert_raise HalC2.Import.V2.Refused, ~r/cannot be continued/, fn ->
      HalC2.Import.V2.run(source, store, resume: %{"thread-1" => tail}, progress: write_here)
    end

    # Nothing of the source's landed over the write here.
    {count, _} = HalC2.Store.stream_tail(HalC2.Store.path(store), "thread-1")
    assert count == elem(tail, 0) + 1
  end

  # As above, but the source has nothing after the skipped changes, so nothing is
  # left to store: the write during the replay must still be refused.
  @tag :tmp_dir
  test "a resumed import with nothing left to store whose stream is written during the replay is refused",
       %{tmp_dir: dir} do
    source = Path.join(dir, "node.sqlite")
    write_node_log(source, Enum.take(node_events(), 3))

    store = start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite"), name: nil})
    assert {:ok, _} = HalC2.Import.V2.run(source, store)
    tail = HalC2.Store.stream_tail(HalC2.Store.path(store), "thread-1")

    foreign = HalC2.Patch.diff(nil, %{"id" => "item-foreign", "text" => "written here"})

    write_here = fn _read, _total ->
      unless Process.get(:foreign_written) do
        Process.put(:foreign_written, true)

        {:ok, _} =
          HalC2.Store.append(store, [
            {:thread, "thread-1", [{"turn-item", "item-foreign", foreign, 1}]}
          ])
      end
    end

    assert_raise HalC2.Import.V2.Refused, ~r/cannot be continued/, fn ->
      HalC2.Import.V2.run(source, store, resume: %{"thread-1" => tail}, progress: write_here)
    end
  end

  # The happy path the refusals guard: stopping after a prefix and resuming
  # stores exactly what one import of the whole source stores, change for change.
  @tag :tmp_dir
  test "an import stopped after a prefix and resumed stores what one import stores",
       %{tmp_dir: dir} do
    events = node_events()
    whole = Path.join(dir, "whole.sqlite")
    write_node_log(whole, events)

    one =
      start_supervised!({HalC2.Store, path: Path.join(dir, "one.sqlite"), name: nil}, id: :one)

    assert {:ok, _} = HalC2.Import.V2.run(whole, one, only: ["thread-1"])

    for split <- [3, 20] do
      source = Path.join(dir, "split-#{split}.sqlite")
      write_node_log(source, Enum.take(events, split))

      store =
        start_supervised!(
          {HalC2.Store, path: Path.join(dir, "resumed-#{split}.sqlite"), name: nil},
          id: {:resumed, split}
        )

      assert {:ok, _} = HalC2.Import.V2.run(source, store, only: ["thread-1"])
      tail = HalC2.Store.stream_tail(HalC2.Store.path(store), "thread-1")
      append_node_log(source, Enum.drop(events, split))

      assert {:ok, _} =
               HalC2.Import.V2.run(source, store,
                 only: ["thread-1"],
                 resume: %{"thread-1" => tail}
               )

      assert changes(HalC2.Store.path(store), "thread-1") ==
               changes(HalC2.Store.path(one), "thread-1")
    end
  end

  # A write that lands after the first post-skip batch is stored (a resume with
  # more than a batch left) is refused at the next batch, not appended over.
  @tag :tmp_dir
  test "a resumed import written to after its first stored batch is refused", %{tmp_dir: dir} do
    source = Path.join(dir, "node.sqlite")
    events = many_events(2_610)
    write_node_log(source, Enum.take(events, 10))

    store = start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite"), name: nil})
    assert {:ok, _} = HalC2.Import.V2.run(source, store, only: ["thread-1"])
    tail = HalC2.Store.stream_tail(HalC2.Store.path(store), "thread-1")
    append_node_log(source, Enum.drop(events, 10))

    foreign = HalC2.Patch.diff(nil, %{"id" => "item-foreign", "text" => "written here"})

    # Progress is reported per chunk, after that chunk's flushes: at 2,500 read
    # the first post-skip batch (2,000 changes) is already stored.
    write_here = fn read, _total ->
      if read >= 2_500 and Process.get(:foreign_written) != true do
        Process.put(:foreign_written, true)

        {:ok, _} =
          HalC2.Store.append(store, [
            {:thread, "thread-1", [{"turn-item", "item-foreign", foreign, 1}]}
          ])
      end
    end

    assert_raise HalC2.Import.V2.Refused, ~r/cannot be continued/, fn ->
      HalC2.Import.V2.run(source, store,
        only: ["thread-1"],
        resume: %{"thread-1" => tail},
        progress: write_here
      )
    end

    # The first batch landed, the write here landed, and nothing after either.
    {count, _} = HalC2.Store.stream_tail(HalC2.Store.path(store), "thread-1")
    assert count == elem(tail, 0) + 2_000 + 1
  end

  # A clean resume with more than a batch left after the skip re-checks the tail
  # before each later batch, so it must expect the tail its own batches left.
  @tag :tmp_dir
  test "a resume with several batches left stores what one import stores", %{tmp_dir: dir} do
    events = many_events(5_000)
    whole = Path.join(dir, "whole.sqlite")
    write_node_log(whole, events)

    one =
      start_supervised!({HalC2.Store, path: Path.join(dir, "one.sqlite"), name: nil}, id: :one)

    assert {:ok, _} = HalC2.Import.V2.run(whole, one, only: ["thread-1"])

    source = Path.join(dir, "node.sqlite")
    write_node_log(source, Enum.take(events, 10))

    store =
      start_supervised!({HalC2.Store, path: Path.join(dir, "resumed.sqlite"), name: nil},
        id: :resumed
      )

    assert {:ok, _} = HalC2.Import.V2.run(source, store, only: ["thread-1"])
    tail = HalC2.Store.stream_tail(HalC2.Store.path(store), "thread-1")
    append_node_log(source, Enum.drop(events, 10))

    assert {:ok, _} =
             HalC2.Import.V2.run(source, store,
               only: ["thread-1"],
               resume: %{"thread-1" => tail}
             )

    assert changes(HalC2.Store.path(store), "thread-1") ==
             changes(HalC2.Store.path(one), "thread-1")
  end

  @tag :tmp_dir
  test "a resume naming a stream the source no longer has at all is refused", %{tmp_dir: dir} do
    source = Path.join(dir, "node.sqlite")
    write_node_log(source, Enum.take(node_events(), 3))
    store = start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite"), name: nil})

    # Nothing stored for it here, so naming it with nothing to skip is no resume.
    assert {:ok, _} =
             HalC2.Import.V2.run(source, store, resume: %{"thread-gone" => {0, nil}})

    assert_raise HalC2.Import.V2.Refused, ~r/thread-gone holds more here/, fn ->
      HalC2.Import.V2.run(source, store,
        only: ["thread-gone"],
        resume: %{"thread-gone" => {2, {"thread", "thread-gone", %{}, 0}}}
      )
    end
  end

  @tag :tmp_dir
  # Upstream migration 046 did the same to that install's projection, not to its log.
  test "only a thread the install's own sweep settled is settled at its last activity",
       %{tmp_dir: dir} do
    sweep = "2026-09-09T00:00:00.000Z"
    last = "2026-09-01T10:00:00.000Z"
    corrected = "2026-09-02T00:00:00.000Z"

    cases = %{
      "swept" => {"server", "server:auto-settle:1", sweep},
      "by-user" => {"client", "c-1", sweep},
      "by-server" => {"server", "server:other:1", sweep},
      "corrected" => {"server", "server:auto-settle:2", corrected},
      "unsaid" => {nil, nil, sweep}
    }

    events =
      for {id, {_, _, settled_at}} <- cases,
          {type, payload, at} <- [
            {"thread.created", %{"projectId" => "p", "title" => "Work", "createdAt" => last},
             last},
            {"thread.message-sent",
             %{
               "messageId" => "m-" <> id,
               "role" => "user",
               "text" => "hi",
               "createdAt" => last,
               "updatedAt" => last
             }, last},
            {"thread.settled", %{"settledAt" => settled_at, "updatedAt" => sweep}, sweep}
          ],
          do: {"thread", id, type, Map.put(payload, "threadId", id), [at: at, version: 1]}

    source = Path.join(dir, "node.sqlite")
    write_node_log(source, events)
    {:ok, db} = Sqlite3.open(source)
    :ok = Sqlite3.execute(db, "ALTER TABLE orchestration_events ADD COLUMN actor_kind TEXT")
    :ok = Sqlite3.execute(db, "ALTER TABLE orchestration_events ADD COLUMN command_id TEXT")

    for {id, {actor, command, _}} <- cases, actor != nil do
      :ok =
        Sqlite3.execute(db, """
        UPDATE orchestration_events SET actor_kind = '#{actor}', command_id = '#{command}'
        WHERE stream_id = '#{id}'
        """)
    end

    :ok = Sqlite3.close(db)
    store = start_supervised!({HalC2.Store, path: Path.join(dir, "hal.sqlite"), name: nil})
    {:ok, _} = HalC2.Import.V2.run(source, store)

    settled =
      for {id, _} <- cases, into: %{} do
        state = HalC2.StreamState.load(HalC2.Store.path(store), id)
        {id, HalC2.StreamState.get(state, "thread")[id]["settledAt"]}
      end

    assert settled == %{
             "swept" => last,
             "by-user" => sweep,
             "by-server" => sweep,
             "corrected" => corrected,
             "unsaid" => sweep
           }
  end

  defp node_events do
    thread = %{"id" => "thread-1", "title" => "New thread", "projectId" => "project-1"}
    item = %{"id" => "item-1", "type" => "reasoning", "status" => "running", "text" => ""}

    streamed =
      for n <- 1..30 do
        {"thread", "thread-1", "turn-item.updated",
         %{item | "text" => Enum.map_join(1..n, " ", &"tok#{&1}")}}
      end

    done = %{item | "status" => "completed", "text" => "final"}

    [
      {"project", "project-1", "project.created",
       %{"projectId" => "project-1", "title" => "hal-c2"}},
      {"thread", "thread-1", "thread.created", thread},
      {"thread", "thread-1", "thread.visited", thread}
    ] ++
      streamed ++
      [
        {"thread", "thread-1", "turn-item.updated", done},
        {"thread", "thread-1", "thread.visited", Map.put(thread, "title", "Renamed")},
        {"thread", "thread-1", "provider-session.attached",
         %{"id" => "ps-1", "status" => "ready"}},
        {"thread", "thread-1", "provider-session.updated",
         %{"id" => "ps-2", "status" => "ready"}},
        {"thread", "thread-1", "provider-session.detached",
         %{"providerSessionId" => "ps-1", "detachedAt" => "now"}},
        {"thread", "thread-1", "provider-session.detached",
         %{"providerSessionId" => "ps-3", "detachedAt" => "now"}}
      ]
  end

  # One thread and `n - 1` streamed updates of one item, each a change of its own.
  defp many_events(n) do
    thread = %{"id" => "thread-1", "title" => "New thread", "projectId" => "project-1"}
    item = %{"id" => "item-1", "type" => "reasoning", "status" => "running", "text" => ""}

    [{"thread", "thread-1", "thread.created", thread}] ++
      for i <- 1..(n - 1),
          do: {"thread", "thread-1", "turn-item.updated", %{item | "text" => "tok#{i}"}}
  end

  # The stored changes, in order, without their store-local sequences.
  defp changes(path, stream_id) do
    HalC2.Store.reduce_stream(path, stream_id, 0, [], fn event, acc ->
      [{event.kind, event.entity, event.patch, event.at} | acc]
    end)
    |> Enum.reverse()
  end

  defp write_node_log(path, events) do
    {:ok, db} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(db, """
      CREATE TABLE orchestration_events (
        sequence INTEGER PRIMARY KEY AUTOINCREMENT, aggregate_kind TEXT, stream_id TEXT,
        event_type TEXT, payload_json TEXT, occurred_at TEXT, application_event_version INTEGER)
      """)

    insert_events(db, events)
    Sqlite3.close(db)
  end

  defp append_node_log(path, events) do
    {:ok, db} = Sqlite3.open(path)
    insert_events(db, events)
    Sqlite3.close(db)
  end

  # `{aggregate, stream, type, payload}`, and options where it is not logged as usual:
  # `:at`, its time as stored, and `:version`.
  # In one transaction: thousands of separate commits take minutes on a slow disk.
  defp insert_events(db, events) do
    :ok = Sqlite3.execute(db, "BEGIN")

    {:ok, stmt} =
      Sqlite3.prepare(
        db,
        "INSERT INTO orchestration_events (aggregate_kind, stream_id, event_type, payload_json, occurred_at, application_event_version) VALUES (?1, ?2, ?3, ?4, ?5, ?6)"
      )

    for event <- events do
      {agg, stream, type, payload, opts} =
        if tuple_size(event) == 4, do: Tuple.insert_at(event, 4, []), else: event

      :ok =
        Sqlite3.bind(stmt, [
          agg,
          stream,
          type,
          payload_json(payload),
          Keyword.get(opts, :at, "2026-09-01T12:00:00.000Z"),
          Keyword.get(opts, :version, if(agg == "project", do: nil, else: 2))
        ])

      :done = Sqlite3.step(db, stmt)
    end

    :ok = Sqlite3.release(db, stmt)
    Sqlite3.execute(db, "COMMIT")
  end

  # `{:raw, text}` is stored as it is, as a damaged log holds it.
  defp payload_json({:raw, text}), do: text
  defp payload_json(payload), do: IO.iodata_to_binary(JSON.encode_to_iodata!(payload))
end
