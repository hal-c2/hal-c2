defmodule HalC2.Acp.InstallLock do
  @moduledoc """
  One install or uninstall of a registry agent at a time (`HalC2.Acp.Catalog`), and no
  waiting for ever on the one under way: a caller gives up once the holder has made no
  progress for as long as the caller is willing to wait. The holder says it makes some
  with `progress/1`, so a slow download that is moving is waited for.

  The lock goes with the process that holds it. An install whose process died leaves
  nothing to take over.
  """

  @poll_ms 100

  @doc """
  Runs `fun` alone for agent `id`, or answers `:timeout` when another holder made no
  progress for `patience` milliseconds.
  """
  @spec run(String.t(), non_neg_integer, (-> result)) :: result | :timeout when result: term
  def run(id, patience, fun) do
    lock = {{__MODULE__, id}, self()}

    if acquire(lock, id, patience, count(id, :progress), now() + patience) do
      progress(id)

      try do
        fun.()
      after
        :global.del_lock(lock, [node()])
      end
    else
      :timeout
    end
  end

  defp acquire(lock, id, patience, seen, deadline) do
    progress = count(id, :progress)

    cond do
      :global.set_lock(lock, [node()], 0) ->
        true

      progress != seen ->
        Process.sleep(min(@poll_ms, patience))
        acquire(lock, id, patience, progress, now() + patience)

      now() >= deadline ->
        false

      true ->
        Process.sleep(min(@poll_ms, patience))
        acquire(lock, id, patience, seen, deadline)
    end
  end

  @doc "The holder of agent `id`'s lock got further."
  def progress(id), do: :counters.add(counters(id), 1, 1)

  @doc "A client prepared agent `id`: an uninstall asked for before this leaves its files."
  def prepared(id), do: :counters.add(counters(id), 2, 1)

  @doc "How often `id` was prepared since the MC started."
  def prepares(id), do: count(id, :prepares)

  defp count(id, :progress), do: :counters.get(counters(id), 1)
  defp count(id, :prepares), do: :counters.get(counters(id), 2)

  # One set of counters per agent for as long as the MC runs, made under a lock of its
  # own so two first callers count on the same one.
  defp counters(id) do
    key = {__MODULE__, :counters, id}

    with nil <- :persistent_term.get(key, nil) do
      :global.trans(
        {key, self()},
        fn ->
          with nil <- :persistent_term.get(key, nil) do
            counters = :counters.new(2, [])
            HalC2.PersistentTerm.put(key, counters)
            counters
          end
        end,
        [node()]
      )
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
