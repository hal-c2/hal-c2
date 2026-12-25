defmodule HalC2.DoctorTest do
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias HalC2.{Doctor, Store}
  alias HalC2.Test.LargeStore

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

  # Upstream #29956. The store's pages past its real ones cost no disk: the file is sparse.
  test "it warns what a reclaim needs before one starts, and says each step", %{tmp_dir: dir} do
    for gigabytes <- [2, 4] do
      path = dir |> Path.join("#{gigabytes}") |> tap(&File.mkdir_p!/1) |> store()
      LargeStore.grow(path, gigabytes * 1_000_000_000)

      # Listed, and so asked about too, before anything is chosen.
      assert {:ok, listed} = Doctor.command(["--dry-run"], path: path)
      test = self()

      say = fn line -> send(test, {:said, line, Store.space(path).vacuum}) end
      assert {:ok, report} = Doctor.command(["--fix"], path: path, say: say)
      assert Store.space(path).vacuum == :incremental

      [{warning, :none} | steps] = said()
      assert listed =~ warning
      # Two copies when the disk holds SQLite's temporary files too, one on each when not.
      assert [_, needed, free] =
               Regex.run(
                 ~r/takes longer the larger .* up to ([\d.]+) GB .*\(([\d.]+) .?B is free/,
                 warning
               )

      assert (String.to_float(needed) / gigabytes / 1.1) in [1.0, 2.0]
      assert String.to_float(free) > 0

      names = for {line, _} <- steps, not (line =~ "done in"), do: line

      assert names == [
               "Checking the projections",
               "Checking the projections again",
               "Shrinking the store (#{gigabytes}.0 GB)"
             ]

      for [{_, _}, {took, _}] <- Enum.chunk_every(steps, 2),
          do: assert(took =~ ~r/^  done in [\d.]+ s$/)

      # Said as it starts, not once the store was shrunk.
      assert {_, :none} = Enum.at(steps, 4)
      assert report =~ "Store size: #{gigabytes}.0 GB before"
    end
  end

  test "a repair that shrinks nothing gives no warning about space", %{tmp_dir: dir} do
    path = store(dir)
    test = self()
    say = &send(test, {:said, &1, nil})
    assert {:ok, "Nothing to repair"} = Doctor.command(["--fix"], path: path, say: say)
    assert said() == []
  end

  defp said do
    receive do
      {:said, line, vacuum} -> [{line, vacuum} | said()]
    after
      0 -> []
    end
  end
end
