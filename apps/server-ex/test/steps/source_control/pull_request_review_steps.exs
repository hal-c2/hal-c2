defmodule HalC2.Steps.SourceControl.PullRequestReview do
  @moduledoc """
  Steps for `features/source-control/pull-request-review.feature`. GitHub is the fake
  `gh` (`HalC2.Steps.SourceControl.Shared.open_pull_request/3` for the pull request
  itself); `context.review` holds its conversation (`pr view` and the review-thread
  read) and `context.viewed` the files the user marked viewed, answered afresh on
  each change. A write is checked as the call the MC made to GitHub.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.Mc.World

  @me "monalisa"
  @base "1111111111111111111111111111111111111111"
  @commits [
    "c0ffee0000000000000000000000000000000001",
    "c0ffee0000000000000000000000000000000002"
  ]
  @check_runs %{
    "pending" => %{"status" => "IN_PROGRESS"},
    "action-required" => %{"status" => "COMPLETED", "conclusion" => "ACTION_REQUIRED"},
    "success" => %{"status" => "COMPLETED", "conclusion" => "SUCCESS"},
    "failure" => %{"status" => "COMPLETED", "conclusion" => "FAILURE"},
    "skipped" => %{"status" => "COMPLETED", "conclusion" => "SKIPPED"},
    "neutral" => %{"status" => "COMPLETED", "conclusion" => "NEUTRAL"},
    "cancelled" => %{"status" => "COMPLETED", "conclusion" => "CANCELLED"}
  }

  step "the open pull request {int} by {string}", %{args: [number, author]} = context do
    context
    |> Shared.open_pull_request(number, %{
      "author" => %{"login" => author, "avatarUrl" => nil},
      "labels" => %{"nodes" => [%{"name" => "bug", "color" => "d73a4a"}]},
      "reviewRequests" => %{"nodes" => [%{"requestedReviewer" => %{"login" => "hubot"}}]},
      "baseRef" => %{"compare" => %{"behindBy" => 2}}
    })
    |> Map.merge(%{
      review: %{threads: [thread("T1", "src/cart.ts", 12)], reactions: []},
      viewed: %{}
    })
    |> answer_review()
    |> World.cli_rules([
      %{"args" => ["pr comment #{number}"], "stdout" => ""},
      %{"args" => ["--method POST", "pulls/#{number}/reviews"], "stdout" => "{}"},
      %{
        "args" => ["api graphql"],
        "stdin" => ["addPullRequestReviewThreadReply"],
        "stdout" => ok()
      },
      %{
        "args" => ["api graphql"],
        "stdin" => ["ReviewThread(input: { threadId"],
        "stdout" => ok()
      },
      %{"args" => ["api graphql"], "stdin" => ["Reaction(input: { subjectId"], "stdout" => ok()},
      %{"args" => ["api graphql"], "stdin" => ["FileAsViewed(input"], "stdout" => ok()},
      %{"args" => ["api graphql"], "stdin" => ["updatePullRequest(input"], "stdout" => ok()},
      %{"args" => ["api graphql"], "stdin" => ["updateIssueComment(input"], "stdout" => ok()},
      %{
        "args" => ["api graphql"],
        "stdin" => ["node(id: $subjectId)"],
        "stdout" => %{
          "data" => %{
            "repository" => %{"pullRequest" => %{"id" => Shared.pr_node_id()}},
            "node" => %{"id" => "IC_9", "pullRequest" => %{"id" => Shared.pr_node_id()}}
          }
        }
      }
    ])
  end

  # --- reading -----------------------------------------------------------------------------

  step "the user opens pull request {int}", %{args: [number]} = context do
    assert number == context.pr_number
    Map.put(context, :detail, Shared.pr_detail!(context))
  end

  step "the user sees its title, description, branches, author, labels, reviewers and mergeability",
       context do
    assert %{
             "title" => "Add the tax table",
             "body" => "Adds the tax table.",
             "headBranch" => "feature/42",
             "baseBranch" => "main",
             "author" => %{"login" => "octocat"},
             "labels" => [%{"name" => "bug"}],
             "reviewers" => [%{"login" => "hubot"}],
             "mergeability" => "mergeable"
           } = context.detail

    context
  end

  step "whether its branch is behind the base", context do
    assert %{"baseComparison" => "behind", "behindBy" => 2} = context.detail
    context
  end

  step "the user opens the conversation of pull request {int}", %{args: [number]} = context do
    assert number == context.pr_number
    read_activity(context)
  end

  step "comments, reviews and events are listed in order", context do
    comments = context.activity["comments"]

    assert Enum.map(comments, &{&1["kind"], &1["id"]}) == [
             {"issue-comment", "IC_1"},
             {"review-comment", "RC_T1"},
             {"review", "R_1"},
             {"review", "R_2"}
           ]

    times = Enum.map(comments, & &1["createdAt"])
    assert times == Enum.sort(times)
    # A dismissal is shown as its own event, carrying why the review was dismissed.
    assert %{"reviewState" => "DISMISSED", "body" => "Outdated after the rebase"} =
             List.last(comments)

    context
  end

  step "a review thread on pull request {int} refers to code that has since changed",
       %{args: [number]} = context do
    assert number == context.pr_number

    context
    |> update_in(
      [:review, :threads],
      &(&1 ++ [thread("T2", "src/tax.ts", 3, %{"isOutdated" => true})])
    )
    |> answer_review()
  end

  step "the user reads the review threads", context do
    read_activity(context)
  end

  step "the user opens the review threads", context do
    read_activity(context)
  end

  step "that thread is listed among the outdated ones", context do
    outdated = for t <- context.activity["reviewThreads"], t["isOutdated"], do: t["id"]
    current = for t <- context.activity["reviewThreads"], not t["isOutdated"], do: t["id"]
    assert {outdated, current} == {["T2"], ["T1"]}
    context
  end

  step ~r/^a check on pull request (?<number>\d+) is (?<state>[a-z-]+)$/,
       %{args: [number, state]} = context do
    assert String.to_integer(number) == context.pr_number
    run = Map.fetch!(@check_runs, state)

    context
    |> Map.put(:check_state, state)
    |> Shared.reshape_pr(%{"commits" => Shared.pr_commits([run])})
  end

  step "the user reads the checks of pull request {int}", %{args: [number]} = context do
    assert number == context.pr_number
    {reply, context} = World.call(context, "pullRequests.checks", Shared.pr_ref(context))

    context
    |> Map.put(:reply, reply)
    |> then(fn context ->
      case reply do
        {:ok, %{"checks" => checks}} -> Map.put(context, :checks, checks)
        _ -> context
      end
    end)
  end

  step ~r/^that check is reported as (?<state>[a-z-]+)$/, %{args: [state]} = context do
    assert state == context.check_state

    assert {:ok, %{"state" => "open", "checks" => [%{"name" => "build", "status" => ^state}]}} =
             context.reply

    context
  end

  # --- writing -----------------------------------------------------------------------------

  step "the user comments {string} on pull request {int}", %{args: [body, number]} = context do
    assert number == context.pr_number
    call(context, "pullRequests.comment", %{"body" => body})
  end

  step "the comment appears in the conversation", context do
    assert {:ok, _} = context.reply

    assert [%{"args" => args, "stdin" => "Looks good"}] =
             World.cli_calls(context, "pr comment 42")

    assert ["--body-file", "-"] -- args == []
    context
  end

  step "the user comments with only spaces on pull request {int}", %{args: [number]} = context do
    assert number == context.pr_number
    call(context, "pullRequests.comment", %{"body" => "   "})
  end

  step "the user commented {string} on pull request {int}", %{args: [body, number]} = context do
    assert number == context.pr_number
    context = context |> put_in([:review, :comment], body) |> answer_review() |> read_activity()
    assert %{"id" => "IC_9", "author" => %{"login" => @me}} = mine = comment(context, body)
    Map.put(context, :mine, mine)
  end

  step "the user edits the comment to {string}", %{args: [body]} = context do
    call(context, "pullRequests.updateComment", %{
      "commentId" => context.mine["id"],
      "kind" => context.mine["kind"],
      "body" => body
    })
  end

  step "the comment reads {string}", %{args: [body]} = context do
    assert {:ok, _} = context.reply
    assert %{"commentId" => "IC_9", "body" => ^body} = mutation(context, "updateIssueComment")
    context
  end

  step "the user may edit pull request {int}", %{args: [number]} = context do
    assert number == context.pr_number
    detail = Shared.pr_detail!(context)
    assert detail["capabilities"]["edit"]["changeRequest"] == true
    assert "draft" in detail["viewerPermissions"]["actions"]
    context
  end

  step "the user changes its title to {string}", %{args: [title]} = context do
    context |> Map.put(:title, title) |> call("pullRequests.update", %{"title" => title})
  end

  step "pull request {int} has the new title", %{args: [number]} = context do
    assert number == context.pr_number
    assert {:ok, _} = context.reply
    variables = mutation(context, "updatePullRequest")
    assert variables == %{"pullRequestId" => Shared.pr_node_id(), "title" => context.title}
    context
  end

  step "the description of pull request {int} has the unchecked task {string}",
       %{args: [number, task]} = context do
    assert number == context.pr_number
    body = "Adds the tax.\n\n- [x] write the tests\n- [ ] #{task}\n"
    context |> Map.put(:description, body) |> Shared.reshape_pr(%{"body" => body})
  end

  @doc """
  Ticks `task` in the open pull request's description, for the step the Space's pages
  share. The client sends the description back whole, with that one box checked.
  """
  def tick(context, task) do
    %{"body" => body} = Shared.pr_detail!(context)
    ticked = String.replace(body, "- [ ] #{task}", "- [x] #{task}")
    assert ticked != body
    context |> Map.put(:ticked, ticked) |> call("pullRequests.update", %{"body" => ticked})
  end

  step "the description of pull request {int} on the host has it checked",
       %{args: [number]} = context do
    assert number == context.pr_number
    assert {:ok, _} = context.reply

    assert mutation(context, "updatePullRequest") ==
             %{"pullRequestId" => Shared.pr_node_id(), "body" => context.ticked}

    context
  end

  # Whoever may not update the pull request is given none of the actions that do.
  step "a user who may not edit the description sees the task without a way to tick it",
       context do
    context =
      context
      |> Map.put(:permission, "READ")
      |> Shared.reshape_pr(%{"viewerCanUpdate" => false})

    {:ok, _} = HalC2.PullRequests.invalidate(%{})
    detail = Shared.pr_detail!(context)
    assert detail["body"] == context.description
    refute "draft" in detail["viewerPermissions"]["actions"]
    context
  end

  step "the user saves the title and description of pull request {int} unchanged",
       %{args: [number]} = context do
    assert number == context.pr_number
    # The editor sends only what changed: nothing here.
    call(context, "pullRequests.update", %{})
  end

  step "the user left a comment on line {int} of {string} in pull request {int}",
       %{args: [line, path, number]} = context do
    assert number == context.pr_number

    Map.put(context, :line_comments, [
      %{
        "path" => path,
        "body" => "Round after the tax.",
        "position" => %{"kind" => "added", "newLine" => line}
      }
    ])
  end

  step "pull request {int} is the user's own", %{args: [number]} = context do
    assert number == context.pr_number
    Shared.reshape_pr(context, %{"viewerDidAuthor" => true})
  end

  step ~r/^the user submits the review as (?<verdict>comment|approve|request changes)$/,
       %{args: [verdict]} = context do
    verdict = String.replace(verdict, " ", "-")

    context
    |> Map.put(:verdict, verdict)
    |> call("pullRequests.submitReview", %{
      "verdict" => verdict,
      "body" => "",
      "comments" => context.line_comments
    })
  end

  step "the review and its line comment arrive on GitHub together", context do
    assert {:ok, _} = context.reply
    assert [call] = World.cli_calls(context, "pulls/42/reviews")

    event = %{
      "comment" => "COMMENT",
      "approve" => "APPROVE",
      "request-changes" => "REQUEST_CHANGES"
    }

    assert JSON.decode!(call["stdin"]) == %{
             "event" => event[context.verdict],
             "body" => "",
             "comments" => [
               %{
                 "path" => "src/cart.ts",
                 "line" => 12,
                 "side" => "RIGHT",
                 "body" => "Round after the tax."
               }
             ]
           }

    context
  end

  step "the user submits a comment review with no summary and no line comments", context do
    call(context, "pullRequests.submitReview", %{
      "verdict" => "comment",
      "body" => "",
      "comments" => []
    })
  end

  step "a review thread on line {int} of {string}", %{args: [line, path]} = context do
    context = read_activity(context)

    assert %{"id" => id} =
             Enum.find(
               context.activity["reviewThreads"],
               &(&1["path"] == path and &1["line"] == line)
             )

    Map.put(context, :thread_id, id)
  end

  step "the user replies {string}", %{args: [body]} = context do
    context
    |> Map.put(:reply_body, body)
    |> call("pullRequests.replyToThread", %{"threadId" => context.thread_id, "body" => body})
  end

  step "the reply is added to that thread", context do
    assert {:ok, _} = context.reply

    assert mutation(context, "addPullRequestReviewThreadReply") == %{
             "threadId" => context.thread_id,
             "body" => context.reply_body
           }

    context
  end

  step ~r/^an? (?<state>unresolved|resolved) review thread$/, %{args: [state]} = context do
    context =
      context
      |> update_in([:review, :threads], fn [t | rest] ->
        [%{t | "isResolved" => state == "resolved"} | rest]
      end)
      |> answer_review()
      |> read_activity()

    [thread | _] = context.activity["reviewThreads"]
    assert thread["isResolved"] == (state == "resolved")
    Map.put(context, :thread_id, thread["id"])
  end

  step ~r/^the user (?<verb>resolves|unresolves) it$/, %{args: [verb]} = context do
    call(context, "pullRequests.setThreadResolution", %{
      "threadId" => context.thread_id,
      "resolved" => verb == "resolves"
    })
  end

  step "the thread is resolved", context do
    assert_resolution(context, "resolveReviewThread", true)
  end

  step "the thread is open again", context do
    assert_resolution(context, "unresolveReviewThread", false)
  end

  step "the user reacted with a heart to the description of pull request {int}",
       %{args: [number]} = context do
    assert number == context.pr_number

    context =
      context
      |> put_in([:review, :reactions], [
        %{
          "content" => "HEART",
          "viewerHasReacted" => true,
          "reactors" => %{
            "totalCount" => 2,
            "nodes" => [%{"login" => @me}, %{"login" => "hubot"}]
          }
        }
      ])
      |> answer_review()
      |> read_activity()

    assert [%{"content" => "heart", "count" => 2, "viewerHasReacted" => true}] =
             context.activity["reactions"]

    context
  end

  step "the user reacts with a heart to the description of pull request {int}",
       %{args: [number]} = context do
    assert number == context.pr_number
    toggle_heart(context)
  end

  step "the user reacts with a heart again", context do
    toggle_heart(context)
  end

  step "the heart count goes up by one and includes the user", context do
    assert_reaction(context, "addReaction")
  end

  step "the user's heart is removed", context do
    assert_reaction(context, "removeReaction")
  end

  # --- viewed files ------------------------------------------------------------------------

  step "the user marks {string} viewed in pull request {int}",
       %{args: [path, number]} = context do
    assert number == context.pr_number
    mark(context, path, true)
  end

  step "{string} is marked viewed in pull request {int}", %{args: [path, number]} = context do
    assert number == context.pr_number
    context = context |> put_in([:viewed, path], "VIEWED") |> answer_review()
    assert viewed_state(context, path) == "viewed"
    Map.put(context, :viewed_path, path)
  end

  step "the user marks it not viewed", context do
    mark(context, context.viewed_path, false)
  end

  step ~r/^GitHub records "(?<path>[^"]+)" as (?<state>viewed|not viewed)(?: for the user)?$/,
       %{args: [path, state]} = context do
    assert {:ok, _} = context.reply

    assert [call] =
             context
             |> World.cli_calls("api graphql")
             |> Enum.filter(&(&1["stdin"] =~ "FileAsViewed"))

    %{"query" => query, "variables" => variables} = JSON.decode!(call["stdin"])
    verb = if state == "viewed", do: "markFileAsViewed", else: "unmarkFileAsViewed"
    assert query =~ "f0: #{verb}("
    assert variables == %{"pullRequestId" => Shared.pr_node_id(), "path0" => path}
    context
  end

  # GitHub itself dismisses a viewed mark when the file changes after it; on GitLab the
  # head moves on to a new version of the file.
  # The marks are next read once the last read of them is too old to answer.
  step "the author pushes a change to {string}", %{args: [path]} = context do
    context = Shared.clock_at(context, 16_000)

    if context[:gitlab],
      do: gl_push(context, path),
      else: context |> put_in([:viewed, path], "DISMISSED") |> answer_review()
  end

  step "the file is reported as changed since it was viewed", context do
    assert viewed_state(context, context.viewed_path) == "dismissed"
    context
  end

  # --- viewed marks kept in the environment (GitLab) ------------------------------------------
  #
  # `context.gitlab` is the merge request the fake `glab` answers for: who is signed in
  # (`user`, nil for an account the host does not name), the head's version of each file
  # (`blobs`, nil for one it cannot give) and whether GitLab answers the versions query
  # for the project at all (`answered`). `answer_gitlab/1` writes it out after each change.

  step "a GitLab project with the open merge request {int}", %{args: [number]} = context do
    gitlab_merge_request(context, number)
  end

  step "the user marks {string} viewed in merge request {int}",
       %{args: [path, number]} = context do
    assert number == context.gitlab.number
    gl_mark(context, path, true)
  end

  step "the environment keeps the mark with the revision it was made against", context do
    assert {:ok, nil} = context.reply
    path = context.viewed_path
    assert kept_marks()[path] == JSON.encode!(context.gitlab.blobs[path])
    context
  end

  step "the file reads as viewed in HAL-C2", context do
    assert gl_state(context, context.viewed_path) == "viewed"
    context
  end

  step "the user marked {string} viewed in a GitLab merge request", %{args: [path]} = context do
    context |> gitlab_merge_request(5) |> gl_mark!(path)
  end

  step "the user marks {string} viewed in a GitLab merge request", %{args: [path]} = context do
    context |> gitlab_merge_request(5) |> gl_mark(path, true)
  end

  # GitLab leaves a path out when it does not answer for the batch it was asked in (a
  # project the token cannot see): that says nothing about the file.
  step "the host answers without {string}", %{args: [_path]} = context do
    context |> put_in([:gitlab, :answered], false) |> answer_gitlab()
  end

  step "the mark is kept", context do
    assert Map.has_key?(kept_marks(), context.viewed_path)
    assert gl_state(context, context.viewed_path) == "viewed"
    context
  end

  step "the user marked {string} viewed in a GitLab merge request as {string}",
       %{args: [path, user]} = context do
    context |> gitlab_merge_request(5, user: user) |> gl_mark!(path)
  end

  step "the user signs in to the same host as {string} and opens that merge request",
       %{args: [user]} = context do
    context |> put_in([:gitlab, :user], user) |> answer_gitlab()
  end

  step "{string} does not read as viewed", %{args: [path]} = context do
    assert gl_state(context, path) == nil
    context
  end

  step "{string} still sees {string} as viewed when they sign in again",
       %{args: [user, path]} = context do
    context = context |> put_in([:gitlab, :user], user) |> answer_gitlab()
    assert gl_state(context, path) == "viewed"
    context
  end

  step "the user marked {string} viewed in merge request {int} of {string} on gitlab.com",
       %{args: [path, number, repository]} = context do
    context |> gitlab_merge_request(number, repository: repository) |> gl_mark!(path)
  end

  step "the user opens merge request {int} of {string} on a self-managed GitLab",
       %{args: [number, repository]} = context do
    title = repository <> " (self-managed)"
    context = World.create_project(context, title)
    root = World.project(context, title).root
    World.git!(root, ["remote", "add", "origin", "git@gitlab.example.com:#{repository}.git"])

    put_in(context, [:gitlab, :ref], %{
      "projectId" => World.project(context, title).id,
      "repository" => repository,
      "number" => number
    })
  end

  step "a host that does not say who the signed-in user is", context do
    gitlab_merge_request(context, 5, user: nil)
  end

  step "the user marked {string} viewed in merge request {int}",
       %{args: [path, number]} = context do
    assert number == context.gitlab.number
    gl_mark!(context, path)
  end

  step "the user opens merge request {int} again", %{args: [number]} = context do
    assert number == context.gitlab.number
    context
  end

  step "{string} reads as viewed", %{args: [path]} = context do
    assert gl_state(context, path) == "viewed"
    context
  end

  step "the user marks {string} not viewed", %{args: [path]} = context do
    gl_mark(context, path, false)
  end

  step "the environment keeps no mark for {string}", %{args: [path]} = context do
    assert {:ok, nil} = context.reply
    refute Map.has_key?(kept_marks(), path)
    context
  end

  step "the file is not reported as changed after the author pushes to it", context do
    context = gl_push(context, context.viewed_path)
    assert gl_state(context, context.viewed_path) == nil
    context
  end

  step "the user marks {string} viewed again", %{args: [path]} = context do
    gl_mark!(context, path)
  end

  step "the file is no longer reported as changed since it was viewed", context do
    assert gl_state(context, context.viewed_path) == "viewed"
    context
  end

  step "the host cannot say what version {string} is at", %{args: [path]} = context do
    context
    |> gitlab_merge_request(5)
    |> put_in([:gitlab, :blobs, path], :unanswered)
    |> answer_gitlab()
  end

  step "{string} is not reported as changed when the host later gives a version for it",
       %{args: [path]} = context do
    context = context |> put_in([:gitlab, :blobs, path], "blob-#{path}-later") |> answer_gitlab()
    assert gl_state(context, path) == "viewed"
    context
  end

  step "the merge request deletes {string}", %{args: [path]} = context do
    context |> gitlab_merge_request(5) |> put_in([:gitlab, :blobs, path], nil) |> answer_gitlab()
  end

  step "the user marks {string} viewed", %{args: [path]} = context do
    if context[:gitlab], do: gl_mark(context, path, true), else: mark(context, path, true)
  end

  step "{string} is not reported as changed on later reads", %{args: [path]} = context do
    for _ <- 1..2, do: assert(gl_state(context, path) == "viewed")
    context
  end

  step "the user marks {string}, {string} and {string} viewed together in a GitLab merge request",
       %{args: paths} = context do
    context |> gitlab_merge_request(5) |> Map.put(:batch, paths)
  end

  step "the environment fails to store the mark for {string}", %{args: [path]} = context do
    World.put_app_env(:store_hook, {__MODULE__, :refuse_mark, [path]})
    context = gl_mark_all(context, Enum.map(context.batch, &{&1, true}))
    Application.delete_env(:hal_c2, :store_hook)
    context
  end

  step "none of the three files read as viewed", context do
    assert {:error, _, _} = context.reply
    for path <- context.batch, do: assert(gl_state(context, path) == nil)
    context
  end

  step "GitLab cannot say which version of {string} the head has", %{args: [_path]} = context do
    World.cli_rules(context, [
      %{
        "cmd" => "glab",
        "args" => ["api graphql", "blobs("],
        "exit" => 1,
        "stderr" => "502 Bad Gateway\n"
      }
    ])
  end

  step "{string} is still viewed", %{args: [path]} = context do
    assert {:ok, %{"files" => files}} = context.reply
    assert %{"path" => ^path, "state" => "viewed"} = Enum.find(files, &(&1["path"] == path))
    context
  end

  step "reading the marks does not fail", context do
    assert {:ok, _} = context.reply
    context
  end

  step "GitLab was asked who is signed in once", context do
    assert [_] = World.cli_calls(context, "api user")
    context
  end

  step "a listing of the project's merge requests shows it {word}", %{args: [state]} = context do
    gl = context.gitlab

    row = %{
      "iid" => gl.number,
      "title" => "Cart totals",
      "web_url" => "https://gitlab.com/#{context.pr_repository}/-/merge_requests/#{gl.number}",
      "source_branch" => "feature/cart",
      "target_branch" => "main",
      "state" => %{"open" => "opened", "closed" => "closed", "merged" => "merged"}[state],
      "author" => %{"username" => "tanuki"},
      "created_at" => "2026-12-01T00:00:00Z",
      "updated_at" => "2026-12-02T00:00:00Z"
    }

    context =
      World.cli_rules(context, [
        %{"cmd" => "glab", "args" => ["api projects/", "/merge_requests?"], "stdout" => [row]}
      ])

    {reply, context} =
      World.call(context, "pullRequests.list", %{
        "projectId" => gl.ref["projectId"],
        "state" => "all"
      })

    assert {:ok, %{"entries" => [%{"number" => number, "state" => ^state}]}} = reply
    assert number == gl.number
    context
  end

  step "the merge request's preview shows it merged", context do
    gl = context.gitlab

    context =
      World.cli_rules(context, [
        %{
          "cmd" => "glab",
          "args" => ["api projects/", "/merge_requests/#{gl.number} "],
          "stdout" => %{
            "iid" => gl.number,
            "title" => "Cart totals",
            "web_url" =>
              "https://gitlab.com/#{context.pr_repository}/-/merge_requests/#{gl.number}",
            "state" => "merged",
            "author" => %{"username" => "tanuki"},
            "created_at" => "2026-12-01T00:00:00Z"
          }
        }
      ])

    {reply, context} = World.call(context, "pullRequests.preview", gl.ref)
    assert {:ok, %{"state" => "merged"}} = reply
    context
  end

  step "the user opens the merge request and it shows merged", context do
    gl = context.gitlab

    context =
      World.cli_rules(context, [
        %{
          "cmd" => "glab",
          "args" => ["api projects/", "/merge_requests/#{gl.number}?with_labels_details"],
          "stdout" => %{
            "iid" => gl.number,
            "title" => "Cart totals",
            "web_url" =>
              "https://gitlab.com/#{context.pr_repository}/-/merge_requests/#{gl.number}",
            "state" => "merged",
            "merged_at" => "2026-12-03T00:00:00Z",
            "author" => %{"username" => "tanuki"},
            "created_at" => "2026-12-01T00:00:00Z"
          }
        }
      ])

    {reply, context} = World.call(context, "pullRequests.detail", gl.ref)
    assert {:ok, %{"provider" => "gitlab", "state" => "merged"}} = reply
    context
  end

  step "the environment keeps no viewed marks for the merge request", context do
    assert kept_marks() == %{}
    assert gl_state(context, context.viewed_path) == nil
    context
  end

  # A record that refuses every change, which is what the user sees of one they cannot reach.
  step "the environment cannot reach its record of viewed files", context do
    World.put_app_env(:store_hook, {__MODULE__, :refuse_mark, [""]})
    context
  end

  step "a pull request on a host with locally tracked viewed marks has {string} marked viewed",
       %{args: [path]} = context do
    context |> gitlab_merge_request(5) |> gl_mark!(path)
  end

  step "a new commit pushes changes to {string} and the user re-ticks it",
       %{args: [path]} = context do
    context |> gl_push(path) |> gl_mark!(path)
  end

  step "the file is not falsely left marked Viewed against the stale commit state", context do
    path = context.viewed_path
    # The mark stands against the version the user re-ticked, so the next push flags it.
    assert kept_marks()[path] == JSON.encode!(context.gitlab.blobs[path])
    assert gl_state(context, path) == "viewed"
    # The marks are next read once the last read of them is too old to answer.
    context = context |> Shared.clock_at(16_000) |> gl_push(path)
    assert gl_state(context, path) == "dismissed"
    context
  end

  step "pull request {int} has more than 1000 files the user marked viewed on a host that keeps none",
       %{args: [number]} = context do
    paths = for n <- 1..1001, do: "src/f#{n}.ts"

    context =
      context
      |> gitlab_merge_request(number)
      |> put_in([:gitlab, :blobs], Map.new(["src/last.ts" | paths], &{&1, "blob-#{&1}"}))
      |> answer_gitlab()
      |> gl_mark_all(Enum.map(paths, &{&1, true}))

    assert {:ok, nil} = context.reply
    assert map_size(kept_marks()) == 1001
    Map.put(context, :marked_paths, paths)
  end

  step "the user marks another file viewed", context do
    gl_mark!(context, "src/last.ts")
  end

  # GitLab is asked only for a version the MC does not keep: of the 1002 files, the first two.
  step "the MC keeps the versions of at most 1000 files, the ones asked about most recently",
       context do
    [first, second | recent] = context.marked_paths
    before = versions_asked(context)
    context = gl_mark_all(context, Enum.map(recent ++ ["src/last.ts"], &{&1, true}))
    assert {:ok, nil} = context.reply
    assert versions_asked(context) == before

    context = gl_mark_all(context, Enum.map([first, second], &{&1, true}))
    assert {:ok, nil} = context.reply
    assert [asked] = versions_asked(context) -- before
    assert asked =~ ~s("#{first}") and asked =~ ~s("#{second}")
    context
  end

  defp versions_asked(context) do
    for call <- World.cli_calls(context, "api graphql"),
        line = Enum.join(call["args"], " "),
        line =~ "blobs(",
        do: line
  end

  # `:store_hook`: the environment fails to store the mark of a path ending in `path`.
  def refuse_mark(path, :change_meta, key) do
    if String.ends_with?(key, path), do: raise("the record of viewed files is unreachable")
    :ok
  end

  def refuse_mark(_path, _stage, _key), do: :ok

  defp gitlab_merge_request(context, number, opts \\ [])
  defp gitlab_merge_request(%{gitlab: _} = context, _number, _opts), do: context

  defp gitlab_merge_request(context, number, opts) do
    repository = opts[:repository] || "acme/shop"
    context = World.create_project(context, repository)
    root = World.project(context, repository).root
    World.git!(root, ["remote", "add", "origin", "git@gitlab.com:#{repository}.git"])

    context
    |> World.fake_cli(["glab"])
    |> Map.merge(%{pr_repository: repository, pr_number: number})
    |> Map.put(:gitlab, %{
      number: number,
      user: Keyword.get(opts, :user, "tanuki"),
      head: 1,
      blobs: %{"src/cart.ts" => "blob-cart-1"},
      answered: true,
      # Each scenario's tokens are its own: who is signed in is believed per credential
      # across scenarios of one run.
      salt: System.unique_integer([:positive]),
      ref: %{
        "projectId" => World.project(context, repository).id,
        "repository" => repository,
        "number" => number
      }
    })
    |> answer_gitlab()
  end

  defp answer_gitlab(%{gitlab: gl} = context) do
    user = if gl.user, do: %{"id" => 7, "username" => gl.user}, else: %{"id" => 7}

    nodes =
      for {path, oid} <- gl.blobs, is_binary(oid), do: %{"path" => path, "oid" => oid}

    # A path the head cannot give a version for is in a batch GitLab did not answer.
    answered = gl.answered and not Enum.any?(gl.blobs, fn {_, oid} -> oid == :unanswered end)

    blobs =
      if answered,
        do: %{"data" => %{"project" => %{"repository" => %{"blobs" => %{"nodes" => nodes}}}}},
        else: %{"data" => %{"project" => nil}}

    World.cli_rules(context, [
      %{"cmd" => "glab", "args" => ["api user"], "stdout" => user},
      %{
        "cmd" => "glab",
        "args" => ["config get token"],
        "stdout" => "glpat-#{gl.user || "nobody"}-#{gl.salt}\n"
      },
      %{
        "cmd" => "glab",
        "args" => ["api projects/", "/merge_requests/#{gl.number}"],
        "stdout" => %{"iid" => gl.number, "diff_refs" => %{"head_sha" => "head-#{gl.head}"}}
      },
      %{"cmd" => "glab", "args" => ["api graphql", "blobs("], "stdout" => blobs}
    ])
  end

  defp gl_push(context, path) do
    head = context.gitlab.head + 1

    context
    |> put_in([:gitlab, :head], head)
    |> put_in([:gitlab, :blobs, path], "blob-#{Path.basename(path)}-#{head}")
    |> answer_gitlab()
  end

  defp gl_mark(context, path, viewed),
    do: context |> gl_mark_all([{path, viewed}]) |> Map.put(:viewed_path, path)

  defp gl_mark!(context, path) do
    context = gl_mark(context, path, true)
    assert {:ok, nil} = context.reply
    context
  end

  defp gl_mark_all(context, files) do
    payload = %{
      "files" => for({path, viewed} <- files, do: %{"path" => path, "viewed" => viewed})
    }

    {reply, context} =
      World.call(context, "pullRequests.setFilesViewed", Map.merge(context.gitlab.ref, payload))

    Map.put(context, :reply, reply)
  end

  # The state the user reads for `path`, nil for a file with no mark.
  defp gl_state(context, path) do
    {reply, _} = World.call(context, "pullRequests.filesViewed", context.gitlab.ref)
    assert {:ok, %{"files" => files}} = reply
    Enum.find_value(files, &(&1["path"] == path && &1["state"]))
  end

  # The marks this environment keeps, as `%{path => stored version}`.
  defp kept_marks do
    for {key, value} <- HalC2.Store.metas(HalC2.Store.path(), "pullRequests.viewed "),
        into: %{} do
      # The key is the scope as a JSON array, its reader last, then the path.
      [_scope, path] = String.split(key, "\"]", parts: 2)
      {path, value}
    end
  end

  # --- checks (GitLab) -------------------------------------------------------------------------

  # `context.gitlab_ci` is the merge request's head pipeline as the fake `glab` answers for
  # it: its `status`, its `stages` as GitLab's GraphQL lists them (`:unreadable` where
  # GitLab does not answer for them) and its trigger jobs as the REST API lists them
  # (`bridges`); nil for a merge request that never ran one. `answer_ci/1` writes it out.

  step "a GitLab merge request's pipeline has the stage {string} with the jobs {string} and {string}",
       %{args: [stage, first, second]} = context do
    pipeline(context, "success", [
      ci_stage(stage, [ci_job(first, "SUCCESS", 1), ci_job(second, "SUCCESS", 2)])
    ])
  end

  step "{string} failed", %{args: [name]} = context do
    stages =
      for stage <- context.gitlab_ci.stages do
        jobs =
          for job <- stage["jobs"]["nodes"],
              do: if(job["name"] == name, do: %{job | "status" => "FAILED"}, else: job)

        put_in(stage, ["jobs", "nodes"], jobs)
      end

    context |> put_in([:gitlab_ci, :stages], stages) |> answer_ci()
  end

  step "{string} is listed as a failure linking to its log", %{args: [name]} = context do
    assert %{"status" => "failure", "url" => "https://gitlab.com/acme/shop/-/jobs/1"} =
             Enum.find(context.checks, &(&1["name"] == name))

    context
  end

  step "{string} is listed beside it", %{args: [name]} = context do
    assert [_, %{"name" => ^name, "status" => "success"}] = context.checks
    context
  end

  step ~r/^a GitLab merge request's pipeline has a job that (?<job>.+)$/,
       %{args: [job]} = context do
    jobs =
      case job do
        "is allowed to fail and failed" ->
          [ci_job("unit", "FAILED", 1, %{"allowFailure" => true})]

        "failed, then passed when retried" ->
          [ci_job("unit", "FAILED", 1, %{"retried" => true}), ci_job("unit", "SUCCESS", 2)]

        "waits to be run by hand" ->
          [ci_job("unit", "MANUAL", 1)]
      end

    context |> pipeline("success", [ci_stage("test", jobs)]) |> Map.put(:ci_check, "test / unit")
  end

  step "the job is neutral", context do
    assert [%{"name" => name, "status" => "neutral"}] = context.checks
    assert name == context.ci_check
    context
  end

  step "the job is listed once, as a success", context do
    assert [%{"name" => name, "status" => "success", "url" => url}] = context.checks
    assert name == context.ci_check
    assert url == "https://gitlab.com/acme/shop/-/jobs/2"
    context
  end

  step "a GitLab merge request's pipeline where a stage has more than 100 jobs", context do
    jobs = for n <- 1..100, do: ci_job("shard #{n}", "SUCCESS", n)

    # GitLab says there are more after these hundred, and one of those failed.
    test =
      ci_stage("test", jobs, "failed")
      |> put_in(["jobs", "pageInfo", "hasNextPage"], true)
      |> Map.put("detailedStatus", %{
        "label" => "failed",
        "detailsPath" => "/acme/shop/-/pipelines/31#test"
      })

    pipeline(context, "failed", [ci_stage("build", [ci_job("compile", "SUCCESS", 200)]), test])
  end

  step "a GitLab merge request's pipeline where its stages cannot be read", context do
    pipeline(context, "failed", :unreadable)
  end

  step "that stage is one check with GitLab's stage state", context do
    assert [
             %{"name" => "build / compile", "status" => "success"},
             %{
               "name" => "test",
               "status" => "failure",
               "description" => "failed",
               "url" => "https://gitlab.com/acme/shop/-/pipelines/31#test"
             }
           ] = context.checks

    context
  end

  step "the pipeline is one check named {string}", %{args: [name]} = context do
    assert [%{"name" => ^name, "status" => "failure", "url" => url}] = context.checks
    assert url == "https://gitlab.com/acme/shop/-/pipelines/31"
    context
  end

  step "a GitLab merge request's pipeline has the trigger job {string} whose child pipeline failed",
       %{args: [label]} = context do
    [stage, job] = String.split(label, " / ")

    trigger =
      job
      |> ci_job("SUCCESS", 3)
      |> Map.merge(%{
        "webPath" => nil,
        "downstreamPipeline" => %{"status" => "FAILED", "path" => "/acme/child/-/pipelines/32"}
      })

    # The REST API lists the same trigger job, which must not be listed a second time.
    context
    |> pipeline("success", [
      ci_stage("test", [ci_job("unit", "SUCCESS", 1)]),
      ci_stage(stage, [trigger])
    ])
    |> put_in([:gitlab_ci, :bridges], [bridge(job, false, "failed")])
    |> answer_ci()
  end

  step "{string} is listed once, as a failure", %{args: [name]} = context do
    assert [%{"status" => "failure", "url" => url}] =
             Enum.filter(context.checks, &(&1["name"] == name))

    assert url == "https://gitlab.com/acme/child/-/pipelines/32"
    child = name |> String.split(" / ") |> List.last()
    refute Enum.any?(context.checks, &(&1["name"] == child))
    context
  end

  # A GitLab whose stages the environment cannot read keeps the pipeline as one check, and
  # lists each trigger job beside it by its child pipeline.
  step "the pipeline of a GitLab merge request has a trigger job {string} that started a child pipeline",
       %{args: [name]} = context do
    context
    |> pipeline("success", :unreadable)
    |> put_in([:gitlab_ci, :bridges], [bridge(name, false, "running")])
    |> answer_ci()
  end

  step "the pipeline of a GitLab merge request has a trigger job without a name that started a child pipeline",
       context do
    context
    |> pipeline("success", :unreadable)
    |> put_in([:gitlab_ci, :bridges], [
      bridge(nil, false, "failed"),
      bridge("  ", false, "failed")
    ])
    |> answer_ci()
  end

  step "{string} is the only check listed", %{args: [name]} = context do
    assert [%{"name" => ^name}] = context.checks
    context
  end

  step ~r/^the child pipeline failed, and the trigger job (?<allowed>is not|is allowed) to fail$/,
       %{args: [allowed]} = context do
    [%{"name" => name}] = context.gitlab_ci.bridges

    context
    |> put_in([:gitlab_ci, :bridges], [bridge(name, allowed == "is allowed", "failed")])
    |> answer_ci()
  end

  step ~r/^"(?<name>[^"]+)" is listed beside "(?<beside>[^"]+)" as (?<result>a failure|neutral), linking to the child pipeline$/,
       %{args: [name, beside, result]} = context do
    status = if result == "a failure", do: "failure", else: "neutral"

    assert [
             %{"name" => ^beside, "status" => "success"},
             %{"name" => ^name, "status" => ^status, "url" => url}
           ] = context.checks

    assert url == "https://gitlab.com/acme/child/-/pipelines/32"
    context
  end

  # A pipeline whose stages GitLab lists none of is read by its own state.
  step "the pipeline of a GitLab merge request is {string}", %{args: [state]} = context do
    pipeline(context, state, [])
  end

  step "the pipeline of a GitLab merge request is waiting for someone to start a manual job",
       context do
    pipeline(context, "manual", [
      ci_stage("test", [ci_job("unit", "SUCCESS", 1)], "success"),
      ci_stage("deploy", [ci_job("release", "MANUAL", 2)], "manual")
    ])
  end

  # Every check the pipeline is read as: the one "Pipeline" check, or each of its jobs
  # that has not finished as it would.
  step ~r/^the pipeline is reported as (?<result>[a-z]+)$/, %{args: [result]} = context do
    case context.gitlab_ci.stages do
      [] ->
        assert [%{"name" => "Pipeline", "status" => ^result}] = context.checks

      _ ->
        assert Enum.any?(context.checks, &(&1["status"] == result))
        refute Enum.any?(context.checks, &(&1["status"] in ~w(failure pending cancelled)))
    end

    context
  end

  step "a GitLab merge request that never ran a pipeline", context do
    context |> gitlab_merge_request(5) |> Map.put(:gitlab_ci, nil) |> answer_ci()
  end

  step "no check is listed", context do
    assert context.checks == []
    context
  end

  step "the checks are not reported as failing or passing", context do
    gl = context.gitlab

    row = %{
      "iid" => gl.number,
      "title" => "Cart totals",
      "web_url" => "https://gitlab.com/#{context.pr_repository}/-/merge_requests/#{gl.number}",
      "source_branch" => "feature/cart",
      "target_branch" => "main",
      "state" => "opened",
      "author" => %{"username" => "tanuki"},
      "created_at" => "2026-12-01T00:00:00Z",
      "updated_at" => "2026-12-02T00:00:00Z",
      "head_pipeline" => nil
    }

    context =
      World.cli_rules(context, [
        %{"cmd" => "glab", "args" => ["api projects/", "/merge_requests?"], "stdout" => [row]}
      ])

    {reply, context} =
      World.call(context, "pullRequests.list", %{"projectId" => gl.ref["projectId"]})

    assert {:ok, %{"entries" => [entry]}} = reply
    assert entry["checksState"] == nil
    assert {:ok, %{"state" => "open"}} = context.reply
    context
  end

  defp pipeline(context, status, stages) do
    context
    |> gitlab_merge_request(5)
    |> Map.put(:gitlab_ci, %{status: status, stages: stages, bridges: []})
    |> answer_ci()
  end

  defp ci_stage(name, jobs, status \\ nil) do
    %{
      "name" => name,
      "status" => status || "success",
      "detailedStatus" => %{"label" => status || "passed", "detailsPath" => nil},
      "jobs" => %{"nodes" => jobs, "pageInfo" => %{"hasNextPage" => false}}
    }
  end

  defp ci_job(name, status, id, fields \\ %{}) do
    Map.merge(
      %{
        "name" => name,
        "status" => status,
        "allowFailure" => false,
        "retried" => false,
        "webPath" => "/acme/shop/-/jobs/#{id}",
        "detailedStatus" => %{"label" => String.downcase(status)},
        "downstreamPipeline" => nil
      },
      fields
    )
  end

  defp bridge(name, allow_failure, child) do
    %{
      "name" => name,
      "status" => "success",
      "allow_failure" => allow_failure,
      "downstream_pipeline" => %{
        "status" => child,
        "web_url" => "https://gitlab.com/acme/child/-/pipelines/32"
      }
    }
  end

  # The merge request names its pipeline (in project 12, a fork's: not the target's),
  # whose stages GraphQL reads and whose trigger jobs the REST API lists. Both are of the
  # merge request's head (`gitlab_mr`'s `sha` where it names one).
  defp answer_ci(%{gitlab: gl, gitlab_ci: ci} = context) do
    mr = Map.merge(%{"sha" => "head-#{gl.head}"}, context[:gitlab_mr] || %{})

    pipeline =
      ci &&
        %{
          "id" => 31,
          "project_id" => 12,
          "status" => ci.status,
          "source" => "merge_request_event",
          "web_url" => "https://gitlab.com/acme/shop/-/pipelines/31"
        }

    stages =
      case ci do
        %{stages: :unreadable} ->
          %{"data" => nil, "errors" => [%{"message" => "Field 'stages' doesn't exist"}]}

        %{stages: stages} ->
          head = %{
            "sha" => mr["sha"],
            "path" => "/acme/shop/-/pipelines/31",
            "stages" => %{"nodes" => stages, "pageInfo" => %{"hasNextPage" => false}}
          }

          %{"data" => %{"project" => %{"mergeRequest" => %{"headPipeline" => head}}}}

        nil ->
          %{"data" => %{"project" => %{"mergeRequest" => %{"headPipeline" => nil}}}}
      end

    World.cli_rules(context, [
      %{
        "cmd" => "glab",
        "args" => ["api projects/", "/merge_requests/#{gl.number}"],
        "stdout" =>
          Map.merge(mr, %{
            "iid" => gl.number,
            "state" => "opened",
            "web_url" =>
              "https://gitlab.com/#{context.pr_repository}/-/merge_requests/#{gl.number}",
            "diff_refs" => %{"head_sha" => "head-#{gl.head}"},
            "head_pipeline" => pipeline
          })
      },
      %{"cmd" => "glab", "args" => ["api graphql", "headPipeline"], "stdout" => stages},
      %{
        "cmd" => "glab",
        "args" => ["/pipelines/31/bridges"],
        "stdout" => (ci && ci.bridges) || []
      }
    ])
  end

  # `context.gitlab_mr` is what the fake `glab` answers of the merge request beyond what
  # `answer_ci/1` puts in.
  step "a GitLab merge request was not read in the last minute", context do
    context
    |> Map.put(:gitlab_mr, %{
      "title" => "Cart totals",
      "description" => "Totals the cart.",
      "author" => %{"username" => "tanuki", "name" => "Tanuki"},
      "source_branch" => "feature/cart",
      "target_branch" => "main",
      "sha" => "head-1",
      "created_at" => "2026-12-01T00:00:00Z",
      "updated_at" => "2026-12-02T00:00:00Z",
      "labels" => [%{"name" => "backend", "color" => "#428BCA"}],
      "changes_count" => "3"
    })
    |> pipeline("failed", [
      ci_stage("test", [ci_job("unit", "FAILED", 1), ci_job("lint", "SUCCESS", 2)], "failed")
    ])
  end

  step "the user opens it and its checks are shown", context do
    context = open_gitlab(context)

    assert %{
             "provider" => "gitlab",
             "title" => "Cart totals",
             "author" => %{"login" => "tanuki"},
             "headSha" => "head-1",
             "changedFiles" => 3,
             "labels" => [%{"name" => "backend"}],
             "checks" => [
               %{"name" => "test / unit", "status" => "failure"},
               %{"name" => "test / lint", "status" => "success"}
             ]
           } = context.detail

    context
  end

  step "GitLab is asked for the merge request once", context do
    assert [_] = merge_request_reads(context)
    context
  end

  # The user retitles it on GitLab, as no change to it is made through the MC yet, and it
  # shows once the last read is too old to answer; then they refresh it.
  step "a change the user makes to it, or a refresh, reads it afresh", context do
    context =
      context
      |> put_in([:gitlab_mr, "title"], "Cart totals, rounded")
      |> answer_ci()
      |> Shared.clock_at(16_000)
      |> open_gitlab()

    assert context.detail["title"] == "Cart totals, rounded"
    assert [_, _] = merge_request_reads(context)

    {reply, context} =
      World.call(context, "pullRequests.invalidate", %{"reference" => context.gitlab.ref})

    assert {:ok, _} = reply
    context = open_gitlab(context)
    assert [_, _, _] = merge_request_reads(context)
    context
  end

  defp open_gitlab(context) do
    {reply, context} = World.call(context, "pullRequests.detail", context.gitlab.ref)
    assert {:ok, detail} = reply
    Map.put(context, :detail, detail)
  end

  defp merge_request_reads(context),
    do: World.cli_calls(context, "/merge_requests/#{context.gitlab.number}")

  # --- GitLab conversation and code ---------------------------------------------------------
  # Also the steps of errors.feature's GitLab activity reads.

  # A GitLab merge request (`gitlab_merge_request/3`) without a pipeline whose discussions
  # and commits, one page each, are empty until a step lists some.
  defp gitlab_conversation(context, number \\ 5) do
    context
    |> gitlab_merge_request(number)
    |> Map.put(:gitlab_mr, %{"author" => %{"username" => "tanuki", "name" => "Tanuki"}})
    |> Map.put(:gitlab_ci, nil)
    |> answer_ci()
    |> gl_listing("discussions", [[]])
    |> gl_listing("commits", [[]])
  end

  # The fake `glab`'s answer to each page of a merge request listing, a page per element,
  # the last first: the rule for "page=1" would also answer "page=10".
  defp gl_listing(context, what, pages) do
    World.cli_rules(
      context,
      for {rows, page} <- pages |> Enum.with_index(1) |> Enum.reverse() do
        %{
          "cmd" => "glab",
          "args" => ["/merge_requests/#{context.gitlab.number}/#{what}?per_page=100&page=#{page}"],
          "stdout" => rows
        }
      end
    )
  end

  defp gl_refuse(context, args, stderr) do
    World.cli_rules(context, %{"cmd" => "glab", "args" => args, "exit" => 1, "stderr" => stderr})
  end

  # GitLab answers every read of the repository with a 429 and `headers`, as
  # `glab api --include` prints it.
  defp gl_limit(context, headers) do
    context
    |> gl_refuse(["api projects/acme%2Fshop"], "glab: Too Many Requests (HTTP 429)\n")
    |> World.cli_rules(%{
      "cmd" => "glab",
      "args" => ["api projects/acme%2Fshop"],
      "head" => %{"status" => "HTTP/2.0 429 Too Many Requests", "headers" => headers}
    })
  end

  # GitLab answers the repository's reads again.
  defp gl_recover(context) do
    context
    |> answer_ci()
    |> gl_listing("discussions", [[]])
    |> gl_listing("commits", [[]])
    |> World.cli_rules(%{
      "cmd" => "glab",
      "args" => ["api projects/acme%2Fshop"],
      "head" => %{"status" => "HTTP/2.0 200 OK"}
    })
  end

  # A read of the merge request at `at` (ms on the scenario's clock): its answer, and
  # whether GitLab was asked.
  defp gl_read(context, at, method \\ "pullRequests.activity") do
    Agent.update(context.gl_clock, fn _ -> at end)
    # `glab config get` reads this machine's own file.
    asked = fn -> context |> World.cli_calls("api ") |> length() end
    before = asked.()
    {reply, _context} = World.call(context, method, context.gitlab.ref)
    {reply, asked.() > before}
  end

  # How many seconds from now a refused read says GitLab is asked again.
  defp resets_in(message) do
    assert [_, at] =
             Regex.run(
               ~r/gitlab\.com's API rate limit was reached; calls are paused until it resets at (\d\d:\d\d:\d\d) UTC/,
               message
             )

    Integer.mod(Time.diff(Time.from_iso8601!(at), Time.utc_now()), 86_400)
  end

  defp other_gitlab(context) do
    context = World.create_project(context, "acme/tools")
    root = World.project(context, "acme/tools").root
    World.git!(root, ["remote", "add", "origin", "git@gitlab.acme.test:acme/tools.git"])
    path = "api projects/acme%2Ftools/merge_requests/3"

    mr = %{
      "iid" => 3,
      "title" => "Sharpen the saw",
      "state" => "opened",
      "web_url" => "https://gitlab.acme.test/acme/tools/-/merge_requests/3",
      "author" => %{"username" => "tanuki", "name" => "Tanuki"}
    }

    context
    |> World.cli_rules([
      %{"cmd" => "glab", "args" => [path <> "/"], "stdout" => []},
      %{"cmd" => "glab", "args" => [path], "stdout" => mr}
    ])
    |> Map.put(:other_gitlab, %{
      "projectId" => World.project(context, "acme/tools").id,
      "repository" => "acme/tools",
      "number" => 3
    })
  end

  defp gl_discussion(id, notes), do: %{"id" => id, "individual_note" => false, "notes" => notes}

  # A note written `n` minutes into the day, on line 12 of `path` when there is one.
  defp gl_note(n, body, path \\ nil, extra \\ %{}) do
    position =
      path && %{"new_path" => path, "old_path" => path, "new_line" => 12, "old_line" => nil}

    Map.merge(
      %{
        "id" => n,
        "body" => body,
        "author" => %{"username" => "mona", "name" => "Mona"},
        "created_at" => DateTime.to_iso8601(DateTime.add(~U[2026-12-01 00:00:00Z], n, :minute)),
        "system" => false,
        "position" => position,
        "resolvable" => path != nil,
        "resolved" => false
      },
      extra
    )
  end

  defp gl_commit(sha, title, minute),
    do: %{
      "id" => sha,
      "title" => title,
      "author_name" => "Tanuki",
      "committed_date" =>
        DateTime.to_iso8601(DateTime.add(~U[2026-12-01 00:00:00Z], minute, :minute))
    }

  defp gl_file(path, diff, extra \\ %{}),
    do:
      Map.merge(
        %{
          "old_path" => path,
          "new_path" => path,
          "a_mode" => "100644",
          "b_mode" => "100644",
          "new_file" => false,
          "renamed_file" => false,
          "deleted_file" => false,
          "diff" => diff
        },
        extra
      )

  step "a GitLab merge request with a comment, an unresolved thread on line 12 of {string} and 2 commits",
       %{args: [path]} = context do
    context
    |> gitlab_conversation()
    |> gl_listing("discussions", [
      [
        gl_discussion("d-comment", [gl_note(20, "Looks good")]),
        gl_discussion("d-thread", [
          gl_note(10, "Round this?", path),
          gl_note(30, "Done.", path, %{"author" => %{"username" => "tanuki"}})
        ])
      ]
    ])
    # GitLab lists the newest first.
    |> gl_listing("commits", [
      [gl_commit("c2c2c2c", "Round totals", 40), gl_commit("c1c1c1c", "Add totals", 5)]
    ])
  end

  step "the comment and the thread's two notes are listed in the order they were written",
       context do
    assert ["Round this?", "Looks good", "Done."] =
             Enum.map(context.activity["comments"], & &1["body"])

    assert ["review-comment", "issue-comment", "review-comment"] =
             Enum.map(context.activity["comments"], & &1["kind"])

    context
  end

  step "each links to its note on the merge request's page", context do
    page = "https://gitlab.com/acme/shop/-/merge_requests/5"

    assert Enum.map(context.activity["comments"], & &1["url"]) ==
             ["#{page}#note_10", "#{page}#note_20", "#{page}#note_30"]

    context
  end

  step "the thread is on line {int} of {string} and unresolved",
       %{args: [line, path]} = context do
    assert [thread] = context.activity["reviewThreads"]

    assert %{"id" => "d-thread", "path" => ^path, "line" => ^line, "side" => "right"} = thread
    assert %{"isResolved" => false, "isOutdated" => false} = thread
    assert ["Round this?", "Done."] = Enum.map(thread["comments"], & &1["body"])
    context
  end

  step "the 2 commits are listed oldest first", context do
    assert [
             %{"oid" => "c1c1c1c", "messageHeadline" => "Add totals"},
             %{"oid" => "c2c2c2c", "authors" => [%{"login" => "Tanuki"}]}
           ] = context.activity["commits"]

    context
  end

  step "a pull request on GitLab whose conversation holds a comment that the host wrote about its own activity",
       context do
    context
    |> gitlab_conversation()
    |> gl_listing("discussions", [
      [
        gl_discussion("d1", [gl_note(1, "First")]),
        gl_discussion("d2", [gl_note(2, "added 1 commit", nil, %{"system" => true})]),
        gl_discussion("d3", [gl_note(3, "Second")])
      ]
    ])
  end

  step "that comment is not listed", context do
    unlisted = context[:unlisted] || "added 1 commit"
    refute Enum.any?(context.activity["comments"], &(&1["body"] == unlisted))
    context
  end

  step "the other comments are listed in order", context do
    assert ["First", "Second"] = Enum.map(context.activity["comments"], & &1["body"])
    assert context.activity["commentCount"] == 2
    context
  end

  step "GitLab cannot answer the request for its {word} of a merge request",
       %{args: [what]} = context do
    context
    |> gitlab_conversation()
    |> gl_listing("discussions", [[gl_discussion("d1", [gl_note(1, "Looks good")])]])
    |> gl_listing("commits", [[gl_commit("c1c1c1c", "Add totals", 5)]])
    |> gl_refuse(
      if(what == "reactions",
        do: ["api graphql", "awardEmoji"],
        else: ["/merge_requests/5/#{what}"]
      ),
      "glab: 500 Internal Server Error\n"
    )
    |> Map.put(:unread, what)
  end

  step "the other parts of the conversation are shown", context do
    activity = context.activity
    assert activity["author"]["login"] == "tanuki"

    if context.unread == "discussions",
      do: assert([%{"oid" => "c1c1c1c"}] = activity["commits"]),
      else: assert([%{"body" => "Looks good"}] = activity["comments"])

    context
  end

  step "the conversation is marked as cut short", context do
    assert context.activity["comments"] == []
    assert context.activity["commentsTruncated"] == true
    context
  end

  # Commits that could not be read are as much a part left out as unread discussions.
  step "no commits are listed", context do
    assert context.activity["commits"] == []
    assert context.activity["commentsTruncated"] == true
    context
  end

  step "the comments are shown without reactions", context do
    activity = context.activity
    assert [%{"body" => "Looks good"} = comment] = activity["comments"]
    refute Map.has_key?(comment, "reactions") or Map.has_key?(activity, "reactions")
    refute activity["commentsTruncated"]
    assert [_] = World.cli_calls(context, "awardEmoji")
    context
  end

  # A heart from the user on the odd comments, a rocket from somebody else on the rest.
  step "a GitLab merge request with 150 comments that people reacted to", context do
    award = fn name, by -> %{"name" => name, "user" => %{"username" => by}} end
    awards = &%{"awardEmoji" => %{"nodes" => &1, "pageInfo" => %{"hasNextPage" => false}}}

    given = fn n ->
      Map.put(
        awards.([if(rem(n, 2) == 1, do: award.("heart", "mona"), else: award.("rocket", "bo"))]),
        "id",
        "gid://gitlab/Note/#{n}"
      )
    end

    page = fn args, notes, next ->
      mr =
        Map.put(awards.([award.("thumbsup", "bo")]), "notes", %{
          "nodes" => Enum.map(notes, given),
          "pageInfo" => %{"hasNextPage" => next != nil, "endCursor" => next}
        })

      %{
        "cmd" => "glab",
        "args" => ["api graphql", "awardEmoji", "iid=5" | args],
        "stdout" => %{
          "data" => %{
            "currentUser" => %{"username" => "mona"},
            "project" => %{"mergeRequest" => mr}
          }
        }
      }
    end

    discussions = for n <- 1..150, do: gl_discussion("d#{n}", [gl_note(n, "Remark #{n}")])

    context
    |> gitlab_conversation()
    |> gl_listing("discussions", Enum.chunk_every(discussions, 100))
    |> World.cli_rules([page.(["after=older"], 101..150, nil), page.([], 1..100, "older")])
  end

  step "each comment has its reactions, and the merge request its own", context do
    comments = context.activity["comments"]

    assert for(c <- comments, do: {c["body"], for(r <- c["reactions"], do: r["content"])}) ==
             for(
               n <- 1..150,
               do: {"Remark #{n}", [if(rem(n, 2) == 1, do: "heart", else: "rocket")]}
             )

    assert [%{"content" => "thumbs-up", "count" => 1, "actors" => ["bo"]}] =
             context.activity["reactions"]

    context
  end

  step "the user's own reactions are marked as theirs", context do
    for %{"reactions" => [reaction]} <- context.activity["comments"] do
      own? = reaction["content"] == "heart"
      assert %{"count" => 1, "viewerHasReacted" => ^own?} = reaction
      assert reaction["actors"] == if(own?, do: [], else: ["bo"])
    end

    context
  end

  # A page of a hundred comments with their reactions is one question.
  step "GitLab was not asked about each comment", context do
    assert [_, _] = World.cli_calls(context, "awardEmoji")
    assert World.cli_calls(context, "award_emoji") == []
    context
  end

  step "GitLab answers a read of merge request {int}'s activity with an expired sign-in",
       %{args: [number]} = context do
    context
    |> gitlab_conversation(number)
    |> gl_refuse(
      ["api projects/"],
      "glab: 401 Unauthorized. To authenticate again, run `glab auth login`.\n"
    )
  end

  step "GitLab answers a read of merge request {int}'s activity with glab missing",
       %{args: [number]} = context do
    context = gitlab_conversation(context, number)
    World.put_app_env(:glab_command, Path.join(context.cli.bin, "no-glab-here"))
    context
  end

  step "GitLab answers a read of merge request {int}'s activity with another error on the notes alone",
       %{args: [number]} = context do
    context
    |> gitlab_conversation(number)
    |> gl_listing("commits", [[gl_commit("c1c1c1c", "Add totals", 5)]])
    |> gl_refuse(["/merge_requests/#{number}/discussions"], "glab: 502 Bad Gateway\n")
  end

  # GitLab gives the time its limit ends, on a clock the scenario moves.
  step "GitLab answers a read of merge request {int}'s activity with a rate limit",
       %{args: [number]} = context do
    clock = ExUnit.Callbacks.start_supervised!({Agent, fn -> 1_000_000 end}, id: make_ref())
    World.put_app_env(:gitlab_clock, fn -> Agent.get(clock, & &1) end)

    context
    |> gitlab_conversation(number)
    |> gl_limit(%{"Retry-After" => "120"})
    |> Map.put(:gl_clock, clock)
  end

  step "the MC reads merge request {int}", %{args: [number]} = context do
    assert number == context.gitlab.number
    {reply, context} = World.call(context, "pullRequests.activity", context.gitlab.ref)
    Map.put(context, :reply, reply)
  end

  step "the user is told GitLab's sign-in failed", context do
    assert {:error, message, %{"reason" => "cli-unauthenticated", "provider" => "gitlab"}} =
             context.reply

    assert message =~ "glab auth login"
    context
  end

  step "the user is told glab is not installed", context do
    assert {:error, message, %{"reason" => "cli-missing", "provider" => "gitlab"}} =
             context.reply

    assert message =~ "GitLab CLI (`glab`) is required"
    context
  end

  step "the rest of the activity shows, marked as partial", context do
    assert {:ok, activity} = context.reply
    assert %{"comments" => [], "commentsTruncated" => true} = activity
    assert [%{"oid" => "c1c1c1c"}] = activity["commits"]
    context
  end

  step "GitLab is asked again only after its backoff", context do
    # The read that met the limit says so, and when GitLab is asked again.
    assert {:error, message, _} = context.reply
    assert_in_delta resets_in(message), 120, 30
    assert merge_request_reads(context) != []

    # Held, unsent, until the Retry-After of 120 seconds has passed, and told the same.
    for method <- ~w(activity detail preview) do
      {reply, false} = gl_read(context, 1_060_000, "pullRequests." <> method)
      assert {:error, message, _} = reply
      assert_in_delta resets_in(message), 60, 30
    end

    assert {{:error, _, _}, false} = gl_read(context, 1_119_999)

    # Another GitLab host goes on.
    context = other_gitlab(context)
    {reply, context} = World.call(context, "pullRequests.activity", context.other_gitlab)
    assert {:ok, %{"author" => %{"login" => "tanuki"}}} = reply

    # What the user does goes out, and GitLab taking it does not end the wait.
    context = gl_recover(context)
    context = gl_mark(context, "src/cart.ts", true)
    assert {:ok, nil} = context.reply
    assert {{:error, _, _}, false} = gl_read(context, 1_119_999)
    assert {{:ok, _}, true} = gl_read(context, 1_120_000)

    # With no time given, or one no limit lasts until, 30 seconds doubling to 15 minutes.
    past = System.os_time(:second) - 3_600
    far = System.os_time(:second) + 400 * 86_400

    unhelpful = [
      %{},
      %{"RateLimit-Reset" => "#{past}"},
      %{"RateLimit-Reset" => "#{far}"},
      %{"Retry-After" => "soon"},
      %{"Retry-After" => "-5"},
      %{},
      %{}
    ]

    last =
      [30, 60, 120, 240, 480, 900, 900]
      |> Enum.zip(unhelpful)
      |> Enum.reduce(1_120_000, fn {seconds, headers}, at ->
        limited = gl_limit(context, headers)
        assert {{:error, _, _}, true} = gl_read(limited, at)
        assert {{:error, _, _}, false} = gl_read(limited, at + seconds * 1_000 - 1)
        at + seconds * 1_000
      end)

    # The time a RateLimit-Reset gives, by GitLab's own clock.
    limited =
      gl_limit(context, %{
        "Date" => "Tue, 01 Dec 2026 10:00:00 GMT",
        "RateLimit-Reset" => "#{DateTime.to_unix(~U[2026-12-01 10:00:45Z])}"
      })

    assert {{:error, _, _}, true} = gl_read(limited, last)
    context = gl_recover(context)
    assert {{:error, _, _}, false} = gl_read(context, last + 44_999)
    assert {{:ok, _}, true} = gl_read(context, last + 45_000)
    context
  end

  step "a GitLab merge request changes {int} files, the first one new and the second renamed",
       %{args: [count]} = context do
    # As GitLab says of a file it withheld nothing of, one with no changed lines too.
    whole = %{"too_large" => false, "collapsed" => false}

    files =
      for i <- 1..count do
        path = "src/file_#{i}.ts"

        case i do
          1 -> gl_file(path, "@@ -0,0 +1 @@\n+new\n", %{"new_file" => true, "a_mode" => "0"})
          2 -> gl_file(path, "", %{"old_path" => "src/old_2.ts", "renamed_file" => true})
          _ -> gl_file(path, "@@ -1 +1 @@\n-old\n+new\n")
        end
        |> Map.merge(whole)
      end

    context
    |> gitlab_conversation()
    |> gl_listing("diffs", Enum.chunk_every(files, 100))
  end

  step "the files arrive in {int} slices, each file under its own diff header",
       %{args: [count]} = context do
    assert length(context.slices) == count
    patch = Enum.map_join(context.slices, & &1["patch"])
    counts = patch_counts(patch)
    assert length(counts) == 150
    assert Enum.at(counts, 2) == {"src/file_3.ts", {1, 1}}
    refute Enum.any?(context.slices, & &1["truncated"])
    context
  end

  step "the new file is read from {string} and the renamed one says what it was called",
       %{args: [null]} = context do
    [%{"patch" => patch} | _] = context.slices

    assert patch =~
             "diff --git a/src/file_1.ts b/src/file_1.ts\nnew file mode 100644\n--- #{null}\n+++ b/src/file_1.ts\n@@ -0,0 +1 @@\n+new\n"

    assert patch =~
             "diff --git a/src/old_2.ts b/src/file_2.ts\nrename from src/old_2.ts\nrename to src/file_2.ts\n--- a/src/old_2.ts\n+++ b/src/file_2.ts\n"

    context
  end

  step "a GitLab merge request changes a file GitLab will not show for its size", context do
    context
    |> gitlab_conversation()
    |> gl_listing("diffs", [
      [
        gl_file("assets/big.json", "", %{"too_large" => true}),
        gl_file("src/cart.ts", "@@ -1 +1 @@\n-old\n+new\n")
      ]
    ])
  end

  step "that file is listed without its lines", context do
    assert [%{"patch" => patch}] = context.slices
    assert [{"assets/big.json", {0, 0}}, {"src/cart.ts", {1, 1}}] = patch_counts(patch)
    context
  end

  step "the slice says it was cut short", context do
    assert [%{"truncated" => true, "nextCursor" => nil}] = context.slices
    context
  end

  step "a GitLab merge request with the commit {string}", %{args: [sha]} = context do
    context
    |> gitlab_conversation()
    |> gl_listing("commits", [[gl_commit(String.pad_trailing(sha, 40, "0"), "Add tax", 5)]])
    |> gl_commit_changes(sha)
  end

  step "a GitLab merge request has more commits than are listed, {string} among the older ones",
       %{args: [sha]} = context do
    context
    |> gitlab_conversation()
    |> gl_listing("commits", thousand_commits())
    |> gl_holding(sha, %{"stdout" => [%{"iid" => 9}, %{"iid" => 5}]})
    |> gl_commit_changes(sha)
  end

  step ~r/^a GitLab merge request has more commits than are listed, and "(?<sha>[0-9a-f]+)" (?<where>.+)$/,
       %{args: [sha, where]} = context do
    failed = &%{"exit" => 1, "stderr" => "glab: #{&1}\n"}

    answer =
      case where do
        "belongs to another merge request" -> %{"stdout" => [%{"iid" => 9}]}
        "is no commit of the project" -> failed.("404 Commit Not Found (HTTP 404)")
        "is one GitLab fails to answer about" -> failed.("500 Internal Server Error (HTTP 500)")
      end

    # GitLab shows the changes of any commit it has: the refusal is the MC's.
    context
    |> gitlab_conversation()
    |> gl_listing("commits", thousand_commits())
    |> gl_holding(sha, answer)
    |> gl_commit_changes(sha)
  end

  # What GitLab answers when it is asked which merge requests hold the commit `sha`.
  defp gl_holding(context, sha, answer) do
    rule = %{"cmd" => "glab", "args" => ["/repository/commits/#{sha}/merge_requests"]}
    World.cli_rules(context, Map.merge(rule, answer))
  end

  defp gl_commit_changes(context, sha) do
    context
    |> World.cli_rules(%{
      "cmd" => "glab",
      "args" => ["/repository/commits/#{sha}/diff?per_page=100&page=1"],
      "stdout" => [
        gl_file("src/tax.ts", "@@ -0,0 +1 @@\n+export const rate = 0.2\n", %{"new_file" => true})
      ]
    })
    |> Map.put(:commit, sha)
  end

  @first_commit String.duplicate("f1", 20)

  # A commit, and its changes: https://docs.gitlab.com/api/commits/
  step "a GitLab commit with no parent that changes {string} and does not add it",
       %{args: [path]} = context do
    commit = "/repository/commits/#{@first_commit}"

    context
    |> gitlab_conversation()
    |> gl_listing("commits", [[gl_commit(@first_commit, "First", 5)]])
    |> World.cli_rules([
      %{
        "cmd" => "glab",
        "args" => ["#{commit}/diff?per_page=100&page=1"],
        "stdout" => [gl_file(path, "@@ -1 +1 @@\n-old\n+new\n")]
      },
      %{
        "cmd" => "glab",
        "args" => ["#{commit} "],
        "stdout" => %{"id" => @first_commit, "parent_ids" => []}
      }
    ])
    |> Map.put(:commit, @first_commit)
  end

  step "the user expands the unchanged lines of {string} in that commit",
       %{args: [path]} = context do
    {reply, context} =
      World.call(
        context,
        "pullRequests.diffFileContents",
        Map.merge(context.gitlab.ref, %{
          "commit" => context.commit,
          "changeType" => "change",
          "oldPath" => path,
          "newPath" => path
        })
      )

    Map.put(context, :reply, reply)
  end

  step "the user is told the commit reported no parent revision", context do
    assert {:error, _, %{"detail" => detail}} = context.reply
    assert detail == "Commit #{context.commit} reported no parent revision."
    # Neither side was asked for: there is nothing to compare the file with.
    assert World.cli_calls(context, "/repository/files/") == []
    context
  end

  step "the user opens the code of that commit", context do
    Map.put(context, :slices, diff_slices(context, %{"commit" => context.commit}))
  end

  step "a client asks for the code of that merge request at the commit {string}",
       %{args: [commit]} = context do
    body = Map.put(context.gitlab.ref, "commit", commit)
    assert {502, refused} = World.http_post(context, "/api/pull-requests/diff", body)
    Map.put(context, :told, refused["detail"])
  end

  step "a client asks for the code of GitLab merge request {word}", %{args: [number]} = context do
    body = Map.put(context.gitlab.ref, "number", JSON.decode!(number))
    assert {502, refused} = World.http_post(context, "/api/pull-requests/diff", body)
    Map.put(context, :told, refused["detail"])
  end

  step "GitLab was asked nothing", context do
    assert World.cli_calls(context) == []
    context
  end

  # Before 18.4 GitLab sends no `too_large` or `collapsed` keys (`gl_file/3` has none).
  step "a GitLab merge request from before GitLab 18.4 changes a file too large to show, adds an empty file and renames another",
       context do
    context
    |> gitlab_conversation()
    |> gl_listing("diffs", [
      [
        gl_file("assets/big.json", ""),
        gl_file("docs/empty.md", "", %{"new_file" => true, "a_mode" => "0"}),
        gl_file("src/cart.ts", "", %{"old_path" => "src/basket.ts", "renamed_file" => true})
      ]
    ])
  end

  step ~r/^a GitLab merge request from before GitLab 18.4 has two (?<kind>new|deleted|renamed|mode-changed) files, one empty and one too large to show$/,
       %{args: [kind]} = context do
    file = fn path ->
      gl_file(
        path,
        "",
        case kind do
          "new" -> %{"new_file" => true, "a_mode" => "0"}
          "deleted" -> %{"deleted_file" => true, "b_mode" => "0"}
          "renamed" -> %{"renamed_file" => true, "old_path" => "old/#{path}"}
          "mode-changed" -> %{"b_mode" => "100755"}
        end
      )
    end

    counts = [
      %{"path" => "docs/empty.md", "additions" => 0, "deletions" => 0},
      %{"path" => "db/seed.sql", "additions" => 9000, "deletions" => 12}
    ]

    context
    |> gitlab_conversation()
    |> gl_listing("diffs", [[file.("docs/empty.md"), file.("db/seed.sql")]])
    |> World.cli_rules(%{
      "cmd" => "glab",
      "args" => ["api graphql", "diffStats"],
      "stdout" => %{"data" => %{"project" => %{"mergeRequest" => %{"diffStats" => counts}}}}
    })
  end

  step "the large file is said to be left out, with how many lines it changes", context do
    assert [%{"truncated" => true} = slice] = context.slices
    assert {"db/seed.sql", {9000, 12}} in omitted(slice)
    assert [_] = World.cli_calls(context, "diffStats")
    context
  end

  step "nothing is said to be left out of the empty file", context do
    assert [%{"patch" => patch} = slice] = context.slices
    assert {"docs/empty.md", {0, 0}} in patch_counts(patch)
    refute List.keymember?(omitted(slice), "docs/empty.md", 0)
    context
  end

  step "a GitLab merge request from before GitLab 18.4 adds a file with nothing to show",
       context do
    added = gl_file("docs/notes.md", "", %{"new_file" => true, "a_mode" => "0"})
    context |> gitlab_conversation() |> gl_listing("diffs", [[added]])
  end

  step "GitLab cannot say how many lines its files change", context do
    gl_refuse(context, ["api graphql", "diffStats"], "glab: 500 Internal Server Error\n")
  end

  step "the withheld file is listed without its lines", context do
    assert [%{"patch" => patch}] = context.slices

    assert [{"assets/big.json", {0, 0}}, {"docs/empty.md", {0, 0}}, {"src/cart.ts", {0, 0}}] =
             patch_counts(patch)

    context
  end

  # As GitLab 18.4 and later send it, its keys saying nothing was withheld.
  step "a GitLab merge request changes the image {string}", %{args: [path]} = context do
    notice = "Binary files a/#{path} and b/#{path} differ\n"

    context
    |> gitlab_conversation()
    |> gl_listing("diffs", [
      [gl_file(path, notice, %{"too_large" => false, "collapsed" => false})]
    ])
    |> Map.put(:image, path)
  end

  step "the image is a binary change with no lines", context do
    assert [%{"patch" => patch}] = context.slices
    path = context.image

    # As git writes it: the notice in place of the `---`/`+++` lines.
    assert patch ==
             "diff --git a/#{path} b/#{path}\nBinary files a/#{path} and b/#{path} differ\n"

    context
  end

  step "the slice is not cut short", context do
    assert [%{"truncated" => false, "nextCursor" => nil}] = context.slices
    context
  end

  step "a GitLab merge request with ten full pages of commits", context do
    context |> gitlab_conversation() |> gl_listing("commits", thousand_commits())
  end

  # Newest first, as GitLab lists them: commit 1100 down to 101 of 1100.
  defp thousand_commits do
    for page <- 1..10 do
      for i <- 1..100 do
        n = 1101 - ((page - 1) * 100 + i)
        gl_commit("c#{n}", "Commit #{n}", n)
      end
    end
  end

  step "the newest thousand commits are listed oldest first", context do
    commits = context.activity["commits"]
    assert length(commits) == 1000
    assert [%{"oid" => "c101"} | _] = commits
    assert %{"oid" => "c1100"} = List.last(commits)
    context
  end

  step "the user asks for its stack", context do
    {reply, context} = World.call(context, "pullRequests.stack", context.gitlab.ref)
    Map.put(context, :reply, reply)
  end

  step "it is in no stack and GitLab was not asked for one", context do
    assert {:ok, nil} = context.reply
    assert World.cli_calls(context) == []
    context
  end

  # --- code ----------------------------------------------------------------------------------

  step "pull request {int} has the commit {string}", %{args: [number, sha]} = context do
    assert number == context.pr_number
    full = String.pad_trailing(sha, 40, "0")

    context
    |> commit_list(number, [[full]])
    |> commit_changes(full)
  end

  step "pull request {int} has more commits than GitHub lists, {string} among the unlisted",
       %{args: [number, sha]} = context do
    assert number == context.pr_number
    full = String.pad_trailing(sha, 40, "0")

    context
    |> over_listed_commits(number)
    |> compared(String.slice(sha, 0, 7), full, 0, 3)
    |> commit_changes(full)
  end

  step ~r/^pull request (?<number>\d+) has more commits than GitHub lists, and "(?<sha>[0-9a-f]+)" (?<where>.+)$/,
       %{args: [number, sha, where]} = context do
    assert String.to_integer(number) == context.pr_number
    full = String.pad_trailing(sha, 40, "0")
    context = over_listed_commits(context, context.pr_number)

    case String.trim(where) do
      # Not in the head's history: the comparison finds commits of its own.
      "is on another branch" ->
        compared(context, sha, full, 2, 1)

      # In the head's history, and in the base's too.
      "is in the base branch" ->
        compared(context, sha, full, 0, 0)

      "is no commit of the project" ->
        World.cli_rules(context, %{
          "args" => ["compare/#{Shared.pr_sha()}...#{sha}?"],
          "exit" => 1,
          "stderr" => "gh: Not Found (HTTP 404)"
        })
    end
  end

  step "the user has read the conversation of pull request {int}", %{args: [number]} = context do
    assert number == context.pr_number
    read_activity(context)
  end

  step "the user opens the code of a commit it lists", context do
    assert [_, %{"oid" => commit}] = context.activity["commits"]
    context = commit_changes(context, commit)
    Map.put(context, :slices, diff_slices(context, %{"commit" => commit}))
  end

  step "that commit's changes are shown without reading the commits again", context do
    assert [%{"patch" => patch}] = context.slices
    assert patch_counts(patch) == [{"src/tax.ts", {1, 0}}]
    assert World.cli_calls(context, "/commits?per_page") == []
    context
  end

  step "GitHub fails to list the commits of pull request {int} with {string}",
       %{args: [number, message]} = context do
    assert number == context.pr_number

    World.cli_rules(context, %{
      "args" => ["pulls/#{number}/commits?"],
      "exit" => 1,
      "stderr" => message
    })
  end

  step "the user opens the code of pull request {int} at the commit {string}",
       %{args: [number, commit]} = context do
    assert number == context.pr_number
    Map.put(context, :slices, diff_slices(context, %{"commit" => commit}))
  end

  step "the changes of commit {string} are shown", %{args: [sha]} = context do
    full = String.pad_trailing(sha, 40, "0")
    assert [%{"patch" => patch, "nextCursor" => nil}] = context.slices
    assert patch_counts(patch) == [{"src/tax.ts", {1, 0}}]
    # Asked by the full id: a short one could name a commit of another branch too.
    assert [_] = World.cli_calls(context, "repos/acme/shop/commits/#{full}?")
    context
  end

  step "opening commit {string} again does not look it up again", %{args: [sha]} = context do
    lookups = fn ->
      Enum.flat_map(["/commits?per_page", "/compare/"], &World.cli_calls(context, &1))
    end

    before = lookups.()
    assert [%{"patch" => patch}] = diff_slices(context, %{"commit" => sha})
    assert patch_counts(patch) == [{"src/tax.ts", {1, 0}}]
    assert lookups.() == before
    context
  end

  step "GitHub was not asked for the changes of {string}", %{args: [sha]} = context do
    assert World.cli_calls(context, "repos/acme/shop/commits/#{sha}") == []
    context
  end

  step "a client expands {string} of pull request {int} at the commit {string}",
       %{args: [path, number, commit]} = context do
    assert number == context.pr_number

    {reply, context} =
      World.call(
        context,
        "pullRequests.diffFileContents",
        Map.merge(Shared.pr_ref(context), %{
          "commit" => commit,
          "changeType" => "change",
          "oldPath" => path,
          "newPath" => path
        })
      )

    assert {:error, _, %{"detail" => detail}} = reply
    Map.put(context, :told, detail)
  end

  step "no contents of {string} were read", %{args: [path]} = context do
    assert World.cli_calls(context, "contents/#{path}") == []
    assert World.cli_calls(context, "repos/acme/shop/commits/") == []
    context
  end

  step "pull request {int} changes {int} files", %{args: [number, count]} = context do
    assert number == context.pr_number
    files = for i <- 1..count, do: changed_file(i)

    rules =
      for {page, n} <- Enum.with_index(Enum.chunk_every(files, 100), 1),
          do: %{"args" => ["pulls/#{number}/files?per_page=100&page=#{n}"], "stdout" => page}

    # The same files' viewed marks, a GraphQL page of a hundred at a time.
    viewed_rules =
      files
      |> Enum.map(& &1["filename"])
      |> Enum.chunk_every(100)
      |> Enum.with_index(1)
      |> Enum.map(fn {paths, page} ->
        last? = page * 100 >= count

        %{
          "args" => ["api graphql"],
          "stdin" => [
            "viewerViewedState",
            if(page == 1, do: "\"after\":null", else: "\"after\":\"vc#{page - 1}\"")
          ],
          "stdout" => %{
            "data" => %{
              "repository" => %{
                "pullRequest" => %{
                  "files" => %{
                    "pageInfo" => %{
                      "hasNextPage" => not last?,
                      "endCursor" => if(last?, do: nil, else: "vc#{page}")
                    },
                    "nodes" =>
                      for(path <- paths, do: %{"path" => path, "viewerViewedState" => "VIEWED"})
                  }
                }
              }
            }
          }
        }
      end)

    context
    |> Map.put(:changed_files, files)
    |> file_lines(files)
    |> World.cli_rules(
      [
        %{
          "args" => ["pr diff #{number}"],
          "exit" => 1,
          "stderr" => "HTTP 406: Sorry, the diff exceeded the maximum number of files (300)."
        }
        | rules
      ] ++ viewed_rules
    )
  end

  step "the user opens its code", context do
    {status, body} = World.http_post(context, "/api/pull-requests/diff", Shared.pr_ref(context))
    context = Map.put(context, :diff_read, {status, body})

    if status == 200 do
      slices =
        case body["nextCursor"] do
          nil -> [body]
          next -> [body | diff_slices(context, %{}, next)]
        end

      Map.put(context, :slices, slices)
    else
      context
    end
  end

  step "the files arrive in slices and every file's line counts are known", context do
    assert length(context.slices) == 5
    assert Enum.all?(Enum.drop(context.slices, -1), &(&1["truncated"] or &1["nextCursor"]))

    counted =
      context.slices
      |> Enum.flat_map(&(patch_counts(&1["patch"]) ++ omitted(&1)))
      |> Enum.reduce(%{}, fn {path, counts}, acc ->
        Map.update(acc, path, counts, &merge_counts(&1, counts))
      end)

    expected =
      for f <- context.changed_files,
          into: %{},
          do: {f["filename"], {f["additions"], f["deletions"]}}

    assert counted == expected
    context
  end

  step "the user scopes the code of pull request {int} to one of its commits",
       %{args: [number]} = context do
    assert number == context.pr_number
    context = read_activity(context)
    assert [_, %{"oid" => commit}] = context.activity["commits"]

    context =
      World.cli_rules(context, [
        %{
          "args" => ["commits/#{commit}?per_page=100&page=1", "--jq"],
          "stdout" => [
            %{
              "filename" => "src/tax.ts",
              "status" => "added",
              "patch" => "@@ -0,0 +1 @@\n+export const rate = 0.2",
              "additions" => 1,
              "deletions" => 0
            }
          ]
        }
      ])

    context
    |> Map.put(:commit, commit)
    |> Map.put(:slices, diff_slices(context, %{"commit" => commit}))
  end

  step "only that commit's changes are shown", context do
    assert [%{"patch" => patch, "nextCursor" => nil}] = context.slices
    assert patch_counts(patch) == [{"src/tax.ts", {1, 0}}]
    # Its changes are read once; GitLab may be asked whose commit it is as well.
    assert [_] = World.cli_calls(context, ~r"commits/#{context.commit}(/diff)?\?")
    assert World.cli_calls(context, "pr diff") == []
    context
  end

  step "the user expands the unchanged lines around a change in {string}",
       %{args: [path]} = context do
    old = context[:expand_old] || "export const total = (items) => sum(items)\n"
    new = context[:expand_new] || "export const total = (items) => round(sum(items))\n"

    context =
      World.cli_rules(context, [
        %{
          "args" => ["repos/acme/shop/pulls/42", "--jq"],
          "stdout" => context[:expand_refs] || "#{@base}\t#{Shared.pr_sha()}\n"
        },
        %{
          "args" => ["pulls/42/files?per_page=100&page=1"],
          "stdout" => [%{"filename" => path, "status" => "modified"}]
        },
        %{"args" => ["contents/#{path}?ref=#{@base}"], "stdout" => old},
        %{"args" => ["contents/#{path}?ref=#{Shared.pr_sha()}"], "stdout" => new}
      ])

    context
    |> Map.put(:sides, {old, new})
    |> call("pullRequests.diffFileContents", %{
      "changeType" => "change",
      "oldPath" => path,
      "newPath" => path
    })
  end

  step "the file's contents on both sides are shown", context do
    {old, new} = context.sides
    assert {:ok, %{"oldContents" => ^old, "newContents" => ^new}} = context.reply
    context
  end

  # --- permissions, dismissals, verdicts ---------------------------------------------------

  step "the user looks at what they may do on pull request {int}", %{args: [number]} = context do
    assert number == context.pr_number
    Map.put(context, :detail, Shared.pr_detail!(context))
  end

  step "commenting, approving and requesting changes are offered", context do
    permissions = context.detail["viewerPermissions"]
    assert permissions["comment"] == true
    assert "approve" in permissions["verdicts"]
    assert "request-changes" in permissions["verdicts"]
    context
  end

  step "the user replies with only spaces", context do
    call(context, "pullRequests.replyToThread", %{
      "threadId" => context.thread_id,
      "body" => "   "
    })
  end

  step "the user edits the comment to only spaces", context do
    call(context, "pullRequests.updateComment", %{
      "commentId" => context.mine["id"],
      "kind" => context.mine["kind"],
      "body" => "   "
    })
  end

  step "the comment still reads {string}", %{args: [body]} = context do
    # Nothing was sent to the host, and the conversation still has the old words.
    assert context
           |> World.cli_calls("api graphql")
           |> Enum.filter(&(JSON.decode!(&1["stdin"])["query"] =~ "updateIssueComment(")) == []

    context = read_activity(context)
    assert comment(context, body)
    context
  end

  step "a review on pull request {int} that was dismissed with the reason {string}",
       %{args: [number, reason]} = context do
    assert number == context.pr_number

    context
    |> Map.put(:dismissal, reason)
    |> put_in([:review, :dismissal], reason)
    |> answer_review()
  end

  step "the review is shown as dismissed with that reason", context do
    assert %{"reviewState" => "DISMISSED", "body" => body} =
             Enum.find(context.activity["comments"], &(&1["id"] == "R_2"))

    assert body == context.dismissal
    context
  end

  step "a bot review on pull request {int} that was dismissed with the reason {string}",
       %{args: [number, reason]} = context do
    assert number == context.pr_number

    context
    |> Map.put(:dismissal, reason)
    |> put_in([:review, :dismissal], reason)
    |> answer_review()
  end

  step "the review's own text is only an HTML comment", context do
    context |> put_in([:review, :dismissed_body], "<!-- bot marker -->") |> answer_review()
  end

  step "the review is shown with the reason {string}", %{args: [reason]} = context do
    assert %{"reviewState" => "DISMISSED", "body" => ^reason} =
             Enum.find(context.activity["comments"], &(&1["id"] == "R_2"))

    context
  end

  step "twelve people reacted with a heart to a comment on pull request {int}",
       %{args: [number]} = context do
    assert number == context.pr_number

    group = %{
      "content" => "HEART",
      "viewerHasReacted" => false,
      "reactors" => %{
        "totalCount" => 12,
        # The MC asks GitHub for ten names at most (`reactors(first: 10)`).
        "nodes" => for(i <- 1..10, do: %{"login" => "user#{i}"})
      }
    }

    context
    |> update_in([:review, :threads], fn [t | rest] ->
      [put_in(t, ["comments", "nodes", Access.at(0), "reactionGroups"], [group]) | rest]
    end)
    |> answer_review()
  end

  step "the heart shows a count of 12", context do
    assert %{"content" => "heart", "count" => 12} = heart(context)
    context
  end

  step "at most ten of the people who reacted are named", context do
    assert length(heart(context)["actors"]) <= 10
    context
  end

  defp heart(context) do
    %{"reactions" => reactions} =
      Enum.find(context.activity["comments"], &(&1["id"] == "RC_T1"))

    Enum.find(reactions, &(&1["content"] == "heart"))
  end

  step "the host reports no review decision for pull request {int}",
       %{args: [number]} = context do
    assert number == context.pr_number
    Map.put(context, :latest_reviews, [])
  end

  step ~r/^"(?<login>[^"]+)" last approved it and nobody asked for changes$/,
       %{args: [login]} = context do
    answer_summary(context, [%{"author" => %{"login" => login}, "state" => "APPROVED"}])
  end

  step ~r/^"(?<approver>[^"]+)" last approved it and "(?<changer>[^"]+)" last asked for changes$/,
       %{args: [approver, changer]} = context do
    answer_summary(context, [
      %{"author" => %{"login" => approver}, "state" => "APPROVED"},
      %{"author" => %{"login" => changer}, "state" => "CHANGES_REQUESTED"}
    ])
  end

  # Both reads a verdict comes from: the detail read, and `gh pr view --json <detail
  # fields>`, as `pullRequests.summary` reads it by itself.
  defp answer_summary(context, latest_reviews) do
    number = context.pr_number

    context
    |> Shared.reshape_pr(%{"latestReviews" => %{"nodes" => latest_reviews}})
    |> World.cli_rules([
      %{
        "args" => ["pr view #{number}", "latestReviews,labels,statusCheckRollup,body"],
        "stdout" => %{
          "number" => number,
          "title" => "Add the tax table",
          "url" => "https://github.com/#{context.pr_repository}/pull/#{number}",
          "author" => %{"login" => "octocat"},
          "headRefName" => "feature/#{number}",
          "baseRefName" => "main",
          "state" => "OPEN",
          "isDraft" => false,
          "reviewDecision" => nil,
          "additions" => 10,
          "deletions" => 2,
          "createdAt" => "2026-09-01T00:00:00Z",
          "updatedAt" => "2026-09-02T00:00:00Z",
          "latestReviews" => latest_reviews,
          "labels" => [],
          "statusCheckRollup" => []
        }
      }
    ])
  end

  step ~r/^the verdict of the pull request is (?<verdict>.+)$/, %{args: [verdict]} = context do
    expected = %{"approved" => "approved", "needing changes" => "changes-requested"}[verdict]
    {reply, context} = World.call(context, "pullRequests.summary", Shared.pr_ref(context))
    assert {:ok, %{"reviewDecision" => ^expected}} = reply
    assert World.cli_calls(context, "pr view") == []

    # Once what opening it read is too old to answer, the summary is read by itself.
    context = Shared.clock_at(context, 16_000)
    {reply, context} = World.call(context, "pullRequests.summary", Shared.pr_ref(context))
    assert {:ok, %{"reviewDecision" => ^expected}} = reply
    assert [_] = World.cli_calls(context, "pr view")
    context
  end

  # --- what a maintainer hid ------------------------------------------------------------------

  step "a GitHub pull request where a maintainer hid a review requesting changes by {string} and one of its comments",
       %{args: [login]} = context do
    by = %{"author" => %{"login" => login}, "isMinimized" => true, "body" => "Buy my tax app."}

    review =
      Map.merge(by, %{
        "id" => "R_S",
        "state" => "CHANGES_REQUESTED",
        "submittedAt" => "2026-09-06T00:00:00Z"
      })

    comment = Map.merge(by, %{"id" => "IC_S", "createdAt" => "2026-09-06T00:00:00Z"})
    line = Map.merge(comment, %{"id" => "RC_S", "reactionGroups" => []})

    context
    |> put_in([:review, :spam], %{reviews: [review], comments: [comment]})
    |> update_in([:review, :threads], fn [thread | rest] ->
      [
        update_in(thread, ["comments"], fn comments ->
          %{comments | "totalCount" => 2, "nodes" => comments["nodes"] ++ [line]}
        end)
        | rest
      ]
    end)
    |> answer_review()
    |> answer_summary([Map.delete(review, "isMinimized")])
    |> Shared.reshape_pr(%{"latestReviews" => %{"nodes" => [review]}})
    |> World.cli_rules([
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestLatestReviews"],
        "stdout" => %{
          "data" => %{
            "repository" => %{"pullRequest" => %{"latestReviews" => %{"nodes" => [review]}}}
          }
        }
      }
    ])
    |> Map.put(:spammer, login)
  end

  step "the user reads the pull request's reviews and comments", context do
    context |> read_activity() |> Map.put(:detail, Shared.pr_detail!(context))
  end

  step "the hidden review and comment are not listed", context do
    activity = context.activity
    ids = Enum.map(activity["comments"], & &1["id"])
    assert "IC_1" in ids and "R_1" in ids
    assert Enum.filter(ids, &(&1 in ~w(R_S IC_S RC_S))) == []

    assert %{"commentCount" => 1, "comments" => [%{"id" => "RC_T1"}]} =
             Enum.find(activity["reviewThreads"], &(&1["id"] == "T1"))

    assert activity["commentCount"] == length(ids)
    context
  end

  step "{string} is not listed as a reviewer", %{args: [login]} = context do
    assert login == context.spammer
    refute login in Enum.map(context.activity["reviewers"], & &1["login"])
    context
  end

  step "the hidden review does not make the pull request {string}",
       %{args: ["changes requested"]} = context do
    assert context.detail["reviewDecision"] == nil

    # Read by itself, once what opening it read is too old to answer.
    context = context |> Shared.clock_at(0) |> Shared.clock_at(16_000)
    {reply, context} = World.call(context, "pullRequests.summary", Shared.pr_ref(context))
    assert {:ok, summary} = reply
    assert [_] = World.cli_calls(context, "latestReviews,labels,statusCheckRollup,body")
    assert summary["reviewDecision"] == nil
    context
  end

  step "the branch of pull request {int} has a commit that merged the base branch in",
       %{args: [number]} = context do
    assert number == context.pr_number
    context |> put_in([:review, :merge_commit], true) |> answer_review()
  end

  step "the user opens the timeline of pull request {int}", %{args: [number]} = context do
    assert number == context.pr_number
    read_activity(context)
  end

  step "that commit is listed without line counts", context do
    [_, merge] = context.activity["commits"]
    refute Map.has_key?(merge, "additions")
    refute Map.has_key?(merge, "deletions")
    context
  end

  step "the other commits keep theirs", context do
    assert [%{"additions" => 1, "deletions" => 0} | _] = context.activity["commits"]
    context
  end

  step ~r/^a comment on pull request (?<number>\d+) by (?:the app )?"(?<login>[^"]+)", for whom the host sent no picture$/,
       %{args: [number, login]} = context do
    assert String.to_integer(number) == context.pr_number
    typename = if String.ends_with?(login, "[bot]"), do: "Bot", else: "User"

    context
    |> Map.put(:comment_login, login)
    |> put_in([:review, :extra_comment], {login, typename})
    |> answer_review()
  end

  step ~r/^the picture GitHub keeps for "(?<login>[^"]+)" is used$/,
       %{args: [login]} = context do
    author = comment_author(context, login)
    assert author["avatarUrl"] == "https://github.com/#{login}.png?size=80"
    context
  end

  step "no picture is made up, and the author is a bot", context do
    author = comment_author(context, context.comment_login)
    assert author["avatarUrl"] == nil
    assert author["isBot"] == true
    context
  end

  defp comment_author(context, login) do
    %{"author" => author} =
      Enum.find(context.activity["comments"], &(&1["author"] && &1["author"]["login"] == login))

    author
  end

  # --- checks --------------------------------------------------------------------------------

  # One run of a check as GitHub's GraphQL gives it, in workflow `workflow` when named.
  defp run(name, status, fields \\ %{}) do
    Map.merge(%{"__typename" => "CheckRun", "name" => name, "status" => status}, fields)
  end

  defp in_workflow(run, workflow) do
    Map.put(run, "checkSuite", %{"workflowRun" => %{"workflow" => %{"name" => workflow}}})
  end

  defp answer_checks(context, runs) do
    context
    |> Map.put(:check_runs, runs)
    |> Shared.reshape_pr(%{"commits" => Shared.pr_commits(runs)})
  end

  defp read_checks(context) do
    {reply, context} = World.call(context, "pullRequests.checks", Shared.pr_ref(context))
    assert {:ok, %{"checks" => checks}} = reply
    Map.merge(context, %{reply: reply, checks: checks})
  end

  step "the user reads the pull request's checks", context do
    read_checks(context)
  end

  step "the user reads its checks", context do
    read_checks(context)
  end

  step "a check {string} ran twice on pull request {int} and the second run is newer",
       %{args: [name, number]} = context do
    assert number == context.pr_number

    answer_checks(context, [
      run(name, "COMPLETED", %{
        "conclusion" => "FAILURE",
        "completedAt" => "2026-09-01T00:00:00Z"
      }),
      run("lint", "COMPLETED", %{
        "conclusion" => "SUCCESS",
        "completedAt" => "2026-09-02T00:00:00Z"
      }),
      run(name, "COMPLETED", %{
        "conclusion" => "SUCCESS",
        "completedAt" => "2026-09-03T00:00:00Z"
      })
    ])
    |> Map.put(:check_name, name)
  end

  step "{string} is listed once with the state of the newer run", %{args: [name]} = context do
    assert [%{"name" => ^name, "status" => "success"}] =
             Enum.filter(context.checks, &(&1["name"] == name))

    context
  end

  step "it stays at the position of the first run", context do
    assert [%{"name" => name}, %{"name" => "lint"}] = context.checks
    assert name == context.check_name
    context
  end

  step "a check passed at {string}", %{args: [at]} = context do
    Map.put(context, :passed_at, at)
  end

  step "it failed again at {string}", %{args: [at]} = context do
    answer_checks(context, [
      run("build", "COMPLETED", %{"conclusion" => "SUCCESS", "completedAt" => context.passed_at}),
      run("build", "COMPLETED", %{"conclusion" => "FAILURE", "completedAt" => at})
    ])
  end

  step "the check is shown as failed", context do
    assert [%{"name" => "build", "status" => "failure"}] = context.checks
    context
  end

  step ~r/^the check "(?<name>[^"]+)" of pull request (?<number>\d+) has a finished passing run and a run that (?<live>.+)$/,
       %{args: [name, number, live]} = context do
    assert String.to_integer(number) == context.pr_number

    live_run =
      case live do
        "is still running" ->
          run(name, "IN_PROGRESS", %{"startedAt" => "2026-09-01T00:00:00Z"})

        "is queued with no start time" ->
          run(name, "QUEUED")
      end

    passed =
      run(name, "COMPLETED", %{
        "conclusion" => "SUCCESS",
        "completedAt" => "2026-09-02T00:00:00Z"
      })

    context
    |> Map.merge(%{check_name: name, live_run: live_run, passed_run: passed})
    |> answer_checks([passed, live_run])
    |> answer_rollup()
  end

  # The same runs as `gh pr view --json statusCheckRollup` gives them, for the summary.
  defp answer_rollup(context) do
    rollup =
      Enum.map([context.passed_run, context.live_run], fn run ->
        run
        |> Map.delete("checkSuite")
        |> Map.put("workflowName", nil)
      end)

    number = context.pr_number

    World.cli_rules(context, [
      %{
        "args" => ["pr view #{number}", "latestReviews,labels,statusCheckRollup,body"],
        "stdout" => %{
          "number" => number,
          "title" => "Add the tax table",
          "url" => "https://github.com/#{context.pr_repository}/pull/#{number}",
          "author" => %{"login" => "octocat"},
          "headRefName" => "feature/#{number}",
          "baseRefName" => "main",
          "state" => "OPEN",
          "isDraft" => false,
          "additions" => 10,
          "deletions" => 2,
          "createdAt" => "2026-09-01T00:00:00Z",
          "updatedAt" => "2026-09-02T00:00:00Z",
          "latestReviews" => [],
          "labels" => [],
          "statusCheckRollup" => rollup
        }
      }
    ])
  end

  step "the checks of pull request {int} are read, in either order",
       %{args: [number]} = context do
    assert number == context.pr_number
    context = read_checks(context)
    first = context.checks

    context =
      context
      |> answer_checks([context.live_run, context.passed_run])
      |> read_checks()

    Map.put(context, :both_checks, [first, context.checks])
  end

  step "{string} is listed once as pending", %{args: [name]} = context do
    for checks <- context.both_checks do
      assert [%{"name" => ^name, "status" => "pending"}] =
               Enum.filter(checks, &(&1["name"] == name))
    end

    context
  end

  step "a watch on pull request {int} does not wake the agent with {string}",
       %{args: [number, _said]} = context do
    assert number == context.pr_number
    {reply, context} = World.call(context, "pullRequests.summary", Shared.pr_ref(context))
    assert {:ok, summary} = reply
    assert summary["checksState"] == "pending"

    heard = %{"state" => "open", "checksState" => "failing", "checksFailed" => true}

    snapshot = %{
      "state" => summary["state"],
      "checksState" => summary["checksState"],
      "mergeability" => summary["mergeability"]
    }

    refute :checks_passing in HalC2.PullRequests.Wakes.changes(heard, snapshot)
    context
  end

  step "the workflows {string} and {string} each have a check named {string}",
       %{args: [first, second, name]} = context do
    answer_checks(context, [
      run(name, "COMPLETED", %{"conclusion" => "SUCCESS"}) |> in_workflow(first),
      run(name, "COMPLETED", %{"conclusion" => "SUCCESS"}) |> in_workflow(second)
    ])
  end

  step "the checks are listed as {string} and {string}", %{args: [first, second]} = context do
    assert Enum.map(context.checks, & &1["name"]) == [first, second]
    context
  end

  step "pull request {int} has the check {string} of workflow {string}, which failed",
       %{args: [number, name, workflow]} = context do
    assert number == context.pr_number

    Map.put(context, :check_runs, [
      run(name, "COMPLETED", %{
        "conclusion" => "FAILURE",
        "completedAt" => "2026-09-01T00:00:00Z"
      })
      |> in_workflow(workflow)
    ])
  end

  step "the check {string} of workflow {string}, which passed",
       %{args: [name, workflow]} = context do
    runs =
      context.check_runs ++
        [
          run(name, "COMPLETED", %{
            "conclusion" => "SUCCESS",
            "completedAt" => "2026-09-02T00:00:00Z"
          })
          |> in_workflow(workflow)
        ]

    answer_checks(context, runs)
  end

  step "both checks are listed, and the failure is not hidden by the newer pass", context do
    by_name = Map.new(context.checks, &{&1["name"], &1["status"]})
    assert by_name == %{"Linux tests" => "failure", "tests" => "success"}
    context
  end

  step "pull request {int} comes from a fork and its workflows are awaiting approval",
       %{args: [number]} = context do
    assert number == context.pr_number
    sha = Shared.pr_sha()

    context
    |> Shared.reshape_pr(%{
      "isCrossRepository" => true,
      "headRepositoryOwner" => %{"login" => "forker"}
    })
    |> World.cli_rules([
      %{
        "args" => ["pr list", "--head feature/#{number}"],
        "stdout" => [
          %{
            "number" => number,
            "headRefOid" => sha,
            "isCrossRepository" => true,
            "headRepositoryOwner" => %{"login" => "forker"}
          }
        ]
      },
      %{
        "args" => ["run list", "--commit #{sha}"],
        "stdout" => [
          %{
            "databaseId" => 99,
            "workflowName" => "CI",
            "url" => "https://github.com/acme/shop/actions/runs/99"
          }
        ]
      }
    ])
  end

  step "the waiting workflows are listed as action-required", context do
    assert %{"name" => "CI", "status" => "action-required"} =
             Enum.find(context.checks, &(&1["name"] == "CI"))

    context
  end

  step "the pull request is not reported as passing", context do
    refute Enum.all?(context.checks, &(&1["status"] == "success"))
    assert Enum.any?(context.checks, &(&1["status"] == "action-required"))
    context
  end

  step "pull request {int} has 130 checks and the first 100 of them passed",
       %{args: [number]} = context do
    assert number == context.pr_number
    checks = for i <- 1..130, do: named_run(i, if(i == 101, do: "FAILURE", else: "SUCCESS"))

    context
    |> Map.put(:all_checks, checks)
    |> answer_paged_checks(checks, Shared.pr_sha())
  end

  step "the 101st failed", context do
    # Part of the setup above: run 101 is the failing one.
    assert Enum.at(context.all_checks, 100)["conclusion"] == "FAILURE"
    context
  end

  defp named_run(i, conclusion) do
    %{
      "__typename" => "CheckRun",
      "name" => "check#{i}",
      "status" => "COMPLETED",
      "conclusion" => conclusion,
      "completedAt" => "2026-09-01T00:00:00Z"
    }
  end

  # The detail's first page of contexts says there are more; the rest are read
  # through `gh pr view --json statusCheckRollup,headRefOid` at head `view_head`.
  defp answer_paged_checks(context, checks, view_head) do
    first = %{
      "nodes" => [
        %{
          "commit" => %{
            "statusCheckRollup" => %{
              "contexts" => %{
                "nodes" => Enum.take(checks, 100),
                "pageInfo" => %{"hasNextPage" => true}
              }
            }
          }
        }
      ]
    }

    rollup =
      for c <- checks do
        %{
          "__typename" => "CheckRun",
          "name" => c["name"],
          "status" => c["status"],
          "conclusion" => c["conclusion"],
          "startedAt" => "2026-09-01T00:00:00Z",
          "completedAt" => c["completedAt"]
        }
      end

    context
    |> Shared.reshape_pr(%{"commits" => first})
    |> World.cli_rules([
      %{
        "args" => ["pr view #{context.pr_number}", "statusCheckRollup,headRefOid"],
        "stdout" => %{"headRefOid" => view_head, "statusCheckRollup" => rollup}
      }
    ])
  end

  step "all 130 checks are read", context do
    assert length(context.checks) == 130
    context
  end

  step "the pull request is reported as failing", context do
    assert Enum.any?(context.checks, &(&1["status"] == "failure"))
    context
  end

  step "pull request {int} has more checks than one read holds", %{args: [number]} = context do
    assert number == context.pr_number
    checks = for i <- 1..130, do: named_run(i, "SUCCESS")
    Map.put(context, :all_checks, checks)
  end

  step "the author pushes while the rest of the checks are being read", context do
    pushed = String.duplicate("a", 40)
    answer_paged_checks(context, context.all_checks, pushed)
  end

  step "the read fails with {string}", %{args: [message]} = context do
    assert {:error, _error, detail} = context.reply
    assert detail["detail"] == message or detail["message"] =~ message
    context
  end

  step "the checks of the older push are not shown as the checks of the new one", context do
    assert {:error, _, _} = context.reply
    context
  end

  # --- diffs, expansion and viewed marks -----------------------------------------------------

  step "line 12 of {string} was removed in pull request {int} and a different line 12 was added",
       %{args: [path, number]} = context do
    assert number == context.pr_number

    Map.put(context, :line_comments, [
      %{
        "path" => path,
        "body" => "This removal loses the rounding.",
        "position" => %{"kind" => "deleted", "oldLine" => 12}
      }
    ])
  end

  step "the user comments on the removed line 12 and submits the review", context do
    call(context, "pullRequests.submitReview", %{
      "verdict" => "comment",
      "body" => "",
      "comments" => context.line_comments
    })
  end

  step "the comment arrives on the removed line", context do
    assert {:ok, _} = context.reply
    assert [call] = World.cli_calls(context, "pulls/42/reviews")

    assert [%{"line" => 12, "side" => "LEFT", "path" => "src/cart.ts"}] =
             JSON.decode!(call["stdin"])["comments"]

    context
  end

  step "the user wrote 3 line comments and a summary for pull request {int}",
       %{args: [number]} = context do
    assert number == context.pr_number

    comments =
      for line <- [12, 20, 31] do
        %{
          "path" => "src/cart.ts",
          "body" => "Remark on line #{line}.",
          "position" => %{"kind" => "added", "newLine" => line}
        }
      end

    Map.merge(context, %{line_comments: comments, summary: "Nearly there."})
  end

  step "the user submits the review with the verdict {string}", %{args: [verdict]} = context do
    call(context, "pullRequests.submitReview", %{
      "verdict" => String.replace(verdict, " ", "-"),
      "body" => context.summary,
      "comments" => context.line_comments
    })
  end

  step "GitHub receives the comments, the summary and the verdict in one request", context do
    assert {:ok, _} = context.reply
    assert [call] = World.cli_calls(context, "pulls/42/reviews")
    sent = JSON.decode!(call["stdin"])
    assert sent["event"] == "COMMENT"
    assert sent["body"] == context.summary
    assert length(sent["comments"]) == 3
    context
  end

  step "nobody else sees any of them before that request is accepted", context do
    # The one reviews request is the only write the MC made to GitHub.
    writes =
      Enum.filter(World.cli_calls(context), fn call ->
        Enum.join(call["args"], " ") =~ ~r/--method POST|pr comment/
      end)

    assert length(writes) == 1
    context
  end

  @main_tip "2222222222222222222222222222222222222222"

  step "main gained lines in {string} after pull request {int} branched from it",
       %{args: [path, number]} = context do
    assert number == context.pr_number

    # What the file reads at main's tip now, which expanding must not use.
    World.cli_rules(context, [
      %{
        "args" => ["contents/#{path}?ref=#{@main_tip}"],
        "stdout" =>
          "export const gained = true\nexport const total = (items) => round(sum(items))\n"
      }
    ])
  end

  step "the unchanged lines are shown", context do
    {old, new} = context.sides
    assert {:ok, %{"oldContents" => ^old, "newContents" => ^new}} = context.reply
    context
  end

  step "the old side is {string} as it was at the merge base, not at main's tip",
       %{args: [path]} = context do
    assert [_] = World.cli_calls(context, "contents/#{path}?ref=#{@base}")
    assert World.cli_calls(context, "contents/#{path}?ref=#{@main_tip}") == []
    context
  end

  step "a client asks for the diff of pull request {int} from a position it was not given",
       %{args: [number]} = context do
    assert number == context.pr_number

    {status, body} =
      World.http_post(
        context,
        "/api/pull-requests/diff",
        Map.put(Shared.pr_ref(context), "cursor", "page-9")
      )

    assert status == 502
    Map.put(context, :told, body["detail"])
  end

  step "a client asks for the code of pull request {int} at the commit {string}",
       %{args: [number, commit]} = context do
    assert number == context.pr_number

    {status, body} =
      World.http_post(
        context,
        "/api/pull-requests/diff",
        Map.put(Shared.pr_ref(context), "commit", commit)
      )

    assert status == 502
    Map.put(context, :told, body["detail"])
  end

  step "the host's answer for one page of the changed files of pull request {int} is cut off part-way",
       %{args: [number]} = context do
    assert number == context.pr_number

    World.cli_rules(context, [
      %{
        "args" => ["pr diff #{number}"],
        "exit" => 1,
        "stderr" => "HTTP 406: Sorry, the diff exceeded the maximum number of files (300)."
      },
      %{
        "args" => ["pulls/#{number}/files?per_page=100&page=1"],
        "stdout" => "[{\"filename\": \"src/a.ts\", \"status\": \"modi"
      }
    ])
  end

  step "the read fails", context do
    assert {status, _body} = context.diff_read
    assert status == 502
    context
  end

  step "the diff is not shown as complete", context do
    refute match?({200, %{"truncated" => false}}, context.diff_read)
    assert context[:slices] in [nil, []]
    context
  end

  step "the host withholds the changes of {string} in pull request {int} because they are too large",
       %{args: [path, number]} = context do
    assert number == context.pr_number

    context
    |> Map.put(:withheld, path)
    |> World.cli_rules([
      %{
        "args" => ["pr diff #{number}"],
        "exit" => 1,
        "stderr" => "HTTP 406: Sorry, the diff exceeded the maximum number of files (300)."
      },
      %{
        "args" => ["pulls/#{number}/files?per_page=100&page=1"],
        "stdout" => [
          %{"filename" => path, "status" => "modified", "additions" => 5000, "deletions" => 40},
          %{
            "filename" => "src/cart.ts",
            "status" => "modified",
            "patch" => "@@ -1 +1 @@\n-a\n+b",
            "additions" => 1,
            "deletions" => 1
          }
        ]
      }
    ])
  end

  step "{string} is listed with its added and removed line counts and no changes",
       %{args: [path]} = context do
    assert [slice] = context.slices
    assert slice["patch"] =~ "b/#{path}"

    assert Enum.member?(
             slice["omittedFileStats"],
             %{"path" => path, "additions" => 5000, "deletions" => 40}
           )

    section =
      slice["patch"]
      |> String.split("diff --git ")
      |> Enum.find(&String.contains?(&1, "b/#{path}"))

    body =
      section
      |> String.split("\n")
      |> Enum.reject(&(String.starts_with?(&1, "--- ") or String.starts_with?(&1, "+++ ")))

    refute Enum.any?(body, &(String.starts_with?(&1, "+") or String.starts_with?(&1, "-")))
    context
  end

  step ~r/^"(?<path>[^"]+)" is larger than one megabyte$/, %{args: [path]} = context do
    context
    |> Map.put(:expand_old, String.duplicate("x", 1_100_000))
    |> Map.put(:expand_new, "export const total = 1\n")
    |> tap(fn _ -> assert path != "" end)
  end

  step ~r/^"(?<path>[^"]+)" is a binary file$/, %{args: [_path]} = context do
    context
    |> Map.put(:expand_old, <<"PNG", 0, 1, 2, 3>>)
    |> Map.put(:expand_new, <<"PNG", 0, 4, 5, 6>>)
  end

  step "the host reports no usable base and head for pull request {int}",
       %{args: [number]} = context do
    assert number == context.pr_number
    Map.put(context, :expand_refs, "not-a-sha\talso-not-a-sha\n")
  end

  @root_commit "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

  step "the commit being reviewed is the first commit of the repository and adds {string}",
       %{args: [path]} = context do
    context
    |> Map.merge(%{root_path: path, root_commit: @root_commit, pr_ref: Shared.pr_ref(context)})
    |> commit_list(context.pr_number, [[@root_commit]])
    |> World.cli_rules([
      %{
        "args" => ["commits/#{@root_commit}", "parents[0].sha"],
        "stdout" => "\t#{@root_commit}\n"
      },
      %{
        "args" => ["commits/#{@root_commit}?per_page=100&page=1", ".files"],
        "stdout" => [%{"filename" => path, "status" => "added"}]
      },
      %{
        "args" => ["contents/#{path}?ref=#{@root_commit}"],
        "stdout" => "# Acme Shop\n"
      }
    ])
  end

  step "the file's contents are shown without asking for a parent version", context do
    assert {:ok, %{"oldContents" => "", "newContents" => "# Acme Shop\n"}} = context.reply

    contents = World.cli_calls(context, "contents/#{context.root_path}?ref=")
    assert length(contents) == 1
    assert hd(contents)["args"] |> Enum.join(" ") =~ "ref=#{@root_commit}"
    context
  end

  step "pull request {int} does not change {string}", %{args: [number, path]} = context do
    assert number == context.pr_number

    context
    |> Map.put(:unchanged_path, path)
    |> World.cli_rules([
      %{
        "args" => ["repos/acme/shop/pulls/42", "--jq"],
        "stdout" => "#{@base}\t#{Shared.pr_sha()}\n"
      },
      %{
        "args" => ["pulls/42/files?per_page=100&page=1"],
        "stdout" => [%{"filename" => "src/cart.ts", "status" => "modified"}]
      },
      %{"args" => ["contents/#{path}?ref="], "stdout" => "secret: hunter2\n"}
    ])
  end

  step "a client asks for the contents of {string} as a file of pull request {int}",
       %{args: [path, number]} = context do
    assert number == context.pr_number

    call(context, "pullRequests.diffFileContents", %{
      "changeType" => "change",
      "oldPath" => path,
      "newPath" => path
    })
  end

  step "it is told the file was not found", context do
    assert {:error, _error, detail} = context.reply
    assert (detail["detail"] || "") =~ "not found"
    # The file's contents were never asked for, let alone handed out.
    assert World.cli_calls(context, "contents/#{context.unchanged_path}?ref=") == []
    context
  end

  step "the user reads which files they have viewed", context do
    {reply, context} = World.call(context, "pullRequests.filesViewed", Shared.pr_ref(context))
    Map.put(context, :reply, reply)
  end

  step "the marks of the first 500 files are returned", context do
    assert {:ok, %{"files" => files}} = context.reply
    assert length(files) == 500
    context
  end

  step "the answer says it was cut short", context do
    assert {:ok, %{"truncated" => true}} = context.reply
    context
  end

  step "the user marks {string} and {string} viewed together in GitHub pull request {int}",
       %{args: [first, second, number]} = context do
    assert number == context.pr_number
    Map.put(context, :batch, [first, second])
  end

  step "GitHub stores the mark for {string} and refuses {string}",
       %{args: [stored, _refused]} = context do
    context =
      context
      |> put_in([:viewed, stored], "VIEWED")
      |> answer_review()
      |> World.cli_rules([
        %{
          "args" => ["api graphql"],
          "stdin" => ["FileAsViewed(input"],
          "exit" => 1,
          "stderr" => "GraphQL: Could not mark the file as viewed.\n"
        }
      ])
      |> Map.put(:detail_reads, detail_read_count(context))

    call(context, "pullRequests.setFilesViewed", %{
      "files" => Enum.map(context.batch, &%{"path" => &1, "viewed" => true})
    })
  end

  step "the user is told the marks could not all be saved", context do
    assert {:error, _, _} = context.reply
    context
  end

  step "{string} reads as viewed and {string} does not, without reopening the pull request",
       %{args: [viewed, unviewed]} = context do
    {reply, context} = World.call(context, "pullRequests.filesViewed", Shared.pr_ref(context))
    assert {:ok, %{"files" => files}} = reply
    by_path = Map.new(files, &{&1["path"], &1["state"]})
    assert by_path[viewed] == "viewed"
    assert by_path[unviewed] in [nil, "unviewed"]
    # No fresh detail read was needed to learn the stored mark.
    assert detail_read_count(context) == context.detail_reads
    context
  end

  step ~r/^pull request (?<number>\d+) on (?<host>[A-Za-z ]+) renamed "(?<old>[^"]+)" to "(?<new>[^"]+)" (?<edited>.+)$/,
       %{args: [number, host, old, new, edited]} = context do
    assert String.to_integer(number) == context.pr_number
    assert host == "GitHub"

    patch =
      if edited =~ "without",
        do: "",
        else:
          "@@ -1 +1 @@\n-export const total = (items) => sum(items)\n+export const total = (items) => round(sum(items))"

    file = %{
      "filename" => new,
      "previous_filename" => old,
      "status" => "renamed",
      "additions" => if(patch == "", do: 0, else: 1),
      "deletions" => if(patch == "", do: 0, else: 1)
    }

    file = if patch == "", do: file, else: Map.put(file, "patch", patch)

    context
    |> Map.merge(%{rename_old: old, rename_new: new})
    |> World.cli_rules([
      %{
        "args" => ["pr diff #{number}"],
        "exit" => 1,
        "stderr" => "HTTP 406: Sorry, the diff exceeded the maximum number of files (300)."
      },
      %{
        "args" => ["pulls/#{number}/files?per_page=100&page=1"],
        "stdout" => [file]
      },
      %{
        "args" => ["repos/acme/shop/pulls/42", "--jq"],
        "stdout" => "#{@base}\t#{Shared.pr_sha()}\n"
      },
      %{
        "args" => ["contents/#{old}?ref=#{@base}"],
        "stdout" => "export const total = (items) => sum(items)\n"
      },
      %{
        "args" => ["contents/#{new}?ref=#{Shared.pr_sha()}"],
        "stdout" => "export const total = (items) => round(sum(items))\n"
      }
    ])
  end

  step "the user reads the code of pull request {int}", %{args: [number]} = context do
    assert number == context.pr_number
    Map.put(context, :slices, diff_slices(context, %{}))
  end

  step ~r/^"(?<new>[^"]+)" is shown as renamed from "(?<old>[^"]+)" (?<shown>.+)$/,
       %{args: [new, old, shown]} = context do
    assert [slice] = context.slices
    assert slice["patch"] =~ "rename from #{old}"
    assert slice["patch"] =~ "rename to #{new}"

    if shown =~ "with that line" do
      assert slice["patch"] =~ "+export const total = (items) => round(sum(items))"
    else
      refute slice["patch"] =~ ~r/^@@/m
    end

    context
  end

  step "expanding its unchanged lines reads the old side from {string}",
       %{args: [old]} = context do
    context =
      call(context, "pullRequests.diffFileContents", %{
        "changeType" => "rename-changed",
        "oldPath" => old,
        "newPath" => context.rename_new
      })

    assert {:ok, %{"oldContents" => "export const total = (items) => sum(items)\n"}} =
             context.reply

    assert [_] = World.cli_calls(context, "contents/#{old}?ref=#{@base}")
    context
  end

  # --- hosts that cannot, and subjects of another pull request -------------------------------

  @hosts %{
    "Azure DevOps" => {"azure-devops", "https://dev.azure.com/acme/infra/_git/infra"},
    "Bitbucket" => {"bitbucket", "git@bitbucket.org:acme/infra.git"},
    "Forgejo" => {"forgejo", "https://codeberg.org/acme/infra.git"},
    "GitLab" => {"gitlab", "git@gitlab.com:acme/infra.git"}
  }

  # A project whose checkout's remote is on the named host, and a reference to
  # change request 7 there. The host is never asked anything.
  defp open_on_host(context, host) do
    {kind, url} = @hosts[host] || {"unknown", "https://git.example.com/acme/infra.git"}
    title = "on-#{kind}"
    context = World.create_project(context, title)
    project = World.project(context, title)
    World.git!(project.root, ["remote", "add", "origin", url])

    repository =
      url
      |> String.replace(~r/^(git@[^:]+:|https:\/\/[^\/]+\/)/, "")
      |> String.replace_suffix(".git", "")

    Map.merge(context, %{
      pr_project: title,
      pr_repository: repository,
      pr_number: 7,
      host_ref: %{"projectId" => project.id, "repository" => repository, "number" => 7},
      host_root: project.root,
      host_calls: Enum.count(World.cli_calls(context), &(&1["cwd"] == project.root))
    })
  end

  defp host_call(context, method, payload) do
    {reply, context} = World.call(context, method, Map.merge(context.host_ref, payload))
    Map.put(context, :reply, reply)
  end

  step "an open change request on {word}", %{args: [host]} = context do
    open_on_host(context, host)
  end

  step ~r/^an open change request on (?<host>Azure DevOps)$/, %{args: [host]} = context do
    open_on_host(context, host)
  end

  step "a client asks for the action {string} on it", %{args: [action]} = context do
    context = host_call(context, "pullRequests.runAction", %{"action" => action})
    assert {:error, _, _} = context.reply
    context
  end

  step "the user adds the label {string}", %{args: [label]} = context do
    host_call(context, "pullRequests.setLabels", %{"labels" => [label], "applied" => true})
  end

  step "the user tries to post a comment", context do
    host_call(context, "pullRequests.comment", %{"body" => "Hello"})
  end

  step "the user tries to comment on a line", context do
    host_call(context, "pullRequests.submitReview", %{
      "verdict" => "comment",
      "body" => "",
      "comments" => [
        %{
          "path" => "src/cart.ts",
          "body" => "Round after the tax.",
          "position" => %{"kind" => "added", "newLine" => 12}
        }
      ]
    })
  end

  step "the user tries to reply to a conversation", context do
    host_call(context, "pullRequests.replyToThread", %{"threadId" => "T1", "body" => "Fixed"})
  end

  step "the user tries to resolve a conversation", context do
    host_call(context, "pullRequests.setThreadResolution", %{
      "threadId" => "T1",
      "resolved" => true
    })
  end

  step "the user tries to approve", context do
    host_call(context, "pullRequests.submitReview", %{
      "verdict" => "approve",
      "body" => "",
      "comments" => []
    })
  end

  step "the user tries to react to a comment", context do
    host_call(context, "pullRequests.setReaction", %{
      "subjectId" => "IC_1",
      "content" => "heart",
      "reacted" => true
    })
  end

  step "an open change request on a host that does not support editing title and description",
       context do
    open_on_host(context, "an unknown host")
  end

  step "an open change request on a host that does not support editing comments", context do
    open_on_host(context, "an unknown host")
  end

  step "the user rewrites the title and description", context do
    host_call(context, "pullRequests.update", %{"title" => "A new title"})
  end

  step "the user rewrites the comments", context do
    host_call(context, "pullRequests.updateComment", %{
      "commentId" => "IC_1",
      "kind" => "issue-comment",
      "body" => "New words"
    })
  end

  step "nothing is sent to the host", context do
    assert Enum.count(World.cli_calls(context), &(&1["cwd"] == context.host_root)) ==
             context.host_calls

    context
  end

  step "a comment that belongs to pull request 7", context do
    other = %{
      "data" => %{
        "repository" => %{"pullRequest" => %{"id" => Shared.pr_node_id()}},
        "node" => %{"id" => "IC_OTHER", "pullRequest" => %{"id" => "PR_other7"}}
      }
    }

    context
    |> Map.merge(%{other_comment: "IC_OTHER", other_thread: "T_OTHER"})
    |> World.cli_rules([
      %{
        "args" => ["api graphql"],
        "stdin" => ["node(id: $subjectId)", "\"subjectId\":\"IC_OTHER\""],
        "stdout" => other
      },
      %{
        "args" => ["api graphql"],
        "stdin" => ["node(id: $threadId)", "\"threadId\":\"T_OTHER\""],
        "stdout" => %{
          "data" => %{
            "viewer" => %{"login" => @me},
            "repository" => %{"pullRequest" => %{"id" => Shared.pr_node_id()}},
            "node" => %{
              "pullRequest" => %{"id" => "PR_other7"},
              "comments" => %{"pageInfo" => %{"hasNextPage" => false}, "nodes" => []}
            }
          }
        }
      }
    ])
  end

  step "the user tries to react to it as part of pull request {int}",
       %{args: [number]} = context do
    assert number == context.pr_number

    call(context, "pullRequests.setReaction", %{
      "subjectId" => context.other_comment,
      "content" => "heart",
      "reacted" => true
    })
  end

  step "the user tries to edit it as part of pull request {int}", %{args: [number]} = context do
    assert number == context.pr_number

    call(context, "pullRequests.updateComment", %{
      "commentId" => context.other_comment,
      "kind" => "issue-comment",
      "body" => "Edited"
    })
  end

  step "the user tries to load more replies of its thread as part of pull request {int}",
       %{args: [number]} = context do
    assert number == context.pr_number
    call(context, "pullRequests.threadComments", %{"threadId" => context.other_thread})
  end

  # --- a very long conversation, and words on stdin ------------------------------------------

  # GitLab's discussions, ten full pages of a hundred threads.
  step "a pull request on GitLab whose conversation runs to more than ten full pages", context do
    pages =
      for page <- 1..10 do
        for i <- 1..100 do
          n = (page - 1) * 100 + i
          gl_discussion("TP#{n}", [gl_note(n, "Note #{n}", "src/cart.ts")])
        end
      end

    context |> gitlab_conversation() |> gl_listing("discussions", pages)
  end

  step "a pull request on GitHub whose conversation runs to more than ten full pages", context do
    rules =
      for page <- 1..10 do
        cursor = if page == 1, do: "\"cursor\":null", else: "\"cursor\":\"tc#{page - 1}\""

        %{
          "args" => ["api graphql"],
          "stdin" => ["reviewThreads(first", cursor],
          "stdout" => %{
            "data" => %{
              "viewer" => %{"login" => @me},
              "repository" => %{
                "pullRequest" => %{
                  "reviewThreads" => %{
                    "pageInfo" => %{"hasNextPage" => true, "endCursor" => "tc#{page}"},
                    "nodes" => [thread("TP#{page}", "src/cart.ts", page)]
                  },
                  "author" => %{"login" => "octocat", "avatarUrl" => nil},
                  "reactionGroups" => [],
                  "comments" => %{"nodes" => []},
                  "reviews" => %{"nodes" => []},
                  "reviewRequests" => %{"nodes" => []},
                  "latestReviews" => %{"nodes" => []},
                  "reviewDismissals" => %{"nodes" => []},
                  "commits" => %{"nodes" => []}
                }
              }
            }
          }
        }
      end

    World.cli_rules(context, rules)
  end

  step "the user opens its conversation", context do
    read_activity(context)
  end

  step ~r/^the user (?:opens|reads) the conversation$/, context do
    read_activity(context)
  end

  # Ten pages: GitHub's of a thread each, GitLab's of a hundred.
  step "the pages read so far are shown", context do
    {threads, first, last} =
      if context[:gitlab], do: {1000, "1", "1000"}, else: {10, "RC_TP1", "RC_TP10"}

    assert length(context.activity["reviewThreads"]) == threads
    assert Enum.any?(context.activity["comments"], &(&1["id"] == first))
    assert Enum.any?(context.activity["comments"], &(&1["id"] == last))
    context
  end

  step "the conversation says it was cut short", context do
    assert context.activity["commentsTruncated"] == true
    context
  end

  step "the user types {string}", %{args: [words]} = context do
    Map.put(context, :words, words)
  end

  step "the user submits a review through the MC on {word}", %{args: [host]} = context do
    assert host == "GitHub"

    call(context, "pullRequests.submitReview", %{
      "verdict" => "comment",
      "body" => context.words,
      "comments" => []
    })
  end

  step "the user searches pull requests through the MC on {word}", %{args: [host]} = context do
    assert host == "GitHub"

    context =
      World.cli_rules(context, [
        %{"args" => ["api graphql"], "stdin" => ["PullRequestList"], "pulls" => []}
      ])

    {reply, context} = World.call(context, "pullRequests.list", %{"query" => context.words})
    Map.put(context, :reply, reply)
  end

  step "the words reach the host through its standard input rather than its arguments",
       context do
    calls = World.cli_calls(context)
    assert Enum.any?(calls, &(&1["stdin"] =~ context.words))

    refute Enum.any?(calls, fn call ->
             Enum.any?(call["args"], &(&1 =~ context.words))
           end)

    context
  end

  step "the words are not in any error that is reported", context do
    case context.reply do
      {:ok, _} -> context
      {:error, error, detail} -> refute inspect({error, detail}) =~ context.words
    end

    context
  end

  # --- teams, single-field edits, full check reads -------------------------------------------

  step "the team {string} was asked to review pull request {int} on GitHub",
       %{args: [team, number]} = context do
    assert number == context.pr_number
    [org, slug] = String.split(team, "/", parts: 2)

    Shared.reshape_pr(context, %{
      "reviewRequests" => %{
        "nodes" => [
          %{
            "requestedReviewer" => %{
              "slug" => slug,
              "name" => "Core Team",
              "avatarUrl" => "https://github.com/#{team}.png",
              "organization" => %{"login" => org}
            }
          }
        ]
      }
    })
  end

  step "a user whose login is {string} approved it", %{args: [login]} = context do
    context |> Map.put(:approver, login) |> put_in([:review, :approver], login) |> answer_review()
  end

  step "reviewers lists {string} with its name and avatar, and {string} apart from it",
       %{args: [team, login]} = context do
    detail = context.detail

    assert %{
             "login" => ^team,
             "name" => "Core Team",
             "avatarUrl" => "https://github.com/acme/core.png"
           } = Enum.find(detail["reviewers"], &(&1["login"] == team))

    # The detail named the team before any conversation read happened.
    before_conversation = World.cli_calls(context, "author,comments,reviews,commits") == []

    context = read_activity(context)

    approving =
      for c <- context.activity["comments"],
          c["reviewState"] == "APPROVED",
          do: c["author"]["login"]

    assert approving == [login]

    Map.merge(context, %{
      team: team,
      team_before_conversation: before_conversation,
      approving: approving
    })
  end

  step "only {string} is marked as approving", %{args: [login]} = context do
    assert context.approving == [login]
    refute Enum.any?(context.activity["comments"], &(&1["author"]["login"] == context.team))
    context
  end

  step "the team is listed before the conversation has loaded", context do
    assert context.team_before_conversation
    context
  end

  step ~r/^an open change request on (?<host>.+) with a title and a description$/,
       %{args: [host]} = context do
    assert host == "GitHub"
    detail = Shared.pr_detail!(context)
    assert detail["title"] == "Add the tax table"
    assert detail["body"] == "Adds the tax table."
    Map.put(context, :detail, detail)
  end

  step ~r/^the user changes only its (?<field>title|description)$/,
       %{args: [field]} = context do
    payload =
      case field do
        "title" -> %{"title" => "Add tax to the cart"}
        "description" -> %{"body" => "Adds the tax table, carefully."}
      end

    context |> Map.put(:changed_field, field) |> call("pullRequests.update", payload)
  end

  step ~r/^only the (?<field>title|description) is sent to the host$/,
       %{args: [field]} = context do
    assert {:ok, _} = context.reply
    variables = mutation(context, "updatePullRequest")
    key = if field == "title", do: "title", else: "body"
    assert Map.keys(variables) |> Enum.sort() == ["pullRequestId", key] |> Enum.sort()
    context
  end

  step "the other one still reads as before", context do
    detail = Shared.pr_detail!(context)

    case context.changed_field do
      "title" -> assert detail["body"] == "Adds the tax table."
      "description" -> assert detail["title"] == "Add the tax table"
    end

    context
  end

  step "a GitHub host that does not support conditional reads of check results", context do
    # No call the MC makes to `gh` carries a conditional header; this read
    # primes nothing a later one could reuse once the MC's own memory of it is past.
    context = context |> Shared.clock_at(0) |> read_checks()

    refute Enum.any?(World.cli_calls(context), fn call ->
             Enum.join(call["args"], " ") =~ ~r/if-none-match|etag/i
           end)

    context
    |> Map.put(:detail_reads, detail_read_count(context))
    |> Shared.clock_at(20_000)
  end

  step "the checks are read in full each time", context do
    assert [%{"name" => "build", "status" => "success"}] = context.checks

    assert detail_read_count(context) ==
             context.detail_reads + 1

    context
  end

  # How many detail reads (`@core_query`, named by its `viewerCanUpdateBranch`
  # field in the request on stdin) the MC has made so far.
  defp detail_read_count(context) do
    Enum.count(World.cli_calls(context, "api graphql"), &(&1["stdin"] =~ "viewerCanUpdateBranch"))
  end

  # --- helpers -------------------------------------------------------------------------------

  defp ok, do: %{"data" => %{}}

  # --- the split by kind of file ----------------------------------------------------------

  step "pull request {int} changes {string}", %{args: [number, path]} = context do
    assert number == context.pr_number
    files = [%{"filename" => path, "additions" => 7, "deletions" => 3}]
    context |> file_lines(files) |> Map.put(:changed_files, files)
  end

  step "the host lists only some of the files pull request {int} changes",
       %{args: [number]} = context do
    assert number == context.pr_number

    file_lines(context, [%{"filename" => "src/cart.ts", "additions" => 7, "deletions" => 3}], {
      4_000,
      90
    })
  end

  step "the MC splits pull request {int}'s lines by kind", %{args: [_number]} = context do
    call(context, "pullRequests.changeBreakdown", %{})
  end

  step "a client asks how pull request {int}'s lines split by kind",
       %{args: [_number]} = context do
    call(context, "pullRequests.changeBreakdown", %{})
  end

  step "the lines of {string} count as {word}", %{args: [path, kind]} = context do
    assert [%{"filename" => ^path}] = context.changed_files
    kind = String.downcase(kind)
    assert {:ok, split} = context.reply
    assert split[kind] == %{"additions" => 7, "deletions" => 3}

    for {other, lines} <- split,
        other != kind,
        do: assert(lines == %{"additions" => 0, "deletions" => 0})

    context
  end

  step "no split is given and the plain total stands", context do
    assert context.reply == {:ok, nil}
    assert %{"additions" => 10, "deletions" => 2} = Shared.pr_detail!(context)
    context
  end

  step "the answer holds one added and removed count per kind and no file list", context do
    assert {:ok, split} = context.reply
    assert split |> Map.keys() |> Enum.sort() == ~w(code docs generated mocks tests)

    assert Enum.all?(
             Map.values(split),
             &(&1 |> Map.keys() |> Enum.sort() == ~w(additions deletions))
           )

    for key <- ~w(additions deletions),
        do:
          assert(
            Enum.sum_by(Map.values(split), & &1[key]) ==
              Enum.sum_by(context.changed_files, & &1[key])
          )

    context
  end

  defp call(context, method, payload) do
    {reply, context} = World.call(context, method, Map.merge(Shared.pr_ref(context), payload))
    Map.put(context, :reply, reply)
  end

  defp read_activity(context) do
    {reply, context} = World.call(context, "pullRequests.activity", Shared.pr_ref(context))
    assert {:ok, activity} = reply
    Map.put(context, :activity, activity)
  end

  defp comment(context, body), do: Enum.find(context.activity["comments"], &(&1["body"] == body))

  # The variables of the one GraphQL mutation named `name` the MC sent.
  defp mutation(context, name) do
    assert [call] =
             context
             |> World.cli_calls("api graphql")
             |> Enum.filter(&(JSON.decode!(&1["stdin"])["query"] =~ ~r/\b#{name}\(/))

    JSON.decode!(call["stdin"])["variables"]
  end

  # GitLab (`HalC2.Steps.SourceControl.PullRequestReviewGitLab`) is sent the new state, last.
  defp assert_resolution(%{gitlab_tools: _} = context, _name, resolved) do
    assert {:ok, _} = context.reply
    call = context |> World.cli_calls("/discussions/#{context.thread_id} ") |> List.last()
    assert Enum.join(call["args"], " ") =~ "--method PUT"
    assert JSON.decode!(call["stdin"]) == %{"resolved" => resolved}
    context
  end

  defp assert_resolution(context, name, _resolved) do
    assert {:ok, _} = context.reply
    assert mutation(context, name) == %{"threadId" => context.thread_id}
    context
  end

  # As the reaction bar does: pressing a reaction the user already gave takes it back.
  defp toggle_heart(context) do
    context = read_activity(context)

    given =
      Enum.any?(
        context.activity["reactions"],
        &(&1["content"] == "heart" and &1["viewerHasReacted"])
      )

    call(context, "pullRequests.setReaction", %{
      "subjectId" => nil,
      "content" => "heart",
      "reacted" => not given
    })
  end

  defp assert_reaction(context, name) do
    assert {:ok, _} = context.reply
    assert mutation(context, name) == %{"subjectId" => Shared.pr_node_id(), "content" => "HEART"}
    context
  end

  defp mark(context, path, viewed) do
    call(context, "pullRequests.setFilesViewed", %{
      "files" => [%{"path" => path, "viewed" => viewed}]
    })
  end

  defp viewed_state(context, path) do
    {reply, _} = World.call(context, "pullRequests.filesViewed", Shared.pr_ref(context))
    assert {:ok, %{"files" => files}} = reply
    assert %{"state" => state} = Enum.find(files, &(&1["path"] == path))
    state
  end

  defp thread(id, path, line, fields \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "path" => path,
        "line" => line,
        "diffSide" => "RIGHT",
        "isResolved" => false,
        "isOutdated" => false,
        "comments" => %{
          "totalCount" => 1,
          "pageInfo" => %{"hasNextPage" => false},
          "nodes" => [
            %{
              "id" => "RC_#{id}",
              "author" => %{"login" => "hubot", "avatarUrl" => nil},
              "body" => "Should this round?",
              "createdAt" => "2026-09-03T12:00:00Z",
              "reactionGroups" => []
            }
          ]
        }
      },
      fields
    )
  end

  # The conversation (`gh pr view`), its review threads and the viewed marks, as
  # `context.review` and `context.viewed` now describe them.
  defp answer_review(context) do
    number = context.pr_number
    review = context.review
    spam = review[:spam] || %{comments: [], reviews: []}

    mine =
      if review[:comment],
        do: [
          %{
            "id" => "IC_9",
            "author" => %{"login" => @me},
            "body" => review.comment,
            "createdAt" => "2026-09-07T00:00:00Z"
          }
        ],
        else: []

    extra =
      case review[:extra_comment] do
        {login, typename} ->
          [
            %{
              "id" => "IC_X",
              "author" => %{"login" => login, "__typename" => typename},
              "body" => "A remark.",
              "createdAt" => "2026-09-06T00:00:00Z"
            }
          ]

        _ ->
          []
      end

    view = %{
      "author" => %{"login" => "octocat"},
      "comments" =>
        [
          %{
            "id" => "IC_1",
            "author" => %{"login" => "hubot"},
            "body" => "Please add tests.",
            "createdAt" => "2026-09-03T00:00:00Z"
          }
        ] ++
          mine ++
          extra ++
          for(node <- spam.comments, do: Map.delete(node, "reactionGroups")),
      "reviews" => [
        # GitHub's empty review around a line comment is read from its thread instead.
        %{
          "id" => "R_0",
          "author" => %{"login" => "hubot"},
          "body" => "",
          "state" => "COMMENTED",
          "submittedAt" => "2026-09-03T12:00:00Z"
        },
        %{
          "id" => "R_1",
          "author" => %{"login" => review[:approver] || "hubot"},
          "body" => "Nice.",
          "state" => "APPROVED",
          "submittedAt" => "2026-09-04T00:00:00Z"
        },
        %{
          "id" => "R_2",
          "author" => %{"login" => "hubot"},
          "body" => review[:dismissed_body] || "",
          "state" => "DISMISSED",
          "submittedAt" => "2026-09-05T00:00:00Z"
        }
        # `gh pr view` marks a hidden comment, but not a hidden review.
        | Enum.map(spam.reviews, &Map.delete(&1, "isMinimized"))
      ],
      "commits" => []
    }

    threads = %{
      "data" => %{
        "viewer" => %{"login" => @me},
        "repository" => %{
          "pullRequest" => %{
            "reviewThreads" => %{
              "pageInfo" => %{"hasNextPage" => false},
              "nodes" => review.threads
            },
            "author" => %{"login" => "octocat", "avatarUrl" => nil},
            "reactionGroups" => review.reactions,
            "comments" => %{"nodes" => spam.comments},
            "reviews" => %{"nodes" => spam.reviews},
            "reviewRequests" => %{"nodes" => []},
            "latestReviews" => %{"nodes" => spam.reviews},
            "reviewDismissals" => %{
              "nodes" => [
                %{
                  "dismissalMessage" => review[:dismissal] || "Outdated after the rebase",
                  "review" => %{"id" => "R_2"}
                }
              ]
            },
            "commits" => %{
              "nodes" =>
                for {oid, i} <- Enum.with_index(@commits, 1) do
                  %{
                    "commit" => %{
                      "oid" => oid,
                      "messageHeadline" => "Commit #{i}",
                      "committedDate" => "2026-09-0#{i}T00:00:00Z",
                      "additions" => i,
                      "deletions" => 0,
                      "parents" => %{
                        "totalCount" => if(review[:merge_commit] && i == 2, do: 2, else: 1)
                      },
                      "authors" => %{
                        "nodes" => [%{"name" => "Octocat", "user" => %{"login" => "octocat"}}]
                      }
                    }
                  }
                end
            }
          }
        }
      }
    }

    viewed = %{
      "data" => %{
        "repository" => %{
          "pullRequest" => %{
            "files" => %{
              "pageInfo" => %{"hasNextPage" => false},
              "nodes" =>
                for(
                  path <- Enum.uniq(["src/cart.ts", "src/tax.ts"] ++ Map.keys(context.viewed)),
                  do: %{"path" => path, "viewerViewedState" => context.viewed[path] || "UNVIEWED"}
                )
            }
          }
        }
      }
    }

    World.cli_rules(context, [
      %{"args" => ["pr view #{number}", "author,comments,reviews,commits"], "stdout" => view},
      %{"args" => ["api graphql"], "stdin" => ["reviewThreads(first"], "stdout" => threads},
      %{"args" => ["api graphql"], "stdin" => ["viewerViewedState"], "stdout" => viewed}
    ])
  end

  # `files` (as GitHub's REST lists them) with the lines each changes, a GraphQL page of
  # a hundred at a time, and the pull request's own totals beside them.
  defp file_lines(context, files, total \\ nil) do
    sum = fn key -> Enum.sum_by(files, & &1[key]) end
    {additions, deletions} = total || {sum.("additions"), sum.("deletions")}
    pages = files |> Enum.chunk_every(100) |> Enum.with_index(1)

    World.cli_rules(
      context,
      for {files, page} <- pages do
        after_page = if page == 1, do: "\"after\":null", else: "\"after\":\"fl#{page - 1}\""

        nodes =
          for f <- files,
              do: f |> Map.take(["additions", "deletions"]) |> Map.put("path", f["filename"])

        %{
          "args" => ["api graphql"],
          "stdin" => ["nodes { path additions deletions }", after_page],
          "stdout" => %{
            "data" => %{
              "repository" => %{
                "pullRequest" => %{
                  "additions" => additions,
                  "deletions" => deletions,
                  "files" => %{
                    "pageInfo" => %{
                      "hasNextPage" => page < length(pages),
                      "endCursor" => "fl#{page}"
                    },
                    "nodes" => nodes
                  }
                }
              }
            }
          }
        }
      end
    )
  end

  # Most files carry their hunks; every 25th is too large for GitHub to inline and
  # every 40th a binary with nothing to count.
  defp changed_file(i) do
    cond do
      rem(i, 40) == 0 ->
        %{
          "filename" => "assets/logo#{i}.png",
          "status" => "added",
          "additions" => 0,
          "deletions" => 0
        }

      rem(i, 25) == 0 ->
        %{
          "filename" => "data/rates#{i}.json",
          "status" => "modified",
          "additions" => 4000,
          "deletions" => 12
        }

      true ->
        %{
          "filename" => "src/file#{i}.ts",
          "status" => "modified",
          "patch" => "@@ -1 +1,2 @@\n-a\n+b\n+c",
          "additions" => 2,
          "deletions" => 1
        }
    end
  end

  # The pages of commit ids GitHub lists for the pull request.
  defp commit_list(context, number, pages) do
    World.cli_rules(
      context,
      for {ids, page} <- Enum.with_index(pages, 1) do
        %{"args" => ["pulls/#{number}/commits?per_page=100&page=#{page}"], "stdout" => ids}
      end
    )
  end

  # 250 listed, which is GitHub's most, and the pull request's ends to compare with.
  defp over_listed_commits(context, number) do
    ids = for i <- 1..250, do: String.pad_leading(Integer.to_string(i), 40, "1")

    context
    |> commit_list(number, Enum.chunk_every(ids, 100))
    |> World.cli_rules(%{
      "args" => ["repos/acme/shop/pulls/#{number} --jq"],
      "stdout" => [@base, Shared.pr_sha()]
    })
  end

  # What GitHub answers of `head...commit` and `base...commit`, as `[ahead_by, merge base]`.
  defp compared(context, sha, full, ahead_of_head, ahead_of_base) do
    World.cli_rules(context, [
      %{
        "args" => ["compare/#{Shared.pr_sha()}...#{sha}?"],
        "stdout" => [ahead_of_head, if(ahead_of_head == 0, do: full, else: @base)]
      },
      %{"args" => ["compare/#{@base}...#{full}?"], "stdout" => [ahead_of_base, @base]}
    ])
  end

  defp commit_changes(context, sha) do
    World.cli_rules(context, %{
      "args" => ["commits/#{sha}?per_page=100&page=1", "--jq"],
      "stdout" => [
        %{
          "filename" => "src/tax.ts",
          "status" => "added",
          "patch" => "@@ -0,0 +1 @@\n+export const rate = 0.2",
          "additions" => 1,
          "deletions" => 0
        }
      ]
    })
  end

  defp diff_slices(context, extra, cursor \\ nil) do
    body =
      context
      |> Shared.pr_ref()
      |> Map.merge(extra)
      |> then(&if(cursor, do: Map.put(&1, "cursor", cursor), else: &1))

    assert {200, slice} = World.http_post(context, "/api/pull-requests/diff", body)

    case slice["nextCursor"] do
      nil -> [slice]
      next -> [slice | diff_slices(context, extra, next)]
    end
  end

  # `{path, {additions, deletions}}` per file section of a patch, from its hunk lines.
  defp patch_counts(patch) do
    patch
    |> String.split(~r/^diff --git /m, trim: true)
    |> Enum.map(fn section ->
      [header | lines] = String.split(section, "\n")
      [_, path] = Regex.run(~r/ b\/(.+)$/, header)

      body =
        Enum.reject(lines, &(String.starts_with?(&1, "--- ") or String.starts_with?(&1, "+++ ")))

      {path,
       {Enum.count(body, &String.starts_with?(&1, "+")),
        Enum.count(body, &String.starts_with?(&1, "-"))}}
    end)
  end

  defp omitted(slice),
    do:
      for(s <- slice["omittedFileStats"] || [], do: {s["path"], {s["additions"], s["deletions"]}})

  # A withheld file's section counts nothing; its stats say what it holds.
  defp merge_counts({0, 0}, counts), do: counts
  defp merge_counts(counts, {0, 0}), do: counts
end
