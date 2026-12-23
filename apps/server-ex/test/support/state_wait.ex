defmodule HalC2.Test.StateWait do
  @moduledoc """
  Waits on what a process knows and tells nobody, such as that Claude started a
  prompt: the thread's stream need not change after it, so a wait that re-checks on
  the stream's changes can miss it.
  """

  @doc """
  Waits until `fun` returns a truthy value for the state of `process`, re-checking on
  each message it takes; returns that value. Raises after `timeout` ms.
  """
  def until(process, fun, timeout) do
    test = self()
    hook = make_ref()

    # Told as a message comes in: the state asked for next is the one it left.
    told = fn
      :told, {:in, _message}, _process ->
        send(test, hook)
        :told

      :told, _event, _process ->
        :told
    end

    :ok = :sys.install(process, {hook, told, :told})
    deadline = System.monotonic_time(:millisecond) + timeout
    result = look(process, hook, fun, deadline)
    :sys.remove(process, hook)
    result
  end

  defp look(process, hook, fun, deadline) do
    state = :sys.get_state(process)

    fun.(state) ||
      receive do
        ^hook -> look(process, hook, fun, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          raise "#{inspect(process)} never got there; its state: #{inspect(state, limit: 40)}"
      end
  end
end
