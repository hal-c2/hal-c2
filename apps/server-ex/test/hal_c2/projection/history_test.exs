defmodule HalC2.Projection.HistoryTest do
  use ExUnit.Case, async: true

  alias HalC2.Projection.History
  alias HalC2.StreamState

  # Required fields of `OrchestrationV2ContextHandoff` and the plan schemas in
  # packages/contracts/src/orchestrationV2.ts: a compacted row must still decode.
  @handoff ~w(id status targetRunId fromProviderThreadIds toProviderThreadId
              coveredRunOrdinals strategy summaryMessageId summaryText
              createdByProviderInstanceId)

  defp state(rows) do
    rows
    |> Enum.reduce(StreamState.new(), fn {kind, id, entity}, state ->
      StreamState.apply_event(state, %{
        seq: state.seq + 1,
        kind: kind,
        entity: id,
        patch: %{"s" => entity},
        at: 0
      })
    end)
  end

  defp row(snapshot, id), do: hd(for [_, ^id, entity] <- snapshot["rows"], do: entity)

  defp handoff(status) do
    base = for key <- @handoff, into: %{}, do: {key, "x"}
    Map.merge(base, %{"id" => "h-#{status}", "status" => status, "history" => [%{}]})
  end

  test "a finished plan and handoff keep their contract fields, blank their text" do
    plan = %{
      "id" => "plan-1",
      "nodeId" => "n",
      "kind" => "proposed_plan",
      "status" => "completed",
      "markdown" => "# text"
    }

    snapshot =
      History.snapshot(
        state([{"plan", "plan-1", plan}, {"context-handoff", "h-failed", handoff("failed")}])
      )

    compact = row(snapshot, "plan-1")
    assert compact["nodeId"] == "n"
    assert compact["markdown"] == ""
    assert compact["detailInTurnItem"] == true
    refute Map.has_key?(compact, "detailInTimeline")

    done = row(snapshot, "h-failed")
    for key <- @handoff -- ["summaryText"], do: assert(Map.has_key?(done, key), key)
    assert done["summaryText"] == ""
    assert done["detailInTurnItem"] == true
    refute Map.has_key?(done, "runId")
  end

  test "a ready handoff is not compacted" do
    snapshot = History.snapshot(state([{"context-handoff", "h-ready", handoff("ready")}]))
    refute Map.has_key?(row(snapshot, "h-ready"), "detailInTurnItem")
  end

  test "rows with no run mark the history as runless" do
    item = %{"id" => "i-1", "runId" => nil, "type" => "reasoning"}
    assert History.snapshot(state([{"turn-item", "i-1", item}]))["runlessHistory"] == true
    assert History.snapshot(state([]))["runlessHistory"] == false
  end

  defp run(n, items) do
    run = %{
      "id" => "run-#{n}",
      "ordinal" => n,
      "status" => "completed",
      "userMessageId" => "m-#{n}"
    }

    [{"run", run["id"], run}] ++
      for i <- 1..items do
        item = %{
          "id" => "i-#{n}-#{i}",
          "runId" => run["id"],
          "type" => "reasoning",
          "ordinal" => i
        }

        {"turn-item", item["id"], item}
      end
  end

  defp item_ids(page), do: for(["turn-item", id, _] <- page["rows"], do: id)

  test "a turn longer than 500 rows is paged within itself, newest first" do
    state = state(run(1, 900))
    snapshot = History.snapshot(state)
    ids = item_ids(snapshot)
    assert length(ids) <= 75
    assert List.last(ids) == "i-1-900"
    assert is_binary(snapshot["cursor"])

    {:ok, page} = History.page(state, snapshot["cursor"])
    page_ids = item_ids(page)
    assert length(page_ids) <= 75
    assert List.last(page_ids) == List.first(ids) |> then(&"i-1-#{item_n(&1) - 1}")
    assert MapSet.disjoint?(MapSet.new(ids), MapSet.new(page_ids))
  end

  defp sent(id, run, at, fields \\ %{}) do
    message =
      Map.merge(%{"id" => id, "runId" => run, "role" => "user", "createdAt" => at}, fields)

    item = %{"id" => "turn-item:user:#{id}", "runId" => run, "type" => "user_message"}
    [{"message", id, message}, {"turn-item", item["id"], item}]
  end

  defp message_ids(page), do: for(["message", id, _] <- page["rows"], do: id)

  test "a turn that ran many tools opens with the message that started it" do
    [run | items] = run(1, 600)
    state = state([run] ++ sent("m-1", "run-1", "2026-01-01T00:00:00Z") ++ items)
    snapshot = History.snapshot(state)

    assert message_ids(snapshot) == ["m-1"]
    assert ["turn-item:user:m-1" | work] = item_ids(snapshot)
    assert length(work) == 75
    assert List.last(work) == "i-1-600"

    # The extra rows do not move the cursor: the next slice ends right before the first.
    {:ok, page} = History.page(state, snapshot["cursor"])
    assert List.last(item_ids(page)) == "i-1-525"
  end

  test "a long turn the user steered opens with what they wrote last" do
    [run | items] = run(1, 600)
    {early, late} = Enum.split(items, 100)
    started = sent("m-1", "run-1", "2026-01-01T00:00:00Z")
    steer = sent("a-steer", "run-1", "2026-01-01T00:05:00Z")

    # A subagent's result the MC wrote for the agent is not the user's message.
    note =
      sent("z-note", "run-1", "2026-01-01T00:06:00Z", %{"notification" => %{"summary" => "ok"}})

    state = state([run] ++ started ++ early ++ steer ++ note ++ late)
    assert message_ids(History.snapshot(state)) == ["a-steer"]
  end

  test "a long turn no user started still opens with the user's last message" do
    [{"run", id, run} | items] = run(2, 600)
    auto = [{"run", id, Map.delete(run, "userMessageId")} | items]
    before = run(1, 3) ++ sent("m-1", "run-1", "2026-01-01T00:00:00Z")
    snapshot = History.snapshot(state(before ++ auto))
    assert message_ids(snapshot) == ["m-1"]
    # The turn it started is not half loaded for it.
    refute "i-1-1" in item_ids(snapshot)
  end

  test "a page that holds a message of the user's gains no rows" do
    rows = run(1, 3) ++ sent("m-1", "run-1", "2026-01-01T00:00:00Z")
    snapshot = History.snapshot(state(rows))
    assert length(snapshot["rows"]) == length(rows)
  end

  test "an ordinary turn of 400 rows stays whole" do
    snapshot = History.snapshot(state(run(1, 400)))
    assert length(item_ids(snapshot)) == 400
    assert snapshot["cursor"] == nil
  end

  test "history with no runs is paged by rows, at least one however large" do
    big = %{
      "id" => "big",
      "runId" => nil,
      "type" => "reasoning",
      "text" => String.duplicate("x", 1_200_000)
    }

    rows =
      for i <- 1..200 do
        item = %{"id" => "r-#{i}", "runId" => nil, "type" => "reasoning", "ordinal" => i}
        {"turn-item", item["id"], item}
      end ++ [{"turn-item", "big", big}]

    state = state(rows)
    snapshot = History.snapshot(state)
    ids = item_ids(snapshot)
    assert ids == ["big"]
    assert is_binary(snapshot["cursor"])

    {:ok, page} = History.page(state, snapshot["cursor"])
    assert length(item_ids(page)) == 75
    assert List.last(item_ids(page)) == "r-200"
  end

  test "a pending question older than the newest turns is carried with its item" do
    request = %{
      "id" => "req-1",
      "nodeId" => "node-q",
      "kind" => "user_input",
      "status" => "pending"
    }

    node = %{"id" => "node-q", "runId" => "run-1", "runtimeRequestId" => "req-1"}

    item = %{
      "id" => "q-1",
      "runId" => "run-1",
      "type" => "user_input_request",
      "requestId" => "req-1",
      "questions" => [%{"id" => "a"}]
    }

    rows =
      run(1, 1) ++
        [
          {"runtime-request", "req-1", request},
          {"node", "node-q", node},
          {"turn-item", "q-1", item}
        ] ++
        Enum.flat_map(2..30, &run(&1, 1))

    snapshot = History.snapshot(state(rows))
    assert row(snapshot, "q-1")["questions"] == [%{"id" => "a"}]
    assert row(snapshot, "node-q")

    resolved = Map.put(request, "status", "resolved")

    snapshot =
      History.snapshot(
        state([{"runtime-request", "req-1", resolved} | rows] |> Enum.uniq_by(&elem(&1, 1)))
      )

    refute Enum.any?(snapshot["rows"], &match?(["turn-item", "q-1", _], &1))
  end

  # A run as the MC names it (`Entities.new_id("run")`): the id itself holds a colon.
  defp real_run(n, items) do
    id = "run:11111111-2222-4333-8444-#{String.pad_leading(Integer.to_string(n), 12, "0")}"
    run = %{"id" => id, "ordinal" => n, "status" => "completed", "userMessageId" => "m-#{n}"}

    [{"run", id, run}] ++
      for i <- 1..items do
        item = %{"id" => "i-#{n}-#{i}", "runId" => id, "type" => "reasoning", "ordinal" => i}
        {"turn-item", item["id"], item}
      end
  end

  test "a cursor naming a real run id round-trips" do
    state = state(Enum.flat_map(1..12, &real_run(&1, 1)))
    snapshot = History.snapshot(state)
    assert is_binary(snapshot["cursor"])

    {:ok, page} = History.page(state, snapshot["cursor"])
    assert Enum.sort(item_ids(page)) == ["i-1-1", "i-2-1"]
    assert page["cursor"] == nil
  end

  test "an intra-run cursor naming a real run id round-trips" do
    state = state(real_run(1, 900))
    snapshot = History.snapshot(state)
    assert is_binary(snapshot["cursor"])
    assert {:ok, page} = History.page(state, snapshot["cursor"])
    assert length(item_ids(page)) <= 75
  end

  test "a pending request whose node is gone is carried beside one whose node resolves" do
    request = fn id, node ->
      {"runtime-request", id,
       %{"id" => id, "nodeId" => node, "kind" => "user_input", "status" => "pending"}}
    end

    node = %{"id" => "node-q", "runId" => "run-1", "runtimeRequestId" => "req-1"}

    item = %{
      "id" => "q-1",
      "runId" => "run-1",
      "type" => "user_input_request",
      "requestId" => "req-1",
      "questions" => [%{"id" => "a"}]
    }

    # Its node is gone and its item belongs to no run the snapshot takes: only the
    # item named after its node (`node:approval:x` -> `turn-item:approval:x`) finds it.
    orphan = %{
      "id" => "turn-item:approval:x",
      "runId" => nil,
      "type" => "user_input_request",
      "requestId" => "req-2",
      "questions" => [%{"id" => "b"}]
    }

    rows =
      run(1, 1) ++
        [
          request.("req-1", "node-q"),
          request.("req-2", "node:approval:x"),
          {"node", "node-q", node},
          {"turn-item", "q-1", item},
          {"turn-item", orphan["id"], orphan}
        ] ++
        Enum.flat_map(2..30, &run(&1, 1))

    snapshot = History.snapshot(state(rows))
    assert row(snapshot, "q-1")["questions"] == [%{"id" => "a"}]
    assert row(snapshot, "turn-item:approval:x")["questions"] == [%{"id" => "b"}]
  end

  defp item_n("i-1-" <> n), do: String.to_integer(n)

  test "overBudget measures what is sent, not the history the wire drops" do
    big = Map.put(handoff("ready"), "history", [%{"text" => String.duplicate("x", 1_200_000)}])
    snapshot = History.snapshot(state([{"context-handoff", "h-ready", big}]))
    assert snapshot["overBudget"] == false
    refute Map.has_key?(row(snapshot, "h-ready"), "history")
  end
end
