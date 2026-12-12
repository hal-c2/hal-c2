defmodule HalC2.Auth.ExchangeLimit do
  @moduledoc """
  A per-client limit on failed `/oauth/token` exchanges (#1037). The exchange is
  unauthenticated, and each attempt costs an ES256 verification plus a credential
  lookup, so an unpaired LAN peer could send them as fast as it liked.

  Each attempt is reserved before any proof is verified, and counts as a failure
  until `succeeded/1` clears its address, so a burst of concurrent attempts is
  counted as it arrives rather than after it has been verified. Attempts are
  counted per remote address in a fixed window; past the limit the router verifies
  only attempts that name a grant Auth knows, so a valid pairing completes (unless
  that grant's own budget below is spent) while guesses are refused with 429 for the price of a credential lookup
  (`HalC2.Auth.grant_known?/1`), with no proof verification. Those known-grant
  attempts are then reserved against the grant itself (`reserve_grant/2`), so bad
  proofs on a live grant are bounded too. The table is bounded: expired windows go
  on `HalC2.Auth`'s pruning and whenever it fills, and past the cap the
  longest-held address windows go first, and grant windows only after them.
  `HalC2.Auth` creates the table and keeps it
  across its restarts; without it every attempt is allowed (the
  exchange then fails for want of an Auth server anyway).
  """

  @table __MODULE__.Failures
  @window_ms 60_000
  @max_failures 20
  # Failed proofs on one known grant, past its address's limit. A client holding
  # the grant fails only for transient reasons (clock skew, a retried proof), and
  # a few retries a minute cover that, while ten ES256 verifications a minute per
  # live grant cost nothing.
  #
  # The accepted trade-off: a sender who holds the grant secret and shares the
  # owner's already-limited address can spend this budget and delay the owner's
  # valid pairing by one window (60 s), even for a grant bound to the owner's DPoP
  # key that the sender cannot redeem. It needs both the secret and that address,
  # it lasts one window at a time, and the alternative is unbounded ES256 work for
  # anyone holding a live grant.
  @max_grant_failures 10
  @max_entries 1024

  @doc "The failures table, which `HalC2.Auth` creates and keeps across its restarts."
  def table, do: @table

  @doc """
  Reserves one exchange attempt from `ip`, counted as failed until `succeeded/1`:
  `:ok` while the window has room, or `{:limited, retry_after_seconds}` once the
  attempts in it pass the limit. Every step is one atomic ETS operation, so
  concurrent attempts and a concurrent success never lose or crash a count. Time
  is `HalC2.Auth.now/0` milliseconds unless given.
  """
  def reserve(ip, now \\ HalC2.Auth.now()), do: reserve(ip, @max_failures, now)

  @doc """
  Reserves one attempt on a grant Auth knows, made from an address past its
  limit, as `reserve/2` does for addresses but with a budget of
  #{@max_grant_failures}. The grant is keyed by its hash, never the secret.
  """
  def reserve_grant(token, now \\ HalC2.Auth.now()),
    do: reserve(grant_key(token), @max_grant_failures, now)

  @doc "Forgets `ip`'s attempts: a successful exchange starts it clean."
  def succeeded(ip) do
    if table?(), do: :ets.delete(@table, ip)
    :ok
  end

  @doc "Forgets the attempts on `token`: a successful exchange starts it clean."
  def grant_succeeded(token), do: succeeded(grant_key(token))

  defp reserve(key, limit, now) do
    if table?() do
      if not :ets.member(@table, key), do: bound(now)

      # A window that has run out starts again with this attempt.
      :ets.select_replace(@table, [
        {{key, :"$1", :_}, [{:"=<", :"$1", now - @window_ms}], [{{{:const, key}, now, 0}}]}
      ])

      case :ets.update_counter(@table, key, [{3, 1}, {2, 0}], {key, now, 0}) do
        [count, started] when count > limit ->
          {:limited, max(div(@window_ms - (now - started) + 999, 1000), 1)}

        _ ->
          :ok
      end
    else
      :ok
    end
  end

  # Addresses are 4- or 8-tuples, so a grant's key never collides with one.
  defp grant_key(token), do: {:grant, :crypto.hash(:sha256, token)}

  @doc "Forgets windows that have run out; returns how many."
  def prune(now \\ HalC2.Auth.now()) do
    if table?(),
      do:
        :ets.select_delete(@table, [
          {{:_, :"$1", :_}, [{:"=<", :"$1", now - @window_ms}], [true]}
        ]),
      else: 0
  end

  # Keeps the table under `@max_entries`: run-out windows go first, then the
  # longest-held ones (oldest window, then lowest key, so the order is the same
  # every time) down to seven eighths of the cap, so a flood of new addresses
  # pays for a sort once in a while rather than on every one. Address windows go
  # before any grant's: a sender with many addresses must not be able to push a
  # grant's spent budget out and start it again (#2092). Grant windows are still
  # held under the same cap, and only a grant Auth knows gets one. Only called
  # before a new key goes into a full table.
  defp bound(now) do
    if :ets.info(@table, :size) >= @max_entries do
      prune(now)
      size = :ets.info(@table, :size)

      if size >= @max_entries do
        @table
        |> :ets.tab2list()
        |> Enum.sort_by(fn {key, started, _count} -> {grant?(key), started, key} end)
        |> Enum.take(size - (@max_entries - div(@max_entries, 8)))
        |> Enum.each(&:ets.delete(@table, elem(&1, 0)))
      end
    end
  end

  defp grant?(key), do: match?({:grant, _}, key)

  defp table?, do: :ets.whereis(@table) != :undefined
end
