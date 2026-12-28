defmodule HalC2.Steps.Providers.OpencodeGoal do
  @moduledoc """
  Steps for `features/providers/opencode.feature`: OpenCode's own goal commands.

  OpenCode keeps its goals itself and takes `/goal …` as prompt text, so the MC neither
  holds a goal of its own for an OpenCode thread nor refuses a goal command it cannot
  check (`HalC2.Orchestration.goal_refusal/2` only speaks for Claude). Clearing or
  pausing a goal that was never set is therefore an ordinary turn: the text reaches
  OpenCode as it was written and the run completes.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc.World

  @thread "Work"

  # Every goal the thread's provider conversations hold (`HalC2.Codex.ThreadRuntime` keeps
  # one on the `provider-thread` entity); OpenCode threads hold none.
  defp goals(context) do
    context
    |> World.state(@thread)
    |> StreamState.list("provider-thread")
    |> Enum.map(& &1["goal"])
    |> Enum.reject(&is_nil/1)
  end

  defp texts(context) do
    for %{"params" => %{"prompt" => blocks}} <- FakeAcp.received(context, "session/prompt"),
        %{"type" => "text", "text" => text} <- blocks,
        do: text
  end

  step "OpenCode has no goal set", context do
    context =
      context
      |> FakeAcp.install("opencode", %{}, enabled: true)
      |> FakeAcp.thread(@thread)

    assert goals(context) == []
    context
  end

  # The scenario names both commands: each is sent as its own turn.
  step ~r|^the user sends "/goal clear" or "/goal pause"$|, context do
    context = FakeAcp.send_message(context, "/goal clear")
    FakeAcp.await_run(context, "completed")
    context = FakeAcp.send_message(context, "/goal pause")
    FakeAcp.await_runs(context, 2)
    context
  end

  step "the turn completes with no change", context do
    World.await_stream(World.thread_id(context, @thread), fn state ->
      runs = StreamState.list(state, "run")

      if length(runs) == 2 and Enum.all?(runs, &(&1["status"] == "completed")), do: state
    end)

    # No goal was invented for the thread, and neither command was refused or rewritten
    # on its way to OpenCode.
    assert goals(context) == []
    assert texts(context) == ["/goal clear", "/goal pause"]

    assert [%{"status" => "completed"}, %{"status" => "completed"}] =
             World.runs(context, @thread)

    context
  end
end
