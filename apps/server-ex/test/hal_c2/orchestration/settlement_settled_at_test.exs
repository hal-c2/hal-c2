defmodule HalC2.Orchestration.SettlementSettledAtTest do
  # Regressions `HalC2.ThreadOrganizationPropTest` found in deciding a settle on a merge.
  use ExUnit.Case, async: true

  alias HalC2.Orchestration.Settlement
  alias HalC2.Projection.JS

  @now JS.epoch_ms("2026-06-01T12:00:00.000Z")
  @minute 60_000
  @rules %{on_merge: true, after_days: nil, keep: false}

  defp at(minutes_ago), do: JS.iso(@now - minutes_ago * @minute)

  defp row(fields, link) do
    Map.merge(
      %{
        "id" => "t1",
        "createdAt" => at(180),
        "status" => "idle",
        "pullRequests" => [
          Map.merge(
            %{"host" => "github.com", "repository" => "acme/demo", "number" => 1},
            link
          )
        ]
      },
      fields
    )
  end

  defp merged(minutes_ago),
    do: %{"state" => "merged", "mergedAt" => at(minutes_ago), "title" => "PR 1"}

  # Upstream #15388: the wake's message and run came after the merge, the user's did not.
  test "an agent's wake after the merge does not undo settling on it" do
    row =
      row(
        %{
          "latestUserAuthoredMessageAt" => at(120),
          "latestUserMessageAt" => at(30),
          "latestRunRequestedAt" => at(30),
          "latestRunCompletedAt" => at(29)
        },
        %{"source" => "manual", "linkedAt" => at(100), "snapshot" => merged(60)}
      )

    assert Settlement.settled_at(row, nil, @now, @rules) == at(29)

    typed = Map.put(row, "latestUserAuthoredMessageAt", at(20))
    assert Settlement.settled_at(typed, nil, @now, @rules) == nil
  end

  # Upstream #18232: linked after it merged, the pull request is a record, not the work.
  test "a pull request linked after it merged does not settle the thread" do
    fields = %{"latestUserAuthoredMessageAt" => at(120), "latestRunCompletedAt" => at(119)}
    record = row(fields, %{"source" => "manual", "linkedAt" => at(10), "snapshot" => merged(60)})
    assert Settlement.settled_at(record, nil, @now, @rules) == nil

    # One the thread opened is its own work, however late it was linked.
    created =
      row(fields, %{"source" => "created", "linkedAt" => at(10), "snapshot" => merged(60)})

    assert Settlement.settled_at(created, nil, @now, @rules) == at(119)
  end
end
