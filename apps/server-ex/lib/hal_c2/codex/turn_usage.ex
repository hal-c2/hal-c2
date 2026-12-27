defmodule HalC2.Codex.TurnUsage do
  @moduledoc """
  The tokens each Codex turn used, as its provider turn records them (`turnTokenUsage`;
  `TurnTokenUsage` in `packages/contracts/src/providerRuntime.ts`).

  Codex reports a running total of the whole conversation (`total` in
  `thread/tokenUsage/updated`), so a turn's usage is what the total rose by in the
  reports that name it. A total from before the turn is needed for that: Codex repeats
  it, under an earlier turn, when it opens a conversation again, and one just started has
  used nothing. Where the total before a turn is not known, or fell (a conversation that
  was rewound), its first report only says where to count from and the turn is partial.
  Upstream (`CodexTurnTokenUsage.ts`) adds the report's `last` there, but Codex repeats
  the last response of the turn before with each update of its rate limits.
  """

  @type counts :: %{optional(String.t()) => non_neg_integer()}

  # `total`: the conversation's last one, nil when not known. `running`: the turn under
  # way. `turns`: it and the one before, newest first, whose reports can come late;
  # `whole`: nothing the turn used so far went unmeasured.
  @type t :: %{
          thread: String.t() | nil,
          total: counts() | nil,
          running: String.t() | nil,
          turns: [{String.t(), %{run: String.t(), counts: counts() | nil, whole: boolean()}}]
        }

  @fields %{
    "inputTokens" => "inputTokens",
    "cachedInputTokens" => "cachedInputTokens",
    "cacheCreationTokens" => "cacheWriteInputTokens",
    "outputTokens" => "outputTokens",
    "reasoningTokens" => "reasoningOutputTokens"
  }

  @doc "Before anything is known of a conversation, and again once it was rewound."
  @spec new() :: t()
  def new, do: %{thread: nil, total: nil, running: nil, turns: []}

  @doc "Conversation `thread`, just started: it has used nothing."
  @spec started(String.t()) :: t()
  def started(thread),
    do: %{new() | thread: thread, total: Map.new(@fields, fn {key, _} -> {key, 0} end)}

  @doc """
  Codex runs `turn` in `thread` for run `run`; not `whole` when what it used so far may
  have gone uncounted.
  """
  @spec begin(t(), String.t(), String.t(), String.t(), boolean()) :: t()
  def begin(spent, thread, turn, run, whole \\ true) do
    spent = in_thread(spent, thread)
    turns = [{turn, %{run: run, counts: nil, whole: whole}} | Enum.take(spent.turns, 1)]
    %{spent | running: turn, turns: turns}
  end

  @doc "The running turn ended; reports of it can still come."
  @spec ended(t()) :: t()
  def ended(spent), do: %{spent | running: nil}

  @doc "Counts a report (`tokenUsage`) that names `turn`, nil for one that names none."
  @spec add(t(), String.t(), String.t() | nil, map()) :: t()
  def add(spent, thread, turn, usage) do
    spent = in_thread(spent, thread)
    turn = turn || spent.running
    total = counts(usage["total"])

    cond do
      total == nil ->
        unmeasured(spent, turn)

      spent.total != nil and not fell?(spent.total, total) ->
        %{used(spent, turn, rise(spent.total, total)) | total: total}

      # Older than what the running turn was counted from: not where the total stands.
      turn != spent.running and measured?(spent, spent.running) ->
        spent

      true ->
        %{unmeasured(spent, turn) | total: total}
    end
  end

  @doc "The run `turn` was of, nil for a turn no longer (or never) counted."
  @spec run(t(), String.t()) :: String.t() | nil
  def run(spent, turn) do
    with {_, %{run: run}} <- List.keyfind(spent.turns, turn, 0), do: run
  end

  @doc """
  The usage to record on the provider turn: complete only for a turn that `completed`
  with all of it measured, and unavailable when nothing was.
  """
  @spec report(t(), String.t(), boolean(), boolean()) :: map()
  def report(spent, turn, completed, subagents) do
    {counts, status} =
      case List.keyfind(spent.turns, turn, 0) do
        {_, %{counts: counts, whole: whole}} when counts != nil ->
          if Enum.any?(counts, fn {_, count} -> count > 0 end),
            do: {within(counts), if(completed and whole, do: "complete", else: "partial")},
            else: {%{}, "unavailable"}

        _ ->
          {%{}, "unavailable"}
      end

    Map.merge(counts, %{
      "usageScope" => "main_agent",
      "usageStatus" => status,
      "hasSubagents" => subagents
    })
  end

  # Nothing counted in one conversation says anything of another.
  defp in_thread(%{thread: thread} = spent, thread), do: spent
  defp in_thread(_spent, thread), do: %{new() | thread: thread}

  defp measured?(spent, turn),
    do: match?({_, %{counts: %{}}}, List.keyfind(spent.turns, turn, 0))

  defp used(spent, turn, rise) do
    update(spent, turn, fn
      %{counts: nil} = used -> %{used | counts: rise}
      # A count Codex does not always give is not the whole turn's.
      used -> %{used | counts: Map.intersect(used.counts, rise, fn _, a, b -> a + b end)}
    end)
  end

  defp unmeasured(spent, turn), do: update(spent, turn, &%{&1 | whole: false})

  defp update(spent, turn, fun) do
    turns = for {id, used} <- spent.turns, do: {id, if(id == turn, do: fun.(used), else: used)}
    %{spent | turns: turns}
  end

  defp fell?(before, total),
    do: Enum.any?(total, fn {key, count} -> count < Map.get(before, key, 0) end)

  defp rise(before, total), do: Map.intersect(before, total, fn _, from, to -> to - from end)

  # Codex counts the cache's reads and writes in the input, and thinking in the output.
  defp within(counts) do
    Map.new(counts, fn
      {key, count} when key in ["cachedInputTokens", "cacheCreationTokens"] ->
        {key, min(count, counts["inputTokens"])}

      {"reasoningTokens", count} ->
        {"reasoningTokens", min(count, counts["outputTokens"])}

      other ->
        other
    end)
  end

  # Nil without both the input and the output, which every total has.
  defp counts(%{} = usage) do
    counts =
      for {key, field} <- @fields,
          count = usage[field],
          is_integer(count) and count >= 0,
          into: %{},
          do: {key, count}

    if is_map_key(counts, "inputTokens") and is_map_key(counts, "outputTokens"), do: counts
  end

  defp counts(_usage), do: nil
end
