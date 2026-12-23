defmodule HalC2.Import.PreviousInstallTest do
  use ExUnit.Case, async: false

  alias HalC2.Import.PreviousInstall
  alias HalC2.{StreamState, Streams}
  alias HalC2.Test.Mc

  @moduletag :tmp_dir
  @moduletag timeout: 120_000

  @id "t3-alpha"
  # More than one of `HalC2.Import.V2`'s batches, so a stopped import leaves some behind.
  @messages 2_100

  setup %{tmp_dir: dir} do
    mc = Mc.start(Path.join(dir, "mc"))
    home = Path.join(dir, "t3")
    install = Path.join(home, "dev")
    root = Path.join(dir, "shop")
    File.mkdir_p!(install)
    File.mkdir_p!(root)
    Mc.World.put_env("T3CODE_HOME", home)
    log = Path.join(install, "state.sqlite")
    write_install(log, root)
    %{mc: mc, install: install, log: log}
  end

  # A stream started between a stopped import and its retry (search's backfill reads
  # every thread at boot) used to keep what it loaded: the retry's events went to the
  # store behind it, and the retry's own commit then applied over the gap, so the
  # thread showed, and would snapshot, only the messages of the stopped attempt.
  test "a stream started before a stopped import is continued holds the whole thread",
       %{install: install, log: log} do
    input = %{"source" => install, "threadIds" => [@id]}
    # A stream running while an attempt fails is not left with what it held before.
    _ = Streams.ensure(@id)
    Mc.World.break_log(log, @id)
    assert {:ok, %{"failed" => [%{"id" => @id}]}} = PreviousInstall.import_threads(input)
    assert messages() in 1..(@messages - 1)

    Mc.World.mend_log(log)
    assert {:ok, %{"imported" => [@id]}} = PreviousInstall.import_threads(input)

    assert messages() == @messages
    # And so does what it writes to disk on the way out.
    :ok = Streams.stop(@id)
    assert messages() == @messages
  end

  defp messages, do: Streams.read(@id, &Enum.count(StreamState.all(&1, "message")))

  defp write_install(log, root) do
    {:ok, db} = Exqlite.Sqlite3.open(log)

    :ok =
      Exqlite.Sqlite3.execute(db, """
      CREATE TABLE orchestration_events (
        sequence INTEGER PRIMARY KEY AUTOINCREMENT, aggregate_kind TEXT, stream_id TEXT,
        event_type TEXT, payload_json TEXT, occurred_at TEXT, application_event_version INTEGER);
      CREATE TABLE projection_projects (
        project_id TEXT, title TEXT, workspace_root TEXT, scripts_json TEXT, deleted_at TEXT);
      CREATE TABLE orchestration_v2_projection_threads (
        thread_id TEXT, project_id TEXT, title TEXT, updated_at TEXT, payload_json TEXT);
      INSERT INTO projection_projects VALUES ('v2-project', 'shop', '#{root}', '[]', NULL);
      INSERT INTO orchestration_v2_projection_threads VALUES
        ('#{@id}', 'v2-project', 'Alpha', '2026-09-01T11:00:00.000Z', '{}');
      """)

    {:ok, stmt} =
      Exqlite.Sqlite3.prepare(db, """
      INSERT INTO orchestration_events (aggregate_kind, stream_id, event_type, payload_json,
        occurred_at, application_event_version)
      VALUES ('thread', ?1, ?2, ?3, ?4, 2)
      """)

    thread = %{
      "id" => @id,
      "projectId" => "v2-project",
      "title" => "Alpha",
      "worktreePath" => root,
      "createdAt" => "2026-09-01T10:00:00.000Z",
      "updatedAt" => "2026-09-01T10:00:00.000Z"
    }

    at = "2026-09-01T10:00:00.000Z"

    events =
      [{"thread.created", JSON.encode!(thread), at}] ++
        for(k <- 1..@messages, do: {"message.sent", JSON.encode!(message(k)), at})

    :ok = Exqlite.Sqlite3.execute(db, "BEGIN")

    for {type, payload, at} <- events do
      :ok = Exqlite.Sqlite3.bind(stmt, [@id, type, payload, at])
      :done = Exqlite.Sqlite3.step(db, stmt)
    end

    :ok = Exqlite.Sqlite3.execute(db, "COMMIT")
    :ok = Exqlite.Sqlite3.release(db, stmt)
    :ok = Exqlite.Sqlite3.close(db)
  end

  # A script id saved before HalC2.Projects ruled on their shape is kept as
  # it was saved: the import carries the install's ids in as already saved,
  # instead of refusing the project (and with it, its threads).
  test "a project whose saved script ids predate the id rule still imports, keeping them",
       %{install: install, log: log} do
    {:ok, db} = Exqlite.Sqlite3.open(log)

    scripts =
      JSON.encode!([
        %{
          "id" => "Build",
          "name" => "Build",
          "command" => "make",
          "icon" => "build",
          "runOnWorktreeCreate" => false
        }
      ])

    {:ok, stmt} =
      Exqlite.Sqlite3.prepare(
        db,
        "UPDATE projection_projects SET scripts_json = ?1 WHERE project_id = 'v2-project'"
      )

    :ok = Exqlite.Sqlite3.bind(stmt, [scripts])
    :done = Exqlite.Sqlite3.step(db, stmt)
    :ok = Exqlite.Sqlite3.release(db, stmt)
    :ok = Exqlite.Sqlite3.close(db)

    assert {:ok, %{"imported" => [@id]}} =
             PreviousInstall.import_threads(%{"source" => install, "threadIds" => [@id]})

    project =
      Streams.read("v2-project", fn state ->
        StreamState.get(state, "project")["v2-project"]
      end)

    assert [%{"id" => "Build"}] = project["scripts"]
  end

  # What an unreadable record holds is the user's, so neither the answer, the log nor
  # what is kept of it until the thread is whole may repeat it.
  @private "my-secret"

  test "unreadable records are told once, with the attempt that makes it whole",
       %{install: install, log: log} do
    input = %{"source" => install, "threadIds" => [@id]}
    sub = @id <> "-sub"

    change(log, """
    INSERT INTO orchestration_v2_projection_threads VALUES
      ('#{sub}', 'v2-project', 'Look', '2026-09-01T11:00:00.000Z',
       '{"lineage":{"parentThreadId":"#{@id}"}}');
    INSERT INTO orchestration_events (sequence, aggregate_kind, stream_id, event_type,
      payload_json, occurred_at, application_event_version) VALUES
      (9001, 'thread', '#{@id}', 'message.sent', '{"text":"#{@private}', '#{@private}', 2),
      (9002, 'thread', '#{sub}', 'thread.created',
       '{"id":"#{sub}","projectId":"v2-project","title":"Look"}', '#{@private}', 2),
      (9003, 'thread', '#{sub}', 'message.sent', '"#{@private}"', NULL, 2);
    """)

    # The parent finishes in the first attempt, its subagent's thread does not.
    terminal = "terminal_#{Base.url_encode64(sub, padding: false)}.log"
    terminals = Path.join([install, "logs", "terminals"])
    File.mkdir_p!(Path.join(terminals, terminal))

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, %{"imported" => [], "failed" => [_]} = failed} =
                 PreviousInstall.import_threads(input)

        refute Map.has_key?(failed, "unreadable")
        refute @id in PreviousInstall.unfinished(HalC2.Store.path())
        assert sub in PreviousInstall.unfinished(HalC2.Store.path())
      end)

    assert log =~ "left out 2 events and kept 1 with another time"
    refute log =~ @private
    refute inspect(HalC2.Store.metas(HalC2.Store.path(), "import.")) =~ @private

    File.rmdir!(Path.join(terminals, terminal))
    assert {:ok, %{"imported" => [@id]} = answer} = PreviousInstall.import_threads(input)

    assert [%{"id" => @id, "leftOut" => 2, "kept" => 1, "records" => records}] =
             answer["unreadable"]

    assert for(r <- records, do: {r["threadId"], r["title"], r["sequence"], r["kept"]}) == [
             {@id, "Alpha", 9001, false},
             {sub, "Look", 9003, false},
             {sub, "Look", 9002, true}
           ]

    refute inspect(answer) =~ @private
    assert HalC2.Store.metas(HalC2.Store.path(), "import.") == %{}
  end

  test "an import with every record readable says nothing of unreadable ones",
       %{install: install} do
    assert PreviousInstall.import_threads(%{"source" => install, "threadIds" => [@id]}) ==
             {:ok, %{"imported" => [@id], "failed" => []}}
  end

  # The command may be newer than the MC it asks.
  test "the picker reads an answer without unreadable records" do
    thread = %{"id" => @id, "title" => "Alpha"}
    assert HalC2.Import.Picker.unreadable(thread, %{"imported" => [@id], "failed" => []}) == []
  end

  defp change(log, sql) do
    {:ok, db} = Exqlite.Sqlite3.open(log)
    :ok = Exqlite.Sqlite3.execute(db, sql)
    :ok = Exqlite.Sqlite3.close(db)
  end

  defp message(k),
    do: %{
      "id" => "#{@id}-m#{k}",
      "threadId" => @id,
      "role" => "user",
      "text" => "message #{k}",
      "attachments" => [],
      "createdAt" => "2026-09-01T11:00:00.000Z"
    }
end
