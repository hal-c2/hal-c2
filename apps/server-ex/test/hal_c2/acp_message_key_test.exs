defmodule HalC2.Acp.MessageKeyTest do
  # Review of hal-c2/hal-c2#1321: v19 put a segment in a turn's message keys, so a turn
  # running across the upgrade wrote its later text under a new key and split its
  # message mid-sentence.
  use ExUnit.Case, async: true

  alias HalC2.Acp.ThreadRuntime

  test "a turn in progress across the upgrade to v19 keeps its message's key" do
    turn = %{ids: %{run: "run-1"}}
    before = %{v: 18, turn: turn}

    {:ok, upgraded} = ThreadRuntime.code_change(nil, before, nil)

    assert upgraded.v == 26
    # An agent launched before workspace trust was launched trusted.
    assert upgraded.trusted
    assert ThreadRuntime.message_key(upgraded.turn, :assistant, "m1") == "assistant:run-1:m1"
    assert ThreadRuntime.message_key(upgraded.turn, :assistant, nil) == "assistant:run-1:current"
  end

  test "a turn begun on v19 keys its messages by segment" do
    turn = %{ids: %{run: "run-1"}, segment: 0}

    assert ThreadRuntime.message_key(turn, :assistant, "m1") == "assistant:run-1:0:m1"

    assert ThreadRuntime.message_key(%{turn | segment: 2}, :reasoning, nil) ==
             "reasoning:run-1:2:current"
  end

  # Review of hal-c2/hal-c2#1284: v19 states, live or in a durable snapshot, lacked
  # the key a run's end reads, and raised on it.
  test "a v19 state gains what a run's end reads" do
    before = %{v: 19, turn: nil, subagents: %{}}
    refute Map.has_key?(before, :agent_cancelled)

    {:ok, upgraded} = ThreadRuntime.code_change(nil, before, nil)

    assert upgraded.v == 26
    assert %{upgraded | agent_cancelled: true}.agent_cancelled
  end

  test "a v19 state that has the key keeps it" do
    {:ok, upgraded} = ThreadRuntime.code_change(nil, %{v: 19, agent_cancelled: true}, nil)
    assert upgraded.agent_cancelled
  end

  # Review of hal-c2/hal-c2#2920: v23 counts a session's context toward a review's
  # budget, and a v22 checkpoint lacked the map its next usage update reads.
  test "a v22 state gains the review budget's counts" do
    {:ok, upgraded} = ThreadRuntime.code_change(nil, %{v: 22, turn: nil}, nil)

    assert upgraded.v == 26
    assert upgraded.review_spent == %{}
  end

  # A v23 runtime kept no launch folder; its live session survives the upgrade.
  test "a v23 state gains an unknown launch folder" do
    {:ok, upgraded} = ThreadRuntime.code_change(nil, %{v: 23, turn: nil}, nil)

    assert upgraded.v == 26
    assert upgraded.cwd == nil
  end

  # A v24 runtime did not keep its last turn's ids: a question asked between turns before
  # the next one is not shown.
  test "a v24 state gains no last turn" do
    {:ok, upgraded} = ThreadRuntime.code_change(nil, %{v: 24, turn: nil}, nil)

    assert upgraded.v == 26
    assert upgraded.last_ids == nil
  end

  # A v25 runtime did not keep its MCP connections' ids: the agent opens them again.
  test "a v25 state gains no open connections" do
    {:ok, upgraded} = ThreadRuntime.code_change(nil, %{v: 25, turn: nil}, nil)

    assert upgraded.v == 26
    assert upgraded.mcp_connections == []
  end
end
