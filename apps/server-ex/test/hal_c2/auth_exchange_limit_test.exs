defmodule HalC2.AuthExchangeLimitTest do
  @moduledoc """
  `HalC2.Auth.ExchangeLimit` under concurrent attempts from one address (#1037):
  counting is atomic, so a burst is limited as it arrives and a success racing a
  failure never crashes the request.
  """
  use ExUnit.Case, async: false

  alias HalC2.Auth.ExchangeLimit

  setup do
    table = ExchangeLimit.table()
    if :ets.whereis(table) != :undefined, do: :ets.delete(table)
    :ets.new(table, [:named_table, :public, write_concurrency: true])
    on_exit(fn -> if :ets.whereis(table) != :undefined, do: :ets.delete(table) end)
    :ok
  end

  # The old count was read, then updated: a success deleting the row in between
  # made `:ets.update_counter/3` raise, and two first failures both wrote 1.
  test "concurrent attempts and successes from one address never crash or lose a count" do
    ip = {10, 0, 0, 7}

    results =
      1..400
      |> Enum.map(fn i ->
        Task.async(fn ->
          if rem(i, 3) == 0, do: ExchangeLimit.succeeded(ip), else: ExchangeLimit.reserve(ip)
        end)
      end)
      |> Enum.map(&Task.await/1)

    assert Enum.all?(results, &(&1 == :ok or match?({:limited, _}, &1)))
  end

  test "a concurrent burst is limited as it arrives, before any attempt is verified" do
    ip = {10, 0, 0, 8}
    now = HalC2.Auth.now()

    admitted =
      1..60
      |> Enum.map(fn _ -> Task.async(fn -> ExchangeLimit.reserve(ip, now) end) end)
      |> Enum.map(&Task.await/1)
      |> Enum.count(&(&1 == :ok))

    assert admitted == 20
  end

  # The table is bounded oldest first, and a grant's window used to sort with the
  # addresses: a sender with many addresses could push a spent grant's entry out
  # and get its budget back (#2092).
  test "a flood from many addresses does not reset a grant's spent budget" do
    now = HalC2.Auth.now()
    grant = "pairing-secret"

    for _ <- 1..10, do: assert(ExchangeLimit.reserve_grant(grant, now) == :ok)
    assert {:limited, _} = ExchangeLimit.reserve_grant(grant, now)

    for i <- 0..1_099, do: ExchangeLimit.reserve({172, 16, div(i, 256), rem(i, 256)}, now + 1)

    assert :ets.info(ExchangeLimit.table(), :size) <= 1_024
    assert {:limited, _} = ExchangeLimit.reserve_grant(grant, now + 2)
  end
end
