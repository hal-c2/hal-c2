defmodule HalC2.Orchestration.RecoveryAfterKillTest do
  # An MC killed outright leaves what it committed in the log and, for commits of its
  # last moments, not the sidebar rows made from them. The next boot makes those rows
  # before recovery picks its threads by them.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HalC2.Orchestration.Recovery
  alias HalC2.{Projection, Shell, Store, Streams, StreamState}

  @moduletag :tmp_dir
  @at "2026-09-23T10:00:00.000Z"

  setup %{tmp_dir: dir} do
    home = Application.get_env(:hal_c2, :home)
    on_exit(fn -> Application.put_env(:hal_c2, :home, home) end)
    # Where a boot reads what the last stop left to do (`Store.home_path/0`).
    Application.put_env(:hal_c2, :home, dir)
    start_supervised!({Store, path: Store.home_path()})
    boot()
    :ok
  end

  test "a run committed just before the MC was killed is settled at the next boot" do
    idle_thread("t1")
    commit("t1", run("r1", "running"))
    kill_and_boot()

    assert Recovery.run() == ["t1"]
    assert StreamState.get(Streams.state("t1"), "run")["r1"]["status"] == "interrupted"
    assert_row_of_stream("t1")
    assert {"thread", %{"status" => "interrupted"}} = Shell.row(node(), "t1")
  end

  test "a thread made just before the MC was killed is settled, whether its row was written or not" do
    commit("t1", thread("t1") ++ run("r1", "running"))
    kill_and_boot()

    assert Recovery.run() == ["t1"]
    assert_row_of_stream("t1")
    assert {"thread", %{"status" => "interrupted"}} = Shell.row(node(), "t1")
  end

  test "every row is its stream's again before anything reads it" do
    {:ok, _} =
      Streams.commit("p1", :project, [
        {"project", "p1", %{"s" => %{"id" => "p1", "title" => "Old", "workspaceRoot" => "/p1"}}}
      ])

    for id <- ~w(p1 t2 t3 t4) do
      if id != "p1", do: idle_thread(id)
      Streams.flush_shell(id)
    end

    later = "2026-09-23T11:00:00.000Z"
    {:ok, _} = Streams.commit("p1", :project, [{"project", "p1", %{"s" => %{"title" => "New"}}}])
    commit("t2", [{"thread", "t2", %{"s" => %{"title" => "Renamed", "updatedAt" => later}}}])
    commit("t3", [{"thread", "t3", %{"s" => %{"deletedAt" => later}}}])
    moved = %{"mc" => "there@host", "label" => "there", "at" => later}
    commit("t4", [{"thread", "t4", %{"s" => %{"movedTo" => moved}}}])
    kill_and_boot()

    assert {"thread", %{"title" => "Idle"}} = Shell.row(node(), "t2")
    assert Recovery.run() == []

    for id <- ~w(p1 t2 t3 t4), do: assert_row_of_stream(id)
    assert {"project", %{"title" => "New"}} = Shell.row(node(), "p1")
    assert {"thread", %{"title" => "Renamed"}} = Shell.row(node(), "t2")
    assert {"thread", %{"deletedAt" => ^later}} = Shell.row(node(), "t3")
    assert {"thread", %{"movedTo" => ^moved}} = Shell.row(node(), "t4")
  end

  test "after a clean stop no row is behind and no stream is opened" do
    idle_thread("t1")
    commit("t1", [{"thread", "t1", %{"s" => %{"title" => "Renamed"}}}])
    stop_supervised!(Streams)
    stop_supervised!(Shell)
    boot()

    assert Store.stale_shell(Store.path()) == {[], []}
    assert Recovery.run() == []
    assert Registry.count(HalC2.Streams.Registry) == 0
    assert {"thread", %{"title" => "Renamed"}} = Shell.row(node(), "t1")
  end

  test "a stream that cannot be read stops neither the boot nor the other rows" do
    for id <- ~w(bad caller good), do: idle_thread(id)

    task = %{
      "id" => "s1",
      "origin" => "app_owned",
      "childThreadId" => "bad",
      "status" => "running"
    }

    commit("bad", run("r1", "running"))
    commit("caller", run("r2", "running") ++ [{"subagent", "s1", %{"s" => task}}])
    commit("good", run("r3", "running"))
    # What an earlier boot had still to do for it.
    Store.put_meta("recovery:shutdown", JSON.encode!([%{"thread" => "bad", "requeued" => true}]))

    log =
      capture_log(fn ->
        kill_and_boot(fn -> damage("bad") end)
        assert Enum.sort(Recovery.run()) == ["caller", "good"]
        assert Recovery.continue() == :ok
      end)

    for id <- ~w(caller good), do: assert_row_of_stream(id)
    assert {"thread", %{"title" => "Idle"}} = Shell.row(node(), "bad")
    assert [_] = Regex.scan(~r/sidebar row of bad could not be made/, log)
  end

  test "a thread an import has not finished stays hidden and unsettled" do
    idle_thread("t1")
    commit("t1", run("r1", "running"))
    :ok = Store.put_meta("import.thread.t1", "files:project-1")
    kill_and_boot()

    assert Recovery.run() == []
    assert Shell.row(node(), "t1") == nil
    assert StreamState.get(Streams.state("t1"), "run")["r1"]["status"] == "running"
  end

  defp boot do
    start_supervised!(Streams)
    start_supervised!(Shell)
  end

  # The streams die with their row write still pending, as in a power cut.
  defp kill_and_boot(while_down \\ fn -> :ok end) do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(HalC2.Streams.Supervisor) do
      gone = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^gone, :process, _, _}
    end

    stop_supervised!(Shell)
    stop_supervised!(Streams)
    while_down.()
    boot()
  end

  # A snapshot whose bytes are gone, which fails every load of the stream.
  defp damage(id) do
    {:ok, db} = Exqlite.Sqlite3.open(Store.path())

    :ok =
      Exqlite.Sqlite3.execute(db, """
      INSERT OR REPLACE INTO hot_snapshots (stream, seq, state)
      SELECT key, 1, x'00' FROM streams WHERE id = '#{id}'
      """)

    :ok = Exqlite.Sqlite3.close(db)
  end

  defp idle_thread(id) do
    commit(id, thread(id))
    Streams.flush_shell(id)
  end

  defp thread(id) do
    [
      {"thread", id,
       %{"s" => %{"id" => id, "title" => "Idle", "createdAt" => @at, "updatedAt" => @at}}}
    ]
  end

  defp commit(id, changes), do: {:ok, _} = Streams.commit(id, :thread, changes)

  defp run(id, status) do
    [
      {"run", id,
       %{"s" => %{"id" => id, "ordinal" => 1, "status" => status, "requestedAt" => @at}}}
    ]
  end

  defp assert_row_of_stream(id) do
    row = Projection.row(Store.path(), id, StreamState.load(Store.path(), id))
    assert {^id, kind, stored} = List.keyfind(Store.list_shell(Store.path()), id, 0)
    assert {kind, stored} == row
    :ok = Shell.sync()
    # The shell adds to a project's row what a new thread there gets.
    {shown_kind, shown} = Shell.row(node(), id)
    assert {shown_kind, Map.take(shown, Map.keys(stored))} == row
    if kind == "thread", do: assert(shown == stored)
  end
end
