defmodule HalC2.AcpPromptUsagePropTest do
  @moduledoc """
  `HalC2.Acp.PromptUsage.turn/3`: whatever an agent reports, the turn's counts add up (no
  part is more than its whole), what it counted as a whole is kept as it said, and only an
  agent known to count each prompt is believed.
  """
  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Acp.PromptUsage

  @fields ~w(inputTokens outputTokens cachedReadTokens cachedWriteTokens thoughtTokens)

  property "the counts of a turn add up", numtests: HalC2.Prop.numtests(300) do
    forall {agent, counts, status} <-
             {oneof(["glm-acp-agent", "glm-acp-agent", "acme", nil]), vector(5, count()),
              oneof(~w(completed interrupted failed))} do
      usage =
        for {field, count} <- Enum.zip(@fields, counts),
            count != :absent,
            into: %{},
            do: {field, count}

      turn = PromptUsage.turn(agent, usage, status)
      [input, output | _] = counts

      if agent == "glm-acp-agent" and whole?(input) and whole?(output) do
        parts = Map.take(turn, ~w(cachedInputTokens cacheCreationTokens reasoningTokens))

        turn["inputTokens"] == input and turn["outputTokens"] == output and
          Enum.all?(Map.values(parts), &whole?/1) and
          Map.get(turn, "cachedInputTokens", 0) + Map.get(turn, "cacheCreationTokens", 0) <= input and
          Map.get(turn, "reasoningTokens", 0) <= output and
          turn["usageStatus"] == if(status == "completed", do: "complete", else: "partial")
      else
        turn == %{"usageScope" => "main_agent", "usageStatus" => "unavailable"}
      end
    end
  end

  defp count,
    do:
      frequency([
        {8, integer(0, 5_000)},
        {1, integer(-5, -1)},
        {1, oneof([:absent, nil, "3", 1.5])}
      ])

  defp whole?(count), do: is_integer(count) and count >= 0
end
