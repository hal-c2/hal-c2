defmodule HalC2.DoctorTest do
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias HalC2.{Doctor, Store}

  @moduletag :tmp_dir

  defp store(dir) do
    path = Path.join(dir, "hal-c2.sqlite")
    {:ok, pid} = Store.start_link(path: path, name: nil)
    GenServer.stop(pid)
    path
  end

  test "flags it does not know get its usage", %{tmp_dir: dir} do
    assert {:error, "usage: " <> _} = Doctor.command(["--force"], path: store(dir))
  end

  test "a home with no store has nothing to check", %{tmp_dir: dir} do
    path = Path.join(dir, "hal-c2.sqlite")
    assert Doctor.command(["--fix"], path: path) == {:ok, "No store at #{path}"}
    refute File.exists?(path)
  end

  test "a clean store has nothing to repair", %{tmp_dir: dir} do
    assert Doctor.command(["--fix"], path: store(dir)) == {:ok, "Nothing to repair"}
  end

  test "the few pages a running store frees are not worth a repair", %{tmp_dir: dir} do
    path = Path.join(dir, "hal-c2.sqlite")
    {:ok, pid} = Store.start_link(path: path, name: nil)
    :ok = Store.put_meta(pid, "scratch", String.duplicate("x", 200_000))
    :ok = Store.delete_meta(pid, "scratch")
    {:ok, _} = Store.checkpoint(pid)
    GenServer.stop(pid)

    assert Store.space(path).free > 0
    assert Doctor.command(["--fix"], path: path) == {:ok, "Nothing to repair"}
  end

  test "it changes nothing while another process holds the home", %{tmp_dir: dir} do
    path = store(dir)
    lock = Path.join(dir, "mc.lock")
    {:ok, holder} = Sqlite3.open(lock)
    :ok = Sqlite3.execute(holder, "BEGIN EXCLUSIVE")

    try do
      assert {:error, message} = Doctor.command(["--fix"], path: path, lock: lock)
      assert message =~ "is open" and message =~ "Nothing was changed"
    after
      Sqlite3.close(holder)
    end

    # Let go, the home is the doctor's.
    assert {:ok, _} = Doctor.command(["--fix"], path: path, lock: lock)
  end

  test "refused by a live MC, it names that MC's process", %{tmp_dir: dir} do
    path = store(dir)
    lock = Path.join(dir, "mc.lock")
    record = Path.join(dir, "server-runtime.json")
    pid = String.to_integer(System.pid())
    File.write!(record, JSON.encode!(%{"pid" => pid, "origin" => "http://127.0.0.1:3773"}))
    {:ok, holder} = Sqlite3.open(lock)
    :ok = Sqlite3.execute(holder, "BEGIN EXCLUSIVE")

    try do
      assert {:error, message} = Doctor.command(["--fix"], path: path, lock: lock, record: record)
      assert message =~ "process #{pid} (http://127.0.0.1:3773)"
      assert message =~ "Nothing was changed"
    after
      Sqlite3.close(holder)
    end
  end

  test "an MC starting while it repairs is refused the home, which is free after", %{tmp_dir: dir} do
    path = store(dir)
    lock = Path.join(dir, "mc.lock")

    choose = fn repairs ->
      send(self(), {:start, HalC2.HomeLock.acquire(path: lock)})
      repairs
    end

    # A store made before the MC gave space back as it ran has a shrink to make.
    {:ok, db} = Sqlite3.open(path)
    :ok = Sqlite3.execute(db, "PRAGMA auto_vacuum = NONE; VACUUM")
    Sqlite3.close(db)

    assert {:ok, _} = Doctor.command([], path: path, lock: lock, tty?: true, choose: choose)
    assert_received {:start, {:error, :held}}
    assert HalC2.HomeLock.with_lock(lock, fn -> :free end) == :free
  end

  # The command a reclaim notice copies for a store outside any home's layout.
  test "--store names the store to repair", %{tmp_dir: dir} do
    path = store(dir)
    {:ok, db} = Sqlite3.open(path)
    :ok = Sqlite3.execute(db, "PRAGMA auto_vacuum = NONE")
    :ok = Sqlite3.execute(db, "VACUUM")
    :ok = Sqlite3.close(db)

    assert {:ok, text} = Doctor.command(["--dry-run", "--store", path])
    assert text =~ "Shrink the store"
    assert Store.space(path).vacuum == :none

    assert {:ok, _} = Doctor.command(["--fix", "--store", path])
    assert Store.space(path).vacuum == :incremental
  end

  test "--store and a home together are refused", %{tmp_dir: dir} do
    assert {:error, "Give --store or a home, not both." <> _} =
             Doctor.command(["--fix", "--store", store(dir), "--home-dir", dir])
  end

  test "fix/1 refuses a store another connection holds open", %{tmp_dir: dir} do
    path = store(dir)
    {:ok, pid} = Store.start_link(path: path, name: nil)

    try do
      assert Doctor.fix(path) == {:error, :open}
    after
      GenServer.stop(pid)
    end

    assert {:ok, _} = Doctor.fix(path)
  end
end
