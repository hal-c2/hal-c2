defmodule HalC2.PullRequests.AzureSummaryTest do
  @moduledoc """
  What a watch of an Azure DevOps pull request is told when `az` cannot read it: a
  repository or project Azure keeps from this account is a refusal that names Azure and
  what it said, and anything else, a missing pull request included, is a failed read.
  `az` is the fake CLI (`test/support/fake_gh.py`).
  """
  use ExUnit.Case, async: false

  alias HalC2.PullRequests.Azure

  @moduletag :tmp_dir
  @fake Path.expand("../../support/fake_gh.py", __DIR__)

  setup %{tmp_dir: dir} do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    File.ln_s!(@fake, Path.join(bin, "az"))
    previous = Application.get_env(:hal_c2, :az_command)
    env = for name <- ~w(FAKE_GH_RULES FAKE_GH_LOG), into: %{}, do: {name, System.get_env(name)}

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :az_command, previous),
        else: Application.delete_env(:hal_c2, :az_command)

      for {name, value} <- env,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    Application.put_env(:hal_c2, :az_command, Path.join(bin, "az"))
    System.put_env("FAKE_GH_RULES", Path.join(dir, "rules.json"))
    System.put_env("FAKE_GH_LOG", Path.join(dir, "calls.log"))
    %{project: %{host: "dev.azure.com", repository: "acme/shop/_git/web", root: dir}}
  end

  defp az_fails(dir, stderr) do
    File.write!(
      Path.join(dir, "rules.json"),
      JSON.encode!([
        %{"cmd" => "az", "args" => ["repos pr show", "--id 42"], "stderr" => stderr, "exit" => 1}
      ])
    )
  end

  test "a repository or project Azure keeps from this account is refused",
       %{tmp_dir: dir, project: project} do
    for said <- [
          "TF401019: The Git repository with name or identifier web does not exist or you do not have permissions for the operation you are attempting.",
          "VS800075: The project with id 'vstfs:///Classification/TeamProject/1' does not exist, or you do not have permission to access it.",
          "TF401027: You need the Git 'GenericRead' permission to perform this action."
        ] do
      az_fails(dir, "ERROR: " <> said)
      assert {:error, {:forbidden, message}} = Azure.summary(project, 42)
      assert message =~ "Azure DevOps refused access to pull request 42"
      assert message =~ said
    end
  end

  test "a pull request Azure does not have, or the sign-in refused, is a failed read",
       %{tmp_dir: dir, project: project} do
    az_fails(dir, "ERROR: TF401180: The requested pull request was not found.")
    assert {:error, reason} = Azure.summary(project, 42)
    refute reason == :forbidden

    az_fails(dir, "ERROR: Please run az login to setup account.")
    assert Azure.summary(project, 42) == {:error, :unauthenticated}
  end

  # hal-c2#3226: a merge Azure had recorded was a failed read while its policies were out.
  test "a finished pull request is read although its policies are not, an open one is not",
       %{tmp_dir: dir, project: project} do
    for {status, state} <- [{"completed", "merged"}, {"abandoned", "closed"}] do
      pull_request(dir, status, %{"stderr" => "ERROR: TF400898: outage", "exit" => 1})
      assert %{"state" => ^state, "checksState" => nil} = Azure.summary(project, 42)
      # What shows the checks says they could not be read.
      assert {:error, _} = Azure.checks(project, 42)
      assert {:error, _} = Azure.detail(project, 42)
    end

    pull_request(dir, "active", %{"stderr" => "ERROR: TF400898: outage", "exit" => 1})
    assert {:error, _} = Azure.summary(project, 42)
  end

  test "a caller that uses no checks does not read the policies",
       %{tmp_dir: dir, project: project} do
    pull_request(dir, "completed", %{"stdout" => []})
    assert %{"state" => "merged", "mergedAt" => at} = Azure.summary(project, 42, checks: false)
    assert at =~ "2026-12-01T10:00:00"
    refute File.read!(Path.join(dir, "calls.log")) =~ "policy"

    assert %{"state" => "merged"} = Azure.summary(project, 42)
    assert File.read!(Path.join(dir, "calls.log")) =~ "policy"
  end

  # https://learn.microsoft.com/en-us/rest/api/azure/devops/git/pull-requests/get-pull-request
  test "auto-complete is auto-merge, by the method its completion options name",
       %{tmp_dir: dir, project: project} do
    by = %{"autoCompleteSetBy" => %{"displayName" => "Monalisa"}}

    for {fields, said} <- [
          {Map.put(by, "completionOptions", %{"mergeStrategy" => "squash"}), {true, "squash"}},
          {Map.put(by, "completionOptions", %{"squashMerge" => true}), {true, "squash"}},
          {Map.put(by, "completionOptions", %{"mergeStrategy" => "noFastForward"}),
           {true, "merge"}},
          {by, {true, "merge"}},
          {%{"completionOptions" => %{"mergeStrategy" => "squash"}}, {false, nil}}
        ] do
      pull_request(dir, "active", %{"stdout" => []}, fields)
      assert {:ok, detail, _} = Azure.detail(project, 42)
      assert {detail["autoMergeEnabled"], detail["autoMergeMethod"]} == said
      assert is_map_key(detail, "autoMergeMethod") == detail["autoMergeEnabled"]
    end
  end

  defp pull_request(dir, status, policies, fields \\ %{}) do
    show = %{
      "pullRequestId" => 42,
      "title" => "Add tax",
      "status" => status,
      "sourceRefName" => "refs/heads/feat/tax",
      "targetRefName" => "refs/heads/main",
      "creationDate" => "2026-11-30T10:00:00Z",
      "closedDate" => if(status != "active", do: "2026-12-01T10:00:00Z"),
      "createdBy" => %{"displayName" => "Ada", "uniqueName" => "ada@example.com"},
      "repository" => %{
        "id" => "r1",
        "name" => "web",
        "webUrl" => "https://dev.azure.com/acme/shop/_git/web",
        "project" => %{"id" => "p1", "name" => "shop"}
      }
    }

    File.write!(
      Path.join(dir, "rules.json"),
      JSON.encode!([
        %{
          "cmd" => "az",
          "args" => ["repos pr show", "--id 42"],
          "stdout" => Map.merge(show, fields)
        },
        Map.merge(%{"cmd" => "az", "args" => ["repos pr policy list", "--id 42"]}, policies)
      ])
    )
  end
end
