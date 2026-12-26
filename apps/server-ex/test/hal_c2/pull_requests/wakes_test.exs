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

  # Upstream #23863: a GitHub head with no check 15 minutes on (`noChecks`, which the
  # sync works out) wakes the thread once for that head.
  describe "a head with no checks" do
    defp no_checks(head),
      do:
        snapshot(%{
          "checksState" => nil,
          "mergeQueueRemoval" => nil,
          "headSha" => head,
          "noChecks" => head
        })

    test "is news once per head" do
      heard = heard(%{"checksState" => nil, "noChecksHead" => nil})
      assert Wakes.changes(heard, no_checks("h1")) == [:no_checks]

      told = Wakes.advance(heard, no_checks("h1"), [:no_checks])
      assert told["noChecksHead"] == "h1"
      assert Wakes.changes(told, no_checks("h1")) == []
      assert Wakes.event(:no_checks) == "checks"

      # A read while the next head's wait runs keeps what was heard; past its own
      # deadline that head is news.
      waiting = Map.merge(no_checks("h2"), %{"noChecks" => nil})
      assert Wakes.changes(told, waiting) == []
      assert Wakes.advance(told, waiting, [])["noChecksHead"] == "h1"
      assert Wakes.changes(told, no_checks("h2")) == [:no_checks]
    end

    test "is not news on a first read, nor to a link heard before snapshots carried it" do
      assert Wakes.changes(Wakes.baseline(no_checks("h1")), no_checks("h1")) == []
      assert Wakes.changes(heard(), no_checks("h1")) == []
      assert Wakes.advance(heard(), no_checks("h1"), [])["noChecksHead"] == "h1"
      refute Map.has_key?(Wakes.advance(heard(), snapshot(), []), "noChecksHead")
    end

    test "the wake says none reported, never that they passed" do
      link = %{
        "host" => "github.com",
        "repository" => "acme/app",
        "number" => 12,
        "url" => "https://github.com/acme/app/pull/12",
        "snapshot" => no_checks("0123456789abcdef")
      }

      wake = Wakes.wake("t1", [{link, [:no_checks]}])

      assert wake["text"] =~
               "No checks have reported on its latest commit (0123456789ab) for over 15 minutes."

      refute wake["text"] =~ ~r/checks pass/i
      assert wake["notification"]["outcome"] == "updated"
      assert wake["notification"]["summary"] == "acme/app#12: no checks reported"
    end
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

  # Review of hal-c2#3206: an Azure DevOps pull request woke with `gh` commands, which
  # cannot read it.
  test "an Azure DevOps pull request wakes with az reads of its own organization" do
    link = %{
      "host" => "dev.azure.com",
      "repository" => "acme/shop/_git/shop",
      "number" => 42,
      "url" => "https://dev.azure.com/acme/shop/_git/shop/pullrequest/42",
      "snapshot" => %{
        "failedChecks" => [
          %{"name" => "CI", "url" => "https://dev.azure.com/acme/shop/_build/results?buildId=9"}
        ]
      }
    }

    text = Wakes.wake("t1", [{link, [:checks_failing, :closed]}])["text"]

    assert text =~
             "Checks are failing. Failing checks: CI (https://dev.azure.com/acme/shop/_build/results?buildId=9)."

    assert text =~ "- It was abandoned."
    assert text =~ "Its page https://dev.azure.com/acme/shop/_git/shop/pullrequest/42 shows them."
    assert text =~ "`az repos pr show --id 42 --org https://dev.azure.com/acme`"
    assert text =~ "`az repos pr policy list --id 42 --org https://dev.azure.com/acme`"
    assert text =~ "project=shop repositoryId=shop pullRequestId=42"
    refute text =~ "gh "
  end

  # Review of hal-c2#3475: a GitLab merge request woke with `gh` commands, which cannot
  # read it.
  test "a GitLab merge request wakes with glab reads of its own host" do
    link = %{
      "host" => "gitlab.com",
      "repository" => "acme/app",
      "number" => 12,
      "url" => "https://gitlab.com/acme/app/-/merge_requests/12",
      "snapshot" => %{
        "failedChecks" => [
          %{"name" => "test / lint", "url" => "https://gitlab.com/acme/app/-/jobs/2"}
        ]
      }
    }

    text = Wakes.wake("t1", [{link, [:checks_failing, :closed]}])["text"]

    assert text =~ "Merge request acme/app!12 https://gitlab.com/acme/app/-/merge_requests/12"

    assert text =~
             "Checks are failing. Failing checks: test / lint (https://gitlab.com/acme/app/-/jobs/2)."

    assert text =~ "- It was closed without merging."
    assert text =~ "`glab mr view 12 -R acme/app`"
    assert text =~ "`glab api projects/acme%2Fapp/merge_requests/12/discussions`"
    assert text =~ "`glab api projects/acme%2Fapp/merge_requests/12/notes`"
    assert text =~ "`glab api projects/acme%2Fapp/merge_requests/12/pipelines`"
    refute text =~ "gh "

    # A self-managed GitLab, known by its link, is named to glab.
    link = %{
      link
      | "host" => "git.corp.example",
        "repository" => "team/sub/app",
        "url" => "https://git.corp.example/team/sub/app/-/merge_requests/12"
    }

    text = Wakes.wake("t1", [{link, [:merged]}])["text"]
    assert text =~ "Merge request team/sub/app!12 https://git.corp.example/"
    assert text =~ "`GITLAB_HOST=git.corp.example glab mr view 12 -R team/sub/app`"

    assert text =~
             "`GITLAB_HOST=git.corp.example glab api projects/team%2Fsub%2Fapp/merge_requests/12/discussions`"

    text = Wakes.wake("t1", [{%{link | "host" => "2001:db8::1"}, [:merged]}])["text"]
    assert text =~ "`GITLAB_HOST=[2001:db8::1] glab mr view 12 -R team/sub/app`"

    refute text =~ "gh "
  end

  test "a Bitbucket pull request wakes with reads of Bitbucket's API" do
    link = %{
      "host" => "bitbucket.org",
      "repository" => "acme/shop",
      "number" => 5,
      "url" => "https://bitbucket.org/acme/shop/pull-requests/5"
    }

    text = Wakes.wake("t1", [{link, [:merged]}])["text"]
    pull = "https://api.bitbucket.org/2.0/repositories/acme/shop/pullrequests/5"

    assert text =~ "- It was merged."
    assert text =~ "Its page https://bitbucket.org/acme/shop/pull-requests/5 shows them."
    assert text =~ "`#{pull}/comments`"
    assert text =~ "`#{pull}/statuses`"
    refute text =~ "gh "
  end

  # Upstream #29633: a snippet cut by UTF-16 units split an emoji's surrogate pair, and
  # the provider's JSON parser refused the wake. The cut counts graphemes.
  describe "excerpt/1" do
    test "a long body is cut to 200 graphemes, ending on a whole one" do
      for tail <- ["👨‍👩‍👧", "🇮🇸", "é", "e\u0301"] do
        body = String.duplicate("x", 196) <> tail <> " and the rest"
        excerpt = Wakes.excerpt(body)

        assert String.valid?(excerpt)
        assert String.length(excerpt) == 200
        assert excerpt == String.duplicate("x", 196) <> tail <> "..."
      end
    end

    test "a short body is kept whole, its whitespace and HTML comments folded away" do
      assert Wakes.excerpt("  Looks\n\n good <!-- hidden\nnote -->  to me 👍 ") ==
               "Looks good to me 👍"

      assert Wakes.excerpt(String.duplicate("🙂", 200)) == String.duplicate("🙂", 200)
    end

    # Upstream #37032: a review bot's leading badge used up the quote.
    test "the quote is the prose without its HTML tags, code and type arguments as written" do
      for {body, quoted} <- [
            {~s(<a href="https://app.coderabbit.ai/change-stack/o/r/pull/1?cs_source=review_comment"><picture><source media="\(prefers-color-scheme: dark\)" srcset="https://coderabbit.ai/badge-dark.svg"><img alt="Severity > `Minor`" src="https://coderabbit.ai/badge.svg"></picture></a>\r\n\r\n_⚠️ Potential issue_ | _🟠 Major_\r\n\r\n**Guard the empty list.**),
             "_⚠️ Potential issue_ | _🟠 Major_ **Guard the empty list.**"},
            {"<!-- state -->\n<details>\n<summary>Why</summary>\n\n<p>Guard this</p>, then <br/>retry.\n</details>",
             "Why Guard this , then retry."},
            {"Return Promise<void>, not Promise<A> or Vec<code>.",
             "Return Promise<void>, not Promise<A> or Vec<code>."},
            {"Replace `<div>` with ``<span>``:\n~~~html\n<p>Done</p>\n~~~\r\nor\r\n```html\r\n<b>Done</b>\r\n```",
             "Replace `<div>` with ``<span>``: ~~~html <p>Done</p> ~~~ or ```html <b>Done</b> ```"},
            {"Use this replacement:\n\n    <div>\n      <span>Ready</span>\n    </div>\n\nKeep the <b>wrapper</b>.",
             "Use this replacement: <div> <span>Ready</span> </div> Keep the wrapper ."},
            {"<div>\n    <span>Ready</span>\n</div>", "Ready"}
          ] do
        assert Wakes.excerpt(body) == quoted
      end
    end

    test "a badge longer than the quote is dropped before the cut" do
      badge = ~s(<img src="https://example.com/#{String.duplicate("b", 300)}.svg">)

      assert Wakes.excerpt(badge <> "\n\nUse `Promise<void>` here.") ==
               "Use `Promise<void>` here."
    end

    test "nothing to quote is nil" do
      for body <- [nil, "", "   ", "<!-- only a template -->", <<0xFF, 0xFE>>],
          do: assert(Wakes.excerpt(body) == nil)
    end
  end

  test "a comment or review wake quotes its excerpt, and one without says as before" do
    link = %{
      "host" => "github.com",
      "repository" => "acme/app",
      "number" => 12,
      "url" => "https://github.com/acme/app/pull/12"
    }

    comment = %{"kind" => "comment", "author" => "ann", "excerpt" => "Rename this 🙂"}
    review = %{"kind" => "review", "author" => "bo", "state" => "CHANGES_REQUESTED"}

    wake = Wakes.wake("t1", [{link, [{:activity, comment}, {:activity, review}]}])

    assert wake["text"] =~ ~s(- New comment from ann. "Rename this 🙂")
    assert wake["text"] =~ "- New review from bo (CHANGES REQUESTED).\n"
  end
end
