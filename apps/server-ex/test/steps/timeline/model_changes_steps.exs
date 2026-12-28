defmodule HalC2.Steps.Timeline.ModelChanges do
  @moduledoc """
  Steps for the scenario of `features/timeline/plans-and-subagents.feature` about a change
  of model or effort between two messages: the MC writes the mark on the message's own
  timeline item (`selectionChange`), which is read here as a client reads it.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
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

  defp selection(model, effort) do
    %{
      "instanceId" => "claudeAgent",
      "model" => Map.fetch!(@slugs, model),
      "options" => [%{"id" => "effort", "value" => String.downcase(effort)}]
    }
  end

  # The user's messages in a snapshot of the thread, oldest first.
  defp messages(context) do
    thread = World.thread_id(context, @thread)
    shape = %{"type" => "stream", "mc" => Atom.to_string(node()), "stream" => thread}

    context.mc
    |> Mc.connect()
    |> Mc.sub(1, shape)
    |> snapshot([])
    |> Enum.flat_map(fn
      ["turn-item", _, %{"type" => "user_message"} = item] -> [item]
      _ -> []
    end)
    |> Enum.sort_by(& &1["ordinal"])
  end

  defp snapshot(client, rows) do
    {frame, client} = Mc.await(client, &(&1["id"] == 1 and &1["t"] == "snapshot"))
    rows = rows ++ frame["rows"]
    if frame["done"], do: rows, else: snapshot(client, rows)
  end
end
