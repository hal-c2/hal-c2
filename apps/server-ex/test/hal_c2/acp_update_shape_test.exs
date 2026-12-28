defmodule HalC2.Acp.UpdateShapeTest do
  use ExUnit.Case, async: true

  alias HalC2.Acp.UpdateShape

  defp flaw(update), do: UpdateShape.flaw(%{"sessionId" => "s", "update" => update})

  test "an update with what it is about is let through, and so is a kind not known here" do
    for update <- [
          %{"sessionUpdate" => "usage_update", "used" => 5},
          %{"sessionUpdate" => "agent_message_chunk", "content" => %{"type" => "text"}},
          %{"sessionUpdate" => "tool_call", "toolCallId" => 7},
          %{"sessionUpdate" => "tool_call_update", "toolCallId" => "t1"},
          %{"sessionUpdate" => "plan", "entries" => []},
          %{"sessionUpdate" => "state_update", "state" => "idle"},
          %{"sessionUpdate" => "hologram"}
        ],
        do: assert(flaw(update) == nil)
  end

  test "a field that is missing is told from one of the wrong kind, by its name alone" do
    assert flaw(%{"sessionUpdate" => "usage_update", "cost" => "secret"}) ==
             ~s("update.used" is missing)

    assert flaw(%{"sessionUpdate" => "usage_update", "used" => "secret"}) ==
             ~s("update.used" is not valid)

    assert flaw(%{"sessionUpdate" => "plan", "entries" => ["secret"]}) ==
             ~s("update.entries" is not valid)

    assert flaw(%{"sessionUpdate" => "state_update", "state" => %{}}) ==
             ~s("update.state" is not valid)

    assert flaw(%{"kind" => "secret"}) == ~s("update.sessionUpdate" is missing)
    assert flaw(["secret"]) == ~s("update" is not valid)
    assert UpdateShape.flaw(%{"sessionId" => "secret"}) == ~s("update" is missing)
    assert UpdateShape.flaw(nil) == ~s("params" is not valid)
  end

  test "the kinds a thread has a use for are known, and the second generation's own are not" do
    for kind <- ~w(plan_update compaction_update state_update tool_call_update),
        do: assert(UpdateShape.known?(kind))

    for kind <- ~w(agent_message agent_thought tool_call_content_chunk hologram),
        do: refute(UpdateShape.known?(kind))
  end
end
