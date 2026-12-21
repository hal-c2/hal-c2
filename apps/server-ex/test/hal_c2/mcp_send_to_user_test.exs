defmodule HalC2.McpSendToUserTest do
  # `send_to_user` (upstream #36384): Claude's adapter shows the message from the call
  # itself, so the tool only acknowledges it, and only for Claude, whose text before a
  # tool call may reach the MC as a summary. Other providers' text arrives whole.
  use ExUnit.Case, async: false

  alias HalC2.Mcp.Tools

  defp caller(instance), do: %{row: %{"id" => "t1", "projectId" => "p1"}, instance: instance}

  test "acknowledges a message from Claude" do
    assert {:ok, %{"message" => "Shown to the user. Don't repeat it."}} =
             Tools.run("send_to_user", %{"message" => "# Draft"}, caller("claudeAgent"))
  end

  test "tells other providers to write the message in their reply" do
    assert {:error, "invalid_request", reason} =
             Tools.run("send_to_user", %{"message" => "# Draft"}, caller("codex"))

    assert reason =~ "write the message in your reply"
  end

  test "is always loaded, and a run that may only read may send" do
    assert %{"_meta" => %{"anthropic/alwaysLoad" => true}} =
             Enum.find(Tools.list(), &(&1["name"] == "send_to_user"))

    assert "mcp__hal-c2__send_to_user" in Tools.read_only_allowed()
  end
end
