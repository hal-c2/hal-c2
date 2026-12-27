defmodule HalC2.Claude.TurnUsageTest do
  use ExUnit.Case, async: true

  alias HalC2.Claude.TurnUsage

  # As Claude Code 2.1's `result` reports them.
  defp result(uncached, output, more \\ %{}),
    do: %{"usage" => Map.merge(%{"input_tokens" => uncached, "output_tokens" => output}, more)}

  @cache %{
    "cache_read_input_tokens" => 900,
    "cache_creation_input_tokens" => 60,
    "output_tokens_details" => %{"thinking_tokens" => 30}
  }

  test "a turn of one part reports what its result does, the cache counted as input" do
    usage = TurnUsage.new() |> TurnUsage.add(result(40, 100, @cache), :last)

    assert TurnUsage.report(usage, true, false) == %{
             "usageScope" => "main_agent",
             "usageStatus" => "complete",
             "hasSubagents" => false,
             "inputTokens" => 1000,
             "cachedInputTokens" => 900,
             "cacheCreationTokens" => 60,
             "outputTokens" => 100,
             "reasoningTokens" => 30
           }
  end

  test "the parts a steer ended are added, and are partial until the turn's last result" do
    usage = TurnUsage.new() |> TurnUsage.add(result(40, 100, @cache), :more)
    assert %{"usageStatus" => "partial"} = TurnUsage.report(usage, true, true)

    usage = TurnUsage.add(usage, result(10, 20), :last)

    assert %{
             "usageStatus" => "complete",
             "hasSubagents" => true,
             "inputTokens" => 1010,
             "cachedInputTokens" => 900,
             "outputTokens" => 120,
             "reasoningTokens" => 30
           } = TurnUsage.report(usage, true, true)
  end

  test "a turn that did not complete never reports its usage as complete" do
    usage = TurnUsage.new() |> TurnUsage.add(result(40, 100), :last)
    assert %{"usageStatus" => "partial"} = TurnUsage.report(usage, false, false)
  end

  test "a part without its counts leaves the rest partial" do
    for unmeasured <- [
          %{},
          %{"usage" => nil},
          result(nil, 3),
          result(-1, 3),
          result("7", 3),
          result(7, 3, %{"cache_read_input_tokens" => "many"})
        ] do
      usage =
        TurnUsage.new()
        |> TurnUsage.add(result(40, 100), :more)
        |> TurnUsage.add(unmeasured, :last)

      assert %{"usageStatus" => "partial", "inputTokens" => 40} =
               TurnUsage.report(usage, true, false)
    end
  end

  test "a turn an older MC began counting nothing for is never complete" do
    usage = TurnUsage.new(false) |> TurnUsage.add(result(40, 100), :last)
    assert %{"usageStatus" => "partial"} = TurnUsage.report(usage, true, false)
  end

  test "nothing measured is unavailable, with no counts" do
    unavailable = %{
      "usageScope" => "main_agent",
      "usageStatus" => "unavailable",
      "hasSubagents" => false
    }

    assert TurnUsage.report(TurnUsage.new(), false, false) == unavailable

    # The zeros Claude reports for a turn stopped before it answered.
    zeros = TurnUsage.add(TurnUsage.new(), result(0, 0), :last)
    assert TurnUsage.report(zeros, false, false) == unavailable
  end

  test "thinking is part of the output, never more than it" do
    result = result(1, 5, %{"output_tokens_details" => %{"thinking_tokens" => 9}})
    usage = TurnUsage.add(TurnUsage.new(), result, :last)
    assert %{"reasoningTokens" => 5} = TurnUsage.report(usage, true, false)
  end
end
