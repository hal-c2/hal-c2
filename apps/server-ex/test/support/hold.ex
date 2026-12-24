defmodule HalC2.Test.Hold do
  @moduledoc """
  Holds a process a test stops at a known point, such as the store in the middle of a
  commit, for as long as the test wants it there and no longer than the test lives. It
  is frozen, as a held process waits in this module's code.
  """

  use HalC2.Frozen

  @doc "Holds the caller until it is sent `message` or the process `test` ends."
  def until(message, test) do
    ref = Process.monitor(test)

    receive do
      ^message ->
        Process.demonitor(ref, [:flush])
        :ok

      {:DOWN, ^ref, _, _, _} ->
        :ok
    end
  end
end
