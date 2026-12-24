defmodule HalC2.SourceControl.HeldAsk do
  @moduledoc """
  A question for a hosting tool that a frequent read (git status) needs answered but
  must not wait long on: the answer is held for ten minutes (`HalC2.PullRequests.Identities`,
  so `pullRequests.invalidate` forgets it), and an ask that outlasts its caller goes on
  for the next one, one at a time per key.
  """

  alias HalC2.PullRequests.Identities

  @doc """
  What `read` answers for `key` among `name`'s questions, held for ten minutes: a held
  answer at once, whatever the wait; else `read` is started, unless one is already
  running for `key`, and waited on for `wait` ms. nil when no answer came within the wait.
  """
  def ask(name, key, read, wait) do
    # A held answer is given here and now: a task would answer it only once scheduled,
    # which a wait of 0 does not allow for.
    case Identities.held(name, nil, key) do
      {:ok, answer} -> answer
      :miss -> start(name, key, read, wait)
    end
  end

  # Let go of once the wait is over: the ask outlives this caller, and its late answer
  # is dropped (the reply's alias is gone) rather than left in the caller's mailbox.
  defp start(name, key, read, wait) do
    task =
      Task.async(fn ->
        ask_once({name, key}, fn ->
          Identities.believed(name, nil, key, fn -> {:ok, read.()} end)
        end)
      end)

    case Task.yield(task, wait) do
      {:ok, answer} ->
        answer

      _ ->
        Task.ignore(task)
        nil
    end
  end

  # An ask already running for the key is not started again: this one answers nil.
  defp ask_once(key, ask) do
    lock = {{__MODULE__, key}, self()}

    if :global.set_lock(lock, [node()], 0) do
      try do
        {:ok, answer} = ask.()
        answer
      after
        :global.del_lock(lock, [node()])
      end
    end
  end
end
