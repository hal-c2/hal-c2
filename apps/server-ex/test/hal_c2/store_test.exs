defmodule HalC2.StoreTest do
  use ExUnit.Case, async: false

  alias Exqlite.Sqlite3
  alias HalC2.Store
  alias HalC2.Test.{HeldMigrations, Wait}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "hal-c2.sqlite")
    start_supervised!({Store, path: path})
    %{path: path}
  end

  defp change(id), do: {"thread", id, %{"s" => %{"id" => id}}}

  defp slow_after(ms) do
    Application.put_env(:hal_c2, :store_slow_write_ms, ms)
    on_exit(fn -> Application.delete_env(:hal_c2, :store_slow_write_ms) end)
  end

  # #1035: a store a wider home left readable by other OS users is tightened
  # when the MC opens it, its WAL and SHM with it.
  test "opening a store makes its files readable by their owner alone", %{path: path} do
    assert {:ok, _} = Store.append([{:thread, "t1", [change("t1")]}])

    # The checkpointer closes its own connection once the store is down, and the
    # last connection to close deletes the WAL and SHM: wait for it, or a file
    # found here can be gone by the chmod.
    checkpointer = Process.monitor(:sys.get_state(Store).checkpointer)
    :ok = stop_supervised(Store)
    assert_receive {:DOWN, ^checkpointer, :process, _, _}, 5_000

    # A connection closed late (one a reader left to its garbage collection) can still
    # take the WAL and SHM away here.
    for file <- [path, path <> "-wal", path <> "-shm"] do
      assert File.chmod(file, 0o644) in [:ok, {:error, :enoent}]
    end

    start_supervised!({Store, path: path})

    for file <- [path, path <> "-wal", path <> "-shm"], File.exists?(file) do
      assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600, file
    end
  end

  test "an append that writes nothing reports the end of the log" do
    assert {:ok, 0} = Store.append([])
    {:ok, last} = Store.append([{:thread, "t1", [change("t1"), change("t1")]}])

    assert {:ok, ^last} = Store.append([])
    assert {:ok, ^last} = Store.append([{:thread, "t2", []}])
  end

  test "a write waits for a store that is restarting", %{path: path} do
    :ok = stop_supervised(Store)
    write = Task.async(fn -> Store.append([{:thread, "t1", [change("t1")]}]) end)
    start_supervised!({Store, path: path})

    assert {:ok, 1} = Task.await(write)
  end

  # A stream's sidebar write was queued at the store when the thread-move property
  # restarted it, and took the stream down with it (hal-c2/hal-c2#399).
  test "a write the store is stopped before taking waits for it to restart", %{path: path} do
    store = Process.whereis(Store)
    :ok = :sys.suspend(store)
    :erlang.trace(store, true, [:receive])
    write = Task.async(fn -> Store.append([{:thread, "t1", [change("t1")]}]) end)
    assert_receive {:trace, ^store, :receive, {:"$gen_call", _, {:append, _, _}}}

    :ok = stop_supervised(Store)
    start_supervised!({Store, path: path})

    assert {:ok, 1} = Task.await(write)
    assert [%{id: "t1"}] = Store.list_streams(path)
  end

  test "a write queued at a store stopped with a {:shutdown, _} reason waits for it too",
       %{path: path} do
    store = Process.whereis(Store)
    ref = Process.monitor(store)
    :ok = :sys.suspend(store)
    :erlang.trace(store, true, [:receive])
    write = Task.async(fn -> Store.append([{:thread, "t1", [change("t1")]}]) end)
    assert_receive {:trace, ^store, :receive, {:"$gen_call", _, {:append, _, _}}}

    # The test's supervisor starts it again.
    :ok = GenServer.stop(store, {:shutdown, :moved})
    assert_receive {:DOWN, ^ref, :process, ^store, {:shutdown, :moved}}, 5_000

    assert {:ok, 1} = Task.await(write)
    assert [%{id: "t1"}] = Store.list_streams(path)
  end

  # The last connection to close takes the WAL away. The state is held here, so a statement
  # the store left would never be collected, and would keep its connection open.
  test "a store that has stopped has closed its file", %{path: path} do
    assert {:ok, 1} = Store.append([{:thread, "t1", [change("t1")]}])
    state = :sys.get_state(Store)
    checkpointer = Process.monitor(state.checkpointer)

    :ok = stop_supervised(Store)
    assert_receive {:DOWN, ^checkpointer, :process, _, _}, 5_000

    refute File.exists?(path <> "-wal")
    assert %{path: ^path} = state
  end

  # Without the trap the stop would kill the store inside the call: before its COMMIT
  # the write is lost to this caller, and after it a retry would append it twice.
  test "a write the store has taken when it is stopped is answered before it stops",
       %{path: path} do
    # Under a supervisor of the test's own, which another process can stop it with.
    :ok = stop_supervised(Store)

    sup =
      start_supervised!(%{
        id: :store_sup,
        start: {Supervisor, :start_link, [[{Store, path: path}], [strategy: :one_for_one]]},
        type: :supervisor
      })

    store = Process.whereis(Store)
    # Another connection holds the write lock, so the store's append waits inside its
    # BEGIN IMMEDIATE until this test lets it go. That wait is bounded by the
    # store's `busy_timeout = 5000`: the gap between the `:call` trace below
    # and the ROLLBACK is the whole budget, so on a loaded box this test can
    # fail with the store crashing on the timed-out BEGIN instead — if it
    # flakes, that is the first place to look.
    {:ok, db} = Sqlite3.open(path)
    :ok = Sqlite3.execute(db, "BEGIN IMMEDIATE")
    :erlang.trace(store, true, [:call, :receive])
    :erlang.trace_pattern({Sqlite3, :execute, 2}, [{[:_, "BEGIN IMMEDIATE"], [], []}], [])

    # Even when an assertion below fails: the trace pattern is global, and the second
    # connection would hold the file of a test that is already over.
    on_exit(fn ->
      :erlang.trace_pattern({Sqlite3, :execute, 2}, false, [])
      Sqlite3.close(db)
    end)

    write = Task.async(fn -> Store.append([{:thread, "t1", [change("t1")]}]) end)
    assert_receive {:trace, ^store, :call, {Sqlite3, :execute, [_, "BEGIN IMMEDIATE"]}}

    stop = Task.async(fn -> Supervisor.terminate_child(sup, Store) end)
    assert_receive {:trace, ^store, :receive, {:EXIT, _, :shutdown}}
    :ok = Sqlite3.execute(db, "ROLLBACK")

    assert {:ok, 1} = Task.await(write)
    assert :ok = Task.await(stop)
    refute Process.whereis(Store)
    :erlang.trace_pattern({Sqlite3, :execute, 2}, false, [])
    Sqlite3.close(db)

    assert [%{id: "t1"}] = Store.list_streams(path)
    assert [_] = Store.reduce_stream(path, "t1", 0, [], &[&1 | &2], [])
  end

  test "an append to a database another connection keeps locked is refused, and the store stays",
       %{path: path} do
    store = Process.whereis(Store)
    # A short wait inside SQLite, so the bounded retries give up at once
    # instead of after the production 5 s a try.
    :sys.replace_state(store, fn state ->
      :ok = Sqlite3.execute(state.db, "PRAGMA busy_timeout = 50")
      state
    end)

    {:ok, db} = Sqlite3.open(path)
    :ok = Sqlite3.execute(db, "BEGIN IMMEDIATE")

    try do
      assert {:error, "database is locked"} =
               Store.append([{:thread, "t1", [change("t1")]}])

      assert Process.whereis(Store) == store
    after
      :ok = Sqlite3.execute(db, "ROLLBACK")
      Sqlite3.close(db)
    end

    # Nothing was written, and the same store takes the append now.
    assert {:ok, 1} = Store.append([{:thread, "t1", [change("t1")]}])
    assert Process.whereis(Store) == store
  end

  # The last connection to a store closing folds the WAL in with the file to itself, which
  # on a busy disk outlasts SQLite's own two-second wait. The file is one no reader of
  # another test has a connection to, or it could not be held alone.
  test "a store opened while the one before it still closes waits for it", %{tmp_dir: dir} do
    :ok = stop_supervised(Store)
    path = Path.join(dir, "closing.sqlite")

    {:ok, db} = Sqlite3.open(path)
    :ok = Sqlite3.execute(db, "PRAGMA locking_mode = EXCLUSIVE")
    :ok = Sqlite3.execute(db, "PRAGMA journal_mode = WAL")
    :ok = Sqlite3.execute(db, "BEGIN IMMEDIATE; COMMIT")
    {:ok, _} = :timer.apply_after(2_500, Sqlite3, :close, [db])

    start_supervised!({Store, path: path})
    assert {:ok, 1} = Store.append([{:thread, "t1", [change("t1")]}])
  end

  test "a store updated in place from before it trapped exits traps them after the update" do
    store = Process.whereis(Store)

    # What the version before was: a store that did not trap exits.
    :sys.replace_state(store, fn state ->
      Process.flag(:trap_exit, false)
      state
    end)

    assert {:trap_exit, false} = Process.info(store, :trap_exit)

    # What a release upgrade (`{update, M, {advanced, []}}`) does for a process whose module changed.
    :ok = :sys.suspend(store)
    :ok = :sys.change_code(store, Store, nil, :hot)
    :ok = :sys.resume(store)

    assert {:trap_exit, true} = Process.info(store, :trap_exit)
    assert {:ok, 1} = Store.append([{:thread, "t1", [change("t1")]}])
  end

  test "the store's shutdown gives the calls in hand a minute" do
    assert Store.child_spec(path: "hal-c2.sqlite").shutdown == 60_000
  end

  # A write that took more than a minute exited its caller, and a running turn
  # with it, on a disk that was only slow (hal-c2/hal-c2#644).
  @tag capture_log: true
  test "a write to a slow store waits for it, and says so once", %{path: path} do
    slow_after(0)
    HalC2.Test.LogTap.attach()
    store = Process.whereis(Store)
    :ok = :sys.suspend(store)
    write = Task.async(fn -> Store.append([{:thread, "t1", [change("t1")]}]) end)

    assert_receive {:logged, :warning, "a store append has waited 0 ms" <> _}
    :ok = :sys.resume(store)

    assert {:ok, 1} = Task.await(write)
    # Only the store's own warnings: the tap hears the whole node, and another
    # test's leftover retry may log meanwhile.
    refute_received {:logged, _, "a store append" <> _}
    assert [%{id: "t1"}] = Store.list_streams(path)
  end

  @tag capture_log: true
  test "a store that dies under a waiting write still ends it" do
    store = Process.whereis(Store)
    :ok = :sys.suspend(store)
    :erlang.trace(store, true, [:receive])
    {writer, ref} = spawn_monitor(fn -> Store.append([{:thread, "t1", [change("t1")]}]) end)
    assert_receive {:trace, ^store, :receive, {:"$gen_call", _, {:append, _, _}}}

    Process.exit(store, :kill)

    assert_receive {:DOWN, ^ref, :process, ^writer,
                    {:killed, {GenServer, :call, [Store, {:append, _, _}, :infinity]}}}
  end

  test "an EXIT-shaped message naming another process leaves the store running",
       %{path: path} do
    store = Process.whereis(Store)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(store, {:EXIT, self(), :boom})
        assert {:ok, 1} = Store.append([{:thread, "t1", [change("t1")]}])
      end)

    assert log =~ "the store ignored an unexpected message: {:EXIT,"
    assert Process.whereis(Store) == store
    assert [%{id: "t1"}] = Store.list_streams(path)
  end

  test "a stray message leaves the store running", %{path: path} do
    store = Process.whereis(Store)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(store, :unexpected)
        assert {:ok, 1} = Store.append([{:thread, "t1", [change("t1")]}])
      end)

    assert log =~ "the store ignored an unexpected message: :unexpected"
    assert Process.whereis(Store) == store
    assert [%{id: "t1"}] = Store.list_streams(path)
  end

  @tag capture_log: true
  test "a checkpointer that dies takes the store down, and its writes survive the restart",
       %{path: path} do
    store = Process.whereis(Store)
    ref = Process.monitor(store)
    {:ok, 1} = Store.append([{:thread, "t1", [change("t1")]}])

    Process.exit(:sys.get_state(store).checkpointer, :boom)
    assert_receive {:DOWN, ^ref, :process, ^store, :boom}, 5_000

    # The test's supervisor starts it again, and the write waits for it.
    assert {:ok, 2} = Store.append([{:thread, "t2", [change("t2")]}])
    assert Enum.map(Store.list_streams(path), & &1.id) |> Enum.sort() == ["t1", "t2"]
  end

  test "the time of an append is only given with its store" do
    assert {:ok, 1} = Store.append(Store, [{:thread, "t1", [change("t1")]}], 1_700_000_000_000)

    # Taking the batches for the store would exit in GenServer.whereis.
    assert_raise FunctionClauseError, fn ->
      apply(Store, :append, [[{:thread, "t1", [change("t1")]}], 1_700_000_000_000])
    end
  end

  test "derived rows do not create a stream, whose kind only an append knows", %{path: path} do
    assert {:error, :unknown_stream} = Store.put_snapshot("p1", 0, %{})
    assert {:error, :unknown_stream} = Store.put_shell("p1", 0, {"project", %{}})

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        Store.index_messages("p1", [{"m1", "user", "hello", "2026-01-01T00:00:00Z", true}])
        _ = :sys.get_state(Store)
      end)

    assert log =~ "the store ignored messages of p1"

    assert Store.list_streams(path) == []
    assert Store.search_messages(path, "%hello%", 10) == []

    {:ok, _} = Store.append([{:project, "p1", [{"project", "p1", %{"s" => %{"id" => "p1"}}}]}])
    assert [%{id: "p1", kind: "project"}] = Store.list_streams(path)
  end

  test "an append that fails leaves no events and no stream", %{path: path} do
    {:ok, 1} = Store.append([{:thread, "t1", [change("t1")]}])

    assert {:error, _} =
             Store.append([
               {:thread, "t2", [change("t2")]},
               {:thread, "t3", [{"thread", "t3", {:not_json}}]}
             ])

    assert [%{id: "t1"}] = Store.list_streams(path)
    assert {:ok, 2} = Store.append([{:thread, "t2", [change("t2")]}])
  end

  # Upstream #36898: one stored patch that cannot be read stopped its stream from
  # loading, and the MC from starting when that thread had a queued message.
  test "a stored patch that cannot be read is read as changing nothing, and logged", %{
    path: path
  } do
    {:ok, 3} =
      Store.append([
        {:thread, "t1",
         [
           change("t1"),
           {"message", "m-bad", %{"s" => %{"id" => "m-bad", "text" => "lost"}}},
           {"message", "m-ok", %{"s" => %{"id" => "m-ok", "text" => "kept"}}}
         ]}
      ])

    {:ok, db} = Sqlite3.open(path)
    :ok = Sqlite3.execute(db, ~s|UPDATE events SET patch = '{"s":{"id":"m-' WHERE seq = 2|)
    :ok = Sqlite3.close(db)

    {state, log} = ExUnit.CaptureLog.with_log(fn -> HalC2.StreamState.load(path, "t1") end)

    assert log =~ "unreadable patch at seq 2 of stream t1 (message m-bad)"
    assert state.seq == 3
    assert HalC2.StreamState.get(state, "message") |> Map.keys() == ["m-ok"]

    assert [_, %{seq: 2, patch: %{"s" => nil}}, _] =
             ExUnit.CaptureLog.with_log(fn ->
               Store.reduce_stream(path, "t1", 0, [], &[&1 | &2]) |> Enum.reverse()
             end)
             |> elem(0)
  end

  # Every replay across a damaged row reads it again: one error for it, not one per read.
  test "a stored patch that cannot be read is logged once however often it is read", %{
    path: path
  } do
    {:ok, 2} = Store.append([{:thread, "t1", [change("t1"), change("t1")]}])

    {:ok, db} = Sqlite3.open(path)
    :ok = Sqlite3.execute(db, "UPDATE events SET patch = '[1]' WHERE seq = 2")
    :ok = Sqlite3.close(db)

    log =
      ExUnit.CaptureLog.capture_log([level: :error], fn ->
        for _ <- 1..2, do: Store.reduce_stream(path, "t1", 0, [], &[&1 | &2])
        Store.stream_tail(path, "t1")
      end)

    assert [_] = Regex.scan(~r/unreadable patch at seq 2 of stream t1 /, log)
  end

  test "a batch of messages is indexed whole or not at all", %{path: path} do
    {:ok, _} = Store.append([{:thread, "t1", [change("t1")]}])
    messages = [{"m1", "user", "one", "a", true}, {"m2", "user", "two", "b", true}]

    Store.index_messages("t1", messages)
    _ = :sys.get_state(Store)
    assert [{"t1", _, "user", "one", "a"}] = Store.search_messages(path, "%one%", 10)

    # The second row cannot be stored, so the first must not stay either.
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        Store.index_messages("t1", [
          {"m3", "user", "three", "c", true},
          {"m4", "user", nil, "d", true}
        ])

        _ = :sys.get_state(Store)
      end)

    assert log =~ "the store ignored messages of t1"

    assert Store.search_messages(path, "%three%", 10) == []
    assert Store.search_messages(path, "%two%", 10) == [{"t1", "m2", "user", "two", "b"}]
  end

  test "typed messages are counted per day, and one deleted is forgotten", %{path: path} do
    {:ok, _} = Store.append([{:thread, "t1", [change("t1")]}])

    Store.index_messages("t1", [
      {"m1", "user", "one", "2026-01-01T09:00:00Z", true},
      {"m2", "user", "two", "2026-01-01T10:00:00Z", true},
      {"m3", "user", "sent by an agent", "2026-01-01T11:00:00Z", false},
      {"m4", "user", "three", "2026-01-02T09:00:00Z", true},
      {"m5", "user", "too old", "2025-12-31T09:00:00Z", true}
    ])

    Store.index_messages("t1", [{"m2", :deleted}])
    _ = :sys.get_state(Store)

    assert Enum.sort(Store.typed_messages_since(path, "2026-01-01")) ==
             [{"t1", "2026-01-01", 1}, {"t1", "2026-01-02", 1}]

    assert Store.search_messages(path, "%two%", 10) == []
  end

  test "a store an older MC wrote gains the columns, and its threads wait to be read",
       %{path: path} do
    {:ok, _} = Store.append([{:thread, "t1", [change("t1")]}])
    :ok = stop_supervised(Store)

    {:ok, db} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(db, """
      DROP INDEX messages_typed;
      ALTER TABLE messages DROP COLUMN typed;
      DROP TRIGGER searched_inserted;
      DROP TRIGGER searched_updated;
      ALTER TABLE streams DROP COLUMN searched;
      DROP TRIGGER messages_refold;
      DROP INDEX messages_unfolded;
      ALTER TABLE messages DROP COLUMN folded;
      INSERT INTO messages (stream, id, role, text, created_at)
        SELECT key, 'm1', 'user', 'old', '2026-01-01T09:00:00Z' FROM streams;
      """)

    :ok = Sqlite3.close(db)
    start_supervised!({Store, path: path})

    assert Store.typed_messages_since(path, "2026-01-01") == []
    assert [{"t1", _, "user", "old", _}] = Store.search_messages(path, "%old%", 10)
    assert Store.unread_threads(path) == [{"t1", nil}]

    # A batch of what changed since does not make up for the rest.
    Store.index_messages(Store, "t1", [], {1, 2})
    _ = :sys.get_state(Store)
    assert Store.unread_threads(path) == [{"t1", nil}]

    old = {"m1", "user", "old", "2026-01-01T09:00:00Z", true}
    Store.index_messages(Store, "t1", [old], {nil, 1})
    _ = :sys.get_state(Store)
    assert Store.typed_messages_since(path, "2026-01-01") == [{"t1", "2026-01-01", 1}]
    assert Store.unread_threads(path) == []
  end

  describe "how far into its log a thread is indexed" do
    # Three messages of a thread, each its own change.
    setup %{path: path} do
      for n <- 1..3, do: {:ok, ^n} = Store.append([{:thread, "t1", [said("m#{n}")]}])
      {:ok, _} = Store.append([{:project, "p1", [{"project", "p1", %{"s" => %{}}}]}])
      assert Store.unread_threads(path) == [{"t1", 0}]
      :ok
    end

    defp said(id), do: {"message", id, %{"s" => %{"id" => id, "text" => id}}}
    defp row(id), do: {id, "user", id, "2026-01-01T09:00:00Z", true}

    defp index(messages, range) do
      Store.index_messages(Store, "t1", messages, range)
      _ = :sys.get_state(Store)
    end

    defp found(path),
      do: Enum.sort(for {_, id, _, _, _} <- Store.search_messages(path, "%m%", 10), do: id)

    test "it follows the batches", %{path: path} do
      index([row("m1")], {0, 1})
      assert Store.unread_threads(path) == [{"t1", 1}]
      index([row("m2"), row("m3")], {1, 3})
      assert Store.unread_threads(path) == []
    end

    test "changes with nothing to index are not looked for", %{path: path} do
      index([row("m1"), row("m2"), row("m3")], {0, 3})
      {:ok, 5} = Store.append([{:thread, "t1", [{"thread", "t1", %{"s" => %{}}}]}])
      assert Store.unread_threads(path) == []
      {:ok, 6} = Store.append([{:thread, "t1", [{"run", "r1", %{"s" => %{}}}]}])
      assert Store.unread_threads(path) == [{"t1", 3}]
    end

    test "a batch after one that never came is indexed and leaves it where it was",
         %{path: path} do
      index([row("m1")], {0, 1})
      index([row("m3")], {2, 3})
      assert found(path) == ["m1", "m3"]
      assert Store.unread_threads(path) == [{"t1", 1}]
      # Late, it says no more than it is.
      index([row("m2")], {1, 2})
      assert Store.unread_threads(path) == [{"t1", 2}]
    end

    test "a batch the store refuses leaves it where it was, whole thread or not",
         %{path: path} do
      index([row("m1")], {0, 1})

      ExUnit.CaptureLog.capture_log(fn ->
        for range <- [{1, 3}, {nil, 3}],
            do: index([row("m2"), {"m3", "user", nil, "", true}], range)
      end)

      assert found(path) == ["m1"]
      assert Store.unread_threads(path) == [{"t1", 1}]
    end

    test "all of a thread replaces what the index had of it", %{path: path} do
      index([row("m1"), row("m-gone")], {0, 1})
      index([row("m1"), row("m2")], {nil, 2})
      assert found(path) == ["m1", "m2"]
      assert Store.unread_threads(path) == [{"t1", 2}]
    end

    test "a batch that does not say what it is changes nothing of it", %{path: path} do
      Store.index_messages("t1", [row("m1")])
      # As a version before ranges cast it.
      GenServer.cast(Store, {:index_messages, "t1", [row("m2")]})
      _ = :sys.get_state(Store)
      assert found(path) == ["m1", "m2"]
      assert Store.unread_threads(path) == [{"t1", 0}]
    end
  end

  test "a hidden message is not found until it is shown or indexed again", %{path: path} do
    {:ok, _} = Store.append([{:thread, "t1", [change("t1")]}])
    message = {"m1", "user", "one", "2026-01-01T09:00:00Z", true}
    found = fn -> length(Store.search_messages(path, "%one%", 10)) end

    index = fn entries ->
      Store.index_messages("t1", entries)
      _ = :sys.get_state(Store)
    end

    # What is not indexed has nothing to hide.
    index.([{"m1", :hidden, true}, message])
    assert found.() == 1
    index.([{"m1", :hidden, true}])
    assert found.() == 0
    # It is still a turn the user took.
    assert Store.typed_messages_since(path, "2026-01-01") == [{"t1", "2026-01-01", 1}]
    index.([{"m1", :hidden, false}])
    assert found.() == 1
    index.([{"m1", :hidden, true}, message])
    assert found.() == 1
  end

  # Whatever an older MC writes, by replacing a row or by updating it, says nothing of what
  # is hidden, and what it hides it does not tell the index.
  test "a row an older MC writes has its thread, and no other, read again", %{path: path} do
    {:ok, _} = Store.append(for(id <- ~w(t1 t2), do: {:thread, id, [change(id)]}))
    message = {"m1", "user", "one", "2026-01-01T09:00:00Z", true}
    index = &Store.index_messages(Store, "t1", &1, {nil, 2})
    index.([message])

    Store.index_messages("t1", [message, {"m1", :hidden, true}, {"m2", :deleted}])
    _ = :sys.get_state(Store)
    assert Store.unread_threads(path) == []

    for {sql, folded} <- [
          {"INSERT OR REPLACE INTO messages (stream, id, role, text, created_at, typed, folded)" <>
             " SELECT key, 'm1', 'user', 'one', '2026-01-01T09:00:00Z', 1, 'one' FROM streams" <>
             " WHERE id = 't1'", 1},
          {"INSERT INTO messages (stream, id, role, text, created_at)" <>
             " SELECT key, 'm1', 'user', 'one', '2026-01-01T09:00:00Z' FROM streams" <>
             " WHERE id = 't1'" <>
             " ON CONFLICT(stream, id) DO UPDATE SET" <>
             " role = excluded.role, text = excluded.text, created_at = excluded.created_at", 1}
        ] do
      index.([message])
      _ = :sys.get_state(Store)
      assert Store.unread_threads(path) == []
      {:ok, db} = Sqlite3.open(path)
      :ok = Sqlite3.execute(db, sql)
      :ok = Sqlite3.close(db)
      assert Store.unread_threads(path) == [{"t1", nil}]
      assert length(Store.search_messages(path, "%one%", 10)) == folded
    end
  end

  test "a store open through an update in place gains the columns", %{path: path} do
    {:ok, _} = Store.append([{:thread, "t1", [change("t1")]}])

    # As the running version before it left the store it has open.
    :sys.replace_state(Store, fn %{db: db} = state ->
      :ok =
        Sqlite3.execute(db, """
        DROP TRIGGER searched_inserted;
        DROP TRIGGER searched_updated;
        ALTER TABLE messages DROP COLUMN hidden;
        ALTER TABLE streams DROP COLUMN searched;
        """)

      {:ok, insert_stream} =
        Sqlite3.prepare(db, "INSERT INTO streams (kind, id) VALUES (?1, ?2) RETURNING key")

      put_in(state.stmts.insert_stream, insert_stream)
    end)

    :ok = :sys.suspend(Store)
    :ok = :sys.change_code(Store, Store, "0", [])
    :ok = :sys.resume(Store)

    # The thread it had is to be read, and one made since is indexed as it is made.
    {:ok, 3} = Store.append([{:thread, "t2", [said("m1"), said("m2")]}])
    assert Enum.sort(Store.unread_threads(path)) == [{"t1", nil}, {"t2", 0}]

    Store.index_messages(
      Store,
      "t2",
      [{"m1", "user", "one", "2026-01-01T09:00:00Z", true}, {"m1", :hidden, true}],
      {0, 3}
    )

    _ = :sys.get_state(Store)
    assert Store.search_messages(path, "%one%", 10) == []
    assert Store.unread_threads(path) == [{"t1", nil}]
  end

  test "a store that had no folded text gains it from the text", %{path: path} do
    {:ok, _} = Store.append([{:thread, "t1", [change("t1")]}])
    :ok = stop_supervised(Store)

    {:ok, db} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(db, """
      DROP TRIGGER messages_refold;
      DROP INDEX messages_unfolded;
      ALTER TABLE messages DROP COLUMN folded;
      INSERT INTO messages (stream, id, role, text, created_at, typed)
        SELECT key, 'm1', 'user', 'École fermée, don’t', '2026-01-01T09:00:00Z', 1 FROM streams;
      """)

    :ok = Sqlite3.close(db)
    start_supervised!({Store, path: path})

    assert [{"t1", _, "user", "École fermée, don’t", _}] =
             Store.search_messages(path, ["%ecole%", "%don't%"], 10)

    assert Store.search_messages(path, ["%ecole%", "%absent%"], 10) == []
  end

  test "an open cut short in filling the folded text leaves the rest for the next", %{
    path: path
  } do
    {:ok, _} = Store.append([{:thread, "t1", [change("t1")]}])
    :ok = stop_supervised(Store)

    # Half filled: the column is there, one row has its folded text and the other none.
    {:ok, db} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(db, """
      INSERT INTO messages (stream, id, role, text, created_at, typed, folded)
        SELECT key, 'm1', 'user', 'Café ouvert', '2026-01-01T09:00:00Z', 1, 'cafe ouvert'
        FROM streams;
      INSERT INTO messages (stream, id, role, text, created_at, typed)
        SELECT key, 'm2', 'user', 'Café fermé', '2026-01-01T10:00:00Z', 1 FROM streams;
      """)

    :ok = Sqlite3.close(db)
    start_supervised!({Store, path: path})

    assert [{"t1", _, "user", "Café fermé", _}, {"t1", _, "user", "Café ouvert", _}] =
             Store.search_messages(path, ["%cafe%"], 10)

    assert unfolded(path) == 0
  end

  test "an older MC's change to a text is folded again at the next open", %{path: path} do
    {:ok, _} = Store.append([{:thread, "t1", [change("t1")]}])
    Store.index_messages("t1", [{"m1", "user", "Café ouvert", "2026-01-01T09:00:00Z", true}])
    _ = :sys.get_state(Store)
    :ok = stop_supervised(Store)

    # An older MC's upsert names neither `typed` nor `folded`: the trigger clears the fold.
    {:ok, db} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(db, """
      INSERT INTO messages (stream, id, role, text, created_at)
        SELECT key, 'm1', 'user', 'Thé fermé', '2026-01-01T09:00:00Z' FROM streams WHERE true
      ON CONFLICT(stream, id) DO UPDATE SET
        role = excluded.role, text = excluded.text, created_at = excluded.created_at
      """)

    :ok = Sqlite3.close(db)
    assert unfolded(path) == 1
    start_supervised!({Store, path: path})
    assert unfolded(path) == 0

    assert Store.search_messages(path, ["%cafe%"], 10) == []
    assert [{"t1", _, "user", "Thé fermé", _}] = Store.search_messages(path, ["%the%"], 10)
  end

  describe "an older store's migrations" do
    @older """
    DROP INDEX events_shell;
    DROP INDEX messages_typed;
    ALTER TABLE messages DROP COLUMN typed;
    DROP TRIGGER messages_refold;
    DROP INDEX messages_unfolded;
    ALTER TABLE messages DROP COLUMN folded;
    DROP TRIGGER searched_inserted;
    DROP TRIGGER searched_updated;
    ALTER TABLE messages DROP COLUMN hidden;
    INSERT INTO messages (stream, id, role, text, created_at)
      SELECT key, 'm1', 'user', 'Café', '2026-01-01T09:00:00Z' FROM streams;
    """

    setup %{path: path} do
      {:ok, _} = Store.append([{:thread, "t1", [change("t1")]}])
      :ok = stop_supervised(Store)
      {:ok, db} = Sqlite3.open(path)
      :ok = Sqlite3.execute(db, @older)
      :ok = Sqlite3.close(db)
    end

    test "say how far they are, and one cut short goes on at the next", %{path: path} do
      :ok = HeldMigrations.hold()

      names = [
        "adding the events_shell index",
        "marking the messages the user typed",
        "preparing messages for search",
        "marking the messages the transcript hides",
        "noting how far search has read"
      ]

      assert Store.pending_migrations(path) == names

      first = open(path)

      assert {store, "store migration 1 of 5: adding the events_shell index"} =
               HeldMigrations.next()

      HeldMigrations.go(store)

      assert {^store, "store migration 2 of 5: marking the messages the user typed"} =
               HeldMigrations.next()

      HeldMigrations.go(store)
      # Two are done and the third has not begun: the MC ends here.
      assert {^store, "store migration 3 of 5: " <> _} = HeldMigrations.next()
      HeldMigrations.cut(store)
      assert_receive {^first, {:error, :killed}}, Wait.ms()

      assert Store.pending_migrations(path) == Enum.drop(names, 2)
      second = open(path)

      assert {store, "store migration 1 of 3: preparing messages for search"} =
               HeldMigrations.next()

      HeldMigrations.go(store)

      assert {^store, "store migration 2 of 3: marking the messages the transcript hides"} =
               HeldMigrations.next()

      HeldMigrations.go(store)

      assert {^store, "store migration 3 of 3: noting how far search has read"} =
               HeldMigrations.next()

      HeldMigrations.go(store)
      assert_receive {^second, {:ok, ^store}}, Wait.ms()

      assert Store.pending_migrations(path) == []
      assert [{"t1", "m1", "user", "Café", _}] = Store.search_messages(path, "%cafe%", 10)
      GenServer.stop(store)

      # Nothing is left, so nothing is said and nothing waits.
      {:ok, store} = Store.start_link(path: path)
      refute_received {:migration, _, _}
      GenServer.stop(store)
    end

    test "are none for a store that is new, missing or no store", %{path: path} do
      dir = Path.dirname(path)
      assert Store.pending_migrations(Path.join(dir, "missing.sqlite")) == []
      refute File.exists?(Path.join(dir, "missing.sqlite"))
      File.write!(Path.join(dir, "text.sqlite"), String.duplicate("no database", 500))
      assert Store.pending_migrations(Path.join(dir, "text.sqlite")) == []

      # A new one says nothing of the tables it makes.
      :ok = HeldMigrations.hold()
      {:ok, store} = Store.start_link(path: Path.join(dir, "new.sqlite"))
      refute_received {:migration, _, _}
      GenServer.stop(store)
    end

    # Opens the store beside the test, which holds it in the middle.
    defp open(path) do
      test = self()

      spawn(fn ->
        Process.flag(:trap_exit, true)
        send(test, {self(), Store.start_link(path: path)})
        Process.sleep(:infinity)
      end)
    end
  end

  test "a text re-indexed with only its case or accents changed is found at once", %{
    path: path
  } do
    {:ok, _} = Store.append([{:thread, "t1", [change("t1")]}])
    Store.index_messages("t1", [{"m1", "user", "Café ouvert", "2026-01-01T09:00:00Z", true}])
    Store.index_messages("t1", [{"m1", "user", "CAFÉ OUVERT", "2026-01-01T09:00:00Z", true}])
    _ = :sys.get_state(Store)

    assert [{"t1", _, "user", "CAFÉ OUVERT", _}] = Store.search_messages(path, ["%cafe%"], 10)
    assert unfolded(path) == 0
  end

  defp unfolded(path) do
    {:ok, db} = Sqlite3.open(path)
    {:ok, stmt} = Sqlite3.prepare(db, "SELECT count(*) FROM messages WHERE folded IS NULL")
    {:row, [count]} = Sqlite3.step(db, stmt)
    :ok = Sqlite3.release(db, stmt)
    :ok = Sqlite3.close(db)
    count
  end

  test "the meta entries under a prefix are read in one go, and only those", %{path: path} do
    :ok = Store.put_meta("import.thread.a", "unfinished")
    :ok = Store.put_meta("import.thread.b", "finished")
    :ok = Store.put_meta("import_thread.c%", "other")

    assert Store.metas(path, "import.thread.") == %{
             "import.thread.a" => "unfinished",
             "import.thread.b" => "finished"
           }

    assert Store.metas(path, "import.none.") == %{}
  end

  # Each read's connection stayed open, with its file handles and page cache, until the
  # reader next collected garbage: a dev MC held 300+ handles on its store.
  @tag skip: not File.dir?("/proc/self/fd")
  test "a read closes its connection before it returns", %{path: path} do
    {:ok, _} = Store.append([{:thread, "t1", [change("t1")]}])
    Store.put_meta("k", "v")

    open = fn ->
      "/proc/self/fd"
      |> File.ls!()
      |> Enum.count(&(File.read_link(Path.join("/proc/self/fd", &1)) == {:ok, path}))
    end

    reads = fn ->
      for _ <- 1..20 do
        Store.meta(path, "k")
        Store.metas(path, "k")
        Store.list_shell(path)
        Store.list_streams(path)
        Store.get_snapshot(path, "t1")
        Store.stream_tail(path, "t1")
        Store.streams_present(path, ["t1"])
        Store.reduce_stream(path, "t1", 0, 0, fn _, n -> n + 1 end)
      end
    end

    # The first read can open one connection for good (the checkpointer's).
    reads.()
    before = open.()
    # A heap that never fills, so nothing these reads leave behind is collected.
    {pid, ref} =
      :erlang.spawn_opt(
        fn ->
          reads.()
          exit({:opened, open.() - before})
        end,
        [
          :monitor,
          min_heap_size: 2_000_000
        ]
      )

    assert_receive {:DOWN, ^ref, :process, ^pid, {:opened, 0}}, 5_000
  end

  # Upstream #25696: a list of thread ids bound one variable each stopped at SQLite's
  # 32,766-variable limit, and the shell snapshot then failed for everyone. The shell's
  # reads at startup (`HalC2.Shell.init/1`, `backfill/2`) and `streams_present/2` bind
  # none per thread, so the count is not limited.
  test "the shell's reads hold more threads than SQLite has variables", %{path: path} do
    n = 32_768
    ids = for i <- 1..n, do: "t#{i}"
    assert {:ok, _} = Store.append(for(id <- ids, do: {:thread, id, [change(id)]}))

    # Sidebar rows for all of them in one statement; `put_shell/4` is one write each.
    {:ok, db} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(
        db,
        "INSERT INTO shell (stream, seq, kind, row) " <>
          "SELECT key, 1, 'thread', json_object('id', id) FROM streams"
      )

    :ok = Sqlite3.close(db)

    assert length(Store.list_shell(path)) == n
    assert length(Store.list_streams(path)) == n
    assert MapSet.size(Store.streams_present(path, ids)) == n
  end

  describe "write lock outlasting retries on projection writes" do
    test "put_snapshot, put_cold, and put_shell return locked instead of crashing the store and succeed once released",
         %{path: path} do
      assert {:ok, 1} = Store.append([{:thread, "t1", [change("t1")]}])
      store = Process.whereis(Store)
      set_busy_timeout(store, 10)
      on_exit(fn -> if Process.alive?(store), do: set_busy_timeout(store, 5_000) end)

      locker = hold_write_lock(path)

      assert {:error, "database is locked"} =
               Store.put_snapshot(Store, "t1", 1, %{state: :locked})

      assert {:error, "database is locked"} =
               Store.put_cold(
                 Store,
                 "t1",
                 [{"turn-item", "i1", "r1", 0, 1, %{"id" => "i1"}}],
                 true
               )

      assert {:error, "database is locked"} =
               Store.put_shell(Store, "t1", 1, {"thread", %{"id" => "t1"}})

      # The store stayed up and wrote none of the refused updates.
      assert Process.whereis(Store) == store
      assert Store.get_snapshot(path, "t1") == nil
      assert Store.cold_rows(path, "t1", [{"turn-item", "i1"}]) == []
      assert Store.list_shell(path) == []

      release_write_lock(locker)

      assert :ok = Store.put_snapshot(Store, "t1", 1, %{state: :saved})

      assert :ok =
               Store.put_cold(
                 Store,
                 "t1",
                 [{"turn-item", "i1", "r1", 0, 1, %{"id" => "i1"}}],
                 true
               )

      assert :ok = Store.put_shell(Store, "t1", 1, {"thread", %{"id" => "t1"}})

      assert {1, %{state: :saved}} = Store.get_snapshot(path, "t1")

      assert [{"turn-item", "i1", "r1", 0, 1, %{"id" => "i1"}}] =
               Store.cold_rows(path, "t1", [{"turn-item", "i1"}])

      assert [{"t1", "thread", %{"id" => "t1"}}] = Store.list_shell(path)
    end
  end

  describe "a disk that takes no more" do
    import ExUnit.CaptureLog

    setup do
      assert {:ok, 1} = Store.append([{:thread, "t1", [change("t1")]}])
      :ok = Store.put_meta("k", "before")
      %{store: Process.whereis(Store)}
    end

    # More than any page the file has free.
    defp too_big, do: Base.encode64(:crypto.strong_rand_bytes(400_000))

    defp pragma(store, pragma) do
      :sys.replace_state(store, fn state ->
        :ok = Sqlite3.execute(state.db, "PRAGMA #{pragma}")
        state
      end)
    end

    # What the write answers, with what the user is told of it.
    defp refused(write) do
      {answer, log} = with_log(write)
      assert {:error, _} = answer
      {HalC2.StoreFailure.told(answer)["message"], log}
    end

    test "full, it refuses a write and the store carries on", %{path: path, store: store} do
      big = too_big()
      # No page past those it has: SQLite raises the limit to the file's own size.
      pragma(store, "max_page_count = 1")

      {told, log} = refused(fn -> Store.put_meta("k", big) end)
      assert told =~ "out of disk space"
      assert log =~ "database or disk is full"
      refute log =~ "before"

      assert {told, _} = refused(fn -> Store.put_receipt("r", big, "provisional") end)
      assert told =~ "out of disk space"

      patch = %{"s" => %{"id" => "t1", "text" => big}}

      assert {told, _} =
               refused(fn -> Store.append([{:thread, "t1", [{"thread", "t1", patch}]}]) end)

      assert told =~ "out of disk space"

      assert Process.whereis(Store) == store
      assert Store.metas(path, "") |> Map.take(["k", "r"]) == %{"k" => "before"}

      pragma(store, "max_page_count = 1000000")
      assert :ok = Store.put_meta("k", "after")
      assert :ok = Store.put_receipt("r", "outcome", "provisional")
      assert {:ok, 2} = Store.append([{:thread, "t1", [change("t1")]}])
      assert %{"k" => "after", "r" => "outcome"} = Store.metas(path, "")
    end

    test "read-only, it refuses a write and the store carries on", %{path: path, store: store} do
      :ok = Store.put_shell(Store, "t1", 1, {"thread", %{"id" => "t1"}})
      pragma(store, "query_only = ON")

      for write <- [
            fn -> Store.put_meta("k", "after") end,
            fn -> Store.delete_meta("k") end,
            fn -> Store.put_receipt("k", "after", "before") end,
            fn -> Store.drop_projections("t1") end,
            fn -> Store.reclaim(10) end
          ] do
        assert {told, _} = refused(write)
        assert told =~ "may not write its database"
      end

      assert Process.whereis(Store) == store
      assert Store.meta(path, "k") == "before"
      assert [{"t1", "thread", _}] = Store.list_shell(path)

      pragma(store, "query_only = OFF")
      assert :ok = Store.drop_projections("t1")
      assert [] = Store.list_shell(path)
      assert :ok = Store.delete_meta("k")
      assert Store.meta(path, "k") == nil
      assert {:ok, _} = Store.reclaim(10)
    end

    test "read-only, the compactor leaves the space for its next run", %{store: store} do
      compactor =
        start_supervised!({Store.Compactor, store: Store, notify: self(), after: nil})

      pragma(store, "query_only = ON")

      capture_log(fn ->
        send(compactor, :reclaim)
        assert_receive {:error, "attempt to write a readonly database"}, 5_000
      end)

      pragma(store, "query_only = OFF")
      send(compactor, :reclaim)
      assert_receive {:reclaimed, 0}, 5_000
    end
  end

  describe "a rebuild of a sidebar row under a lock that outlasts the retry" do
    import ExUnit.CaptureLog

    setup %{path: path} do
      assert {:ok, 1} = Store.append([{:thread, "t1", [change("t1")]}])
      store = Process.whereis(Store)
      set_busy_timeout(store, 10)
      on_exit(fn -> if Process.alive?(store), do: set_busy_timeout(store, 5_000) end)
      %{store: store, locker: hold_write_lock(path)}
    end

    # Review of #2184: `Projection.rebuild` matched `:ok =` on the write a lock now refuses.
    test "keeps the row it computed and stores it the next time",
         %{path: path, store: store, locker: locker} do
      log =
        capture_log(fn -> assert {"thread", %{"id" => "t1"}} = HalC2.Projection.rebuild("t1") end)

      assert log =~ "sidebar row of t1 not stored"
      assert Process.whereis(Store) == store
      assert Store.list_shell(path) == []

      release_write_lock(locker)
      assert {"thread", _} = HalC2.Projection.rebuild("t1")
      assert [{"t1", "thread", %{"id" => "t1"}}] = Store.list_shell(path)
    end

    # Review of #2184: the doctor's rebuild matched `:ok =` on the writes a lock now refuses.
    test "by the doctor leaves the stream out of those rebuilt until it can write",
         %{path: path, store: store, locker: locker} do
      log = capture_log(fn -> assert HalC2.Projection.Check.rebuild(Store, ["t1"]) == [] end)
      assert log =~ "projections of t1 not rebuilt"
      assert Process.whereis(Store) == store

      release_write_lock(locker)
      assert HalC2.Projection.Check.rebuild(Store, ["t1"]) == ["t1"]
      assert [{"t1", "thread", %{"id" => "t1"}}] = Store.list_shell(path)
    end
  end

  # Review of #2184: a snapshot `StreamState.load/3` could not write still counted
  # the stream as rebuilt once its sidebar row was stored.
  @tag capture_log: true
  test "the doctor leaves out a stream whose snapshot a write refuses", %{path: path} do
    assert {:ok, 1} = Store.append([{:thread, "t1", [change("t1")]}])
    {:ok, db} = Sqlite3.open(path)
    on_exit(fn -> Sqlite3.close(db) end)

    :ok =
      Sqlite3.execute(
        db,
        "CREATE TRIGGER refuse_snapshot BEFORE INSERT ON hot_snapshots BEGIN SELECT RAISE(ABORT, 'database is locked'); END"
      )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert HalC2.Projection.Check.rebuild(Store, ["t1"]) == []
      end)

    assert log =~ "projections of t1 not rebuilt: its snapshot was not written"
    assert Store.list_shell(path) == []

    :ok = Sqlite3.execute(db, "DROP TRIGGER refuse_snapshot")
    assert HalC2.Projection.Check.rebuild(Store, ["t1"]) == ["t1"]
    assert {_, _} = Store.get_snapshot(path, "t1")
    assert [{"t1", "thread", %{"id" => "t1"}}] = Store.list_shell(path)
  end

  defp set_busy_timeout(store, ms) do
    :sys.replace_state(store, fn state ->
      :ok = Sqlite3.execute(state.db, "PRAGMA busy_timeout = #{ms}")
      state
    end)
  end

  defp hold_write_lock(path) do
    parent = self()

    pid =
      spawn_link(fn ->
        {:ok, db} = Sqlite3.open(path)
        :ok = Sqlite3.execute(db, "BEGIN IMMEDIATE")
        send(parent, {:locked, self()})

        receive do
          {:release, from} ->
            :ok = Sqlite3.execute(db, "ROLLBACK")
            Sqlite3.close(db)
            send(from, {:released, self()})
        end
      end)

    assert_receive {:locked, ^pid}
    pid
  end

  defp release_write_lock(pid) do
    send(pid, {:release, self()})
    assert_receive {:released, ^pid}
  end
end
