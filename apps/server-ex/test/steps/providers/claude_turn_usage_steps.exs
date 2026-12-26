defmodule HalC2.Steps.Providers.ClaudeTurnUsage do
  @moduledoc """
  Steps for what a steered Claude turn used, in `features/providers/claude.feature`
  (`HalC2.Claude.TurnUsage`). Each part of the turn reports the tokens the text that
  started it names ("spending ...", `fake_claude.py`).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc.World

  @thread "Claude work"

  step "a Claude turn was steered twice", context do
    context
    |> running("wait for me, spending 100 in, 2000 read, 300 written, 40 out, 10 thinking")
    |> steer("and keep going, spending 7 in, 5000 read, 60 written, 20 out, 5 thinking")
    |> measured(%{"inputTokens" => 2400, "outputTokens" => 40})
    |> steer("spending 3 in, 9000 read, 1 written, 600 out, 200 thinking")
    |> Map.merge(%{turn_thread: @thread, turn_runs: ["completed"]})
  end

  step "the turn's token usage adds the input, cache, output and thinking tokens of all three segments",
       context do
    assert usage(context) == %{
             "usageScope" => "main_agent",
             "usageStatus" => "complete",
             "hasSubagents" => false,
             "inputTokens" => 100 + 7 + 3 + 2000 + 5000 + 9000 + 300 + 60 + 1,
             "cachedInputTokens" => 2000 + 5000 + 9000,
             "cacheCreationTokens" => 300 + 60 + 1,
             "outputTokens" => 40 + 20 + 600,
             "reasoningTokens" => 10 + 5 + 200
           }

    context
  end

  step "a turn that was not steered counts its usage as before", context do
    World.post_message(
      context,
      @thread,
      "hello, spending 11 in, 22 read, 33 written, 44 out, 5 thinking"
    )

    World.await_runs(context, @thread, ["completed", "completed"])

    assert usage(context) == %{
             "usageScope" => "main_agent",
             "usageStatus" => "complete",
             "hasSubagents" => false,
             "inputTokens" => 66,
             "cachedInputTokens" => 22,
             "cacheCreationTokens" => 33,
             "outputTokens" => 44,
             "reasoningTokens" => 5
           }

    context
  end

  step ~r/^a Claude turn was steered after a segment that reported (?<input>[\d,]+) input and (?<output>\d+) output tokens$/,
       %{args: [input, output]} = context do
    context
    |> running(
      "wait for me, spending #{number(input)} in, 0 read, 0 written, #{output} out, 0 thinking"
    )
    |> steer("and keep going")
  end

  step "Claude's session ends before the turn's final result", context do
    # What the steer cut short has been read; Claude's process then dies in the turn.
    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "priority"]) == "now"))
    context = measured(context, %{})

    %{"pid" => pid} =
      context
      |> World.provider_log("claude")
      |> Enum.filter(&Map.has_key?(&1, "argv"))
      |> List.last()

    {_, 0} = System.cmd("kill", ["-9", to_string(pid)])
    World.await_runs(context, @thread, ["failed"])
    context
  end

  step ~r/^the turn's usage keeps the (?<input>[\d,]+) input and (?<output>\d+) output tokens$/,
       %{args: [input, output]} = context do
    assert %{"inputTokens" => measured, "outputTokens" => written} = usage(context)
    assert {measured, written} == {number(input), number(output)}
    context
  end

  step "the usage is marked as partial", context do
    assert %{"usageStatus" => "partial"} = usage(context)
    context
  end

  defp running(context, text) do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", text)

    run = World.await_running(context, @thread)
    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "type"]) == "user"))
    Map.put(context, :active_run, run["id"])
  end

  defp steer(context, text),
    do:
      World.send_turn(context, @thread, text, %{
        "dispatchMode" => %{"type" => "steer_active", "targetRunId" => context.active_run}
      })

  # Waits until the running turn records the usage of what a steer ended, never as
  # the whole turn's.
  defp measured(context, counts) do
    World.await_state(context, @thread, fn state ->
      case List.last(turns(state)) do
        %{"turnTokenUsage" => usage} -> Map.take(usage, Map.keys(counts)) == counts
        _ -> false
      end
    end)

    assert %{"usageStatus" => "partial"} = usage(context)
    context
  end

  # The last turn's usage, as the thread records it.
  defp usage(context),
    do: context |> World.stream(@thread) |> turns() |> List.last() |> Map.get("turnTokenUsage")

  defp turns(state),
    do: state |> StreamState.list("provider-turn") |> Enum.sort_by(& &1["ordinal"])

  defp number(text), do: text |> String.replace(",", "") |> String.to_integer()
end
