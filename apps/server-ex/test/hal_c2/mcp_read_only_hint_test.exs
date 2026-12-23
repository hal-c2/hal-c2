defmodule HalC2.McpReadOnlyHintTest do
  # Claude in plan mode asks the user about every call to a tool that does not declare
  # `readOnlyHint` (upstream #34343, measured there on Claude Code 2.1.311), so the hint
  # is what lets a tool run unasked.
  use ExUnit.Case, async: true

  test "only the wait on background work runs unasked in plan mode" do
    hinted =
      for %{"annotations" => annotations} = tool <- HalC2.Mcp.Tools.list(),
          do: {tool["name"], annotations}

    assert hinted == [
             {"hal_c2_background_wait", %{"readOnlyHint" => true, "destructiveHint" => false}}
           ]
  end
end
