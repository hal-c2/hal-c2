defmodule HalC2.PullRequests.GitLabActionsTest do
  @moduledoc """
  What is done to a GitLab merge request (`HalC2.PullRequests.GitLab.action/5`) and what
  its detail offers, against a GitLab that keeps what becomes of it
  (`HalC2.Test.FakeGitLab`).
  """
  use ExUnit.Case, async: false

  alias HalC2.PullRequests.GitLab
  alias HalC2.Test.{FakeGitLab, OlderClient}

  @moduletag :tmp_dir
  @head String.duplicate("a", 40)
  @options [:mr, :squash_option, :pipeline, :stated_head, :branch]

  setup %{tmp_dir: dir} = tags do
    start_supervised!({FakeGitLab, Map.to_list(Map.take(tags, @options))})
    previous = Application.fetch_env(:hal_c2, :glab_command)
    Application.put_env(:hal_c2, :glab_command, FakeGitLab.write_cli(dir))

    on_exit(fn ->
      case previous do
        {:ok, command} -> Application.put_env(:hal_c2, :glab_command, command)
        :error -> Application.delete_env(:hal_c2, :glab_command)
      end
    end)

    %{project: %{kind: "gitlab", host: "gitlab.test", repository: "acme/shop", root: dir}}
  end

  defp detail(project) do
    assert {:ok, detail, _mr} = GitLab.detail(project, 7)
    detail
  end

  test "a draft is one by its title", %{project: project} do
    assert :ok = GitLab.action(project, 7, "ready")
    assert FakeGitLab.state().writes == []

    assert :ok = GitLab.action(project, 7, "draft")
    assert %{mr: %{"title" => "Draft: Cart totals", "draft" => true}} = FakeGitLab.state()
    assert :ok = GitLab.action(project, 7, "draft")
    assert [_] = FakeGitLab.state().writes

    for title <- ["Draft: Cart totals", "[DRAFT] Cart totals", "(draft) draft: Cart totals"] do
      FakeGitLab.change(%{"title" => title, "draft" => true})
      assert :ok = GitLab.action(project, 7, "ready")
      assert %{mr: %{"title" => "Cart totals", "draft" => false}} = FakeGitLab.state()
    end
  end

  test "it is closed, reopened and rebased", %{project: project} do
    assert :ok = GitLab.action(project, 7, "close")
    assert detail(project)["state"] == "closed"
    assert :ok = GitLab.action(project, 7, "reopen")
    assert detail(project)["state"] == "open"
    assert :ok = GitLab.action(project, 7, "update-branch")
    assert %{rebased: 1} = FakeGitLab.state()
  end

  @tag pipeline: :running
  test "auto-merge waits for the pipeline until it is turned off", %{project: project} do
    assert %{"autoMergeEnabled" => false} = shown = detail(project)
    refute Map.has_key?(shown, "autoMergeMethod")

    assert :ok = GitLab.action(project, 7, "enable-auto-merge", "squash")
    assert %{"autoMergeEnabled" => true, "autoMergeMethod" => "squash"} = detail(project)

    assert :ok = GitLab.action(project, 7, "disable-auto-merge")
    assert detail(project)["autoMergeEnabled"] == false

    # GitLab says there was nothing to turn off with a 201.
    assert {:error, {:failed, "Can't cancel the automatic merge"}} =
             GitLab.action(project, 7, "disable-auto-merge")

    FakeGitLab.pass()
    assert %{merged: nil} = FakeGitLab.state()
  end

  @tag pipeline: :running
  test "an auto-merge whose answer was lost is one all the same", %{project: project} do
    FakeGitLab.change(%{"sha" => @head})
    FakeGitLab.fail([:unsent])

    assert {:error, _} = GitLab.action(project, 7, "enable-auto-merge", nil, @head)
    assert %{"autoMergeEnabled" => false} = detail(project)

    FakeGitLab.change(%{"merge_when_pipeline_succeeds" => true})
    FakeGitLab.fail([:unsent])
    assert :ok = GitLab.action(project, 7, "enable-auto-merge", nil, @head)
  end

  test "a head other than the one seen, or none, is not merged", %{project: project} do
    for action <- ["merge", "enable-auto-merge"] do
      FakeGitLab.change(%{"sha" => String.duplicate("b", 40)})
      assert {:error, _} = GitLab.action(project, 7, action, nil, @head)
      FakeGitLab.change(%{"sha" => nil})
      assert {:error, {:failed, said}} = GitLab.action(project, 7, action)
      assert said == "GitLab did not say which commit the merge request is at."
    end

    assert %{writes: [], merged: nil} = FakeGitLab.state()
  end

  for {option, merge, squash} <- [
        {"never", true, false},
        {"always", false, true},
        {"default_on", true, true},
        {"default_off", true, true},
        {nil, true, false}
      ] do
    @tag squash_option: option
    test "squash_option #{inspect(option)} offers what the project allows", %{project: project} do
      assert detail(project)["mergeCapabilities"] ==
               %{"merge" => unquote(merge), "squash" => unquote(squash), "rebase" => false}
    end
  end

  @tag squash_option: "never"
  test "a squash the project never allows is refused, not merged unsquashed", %{project: project} do
    assert {:error, {:failed, said}} = GitLab.action(project, 7, "merge", "squash")
    assert said == "This project does not allow merging with the squash method."
    assert %{writes: [], merged: nil} = FakeGitLab.state()

    assert :ok = GitLab.action(project, 7, "merge", "merge")
    assert %{merged: %{sha: "head-1", squash: false}} = FakeGitLab.state()
  end

  test "how far the target moved on is asked for the detail alone", %{project: project} do
    assert %{"baseComparison" => "up-to-date", "behindBy" => 0} = detail(project)
    FakeGitLab.change(%{"diverged_commits_count" => 3})
    assert %{"baseComparison" => "behind", "behindBy" => 3} = detail(project)
    FakeGitLab.change(%{"diverged_commits_count" => nil})
    assert %{"baseComparison" => "unknown"} = shown = detail(project)
    refute Map.has_key?(shown, "behindBy")
  end

  describe "deleting the source branch" do
    defp offered?(project),
      do: detail(project)["viewerPermissions"]["deleteBranch"] == true

    defp delete(project), do: GitLab.action(project, 7, "delete-branch")

    test "is offered once the merge request is done, while GitLab allows it", c do
      refute offered?(c.project)
      assert {:error, {:failed, said}} = delete(c.project)
      assert said =~ "still open"

      for state <- ["closed", "merged"] do
        FakeGitLab.change(%{"state" => state})
        assert offered?(c.project)
      end

      FakeGitLab.push_branch()
      refute offered?(c.project)
      assert FakeGitLab.state().writes == []
    end

    @tag mr: %{"state" => "merged"}
    test "is offered beside the actions an older client reads", c do
      assert OlderClient.unknown_actions(GitLab.capabilities()) == []
      assert OlderClient.unknown_actions(detail(c.project)["viewerPermissions"]) == []
      assert GitLab.capabilities()["deleteBranch"] and offered?(c.project)
    end

    @tag mr: %{"state" => "merged"}, branch: %{name: "feature/a tax", in: "sam/shop"}
    test "is of the branch in its own project, at the commit's own time", c do
      assert detail(c.project)["headRepositoryNameWithOwner"] == "sam/shop"
      assert :ok = delete(c.project)
      assert %{branch: nil, writes: [write]} = FakeGitLab.state()

      assert write ==
               {"projects/12/repository/branches/feature%2Fa%20tax",
                %{"If-Unmodified-Since" => "Wed, 02 Dec 2026 08:00:00 GMT"}}

      refute offered?(c.project)
    end

    @tag mr: %{"state" => "merged"}
    test "keeps a branch pushed to before the delete, or as it is asked for", c do
      FakeGitLab.fail([:pushed])

      for writes <- [1, 1] do
        assert {:error, {:failed, said}} = delete(c.project)
        assert said =~ ~s("feature/cart" has commits that came after)
        assert %{branch: %{at: "later"}, writes: made} = FakeGitLab.state()
        assert length(made) == writes
      end
    end

    @tag mr: %{"state" => "merged"}, branch: %{mine: false}
    test "is GitLab's to refuse", c do
      refute offered?(c.project)
      assert {:error, {:failed, "glab: 403" <> _}} = delete(c.project)
      assert FakeGitLab.state().branch
    end

    @tag mr: %{"state" => "merged"}, branch: %{gone: true}
    test "says so of a branch that is gone, with its project or without", c do
      for project <- [11, nil] do
        FakeGitLab.change(%{"source_project_id" => project})
        assert {:error, {:failed, said}} = delete(c.project)
        assert said =~ "was not found"
      end

      assert FakeGitLab.state().writes == []
    end
  end
end
