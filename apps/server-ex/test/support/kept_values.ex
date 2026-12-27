defmodule HalC2.Test.KeptValues do
  @moduledoc """
  Finds a value anywhere an MC keeps things, for a test that promises it is in none of
  them: every file under its home as it is, and every stored value of its database as the
  store reads it back (long patches and snapshots are compressed, so a search of the file
  alone would miss them).
  """

  alias Exqlite.Sqlite3

  @doc """
  Where `value` is kept under `home`: files, and `table.column` of its database. `except`
  names folders to leave out, such as the one a secret belongs in.
  """
  def places(home, value, except \\ []) do
    files =
      for path <- Path.wildcard(Path.join(home, "**"), match_dot: true),
          not Enum.any?(except, &String.starts_with?(path, &1 <> "/")),
          {:ok, content} <- [File.read(path)],
          contains?(content, value),
          do: Path.relative_to(path, home)

    files ++ stored(Path.join(home, "hal-c2.sqlite"), value)
  end

  defp stored(path, value) do
    {:ok, db} = Sqlite3.open(path, mode: :readonly)

    try do
      # A search index's own tables hold it in pieces; the table it indexes has it whole.
      for [table] <- rows(db, "SELECT name FROM sqlite_master WHERE type = 'table'"),
          [column] <- rows(db, "SELECT name FROM pragma_table_info('#{table}')"),
          Enum.any?(rows(db, ~s(SELECT "#{column}" FROM "#{table}")), &holds?(&1, value)),
          do: "#{table}.#{column}"
    after
      Sqlite3.close(db)
    end
  end

  defp rows(db, sql) do
    {:ok, statement} = Sqlite3.prepare(db, sql)
    {:ok, rows} = Sqlite3.fetch_all(db, statement)
    :ok = Sqlite3.release(db, statement)
    rows
  end

  defp holds?([stored], value) when is_binary(stored), do: contains?(decoded(stored), value)
  defp holds?(_row, _value), do: false

  defp decoded(<<0, compressed::binary>>),
    do: compressed |> :zstd.decompress() |> IO.iodata_to_binary()

  defp decoded(<<131, _::binary>> = term),
    do: term |> :erlang.binary_to_term() |> inspect(limit: :infinity, printable_limit: :infinity)

  defp decoded(stored), do: stored

  # As it is, or as JSON and `inspect/1` write it.
  defp contains?(content, value) do
    escaped = value |> JSON.encode!() |> String.slice(1..-2//1)
    String.contains?(content, [value, escaped])
  end
end
