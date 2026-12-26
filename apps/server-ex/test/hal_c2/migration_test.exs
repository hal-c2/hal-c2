defmodule HalC2.MigrationTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Exqlite.Sqlite3
  alias HalC2.{Migration, Store}

  @moduletag :tmp_dir

  # Upstream #30066: a copy kept the mode of a store made before it could give space
  # back while running, and never did.
  for mode <- ~w(NONE FULL INCREMENTAL), wal <- [false, true] do
    test "a copied store gives space back, from #{mode}#{if wal, do: ", open in WAL mode"}", %{
      tmp_dir: dir
    } do
      source = Path.join(dir, "home/.hal-c2/elixir/hal-c2.sqlite")
      File.mkdir_p!(Path.dirname(source))
      {:ok, db} = Sqlite3.open(source)
      journal = if unquote(wal), do: "WAL", else: "DELETE"

      for sql <- [
            "PRAGMA auto_vacuum = #{unquote(mode)}",
            "PRAGMA journal_mode = #{journal}",
            "CREATE TABLE kept (text TEXT)",
            "INSERT INTO kept VALUES ('mine')"
          ],
          do: :ok = Sqlite3.execute(db, sql)

      unless unquote(wal), do: Sqlite3.close(db)
      before = files(Path.dirname(source))

      dirs = Map.new(~w(config data state cache)a, &{&1, Path.join(dir, "new/#{&1}")})
      home = Path.join(dir, "home")
      assert {:migrated, _} = Migration.run(dirs: dirs, env: %{}, user_home: home)

      copy = Path.join(dirs.data, "hal-c2.sqlite")
      assert Store.space(copy).vacuum == :incremental
      assert query(copy, "SELECT text FROM kept") == [["mine"]]
      # The old home is only read.
      assert files(Path.dirname(source)) == before
      if unquote(wal), do: Sqlite3.close(db)
    end
  end

  # Upstream #25301.
  describe "copies earlier starts left" do
    setup %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "home/.hal-c2/elixir"))
      File.write!(Path.join(dir, "home/.hal-c2/elixir/environment-id"), "old")
      %{dirs: Map.new(~w(config data state cache)a, &{&1, Path.join(dir, "new/#{&1}")})}
    end

    test "go when their MC is gone, whatever has its pid now", %{tmp_dir: dir} = context do
      gone = copy(context, 99_999_999)
      own = copy(context, System.pid())
      other = copy(context, running(dir, "sleeper"), :config)
      mc = copy(context, running(dir, "beam.smp"))

      assert {:migrated, _} = migrate(context)
      for copy <- [gone, own, other], do: refute(File.exists?(copy))
      assert File.read!(Path.join(mc, "environment-id")) == "partial"
      assert File.read!(Path.join(context.dirs.data, "environment-id")) == "old"
    end

    test "are only folders with the MC's own name for one", %{tmp_dir: dir} = context do
      kept =
        for name <- ~w(old 99999999-x 099999999 -1), do: copy(context, name)

      file = context.dirs.data <> ".migrating-99999998"
      File.write!(file, "a note")
      elsewhere = Path.join(dir, "elsewhere")
      File.mkdir_p!(elsewhere)
      File.write!(Path.join(elsewhere, "photo"), "mine")
      link = context.dirs.data <> ".migrating-99999997"
      File.ln_s!(elsewhere, link)

      assert {:migrated, _} = migrate(context)
      for copy <- kept, do: assert(File.exists?(Path.join(copy, "environment-id")))
      assert File.read!(file) == "a note"
      assert File.read!(Path.join(link, "photo")) == "mine"
    end

    test "that cannot be removed are logged, and the start goes on", context do
      stuck = copy(context, 99_999_999)
      locked = Path.join(stuck, "secrets")
      File.mkdir_p!(locked)
      File.write!(Path.join(locked, "token"), "x")
      File.chmod!(locked, 0o500)
      on_exit(fn -> File.chmod(locked, 0o700) end)
      other = copy(context, 99_999_998)

      log = capture_log(fn -> assert {:migrated, _} = migrate(context) end)
      assert log =~ "Could not remove the unfinished copy #{stuck}: #{stuck}: "
      assert log =~ "it could not be emptied"
      refute File.exists?(other)
    end
  end

  defp migrate(%{tmp_dir: dir, dirs: dirs}),
    do: Migration.run(dirs: dirs, env: %{}, user_home: Path.join(dir, "home"))

  defp copy(%{dirs: dirs}, pid, kind \\ :data) do
    copy = "#{dirs[kind]}.migrating-#{pid}"
    File.mkdir_p!(copy)
    File.write!(Path.join(copy, "environment-id"), "partial")
    copy
  end

  # The pid of a process called `name` that runs until the test ends.
  defp running(dir, name) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\necho up\nread _\n")
    File.chmod!(path, 0o755)
    port = Port.open({:spawn_executable, path}, [:binary, args: []])
    assert_receive {^port, {:data, "up\n"}}, 10_000
    {:os_pid, pid} = Port.info(port, :os_pid)
    pid
  end

  defp files(dir),
    do:
      for(
        name <- File.ls!(dir),
        not String.ends_with?(name, "-shm"),
        into: %{},
        do: {name, File.read!(Path.join(dir, name))}
      )

  defp query(path, sql) do
    {:ok, db} = Sqlite3.open(path, mode: :readonly)
    {:ok, stmt} = Sqlite3.prepare(db, sql)
    {:ok, rows} = Sqlite3.fetch_all(db, stmt)
    Sqlite3.release(db, stmt)
    Sqlite3.close(db)
    rows
  end
end
