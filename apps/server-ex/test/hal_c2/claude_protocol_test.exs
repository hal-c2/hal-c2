defmodule HalC2.ClaudeProtocolTest do
  use ExUnit.Case, async: true

  alias HalC2.Claude.Protocol

  test "an untrusted workspace defers project settings, hooks and configured MCP servers" do
    args = Protocol.cli_args(trusted: false, settings: %{"alwaysThinkingEnabled" => true})

    assert Enum.chunk_every(args, 2, 1, :discard)
           |> Enum.member?(["--setting-sources", "user"])

    assert "--strict-mcp-config" in args
    settings = JSON.decode!(Enum.at(args, Enum.find_index(args, &(&1 == "--settings")) + 1))
    assert settings["disableAllHooks"] == true
    assert settings["alwaysThinkingEnabled"] == true

    trusted = Protocol.cli_args(trusted: true)
    refute "--setting-sources" in trusted
    refute "--strict-mcp-config" in trusted
    refute "--settings" in trusted
  end

  test "an untrusted workspace beside managed MCP servers leaves the strict flag out" do
    args = Protocol.cli_args(trusted: false, strict_mcp: [])
    assert ["--setting-sources", "user"] in Enum.chunk_every(args, 2, 1)
    refute "--strict-mcp-config" in args
  end
end
