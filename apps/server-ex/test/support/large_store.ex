defmodule HalC2.Test.LargeStore do
  @moduledoc "Stores of several gigabytes that take no such room on the test's disk."

  alias Exqlite.Sqlite3

  @doc """
  Makes the closed store at `path` one of `size` bytes that cannot shrink while its MC
  runs. Its header counts pages the file has as a hole, which no table uses.
  """
  @spec grow(Path.t(), pos_integer) :: :ok
  def grow(path, size) do
    {:ok, db} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(db, "PRAGMA auto_vacuum = NONE; VACUUM; PRAGMA wal_checkpoint(TRUNCATE)")

    :ok = Sqlite3.close(db)
    {:ok, file} = :file.open(path, [:read, :write, :raw, :binary])
    # The page size and the page count, where SQLite's file format has them.
    {:ok, <<page::16>>} = :file.pread(file, 16, 2)
    pages = div(size, page)
    :ok = :file.pwrite(file, 28, <<pages::32>>)
    {:ok, _} = :file.position(file, pages * page)
    :ok = :file.truncate(file)
    :ok = :file.close(file)
  end
end
