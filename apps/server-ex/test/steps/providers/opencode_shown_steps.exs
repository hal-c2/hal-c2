defmodule HalC2.Steps.Providers.OpencodeShown do
  @moduledoc """
  Steps for `features/providers/opencode.feature`: what a thread shows of what OpenCode says.
  The scripted fake (`test/support/fake_acp_scripted.py`) stands in for `opencode acp`.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc.World

  @thread "Work"

  # --- text that is not for the user -----------------------------------------------------

  # OpenCode's two marks, as both versions write them over ACP (`content.ts`): text it
  # generated for its model, and text it ignores.
  @kept [{"KEPT-GENERATED", ["assistant"]}, {"KEPT-IGNORED", ["user"]}]

  step "OpenCode adds text to its conversation that it marks as generated for itself or to be ignored",
       context do
    said = for update <- conversation(), do: %{"update" => update}

    context =
      context
      |> FakeAcp.install(
        "opencode",
        %{
          "version" => "1.19.6",
          # This OpenCode cannot resume a session without reading it back.
          "capabilities" => %{"sessionCapabilities" => %{}},
          "turns" => [%{"match" => "explain", "steps" => said}]
        },
        enabled: true
      )
      |> FakeAcp.thread(@thread)
      |> FakeAcp.send_message("explain")

    FakeAcp.await_run(context, "completed")
    context
  end

  step "the thread does not show that text", context do
    unmarked_only(World.state(context, @thread), ["Here is how it works."])
    context
  end

  # A new access mode starts OpenCode anew, which reads the conversation back first.
  step "it is still left out when the conversation is read back from OpenCode", context do
    FakeAcp.configure(context, fn config ->
      Map.merge(config, %{
        "loadReplay" =>
          for update <- conversation() do
            session = FakeAcp.received(context, "session/prompt") |> hd() |> session()

            %{
              "method" => "session/update",
              "params" => %{"sessionId" => session, "update" => update}
            }
          end,
        "turns" => [%{"match" => "carry on", "steps" => [%{"text" => "Carried on."}]}]
      })
    end)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread),
        "runtimeMode" => "approval-required"
      })

    context = FakeAcp.send_message(context, "carry on")
    FakeAcp.await_runs(context, 2)
    assert [_] = FakeAcp.received(context, "session/load")
    unmarked_only(World.state(context, @thread), ["Here is how it works.", "Carried on."])
    context
  end

  defp session(%{"params" => %{"sessionId" => session}}), do: session

  defp conversation do
    kept = for {text, audience} <- @kept, do: said(text, %{"audience" => audience})
    kept ++ [said("Here is how it works.", nil)]
  end

  defp said(text, annotations) do
    content = %{"type" => "text", "text" => text}

    %{
      "sessionUpdate" => "agent_message_chunk",
      "messageId" => "msg_1",
      "content" =>
        if(annotations, do: Map.put(content, "annotations", annotations), else: content)
    }
  end

  # The agent's messages are `texts` and nothing the thread keeps holds the marked text.
  defp unmarked_only(state, texts) do
    shown =
      for %{"type" => "assistant_message", "text" => text} <- StreamState.list(state, "turn-item"),
          do: text

    assert shown == texts
    kept = inspect(state, limit: :infinity, printable_limit: :infinity)
    for {text, _audience} <- @kept, do: refute(kept =~ text)
  end

  # --- token usage -----------------------------------------------------------------------

  # OpenCode 2's reply adds up the steps of the turn, the cache and the reasoning apart.
  step "an OpenCode turn finishes and every step reported its tokens", context do
    turn(context, %{
      "usage" => %{
        "inputTokens" => 1200,
        "outputTokens" => 340,
        "totalTokens" => 2480,
        "cachedReadTokens" => 800,
        "cachedWriteTokens" => 100,
        "thoughtTokens" => 40
      }
    })
    |> Map.put(:counts, %{
      "inputTokens" => 2100,
      "cachedInputTokens" => 800,
      "cacheCreationTokens" => 100,
      "outputTokens" => 380,
      "reasoningTokens" => 40
    })
  end

  step "an OpenCode turn finishes and OpenCode reported no tokens", context do
    context |> turn(%{}) |> Map.put(:counts, %{})
  end

  step ~r/^the turn's token usage is reported as (?<status>complete|unavailable)$/,
       %{args: [status]} = context do
    [turn] = context |> World.state(@thread) |> StreamState.list("provider-turn")

    assert turn["turnTokenUsage"] ==
             Map.merge(context.counts, %{
               "usageScope" => "main_agent",
               "usageStatus" => status,
               "hasSubagents" => false
             })

    context
  end

  # While a turn runs OpenCode says how full the session is, as often as it likes, and adds
  # the steps up in its reply.
  step "OpenCode reports the tokens of one step several times", context do
    step = %{"update" => context_used(1540)}
    usage = %{"inputTokens" => 1200, "outputTokens" => 340, "totalTokens" => 1540}
    turn(context, %{"usage" => usage}, List.duplicate(step, 3))
  end

  step "the turn's token usage counts that step once", context do
    [turn] = context |> World.state(@thread) |> StreamState.list("provider-turn")
    assert %{"inputTokens" => 1200, "outputTokens" => 340} = turn["turnTokenUsage"]
    assert turn["tokenUsage"]["usedTokens"] == 1540
    context
  end

  # OpenCode sends the model's limit with what it used (`usage_update`, OpenCode 1.19).
  step "the model catalog lists a context limit and the thread uses the default variant",
       context do
    step = %{"update" => context_used(11_000)}
    turns = [%{"match" => "count", "steps" => [step, %{"text" => "Done."}]}]

    context =
      context
      |> FakeAcp.install("opencode", %{"version" => "1.19.0", "turns" => turns}, enabled: true)
      |> FakeAcp.thread(@thread)

    [thread] = context |> World.state(@thread) |> StreamState.list("thread")
    assert thread["modelSelection"]["options"] in [nil, []]
    context
  end

  step "an OpenCode 1.x turn reports its usage", context do
    context = FakeAcp.send_message(context, "count")
    FakeAcp.await_run(context, "completed")
    context
  end

  step "the thread shows used tokens against the model's limit", context do
    [thread] = context |> World.state(@thread) |> StreamState.list("provider-thread")
    assert %{"usedTokens" => 11_000, "maxTokens" => 200_000} = thread["contextUsage"]
    context
  end

  defp context_used(tokens),
    do: %{"sessionUpdate" => "usage_update", "used" => tokens, "size" => 200_000}

  defp turn(context, reply, first \\ []) do
    steps = first ++ [%{"text" => "Done."}, Map.put(reply, "stop", "end_turn")]

    context =
      context
      |> FakeAcp.install(
        "opencode",
        %{"version" => "2.4.5", "turns" => [%{"match" => "count", "steps" => steps}]},
        enabled: true
      )
      |> FakeAcp.thread(@thread)
      |> FakeAcp.send_message("count")

    FakeAcp.await_run(context, "completed")
    context
  end
end
