defmodule HalC2.Projection.TimelineTest do
  # Timeline visibility cases.
  use ExUnit.Case, async: true

  alias HalC2.Projection.Timeline

  @run "run:timeline"
  @node "node:timeline"

  defp visible?(item, run_status, attempts, items) do
    index = Timeline.index([%{"id" => @run, "status" => run_status}], attempts, items)
    Timeline.visible?(index, item)
  end

  defp item(type, extra \\ %{}),
    do: Map.merge(%{"type" => type, "runId" => @run, "nodeId" => @node}, extra)

  defp attempt(status, node \\ @node),
    do: %{"runId" => @run, "rootNodeId" => node, "status" => status}

  test "an unpaired interrupt result of a superseded attempt is hidden" do
    result = item("run_interrupt_result")
    refute visible?(result, "running", [attempt("superseded")], [result])
  end

  test "an interrupt result paired with a request stays visible" do
    result = item("run_interrupt_result")

    assert visible?(result, "running", [attempt("superseded")], [
             item("run_interrupt_request"),
             result
           ])
  end

  test "interrupt results of terminal attempts stay visible" do
    result = item("run_interrupt_result")
    assert visible?(result, "interrupted", [attempt("interrupted")], [result])
  end

  test "another attempt being superseded does not hide the result" do
    result = item("run_interrupt_result")

    assert visible?(
             result,
             "interrupted",
             [attempt("superseded", "node:older"), attempt("interrupted")],
             [result]
           )
  end

  test "a queued message disappears once its run is cancelled" do
    queued = item("user_message", %{"inputIntent" => "queued_turn"})
    refute visible?(queued, "cancelled", [], [queued])
    assert visible?(queued, "queued", [], [queued])

    started = item("user_message", %{"inputIntent" => "turn_start"})
    assert visible?(started, "cancelled", [], [started])
  end

  test "a run's messages are shown as the items that show them are" do
    entity = fn kind, id, fields -> {kind, id, Map.put(fields, "id", id)} end
    said = &%{"role" => &1, "runId" => &2}

    shows =
      &Map.merge(%{"type" => "user_message", "runId" => &1, "inputIntent" => &2}, &3 || %{})

    entities = [
      entity.("run", "gone", %{"status" => "rolled_back"}),
      entity.("run", "stopped", %{"status" => "cancelled"}),
      entity.("run", "waiting", %{"status" => "queued"}),
      entity.("message", "asked", said.("user", "gone")),
      entity.("message", "answer", said.("assistant", "gone")),
      # Cancelled in the queue, no item ever showed it.
      entity.("message", "unsent", said.("user", "stopped")),
      entity.("message", "started", said.("user", "stopped")),
      entity.("turn-item", "i1", shows.("stopped", "turn_start", %{"messageId" => "started"})),
      entity.("message", "from-queue", said.("user", "stopped")),
      entity.("turn-item", "turn-item:user:from-queue", shows.("stopped", "queued_turn", nil)),
      entity.("message", "cut-off", said.("assistant", "stopped")),
      # Its agent cancelled it, having started it.
      entity.("run", "gave-up", %{"status" => "cancelled", "startedAt" => "2026-01-01"}),
      entity.("message", "sent", said.("user", "gave-up")),
      entity.("turn-item", "turn-item:user:sent", shows.("gave-up", "queued_turn", nil)),
      entity.("message", "next", said.("user", "waiting")),
      entity.("message", "elsewhere", said.("user", nil))
    ]

    state =
      for {{kind, id, entity}, seq} <- Enum.with_index(entities, 1),
          reduce: HalC2.StreamState.new() do
        state ->
          event = %{seq: seq, kind: kind, entity: id, patch: %{"s" => entity}, at: 0}
          HalC2.StreamState.apply_event(state, event)
      end

    assert Timeline.visible_messages(state, ["gone", "stopped", "gave-up", "waiting"]) == %{
             "asked" => false,
             "answer" => false,
             "unsent" => false,
             "started" => true,
             "from-queue" => false,
             "cut-off" => true,
             "sent" => true,
             "next" => true
           }

    assert Timeline.visible_messages(state, []) == %{}

    assert Enum.map(
             ["rolled_back", "cancelled", "completed"],
             &Timeline.hides?(%{"status" => &1})
           ) ==
             [true, true, false]

    refute Timeline.hides?(nil)
  end

  test "items of a rolled-back run are hidden; items without a run are not" do
    refute visible?(item("assistant_message"), "rolled_back", [], [])
    assert visible?(item("assistant_message", %{"runId" => :null}), "rolled_back", [], [])
  end
end
