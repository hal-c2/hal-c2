defmodule HalC2.DamagedPatchesTest do
  # Uses the MC-wide named Store, Streams, and Shell processes.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Exqlite.Sqlite3
  alias HalC2.{Doctor, Projection, Search, Space, Store, StreamState, Streams}
  alias HalC2.Store.Compaction

  @moduletag :tmp_dir

  # JSON objects no `HalC2.Patch` ever is, which a decoder alone takes.
  @wrong_shapes [
    ~s({"s":"text"}),
    ~s({"s":[1]}),
    ~s({"s":null,"q":true}),
    ~s({"a":"text"}),
    ~s({"a":{"text":1}}),
    ~s({"a":{"text":null}}),
    ~s({"u":"text"}),
    ~s({"u":{"text":true}}),
    ~s({"u":[1]}),
    ~s({"d":1}),
    ~s({"q":"yes","s":{"text":"x"}}),
    ~s({"x":{"text":"y"}})
  ]

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "hal-c2.sqlite")
    start_supervised!({Store, path: path})
    start_supervised!(Streams)
    start_supervised!(HalC2.Shell)
    %{path: path}
  end

  defp thread(id) do
    at = "2026-11-01T10:00:00.000Z"

    {"thread", id,
     %{
       "s" => %{
         "id" => id,
         "projectId" => "p1",
         "title" => "Damaged",
         "createdAt" => at,
         "updatedAt" => at
       }
     }}
  end

  defp message(id, text, fields \\ %{}) do
    {"message", id,
     %{
       "s" =>
         Map.merge(
           %{
             "id" => id,
             "role" => "user",
             "text" => text,
             "createdAt" => "2026-11-01T10:00:01.000Z"
           },
           fields
         )
     }}
  end

  # What a bad disk or a stray write leaves in a row, written past the store.
  defp damage(path, seq, patch),
    do: sql!(path, "UPDATE events SET patch = ?1 WHERE seq = ?2", [patch, seq])

  defp sql!(path, sql, args \\ []) do
    {:ok, db} = Sqlite3.open(path)
    {:ok, stmt} = Sqlite3.prepare(db, sql)
    :ok = Sqlite3.bind(stmt, args)
    :done = Sqlite3.step(db, stmt)
    :ok = Sqlite3.release(db, stmt)
    :ok = Sqlite3.close(db)
  end

  # Every process the MC has over the store, stopped and started again.
  defp restart(path) do
    stop(path)
    start(path)
  end

  defp stop(_path),
    do: for(child <- [HalC2.Shell, Streams, Store], do: :ok = stop_supervised(child))

  defp start(path) do
    start_supervised!({Store, path: path})
    start_supervised!(Streams)
    start_supervised!(HalC2.Shell)
  end

  defp found(query) do
    {:ok, %{"matches" => matches}} = Search.threads(%{"query" => query})
    Enum.map(matches, & &1["threadId"])
  end

  # hal-c2/hal-c2#3082
  test "a stored patch of the wrong shape costs its own row and nothing else", %{path: path} do
    {:ok, 4} =
      Store.append([
        {:thread, "t1",
         [
           thread("t1"),
           message("m1", "one"),
           {"message", "m1", %{"a" => %{"text" => " two"}}},
           message("m2", "kept")
         ]}
      ])

    for patch <- @wrong_shapes do
      damage(path, 3, patch)
      state = with_log(fn -> StreamState.load(path, "t1") end) |> elem(0)

      assert state.seq == 4, patch
      assert %{"m1" => %{"text" => "one"}, "m2" => _} = StreamState.get(state, "message"), patch
    end
  end

  # hal-c2/hal-c2#3082: every patch here is one an MC could have written; only the
  # entity it lands on says it cannot be.
  test "an append to what is not a text costs its own row and nothing else", %{path: path} do
    {:ok, 5} =
      Store.append([
        {:thread, "t1",
         [
           thread("t1"),
           message("m1", "one"),
           {"message", "m1", %{"s" => %{"text" => "two"}}},
           {"message", "m1", %{"a" => %{"text" => " three"}}},
           message("m2", "kept")
         ]}
      ])

    damage(path, 3, ~s({"s":{"text":2}}))
    {state, log} = with_log(fn -> StreamState.load(path, "t1") end)

    assert state.seq == 5
    assert %{"m1" => %{"text" => 2}, "m2" => _} = StreamState.get(state, "message")
    assert [_] = Regex.scan(~r/unreadable patch at seq 4 of stream t1 \(message m1\)/, log)
  end

  # hal-c2/hal-c2#3082
  test "the MC starts on a thread with a damaged patch, and the thread opens", %{path: path} do
    {:ok, _} =
      Streams.commit("t1", :thread, [
        thread("t1"),
        message("m1", "lost"),
        message("m2", "queued"),
        {"run", "r1",
         %{"s" => %{"id" => "r1", "ordinal" => 1, "status" => "queued", "userMessageId" => "m2"}}}
      ])

    damage(path, 2, ~s({"s":"text"}))
    sql!(path, "DELETE FROM hot_snapshots")

    {_, log} =
      with_log(fn ->
        restart(path)
        HalC2.Orchestration.Recovery.run()
        send(self(), {:state, Streams.Server.state(Streams.ensure("t1"))})
      end)

    assert_received {:state, state}
    assert %{"m2" => %{"text" => "queued"}} = messages = StreamState.get(state, "message")
    refute messages["m1"]
    assert [_] = Regex.scan(~r/unreadable patch at seq 2 of stream t1 \(message m1\)/, log)
  end

  # hal-c2/hal-c2#3083
  test "search does not find a message whose patch is damaged", %{path: path} do
    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      Streams.commit("t1", :thread, [
        thread("t1"),
        message("m1", "the hidden walrus"),
        message("m2", "the visible otter")
      ])

    assert_receive {:hal_c2_shell, {:rows, _, [{"t1", _}]}}, HalC2.Test.Wait.ms()
    assert found("walrus") == ["t1"]

    damage(path, 2, ~s({"s":{"id":"m1","te))
    sql!(path, "DELETE FROM hot_snapshots")

    capture_log(fn ->
      restart(path)
      send(self(), {:opened, Streams.Server.state(Streams.ensure("t1"))})
      send(self(), {:found, found("walrus"), found("otter")})
    end)

    assert_received {:opened, state}
    assert Map.keys(StreamState.get(state, "message")) == ["m2"]
    assert_received {:found, [], ["t1"]}
  end

  # hal-c2/hal-c2#3082: a thread that lost the row that made something still has the
  # later changes to it, as an entity short of fields.
  test "the MC starts whichever row of a thread is damaged", %{path: path} do
    at = "2026-11-01T10:00:00.000Z"

    run = %{
      "id" => "r1",
      "ordinal" => 1,
      "status" => "running",
      "userMessageId" => "m1",
      "rootNodeId" => "n1",
      "requestedAt" => at
    }

    item = %{"id" => "i1", "runId" => "r1", "nodeId" => "n1", "type" => "assistant_message"}

    {:ok, last} =
      Streams.commit("t1", :thread, [
        thread("t1"),
        message("m1", "hello"),
        {"run", "r1", %{"s" => run}},
        {"run-attempt", "a1", %{"s" => %{"id" => "a1", "runId" => "r1", "status" => "running"}}},
        {"execution-node", "n1",
         %{"s" => %{"id" => "n1", "runId" => "r1", "status" => "running"}}},
        {"turn-item", "i1", %{"s" => Map.merge(item, %{"ordinal" => 1, "text" => "He"})}},
        message("m2", "He", %{"role" => "assistant", "streaming" => true}),
        {"message", "m2", %{"a" => %{"text" => "llo"}}},
        {"turn-item", "i1", %{"a" => %{"text" => "llo"}}},
        {"message", "m2", %{"s" => %{"streaming" => false}}},
        {"run", "r1", %{"s" => %{"status" => "completed"}}},
        {"thread", "t1", %{"s" => %{"title" => "Renamed"}}}
      ])

    rows = Store.reduce_stream(path, "t1", 0, [], &[{&1.seq, JSON.encode!(&1.patch)} | &2])

    for {seq, whole} <- rows, damaged <- [~s({"s":"text"}), ~s({"s":{"text":7,"id":3}})] do
      damage(path, seq, damaged)
      sql!(path, "DELETE FROM hot_snapshots")
      sql!(path, "DELETE FROM shell")

      capture_log(fn ->
        restart(path)
        HalC2.Orchestration.Recovery.run()
        state = Streams.Server.state(Streams.ensure("t1"))
        send(self(), {:row, Projection.row(path, "t1", state), state.seq})
      end)

      assert_received {:row, _row, seq_after} when seq_after >= last, "row #{seq}, #{damaged}"
      # The sidebar may still be reading the thread as it stops.
      capture_log(fn ->
        for child <- [HalC2.Shell, Streams], do: :ok = stop_supervised(child)
      end)

      # What recovery wrote about the damaged thread, and the damage.
      sql!(path, "DELETE FROM events WHERE seq > #{last}")
      damage(path, seq, whole)
      start_supervised!(Streams)
      start_supervised!(HalC2.Shell)
    end
  end

  # hal-c2/hal-c2#3083: nothing opens the thread before the search does.
  test "search does not find it in a thread that was not opened since", %{path: path} do
    lose_walrus(path)

    capture_log(fn ->
      restart(path)
      assert Registry.lookup(HalC2.Streams.Registry, "t1") == []
      send(self(), {:found, found("walrus"), found("otter"), found("walrus")})
    end)

    assert_received {:found, [], ["t1"], []}
  end

  # hal-c2/hal-c2#3083: the row is back from a backup, after the thread was read without it.
  test "the doctor brings back a message whose row is restored", %{path: path} do
    whole = lose_walrus(path)

    capture_log(fn ->
      restart(path)
      send(self(), {:found, found("walrus")})
    end)

    assert_received {:found, []}
    stop(path)
    assert {:ok, "Nothing to repair"} = Doctor.command(["--fix"], path: path)

    damage(path, 2, whole)
    assert {:ok, report} = Doctor.command(["--fix"], path: path)
    assert report =~ "Checked the projections: 1 problem"
    assert report =~ "again: they match the log"

    start(path)
    assert found("walrus") == ["t1"]
    state = Streams.Server.state(Streams.ensure("t1"))
    assert %{"m1" => %{"text" => "the hidden walrus"}} = StreamState.get(state, "message")
    assert state.damaged == []
  end

  # The index forgot the message, so a state that says why must outlast an MC that is killed.
  test "the doctor brings it back after an MC that had no time to stop", %{path: path} do
    {:ok, 1} = Streams.commit("t1", :thread, [thread("t1")])
    restart(path)
    # The first load of a thread leaves a snapshot, and the next ones start at it.
    Streams.ensure("t1")
    assert Store.snapshot_seq(path, "t1") == 1

    {:ok, 2} = Streams.commit("t1", :thread, [message("m1", "the hidden walrus")])
    kill("t1")
    [_, m1] = events(path)
    damage(path, 2, ~s({"s":{"id":"m1","te))

    capture_log(fn ->
      restart(path)
      send(self(), {:found, found("walrus")})
      kill("t1")
    end)

    assert_received {:found, []}
    stop(path)
    damage(path, 2, JSON.encode!(m1.patch))
    assert {:repaired, "t1"} in Projection.Check.run(path)
    assert {:ok, _report} = Doctor.command(["--fix"], path: path)
    start(path)
    assert found("walrus") == ["t1"]
  end

  defp kill(id) do
    server = Streams.ensure(id)
    ref = Process.monitor(server)
    Process.exit(server, :kill)
    assert_receive {:DOWN, ^ref, _, _, :killed}, 1_000
  end

  # Commits a thread that search finds, then damages its message `m1`; the row as it was.
  defp lose_walrus(path) do
    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      Streams.commit("t1", :thread, [
        thread("t1"),
        message("m1", "the hidden walrus"),
        message("m2", "the visible otter")
      ])

    assert_receive {:hal_c2_shell, {:rows, _, [{"t1", _}]}}, HalC2.Test.Wait.ms()
    assert found("walrus") == ["t1"]
    [_, m1, _] = events(path)
    damage(path, 2, ~s({"s":{"id":"m1","te))
    sql!(path, "DELETE FROM hot_snapshots")
    JSON.encode!(m1.patch)
  end

  defp events(path),
    do: path |> Store.reduce_stream("t1", 0, [], &[&1 | &2]) |> Enum.reverse()

  # What each kind of client holds after a snapshot or a replay: entities by key.
  defp received(entities, id) do
    receive do
      {:hal_c2_stream, ^id, {:snapshot, _, _, rows, :done, meta}} ->
        received(rows(rows), id) |> Map.put_new(:handle, meta.handle)

      {:hal_c2_stream, ^id, {:snapshot, _, _, rows, :done}} ->
        received(rows(rows), id)

      {:hal_c2_stream, ^id, {:events, events}} ->
        received(replayed(entities, events), id)

      {:hal_c2_stream, ^id, {:events, events, _seq}} ->
        received(replayed(entities, events), id)

      {:hal_c2_stream, ^id, {:live, seq}} ->
        %{entities: entities, seq: seq}

      {:hal_c2_stream, ^id, {:live, seq, handle}} ->
        %{entities: entities, seq: seq, handle: handle}
    after
      1_000 -> flunk("the stream never went live")
    end
  end

  defp rows(rows), do: Map.new(rows, fn {kind, id, entity} -> {{kind, id}, entity} end)

  defp replayed(entities, events) do
    Enum.reduce(events, entities, fn e, entities ->
      Map.put(
        entities,
        {e.kind, e.entity},
        HalC2.Patch.apply(entities[{e.kind, e.entity}], e.patch)
      )
    end)
  end

  # hal-c2/hal-c2#3082: the client had the row before it was damaged, or missed it.
  test "a client that resumes holds what the MC holds, wherever it was", %{path: path} do
    changes = [
      {"note", "n1", %{"s" => %{"text" => "one"}}},
      {"note", "n1", %{"s" => %{"text" => "two"}}},
      {"note", "n1", %{"a" => %{"text" => " three"}}},
      {"note", "n2", %{"s" => %{"text" => "kept"}}}
    ]

    {:ok, last} = Streams.commit("t1", :thread, changes)
    whole = events(path)

    # Each leaves the third row an append to what is not a text, or damages a row itself.
    for {seq, patch} <- [{2, ~s({"s":{"text":2}})}, {1, ~s({"s":7})}, {3, "torn"}],
        reloaded? <- [false, true] do
      damage(path, seq, patch)

      if reloaded? do
        sql!(path, "DELETE FROM hot_snapshots")
        capture_log(fn -> restart(path) end)
      end

      capture_log(fn ->
        now = entities(Streams.Server.state(Streams.ensure("t1")))

        for offset <- 0..last, handle <- [:none, Streams.Server.handle(), :plain] do
          held = whole |> Enum.take(offset) |> then(&replayed(%{}, &1))

          if handle == :plain,
            do: Streams.subscribe("t1", self(), offset),
            else:
              Streams.subscribe(
                "t1",
                self(),
                offset,
                if(handle == :none, do: %{}, else: %{handle: handle})
              )

          got = received(held, "t1")
          assert got.entities == now, inspect({seq, patch, reloaded?, offset, handle})
          :ok = Streams.unsubscribe("t1", self())

          # Under the handle it is given now, it resumes again as any client does.
          if handle != :plain do
            :ok = Streams.subscribe("t1", self(), got.seq, %{handle: got.handle})
            assert received(got.entities, "t1") == got
            refute_received {:hal_c2_stream, "t1", {:snapshot, _, _, _, _, _}}
            :ok = Streams.unsubscribe("t1", self())
          end
        end
      end)

      damage(path, seq, JSON.encode!(Enum.at(whole, seq - 1).patch))
      sql!(path, "DELETE FROM hot_snapshots")
      restart(path)
    end
  end

  defp entities(state), do: state |> StreamState.rows() |> rows()

  # hal-c2/hal-c2#3082: what no load could read must never get into the log.
  test "a commit that does not apply fails its caller and stores nothing", %{path: path} do
    {:ok, 2} =
      Streams.commit("t1", :thread, [thread("t1"), {"note", "n1", %{"s" => %{"v" => 1}}}])

    server = Streams.ensure("t1")
    :ok = Streams.subscribe("t1", self(), 2)
    assert %{seq: 2} = received(%{}, "t1")

    good = {"note", "n2", %{"s" => %{"text" => "x"}}}

    for bad <- [
          [{"note", "n1", %{"a" => %{"v" => "x"}}}],
          [{"note", "n1", %{"s" => "text"}}],
          [{"note", "n1", %{"x" => 1}}],
          [{"note", "n1", :gone}],
          # Only the change before it says it cannot be.
          [{"note", "n2", %{"s" => %{"text" => 1}}}, {"note", "n2", %{"a" => %{"text" => "x"}}}]
        ] do
      log =
        capture_log(fn ->
          assert_raise ArgumentError, ~r/does not apply/, fn ->
            Streams.commit("t1", :thread, [good | bad])
          end

          assert_raise ArgumentError, ~r/does not apply/, fn ->
            Streams.transact("t1", :thread, fn _ -> {[good | bad], :ok} end)
          end
        end)

      assert log =~ "refused a commit"
    end

    assert Streams.ensure("t1") == server
    assert length(events(path)) == 2
    refute_received {:hal_c2_stream, "t1", _}
    assert {:ok, 3} = Streams.commit("t1", :thread, [good])
    assert_receive {:hal_c2_stream, "t1", {:events, [%{seq: 3}]}}
  end

  test "the store itself takes no patch of the wrong shape", %{path: path} do
    capture_log(fn ->
      assert {:error, _} =
               Store.append([{:thread, "t1", [thread("t1"), {"note", "n1", %{"s" => 1}}]}])
    end)

    assert events(path) == []
  end

  # Rewritten without the row, the entity could not take it back.
  test "compaction leaves an entity with a damaged row as it is", %{path: path} do
    stream = fn id ->
      [
        message(id, "", %{"streaming" => true}),
        {"message", id, %{"a" => %{"text" => "a"}}},
        {"message", id, %{"a" => %{"text" => "b"}}},
        {"message", id, %{"s" => %{"streaming" => false}}}
      ]
    end

    {:ok, 9} = Store.append([{:thread, "t1", [thread("t1") | stream.("m1") ++ stream.("m2")]}])
    whole = Enum.at(events(path), 2)
    damage(path, 3, ~s({"a":{"text":1}}))

    capture_log(fn -> assert %{events: 2} = Compaction.run(Store, all: true) end)
    damage(path, 3, JSON.encode!(whole.patch))

    messages = path |> StreamState.load("t1") |> StreamState.get("message")
    assert %{"m1" => %{"text" => "ab"}, "m2" => %{"text" => "ab"}} = messages
    assert for(%{entity: "m1", seq: seq} <- events(path), do: seq) == [2, 3, 4, 5]
  end

  test "a page's history reads past a damaged row, as the page does", %{path: path} do
    {:ok, %{"id" => space}} = Space.create("Research")
    {:ok, %{"id" => page}} = Space.create_page(space, "Roadmap", nil)
    write = &Space.insert_block(space, page, %{"kind" => "paragraph", "text" => &1}, :last)
    {:ok, _} = write.("kept")
    {:ok, %{"id" => lost}} = write.("lost")
    seq = Streams.sequence(Space.stream_id(space))

    for patch <- [~s({"s":"text"}), ~s({"s":null}), ~s({"s":{"pageId":"#{page}","text":1}})] do
      damage(path, seq, patch)

      # The append builds on the row before it.
      {:ok, _} =
        Store.append([
          {:space, Space.stream_id(space), [{"block", lost, %{"a" => %{"text" => "!"}}}]}
        ])

      capture_log(fn ->
        assert {:ok, %{versions: [%{version: version} | _]}} = Space.page_versions(space, page)
        assert {:ok, %{blocks: blocks}} = Space.History.read(space, page, version)
        assert "kept" in Enum.map(blocks, & &1["text"])
      end)
    end
  end
end
