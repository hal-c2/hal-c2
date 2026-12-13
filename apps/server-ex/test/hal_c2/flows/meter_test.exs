defmodule HalC2.Flows.MeterTest do
  use ExUnit.Case, async: true

  alias HalC2.Flows.Meter

  @limits %{
    "billed" => ["ce:GetCostAndUsage"],
    "unit" => "Cost Explorer requests",
    "requests" => 3,
    "windowMinutes" => 60,
    "minIntervalMinutes" => 30
  }
  @minute 60_000
  @nine DateTime.to_unix(~U[2026-12-01 09:00:00Z], :millisecond)

  defp take(meter, run, minutes, asked? \\ false),
    do: Meter.take(meter, @limits, run, @nine + minutes * @minute, asked?)

  test "only what the limits name bills" do
    assert Meter.billed?(@limits, "ce:GetCostAndUsage")
    refute Meter.billed?(@limits, "sts:GetCallerIdentity")
    refute Meter.billed?(nil, "ce:GetCostAndUsage")
  end

  test "a run nobody asked for waits out the interval; the rest of a run's batch does not" do
    {:ok, meter} = take(nil, "a", 0)
    {:ok, meter} = take(meter, "a", 1)
    assert {:error, why} = take(meter, "b", 10)
    assert why =~ "not before 09:30 UTC"
    assert {:ok, _} = take(meter, "b", 30)
  end

  test "an asked run skips the interval but moves it on" do
    {:ok, meter} = take(nil, "a", 0)
    {:ok, meter} = take(meter, "b", 5, true)
    assert {:error, why} = take(meter, "c", 30)
    assert why =~ "not before 09:35 UTC"
  end

  test "the budget holds every run, asked or not, until the window passes" do
    meter =
      Enum.reduce(0..2, nil, fn i, meter ->
        {:ok, meter} = take(meter, "a", i, true)
        meter
      end)

    assert {:error, why} = take(meter, "a", 3, true)
    assert why =~ "made its 3 Cost Explorer requests of the last hour"
    assert why =~ "the next may go at 10:00 UTC"
    assert {:ok, %{"at" => at}} = take(meter, "b", 60, true)
    assert length(at) == 3
  end

  test "the consent's sentence names the floor" do
    assert Meter.sentence(@limits) ==
             "At most 3 Cost Explorer requests an hour, and on its own at most once every 30 minutes."

    assert Meter.sentence(nil) == nil
    assert Meter.sentence(%{"billed" => []}) == nil
  end
end
