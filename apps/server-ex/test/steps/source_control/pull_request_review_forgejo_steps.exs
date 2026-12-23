defmodule HalC2.Steps.SourceControl.PullRequestReviewForgejo do
  @moduledoc """
  Forgejo steps of `features/source-control/pull-request-review.feature`: what is said
  on a pull request of `acme/shop` on codeberg.org, its checks and its reactions.
  Forgejo is a fake server (`Shared.forgejo_api/3`) signed in as "octocat"; reactions
  given to it are kept in an Agent, as the host keeps them, and read back.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.FakeHttp
  alias HalC2.Test.Mc.World

  @repository "acme/shop"
  @api "/api/v1/repos/#{@repository}"
  @web "https://codeberg.org/#{@repository}"
  @head "1111111111111111111111111111111111111111"

  # --- reviews --------------------------------------------------------------------------

  step ~r/^a (?<verdict>request changes|approval) review of pull request (?<number>\d+) on Forgejo was dismissed$/,
       %{args: [verdict, number]} = context do
    state = %{"request changes" => "REQUEST_CHANGES", "approval" => "APPROVED"}[verdict]

    forgejo(context, String.to_integer(number),
      reviews: [review(5, state, "On reflection", %{"dismissed" => true})]
    )
  end

  step "the review reads as dismissed", context do
    assert [%{"kind" => "review", "body" => "On reflection", "reviewState" => "DISMISSED"}] =
             activity(context)["comments"]

    context
  end

  step ~r/^pull request (?<number>\d+) is not reported as (?<status>changes requested|approved) because of it$/,
       %{args: [number, status]} = context do
    ref = %{
      "host" => "codeberg.org",
      "repository" => @repository,
      "number" => String.to_integer(number)
    }

    assert %{^ref => %{"state" => "open"} = summary} = HalC2.PullRequests.summaries([ref])
    refute summary["reviewDecision"] == String.replace(status, " ", "-")
    context
  end

  step ~r/^a pull request on Forgejo whose conversation holds a comment that (?<comment>belongs to a review that was started and not submitted|is only the request for a review)$/,
       %{args: [comment]} = context do
    {state, words} =
      if comment =~ "request",
        do: {"REQUEST_REVIEW", ""},
        else: {"PENDING", "Not said yet"}

    context
    |> forgejo(7,
      comments: [
        comment(1, "First", %{"created_at" => minute(1)}),
        comment(3, "Second", %{"created_at" => minute(3)})
      ],
      reviews: [
        review(2, state, words, %{"submitted_at" => minute(2), "comments_count" => 1})
      ],
      lines: %{2 => [line_comment(4, %{"body" => words})]}
    )
    |> Map.put(:unlisted, words)
  end

  # --- line comments --------------------------------------------------------------------

  step "the open Forgejo pull request {int} whose latest commit is {string}",
       %{args: [number, sha]} = context do
    forgejo(context, number, head: sha)
  end

  step "a client reads the details of pull request {int}", %{args: [number]} = context do
    assert number == context.pr_number
    Map.put(context, :detail, Shared.pr_detail!(context))
  end

  step "they name {string} as its head commit", %{args: [sha]} = context do
    assert context.detail["headSha"] == sha
    context
  end

  # As a client sends it: on the head commit the details named.
  step "a line comment the user leaves on it is tied to {string}", %{args: [sha]} = context do
    assert {:ok, _} =
             call(
               context,
               "pullRequests.submitReview",
               Map.merge(Shared.pr_ref(context), %{
                 "verdict" => "comment",
                 "body" => "",
                 "commitId" => context.detail["headSha"],
                 "comments" => [
                   %{
                     "path" => "src/cart.ts",
                     "body" => "Round after the tax.",
                     "position" => %{"kind" => "added", "newLine" => 12}
                   }
                 ]
               })
             )

    assert [posted] = posts(context, "#{@api}/pulls/#{context.pr_number}/reviews")

    assert %{
             "commit_id" => ^sha,
             "comments" => [%{"path" => "src/cart.ts", "new_position" => 12}]
           } = posted

    context
  end

  step "a Forgejo line comment made on a line the pull request removed", context do
    forgejo(context, 7,
      reviews: [review(5, "COMMENT", "", %{"comments_count" => 1})],
      lines: %{5 => [line_comment(31, %{"position" => 0, "original_position" => 9})]}
    )
  end

  step "the host names who resolved it", context do
    update(context, &put_in(&1, [:lines, 5, Access.at(0), "resolver"], user("mona")))
  end

  step "the thread is placed on the old side of that line", context do
    assert [%{"path" => "src/cart.ts", "side" => "left", "line" => 9}] =
             context.activity["reviewThreads"]

    context
  end

  step "it is resolved", context do
    assert [%{"isResolved" => true}] = context.activity["reviewThreads"]
    context
  end

  # --- reactions ------------------------------------------------------------------------

  step "a Forgejo review with the words {string}", %{args: [words]} = context do
    forgejo(context, 7, reviews: [review(5, "COMMENT", words)])
  end

  step "a Forgejo review the host reports no comment for", context do
    forgejo(context, 7, reviews: [review(5, "APPROVED", "", %{"html_url" => "#{@web}/pulls/7"})])
  end

  step "the user reacts with a heart to the review", context do
    [%{"id" => id, "kind" => "review"}] = activity(context)["comments"]
    heart = %{"subjectId" => id, "content" => "heart", "reacted" => true}

    {reply, context} =
      World.call(context, "pullRequests.setReaction", Map.merge(Shared.pr_ref(context), heart))

    Map.put(context, :reply, reply)
  end

  # `review/4` numbers the comment a review's words made 100 past the review.
  step "the heart is given to the comment that review made on the host", context do
    assert {:ok, _} = context.reply
    assert [%{"content" => "heart"}] = posts(context, "#{@api}/issues/comments/105/reactions")

    assert [%{"reactions" => [%{"content" => "heart", "count" => 1, "viewerHasReacted" => true}]}] =
             activity(context)["comments"]

    context
  end

  # --- checks ---------------------------------------------------------------------------

  step "pull request {int} is on a Forgejo server and a check's details page is given as {string}",
       %{args: [number, path]} = context do
    forgejo(context, number, statuses: [status("success", %{"target_url" => path})])
  end

  # What a client opens is the link the check carries.
  step "the user opens the details of the check", context do
    [%{"url" => url}] = Shared.pr_detail!(context)["checks"]
    Map.put(context, :opened, url)
  end

  step "the browser opens that page on the Forgejo server", context do
    assert context.opened == "https://codeberg.org/acme/shop/actions/runs/12/jobs/37"
    context
  end

  step "a commit status on Forgejo that is {string}", %{args: [state]} = context do
    forgejo(context, 7, statuses: [status(state)])
  end

  step "the user reads the checks of the pull request", context do
    assert {:ok, %{"checks" => checks}} =
             call(context, "pullRequests.checks", Shared.pr_ref(context))

    Map.put(context, :checks, checks)
  end

  step ~r/^the check is reported as (?<state>passing|failing|pending)$/,
       %{args: [state]} = context do
    status = %{"passing" => "success", "failing" => "failure", "pending" => "pending"}[state]
    assert [%{"name" => "ci / build", "status" => ^status}] = context.checks
    context
  end

  # --- a long conversation --------------------------------------------------------------

  # 200 of each, one a minute in turn: comment, review, line comment.
  step "a Forgejo pull request whose comments, reviews and line comments run past five hundred entries",
       context do
    at = &%{&1 => minute(&2)}

    forgejo(context, 7,
      comments: for(i <- 0..199, do: comment(1000 + i, "Comment #{i}", at.("created_at", 3 * i))),
      reviews:
        for(
          i <- 0..199,
          do:
            review(
              2000 + i,
              "COMMENT",
              "Review #{i}",
              Map.put(at.("submitted_at", 3 * i + 1), "comments_count", 1)
            )
        ),
      lines:
        Map.new(0..199, fn i ->
          {2000 + i, [line_comment(3000 + i, at.("created_at", 3 * i + 2))]}
        end)
    )
  end

  step "the first five hundred are shown", context do
    ids = Enum.map(context.activity["comments"], & &1["id"])

    all =
      Enum.flat_map(0..199, &["#{1000 + &1}", "review:#{2000 + &1}", "#{3000 + &1}"])

    assert ids == Enum.take(all, 500)
    assert context.activity["commentCount"] == 600
    context
  end

  # --- the fake -------------------------------------------------------------------------

  defp forgejo(context, number, opts) do
    context = World.create_project(context, @repository)
    root = World.project(context, @repository).root
    World.git!(root, ["remote", "add", "origin", "#{@web}.git"])

    held =
      Map.merge(
        %{comments: [], reviews: [], lines: %{}, statuses: [], head: @head, reactions: %{}},
        Map.new(opts)
      )

    state =
      ExUnit.Callbacks.start_supervised!({Agent, fn -> held end}, id: :forgejo_review_state)

    context
    |> Shared.forgejo_api(routes(state, number, held))
    |> Map.merge(%{forgejo_state: state, pr_repository: @repository, pr_number: number})
  end

  defp update(context, fun) do
    Agent.update(context.forgejo_state, fun)
    context
  end

  defp routes(state, number, held) do
    get = fn key -> Agent.get(state, & &1[key]) end

    reviews =
      for %{"id" => id} = review <- held.reviews, reduce: %{} do
        routes ->
          Map.merge(routes, %{
            "#{@api}/pulls/#{number}/reviews/#{id}" => {200, review},
            "#{@api}/pulls/#{number}/reviews/#{id}/comments" => fn _ ->
              {200, get.(:lines)[id] || []}
            end
          })
      end

    said = Enum.map(held.comments ++ Enum.concat(Map.values(held.lines)), & &1["id"])

    reactions =
      for id <- said ++ Enum.map(held.reviews, &(&1["id"] + 100)), into: %{} do
        {"#{@api}/issues/comments/#{id}/reactions", &reactions(state, id, &1)}
      end

    %{
      "/api/v1/user" => {200, user("octocat")},
      @api => {200, %{"full_name" => @repository, "permissions" => %{"push" => true}}},
      "#{@api}/collaborators" => {200, []},
      "#{@api}/branch_protections" => {200, []},
      "#{@api}/pulls/#{number}" => {200, pull(number, held.head)},
      "#{@api}/pulls/#{number}/commits" => {200, []},
      "#{@api}/pulls/#{number}/reviews" => fn
        %{method: "POST"} -> {200, %{"id" => 9}}
        conn -> page(conn, held.reviews)
      end,
      "#{@api}/issues/#{number}/comments" => {200, held.comments},
      "#{@api}/issues/#{number}/reactions" => {200, nil},
      "#{@api}/commits/#{held.head}/status" => {200, %{"statuses" => held.statuses}}
    }
    |> Map.merge(reviews)
    |> Map.merge(reactions)
  end

  defp page(conn, rows) do
    %{"page" => page, "limit" => limit} = URI.decode_query(conn.query_string)
    {page, limit} = {String.to_integer(page), String.to_integer(limit)}
    {200, Enum.slice(rows, (page - 1) * limit, limit)}
  end

  defp reactions(state, id, %{method: "POST"} = conn) do
    given = %{
      "content" => JSON.decode!(conn.assigns.fake_http_body)["content"],
      "user" => user("octocat")
    }

    Agent.update(
      state,
      &update_in(&1, [:reactions, id], fn held -> (held || []) ++ [given] end)
    )

    {201, given}
  end

  # A host with no reactions on a comment answers null.
  defp reactions(state, id, _conn), do: {200, Agent.get(state, & &1.reactions[id])}

  defp pull(number, head) do
    %{
      "number" => number,
      "title" => "Add the tax table",
      "body" => "",
      "html_url" => "#{@web}/pulls/#{number}",
      "state" => "open",
      "merged" => false,
      "mergeable" => true,
      "user" => user("hubot"),
      "created_at" => minute(0),
      "updated_at" => minute(1),
      "base" => %{"ref" => "main", "sha" => "2222222", "repo" => %{"full_name" => @repository}},
      "head" => %{
        "ref" => "feature/tax",
        "sha" => head,
        "repo" => %{"full_name" => @repository}
      }
    }
  end

  defp user(login), do: %{"login" => login, "full_name" => "", "avatar_url" => ""}

  defp minute(n),
    do: ~U[2026-12-01 10:00:00Z] |> DateTime.add(n, :minute) |> DateTime.to_iso8601()

  defp review(id, state, body, fields \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "state" => state,
        "body" => body,
        "dismissed" => false,
        "comments_count" => 0,
        "html_url" => "#{@web}/pulls/7#issuecomment-#{id + 100}",
        "submitted_at" => minute(5),
        "user" => user("mona")
      },
      fields
    )
  end

  defp comment(id, body, fields) do
    Map.merge(
      %{
        "id" => id,
        "body" => body,
        "html_url" => "#{@web}/pulls/7#issuecomment-#{id}",
        "user" => user("mona")
      },
      fields
    )
  end

  defp line_comment(id, fields) do
    comment(
      id,
      "Line #{id}",
      Map.merge(
        %{
          "path" => "src/cart.ts",
          "position" => 3,
          "original_position" => 0,
          "resolver" => nil,
          "created_at" => minute(6)
        },
        fields
      )
    )
  end

  defp status(state, fields \\ %{}) do
    Map.merge(
      %{"context" => "ci / build", "status" => state, "description" => "", "target_url" => ""},
      fields
    )
  end

  # --- asking ---------------------------------------------------------------------------

  defp call(context, method, payload), do: context |> World.call(method, payload) |> elem(0)

  defp activity(context) do
    assert {:ok, activity} = call(context, "pullRequests.activity", Shared.pr_ref(context))
    activity
  end

  defp posts(context, path) do
    for %{"method" => "POST", "path" => ^path, "body" => body} <-
          FakeHttp.requests(context.forgejo),
        do: JSON.decode!(body)
  end
end
