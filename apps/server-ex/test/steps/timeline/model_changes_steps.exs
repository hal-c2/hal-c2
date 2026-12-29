defmodule HalC2.Steps.Timeline.ModelChanges do
  @moduledoc """
  Steps for the scenarios of `features/timeline/plans-and-subagents.feature` about a change
  of model, effort or provider between two messages: the MC writes the first two on the
  message's own timeline item (`selectionChange`) and the last as a `handoff` item, read
  here as a client reads them.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc.World

  @thread "Model changes"
  @slugs %{"Opus" => "opus", "Sonnet" => "sonnet"}
  @listed for {slug, resolved, name} <- [
                {"opus", "claude-opus-5-5", "Opus 5.5"},
                {"sonnet", "claude-sonnet-5-5", "Sonnet 5.5"}
              ],
              do: %{
                "value" => slug,
                "resolvedModel" => resolved,
                "displayName" => name,
                "supportsEffort" => true,
                "supportedEffortLevels" => ~w(low medium high xhigh max)
              }

  step "the thread's last message was sent with {word} 5.5 at {word} effort",
       %{args: [model, effort]} = context do
    World.put_os_env("FAKE_CLAUDE_MODELS", JSON.encode!(@listed))
    context = World.fake_providers(context, claude_version: "999.0.0")
    :ok = HalC2.Claude.Provider.load()

    context =
      World.launch_on(context, @thread, "claudeAgent", "hello", %{
        "modelSelection" => selection(model, effort)
      })

    World.await_runs(context, @thread, ["completed"])
    assert [%{"text" => "hello"} = first] = messages(context)
    refute Map.has_key?(first, "selectionChange")
    context
  end

  step "the user sends the next message with {word} 5.5 at {word} effort",
       %{args: [model, effort]} = context do
    {reply, context} =
      World.send_message(context, @thread, "hello again", %{
        "modelSelection" => selection(model, effort)
      })

    assert {:ok, _} = reply
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  step "the timeline marks {string} above that message", %{args: [marker]} = context do
    assert [first, next] = messages(context)
    assert %{"text" => "hello again", "selectionChange" => ^marker} = next
    refute Map.has_key?(first, "selectionChange")
    context
  end

  step "the thread's last message was sent with Claude", context do
    context = World.providers(context)
    context = World.launch_on(context, @thread, "claudeAgent", "hello")
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the user sends the next message with Codex", context do
    {reply, context} =
      World.send_message(context, @thread, "hello again", %{
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
      })

    assert {:ok, _} = reply
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  # Clients word a `handoff` item that stands as "Context handoff".
  step "the timeline marks \"Context handoff\"", context do
    assert [mark] = Enum.filter(items(context), &(&1["type"] == "handoff"))
    assert %{"status" => "completed", "toProviderInstanceId" => "codex"} = mark
    assert mark["fromProviderInstanceIds"] == ["claudeAgent"]
    context
  end

  step "no model change is marked", context do
    assert [%{"text" => "hello"}, %{"text" => "hello again"}] = messages = messages(context)
    refute Enum.any?(messages, &Map.has_key?(&1, "selectionChange"))
    context
  end

  defp selection(model, effort) do
    %{
      "instanceId" => "claudeAgent",
      "model" => Map.fetch!(@slugs, model),
      "options" => [%{"id" => "effort", "value" => String.downcase(effort)}]
    }
  end

  # The user's messages as a client is sent the thread, oldest first.
  defp messages(context),
    do: context |> items() |> Enum.filter(&(&1["type"] == "user_message"))

  defp items(context), do: context |> World.timeline(@thread) |> elem(0)
end
