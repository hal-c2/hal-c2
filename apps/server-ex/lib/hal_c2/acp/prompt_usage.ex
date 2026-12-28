defmodule HalC2.Acp.PromptUsage do
  @moduledoc """
  The tokens a registry agent's turn used (`turnTokenUsage` of its provider turn), from the
  `usage` of its prompt's reply.

  The protocol does not say whether that counts the prompt or the whole session, so an
  agent is believed only once it was seen to count the prompt; any other agent's turn
  records that its usage is unavailable rather than a guess.
  """

  # Seen to count each prompt on its own (upstream #19958).
  @per_prompt ["glm-acp-agent"]

  @doc """
  The `TurnTokenUsage` (less `hasSubagents`) of a turn of the registry agent `agent_id`
  that ended as `status`. A turn that did not complete counts in part. The cache counts are
  part of the input and the reasoning of the output, so neither is ever more than those.
  """
  @spec turn(String.t() | nil, term, String.t()) :: map
  def turn(agent_id, %{"inputTokens" => input, "outputTokens" => output} = usage, status)
      when agent_id in @per_prompt and is_integer(input) and input >= 0 and is_integer(output) and
             output >= 0 do
    read = part(usage["cachedReadTokens"], input)

    %{
      "usageScope" => "main_agent",
      "usageStatus" => if(status == "completed", do: "complete", else: "partial"),
      "inputTokens" => input,
      "cachedInputTokens" => read,
      "cacheCreationTokens" => part(usage["cachedWriteTokens"], input - (read || 0)),
      "outputTokens" => output,
      "reasoningTokens" => part(usage["thoughtTokens"], output)
    }
    |> Map.reject(fn {_field, count} -> count == nil end)
  end

  def turn(_agent_id, _usage, _status),
    do: %{"usageScope" => "main_agent", "usageStatus" => "unavailable"}

  defp part(count, whole) when is_integer(count) and count >= 0, do: min(count, whole)
  defp part(_count, _whole), do: nil
end
