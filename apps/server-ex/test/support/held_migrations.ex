defmodule HalC2.Test.HeldMigrations do
  @moduledoc """
  A store's migrations one at a time: each says which it is before it runs, and that log line
  goes to the test as `{:migration, store_pid, line}` and waits for `go/1`. So a test sees an
  MC in the middle of them, or ends it there, without timing anything.
  """

  import ExUnit.Assertions

  alias HalC2.Test.Wait

  @doc """
  Holds the migrations of the stores this VM opens until the test ends, or, with `call`
  (`&:erpc.call(node, &1, &2, &3)`), of a peer's until it does.
  """
  def hold(call \\ nil) do
    (call || (&apply/3)).(__MODULE__, :install, [self()])
    if call == nil, do: ExUnit.Callbacks.on_exit(&uninstall/0)
    :ok
  end

  @doc false
  def install(test) do
    :ok = :logger.set_module_level(HalC2.Store, :info)
    :ok = :logger.add_primary_filter(__MODULE__, {&__MODULE__.filter/2, test})
  end

  @doc "Lets migrations run as they do."
  def uninstall do
    :logger.remove_primary_filter(__MODULE__)
    :logger.unset_module_level(HalC2.Store)
  end

  @doc "The next migration held, as `{store_pid, line}`."
  def next do
    assert_receive {:migration, store, line}, Wait.ms()
    {store, line}
  end

  @doc "Runs the migration `store` is held at."
  def go(store), do: send(store, {__MODULE__, :go})

  @doc "Ends `store` where it is held, as a power cut does."
  def cut(store) do
    ref = Process.monitor(store)
    Process.exit(store, :kill)
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}, Wait.ms()
    :ok
  end

  @doc false
  # In the store's own process, which logs before it runs a migration.
  def filter(%{level: :info, msg: {:string, line}}, test) do
    line = IO.chardata_to_string(line)

    if line =~ ~r/^store migration \d/ do
      send(test, {:migration, self(), line})

      receive do
        {__MODULE__, :go} -> :ok
      end
    end

    :stop
  end

  def filter(_event, _test), do: :ignore
end
