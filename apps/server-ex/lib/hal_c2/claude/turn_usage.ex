defmodule HalC2.Claude.TurnUsage do
  @moduledoc """
  The tokens a turn of the thread used, as its provider turn records them
  (`turnTokenUsage`; `TurnTokenUsage` in `packages/contracts/src/providerRuntime.ts`).

  Claude reports usage in each `result`, for the part of the turn that result ends. A
  steer ends the part it cuts with a result of its own (Upstream #19314), and so does a
  turn of Claude's own that joins the user's, so a turn's usage is the sum of its
  results'. The counts are the main conversation's: `input_tokens`, which leaves out the
  prompt cache's reads and writes, `cache_read_input_tokens`,
  `cache_creation_input_tokens`, `output_tokens`, and the thinking in that output
  (`output_tokens_details.thinking_tokens`).
  """

  # `whole`: every part so far was measured; `open`: a part without its result follows.
  @type t :: %{
          counts: %{optional(String.t()) => non_neg_integer()},
          whole: boolean(),
          open: boolean()
        }

  @doc "A turn's usage before any result; not `whole` when results may have gone uncounted."
  @spec new(boolean()) :: t()
  def new(whole \\ true), do: %{counts: %{}, whole: whole, open: true}

  @doc "Adds what `result` reports, the turn's `:last` or one that `:more` of it follows."
  @spec add(t(), map(), :more | :last) :: t()
  def add(spent, result, place) do
    counts = counts(result["usage"])
    measured = is_map_key(counts, "inputTokens") and is_map_key(counts, "outputTokens")

    %{
      counts: Map.merge(spent.counts, counts, fn _, a, b -> a + b end),
      whole: spent.whole and measured,
      open: place == :more
    }
  end

  @doc """
  The usage to record on the provider turn. It is complete only for a turn that
  `completed` with every part measured, and unavailable when nothing was.
  """
  @spec report(t(), boolean(), boolean()) :: map()
  def report(%{counts: counts} = spent, completed, subagents) do
    status =
      cond do
        counts == %{} -> "unavailable"
        completed and spent.whole and not spent.open -> "complete"
        Enum.all?(counts, fn {_, count} -> count == 0 end) -> "unavailable"
        true -> "partial"
      end

    if(status == "unavailable", do: %{}, else: counts)
    |> Map.merge(%{
      "usageScope" => "main_agent",
      "usageStatus" => status,
      "hasSubagents" => subagents
    })
  end

  defp counts(%{} = usage) do
    read = count(usage["cache_read_input_tokens"])
    written = count(usage["cache_creation_input_tokens"])
    output = count(usage["output_tokens"])

    thinking =
      with %{"thinking_tokens" => thinking} <- usage["output_tokens_details"],
           do: count(thinking),
           else: (_ -> nil)

    %{
      "inputTokens" => input(count(usage["input_tokens"]), usage, read, written),
      "cachedInputTokens" => read,
      "cacheCreationTokens" => written,
      "outputTokens" => output,
      "reasoningTokens" => output && thinking && min(output, thinking)
    }
    |> Map.reject(fn {_, count} -> count == nil end)
  end

  defp counts(_usage), do: %{}

  # A cache count left out is none; one that is no count leaves the input unknown.
  defp input(nil, _usage, _read, _written), do: nil

  defp input(uncached, usage, read, written) do
    if (read || usage["cache_read_input_tokens"] == nil) &&
         (written || usage["cache_creation_input_tokens"] == nil),
       do: uncached + (read || 0) + (written || 0)
  end

  defp count(count) when is_integer(count) and count >= 0, do: count
  defp count(_count), do: nil
end
