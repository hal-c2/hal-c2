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

    try do
      look(process, hook, fun, deadline)
    after
      forget(process, hook)
    end
  end

  defp look(process, hook, fun, deadline) do
    state = :sys.get_state(process)

    cond do
      value = fun.(state) ->
        value

      told?(hook, deadline) ->
        look(process, hook, fun, deadline)

      true ->
        raise "#{inspect(process)} never got there; its state: #{inspect(state, limit: 40)}"
    end
  end

  # Past the deadline a notice no longer counts, or a busy process would put off the end.
  defp told?(hook, deadline) do
    left = deadline - System.monotonic_time(:millisecond)

    left > 0 and
      receive do
        ^hook -> true
      after
        left -> false
      end
  end

  # The process sends its last notice before it answers the hook's removal, so none is
  # left to come. One that has ended has no hook, and must not hide why the wait failed.
  defp forget(process, hook) do
    try do
      :sys.remove(process, hook)
    catch
      :exit, _reason -> :ok
    end

    drain(hook)
  end

  defp drain(hook) do
    receive do
      ^hook -> drain(hook)
    after
      0 -> :ok
    end
  end
end
