defmodule HalC2.MigrationTest do
  use ExUnit.Case, async: true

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
