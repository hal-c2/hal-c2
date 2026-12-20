defmodule HalC2.Test.FullDevice do
  @moduledoc """
  An IO device on a full disk: every request fails with `:enospc`, as a write to
  `/dev/full` does, without filling a real filesystem. Ends with the process that
  started it.
  """

  @doc "Starts the device, linked to the caller."
  def start, do: HalC2.Pump.spawn_link(__MODULE__, nil)

  @doc false
  def step(state, :start), do: wait(state)

  def step(state, {:message, {:io_request, from, reply_as, _request}}) do
    send(from, {:io_reply, reply_as, {:error, :enospc}})
    wait(state)
  end

  defp wait(state), do: {:receive, %{io_request: true}, :infinity, state}
end
