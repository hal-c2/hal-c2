defmodule HalC2.Test.VcsWatch do
  @moduledoc """
  Waits for a `HalC2.Vcs.Watch` to finish the status reads it runs off its process.
  """

  import ExUnit.Assertions, only: [flunk: 1]

  @doc """
  The watcher's state once no read of it is running: each reader's exit is the receipt,
  and the watcher has handled what it sent by the time it answers.
  """
  def settle(watch, timeout \\ 30_000) do
    case :sys.get_state(watch) do
      %{reading: {_ref, _again?, pid}} ->
        ref = Process.monitor(pid)

        receive do
          {:DOWN, ^ref, :process, ^pid, _} -> settle(watch, timeout)
        after
          timeout -> flunk("the status read of #{inspect(watch)} did not finish")
        end

      state ->
        state
    end
  end

  @doc "Like `settle/2`, by the checkout's path."
  def settle_cwd(cwd) do
    [{watch, _}] = Registry.lookup(HalC2.Vcs.Registry, cwd)
    settle(watch)
  end
end
