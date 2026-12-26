defmodule HalC2.Steps.Providers.WebSearch do
  @moduledoc """
  Steps for the web searches a turn ends around, for every provider that has them
  (`features/providers/codex.feature`): one it never reported finished, and one it
  reported finished just before the turn ended.

  Codex and Claude hold their turn open ("wait for me") until the scenario ends it; the
  scripted agents (OpenCode, Kimi, Muse Code) search and end their turn at once.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc.World

  @query "hal c2"
  @prompt "search the web"

  step ~r/^(?<provider>Codex|Claude|OpenCode|Kimi|Muse Code) started a web search but never reported its outcome$/,
       %{args: [provider]} = context do
    context = search(context, provider, false)

    # A held turn is ended by the next step, so the search must be there first.
    if context[:codex_held] || context[:end_turn] do
      World.await_value(context, context.search_thread, fn state ->
        Enum.find(web_searches(state), &(&1["status"] == "running"))
      end)
    end

    context
  end

  step ~r/^(?<provider>Codex|Claude|OpenCode|Kimi|Muse Code) reported a web search finished just before the end of its turn$/,
       %{args: [provider]} = context do
    search(context, provider, true)
  end

  step ~r/^the search ends (?<status>completed|cancelled|failed|interrupted)$/,
       %{args: [status]} = context do
    state = World.stream(context, context.search_thread)
    assert [item] = web_searches(state)
    assert item["status"] == status
    assert item["patterns"] == [@query]
    assert is_binary(item["completedAt"])
    assert StreamState.get(state, "node")[item["nodeId"]]["status"] == status
    context
  end

  defp web_searches(state),
    do: state |> StreamState.list("turn-item") |> Enum.filter(&(&1["type"] == "web_search"))

  # Runs a turn of `provider`'s that searches the web, reporting the search's end when
  # `finished?`.
  defp search(context, "Codex", finished?) do
    title = "Codex work"
    context = held(context, title, "codex")

    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))
    {_, runtime} = World.codex_runtime(context, title)

    for event <- if(finished?, do: ["started", "completed"], else: ["started"]) do
      World.codex_notify(context, title, "item/#{event}", %{
        "threadId" => runtime.native_thread_id,
        "turnId" => runtime.turn.native_turn_id,
        "item" => %{
          "type" => "webSearch",
          "id" => "web-1",
          "action" => %{"type" => "search", "queries" => [@query]}
        }
      })
    end

    Map.put(context, :codex_held, title)
  end

  defp search(context, "Claude", finished?) do
    title = "Claude work"
    context = held(context, title, "claudeAgent")
    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "type"]) == "user"))

    claude_says(context, title, "assistant", %{
      "type" => "tool_use",
      "id" => "web-1",
      "name" => "WebSearch",
      "input" => %{"query" => @query}
    })

    if finished? do
      claude_says(context, title, "user", %{
        "type" => "tool_result",
        "tool_use_id" => "web-1",
        "content" => "done",
        "is_error" => false
      })
    end

    Map.put(context, :end_turn, fn context ->
      claude_says(context, title, %{
        "type" => "result",
        "subtype" => "success",
        "is_error" => false
      })

      World.await_runs(context, title, ["completed"])
      context
    end)
  end

  defp search(context, "OpenCode", finished?) do
    turn = acp_turn("websearch", "other", finished?)

    context
    |> FakeAcp.install("opencode", %{"turns" => [turn | FakeAcp.turns()]}, enabled: true)
    |> scripted()
  end

  defp search(context, "Kimi", finished?) do
    turn = acp_turn("WebSearch", "fetch", finished?)
    context |> HalC2.Steps.Timeline.ToolCalls.kimi(turn) |> scripted()
  end

  defp search(context, "Muse Code", finished?) do
    HalC2.Test.Mc.ensure(HalC2.Mcp)
    turn = %{"match" => @prompt, "steps" => [%{"search" => @query, "open" => not finished?}]}
    context |> FakeAcp.install_muse(%{}, enabled: true, turns: [turn]) |> scripted()
  end

  defp held(context, title, instance) do
    context =
      context |> World.fake_providers() |> World.launch_on(title, instance, "wait for me")

    World.await_running(context, title)
    Map.put(context, :search_thread, title)
  end

  defp scripted(context) do
    context = context |> FakeAcp.thread() |> FakeAcp.send_message(@prompt)
    Map.put(context, :search_thread, context.thread)
  end

  defp acp_turn(name, kind, finished?) do
    call = %{"sessionUpdate" => "tool_call_update", "toolCallId" => "web-1"}

    updates = [
      Map.merge(call, %{
        "sessionUpdate" => "tool_call",
        "title" => name,
        "kind" => kind,
        "status" => "pending",
        "rawInput" => %{}
      }),
      Map.merge(call, %{"status" => "in_progress", "rawInput" => %{"query" => @query}})
    ]

    done = [Map.put(call, "status", "completed")]

    %{
      "match" => @prompt,
      "steps" =>
        for(update <- updates ++ if(finished?, do: done, else: []), do: %{"update" => update})
    }
  end

  defp claude_says(context, title, role, content) do
    claude_says(context, title, %{
      "type" => role,
      "message" => %{"id" => "m-web", "role" => role, "content" => [content]}
    })
  end

  defp claude_says(context, title, message) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, title))
    send(pid, {:claude, :sys.get_state(pid, :infinity).session, {:message, message}})
  end
end
