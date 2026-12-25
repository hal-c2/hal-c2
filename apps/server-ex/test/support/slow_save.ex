defmodule HalC2.Test.SlowSave do
  @moduledoc """
  A save that takes as long as the test likes: `hold/0` returns with `HalC2.Store` inside
  the transaction of an append, its process and the database's write lock held, until
  `release/1`.
  """

  import ExUnit.Assertions

  @doc "Starts the save, on a thread of its own, and answers the store holding it."
  @spec hold() :: pid
  def hold do
    Application.put_env(:hal_c2, :store_hook, {__MODULE__, :wait, [self()]})
    title = %{"s" => %{"title" => "x"}}
    spawn(fn -> HalC2.Store.append([{:thread, "slow", [{"thread", "slow", title}]}]) end)
    assert_receive {:saving, store}, HalC2.Test.Wait.ms()
    Application.delete_env(:hal_c2, :store_hook)
    ExUnit.Callbacks.on_exit(fn -> release(store) end)
    store
  end

  @doc "Lets the save finish."
  @spec release(pid) :: :go
  def release(store), do: send(store, :go)

  @doc false
  def wait(test, _stage, _stream) do
    send(test, {:saving, self()})
    receive do: (:go -> :ok)
  end
end
