defmodule HalC2.Test.BrokenDisk do
  @moduledoc """
  The errors SQLite itself gives when the disk under a database fails, each brought about
  on a small database of the test's own: nothing is filled and no permission changes.
  """
  alias Exqlite.Sqlite3

  @doc "What SQLite answers for `problem`, met in a database under `dir`."
  @spec error(:cannot_open | :full | :read_only, Path.t()) :: {:error, String.t() | atom}
  def error(:cannot_open, dir), do: Sqlite3.open(Path.join([dir, "not-there", "db.sqlite"]))

  def error(problem, dir) do
    path = Path.join(dir, "broken-#{System.unique_integer([:positive])}.sqlite")
    {:ok, db} = Sqlite3.open(path)
    :ok = Sqlite3.execute(db, "CREATE TABLE log (body BLOB)")
    :ok = Sqlite3.execute(db, limit(problem))
    answer = Sqlite3.execute(db, "INSERT INTO log VALUES (randomblob(100000))")
    Sqlite3.close(db)
    {:error, _} = answer
  end

  defp limit(:full), do: "PRAGMA max_page_count = 2"
  defp limit(:read_only), do: "PRAGMA query_only = ON"

  @doc """
  A `:store_hook` that fails recording on `stream` as the disk would; other streams are
  recorded as ever.
  """
  def fail_append(stream, problem, dir, :append_change, stream), do: :ok = error(problem, dir)
  def fail_append(_stream, _problem, _dir, _stage, _other), do: :ok
end
