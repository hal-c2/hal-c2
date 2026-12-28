defmodule HalC2.Acp.DevinTest do
  # What Devin's updates are once `HalC2.Acp.Devin` has read their `_meta`.
  use ExUnit.Case, async: true

  alias HalC2.Acp.Devin

  defp update(update, meta \\ nil) do
    update = if meta, do: Map.put(update, "_meta", meta), else: update
    Devin.update(%{"sessionId" => "root-session", "update" => update})
  end

  defp call(fields \\ %{}),
    do: Map.merge(%{"sessionUpdate" => "tool_call", "toolCallId" => "c1"}, fields)

  @chunk %{"sessionUpdate" => "agent_message_chunk", "content" => %{"type" => "text"}}

  test "an update without Devin's own data is as it came" do
    for given <- [@chunk, call(%{"title" => "Read"}), %{"sessionUpdate" => "plan"}, %{}],
        meta <- [nil, "odd", %{}, %{"cognition.ai/subagent_context" => "odd"}] do
      expected = if meta, do: Map.put(given, "_meta", meta), else: given
      assert update(given, meta) == %{"sessionId" => "root-session", "update" => expected}
    end
  end

  test "a subagent's work is of its own session, the root agent's stays" do
    context = &%{"cognition.ai/subagent_context" => %{"parentAgentId" => &1}}
    assert update(@chunk, context.("helper"))["sessionId"] == "helper"
    assert update(call(), context.("helper"))["sessionId"] == "helper"
    assert update(@chunk, context.("root"))["sessionId"] == "root-session"
    assert update(@chunk, context.(7))["sessionId"] == "root-session"
  end

  test "a chunk belongs to the message Devin says, a tool call to none" do
    meta = %{"cognition.ai/streamingMessageId" => "m1"}
    assert update(@chunk, meta)["update"]["messageId"] == "m1"
    thought = %{@chunk | "sessionUpdate" => "agent_thought_chunk"}
    assert update(thought, meta)["update"]["messageId"] == "m1"
    refute Map.has_key?(update(call(), meta)["update"], "messageId")
    odd = %{"cognition.ai/streamingMessageId" => 1}
    refute Map.has_key?(update(@chunk, odd)["update"], "messageId")
  end

  test "a tool without a title of its own is named by the tool's own name" do
    meta = %{"cognition.ai/inferenceToolName" => "find_symbol"}
    changed = %{"sessionUpdate" => "tool_call_update"}
    title = fn given, meta -> update(call(given), meta)["update"]["title"] end

    for untitled <- ["Tool", "", nil],
        do: assert(title.(%{"title" => untitled}, meta) == "find_symbol")

    assert title.(%{"title" => "Read a file"}, meta) == "Read a file"
    assert title.(%{"title" => "Tool"}, nil) == "Tool"
    assert title.(Map.put(changed, "title", "Tool"), meta) == "find_symbol"

    # An update that says nothing of the title must not change it.
    refute Map.has_key?(update(call(Map.put(changed, "title", "Tool")))["update"], "title")
    refute Map.has_key?(update(call(changed), meta)["update"], "title")
  end

  test "a subagent's start and end are one call, though Devin makes two" do
    started = %{"agentId" => "helper", "title" => "Count", "task" => "Count them", "model" => 3}
    first = update(call(), %{"cognition.ai/subagent_started" => started})["update"]

    assert %{:subagent => true, "status" => "in_progress"} = first
    assert first["rawInput"] == %{"prompt" => "Count them", "description" => "Count"}
    assert first["_meta"] == %{"childSessionId" => "helper"}

    ended = &%{"cognition.ai/subagent_completed" => Map.put(&1, "agentId", "helper")}
    other = call(%{"toolCallId" => "c2"})
    last = update(other, ended.(%{"summary" => "Three"}))["update"]

    assert %{:subagent => true, "status" => "completed"} = last
    assert last["toolCallId"] == first["toolCallId"]
    assert [%{"content" => %{"text" => "Three"}}] = last["content"]

    assert %{"status" => "failed", "content" => []} =
             update(other, ended.(%{"success" => false}))["update"]
  end

  test "a start or end that names no subagent is a call like any other" do
    for key <- ["cognition.ai/subagent_started", "cognition.ai/subagent_completed"],
        do: refute(Map.has_key?(update(call(), %{key => %{}})["update"], :subagent))
  end
end
