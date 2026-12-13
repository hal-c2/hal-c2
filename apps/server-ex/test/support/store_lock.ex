defmodule HalC2.Test.StoreLock do
  @moduledoc """
  Another writer holding a store's write lock past the store's wait for it, once, as a
  backup tool or a second program on the file does.

  `hold_once/2` takes the lock on its own connection and lets it go from inside the
  store's warning that it will try again: the store's next try then finds the
  database free, however slowly anything runs, with no timing in the test. The
  store's wait for a lock is cut to 10 ms a try so the first try gives up promptly.
  Each retry the store logs is sent to the caller as `{:store_retried, ref}`.
  `release/1` undoes all of it.
  """

  alias Exqlite.Sqlite3

  @retry "the store found the database locked by another writer"

  @spec hold_once(GenServer.server(), String.t()) :: map
  def hold_once(store, path) do
    store = GenServer.whereis(store)
    busy_timeout(store, 10)
    parent = self()

    locker =
      spawn(fn ->
        {:ok, db} = Sqlite3.open(path)
        :ok = Sqlite3.execute(db, "BEGIN IMMEDIATE")
        send(parent, {:locked, self()})

        receive do
          {:release, from} ->
            :ok = Sqlite3.execute(db, "ROLLBACK")
            Sqlite3.close(db)
            send(from, {:released, self()})
        end
      end)

    receive do: ({:locked, ^locker} -> :ok)

    ref = make_ref()
    id = :"hal_c2_store_lock_#{System.unique_integer([:positive])}"
    config = %{store: store, locker: locker, notify: parent, ref: ref}
    :ok = :logger.add_handler(id, __MODULE__, %{config: config, level: :warning})
    %{id: id, ref: ref, store: store, locker: locker}
  end

  @doc "Lets go of the lock if the store never asked, and gives the store its wait back."
  @spec release(map) :: :ok
  def release(%{id: id, store: store, locker: locker}) do
    :logger.remove_handler(id)
    let_go(locker)
    if Process.alive?(store), do: busy_timeout(store, 5000)
    :ok
  end

  @doc false
  def log(%{msg: msg, meta: %{pid: pid}}, %{config: %{store: pid} = config}) do
    if String.starts_with?(text(msg), @retry) do
      # In the store's own process, before its next try.
      let_go(config.locker)
      send(config.notify, {:store_retried, config.ref})
    end
  end

  def log(_event, _config), do: :ok

  # A locker that already let go is gone, and its monitor says so at once.
  defp let_go(locker) do
    ref = Process.monitor(locker)
    send(locker, {:release, self()})

    receive do
      {:released, ^locker} -> Process.demonitor(ref, [:flush])
      {:DOWN, ^ref, :process, ^locker, _} -> :ok
    end
  end

  defp busy_timeout(store, ms) do
    :sys.replace_state(store, fn state ->
      :ok = Sqlite3.execute(state.db, "PRAGMA busy_timeout = #{ms}")
      state
    end)
  end

  defp text({:string, chardata}), do: IO.chardata_to_string(chardata)
  defp text({:report, report}), do: inspect(report)
  defp text({format, args}), do: format |> :io_lib.format(args) |> IO.chardata_to_string()
end
