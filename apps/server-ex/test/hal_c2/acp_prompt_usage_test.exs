defmodule HalC2.Acp.PromptUsageTest do
  use ExUnit.Case, async: true

  alias HalC2.Acp.PromptUsage

  @glm "glm-acp-agent"
  @unavailable %{"usageScope" => "main_agent", "usageStatus" => "unavailable"}

  test "what the agent counted for its prompt is the turn's" do
    usage = %{
      "inputTokens" => 2453,
      "outputTokens" => 40,
      "cachedReadTokens" => 512,
      "cachedWriteTokens" => 32,
      "thoughtTokens" => 3
    }

    assert PromptUsage.turn(@glm, usage, "completed") == %{
             "usageScope" => "main_agent",
             "usageStatus" => "complete",
             "inputTokens" => 2453,
             "cachedInputTokens" => 512,
             "cacheCreationTokens" => 32,
             "outputTokens" => 40,
             "reasoningTokens" => 3
           }

    for status <- ~w(interrupted failed),
        do: assert(%{"usageStatus" => "partial"} = PromptUsage.turn(@glm, usage, status))
  end

  test "a part never counts more than its whole, and one left out stays out" do
    usage = %{"inputTokens" => 100, "outputTokens" => 10}

    over =
      Map.merge(usage, %{
        "cachedReadTokens" => 80,
        "cachedWriteTokens" => 80,
        "thoughtTokens" => 30
      })

    assert %{"cachedInputTokens" => 80, "cacheCreationTokens" => 20, "reasoningTokens" => 10} =
             PromptUsage.turn(@glm, over, "completed")

    assert PromptUsage.turn(@glm, Map.put(usage, "thoughtTokens", nil), "completed") ==
             Map.merge(usage, %{"usageScope" => "main_agent", "usageStatus" => "complete"})
  end

  test "an agent not known to count its prompts, or a reply without counts, has none" do
    usage = %{"inputTokens" => 100, "outputTokens" => 10}
    assert PromptUsage.turn("acme", usage, "completed") == @unavailable
    assert PromptUsage.turn(nil, usage, "completed") == @unavailable

    for reported <- [nil, %{}, "many", %{usage | "inputTokens" => -1}, %{"inputTokens" => 1}],
        do: assert(PromptUsage.turn(@glm, reported, "completed") == @unavailable)
  end
end
