defmodule HalC2.Steps.SourceControl.PullRequestActionsHosts do
  @moduledoc """
  GitLab and Bitbucket steps of `features/source-control/pull-request-actions.feature`, and
  those its outlines share between GitLab and Azure DevOps. GitLab and Bitbucket keep what
  becomes of the request (`HalC2.Test.FakeGitLab`, `HalC2.Test.FakeBitbucketPull`), so a
  step reads back what it then is; Azure is the fake `az`, whose calls are read.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.SourceControl.{PullRequestActionsAzure, Shared}
  alias HalC2.Test.{FakeBitbucketPull, FakeGitLab, Mc}
  alias HalC2.Test.Mc.World

  @repository "acme/shop"

  @doc """
  Makes the host of "an open change request on <host>", which is not asked anything until
  an action is, answer for it: a GitLab whose pipeline still runs, or Azure DevOps. Any
  other scenario's context is returned as it is.
  """
  def answering(%{pr_project: "on-gitlab"} = context), do: serve(context, pipeline: :running)

  def answering(%{pr_project: "on-azure-devops"} = context),
    do: PullRequestActionsAzure.answer(context, "https://dev.azure.com/acme/infra/_git/infra")

  def answering(context), do: context

  defp serve(context, opts) do
    ExUnit.Callbacks.start_supervised!({FakeGitLab, opts})
    World.put_app_env(:glab_command, FakeGitLab.write_cli(Mc.tmp_dir(context.mc, "gitlab")))
    context
  end

  # A project on gitlab.com with merge request 7, on a GitLab started with `opts`.
  defp gitlab(context, opts) do
    context = World.create_project(context, @repository)
    root = World.project(context, @repository).root
    World.git!(root, ["remote", "add", "origin", "git@gitlab.com:#{@repository}.git"])

    context
    |> Map.merge(%{pr_repository: @repository, pr_number: 7})
    |> serve(opts)
  end

  @doc """
  A project on bitbucket.org with pull request 7, `pull` and `routes` being what
  `FakeBitbucketPull.start/2` takes.
  """
  def bitbucket(context, pull \\ %{}, routes \\ %{}) do
    context = World.create_project(context, @repository)
    root = World.project(context, @repository).root
    World.git!(root, ["remote", "add", "origin", "git@bitbucket.org:#{@repository}.git"])

    fake = FakeBitbucketPull.start(pull, routes)
    Shared.put_env("HAL_C2_BITBUCKET_API_BASE_URL", fake.base)
    Shared.put_env("HAL_C2_BITBUCKET_ACCESS_TOKEN", "a-token")
    Map.merge(context, %{pr_repository: @repository, pr_number: 7, bitbucket: fake})
  end

  # Bitbucket answering the lookup of what the account may do with `answer`.
  defp permission(context, answer, routes \\ %{}),
    do: bitbucket(context, %{}, Map.put(routes, FakeBitbucketPull.permission(), answer))

  defp act(context, action, extra \\ %{}) do
    input = context |> Shared.pr_ref() |> Map.put("action", action) |> Map.merge(extra)
    {reply, context} = World.call(context, "pullRequests.runAction", input)
    Map.put(context, :reply, reply)
  end

  defp told(%{reply: {:error, _, %{"detail" => detail}}}), do: detail

  # --- merging ---------------------------------------------------------------------------

  step "the user merges a GitLab merge request", context do
    # Signed in to GitLab, so that what was read is kept.
    context = gitlab(context, token: "a-token")
    assert Shared.pr_detail!(context)["state"] == "open"
    FakeGitLab.change(%{"title" => "Renamed meanwhile"})
    assert Shared.pr_detail!(context)["title"] == "Cart totals"
    act(context, "merge")
  end

  step "the MC reads the merge request again to show it merged", context do
    # Nothing in the answer says what the merge request is now.
    assert {:ok, nil} = context.reply
    assert %{"state" => "merged"} = Shared.pr_detail!(context)
    context
  end

  step "a GitLab merge request whose pipeline is still running", context do
    gitlab(context, pipeline: :running)
  end

  step "the user merges it", context do
    act(context, "merge")
  end

  step "the merge request is merged now", context do
    assert {:ok, _} = context.reply
    assert %{merged: %{sha: "head-1"}} = FakeGitLab.state()
    context
  end

  step "auto-merge is not left armed", context do
    assert %{mr: %{"merge_when_pipeline_succeeds" => false}} = FakeGitLab.state()
    refute Shared.pr_detail!(context)["autoMergeEnabled"]
    context
  end

  step "a GitLab project that only merges a merge request at a stated head", context do
    gitlab(context, stated_head: true, pipeline: :running)
  end

  step "the user merges one of its merge requests or arms auto-merge", context do
    context
    |> act("enable-auto-merge")
    |> then(&Map.put(&1, :armed, {&1.reply, FakeGitLab.state().mr}))
    |> act("merge")
  end

  step "the merge names the merge request's current head and GitLab accepts it", context do
    assert {{:ok, _}, %{"merge_when_pipeline_succeeds" => true}} = context.armed
    assert {:ok, _} = context.reply
    assert %{merged: %{sha: "head-1"}, writes: writes} = FakeGitLab.state()
    assert [{"mr/merge", %{"sha" => "head-1"}}, {"mr/merge", %{"sha" => "head-1"}}] = writes
    context
  end

  step "when that head cannot be read the user is told and nothing is merged", context do
    FakeGitLab.change(%{
      "state" => "opened",
      "sha" => nil,
      "merge_when_pipeline_succeeds" => false
    })

    before = length(FakeGitLab.state().writes)

    for action <- ["merge", "enable-auto-merge"] do
      assert told(act(context, action)) =~
               "GitLab did not say which commit the merge request is at."
    end

    assert %{writes: writes, mr: %{"state" => "opened"}} = FakeGitLab.state()
    assert length(writes) == before
    context
  end

  # --- what is offered -------------------------------------------------------------------

  step "a GitLab project that does not allow squash merges", context do
    gitlab(context, squash_option: "never")
  end

  step "the user looks at the actions of one of its merge requests", context do
    Map.put(context, :detail, Shared.pr_detail!(context))
  end

  step "squash is not among the merge methods offered", context do
    assert %{"merge" => true, "squash" => false} = context.detail["mergeCapabilities"]
    assert "merge" in context.detail["viewerPermissions"]["actions"]
    context
  end

  step "a GitLab merge request that is behind its target", context do
    context = gitlab(context, mr: %{"diverged_commits_count" => 2})
    detail = Shared.pr_detail!(context)
    assert %{"baseComparison" => "behind", "behindBy" => 2} = detail
    # Which way it can be brought up to date is said before anybody tries.
    assert detail["capabilities"]["updateMethods"] == ["rebase"]
    context
  end

  step "the merge request is not changed", context do
    assert %{writes: [], rebased: 0} = FakeGitLab.state()
    context
  end

  # --- auto-merge on either host ---------------------------------------------------------

  step ~r/^auto-merge is armed on a change request on (?<host>GitLab|Azure DevOps)$/,
       %{args: [host]} = context do
    context =
      case host do
        "GitLab" ->
          gitlab(context, pipeline: :running, mr: %{"merge_when_pipeline_succeeds" => true})

        "Azure DevOps" ->
          context = PullRequestActionsAzure.open(context, 7)

          PullRequestActionsAzure.answer(
            context,
            "https://dev.azure.com/acme/shop/_git/shop",
            [],
            %{
              "autoCompleteSetBy" => %{"uniqueName" => "ada@example.com"}
            }
          )
      end

    assert Shared.pr_detail!(context)["autoMergeEnabled"] == true
    context
  end

  step "the user enables auto-merge with the squash method", context do
    context |> answering() |> act("enable-auto-merge", %{"mergeMethod" => "squash"})
  end

  step "GitLab will merge it once it is ready", context do
    armed!(context)
    context
  end

  step "GitLab will merge it by squashing once it is ready", context do
    assert %{squash: true} = armed!(context)
    context
  end

  step "GitLab will not merge it by itself", context do
    assert {:ok, _} = context.reply
    assert Shared.pr_detail!(context)["autoMergeEnabled"] == false
    :ok = FakeGitLab.pass()
    assert %{merged: nil} = FakeGitLab.state()
    context
  end

  step "Azure DevOps will merge it once it is ready", context do
    assert ["--auto-complete", "true" | _] = updated!(context)
    context
  end

  step "Azure DevOps will merge it by squashing once it is ready", context do
    assert ["--auto-complete", "true", "--squash", "true" | _] = updated!(context)
    context
  end

  step "Azure DevOps will not merge it by itself", context do
    assert ["--auto-complete", "false" | _] = updated!(context)
    context
  end

  # Not merged while the pipeline runs, and merged by GitLab once it passed: how.
  defp armed!(context) do
    assert {:ok, _} = context.reply
    assert %{merged: nil} = FakeGitLab.state()
    assert Shared.pr_detail!(context)["autoMergeEnabled"] == true
    :ok = FakeGitLab.pass()
    assert %{merged: %{sha: "head-1"} = merged} = FakeGitLab.state()
    merged
  end

  # What the one change asked of Azure was, after the pull request it names.
  defp updated!(context) do
    assert {:ok, _} = context.reply
    assert [%{"args" => args}] = World.cli_calls(context, "pr update")
    assert ["repos", "pr", "update", "--id", "7" | change] = args
    change
  end

  # --- Bitbucket --------------------------------------------------------------------------

  @refusal "You need two approvals to merge into main."

  step "a Bitbucket pull request that was declined", context do
    bitbucket(context, %{"state" => "DECLINED", "closed_on" => "2030-01-03T10:00:00+00:00"})
  end

  step "reopening is not offered", context do
    assert %{"state" => "closed", "capabilities" => can} = Shared.pr_detail!(context)
    refute "reopen" in can["actions"]
    refute "reopen" in context.viewer["actions"]
    # What is not offered is refused, and Bitbucket is not asked for it.
    assert told(act(context, "reopen")) =~ "cannot"
    assert FakeBitbucketPull.posts(context.bitbucket) == []
    context
  end

  step "an open pull request on Bitbucket", context do
    context = bitbucket(context)
    assert Shared.pr_detail!(context)["state"] == "open"
    context
  end

  step "the user closes it", context do
    act(context, "close")
  end

  step "the pull request is declined", context do
    assert {:ok, _} = context.reply
    assert %{"state" => "DECLINED"} = FakeBitbucketPull.now(context.bitbucket)
    assert [{"/decline", _}] = FakeBitbucketPull.posts(context.bitbucket)
    assert Shared.pr_detail!(context)["state"] == "closed"
    context
  end

  step "a Bitbucket pull request in a repository where the configured account can only read",
       context do
    permission(context, {200, %{"values" => [%{"permission" => "read"}]}})
  end

  step "merging is not offered", context do
    refute "merge" in context.viewer["actions"]
    refute Enum.any?(Map.values(Shared.pr_detail!(context)["mergeCapabilities"]))
    context
  end

  step "declining, commenting and reviewing are offered", context do
    assert %{"actions" => ["close"], "comment" => true, "verdicts" => verdicts} = context.viewer
    assert Enum.sort(verdicts) == ~w(approve comment request-changes)

    # And each can be done.
    ref = Shared.pr_ref(context)
    comment = Map.put(ref, "body", "Why?")
    assert {{:ok, _}, _} = World.call(context, "pullRequests.comment", comment)
    review = Map.merge(ref, %{"verdict" => "approve", "body" => "", "comments" => []})
    assert {{:ok, _}, _} = World.call(context, "pullRequests.submitReview", review)
    assert {:ok, _} = act(context, "close").reply

    assert [{"/comments", %{"content" => %{"raw" => "Why?"}}}, {"/approve", _}, {"/decline", _}] =
             FakeBitbucketPull.posts(context.bitbucket)

    context
  end

  step "Bitbucket no longer answers the repository permission lookup", context do
    permission(context, {410, %{"error" => %{"message" => "This API was removed."}}})
  end

  step ~r/^Bitbucket answers the workspace's repository permission lookup with (?<status>\d+)$/,
       %{args: [status]} = context do
    permission(context, {String.to_integer(status), %{}}, %{
      (FakeBitbucketPull.pull() <> "/merge") => {403, %{"error" => %{"message" => @refusal}}}
    })
  end

  step "Bitbucket refuses the repository permission lookup with an authentication failure",
       context do
    permission(context, {401, %{}})
  end

  step "the user looks at the actions of a Bitbucket pull request", context do
    {reply, context} = World.call(context, "pullRequests.detail", Shared.pr_ref(context))

    context
    |> Map.put(:reply, reply)
    |> Map.put(:asked, HalC2.Test.FakeHttp.requests(context.bitbucket.log))
  end

  step "merging is offered", context do
    assert {:ok, detail} = context.reply
    assert "merge" in detail["viewerPermissions"]["actions"]
    assert %{"merge" => true, "squash" => true} = detail["mergeCapabilities"]
    # The lookup was made, and it is its refusal that reads as granted.
    assert Enum.any?(context.asked, &(&1["path"] == FakeBitbucketPull.permission()))
    context
  end

  step "a merge Bitbucket refuses fails with Bitbucket's reason", context do
    assert told(act(context, "merge")) =~ @refusal
    assert %{"state" => "OPEN"} = FakeBitbucketPull.now(context.bitbucket)
    context
  end

  step "the lookup is reported as failed", context do
    assert {:error, _, error} = context.reply
    assert %{"provider" => "bitbucket", "reason" => "cli-unauthenticated"} = error
    context
  end
end
