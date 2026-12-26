defmodule HalC2.Steps.Threads.HandoffCap do
  @moduledoc """
  Steps for the operator's cap on what a handoff takes
  (`features/threads/migration-and-handoffs.feature`).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Env
  alias HalC2.Test.Mc.World

  @variable "HAL_C2_CONTEXT_HANDOFF_TOKEN_CAP"
  @runtime Path.expand("../../../config/runtime.exs", __DIR__)

  # The variable, and what an MC started with it is configured with.
  step ~r/^the handoff token cap is set to (?<cap>unset|\d+)$/, %{args: [cap]} = context do
    if cap == "unset", do: Env.delete_system(@variable), else: Env.put_system(@variable, cap)
    config = Config.Reader.read!(@runtime, env: :test, target: :host)
    Env.put_app(:handoff_token_cap, config[:hal_c2][:handoff_token_cap])
    context
  end

  # Said at far more length than the largest cap: 320,000 characters.
  step "a conversation is handed to another agent", context do
    context = context |> World.agents() |> World.create_project("shop")
    asks = for n <- 1..16, do: "part #{n} " <> String.duplicate("cart ", 4_000)

    context =
      context |> World.create_thread("Alpha") |> World.finished_turns("Alpha", asks)

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "provider.switch",
        "threadId" => World.thread_id(context, "Alpha"),
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-haiku-4-5"}
      })

    World.finished_turns(context, "Alpha", ["where are we"])
  end

  # All that goes ahead of the message counts, at four characters to a token. A handoff
  # of so long a conversation also uses most of what it may.
  step ~r/^the handoff uses at most (?<used>\d+) tokens$/, %{args: [used]} = context do
    most = String.to_integer(used)
    prompt = List.last(World.claude_prompts(context))
    assert [handoff, ""] = String.split(prompt, "where are we")
    assert handoff =~ "<conversation_history>"
    tokens = div(String.length(handoff) + 3, 4)
    assert tokens <= most
    assert tokens > div(most, 2)
    context
  end
end
