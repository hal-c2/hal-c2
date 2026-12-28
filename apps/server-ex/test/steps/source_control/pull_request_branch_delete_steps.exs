defmodule HalC2.Steps.SourceControl.PullRequestBranchDelete do
  @moduledoc """
  Steps for deleting the branch a pull request came from, in
  `features/source-control/pull-request-actions.feature`. The hosts are fakes: GitHub no
  longer has the branch once it was asked to delete it, and GitLab
  (`HalC2.Test.FakeGitLab`) keeps what becomes of it.
  https://docs.github.com/en/graphql/reference/git
  https://docs.gitlab.com/api/branches/
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.{FakeGitLab, Mc}
  alias HalC2.Test.Mc.World

  @repository "acme/shop"
  @later String.duplicate("b", 40)

  # --- GitHub ----------------------------------------------------------------------------

  # Pull request `number`, merged, with GitHub `fields` over it, `into` being the number of
  # an open pull request into its branch.
  defp merged(context, number, fields \\ %{}, into \\ nil) do
    pull =
      Map.merge(
        %{
          "state" => "MERGED",
          "mergedAt" => "2026-09-20T00:00:00Z",
          "headRefName" => "feature/tax",
          "headRefOid" => Shared.pr_sha(),
          "isCrossRepository" => false,
          "headRef" => head(Shared.pr_sha()),
          "headRepository" => home(@repository, "WRITE")
        },
        fields
      )

    context = %{context | pr_number: number} |> Shared.reshape_pr(pull) |> answer_branch(pull)
    before = File.read!(context.cli.rules)

    # What GitHub answers once the branch is deleted.
    context |> Shared.reshape_pr(%{"headRef" => nil}) |> answer_branch(%{pull | "headRef" => nil})
    gone = Path.join(Mc.tmp_dir(context.mc, "github"), "gone.json")
    File.rename!(context.cli.rules, gone)
    File.write!(context.cli.rules, before)

    World.cli_rules(context, [
      %{
        "args" => ["api graphql"],
        "stdin" => ["updateRefs(input"],
        "run" => "cp #{sh(gone)} #{sh(context.cli.rules)}",
        "stdout" => %{"data" => %{"updateRefs" => %{"clientMutationId" => nil}}}
      },
      %{
        "args" => ["api graphql"],
        "stdin" => ["baseRefName: $branch"],
        "stdout" => %{
          "data" => %{
            "node" => %{
              "pullRequests" => %{"nodes" => if(into, do: [%{"number" => into}], else: [])}
            }
          }
        }
      }
    ])
  end

  defp head(oid),
    do: %{
      "id" => "REF_tax",
      "target" => %{"oid" => oid},
      "associatedPullRequests" => %{"nodes" => []}
    }

  defp home(repository, permission),
    do: %{
      "id" => "R_#{repository}",
      "nameWithOwner" => repository,
      "viewerPermission" => permission,
      "defaultBranchRef" => %{"name" => "main"}
    }

  defp answer_branch(context, pull) do
    World.cli_rules(context, %{
      "args" => ["api graphql"],
      "stdin" => ["associatedPullRequests("],
      "stdout" => %{
        "data" => %{"repository" => %{"viewerPermission" => "WRITE", "pullRequest" => pull}}
      }
    })
  end

  defp deletions(context) do
    for %{"stdin" => sent} <- World.cli_calls(context, "api graphql"),
        sent =~ "updateRefs(input" do
      JSON.decode!(sent)["variables"]
    end
  end

  defp delete(context) do
    input = context |> Shared.pr_ref() |> Map.put("action", "delete-branch")
    {reply, context} = World.call(context, "pullRequests.runAction", input)
    Map.put(context, :reply, reply)
  end

  defp offered?(context),
    do: "delete-branch" in Shared.pr_detail!(context)["viewerPermissions"]["actions"]

  step "pull request {int} on GitHub has merged from the branch {string} of {string}",
       %{args: [number, "feature/tax", @repository]} = context do
    merged(context, number)
  end

  step "the user chooses Delete branch from its menu", context do
    assert offered?(context)
    context
  end

  # What a client asks with is the detail's.
  step "the user is asked to confirm deleting {string} of {string}",
       %{args: [branch, repository]} = context do
    assert %{"headBranch" => ^branch, "headRepositoryNameWithOwner" => ^repository} =
             Shared.pr_detail!(context)

    assert deletions(context) == []
    context
  end

  step "the user confirms", context do
    delete(context)
  end

  step "only the remote branch {string} is deleted", %{args: [branch]} = context do
    assert {:ok, _} = context.reply

    assert deletions(context) == [
             %{
               "repository" => "R_#{@repository}",
               "branch" => "refs/heads/" <> branch,
               "last" => Shared.pr_sha(),
               "none" => String.duplicate("0", 40)
             }
           ]

    context
  end

  step "Delete branch is no longer offered for pull request {int}", %{args: [number]} = context do
    assert context.pr_number == number
    refute offered?(context)
    context
  end

  step ~r/^pull request (?<number>\d+) on GitHub has merged and (?<situation>.+)$/,
       %{args: [number, situation]} = context do
    number = String.to_integer(number)

    {fields, into, why} =
      case situation do
        "its branch is the repository's default branch" ->
          {%{"headRefName" => "main"}, nil, ~s("main" is the default branch of acme/shop)}

        "its branch is the base of another pull request" ->
          {%{}, 43, "Pull request #43 merges into this branch"}

        "its branch has moved past the pull request's last commit" ->
          {%{"headRef" => head(@later)}, nil,
           ~s("feature/tax" has commits that came after pull request #42)}

        "the account may not write to the branch's repository" ->
          fork = %{
            "isCrossRepository" => true,
            "headRepository" => home("sam/shop", "READ")
          }

          {fork, nil, ~s(You need write access to sam/shop to delete "feature/tax")}
      end

    context
    |> merged(number, fields, into)
    |> Map.merge(%{why: why, deletions: &deletions/1})
  end

  # --- GitLab ----------------------------------------------------------------------------

  step ~r/^GitLab merge request (?<number>\d+) has merged from "(?<branch>[^"]+)" of (?:the fork )?"(?<project>[^"]+)"$/,
       %{args: [number, branch, project]} = context do
    context = World.create_project(context, @repository)
    root = World.project(context, @repository).root
    World.git!(root, ["remote", "add", "origin", "git@gitlab.com:#{@repository}.git"])

    Map.merge(context, %{
      pr_repository: @repository,
      pr_number: String.to_integer(number),
      branch: %{name: branch, in: project}
    })
  end

  # Signed in, so that what was read is kept.
  defp gitlab(context, branch) do
    branch = Map.merge(context.branch, branch)
    opts = [token: "a-token", mr: %{"state" => "merged"}, branch: branch]
    ExUnit.Callbacks.start_supervised!({FakeGitLab, opts})
    World.put_app_env(:glab_command, FakeGitLab.write_cli(Mc.tmp_dir(context.mc, "gitlab")))
    gone = Map.get(branch, :gone, false)
    Map.merge(context, %{gone: gone, deletions: fn _ -> FakeGitLab.state().writes end})
  end

  step "GitLab lets the user remove the source branch", context do
    context = gitlab(context, %{})
    assert offered?(context)
    context
  end

  step "GitLab does not let the user remove the source branch", context do
    gitlab(context, %{mine: false})
  end

  step "the branch was already removed", context do
    gitlab(context, %{gone: true})
  end

  step "the branch has moved past the merge request's last commit", context do
    context = gitlab(context, %{})
    FakeGitLab.push_branch()
    Map.put(context, :why, ~s("feature/tax" has commits that came after the merge request))
  end

  # --- either ----------------------------------------------------------------------------

  step "the user deletes its branch", context do
    delete(context)
  end

  step "the branch is deleted in {string}", %{args: [project]} = context do
    assert {:ok, _} = context.reply
    assert Shared.pr_detail!(context)["headRepositoryNameWithOwner"] == project
    id = FakeGitLab.project_id(project)
    assert %{branch: nil, writes: [{path, _}]} = FakeGitLab.state()
    assert path == "projects/#{id}/repository/branches/feature%2Ftax"
    refute offered?(context)
    context
  end

  # Nor deleted when asked for anyway.
  step "the branch is not offered to be deleted", context do
    refute offered?(context)
    assert {:error, _, %{"detail" => _}} = context.reply
    held = FakeGitLab.state()
    assert if(context.gone, do: held.writes == [], else: held.branch != nil)
    context
  end

  step "the branch is kept and the user is told why", context do
    assert {:error, _, %{"detail" => detail}} = context.reply
    assert detail =~ context.why
    assert detail =~ "so it was kept"
    assert context.deletions.(context) == []
    context
  end
end
