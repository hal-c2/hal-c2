defmodule HalC2.Steps.SourceControl.PullRequestActionsAzure do
  @moduledoc """
  Azure DevOps steps of `features/source-control/pull-request-actions.feature`. Azure is
  the fake `az`; `open/2` answers for the scenario's pull request in the project
  `acme/shop/_git/shop`, whose remote is on dev.azure.com.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @repository "acme/shop/_git/shop"
  @web "https://dev.azure.com/acme/shop/_git/shop"
  @org "https://dev.azure.com/acme"
  @refused "ERROR: TF401027: You need the Git 'PullRequestContribute' permission to perform this action."

  @doc """
  Answers for pull request `number` of `acme/shop/_git/shop` (made here unless the
  scenario has it), as `answer/4` does.
  """
  def open(context, number, threads \\ []) do
    context =
      if Map.has_key?(context[:projects] || %{}, @repository) do
        context
      else
        context = World.create_project(context, @repository)
        World.git!(World.project(context, @repository).root, ["remote", "add", "origin", @web])
        context
      end

    context
    |> Map.merge(%{pr_repository: @repository, pr_number: number})
    |> answer(@web, threads)
  end

  @doc """
  Answers for the scenario's pull request in the repository at `web`: its read, with
  `fields` over what it has, its policies and threads, and every change asked of it.
  """
  def answer(%{pr_number: number} = context, web, threads \\ [], fields \\ %{}) do
    pr = Map.merge(pr(number, web), fields)

    context
    |> World.fake_cli(["az"])
    |> World.cli_rules([
      %{"cmd" => "az", "args" => ["pr show", "--id #{number}"], "stdout" => pr},
      %{"cmd" => "az", "args" => ["pr policy list"], "stdout" => []},
      %{
        "cmd" => "az",
        "args" => ["--resource pullRequestThreads"],
        "stdout" => %{"value" => threads}
      },
      %{"cmd" => "az", "args" => ["pr update"], "stdout" => pr},
      %{"cmd" => "az", "args" => ["pr reviewer"], "stdout" => []}
    ])
  end

  defp pr(number, web) do
    name = web |> String.split("/") |> List.last()

    %{
      "pullRequestId" => number,
      "title" => "Add the tax table",
      "description" => "Adds the tax table.",
      "status" => "active",
      "isDraft" => false,
      "sourceRefName" => "refs/heads/feature/tax",
      "targetRefName" => "refs/heads/main",
      "creationDate" => "2026-07-01T09:00:00Z",
      "createdBy" => %{"uniqueName" => "ada@example.com", "displayName" => "Ada"},
      "reviewers" => [],
      "repository" => %{
        "id" => "#{name}-guid",
        "name" => name,
        "webUrl" => web,
        "project" => %{"id" => "project-guid", "name" => name}
      },
      "_links" => %{"web" => %{"href" => "#{web}/pullrequest/#{number}"}}
    }
  end

  defp calls(context), do: World.cli_calls(context) |> Enum.filter(&(&1["cmd"] == "az"))

  defp request_reviewers(context, ids) do
    {reply, context} =
      World.call(
        context,
        "pullRequests.requestReviewers",
        Shared.pr_ref(context)
        |> Map.merge(%{
          "reviewers" => for(id <- ids, do: %{"kind" => "user", "id" => id}),
          "requested" => true
        })
      )

    Map.put(context, :reply, reply)
  end

  # --- comments ------------------------------------------------------------------------

  step "a comment the user wrote on an Azure DevOps pull request", context do
    thread = %{
      "id" => 11,
      "status" => "active",
      "comments" => [
        %{
          "id" => 1,
          "content" => "Should this round down?",
          "publishedDate" => "2026-07-05T10:00:00Z",
          "commentType" => "text",
          "author" => %{"uniqueName" => "ada@example.com", "displayName" => "Ada"}
        }
      ]
    }

    open(context, 42, [thread])
  end

  step "the user wants to edit it", context do
    {{:ok, activity}, context} =
      World.call(context, "pullRequests.activity", Shared.pr_ref(context))

    [comment] = activity["comments"]
    before = length(calls(context))

    {reply, context} =
      World.call(
        context,
        "pullRequests.updateComment",
        Shared.pr_ref(context)
        |> Map.merge(%{"commentId" => comment["id"], "kind" => comment["kind"], "body" => "No."})
      )

    Map.merge(context, %{
      comment: comment,
      reply: reply,
      asked_on_edit: length(calls(context)) - before,
      detail: Shared.pr_detail!(context)
    })
  end

  step "the user is sent to Azure DevOps to change it", context do
    # Nothing offers to rewrite it here, and the comment links to its thread on Azure.
    assert context.detail["capabilities"]["edit"]["comment"] == false
    assert context.comment["url"] == "#{@web}/pullrequest/42?discussionId=11"

    assert {:error, _, %{"detail" => "This host cannot rewrite a comment."}} = context.reply
    assert context.asked_on_edit == 0
    context
  end

  # --- actions -------------------------------------------------------------------------

  step "merging, closing, reopening, marking ready and returning to draft are offered",
       context do
    for action <- ~w(merge close reopen ready draft),
        do: assert(action in context.viewer["actions"])

    detail = Shared.pr_detail!(context)
    assert %{"merge" => true, "squash" => true, "rebase" => false} = detail["mergeCapabilities"]
    assert detail["capabilities"]["mergeMethods"] == ["merge", "squash"]
    context
  end

  step "auto-merge and its cancelling are offered", context do
    assert "enable-auto-merge" in context.viewer["actions"]
    assert "disable-auto-merge" in context.viewer["actions"]
    context
  end

  step "a refusal from Azure DevOps is shown when an action is not allowed after all", context do
    context =
      World.cli_rules(context, [
        %{"cmd" => "az", "args" => ["pr update"], "exit" => 1, "stderr" => @refused}
      ])

    {reply, context} =
      World.call(
        context,
        "pullRequests.runAction",
        Shared.pr_ref(context) |> Map.put("action", "close")
      )

    assert {:error, _, %{"detail" => detail}} = reply
    assert detail =~ "TF401027"

    assert [%{"args" => args}] = World.cli_calls(context, "pr update")
    assert ["repos", "pr", "update", "--id", "1", "--status", "abandoned" | _] = args
    context
  end

  step "the user merges it with the rebase method", context do
    {reply, context} =
      World.call(
        context,
        "pullRequests.runAction",
        Shared.pr_ref(context) |> Map.merge(%{"action" => "merge", "mergeMethod" => "rebase"})
      )

    Map.put(context, :reply, reply)
  end

  step "the pull request is not merged", context do
    assert World.cli_calls(context, "pr update") == []
    context
  end

  # --- reviewers -----------------------------------------------------------------------

  step "asking {string} for a review is accepted", %{args: [email]} = context do
    context = request_reviewers(context, [email])
    assert {:ok, _} = context.reply

    assert [%{"args" => args}] = World.cli_calls(context, "pr reviewer add")

    assert ["repos", "pr", "reviewer", "add", "--id", "1", "--reviewers", ^email | rest] = args
    assert Enum.take(rest, 4) == ["--detect", "false", "--org", @org]
    context
  end

  step "the user asks a reviewer named like a command line option to review it", context do
    context
    |> Map.put(:calls_before, length(calls(context)))
    |> request_reviewers(["--org=https://evil.example"])
  end

  step "no reviewer is added", context do
    assert {:error, _, _} = context.reply
    assert World.cli_calls(context, "pr reviewer") == []
    context
  end

  step "the host is not asked anything", context do
    assert length(calls(context)) == context.calls_before
    context
  end

  # --- checkout ------------------------------------------------------------------------

  # Azure publishes no pull request ref, so its head is fetched as the branch it names
  # from the checkout's remote, here a bare repository the remote is rewritten to.
  step "an Azure DevOps repository has an open pull request", context do
    context = open(context, 7)
    root = World.project(context, @repository).root
    bare = Path.join(Mc.tmp_dir(context.mc, "azure"), "shop.git")
    World.git!(root, ["init", "-q", "--bare", "-b", "main", bare])
    World.git!(root, ~w(checkout -q -b feature/tax))
    World.commit!(root, %{"tax.txt" => "tax\n"}, "Add the tax table")
    World.git!(root, ["push", "-q", bare, "feature/tax"])
    World.git!(root, ~w(checkout -q -))
    World.git!(root, ~w(branch -q -D feature/tax))
    World.git!(root, ["config", "url.#{bare}.insteadOf", @web])
    Map.put(context, :cwd, root)
  end

  step "the user checks out that pull request locally", context do
    {reply, context} =
      World.call(context, "git.preparePullRequestThread", %{
        "cwd" => context.cwd,
        "reference" => "#{@web}/pullrequest/7",
        "mode" => "local"
      })

    Map.put(context, :reply, reply)
  end

  step "the checkout succeeds without passing unsupported flags to the Azure CLI", context do
    assert {:ok, %{"branch" => "feature/tax", "pullRequest" => %{"number" => 7}}} =
             context.reply

    assert World.git!(context.cwd, ~w(branch --show-current)) == "feature/tax"
    # `az repos pr checkout`, which takes no `--detect` or `--org`, is never run: the head
    # is fetched with git, and `az` is asked only to read the pull request.
    assert World.cli_calls(context, "pr checkout") == []
    assert [%{"args" => ["repos", "pr", "show" | _]}] = calls(context)
    context
  end
end
