defmodule HalC2.AuthExchangeLimitPropTest do
  @moduledoc """
  `HalC2.Auth.ExchangeLimit` against a model of its promises (#1037): each
  attempt from an address counts until a success clears it; past 20 in a
  60-second window it is limited, with a `Retry-After` reaching the window's
  end; a window that ran out starts again; the table never holds more than 1024
  addresses, forgetting run-out windows and then the oldest ones, and a VM
  restart forgets it all. Attempts on a known grant from a limited address are
  counted against the grant the same way, keyed by its hash, with a budget of 10,
  and a full table forgets every address before any grant, so a flood cannot
  reset a grant's budget.
  Time is the model's clock, which commands advance. Concurrent attempts and
  successes on a few addresses and grants linearize against the same model.

  Addresses come from a small pool so they collide; `burst(ip, n)` sends `n`
  attempts from one address in a row, which is what reaches the limit (as
  `grant_burst` does on a grant), and `flood(n)` sends `n` attempts from
  addresses never seen before, which is what fills the table. In the parallel
  property most attempts come from one address and one grant, so the sequential
  prefix takes them near their limits and the branches race across them.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Auth.ExchangeLimit

  @moduletag timeout: :infinity

  @window 60_000
  @max_failures 20
  @max_grant_failures 10
  @max_entries 1024
  @t0 1_700_000_000_000
  @pool [{10, 0, 0, 1}, {10, 0, 0, 2}, {10, 0, 0, 3}]
  @grants ["pairing-a", "pairing-b", "desktop"]

  property "attempts are counted, limited and forgotten as promised",
    numtests: HalC2.Prop.numtests(100),
    max_size: 60 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            fresh_table()
            {history, state, result} = run_commands(__MODULE__, cmds)
            drop_table()

            (result == :ok)
            |> when_fail(
              IO.puts(HalC2.Prop.report(cmds, history, Map.delete(state, :entries), result))
            )
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  property "concurrent attempts and successes linearize",
    numtests: HalC2.Prop.numtests(100),
    max_size: 60 do
    forall cmds <- parallel_commands(__MODULE__, %{initial_state() | concurrent: true}) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            fresh_table()
            {history, state, result} = run_parallel_commands(__MODULE__, cmds)
            drop_table()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # The table as `HalC2.Auth` makes it; the case process owns it.
  defp fresh_table do
    drop_table()
    :ets.new(ExchangeLimit.table(), [:named_table, :public, write_concurrency: true])
  end

  defp drop_table do
    if :ets.whereis(ExchangeLimit.table()) != :undefined, do: :ets.delete(ExchangeLimit.table())
  end

  # --- model ------------------------------------------------------------------

  # entries: address or grant key => {window start, attempts}. next: the next
  # flood address.
  # concurrent: the parallel property, where the clock stands still and the table
  # stays small.
  def initial_state, do: %{clock: @t0, entries: %{}, next: 0, concurrent: false}

  def command(%{concurrent: true}) do
    frequency([
      {12, {:call, __MODULE__, :reserve, [hd(@pool), @t0]}},
      {3, {:call, __MODULE__, :reserve, [oneof(@pool), @t0]}},
      {1, {:call, __MODULE__, :succeeded, [oneof(@pool)]}},
      {8, {:call, __MODULE__, :reserve_grant, [hd(@grants), @t0]}},
      {2, {:call, __MODULE__, :reserve_grant, [oneof(@grants), @t0]}},
      {1, {:call, __MODULE__, :grant_succeeded, [oneof(@grants)]}}
    ])
  end

  def command(state) do
    frequency([
      {12, {:call, __MODULE__, :reserve, [oneof(@pool), state.clock]}},
      {2, {:call, __MODULE__, :burst, [oneof(@pool), oneof([5, 10, 25]), state.clock]}},
      {2, {:call, __MODULE__, :succeeded, [oneof(@pool)]}},
      {6, {:call, __MODULE__, :reserve_grant, [oneof(@grants), state.clock]}},
      {2, {:call, __MODULE__, :grant_burst, [oneof(@grants), oneof([3, 8, 12]), state.clock]}},
      {1, {:call, __MODULE__, :grant_succeeded, [oneof(@grants)]}},
      {3, {:call, __MODULE__, :advance, [oneof([1_000, 20_000, 59_999, 60_000, 61_000])]}},
      {1, {:call, __MODULE__, :prune, [state.clock]}},
      {1, {:call, __MODULE__, :flood, [state.next, oneof([300, 700, 1_100]), state.clock]}},
      {1, {:call, __MODULE__, :size, []}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _r, {:call, _, :reserve, [ip, now]}),
    do: %{state | entries: elem(reserved(state.entries, ip, now), 1)}

  def next_state(state, _r, {:call, _, :burst, [ip, n, now]}),
    do: %{state | entries: elem(burst_model(state.entries, ip, n, now), 1)}

  def next_state(state, _r, {:call, _, :succeeded, [ip]}),
    do: %{state | entries: Map.delete(state.entries, ip)}

  def next_state(state, _r, {:call, _, :reserve_grant, [grant, now]}),
    do: %{state | entries: elem(reserved(state.entries, key(grant), now, @max_grant_failures), 1)}

  def next_state(state, _r, {:call, _, :grant_burst, [grant, n, now]}),
    do: %{state | entries: elem(grant_burst_model(state.entries, grant, n, now), 1)}

  def next_state(state, _r, {:call, _, :grant_succeeded, [grant]}),
    do: %{state | entries: Map.delete(state.entries, key(grant))}

  def next_state(state, _r, {:call, _, :advance, [ms]}), do: %{state | clock: state.clock + ms}

  def next_state(state, _r, {:call, _, :prune, [now]}),
    do: %{state | entries: elem(pruned(state.entries, now), 1)}

  def next_state(state, _r, {:call, _, :flood, [from, n, now]}) do
    entries =
      Enum.reduce(flood_ips(from, n), state.entries, fn ip, entries ->
        elem(reserved(entries, ip, now), 1)
      end)

    %{state | entries: entries, next: from + n}
  end

  def next_state(state, _r, {:call, _, :restart, []}), do: %{state | entries: %{}}
  def next_state(state, _r, _call), do: state

  def postcondition(state, {:call, _, :reserve, [ip, now]}, result),
    do: result == elem(reserved(state.entries, ip, now), 0)

  def postcondition(state, {:call, _, :burst, [ip, n, now]}, results),
    do: results == elem(burst_model(state.entries, ip, n, now), 0)

  def postcondition(state, {:call, _, :reserve_grant, [grant, now]}, result),
    do: result == elem(reserved(state.entries, key(grant), now, @max_grant_failures), 0)

  def postcondition(state, {:call, _, :grant_burst, [grant, n, now]}, results),
    do: results == elem(grant_burst_model(state.entries, grant, n, now), 0)

  def postcondition(_state, {:call, _, cmd, _}, result)
      when cmd in [:succeeded, :grant_succeeded],
      do: result == :ok

  def postcondition(state, {:call, _, :prune, [now]}, result),
    do: result == elem(pruned(state.entries, now), 0)

  # Every attempt of a flood from a new address is admitted, the table stays
  # bounded throughout, and it keeps every grant's window the model keeps.
  def postcondition(state, {:call, _, :flood, [_from, n, _now]} = call, {admitted, peak, grants}) do
    entries = next_state(state, nil, call).entries

    admitted == n and peak <= @max_entries and map_size(entries) <= @max_entries and
      size() == map_size(entries) and
      grants == entries |> Map.keys() |> Enum.filter(&match?({:grant, _}, &1)) |> Enum.sort()
  end

  def postcondition(state, {:call, _, :size, []}, result),
    do: result == map_size(state.entries) and result <= @max_entries

  def postcondition(_state, {:call, _, cmd, _}, result) when cmd in [:advance, :restart],
    do: result == :ok

  # What one attempt from `ip` (or on a grant's key) at `now` answers, and the
  # entries after it.
  defp reserved(entries, ip, now, limit \\ @max_failures) do
    entries = if Map.has_key?(entries, ip), do: entries, else: bounded(entries, now)

    {started, count} =
      case entries[ip] do
        {started, count} when started > now - @window -> {started, count + 1}
        _ -> {now, 1}
      end

    result =
      if count > limit,
        do: {:limited, max(div(@window - (now - started) + 999, 1000), 1)},
        else: :ok

    {result, Map.put(entries, ip, {started, count})}
  end

  defp burst_model(entries, ip, n, now) do
    Enum.map_reduce(1..n, entries, fn _, entries -> reserved(entries, ip, now) end)
  end

  defp grant_burst_model(entries, grant, n, now) do
    Enum.map_reduce(1..n, entries, fn _, entries ->
      reserved(entries, key(grant), now, @max_grant_failures)
    end)
  end

  # A grant is counted under its hash, never the secret itself.
  defp key(grant), do: {:grant, :crypto.hash(:sha256, grant)}

  defp pruned(entries, now) do
    {gone, kept} = Enum.split_with(entries, fn {_, {started, _}} -> started <= now - @window end)
    {length(gone), Map.new(kept)}
  end

  # A full table forgets run-out windows, then the oldest, down to seven eighths,
  # every address before any grant: a flood of new addresses never resets a
  # grant's budget (#2092).
  defp bounded(entries, now) when map_size(entries) >= @max_entries do
    {_, entries} = pruned(entries, now)

    if map_size(entries) >= @max_entries do
      gone =
        entries
        |> Enum.sort_by(fn {ip, {started, _}} -> {match?({:grant, _}, ip), started, ip} end)
        |> Enum.take(map_size(entries) - (@max_entries - div(@max_entries, 8)))
        |> Enum.map(&elem(&1, 0))

      Map.drop(entries, gone)
    else
      entries
    end
  end

  defp bounded(entries, _now), do: entries

  defp flood_ips(from, n),
    do: for(i <- from..(from + n - 1), do: {172, 16, div(i, 256), rem(i, 256)})

  # --- commands ---------------------------------------------------------------

  def reserve(ip, now), do: ExchangeLimit.reserve(ip, now)
  def succeeded(ip), do: ExchangeLimit.succeeded(ip)
  def reserve_grant(grant, now), do: ExchangeLimit.reserve_grant(grant, now)
  def grant_succeeded(grant), do: ExchangeLimit.grant_succeeded(grant)

  def grant_burst(grant, n, now),
    do: Enum.map(1..n, fn _ -> ExchangeLimit.reserve_grant(grant, now) end)

  # What each of `n` attempts in a row from `ip` answered.
  def burst(ip, n, now), do: Enum.map(1..n, fn _ -> ExchangeLimit.reserve(ip, now) end)
  def prune(now), do: ExchangeLimit.prune(now)

  def advance(_ms), do: :ok

  # How many of the flood's attempts were admitted, the most the table held, and
  # the grant windows it holds afterwards.
  def flood(from, n, now) do
    {admitted, peak} =
      Enum.reduce(flood_ips(from, n), {0, 0}, fn ip, {admitted, peak} ->
        admitted = if ExchangeLimit.reserve(ip, now) == :ok, do: admitted + 1, else: admitted
        {admitted, max(peak, size())}
      end)

    grants =
      :ets.select(ExchangeLimit.table(), [{{{:grant, :_}, :_, :_}, [], [{:element, 1, :"$_"}]}])

    {admitted, peak, Enum.sort(grants)}
  end

  def size, do: :ets.info(ExchangeLimit.table(), :size)

  # A new VM: the table, which only `HalC2.Auth`'s heir keeps, starts empty.
  def restart do
    fresh_table()
    :ok
  end
end
