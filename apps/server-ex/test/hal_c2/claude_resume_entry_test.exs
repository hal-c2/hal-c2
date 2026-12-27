defmodule HalC2.ClaudeResumeEntryTest do
  @moduledoc """
  Where a stopped Claude turn resumes (`HalC2.Claude.ThreadRuntime.resume_entry/2`):
  the transcript's last message before the markers the stop left, as Claude Code
  2.1.241 needs to run the stopped turn again.
  """

  use ExUnit.Case, async: true

  import HalC2.Claude.ThreadRuntime, only: [resume_entry: 1, resume_entry: 2]

  defp entry(uuid, parent, type, content, extra \\ %{}),
    do:
      Map.merge(
        %{
          "type" => type,
          "uuid" => uuid,
          "parentUuid" => parent,
          "message" => %{"role" => type, "content" => content}
        },
        extra
      )

  defp marker(uuid, parent, text \\ "[Request interrupted by user]"),
    do: entry(uuid, parent, "user", [%{"type" => "text", "text" => text}])

  test "a turn stopped mid-answer resumes at the answer, before the marker" do
    entries = [
      entry("u1", nil, "user", "fix the tests"),
      entry("a1", "u1", "assistant", [%{"type" => "text", "text" => "Looking"}]),
      marker("m1", "a1")
    ]

    assert resume_entry(entries) == "a1"
  end

  test "a turn stopped in a tool call resumes before the refused tool result too" do
    refused = %{
      "type" => "tool_result",
      "tool_use_id" => "t1",
      "is_error" => true,
      "content" =>
        "The user doesn't want to proceed with this tool use. The tool use was rejected."
    }

    entries = [
      entry("u1", nil, "user", "run them"),
      entry("a1", "u1", "assistant", [%{"type" => "tool_use", "id" => "t1", "name" => "Bash"}]),
      entry("r1", "a1", "user", [refused]),
      marker("m1", "r1", "[Request interrupted by user for tool use]")
    ]

    assert resume_entry(entries) == "a1"
  end

  test "a refused tool result stays when the stop was not during a tool call" do
    refused = %{
      "type" => "tool_result",
      "is_error" => true,
      "content" => [
        %{"type" => "text", "text" => "The user doesn't want to proceed with this tool use."}
      ]
    }

    entries = [
      entry("u1", nil, "user", "run them"),
      entry("r1", "u1", "user", [refused]),
      marker("m1", "r1")
    ]

    assert resume_entry(entries) == "r1"
  end

  test "the chain is read along parents, past metadata and sidechain entries" do
    entries = [
      entry("u1", nil, "user", "first"),
      entry("a1", "u1", "assistant", "done"),
      # A rewound branch the conversation left.
      entry("u2", "a1", "user", "abandoned"),
      entry("u3", "a1", "user", "go on"),
      %{"type" => "last-prompt", "lastPrompt" => "go on"},
      entry("s1", "u3", "assistant", "subagent", %{"isSidechain" => true}),
      marker("m1", "u3"),
      marker("m2", "m1")
    ]

    assert resume_entry(entries) == "u3"
  end

  test "a conversation no marker ends has nowhere to resume at" do
    assert resume_entry([entry("u1", nil, "user", "hi"), entry("a1", "u1", "assistant", "hello")]) ==
             nil

    assert resume_entry([marker("m1", nil)]) == nil
    assert resume_entry([]) == nil
  end

  test "a rolled back conversation is read from its head, not the transcript's end" do
    entries = [
      entry("u1", nil, "user", "first"),
      marker("m1", "u1"),
      # Rolled back since: this stopped turn is no longer the conversation's.
      entry("u2", "m1", "user", "second"),
      marker("m2", "u2")
    ]

    assert resume_entry(entries, "m1") == "u1"
    assert resume_entry(entries) == "u2"
    # No marker ends the conversation there, or the transcript lacks the head.
    assert resume_entry(entries, "u1") == nil
    assert resume_entry(entries, "gone") == nil
  end
end
