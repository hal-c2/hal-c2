defmodule HalC2Plugins.BrowserImport.Sqlite do
  @moduledoc """
  Reads a browser's SQLite store from a copy. Importing never changes the
  source browser: its database, and the write-ahead log beside it when there
  is one, are copied to a folder of the plugin's own and read there, so a
  store the browser holds open is read as it was and nothing of the browser's
  is written to. The copy goes away with the read.
  """

  alias Exqlite.Sqlite3

  @doc """
  Every row of `sql` over a copy of the store at `path`: `{:ok, rows}`, each
  row a list, or `{:error, message}` when the copy or the read fails.
  """
  def query(path, sql) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "hal-c2-browser-import-#{System.unique_integer([:positive])}"
      )

    try do
      with :ok <- File.mkdir_p(dir),
           :ok <- copy(path, dir),
           {:ok, db} <- Sqlite3.open(Path.join(dir, Path.basename(path))) do
        rows = run(db, sql)
        Sqlite3.close(db)
        rows
      else
        {:error, reason} -> {:error, describe(reason)}
      end
    after
      File.rm_rf(dir)
    end
  end

  defp copy(path, dir) do
    Enum.reduce_while([path, path <> "-wal", path <> "-shm"], :ok, fn file, :ok ->
      if File.exists?(file) do
        case File.cp(file, Path.join(dir, Path.basename(file))) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      else
        {:cont, :ok}
      end
    end)
  end

  defp run(db, sql) do
    with {:ok, stmt} <- Sqlite3.prepare(db, sql) do
      rows = collect(db, stmt, [])
      Sqlite3.release(db, stmt)
      rows
    end
  end

  defp collect(db, stmt, rows) do
    case Sqlite3.step(db, stmt) do
      {:row, row} -> collect(db, stmt, [row | rows])
      :done -> {:ok, Enum.reverse(rows)}
      {:error, reason} -> {:error, describe(reason)}
      other -> {:error, describe(other)}
    end
  end

  defp describe(reason) when is_atom(reason), do: :file.format_error(reason) |> to_string()
  defp describe(reason), do: inspect(reason)
end
