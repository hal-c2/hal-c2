defmodule HalC2.Test.OpencodeDatabase do
  @moduledoc """
  OpenCode 2's own database under a data folder of the test's, as far as the accounts
  connected in it (its `credential` table).
  """

  alias Exqlite.Sqlite3

  @doc """
  Writes `opencode/opencode.db` under `data` with `rows`, oldest first: each
  `{integration, value, active}`, `value` as OpenCode keeps it (`key/1`).
  """
  def write(data, rows) do
    file = Path.join(data, "opencode/opencode.db")
    File.mkdir_p!(Path.dirname(file))
    {:ok, db} = Sqlite3.open(file)

    :ok =
      Sqlite3.execute(db, """
      CREATE TABLE credential (id text PRIMARY KEY, integration_id text, value text,
        active integer, time_created integer, time_updated integer)
      """)

    {:ok, insert} = Sqlite3.prepare(db, "INSERT INTO credential VALUES (?, ?, ?, ?, ?, ?)")

    for {{integration, value, active}, n} <- Enum.with_index(rows, 1) do
      :ok =
        Sqlite3.bind(insert, ["cred_#{n}", integration, JSON.encode!(value), active, n, n])

      :done = Sqlite3.step(db, insert)
      :ok = Sqlite3.reset(insert)
    end

    :ok = Sqlite3.release(db, insert)
    :ok = Sqlite3.close(db)
    file
  end

  @doc "An API key as OpenCode 2 keeps it."
  def key(key), do: %{"type" => "key", "key" => key}
end
