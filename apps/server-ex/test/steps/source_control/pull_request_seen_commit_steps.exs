defmodule HalC2.Steps.SourceControl.PullRequestSeenCommit do
  @moduledoc """
  Steps for a pull request that was pushed to after the user read it: merges and
  auto-merge in `features/source-control/pull-request-actions.feature`, viewed marks in
  `pull-request-review.feature`. The pull request is `HalC2.Test.FakePullRequest`, read at
  its first commit; `context.seen` is the host it is on and the commit the user read.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.FakePullRequest, as: Pull
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @hosts %{
    "GitHub" => "github",
    "GitLab" => "gitlab",
    "Forgejo" => "forgejo",
    "Azure DevOps" => "azure-devops"
  }
  @files %{"src/cart.ts" => "cart-1", "src/tax.ts" => "tax-1"}

  defp read(context, host) do
    Mc.ensure(HalC2.PullRequests.Refreshes)
    Mc.ensure({Pull, files: @files})
    Pull.install(Mc.tmp_dir(context.mc, "hosts"), &World.put_app_env/2, &World.put_env/2)
    Map.put(context, :seen, %{host: Map.fetch!(@hosts, host), commit: Pull.commit(1)})
  end

  defp act(context, action, commit) do
    # GitHub takes auto-merge only while something is waited for.
    Pull.waits(action == "enable-auto-merge")
    input = %{"action" => action, "mergeMethod" => "squash", "expectedHeadSha" => commit}
    ref = Pull.ref(context.seen.host)
    {reply, context} = World.call(context, "pullRequests.runAction", Map.merge(ref, input))
    Map.put(context, :reply, reply)
  end

  defp mark(context, paths) do
    files = for path <- paths, do: %{"path" => path, "viewed" => true}
    input = %{"files" => files, "expectedHeadSha" => context.seen.commit}
    ref = Pull.ref(context.seen.host)
    {reply, context} = World.call(context, "pullRequests.setFilesViewed", Map.merge(ref, input))
    Map.put(context, :reply, reply)
  end

  defp marks(context) do
    ref = Pull.ref(context.seen.host)
    {%{"files" => files}, context} = World.call!(context, "pullRequests.filesViewed", ref)
    {Map.new(files, &{&1["path"], &1["state"]}), context}
  end

  defp told!(context, words) do
    assert {:error, _, %{"_tag" => "PullRequestOperationError", "detail" => ^words}} =
             context.reply

    context
  end

  # --- merging --------------------------------------------------------------------------

  step ~r/^the user read (?:the diff of )?an open pull request on (?<host>GitHub|Forgejo|Azure DevOps)$/,
       %{args: [host]} = context do
    read(context, host)
  end

  step "its author has pushed a commit since", context do
    Pull.push(%{"src/cart.ts" => "cart-2"})
    context
  end

  step "the user merges the pull request they read", context do
    act(context, "merge", context.seen.commit)
  end

  step "the user enables auto-merge on the pull request they read", context do
    act(context, "enable-auto-merge", context.seen.commit)
  end

  step "no commit of it is merged", context do
    assert %{merged: nil, auto: nil} = Pull.state()
    context
  end

  step "auto-merge is not enabled", context do
    assert %{merged: nil, auto: nil} = Pull.state()
    context
  end

  step ~r/^the user is told there are new commits since they read it, so (?<kept>it was not merged|auto-merge was not turned on)$/,
       %{args: [kept]} = context do
    told!(
      context,
      "There are new commits since you read this, so #{kept}. Refresh it before trying again."
    )
  end

  step "merging it after reading it again merges it with the new commit", context do
    context = act(context, "merge", Pull.commit(2))
    assert {:ok, nil} = context.reply
    assert %{merged: {2, :user}} = Pull.state()
    context
  end

  step "enabling it after reading it again enables it for the new commit", context do
    context = act(context, "enable-auto-merge", Pull.commit(2))
    assert {:ok, nil} = context.reply
    assert %{auto: 2} = Pull.state()
    context
  end

  # --- viewed marks -----------------------------------------------------------------------

  step "its author has pushed a change to {string} since, and none to {string}",
       %{args: [changed, _same]} = context do
    Pull.push(%{changed => "changed"})
    context
  end

  step "the user marks {string} and {string} viewed in the diff they read",
       %{args: paths} = context do
    mark(context, paths)
  end

  step "{string} reads as viewed on GitHub and {string} does not",
       %{args: [viewed, not_viewed]} = context do
    {marks, context} = marks(context)
    assert marks[viewed] == "viewed"
    assert marks[not_viewed] in [nil, "unviewed"]
    context
  end

  step "the user is told that {string} was not marked because there are new commits",
       %{args: [path]} = context do
    told!(
      context,
      "There are new commits since you read this, so #{path} was not marked viewed. " <>
        "Refresh it before trying again."
    )
  end

  # GitLab keeps no marks, so the environment records the commit itself.
  step "the user is reviewing a pull request diff drawn from commit A", context do
    read(context, "GitLab")
  end

  step "commit B modifying that file is pushed before the user refreshes the diff", context do
    Pull.push(%{"src/cart.ts" => "cart-2"})
    context
  end

  step "the user marks the file Viewed", context do
    context = mark(context, ["src/cart.ts"])
    assert {:ok, nil} = context.reply
    context
  end

  step "the MC records commit A as viewed so the file shows as Changed against commit B instead of Viewed",
       context do
    # "dismissed" is what a client shows as Changed.
    assert {%{"src/cart.ts" => "dismissed"}, context} = marks(context)
    context
  end
end
