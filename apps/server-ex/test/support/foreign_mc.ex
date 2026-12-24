defmodule HalC2.Test.ForeignMc do
  @moduledoc """
  A running MC of another release beside this VM's commands: another OS process
  (`sqlite3`) that holds the home's lock (`HalC2.HomeLock`) and has its store open, what
  it wrote last still in the `-wal`. `older/1` gives a store the format such an MC may
  have left it in.
  """

  import ExUnit.Assertions

  alias Exqlite.Sqlite3
  alias HalC2.HomeLock

  @doc "Starts it on the home `dir`, whose store is `store`."
  @spec start(Path.t(), Path.t()) :: [port]
  def start(dir, store) do
    sqlite3 = System.find_executable("sqlite3") || flunk("another MC is stood in by sqlite3")
    lock = Port.open({:spawn_executable, sqlite3}, [:binary, args: [HomeLock.path(dir)]])
    Port.command(lock, "BEGIN EXCLUSIVE;\nSELECT 'held';\n")
    assert_receive {^lock, {:data, "held" <> _}}, 5_000

    log = Port.open({:spawn_executable, sqlite3}, [:binary, args: [store]])

    Port.command(log, """
    .output /dev/null
    PRAGMA wal_autocheckpoint = 0;
    .output stdout
    INSERT OR REPLACE INTO meta VALUES ('test.mc', hex(randomblob(8)));
    SELECT 'open';
    """)

    assert_receive {^log, {:data, "open" <> _}}, 5_000
    assert File.stat!(store <> "-wal").size > 0
    [lock, log]
  end

  @doc "Ends it, as its input does."
  @spec stop([port]) :: :ok
  def stop(ports), do: Enum.each(ports, &Port.close/1)

  @doc "The bytes of the store and of its `-wal`."
  @spec files(Path.t()) :: %{Path.t() => binary}
  def files(store), do: Map.new([store, store <> "-wal"], &{&1, File.read!(&1)})

  @doc "Takes from the store what the search and the clients' app versions added to it."
  @spec older(Path.t()) :: :ok
  def older(store) do
    sql(store, [
      "DROP TRIGGER messages_refold",
      "DROP INDEX messages_unfolded",
      "ALTER TABLE messages DROP COLUMN folded",
      "ALTER TABLE auth_sessions DROP COLUMN app_version",
      "ALTER TABLE auth_pairing DROP COLUMN kind"
    ])
  end

  @doc "Runs statements on the store from a connection of their own."
  @spec sql(Path.t(), [String.t()]) :: :ok
  def sql(store, statements) do
    {:ok, db} = Sqlite3.open(store)
    for statement <- statements, do: :ok = Sqlite3.execute(db, statement)
    :ok = Sqlite3.close(db)
  end
end
