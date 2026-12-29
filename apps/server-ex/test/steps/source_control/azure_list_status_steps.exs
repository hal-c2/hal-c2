defmodule HalC2.Steps.SourceControl.AzureListStatus do
  @moduledoc """
  Steps for the Azure DevOps scenarios of `pull-request-list.feature`,
  `status-and-changes.feature` and `pull-request-threads.feature` that read the
  repository the remote names: token sign-ins, names with a space, a literal `.git`
  or a leading `@`, branches holding `#`, the default branch, and what a checkout
  fetches. `az` is the fake CLI, as in the other Azure steps.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.SourceControl.PullRequestReviewAzure
  alias HalC2.Test.Mc.World

  @web "https://dev.azure.com/acme/shop/_git/web"

  # --- helpers -------------------------------------------------------------------------

  defp raw(number, extra \\ %{}) do
    Map.merge(
      %{
        "pullRequestId" => number,
        "title" => "Pull request #{number}",
        "sourceRefName" => "refs/heads/feature/#{number}",
        "targetRefName" => "refs/heads/main",
        "status" => "active",
        "isDraft" => false,
        "creationDate" => "2026-09-20T10:00:00Z",
        "createdBy" => %{"uniqueName" => "monalisa", "displayName" => "monalisa"},
        "reviewers" => [],
        "repository" => %{
          "name" => "web",
          "webUrl" => @web,
          "project" => %{"name" => "shop"}
        },
        "_links" => %{"web" => %{"href" => "#{@web}/pullrequest/#{number}"}}
      },
      extra
    )
  end

  defp az_project(context, remote, rules, title \\ "azure") do
    context = World.create_project(context, title)
    project = World.project(context, title)
    World.git!(project.root, ["remote", "add", "origin", remote])

    context
    |> World.fake_cli(["az"])
    |> World.cli_rules(rules)
    |> Map.put(:az, %{id: project.id, root: project.root})
  end

  defp listing(context, filters \\ %{}) do
    input = Map.put(filters, "state", "open")
    {reply, context} = World.call(context, "pullRequests.list", input)
    Map.put(context, :reply, reply)
  end

  defp entries(context) do
    assert {:ok, %{"entries" => entries}} = context.reply
    Enum.filter(entries, &(&1["projectId"] == context.az.id))
  end

  # --- token sign-in -------------------------------------------------------------------

  step "the Azure DevOps CLI is signed in only with a personal access token", context do
    Map.put(context, :az_token, true)
  end

  step ~r/^the user has (?<opened>opened a|opened no) pull request in "(?<repository>[^"]+)"$/,
       %{args: [opened, repository]} = context do
    own = if opened == "opened a", do: [raw(1)], else: []
    [org, project, "_git", name] = String.split(repository, "/") |> Enum.drop(1)

    # Somebody else's is open there too.
    hubot = raw(2, %{"createdBy" => %{"uniqueName" => "hubot", "displayName" => "hubot"}})
    web = "https://dev.azure.com/#{org}/#{project}/_git/#{name}"

    context
    |> az_project("https://#{repository}", [
      %{
        "cmd" => "az",
        "args" => ["account show"],
        "exit" => 1,
        "stderr" => "ERROR: Please run 'az login' to setup account.\n"
      },
      %{
        "cmd" => "az",
        "args" => ["repos pr list", "--status active"],
        "stdout" => own ++ [hubot]
      },
      %{"cmd" => "az", "args" => ["--creator me"], "stdout" => own}
    ])
    |> Map.put(:az_web, web)
  end

  step "the user's own pull request is under Authored", context do
    assert context |> entries() |> Enum.map(& &1["number"]) |> Enum.sort() == [1, 2]

    context = listing(context, %{"involvement" => "authored"})
    assert {:ok, %{"viewers" => %{"dev.azure.com" => "monalisa"}}} = context.reply
    assert [%{"number" => 1, "author" => %{"login" => "monalisa"}}] = entries(context)
    context
  end

  # --- a name the remote spells in its own way -----------------------------------------

  step "the user lists pull requests for {string}", %{args: [_repository]} = context do
    listing(context)
  end

  step "the list does not say {string}", %{args: [text]} = context do
    refute inspect(context.reply) =~ text
    context
  end

  @doc """
  `az` for a project whose remote names an Azure DevOps repository: a listing of any
  other name fails as the host answered when it was asked for the name as written
  (`My%20Repo`), the name decoded lists one pull request.
  """
  def fake_listing(context, project, remote) do
    name = remote |> String.split("/") |> List.last() |> URI.decode()

    context
    |> World.fake_cli(["az"])
    |> World.cli_rules([
      %{"cmd" => "az", "args" => ["account show"], "stdout" => %{"name" => "monalisa"}},
      %{
        "cmd" => "az",
        "args" => ["repos pr list", "--repository=#{name} "],
        "stdout" => [raw(1)]
      },
      %{
        "cmd" => "az",
        "args" => ["repos pr list"],
        "exit" => 1,
        "stderr" => "ERROR: TF401019: The Git repository does not exist.\n"
      }
    ])
    |> Map.put(:az, %{id: project.id, root: project.root})
  end

  step "an Azure DevOps project contains both {string} and {string}",
       %{args: [with_git, without]} = context do
    az_project(context, "https://dev.azure.com/acme/shop/_git/#{with_git}", [
      %{"cmd" => "az", "args" => ["account show"], "stdout" => %{"name" => "monalisa"}},
      %{
        "cmd" => "az",
        "args" => ["repos pr list", "--repository=#{with_git} "],
        "stdout" => [raw(1)]
      },
      %{
        "cmd" => "az",
        "args" => ["repos pr list", "--repository=#{without} "],
        "stdout" => [raw(2)]
      }
    ])
  end

  step "only pull requests for {string} appear", %{args: [_repository]} = context do
    assert Enum.map(entries(context), & &1["number"]) == [1]
    context
  end

  # --- when a row closed ---------------------------------------------------------------

  step "a completed pull request on Azure DevOps that was closed on 5 July", context do
    az_project(context, @web, [
      %{
        "cmd" => "az",
        "args" => ["repos pr list"],
        "stdout" => [
          raw(1, %{
            "status" => "completed",
            "creationDate" => "2026-06-01T10:00:00Z",
            "closedDate" => "2026-07-05T12:00:00Z"
          })
        ]
      }
    ])
    |> Map.put(:az_state, "all")
  end

  step "the row is dated 5 July", context do
    assert [%{"updatedAt" => "2026-07-05T" <> _}] = entries(context)
    context
  end

  # --- a branch holding "#" ------------------------------------------------------------

  step "{string} has an open pull request", %{args: [branch]} = context do
    World.git!(context.cwd, ["checkout", "-q", "-b", branch])
    World.git!(context.cwd, ["update-ref", "refs/remotes/origin/#{branch}", "HEAD"])

    # The query holds the branch escaped: a raw "#" would cut it off.
    escaped = URI.encode(branch, &(URI.char_unreserved?(&1) or &1 in ~c"/!*'()"))

    pr = %{
      "pullRequestId" => 42,
      "title" => "Add the tax table",
      "sourceRefName" => "refs/heads/#{branch}",
      "targetRefName" => "refs/heads/main",
      "status" => "active",
      "isDraft" => false,
      "creationDate" => "2026-09-20T10:00:00Z",
      "repository" => %{
        "id" => "shop-guid",
        "name" => "shop",
        "webUrl" => "https://dev.azure.com/acme/acme/_git/shop",
        "project" => %{"id" => "project-guid", "name" => "acme"}
      }
    }

    context
    |> World.fake_cli(["gh", "glab", "az", "tea"])
    |> World.cli_rules([
      %{
        "cmd" => "az",
        "args" => ["repos pr list", "--source-branch #{escaped} "],
        "stdout" => [pr]
      }
    ])
    |> Map.put(:az_branch_pr, pr)
  end

  # The pull request the status found for the branch, in the project it was found for.
  step "reviewing it shows the whole of a changed file named {string}",
       %{args: [path]} = context do
    {title, _} = Enum.find(context.projects, fn {_, project} -> project.root == context.cwd end)

    review =
      PullRequestReviewAzure.review_file(
        context,
        title,
        context.az_branch_pr,
        path,
        "total\n",
        "total + tax\n"
      )

    patch = review.slices |> Enum.map_join(& &1["patch"])
    assert patch =~ "diff --git a/#{path} b/#{path}"
    assert patch =~ "-total\n"
    assert patch =~ "+total + tax\n"
    context
  end

  # --- the default branch --------------------------------------------------------------

  step "the primary remote of {string} is {string}", %{args: [title, remote]} = context do
    assert World.project(context, title).root == context.cwd
    World.git!(context.cwd, ["remote", "set-url", "origin", remote])
    World.git!(context.cwd, ["symbolic-ref", "--delete", "refs/remotes/origin/HEAD"])
    World.fake_cli(context, ["gh", "glab", "az", "tea"])
  end

  step "the repository's default branch on Azure DevOps is {string}",
       %{args: [branch]} = context do
    World.cli_rules(context, [
      %{
        "cmd" => "az",
        "args" => ["repos show", "--repository=shop"],
        "stdout" => %{"name" => "shop", "defaultBranch" => "refs/heads/#{branch}"}
      }
    ])
  end

  step "the default branch is {string}", %{args: [branch]} = context do
    assert {:ok, %{"defaultRefName" => ^branch}} = context.reply
    context
  end

  step "the Azure CLI is not asked for the default branch", context do
    assert World.cli_calls(context, "repos show") == []
    context
  end

  step "the default branch is found the way it is for a remote without a host", context do
    assert {:ok, %{"defaultRefName" => nil}} = context.reply
    context
  end

  # --- checking out a pull request by its branch ---------------------------------------

  @ssh "git@ssh.dev.azure.com:v3/acme/shop/shop"

  # Azure publishes no pull request ref, so the checkout's own remote holds the head on a
  # branch (or not) and `az repos pr show` says where the pull request comes from.
  defp azure_pull_request(context, extra, repository \\ "shop") do
    context = World.create_project(context, "azure-shop")
    root = World.project(context, "azure-shop").root
    World.github_remote(context, root, "acme/azure-shop")

    remotes = System.get_env("HAL_C2_FAKE_REMOTES")
    bare = Path.join(remotes, "v3/acme/shop/shop")
    World.git!(remotes, ["init", "-q", "--bare", "-b", "main", bare])
    World.git!(root, ["push", "-q", bare, "main"])
    World.git!(root, ["remote", "set-url", "origin", @ssh])

    web = "https://dev.azure.com/acme/shop/_git/#{repository}"

    pr =
      Map.merge(
        %{
          "pullRequestId" => 42,
          "title" => "Charge tax at checkout",
          "status" => "active",
          "sourceRefName" => "refs/heads/feature/azure-checkout",
          "targetRefName" => "refs/heads/main",
          "creationDate" => "2026-07-01T09:00:00Z",
          "repository" => %{
            "name" => repository,
            "webUrl" => web,
            "project" => %{"name" => "shop"}
          }
        },
        extra
      )

    context
    |> World.fake_cli(["az"])
    |> World.cli_rules([%{"cmd" => "az", "args" => ["repos pr show"], "stdout" => pr}])
    |> Map.put(:az_pr, %{root: root, bare: bare, branch: "feature/azure-checkout", pr: pr})
  end

  # The head of the pull request, pushed straight to the remote as its author did; `az`
  # then names it as the pull request's last source commit.
  defp push_branch(%{az_pr: az} = context) do
    World.git!(az.root, ~w(checkout -q -b pr-head-source))
    head = World.commit!(az.root, %{"tax.txt" => "tax\n"}, "Charge tax")
    World.git!(az.root, ["push", "-q", az.bare, "HEAD:refs/heads/#{az.branch}"])
    World.git!(az.root, ~w(checkout -q main))
    World.git!(az.root, ~w(branch -q -D pr-head-source))
    pr = Map.put(az.pr, "lastMergeSourceCommit", %{"commitId" => head})

    context
    |> World.cli_rules([%{"cmd" => "az", "args" => ["repos pr show"], "stdout" => pr}])
    |> Map.put(:az_head, head)
  end

  step "open Azure DevOps pull request 42 comes from the branch {string} of the checkout's own repository",
       %{args: ["feature/azure-checkout"]} = context do
    context |> azure_pull_request(%{}) |> push_branch()
  end

  step ~r/^Azure DevOps pull request 42 (?<origin>comes from a fork|belongs to another repository of the same organization)$/,
       %{args: [origin]} = context do
    case origin do
      "comes from a fork" ->
        azure_pull_request(context, %{
          "forkSource" => %{"name" => "refs/heads/feature/azure-checkout"}
        })

      _ ->
        azure_pull_request(context, %{}, "other")
    end
  end

  step "the checkout's remote has a branch of the same name", context do
    push_branch(context)
  end

  @doc "Prepares pull request 42 of the Azure DevOps checkout, as the dialog does."
  def start_thread(context, mode) do
    {reply, context} =
      World.call(context, "git.preparePullRequestThread", %{
        "cwd" => context.az_pr.root,
        "reference" => "42",
        "mode" => mode
      })

    context = Map.put(context, :reply, reply)

    # As the dialog does, the thread is made once the checkout is prepared.
    case reply do
      {:ok, prepared} ->
        context
        |> World.create_thread("PR 42", "azure-shop", %{
          "branch" => prepared["branch"],
          "worktreePath" => prepared["worktreePath"]
        })
        |> Map.put(:prepared, prepared)

      _refused ->
        context
    end
  end

  # The thread made for the prepared pull request works on `branch` in `path`.
  defp assert_thread(context, branch, path) do
    row = World.await_row(World.thread_id(context, "PR 42"), & &1)
    assert row["branch"] == branch
    assert row["worktreePath"] == path
  end

  step "the checkout already has {string} with a commit of its own",
       %{args: [branch]} = context do
    root = context.az_pr.root
    World.git!(root, ["checkout", "-q", "-b", branch, "main"])
    mine = World.commit!(root, %{"mine.txt" => "unpushed\n"}, "Local work")
    World.git!(root, ~w(checkout -q main))
    Map.put(context, :az_mine, mine)
  end

  step "the checkout is on {string} with that commit", %{args: [branch]} = context do
    root = context.az_pr.root
    assert %{"branch" => ^branch, "worktreePath" => nil} = context.prepared
    assert World.git!(root, ~w(branch --show-current)) == branch
    assert World.git!(root, ~w(rev-parse HEAD)) == context.az_mine
    assert_thread(context, branch, nil)
    context
  end

  step "the thread starts in the project's checkout on the pull request's head", context do
    root = context.az_pr.root
    branch = context.az_pr.branch

    assert %{"branch" => ^branch, "worktreePath" => nil, "isOnPullRequestHead" => true} =
             context.prepared

    assert World.git!(root, ~w(branch --show-current)) == branch
    assert World.git!(root, ~w(rev-parse HEAD)) == context.az_head
    assert_thread(context, branch, nil)
    context
  end

  step "{string} is fetched from the checkout's remote", %{args: [branch]} = context do
    assert {:ok, _} = context.reply
    az = context.az_pr
    assert World.git!(az.root, ["rev-parse", "refs/remotes/origin/#{branch}"]) == context.az_head
    context
  end

  step "the thread starts in a worktree on the pull request's head that follows {string}",
       %{args: [upstream]} = context do
    assert %{"worktreePath" => path, "branch" => branch} = context.prepared
    assert branch == context.az_pr.branch
    assert World.git!(path, ["rev-parse", "HEAD"]) == context.az_head
    assert World.git!(path, ~w(rev-parse --abbrev-ref @{upstream})) == upstream
    assert_thread(context, branch, path)
    context
  end

  step "that branch is not fetched in place of the pull request", context do
    assert {:error, _, _} = context.reply
    refute context[:threads]["PR 42"]
    az = context.az_pr

    assert World.git!(az.root, ["for-each-ref", "refs/remotes/origin/feature"]) == ""
    assert World.git!(az.root, ["for-each-ref", "refs/heads/feature"]) == ""
    context
  end
end
