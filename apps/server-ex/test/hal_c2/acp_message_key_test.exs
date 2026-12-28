defmodule HalC2.Acp.MessageKeyTest do
  # Review of hal-c2/hal-c2#1321: v19 put a segment in a turn's message keys, so a turn
  # running across the upgrade wrote its later text under a new key and split its
  # message mid-sentence.
  use ExUnit.Case, async: true

  alias HalC2.Acp.{GrokWork, OpenCode, ThreadRuntime}

  # The version `ThreadRuntime` keeps its state at: raise it with the runtime's own, and
  # test what a state of the version before gains.
  @current 30

  test "a turn in progress across the upgrade to v19 keeps its message's key" do
    turn = %{ids: %{run: "run-1"}}
    before = %{v: 18, turn: turn, tasks: %{}}

    {:ok, upgraded} = ThreadRuntime.code_change(nil, before, nil)

    assert upgraded.v == @current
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
    before = %{v: 19, turn: nil, tasks: %{}, subagents: %{}}
    refute Map.has_key?(before, :agent_cancelled)

    {:ok, upgraded} = ThreadRuntime.code_change(nil, before, nil)

    assert upgraded.v == @current
    assert %{upgraded | agent_cancelled: true}.agent_cancelled
  end

  test "a v19 state that has the key keeps it" do
    before = %{v: 19, turn: nil, tasks: %{}, agent_cancelled: true}
    {:ok, upgraded} = ThreadRuntime.code_change(nil, before, nil)
    assert upgraded.agent_cancelled
  end

  # Review of hal-c2/hal-c2#2920: v23 counts a session's context toward a review's
  # budget, and a v22 checkpoint lacked the map its next usage update reads.
  test "a v22 state gains the review budget's counts" do
    {:ok, upgraded} = ThreadRuntime.code_change(nil, %{v: 22, turn: nil, tasks: %{}}, nil)

    assert upgraded.v == @current
    assert upgraded.review_spent == %{}
  end

  # A v23 runtime kept no launch folder; its live session survives the upgrade.
  test "a v23 state gains an unknown launch folder" do
    {:ok, upgraded} = ThreadRuntime.code_change(nil, %{v: 23, turn: nil, tasks: %{}}, nil)

    assert upgraded.v == @current
    assert upgraded.cwd == nil
  end

  # A v24 runtime did not keep its last turn's ids: a question asked between turns before
  # the next one is not shown.
  test "a v24 state gains no last turn" do
    {:ok, upgraded} = ThreadRuntime.code_change(nil, %{v: 24, turn: nil, tasks: %{}}, nil)

    assert upgraded.v == @current
    assert upgraded.last_ids == nil
  end

  # A v25 runtime knew a Grok session's background work by its tasks alone.
  test "a v25 state's running tasks and turn are known to Grok's work" do
    before = %{v: 25, turn: %{ids: %{run: "run-1"}}, tasks: %{"task-1" => "item-1"}}
    {:ok, upgraded} = ThreadRuntime.code_change(nil, before, nil)

    assert upgraded.v == @current
    assert upgraded.finished == []

    assert {work, [{:ended, "task-1", "completed", %{}}]} =
             GrokWork.handle(upgraded.grok_work, {:ended, "task-1", "completed", %{}})

    # Work that runs holds no turn, so the answer's end settles it.
    assert {_work, [:settle]} = GrokWork.handle(work, :answered)
  end

  test "a v25 state between turns has no turn for Grok's work to end" do
    {:ok, upgraded} = ThreadRuntime.code_change(nil, %{v: 25, turn: nil, tasks: %{}}, nil)
    assert {_work, []} = GrokWork.handle(upgraded.grok_work, :answered)
  end

  # A v26 runtime kept no word of what Grok may still say of a task that ended, and its
  # waits did not say what they were for.
  test "a v26 state's ended tasks and waits go on as they were" do
    {work, _} = GrokWork.handle(GrokWork.new(), :turn)
    {work, _} = GrokWork.handle(work, {:told_ended, "task-1", "completed", %{}})
    {work, _} = GrokWork.handle(work, {:told_ended, "task-2", "completed", %{}})
    {work, []} = GrokWork.handle(work, :answered)
    work = %{work | ended: [{"task-2", "completed"}, {"task-1", "completed"}]}

    before = %{v: 26, turn: nil, tasks: %{}, grok_work: work, finished: []}
    {:ok, upgraded} = ThreadRuntime.code_change(nil, before, nil)

    assert upgraded.v == @current
    assert upgraded.ended_tasks == []
    assert [_, _] = waits = GrokWork.waits(upgraded.grok_work)
    assert {_work, []} = GrokWork.handle(upgraded.grok_work, {:ended, "task-1", "failed", %{}})

    assert {:noreply, upgraded} = waited(upgraded, "task-3")
    assert GrokWork.waits(upgraded.grok_work) == waits

    assert {:noreply, upgraded} = waited(upgraded, "task-1")
    assert [{:wait, "task-2", :result, _}] = GrokWork.waits(upgraded.grok_work)
  end

  # The v25 states of an MC from before the agent's open MCP connections were kept have no
  # list of them. They are read as they are, and what this MC writes the older one can read.
  test "a v25 state without the agent's open connections keeps those it opens from here" do
    before = %{v: 25, turn: nil, tasks: %{}, mcp_bridge: bridge()}
    {:ok, state} = ThreadRuntime.code_change(nil, before, nil)

    assert {:noreply, state} = request(state, "mcp/connect", %{"serverId" => "hal-c2"})
    assert_receive {:"$gen_cast", {:respond, "mcp/connect", {:ok, %{"connectionId" => id}}}}
    assert state.v == @current
    assert state.mcp_connections == [id]

    assert {:noreply, state} = request(state, "mcp/disconnect", %{"connectionId" => id})
    assert state.mcp_connections == []
  end

  test "a v25 state without the agent's open connections takes the end of one" do
    state = %{v: 25, turn: nil, mcp_bridge: bridge()}
    assert {:noreply, state} = request(state, "mcp/disconnect", %{"connectionId" => "before"})
    assert state.mcp_connections == []
  end

  # A runtime from before v28 has logged no update it dropped.
  test "a v26 or v27 state has warned of nothing yet" do
    for v <- [26, 27] do
      before = %{v: v, turn: nil, tasks: %{}, grok_work: GrokWork.new()}
      {:ok, upgraded} = ThreadRuntime.code_change(nil, before, nil)
      assert upgraded.v == @current
      assert upgraded.warned == []
    end
  end

  # A v29 runtime followed none of the commands OpenCode 2 leaves running.
  test "a v29 state follows no command yet" do
    {:ok, upgraded} = ThreadRuntime.code_change(nil, %{v: 29, turn: nil, tasks: %{}}, nil)

    assert upgraded.v == @current
    assert upgraded.shells == %OpenCode.Shells{}
  end

  defp waited(state, task),
    do: ThreadRuntime.handle_info({:grok_wait, {:waited, task}}, state)

  defp bridge do
    start_supervised!(
      {HalC2.Mcp.OverAcp,
       endpoint: "http://mc.invalid/mcp",
       authorization: "Bearer test",
       post: fn _endpoint, _headers, _body, _emit -> {:ok, 200, %{}} end,
       delete: fn _endpoint, _headers -> {:ok, 200} end}
    )
  end

  defp request(state, method, params),
    do: ThreadRuntime.handle_info({:json_rpc, self(), {:request, method, method, params}}, state)
end
