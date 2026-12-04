defmodule HalC2.Auth.ExchangeLimit do
  @moduledoc """
  A per-client limit on failed `/oauth/token` exchanges (#1037). The exchange is
  unauthenticated, and each attempt costs an ES256 verification plus a credential
  lookup, so an unpaired LAN peer could send them as fast as it liked.

  Failures are counted per remote address in a fixed window; at the limit the
  router answers 429 with `Retry-After` without looking at the attempt. A
  successful exchange clears the address, so pairings that work are never
  throttled by earlier mistyped ones beyond the window of failures itself. The
  table is bounded: expired windows go on `HalC2.Auth`'s pruning and whenever it
  fills, and past the cap the longest-held windows go first. `HalC2.Auth` creates
  the table and keeps it across its restarts; without it every attempt is allowed
  (the exchange then fails for want of an Auth server anyway).
  """

  @table __MODULE__.Failures
  @window_ms 60_000
  @max_failures 20
  @max_entries 1024

  @doc "The failures table, which `HalC2.Auth` creates and keeps across its restarts."
  def table, do: @table

  @doc """
  Whether an exchange from `ip` may be attempted now: `:ok`, or
  `{:error, retry_after_seconds}` when its failures in the current window are at
  the limit. Time is `HalC2.Auth.now/0` milliseconds unless given.
  """
  def check(ip, now \\ HalC2.Auth.now()) do
    case live(ip, now) do
      {started, count} when count >= @max_failures ->
        {:error, max(div(@window_ms - (now - started) + 999, 1000), 1)}

      _ ->
        :ok
    end
  end

  @doc "Records one failed exchange from `ip`."
  def failed(ip, now \\ HalC2.Auth.now()) do
    if table?() do
      case :ets.lookup(@table, ip) do
        [{^ip, started, _count}] when now - started < @window_ms ->
          :ets.update_counter(@table, ip, {3, 1})

        _ ->
          bound()
          :ets.insert(@table, {ip, now, 1})
      end
    end

    :ok
  end

  @doc "Forgets `ip`'s failures: a successful exchange starts it clean."
  def succeeded(ip) do
    if table?(), do: :ets.delete(@table, ip)
    :ok
  end

  @doc "Forgets windows that have run out; returns how many."
  def prune(now \\ HalC2.Auth.now()) do
    if table?(),
      do:
        :ets.select_delete(@table, [{{:_, :"$1", :_}, [{:<, :"$1", now - @window_ms}], [true]}]),
      else: 0
  end

  defp live(ip, now) do
    with true <- table?(),
         [{^ip, started, count}] <- :ets.lookup(@table, ip),
         true <- now - started < @window_ms do
      {started, count}
    else
      _ -> nil
    end
  end

  # Keeps the table at most `@max_entries`: run-out windows first, then the
  # longest-held ones. Only called before an insert into a full table.
  defp bound do
    if :ets.info(@table, :size) >= @max_entries do
      prune()

      if :ets.info(@table, :size) >= @max_entries do
        @table
        |> :ets.tab2list()
        |> Enum.sort_by(&elem(&1, 1))
        |> Enum.take(:ets.info(@table, :size) - @max_entries + 1)
        |> Enum.each(&:ets.delete(@table, elem(&1, 0)))
      end
    end
  end

  defp table?, do: :ets.whereis(@table) != :undefined
end
