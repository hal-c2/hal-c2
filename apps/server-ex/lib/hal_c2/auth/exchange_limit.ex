defmodule HalC2.Auth.ExchangeLimit do
  @moduledoc """
  A per-client limit on failed `/oauth/token` exchanges (#1037). The exchange is
  unauthenticated, and each attempt costs an ES256 verification plus a credential
  lookup, so an unpaired LAN peer could send them as fast as it liked.

  Each attempt is reserved before any proof is verified, and counts as a failure
  until `succeeded/1` clears its address, so a burst of concurrent attempts is
  counted as it arrives rather than after it has been verified. Attempts are
  counted per remote address in a fixed window; past the limit the router verifies
  only attempts that name a grant Auth knows, so a valid pairing always completes
  while guesses are refused with 429 for the price of one lookup. The table is
  bounded: expired windows go on `HalC2.Auth`'s pruning and whenever it fills, and
  past the cap the longest-held windows go first. `HalC2.Auth` creates the table
  and keeps it across its restarts; without it every attempt is allowed (the
  exchange then fails for want of an Auth server anyway).
  """

  @table __MODULE__.Failures
  @window_ms 60_000
  @max_failures 20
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
  def reserve(ip, now \\ HalC2.Auth.now()) do
    if table?() do
      if not :ets.member(@table, ip), do: bound(now)

      # A window that has run out starts again with this attempt.
      :ets.select_replace(@table, [
        {{ip, :"$1", :_}, [{:"=<", :"$1", now - @window_ms}], [{{{:const, ip}, now, 0}}]}
      ])

      case :ets.update_counter(@table, ip, [{3, 1}, {2, 0}], {ip, now, 0}) do
        [count, started] when count > @max_failures ->
          {:limited, max(div(@window_ms - (now - started) + 999, 1000), 1)}

        _ ->
          :ok
      end
    else
      :ok
    end
  end

  @doc "Forgets `ip`'s attempts: a successful exchange starts it clean."
  def succeeded(ip) do
    if table?(), do: :ets.delete(@table, ip)
    :ok
  end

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
  # longest-held ones (oldest window, then lowest address, so the order is the
  # same every time) down to seven eighths of the cap, so a flood of new
  # addresses pays for a sort once in a while rather than on every one. Only
  # called before a new address goes into a full table.
  defp bound(now) do
    if :ets.info(@table, :size) >= @max_entries do
      prune(now)
      size = :ets.info(@table, :size)

      if size >= @max_entries do
        @table
        |> :ets.tab2list()
        |> Enum.sort_by(fn {ip, started, _count} -> {started, ip} end)
        |> Enum.take(size - (@max_entries - div(@max_entries, 8)))
        |> Enum.each(&:ets.delete(@table, elem(&1, 0)))
      end
    end
  end

  defp table?, do: :ets.whereis(@table) != :undefined
end
