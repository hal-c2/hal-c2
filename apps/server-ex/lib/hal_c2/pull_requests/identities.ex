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
    now = System.monotonic_time(:millisecond)
    held = :persistent_term.get(@held, %{})
    key = {provider, host, credential}

    case held[key] do
      {at, identity} when now - at < @ttl ->
        {:ok, identity}

      _ ->
        with {:ok, identity} <- read.() do
          HalC2.PersistentTerm.put(@held, Map.put(held, key, {now, identity}))
          {:ok, identity}
        end
    end
  end

  @doc "Forgets every identity held."
  def forget, do: :persistent_term.erase(@held)
end
