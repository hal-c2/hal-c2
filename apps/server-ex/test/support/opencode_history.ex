defmodule HalC2.Test.OpencodeHistory do
  @moduledoc """
  OpenCode's own history database, as `opencode` leaves it in a data folder, for tests of
  what the OpenCode plugin reads there (`plugins/opencode/mc/usage.ex`).
  """

  alias Exqlite.Sqlite3

  @doc """
  Writes the database `name` into `folder`. A row is `{table, id, type, created, data}`:
  `table` is `message` (whose `type` is nil) or OpenCode 2's `session_message`, `created`
  is in milliseconds, and `data` is the message, or text kept as it is. A sixth element
  names the session, "ses_1" otherwise.
  """
  def write(folder, rows, name \\ "opencode.db") do
    File.mkdir_p!(folder)
    {:ok, db} = Sqlite3.open(Path.join(folder, name))

    :ok =
      Sqlite3.execute(db, """
      CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER,
        time_updated INTEGER, data TEXT);
      CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, type TEXT,
        seq INTEGER, time_created INTEGER, time_updated INTEGER, data TEXT);
      """)

    for row <- rows do
      {table, id, type, created, data, session} =
        if tuple_size(row) == 6, do: row, else: Tuple.insert_at(row, 5, "ses_1")

      {columns, values} =
        if table == "message",
          do: {"id, session_id, time_created, data", [id, session, created]},
          else: {"id, session_id, time_created, type, data", [id, session, created, type]}

      data = if is_binary(data), do: data, else: JSON.encode!(data)
      marks = Enum.map_join(1..(length(values) + 1), ", ", &"?#{&1}")
      {:ok, insert} = Sqlite3.prepare(db, "INSERT INTO #{table} (#{columns}) VALUES (#{marks})")
      :ok = Sqlite3.bind(insert, values ++ [data])
      :done = Sqlite3.step(db, insert)
      :ok = Sqlite3.release(db, insert)
    end

    :ok = Sqlite3.close(db)
  end
end
