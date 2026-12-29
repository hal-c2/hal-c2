defmodule HalC2.PullRequests.Identities do
  @moduledoc """
  Who is signed in to a host, believed for ten minutes per credential, so a run of reads
  asks the host once. The credential is a fingerprint of the token the host's CLI holds
  (nil when it holds none): signing in as someone else changes it, and is noticed at
  once. `pullRequests.invalidate` with no reference forgets every one.
  """

  @ttl 600_000
  @held {__MODULE__, :held}

  @doc """
  What `read` answers (`{:ok, identity}`) for `provider` on `host` under `credential`,
  held from an earlier read when one answered in the last ten minutes. A failed read is
  not held.
  """
  def believed(provider, host, credential, read) do
    key = {provider, host, credential}

    with :miss <- held(provider, host, credential),
         now = System.monotonic_time(:millisecond),
         {:ok, identity} <- read.() do
      # The whole map is replaced, so writes for different keys go one at a time, each
      # onto the map as the last one left it: none is lost to a snapshot read earlier.
      held_at = {now, identity}
      locked(fn -> HalC2.PersistentTerm.put(@held, Map.put(all(), key, held_at)) end)
      {:ok, identity}
    end
  end

  @doc """
  The identity `believed/4` holds for `provider` on `host` under `credential` from a
  read in the last ten minutes (`{:ok, identity}`), else `:miss`. Never reads.
  """
  def held(provider, host, credential) do
    case all()[{provider, host, credential}] do
      {at, identity} ->
        if System.monotonic_time(:millisecond) - at < @ttl, do: {:ok, identity}, else: :miss

      _ ->
        :miss
    end
  end

  # Whose identities are an account's name and id. What else is held here
  # (`HalC2.SourceControl.HeldAsk`) can have a tool's sign-ins in it.
  @accounts ~w(github gitlab bitbucket)

  @doc """
  The accounts held for the hosts of pull requests, by their key and with their age (ms),
  for `restore/2` in a later run.
  """
  def aged do
    now = System.monotonic_time(:millisecond)

    for {{provider, _, _} = key, {at, identity}} <- all(),
        provider in @accounts and now - at < @ttl,
        do: {key, now - at, identity}
  end

  @doc "Holds what `aged/0` gave `elapsed` ms ago, but for what was read since."
  def restore([], _elapsed), do: :ok

  def restore(aged, elapsed) do
    now = System.monotonic_time(:millisecond)
    held = Map.new(aged, fn {key, age, identity} -> {key, {now - age - elapsed, identity}} end)
    locked(fn -> HalC2.PersistentTerm.put(@held, Map.merge(held, all())) end)
  end

  @doc "Forgets every identity held."
  def forget, do: locked(fn -> :persistent_term.erase(@held) end)

  defp all, do: :persistent_term.get(@held, %{})

  defp locked(update), do: :global.trans({@held, self()}, update, [node()])
end
