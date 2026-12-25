defmodule HalC2.Orchestration.SettlementSettledAtTest do
  # Regressions `HalC2.ThreadOrganizationPropTest` found in deciding a settle on a merge
  # or a close.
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

  # Upstream #16674: days snoozed are not days the thread sat forgotten.
  test "inactivity is counted from the thread's last wake" do
    day = 24 * 60
    quiet = Map.delete(row(%{"latestUserMessageAt" => at(5 * day)}, %{}), "pullRequests")
    rules = %{on_merge: false, after_days: 1, keep: false}
    settled_at = &Settlement.settled_at(Map.merge(quiet, &1), nil, @now, rules)

    assert settled_at.(%{}) == at(5 * day)

    for field <- ~w(lastSnoozeWakeAt snoozedUntil) do
      assert settled_at.(%{field => at(day - 1)}) == nil, field
      assert settled_at.(%{field => at(day + 1)}) == at(day + 1), field
      # A wake before the thread's last activity says nothing.
      assert settled_at.(%{field => at(9 * day)}) == at(5 * day), field
    end
  end

  test "a wake after the merge does not undo settling on it" do
    row =
      row(
        %{"latestUserAuthoredMessageAt" => at(120), "lastSnoozeWakeAt" => at(10)},
        %{"source" => "created", "linkedAt" => at(100), "snapshot" => merged(60)}
      )

    assert Settlement.settled_at(row, nil, @now, @rules) == at(180)
  end

  # Upstream #26395: a close the thread's agent has not been told of yet is not the end
  # of its work; the wake tells it first, and the thread settles once it has heard.
  test "a close the agent has not heard of holds the thread while wakes are on" do
    fields = %{"latestUserAuthoredMessageAt" => at(120), "latestRunCompletedAt" => at(119)}
    closed = %{"state" => "closed", "closedAt" => at(60), "checksState" => "pending"}
    open = %{"state" => "open", "checksState" => "pending"}
    link = %{"source" => "created", "linkedAt" => at(100), "snapshot" => closed}

    untold = row(fields, Map.put(link, "heard", HalC2.PullRequests.Wakes.baseline(open)))
    wakes = Map.put(@rules, :wakes, true)
    assert Settlement.settled_at(untold, nil, @now, wakes) == nil

    # Without wakes nobody would tell it, and a close it has heard of settles.
    assert Settlement.settled_at(untold, nil, @now, @rules) == at(119)
    heard = row(fields, Map.put(link, "heard", HalC2.PullRequests.Wakes.baseline(closed)))
    assert Settlement.settled_at(heard, nil, @now, wakes) == at(119)

    # A merge settles whether or not it was heard, its checks pending or not.
    merged = %{"state" => "merged", "mergedAt" => at(60), "checksState" => "pending"}
    told_open = Map.put(link, "heard", HalC2.PullRequests.Wakes.baseline(open))
    merge = row(fields, Map.put(told_open, "snapshot", merged))
    assert Settlement.settled_at(merge, nil, @now, wakes) == at(119)
  end
end
