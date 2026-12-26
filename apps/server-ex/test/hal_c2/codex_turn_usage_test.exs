defmodule HalC2.Codex.TurnUsageTest do
  use ExUnit.Case, async: true

  alias HalC2.Codex.{ThreadRuntime, TurnUsage}

  # As Codex's `thread/tokenUsage/updated` reports them: `last` repeats the total, which
  # nothing may count.
  defp usage(input, output, more \\ %{}) do
    total = Map.merge(%{"inputTokens" => input, "outputTokens" => output}, more)
    %{"total" => total, "last" => total}
  end

  defp fresh, do: "thread" |> TurnUsage.started() |> TurnUsage.begin("thread", "t1", "run-1")
  defp next(spent), do: spent |> TurnUsage.ended() |> TurnUsage.begin("thread", "t2", "run-2")
  defp add(spent, turn, usage), do: TurnUsage.add(spent, "thread", turn, usage)

  defp report(spent, turn, completed \\ true),
    do: TurnUsage.report(spent, turn, completed, false)

  @unavailable %{
    "usageScope" => "main_agent",
    "usageStatus" => "unavailable",
    "hasSubagents" => false
  }

  test "a turn used what the total rose by, however often Codex reports it" do
    more = %{
      "cachedInputTokens" => 900,
      "cacheWriteInputTokens" => 60,
      "reasoningOutputTokens" => 30
    }

    spent =
      fresh()
      |> add("t1", usage(400, 10))
      |> add("t1", usage(1000, 100, more))
      |> add("t1", usage(1000, 100, more))

    assert %{"usageStatus" => "partial"} = report(spent, "t1", false)

    # The first report gave no cache or thinking, so the turn's are not known.
    assert report(spent, "t1") == %{
             "usageScope" => "main_agent",
             "usageStatus" => "complete",
             "hasSubagents" => false,
             "inputTokens" => 1000,
             "outputTokens" => 100
           }

    assert %{"cachedInputTokens" => 900, "cacheCreationTokens" => 60, "reasoningTokens" => 30} =
             fresh() |> add("t1", usage(1000, 100, more)) |> report("t1")
  end

  test "the next turn counts from where the last one left the total" do
    spent = fresh() |> add("t1", usage(45_000, 5_000)) |> next()
    assert report(spent, "t2") == @unavailable

    spent = add(spent, "t2", usage(47_500, 5_500))

    assert %{"usageStatus" => "complete", "inputTokens" => 2_500, "outputTokens" => 500} =
             report(spent, "t2")
  end

  test "a late report is the turn's it names, not the running one's" do
    spent = fresh() |> add("t1", usage(1000, 100)) |> next() |> add("t1", usage(1400, 120))
    assert report(spent, "t2") == @unavailable
    assert %{"inputTokens" => 1400, "outputTokens" => 120} = report(spent, "t1")
    assert TurnUsage.run(spent, "t1") == "run-1"

    assert %{"usageStatus" => "complete", "inputTokens" => 100, "outputTokens" => 5} =
             spent |> add("t2", usage(1500, 125)) |> report("t2")
  end

  test "an older report that comes after the running turn's changes nothing" do
    spent = fresh() |> add("t1", usage(1000, 100)) |> next() |> add("t2", usage(1500, 125))
    assert add(spent, "t1", usage(1000, 100)) == spent
  end

  test "a turn whose thread's earlier total is not known is partial" do
    spent = TurnUsage.new() |> TurnUsage.begin("thread", "t2", "run-2")
    first = add(spent, "t2", usage(50_000, 500))
    assert report(first, "t2") == @unavailable

    assert %{"usageStatus" => "partial", "inputTokens" => 700, "outputTokens" => 50} =
             first |> add("t2", usage(50_700, 550)) |> report("t2")

    # Opening the conversation again, Codex repeats the total under the turn before.
    assert %{"usageStatus" => "complete", "inputTokens" => 700} =
             spent
             |> add("t1", usage(50_000, 500))
             |> add("t2", usage(50_700, 550))
             |> report("t2")
  end

  test "a total that fell is counted from anew, never as less than nothing" do
    spent = fresh() |> add("t1", usage(9000, 900)) |> next()
    fell = add(spent, "t2", usage(3000, 300))
    assert report(fell, "t2") == @unavailable

    assert %{"usageStatus" => "partial", "inputTokens" => 200, "outputTokens" => 20} =
             fell |> add("t2", usage(3200, 320)) |> report("t2")

    # Falling mid-turn keeps what the turn used before it.
    assert %{"usageStatus" => "partial", "inputTokens" => 600, "outputTokens" => 60} =
             spent
             |> add("t2", usage(9500, 950))
             |> add("t2", usage(3000, 300))
             |> add("t2", usage(3100, 310))
             |> report("t2")
  end

  test "another conversation's total says nothing of this one's" do
    spent = fresh() |> add("t1", usage(9000, 900)) |> TurnUsage.begin("other", "o1", "run-2")

    assert TurnUsage.run(spent, "t1") == nil
    assert report(spent, "t1") == @unavailable

    assert %{"usageStatus" => "partial", "inputTokens" => 5} =
             spent
             |> TurnUsage.add("other", "o1", usage(9500, 950))
             |> TurnUsage.add("other", "o1", usage(9505, 951))
             |> report("o1")
  end

  test "a report without a total leaves the turn partial, or unavailable alone" do
    for unmeasured <- [
          %{},
          %{"total" => nil, "last" => %{"totalTokens" => 7}},
          %{"total" => %{"inputTokens" => 7}},
          usage(-1, 3),
          usage("7", 3)
        ] do
      assert fresh() |> add("t1", unmeasured) |> report("t1") == @unavailable

      assert %{"usageStatus" => "partial", "inputTokens" => 40} =
               fresh() |> add("t1", usage(40, 100)) |> add("t1", unmeasured) |> report("t1")
    end
  end

  test "the cache is part of the input and thinking of the output, never more than them" do
    more = %{"cachedInputTokens" => 70, "reasoningOutputTokens" => 9}

    assert %{"cachedInputTokens" => 50, "reasoningTokens" => 5} =
             fresh() |> add("t1", usage(50, 5, more)) |> report("t1")
  end

  # An MC from before turns were counted (v3) left one running: some of it went uncounted.
  test "a turn an older MC began is never complete, and the next one is" do
    {:ok, state} = ThreadRuntime.init("t")

    running = %{
      Map.delete(state, :turn_usage)
      | v: 3,
        native_thread_id: "thread",
        turn: %{native_turn_id: "t1", ids: %{run: "run-1"}}
    }

    {:ok, %{turn_usage: spent}} = ThreadRuntime.code_change(nil, running, nil)
    spent = spent |> add("t1", usage(5000, 500)) |> add("t1", usage(5600, 560))

    assert %{"usageStatus" => "partial", "inputTokens" => 600} = report(spent, "t1")

    assert %{"usageStatus" => "complete", "inputTokens" => 30} =
             spent |> next() |> add("t2", usage(5630, 563)) |> report("t2")

    {:ok, idle} = ThreadRuntime.code_change(nil, Map.delete(%{state | v: 3}, :turn_usage), nil)
    assert idle.turn_usage == TurnUsage.new()
  end
end
