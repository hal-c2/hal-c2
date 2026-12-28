defmodule HalC2.Steps.SourceControl.GitLabForkMergeRequest do
  @moduledoc """
  Steps for "Creating a GitLab merge request from a fork targets the upstream project" in
  `features/source-control/pull-request-actions.feature`. `glab` is the fake CLI
  (`test/support/fake_gh.py`), answering as https://docs.gitlab.com/api/projects/ and
  https://docs.gitlab.com/api/merge_requests/ have it; the fork is a bare repository in
  the scenario's own folder.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.Mc.World

  @fork "sam/shop"
  @branch "feature/tax"

  # The checkout's only remote is the fork, so only GitLab knows the project it is a fork of.
  # A third fork has an open merge request from its own branch of the same name.
  step "a local branch pushes to a GitLab fork whose upstream repository is another GitLab project",
       context do
    context =
      context
      |> World.create_project(@fork)
      |> World.fake_cli(["glab"])
      |> Shared.answering_writer()
      |> World.cli_rules([
        rule(["--method POST", "projects/20/merge_requests"], mr(43, 20)),
        rule(["projects/10/merge_requests?state=opened&source_branch=feature%2Ftax"], [mr(41, 30)]),
        rule(["projects/sam%2Fshop"], %{
          "id" => 20,
          "path_with_namespace" => @fork,
          "mr_default_target_self" => false,
          "forked_from_project" => %{"id" => 10, "path_with_namespace" => "acme/shop"}
        })
      ])

    root = World.project(context, @fork).root
    bare = Path.join(System.fetch_env!("HAL_C2_FAKE_REMOTES"), "#{@fork}.git")
    World.git!(root, ["init", "-q", "--bare", "-b", "main", bare])
    World.git!(root, ["remote", "add", "origin", "git@gitlab.com:#{@fork}.git"])
    World.git!(root, ~w(push -q -u origin main))
    World.git!(root, ["checkout", "-q", "-b", @branch])
    World.commit!(root, %{"tax.txt" => "10%\n"}, "Charge tax")
    Map.put(context, :cwd, root)
  end

  step "the user creates a merge request from that fork branch", context do
    {events, context} = World.git_action(context, context.cwd, "create_pr")
    Map.put(context, :created, List.last(events))
  end

  step "the MC creates the merge request in the fork project targeting the resolved upstream project",
       context do
    assert %{"kind" => "action_finished", "result" => result} = context.created

    assert %{
             "status" => "created",
             "number" => 43,
             "url" => "https://gitlab.com/acme/shop/-/merge_requests/43",
             "baseBranch" => "main",
             "headBranch" => @branch
           } = result["pr"]

    assert [call] = World.cli_calls(context, "--method POST")
    assert "projects/20/merge_requests" in call["args"]

    assert %{
             "source_branch" => @branch,
             "target_branch" => "main",
             "target_project_id" => 10,
             "title" => title,
             "description" => _
           } = JSON.decode!(call["stdin"])

    assert title == result["pr"]["title"]
    context
  end

  defp rule(args, answer), do: %{"cmd" => "glab", "args" => args, "stdout" => answer}

  # Merge request `number` of acme/shop (project 10), from the project `source`.
  defp mr(number, source) do
    %{
      "iid" => number,
      "web_url" => "https://gitlab.com/acme/shop/-/merge_requests/#{number}",
      "state" => "opened",
      "title" => "Charge tax",
      "source_branch" => @branch,
      "target_branch" => "main",
      "source_project_id" => source,
      "target_project_id" => 10
    }
  end
end
