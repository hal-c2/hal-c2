defmodule HalC2.PullRequests.GitHubActTest do
  @moduledoc """
  `HalC2.PullRequests.GitHub.act/6` against the fake `gh`: which actions GitHub is asked
  for a reply to, which are left to `gh pr`, and what a reply is worth. The mutations and
  their fields are those of https://docs.github.com/en/graphql/reference/mutations.
  """
  use ExUnit.Case, async: false

  alias HalC2.PullRequests.GitHub
  alias HalC2.Test.OlderClient

  @moduletag :tmp_dir
  @fake_gh Path.expand("../../support/fake_gh.py", __DIR__)
  @seen String.duplicate("a", 40)
  @pull %{
    "id" => "PR_42",
    "state" => "OPEN",
    "isDraft" => false,
    "isMergeQueueEnabled" => false,
    "mergeStateStatus" => "CLEAN"
  }

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :gh_command)
    Application.put_env(:hal_c2, :gh_command, @fake_gh)
    System.put_env("FAKE_GH_RULES", Path.join(dir, "rules.json"))
    System.put_env("FAKE_GH_LOG", Path.join(dir, "gh.log"))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :gh_command, previous),
        else: Application.delete_env(:hal_c2, :gh_command)

      System.delete_env("FAKE_GH_RULES")
      System.delete_env("FAKE_GH_LOG")
    end)

    host = "ghes-act-#{System.unique_integer([:positive])}.test"
    %{ctx: %{cwd: dir, host: host, repository: "acme/shop", number: 42}, dir: dir}
  end

  defp serve(dir, rules) do
    File.write!(Path.join(dir, "gh.log"), "")
    File.write!(Path.join(dir, "rules.json"), JSON.encode!(rules))
  end

  defp calls(dir) do
    for line <- File.stream!(Path.join(dir, "gh.log")), do: JSON.decode!(line)
  end

  defp replies(mutation, fields) do
    pull =
      Map.merge(
        %{
          "state" => "OPEN",
          "isDraft" => false,
          "updatedAt" => "2026-01-01T10:05:00Z",
          "mergedAt" => nil,
          "closedAt" => nil,
          "headRefOid" => @seen,
          "autoMergeRequest" => nil
        },
        fields
      )

    %{
      "args" => ["api graphql"],
      "stdin" => [mutation],
      "stdout" => %{"data" => %{mutation => %{"pullRequest" => pull}}}
    }
  end

  defp act(ctx, action, pull), do: GitHub.act(ctx, action, "squash", nil, @seen, pull)

  test "a merge names its method and the commit seen, and replies with what it made", c do
    merged = %{"state" => "MERGED", "mergedAt" => "2026-01-01T10:05:00Z"}
    serve(c.dir, [replies("mergePullRequest", merged)])

    assert {:replied, %{"state" => "merged", "updatedAt" => "2026-01-01T10:05:00Z"} = reply} =
             act(c.ctx, "merge", @pull)

    assert %{"mergedAt" => "2026-01-01T10:05:00Z", "autoMergeEnabled" => false} = reply
    assert [%{"stdin" => sent}] = calls(c.dir)

    assert %{"pullRequestId" => "PR_42", "method" => "SQUASH", "head" => @seen} =
             JSON.decode!(sent)["variables"]
  end

  test "auto-merge replies with the method it waits to merge by", c do
    armed = %{"autoMergeRequest" => %{"mergeMethod" => "SQUASH"}}
    serve(c.dir, [replies("enablePullRequestAutoMerge", armed)])

    assert {:replied, %{"autoMergeEnabled" => true, "autoMergeMethod" => "squash"}} =
             act(c.ctx, "enable-auto-merge", %{@pull | "mergeStateStatus" => "BLOCKED"})
  end

  test "a reply that does not show what was done says nothing", c do
    serve(c.dir, [replies("closePullRequest", %{}), replies("mergePullRequest", %{})])
    assert :ok = act(c.ctx, "close", @pull)
    assert :ok = act(c.ctx, "merge", @pull)
  end

  # What `gh pr merge` does that the mutation would not: a queue, a draft's own message,
  # an administrator's say, and a merge at once of what waits for nothing.
  for {what, action, change} <- [
        {"a merge into a queue", "merge", %{"isMergeQueueEnabled" => true}},
        {"a merge of a draft", "merge", %{"isDraft" => true}},
        {"a merge that is blocked", "merge", %{"mergeStateStatus" => "BLOCKED"}},
        {"a merge without the pull request's id", "merge", %{"id" => nil}},
        {"auto-merge into a queue", "enable-auto-merge",
         %{"isMergeQueueEnabled" => true, "mergeStateStatus" => "BLOCKED"}},
        {"auto-merge of what waits for nothing", "enable-auto-merge", %{}}
      ] do
    test "#{what} is left to gh", c do
      serve(c.dir, [%{"args" => ["pr merge 42"], "stdout" => ""}])
      pull = Map.merge(@pull, unquote(Macro.escape(change)))
      assert :ok = act(c.ctx, unquote(action), pull)
      assert [%{"args" => ["pr", "merge", "42" | flags]}] = calls(c.dir)
      assert "--match-head-commit=#{@seen}" in flags
      assert "--auto" in flags == (unquote(action) == "enable-auto-merge")
    end
  end

  test "a host whose schema has no merge queue is asked again without it, once", c do
    pull = %{@pull | "id" => "PR_7"} |> Map.delete("isMergeQueueEnabled")
    repository = %{"viewerPermission" => "WRITE", "pullRequest" => pull}
    unknown = "Field 'isMergeQueueEnabled' doesn't exist on type 'PullRequest'"

    serve(c.dir, [
      %{
        "args" => ["api graphql"],
        "stdin" => ["isMergeQueueEnabled"],
        "stderr" => unknown,
        "exit" => 1
      },
      %{
        "args" => ["api graphql"],
        "stdin" => ["mergeStateStatus"],
        "stdout" => %{"data" => %{"repository" => repository}}
      }
    ])

    for asked <- [2, 3] do
      assert {:ok, %{pull: %{"id" => "PR_7"}}} = GitHub.viewer_permissions(c.ctx)
      assert length(calls(c.dir)) == asked
    end
  end

  describe "delete_branch/1" do
    # https://docs.github.com/en/graphql/reference/git
    @done %{
      "state" => "MERGED",
      "headRefName" => "feature/tax",
      "headRefOid" => @seen,
      "isCrossRepository" => false,
      "headRef" => %{
        "id" => "REF_1",
        "target" => %{"oid" => @seen},
        "associatedPullRequests" => %{"nodes" => []}
      },
      "headRepository" => %{
        "id" => "R_home",
        "nameWithOwner" => "acme/shop",
        "viewerPermission" => "WRITE",
        "defaultBranchRef" => %{"name" => "main"}
      }
    }

    @none %{"pullRequests" => %{"nodes" => []}}

    defp github(dir, pull, permission, into \\ @none) do
      repository = %{"viewerPermission" => permission, "pullRequest" => pull}
      read = %{"data" => %{"repository" => repository}}

      serve(dir, [
        %{
          "args" => ["api graphql"],
          "stdin" => ["updateRefs(input"],
          "stdout" => %{"data" => %{"updateRefs" => %{}}}
        },
        %{
          "args" => ["api graphql"],
          "stdin" => ["baseRefName: $branch"],
          "stdout" => %{"data" => %{"node" => into}}
        },
        %{"args" => ["api graphql"], "stdout" => read}
      ])
    end

    defp deletions(dir) do
      for %{"stdin" => sent} <- calls(dir), sent =~ "updateRefs(input" do
        JSON.decode!(sent)["variables"]
      end
    end

    defp fork(permission),
      do:
        Map.merge(@done, %{
          "isCrossRepository" => true,
          "headRepository" =>
            Map.merge(@done["headRepository"], %{
              "id" => "R_fork",
              "nameWithOwner" => "sam/shop",
              "viewerPermission" => permission
            })
        })

    defp offered?(c) do
      assert {:ok, viewer} = GitHub.viewer_permissions(c.ctx)
      viewer["deleteBranch"] == true
    end

    test "is offered beside the actions an older client reads", c do
      github(c.dir, @done, "WRITE")
      assert {:ok, viewer} = GitHub.viewer_permissions(c.ctx)
      assert OlderClient.unknown_actions(GitHub.capabilities()) == []
      assert OlderClient.unknown_actions(viewer) == []
      assert GitHub.capabilities()["deleteBranch"] and offered?(c)
    end

    test "deletes the branch where it is, at the pull request's last commit", c do
      for {pull, permission, home} <- [
            {@done, "WRITE", "R_home"},
            {%{@done | "state" => "CLOSED"}, "WRITE", "R_home"},
            {fork("ADMIN"), "READ", "R_fork"}
          ] do
        github(c.dir, pull, permission)
        assert offered?(c)
        assert :ok = GitHub.delete_branch(c.ctx)

        assert deletions(c.dir) == [
                 %{
                   "repository" => home,
                   "branch" => "refs/heads/feature/tax",
                   "last" => @seen,
                   "none" => String.duplicate("0", 40)
                 }
               ]
      end
    end

    test "keeps any other branch, and does not offer what it knows to keep", c do
      moved = put_in(@done["headRef"]["target"]["oid"], String.duplicate("b", 40))
      again = put_in(@done["headRef"]["associatedPullRequests"]["nodes"], [%{"number" => 43}])

      for {pull, permission, offered?, why} <- [
            {%{@done | "state" => "OPEN"}, "WRITE", false, "still open"},
            {%{@done | "headRef" => nil}, "WRITE", false, "was not found"},
            {%{@done | "headRepository" => nil}, "WRITE", false, "was not found"},
            {%{@done | "headRefName" => "main"}, "WRITE", false,
             "the default branch of acme/shop"},
            {@done, "READ", false, "write access to acme/shop"},
            {fork("READ"), "ADMIN", false, "write access to sam/shop"},
            {moved, "WRITE", true, "came after pull request #42"},
            {again, "WRITE", true, "#43 is open from"}
          ] do
        github(c.dir, pull, permission)
        assert offered?(c) == offered?
        assert {:error, {:failed, said}} = GitHub.delete_branch(c.ctx)
        assert said =~ why
        assert deletions(c.dir) == []
      end
    end

    test "keeps a branch another pull request merges into, or may", c do
      github(c.dir, @done, "WRITE", %{"pullRequests" => %{"nodes" => [%{"number" => 44}]}})
      assert {:error, {:failed, "Pull request #44 merges" <> _}} = GitHub.delete_branch(c.ctx)

      github(c.dir, @done, "WRITE", nil)
      assert {:error, {:failed, _}} = GitHub.delete_branch(c.ctx)
      assert deletions(c.dir) == []
    end
  end
end
