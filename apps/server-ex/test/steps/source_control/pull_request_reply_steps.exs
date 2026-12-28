defmodule HalC2.Steps.SourceControl.PullRequestReply do
  @moduledoc """
  Steps for "A pull request action shows the host's reply at once" in
  `features/source-control/pull-request-actions.feature`. The fake GitHub answers the
  action's mutation with the pull request as it leaves it, and every read with the pull
  request as it was before, so what a client is shown can only come from the reply.
  https://docs.github.com/en/graphql/reference/mutations
  """
  use Cucumber.StepDefinition
  # Step files compile one by one; the thread steps are in a later one.
  @compile {:no_warn_undefined, HalC2.Steps.SourceControl.PullRequestThreads}
  import ExUnit.Assertions

  alias HalC2.Steps.SourceControl.{PullRequestThreads, Shared}
  alias HalC2.Test.Mc.World

  @repository "acme/shop"
  @thread "Tax work"
  @at "2026-09-20T00:00:00Z"

  # What each action is asked with, the mutation it makes, and what its reply changes.
  @actions %{
    "merges" =>
      {"merge", "mergePullRequest", %{},
       %{"state" => "MERGED", "mergedAt" => @at, "closedAt" => @at}},
    "closes" => {"close", "closePullRequest", %{}, %{"state" => "CLOSED", "closedAt" => @at}},
    "marks ready for review" =>
      {"ready", "markPullRequestReadyForReview", %{"isDraft" => true}, %{"isDraft" => false}},
    "turns auto-merge on" =>
      {"enable-auto-merge", "enablePullRequestAutoMerge", %{"mergeStateStatus" => "BLOCKED"},
       %{"autoMergeRequest" => %{"mergeMethod" => "MERGE"}}}
  }

  step ~r/^the user (?<action>merges|closes|marks ready for review|turns auto-merge on) pull request (?<number>\d+) on GitHub$/,
       %{args: [action, number]} = context do
    {action, mutation, before, change} = @actions[action]
    number = String.to_integer(number)

    pull =
      Map.merge(
        %{
          "state" => "OPEN",
          "isDraft" => false,
          "mergeStateStatus" => "CLEAN",
          "updatedAt" => "2026-09-02T00:00:00Z",
          "mergedAt" => nil,
          "closedAt" => nil,
          "headRefOid" => Shared.pr_sha(),
          "autoMergeRequest" => nil
        },
        before
      )

    context =
      context
      |> Shared.reshape_pr(Map.put(pull, "id", Shared.pr_node_id()))
      |> World.cli_rules([
        %{
          "args" => ["api graphql"],
          "repository" => @repository,
          "pulls" => [Shared.gh_pr(@repository, number, pull)]
        },
        %{
          "args" => ["api graphql"],
          "stdin" => ["PullRequestSummaries"],
          "summaries" => %{
            "#{@repository}##{number}" => Shared.gh_pr(@repository, number, pull) |> summary()
          }
        },
        %{
          "args" => ["api graphql"],
          "stdin" => ["#{mutation}(input"],
          "stdout" => %{
            "data" => %{
              mutation => %{
                "pullRequest" => Map.merge(pull, Map.put(change, "updatedAt", @at))
              }
            }
          }
        }
      ])
      |> Map.put(:summaries, true)
      |> PullRequestThreads.link(@repository, number, @thread)

    # Everything a client has on screen, as it was before.
    shown = %{"state" => "open", "isDraft" => pull["isDraft"]}
    card(context, shown)
    assert Map.take(Shared.pr_detail!(context), Map.keys(shown)) == shown
    assert Map.take(row(context), Map.keys(shown)) == shown

    context = Map.merge(context, %{mutation: mutation, asked: Shared.host_calls(context)})
    ref = context |> Shared.pr_ref() |> Map.put("action", action)
    {reply, context} = World.call(context, "pullRequests.runAction", ref)
    assert {:ok, nil} = reply
    context
  end

  @shows %{
    "merged" => %{"state" => "merged", "mergedAt" => @at, "closedAt" => @at},
    "closed" => %{"state" => "closed", "closedAt" => @at},
    "ready for review" => %{"state" => "open", "isDraft" => false},
    "set to auto-merge" => %{"state" => "open", "autoMergeEnabled" => true}
  }

  step ~r/^the pull request, its row in the list and its thread's card show it (?<state>.+) from the host's reply$/,
       %{args: [state]} = context do
    shows = Map.put(@shows[state], "updatedAt", @at)
    detail = Shared.pr_detail!(context)
    assert Map.take(detail, Map.keys(shows)) == shows

    # A row has no closing times.
    row = Map.drop(shows, ~w(mergedAt closedAt))
    assert Map.take(row(context), Map.keys(row)) == row
    card(context, shows)
    context
  end

  step "the MC does not read the pull request again to learn it", context do
    # The request the action is checked against, and the action itself.
    made = context |> World.cli_calls("api graphql") |> Enum.take(-2)
    assert [permissions, action] = made
    assert permissions["stdin"] =~ "viewerCanUpdate viewerDidAuthor"
    assert action["stdin"] =~ context.mutation
    assert Shared.host_calls(context) == context.asked + 2
    context
  end

  defp row(context) do
    {reply, _} = World.call(context, "pullRequests.list", %{"state" => "all"})
    assert {:ok, %{"entries" => [row]}} = reply
    row
  end

  defp card(context, shows) do
    World.await_row(World.thread_id(context, @thread), fn row ->
      match?([%{"snapshot" => %{}}], row["pullRequests"]) and
        Map.take(hd(row["pullRequests"])["snapshot"], Map.keys(shows)) == shows
    end)
  end

  defp summary(pull),
    do: Map.drop(pull, ~w(reviewRequests latestReviews labels statusCheckRollup))
end
