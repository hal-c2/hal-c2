defmodule HalC2.PullRequests.WakesTest do
  @moduledoc """
  `HalC2.PullRequests.Wakes.changes/3` and `advance/3` for the merge queue: a
  removal the thread has not heard of is news, old history and a pull request
  that merged anyway are not.
  """

  use ExUnit.Case, async: true

  alias HalC2.PullRequests.Wakes

  @at "2030-01-01T00:00:10Z"
  @later "2030-01-01T00:00:20Z"

  defp snapshot(extra \\ %{}) do
    Map.merge(
      %{
        "state" => "open",
        "checksState" => "passing",
        "mergeability" => "mergeable",
        "mergeQueue" => nil,
        "mergeQueueRemoval" => %{"at" => @at, "reason" => "failed_checks"}
      },
      extra
    )
  end

  defp heard(extra \\ %{}),
    do:
      Map.merge(
        %{
          "state" => "open",
          "checksState" => "passing",
          "mergeability" => "mergeable",
          "checksFailed" => false,
          "mergeQueueRemovalAt" => nil
        },
        extra
      )

  test "a removal newer than what the thread heard is news, with its reason" do
    assert Wakes.changes(heard(), snapshot()) == [{:left_merge_queue, "failed_checks"}]
  end

  test "advance remembers the removal, so the same snapshot is not news again" do
    changes = Wakes.changes(heard(), snapshot())
    next = Wakes.advance(heard(), snapshot(), changes)
    assert next["mergeQueueRemovalAt"] == @at
    assert Wakes.changes(next, snapshot()) == []
  end

  test "a newer removal after one already heard is news again" do
    heard = heard(%{"mergeQueueRemovalAt" => @at})
    snapshot = snapshot(%{"mergeQueueRemoval" => %{"at" => @later, "reason" => "failed_checks"}})
    assert Wakes.changes(heard, snapshot) == [{:left_merge_queue, "failed_checks"}]
  end

  test "a link synced before snapshots carried removals is not woken for old history" do
    heard_without_marker = Map.delete(heard(), "mergeQueueRemovalAt")
    assert Wakes.changes(heard_without_marker, snapshot()) == []

    # But that snapshot becomes the baseline for any later removal.
    next = Wakes.advance(heard_without_marker, snapshot(), [])
    assert next["mergeQueueRemovalAt"] == @at
    later = snapshot(%{"mergeQueueRemoval" => %{"at" => @later, "reason" => "failed_checks"}})
    assert Wakes.changes(next, later) == [{:left_merge_queue, "failed_checks"}]
  end

  test "a first snapshot is a baseline: a removal already there is not news" do
    baseline = Wakes.baseline(snapshot())
    assert baseline["mergeQueueRemovalAt"] == @at
    assert Wakes.changes(baseline, snapshot()) == []
  end

  test "a snapshot with no removal carries the marker forward as nothing heard" do
    next = Wakes.advance(heard(), snapshot(%{"mergeQueueRemoval" => nil}), [])
    assert Map.has_key?(next, "mergeQueueRemovalAt")
    assert next["mergeQueueRemovalAt"] == nil
    assert Wakes.changes(next, snapshot(%{"mergeQueueRemoval" => nil})) == []
  end

  test "a snapshot that does not say keeps what was heard" do
    heard = heard(%{"mergeQueueRemovalAt" => @at})
    next = Wakes.advance(heard, Map.delete(snapshot(), "mergeQueueRemoval"), [])
    assert next["mergeQueueRemovalAt"] == @at
  end

  test "a removal whose pull request then merged does not wake as a failure" do
    changes = Wakes.changes(heard(), snapshot(%{"state" => "merged"}))
    assert changes == [:merged]
  end

  test "a removal whose pull request then closed is told as a close, not a queue failure" do
    assert Wakes.changes(heard(), snapshot(%{"state" => "closed"})) == [:closed]
  end

  test "entering the queue is not news" do
    snapshot =
      snapshot(%{
        "mergeQueue" => %{"state" => "queued", "position" => 1},
        "mergeQueueRemoval" => nil
      })

    assert Wakes.changes(heard(), snapshot) == []
  end

  test "the wake says why it left and how to see the queue's run, and counts as failed" do
    link = %{
      "host" => "github.com",
      "repository" => "acme/app",
      "number" => 12,
      "url" => "https://github.com/acme/app/pull/12",
      "snapshot" => %{"baseBranch" => "main"}
    }

    wake = Wakes.wake("t1", [{link, [{:left_merge_queue, "failed_checks"}]}])

    assert wake["text"] =~ "It left the merge queue: its checks failed there."
    assert wake["text"] =~ "gh run list --repo acme/app --event merge_group --limit 100"
    assert wake["text"] =~ ~s|startswith("gh-readonly-queue/main/pr-12-")|
    assert wake["notification"]["outcome"] == "failed"
    assert wake["notification"]["summary"] == "acme/app#12: left merge queue"
  end

  # Comment activity is stamped when it last changed (an edit counts), but a
  # link heard under the creation-time stamp is first re-baselined — and only
  # by a snapshot that carries the new stamp. Hearing a pre-upgrade snapshot
  # (as a boot check does, before the first sync) must not re-baseline it:
  # an edit from before the upgrade is then not woken for, and a later edit is.
  test "a link heard before comment edits were stamped is not woken for an old edit" do
    comment = %{"at" => @at, "author" => "owner-1", "kind" => "comment", "state" => nil}

    stamped = fn _old, at ->
      activity = %{comment | "at" => at}

      snapshot(%{
        "mergeQueueRemoval" => nil,
        "commentStamp" => "edited",
        "activity" => activity,
        "activities" => [activity],
        "ownActivity" => nil,
        "ownActivities" => []
      })
    end

    old =
      snapshot(%{
        "mergeQueueRemoval" => nil,
        "activity" => comment,
        "activities" => [comment],
        "ownActivity" => nil,
        "ownActivities" => []
      })

    before =
      heard(%{
        "activityAt" => @at,
        "reviewActivityAt" => @at,
        "commentActivityAt" => @at
      })

    link = %{"snapshot" => old, "heard" => before}
    assert {_quiet, [told], []} = Wakes.hear([link], false, true)
    refute Map.has_key?(told["heard"], "commentEditAt")

    edited = stamped.(old, @later)
    assert {_quiet, [told], []} = Wakes.hear([%{told | "snapshot" => edited}], false, true)
    assert told["heard"]["commentActivityAt"] == @later
    assert Map.has_key?(told["heard"], "commentEditAt")

    edited_again = stamped.(old, "2030-01-01T00:00:30Z")

    assert {_quiet, _told, [{_link, [{:activity, %{"kind" => "comment"}}]}]} =
             Wakes.hear([%{told | "snapshot" => edited_again}], false, true)
  end

  test "the wake names the failed checks and where its reviews stand, from the snapshot" do
    link = %{
      "host" => "github.com",
      "repository" => "acme/app",
      "number" => 12,
      "url" => "https://github.com/acme/app/pull/12",
      "snapshot" => %{
        "baseBranch" => "main",
        "reviewDecision" => "changes-requested",
        "failedChecks" => [
          %{"name" => "ci/test", "url" => "https://github.com/acme/app/actions/runs/42"},
          %{"name" => "ci/lint", "url" => nil}
        ]
      }
    }

    wake = Wakes.wake("t1", [{link, [:checks_failing]}])

    assert wake["text"] =~
             "Checks are failing. Failing checks: ci/test (https://github.com/acme/app/actions/runs/42), ci/lint."

    assert wake["text"] =~ "Review: changes requested."
  end

  test "a snapshot that names no failed checks or review state wakes as before" do
    link = %{
      "host" => "github.com",
      "repository" => "acme/app",
      "number" => 12,
      "url" => "https://github.com/acme/app/pull/12",
      "snapshot" => %{"baseBranch" => "main"}
    }

    wake = Wakes.wake("t1", [{link, [:checks_failing]}])

    assert wake["text"] =~ "Checks are failing. See which with `gh pr checks"
    refute wake["text"] =~ "Review:"
  end

  test "a removal for another reason reads sensibly and is not a failure" do
    link = %{
      "host" => "github.com",
      "repository" => "acme/app",
      "number" => 12,
      "url" => "https://github.com/acme/app/pull/12",
      "snapshot" => %{"baseBranch" => "main"}
    }

    wake = Wakes.wake("t1", [{link, [{:left_merge_queue, "dequeued_by_user"}]}])

    assert wake["text"] =~ "It left the merge queue (dequeued by user)."
    assert wake["notification"]["outcome"] == "updated"
  end
end
