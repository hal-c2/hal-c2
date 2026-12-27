defmodule HalC2.Muse.ChildrenTest do
  use ExUnit.Case, async: true

  alias HalC2.Muse.Children

  @owner %{run: "run-1", turn: "turn-1"}

  describe "a subagent" do
    test "keeps its title and prompt when later items leave its task out" do
      {children, changes} =
        hear([sub(1, %{"objective" => "Check the tests\nall of them", "role" => "tester"})])

      assert [{:started, "run-1:item-1", task}] = changes
      assert task == %{"title" => "Check the tests", "prompt" => "Check the tests\nall of them"}

      assert {_, [{:progress, "run-1:item-1", "Reading"}]} =
               Children.hear(children, sub(2, %{"fallbackText" => "Reading"}), @owner)
    end

    test "without an objective is asked what Muse first says it does" do
      {_, changes} =
        hear([sub(1, %{"role" => "tester"}), sub(2, %{"fallbackText" => "Reading"})])

      assert [
               {:started, key, %{"title" => "tester", "prompt" => ""}},
               {:prompt, key, "Reading"},
               {:progress, key, "Reading"}
             ] = changes
    end

    test "is one child under another item id of the same session" do
      {children, _} = hear([sub(1, %{"childSessionId" => "session-a"})])
      renamed = %{sub(1, %{"childSessionId" => "session-a"}) | "itemId" => "session-a"}

      assert {children, []} = Children.hear(children, renamed, @owner)
      assert map_size(children.live) == 1

      done =
        Map.merge(renamed, %{"revision" => 2, "status" => "completed", "result" => ok("Yes")})

      assert {children, [{:ended, "run-1:item-1", "completed", "Yes"}]} =
               Children.hear(children, done, nil)

      # Under neither id is it heard of again.
      assert {^children, []} = Children.hear(children, sub(9), @owner)
      assert {^children, []} = Children.hear(children, %{renamed | "revision" => 9}, @owner)
    end

    # Found by prop/hal_c2/muse_runtime_prop_test.exs.
    test "that ended is not another child under an item id not seen before" do
      {children, _} =
        hear([sub(1, %{"childSessionId" => "session-a", "status" => "completed"})])

      late = %{sub(2, %{"childSessionId" => "session-a"}) | "itemId" => "session-a"}
      assert Children.hear(children, late, @owner) == {children, []}
    end

    test "is not taken back by an item said again or late" do
      {children, _} = hear([sub(1), sub(3, %{"fallbackText" => "Third"})])
      assert {^children, []} = Children.hear(children, sub(3, %{"fallbackText" => "x"}), @owner)

      assert {^children, []} =
               Children.hear(children, sub(2, %{"status" => "completed"}), @owner)
    end

    test "that Muse first reports between turns is nobody's" do
      assert Children.hear(Children.new(), sub(1), nil) == {Children.new(), []}
    end

    test "of another turn under the same item id is another child" do
      {children, _} = hear([sub(1)])
      other = %{sub(1) | "turnId" => "turn-2"}
      owner = %{@owner | turn: "turn-2"}

      assert {children, [{:started, "run-1:turn-2:item-1", _}]} =
               Children.hear(children, other, owner)

      assert {children, [{:ended, "run-1:item-1", "cancelled", nil}]} =
               Children.turn_over(children, ["turn-1"], "cancelled")

      assert Children.live?(children, other)
      refute Children.live?(children, sub(1))
    end

    test "shows why it failed and what it had answered" do
      failed = %{"status" => "failed", "failureReason" => "No quota", "result" => ok("Half")}
      assert {_, changes} = hear([sub(1, failed)])
      assert {:ended, _, "failed", "No quota\nHalf"} = List.last(changes)

      # What it was doing is no answer.
      done = %{"status" => "completed", "fallbackText" => "Reading"}
      assert {_, changes} = hear([sub(1, done)])
      assert {:ended, _, "completed", nil} = List.last(changes)
    end

    test "whose result is ready has answered" do
      ready = %{"controlStatus" => "resultReady"}
      assert {children, _} = hear([sub(1, ready)])
      assert Children.live?(children)

      assert {children, [{:ended, _, "completed", "Yes"}]} =
               Children.hear(children, sub(2, Map.put(ready, "result", ok("Yes"))), @owner)

      refute Children.live?(children)
    end
  end

  describe "the end of a turn" do
    test "leaves its children running only when it completed" do
      {children, _} = hear([sub(1)])
      assert Children.turn_over(children, ["turn-1"], "completed") == {children, []}
      assert {^children, []} = Children.turn_over(children, ["turn-2"], "failed")

      for status <- ~w(failed cancelled interrupted) do
        assert {over, [{:ended, "run-1:item-1", ^status, nil}]} =
                 Children.turn_over(children, ["turn-1"], status)

        refute Children.live?(over)
      end
    end

    test "ends one in a status Muse is not known to use, with what it answered" do
      {children, changes} = hear([sub(1, %{"status" => "queued", "result" => ok("Maybe")})])
      assert [{:started, _, _}] = changes

      assert {_, [{:ended, _, "interrupted", "Maybe"}]} =
               Children.turn_over(children, ["turn-1"], "completed")

      # Heard to run again, it goes on.
      {children, []} = Children.hear(children, sub(2), @owner)
      assert Children.turn_over(children, ["turn-1"], "completed") == {children, []}
    end

    test "is the host's end for all of them" do
      {children, _} = hear([sub(1), %{sub(1) | "itemId" => "item-2"}])

      assert {children, [{:ended, "run-1:item-1", "failed", nil}, {:ended, "run-1:item-2", _, _}]} =
               Children.settle(children, "failed")

      assert Children.settle(children, "failed") == {children, []}
    end
  end

  describe "a workflow" do
    test "shows its agents as their last attempt stands" do
      agents = [
        %{"childId" => "a", "label" => "Review", "status" => "scheduled"},
        %{"childId" => "b", "status" => "running"}
      ]

      {children, changes} = hear([flow(1, %{"entryId" => "audit", "children" => agents})])

      assert [
               {:started, key, %{"title" => "audit", "prompt" => "audit"}},
               {:agent, key, %{id: "a", title: "Review", status: "pending", result: nil}},
               {:agent, key, %{id: "b", title: "Agent 2", status: "running"}}
             ] = changes

      failed = %{"childId" => "a", "terminal" => "completed", "failureKind" => "badOutput"}
      ended = %{"childId" => "b", "terminal" => "completed", "label" => "Tests"}

      assert {children, changes} =
               Children.hear(children, flow(2, %{"children" => [failed, ended]}), @owner)

      assert [
               {:agent, _, %{id: "a", title: "Review", status: "failed", result: "badOutput"}},
               {:agent, _, %{id: "b", title: "Tests", status: "completed"}}
             ] = changes

      # The same news again is none.
      assert {_, []} =
               Children.hear(children, flow(3, %{"children" => [failed, ended]}), @owner)
    end

    test "answers with its report" do
      done = %{"status" => "completed", "finalSummary" => "All good", "fallbackText" => "Done"}
      assert {_, changes} = hear([flow(1, done)])
      assert {:ended, _, "completed", "All good"} = List.last(changes)
    end
  end

  test "a request's asker is known by any id Muse names it by" do
    agents = [%{"childId" => "agent-a", "status" => "running"}]

    {children, _} =
      hear([
        sub(1, %{"subagentId" => "sub-1", "childSessionId" => "session-1"}),
        %{flow(1, %{"children" => agents}) | "itemId" => "item-2"}
      ])

    for id <- ~w(sub-1 session-1 item-1 agent-a),
        do: assert(Children.asker(children, %{"agentId" => id}) == :live)

    assert Children.asker(children, "agent-a") == :live
    assert Children.asker(children, %{"agentId" => "other"}) == :unknown

    {children, _} = Children.settle(children, "interrupted")
    for id <- ~w(sub-1 agent-a), do: assert(Children.asker(children, id) == :ended)
  end

  defp hear(items) do
    Enum.reduce(items, {Children.new(), []}, fn item, {children, changes} ->
      {children, more} = Children.hear(children, item, @owner)
      {children, changes ++ more}
    end)
  end

  defp sub(revision, fields \\ %{}), do: item("subagent", revision, fields)
  defp flow(revision, fields), do: item("workflow", revision, fields)

  defp item(kind, revision, fields) do
    Map.merge(
      %{
        "kind" => kind,
        "itemId" => "item-1",
        "turnId" => "turn-1",
        "revision" => revision,
        "status" => "inProgress"
      },
      fields
    )
  end

  defp ok(text), do: %{"text" => text}
end
