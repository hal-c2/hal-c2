defmodule HalC2.ProviderUsageLimits.SpentTest do
  use ExUnit.Case, async: false

  alias HalC2.ProviderUsageLimits.Spent

  @now ~U[2026-01-01 00:00:00Z]
  @codex %{"instanceId" => "codex", "model" => "gpt-5.4"}

  setup do
    # Stands in for the usage service: the readings are the test's. ExUnit waits for what a
    # test supervises to end, but not for the test's own process, so the table is not its.
    new = fn -> :ets.new(HalC2.ProviderUsageLimits, [:named_table, :public]) end
    start_supervised!({Agent, new})
    :ok
  end

  defp reading(instance, windows) do
    windows =
      for {id, percent, hours} <- windows,
          do: %{"id" => id, "usedPercent" => percent, "resetsAt" => hours && at(hours)}

    :ets.insert(HalC2.ProviderUsageLimits, {instance, %{"windows" => windows}})
  end

  defp stopped(instance, model, hours) do
    window = %{"id" => "stopped", "usedPercent" => 100, "resetsAt" => at(hours)}
    :ets.insert(HalC2.ProviderUsageLimits, {{:stopped, instance, model}, window})
  end

  defp at(hours), do: @now |> DateTime.add(hours, :hour) |> DateTime.to_iso8601()

  test "usage is back once no window left stops the model" do
    assert Spent.until(@codex, @now) == nil
    assert Spent.until(nil, @now) == nil

    reading("codex", [{"primary", 100, 2}, {"secondary", 40, 90}])
    assert Spent.until(@codex, @now) == {:until, at(2)}

    # Both used up: the session's reset frees nothing.
    reading("codex", [{"primary", 100, 2}, {"secondary", 100, 90}])
    assert Spent.until(@codex, @now) == {:until, at(90)}
    assert Spent.next_reset(@now) == DateTime.add(@now, 2, :hour)
    assert Spent.until(@codex, DateTime.add(@now, 2, :hour)) == {:until, at(90)}
    assert Spent.until(@codex, DateTime.add(@now, 90, :hour)) == nil

    # One of them does not say.
    reading("codex", [{"primary", 100, 2}, {"secondary", 100, nil}])
    assert Spent.until(@codex, @now) == {:until, nil}
  end

  test "a turn stopped at its limit speaks for its own model, and with the readings" do
    claude = %{"instanceId" => "claudeAgent", "model" => "opus"}
    stopped("claudeAgent", "opus", 3)
    assert Spent.until(claude, @now) == {:until, at(3)}
    assert Spent.until(%{claude | "model" => "haiku"}, @now) == nil
    assert Spent.next_reset(@now) == DateTime.add(@now, 3, :hour)

    # A reading with room left does not undo it, and one used up for longer outlasts it.
    reading("claudeAgent", [{"five_hour", 20, 1}])
    assert Spent.until(claude, @now) == {:until, at(3)}
    reading("claudeAgent", [{"seven_day", 100, 50}])
    assert Spent.until(claude, @now) == {:until, at(50)}
    assert Spent.until(claude, DateTime.add(@now, 50, :hour)) == nil
  end

  test "a used-up Cursor pool stops its own models, and a unified plan every one" do
    until = fn model -> Spent.until(%{"instanceId" => "cursor", "model" => model}, @now) end

    reading("cursor", [{"autoPercentUsed", 100, 5}, {"apiPercentUsed", 40, 5}])
    assert until.("auto") == nil
    assert until.("gpt-5.4") == nil

    reading("cursor", [{"autoPercentUsed", 40, 5}, {"apiPercentUsed", 100, 5}])
    assert until.("auto") == nil
    assert until.("gpt-5.4") == {:until, at(5)}

    reading("cursor", [{"autoPercentUsed", 100, 5}])
    assert until.("auto") == {:until, at(5)}
    assert until.("gpt-5.4") == {:until, at(5)}
  end

  # Upstream #34243: a seat-based workspace that gives its members no credits.
  test "a credit cap of zero stops Codex only without plan windows" do
    reading("codex", [{"individual", 100, 600}, {"primary", 30, 2}, {"secondary", 14, 90}])
    assert Spent.until(@codex, @now) == nil
    reading("codex", [{"individual", 100, 600}])
    assert Spent.until(@codex, @now) == {:until, at(600)}
  end
end
