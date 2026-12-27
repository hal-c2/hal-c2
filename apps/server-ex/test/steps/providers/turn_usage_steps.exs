defmodule HalC2.Steps.Providers.TurnUsage do
  @moduledoc """
  Steps for the per-turn totals in `features/providers/usage.feature`
  (`HalC2.Codex.TurnUsage`, `HalC2.Claude.TurnUsage`). A Codex turn is held open and the
  step plays its reports; a Claude turn's result reports what its text says it is
  "spending" (`fake_claude.py`).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc.World

  @thread "Counted work"
  @spending "spending 100 in, 2000 read, 300 written, 40 out, 10 thinking"

  step ~r/^a Codex turn that read (?<input>\d+) tokens, (?<cached>\d+) of them cached, and wrote (?<output>\d+)$/,
       %{args: [input, cached, output]} = context do
    [input, cached, output] = Enum.map([input, cached, output], &String.to_integer/1)
    context |> codex_turn() |> codex_report(input, output, %{"cachedInputTokens" => cached})
  end

  step ~r/^a (?<provider>Codex|Claude) turn that used some tokens$/,
       %{args: [provider]} = context do
    case provider do
      "Codex" -> context |> codex_turn() |> codex_report(900, 40)
      "Claude" -> claude_turn(context, "wait for me, " <> @spending)
    end
  end

  step ~r/^a (?<provider>Codex|Claude) turn for which the provider reported no token counts$/,
       %{args: [provider]} = context do
    case provider do
      "Codex" -> codex_turn(context)
      "Claude" -> held_claude_turn(context, "")
    end
  end

  step "a Codex thread whose running total was 50000 tokens before a turn", context do
    context
    |> codex_turn()
    |> codex_report(45_000, 5_000)
    |> end_turn()
    |> next_codex_turn()
  end

  step "a Codex turn has ended", context do
    context |> codex_turn() |> codex_report(900, 40) |> end_turn()
  end

  step "a Claude turn in which the agent started a subagent", context do
    context = held_claude_turn(context, ", " <> @spending)

    World.await_state(context, @thread, &(StreamState.list(&1, "subagent") != []))
    context
  end

  step ~r/^the turn ends (?<ending>interrupted by user|with an error)$/,
       %{args: [ending]} = context do
    case {ending, context.counted_provider} do
      {"interrupted by user", _} ->
        {:ok, _} =
          HalC2.Orchestration.dispatch(%{
            "type" => "run.interrupt",
            "threadId" => World.thread_id(context, @thread)
          })

        World.await_runs(context, @thread, ["interrupted"])

      {"with an error", :codex} ->
        codex_end(context, %{"status" => "failed", "error" => %{"message" => "It failed"}})
        World.await_runs(context, @thread, ["failed"])

      # A steer ends the part the tokens were spent in, then Claude's process dies.
      {"with an error", :claude} ->
        run = World.await_running(context, @thread)

        World.send_turn(context, @thread, "and keep going", %{
          "dispatchMode" => %{"type" => "steer_active", "targetRunId" => run["id"]}
        })

        World.await_state(context, @thread, &(List.last(usages(&1))["inputTokens"] == 2400))

        [%{"pid" => pid} | _] =
          context
          |> World.provider_log("claude")
          |> Enum.reverse()
          |> Enum.filter(&Map.has_key?(&1, "argv"))

        {_, 0} = System.cmd("kill", ["-9", to_string(pid)])
        World.await_runs(context, @thread, ["failed"])
    end

    context
  end

  step "the turn ends with a running total of 53000 tokens", context do
    context |> codex_report(47_600, 5_400) |> end_turn()
  end

  step "Codex reports a late token count for it during the next turn", context do
    late = codex_ids(context)
    context = context |> next_codex_turn() |> codex_report(1_300, 60, %{}, late)
    Map.put(context, :usages, settled_usages(context))
  end

  step "the late count is not recorded against the next turn", context do
    assert [%{"inputTokens" => 1_300, "outputTokens" => 60}, next] = context.usages
    assert %{"usageStatus" => "unavailable"} = next
    refute Map.has_key?(next, "inputTokens")

    # What the next turn then reports counts from the late one on.
    context = context |> codex_report(1_350, 65) |> end_turn()

    assert [_, %{"usageStatus" => "complete", "inputTokens" => 50, "outputTokens" => 5}] =
             settled_usages(context)

    context
  end

  step ~r/^the turn is recorded with complete usage of (?<input>\d+) input and (?<output>\d+) output tokens$/,
       %{args: [input, output]} = context do
    assert %{"usageStatus" => "complete", "inputTokens" => read, "outputTokens" => wrote} =
             usage(context)

    assert {to_string(read), to_string(wrote)} == {input, output}
    context
  end

  step "the cached tokens are not above the input tokens", context do
    assert %{"inputTokens" => input, "cachedInputTokens" => 9000} = usage(context)
    assert input >= 9000
    context
  end

  step ~r/^the turn's usage is recorded as (?<status>partial|unavailable)$/,
       %{args: [status]} = context do
    usage = usage(context)
    assert usage["usageStatus"] == status
    # What was counted stays, and what was not is missing rather than zero.
    assert Map.has_key?(usage, "inputTokens") == (status == "partial")
    context
  end

  step "the turn is recorded as having used 3000 tokens", context do
    assert %{"usageStatus" => "complete", "inputTokens" => input, "outputTokens" => output} =
             usage(context)

    assert input + output == 3000
    context
  end

  step "the turn's usage says it covers the main agent only", context do
    assert %{"usageScope" => "main_agent", "usageStatus" => "complete"} = usage(context)
    context
  end

  step "it says subagents ran", context do
    assert usage(context)["hasSubagents"]
    context
  end

  @doc "Ends the scenario's held turn as completed, for \"the turn completes\" and \"ends\"."
  def end_turn(%{counted_provider: :codex} = context) do
    ended = length(usages(World.stream(context, @thread)))
    codex_end(context, %{"status" => "completed"})
    World.await_runs(context, @thread, List.duplicate("completed", ended))
    context
  end

  def end_turn(%{counted_provider: :claude} = context) do
    World.open_gate(context, "turn-released")
    World.await_runs(context, @thread, ["completed"])
    context
  end

  defp codex_turn(context) do
    context = context |> World.fake_providers() |> World.launch_on(@thread, "codex", "wait")
    opened(Map.put(context, :counted_provider, :codex), 1)
  end

  defp next_codex_turn(context) do
    turns = length(usages(World.stream(context, @thread)))
    opened(World.send_turn(context, @thread, "wait again"), turns + 1)
  end

  # Waits until Codex runs the thread's turn `n`.
  defp opened(context, n) do
    World.await_state(context, @thread, &(length(usages(&1)) == n))
    World.await_running(context, @thread)
    context
  end

  defp codex_ids(context) do
    {_, state} = World.codex_runtime(context, @thread)
    turn = if state.turn, do: state.turn.native_turn_id, else: state.last_turn
    %{"threadId" => state.native_thread_id, "turnId" => turn}
  end

  # Codex reports the thread's running total in the running turn, or that `ids` names.
  defp codex_report(context, input, output, more \\ %{}, ids \\ nil) do
    total =
      Map.merge(
        %{"inputTokens" => input, "outputTokens" => output, "totalTokens" => input + output},
        more
      )

    params =
      Map.put(ids || codex_ids(context), "tokenUsage", %{"total" => total, "last" => total})

    World.codex_notify(context, @thread, "thread/tokenUsage/updated", params)
  end

  defp codex_end(context, turn) do
    %{"turnId" => id} = codex_ids(context)
    turn = Map.put(turn, "id", id)
    World.codex_notify(context, @thread, "turn/completed", %{"turn" => turn})
  end

  defp claude_turn(context, text) do
    context = context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", text)
    World.await_running(context, @thread)
    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "type"]) == "user"))
    Map.put(context, :counted_provider, :claude)
  end

  # A turn that starts a subagent and answers once `end_turn/1` lets it.
  defp held_claude_turn(context, more) do
    text = "Survey in the background, only the subagent, and hold the turn"
    claude_turn(context, text <> more)
  end

  defp usage(context), do: context |> World.stream(@thread) |> usages() |> List.last()

  # What the turns used, oldest first, once the runtime took in every report sent to it.
  defp settled_usages(context) do
    {pid, _} = World.codex_runtime(context, @thread)
    :ok = GenServer.call(pid, :settle)
    context |> World.stream(@thread) |> usages()
  end

  defp usages(state) do
    state
    |> StreamState.list("provider-turn")
    |> Enum.sort_by(& &1["ordinal"])
    |> Enum.map(& &1["turnTokenUsage"])
  end
end
