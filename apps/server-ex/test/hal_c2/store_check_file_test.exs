defmodule HalC2.StoreCheckFileTest do
  # Upstream #35057: a damaged state database stopped the start with an untyped
  # "file is not a database" crash and nothing said what to do about it.
  use ExUnit.Case, async: false

  alias Exqlite.Sqlite3
  alias HalC2.Store

  @moduletag :tmp_dir

  test "a file that is not a database is named, with how to recover, and left as it was",
       %{tmp_dir: dir} do
    path = Path.join(dir, "hal-c2.sqlite")
    File.write!(path, "not a database, just a few bytes")

    assert {:error, message} = Store.check_file(path)
    assert message =~ path
    assert message =~ "file is not a database"
    assert message =~ "Quit HAL-C2"
    assert message =~ "-wal and -shm files aside"
    assert message =~ "restore them from a backup"

    assert File.read!(path) == "not a database, just a few bytes"
    refute File.exists?(path <> "-wal")
    refute File.exists?(path <> "-shm")
  end

  test "a database whose pages are damaged is named too", %{tmp_dir: dir} do
    path = Path.join(dir, "hal-c2.sqlite")
    {:ok, db} = Sqlite3.open(path)
    :ok = Sqlite3.execute(db, "CREATE TABLE t (x)")
    :ok = Sqlite3.close(db)

    # The schema's root page (page 1, after the 100-byte header) overwritten.
    <<header::binary-size(100), rest::binary>> = File.read!(path)
    File.write!(path, header <> :binary.copy(<<0xFF>>, byte_size(rest)))

    assert {:error, message} = Store.check_file(path)
    assert message =~ "database disk image is malformed"
    assert message =~ path
  end

  test "a sound store and a missing file pass", %{tmp_dir: dir} do
    path = Path.join(dir, "hal-c2.sqlite")
    assert Store.check_file(path) == :ok
    refute File.exists?(path)

    start_supervised!({Store, path: path, name: :check_file_store})
    assert Store.check_file(path) == :ok
  end
end
