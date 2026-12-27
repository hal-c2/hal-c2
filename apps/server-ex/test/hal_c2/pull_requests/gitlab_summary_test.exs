defmodule HalC2.PullRequests.GitLabSummaryTest do
  @moduledoc """
  What a watch of a GitLab merge request reads through `glab`: its state, branches and
  checks when GitLab answers, its head pipeline's jobs summed up as failing, pending or
  passing with the failed ones named; a refusal naming the merge request and what GitLab said
  for a 403 or a project the token cannot see; and a failed read for anything else, the
  sign-in (401) and a merge request missing from a project it can see included.
  `glab` is the fake CLI (`test/support/fake_gh.py`).
  """
  use ExUnit.Case, async: false

  alias HalC2.PullRequests.GitLab

  @moduletag :tmp_dir
  @fake Path.expand("../../support/fake_gh.py", __DIR__)
  @path "projects/acme%2Fapp/merge_requests/12"

  setup %{tmp_dir: dir} do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    File.ln_s!(@fake, Path.join(bin, "glab"))
    previous = Application.get_env(:hal_c2, :glab_command)
    env = for name <- ~w(FAKE_GH_RULES FAKE_GH_LOG), into: %{}, do: {name, System.get_env(name)}

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :glab_command, previous),
        else: Application.delete_env(:hal_c2, :glab_command)

      for {name, value} <- env,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    Application.put_env(:hal_c2, :glab_command, Path.join(bin, "glab"))
    System.put_env("FAKE_GH_RULES", Path.join(dir, "rules.json"))
    System.put_env("FAKE_GH_LOG", Path.join(dir, "calls.log"))
    %{project: %{host: "gitlab.com", repository: "acme/app", root: dir}}
  end

  defp glab(dir, rule, more \\ []) do
    File.write!(
      Path.join(dir, "rules.json"),
      JSON.encode!(more ++ [Map.merge(%{"cmd" => "glab", "args" => ["api", @path]}, rule)])
    )
  end

  defp glab_fails(dir, stderr), do: glab(dir, %{"stderr" => stderr <> "\n", "exit" => 1})

  test "an open merge request reads as its summary", %{tmp_dir: dir, project: project} do
    glab(dir, %{
      "stdout" => %{
        "iid" => 12,
        "title" => "Ship it",
        "web_url" => "https://gitlab.com/acme/app/-/merge_requests/12",
        "state" => "opened",
        "draft" => false,
        "source_branch" => "feature/12",
        "target_branch" => "main",
        "sha" => "abc123",
        "updated_at" => "2030-01-01T00:00:00Z",
        "detailed_merge_status" => "mergeable",
        "author" => %{"username" => "ann"},
        "head_pipeline" => nil
      }
    })

    assert %{
             "number" => 12,
             "title" => "Ship it",
             "state" => "open",
             "headBranch" => "feature/12",
             "baseBranch" => "main",
             "headSha" => "abc123",
             "mergeability" => "mergeable",
             "isDraft" => false,
             "checksState" => nil,
             "mergedAt" => nil
           } = GitLab.summary(project, 12)
  end

  # Upstream #30312: only `detailed_merge_status` says so; the head and its checks stay.
  test "a merge request GitLab wants rebased names the head that needs it",
       %{tmp_dir: dir, project: project} do
    mr = %{
      "iid" => 12,
      "title" => "Ship it",
      "web_url" => "https://gitlab.com/acme/app/-/merge_requests/12",
      "state" => "opened",
      "source_branch" => "feature/12",
      "target_branch" => "main",
      "sha" => "abc123",
      "head_pipeline" => nil
    }

    glab(dir, %{"stdout" => Map.put(mr, "detailed_merge_status", "need_rebase")})
    assert %{"needsRebase" => "abc123"} = GitLab.summary(project, 12)

    glab(dir, %{"stdout" => Map.put(mr, "detailed_merge_status", "mergeable")})
    refute Map.has_key?(GitLab.summary(project, 12), "needsRebase")
  end

  # Upstream #34638.
  test "a fingerprint is what one query says, or nothing when it is not whole",
       %{tmp_dir: dir, project: project} do
    answer = fn mr, more ->
      said = Map.merge(%{"data" => %{"project" => %{"mergeRequest" => mr}}}, more)
      rule = %{"cmd" => "glab", "args" => ["api graphql", "diffHeadSha"], "stdout" => said}
      glab(dir, %{}, [rule])
      GitLab.fingerprint(project, 12)
    end

    jobs = &%{"nodes" => [], "pageInfo" => %{"hasNextPage" => &1}}
    mr = %{"diffHeadSha" => "abc123", "headPipeline" => %{"jobs" => jobs.(false)}}

    assert answer.(mr, %{}) == mr
    assert answer.(%{mr | "headPipeline" => nil}, %{}) == %{mr | "headPipeline" => nil}
    assert answer.(%{mr | "headPipeline" => %{"jobs" => jobs.(true)}}, %{}) == nil
    assert answer.(mr, %{"errors" => [%{"message" => "no such field"}]}) == nil
    assert answer.(nil, %{}) == nil
  end

  # Merge request 12 at head "abc123" with a head pipeline whose jobs GitLab's GraphQL
  # answers with these statuses, each job named by its number.
  defp pipeline(dir, statuses) do
    jobs =
      for {status, i} <- Enum.with_index(statuses, 1) do
        %{
          "name" => "job #{i}",
          "status" => status,
          "allowFailure" => false,
          "retried" => false,
          "webPath" => "/acme/app/-/jobs/#{i}",
          "detailedStatus" => %{"label" => String.downcase(status)},
          "downstreamPipeline" => nil
        }
      end

    stages = %{
      "data" => %{
        "project" => %{
          "mergeRequest" => %{
            "headPipeline" => %{
              "sha" => "abc123",
              "path" => "/acme/app/-/pipelines/7",
              "stages" => %{
                "nodes" => [
                  %{
                    "name" => "test",
                    "status" => "running",
                    "detailedStatus" => %{"label" => "running", "detailsPath" => nil},
                    "jobs" => %{"nodes" => jobs, "pageInfo" => %{"hasNextPage" => false}}
                  }
                ],
                "pageInfo" => %{"hasNextPage" => false}
              }
            }
          }
        }
      }
    }

    glab(
      dir,
      %{
        "stdout" => %{
          "iid" => 12,
          "title" => "Ship it",
          "web_url" => "https://gitlab.com/acme/app/-/merge_requests/12",
          "state" => "opened",
          "source_branch" => "feature/12",
          "target_branch" => "main",
          "sha" => "abc123",
          "head_pipeline" => %{"id" => 7, "project_id" => 3, "status" => "running"}
        }
      },
      [%{"cmd" => "glab", "args" => ["api graphql", "headPipeline"], "stdout" => stages}]
    )
  end

  test "a head pipeline's jobs sum up as failing, pending or passing, the failed ones named",
       %{tmp_dir: dir, project: project} do
    pipeline(dir, ~w(SUCCESS FAILED RUNNING FAILED))
    summary = GitLab.summary(project, 12)
    assert summary["checksState"] == "failing"

    assert summary["failedChecks"] == [
             %{"name" => "test / job 2", "url" => "https://gitlab.com/acme/app/-/jobs/2"},
             %{"name" => "test / job 4", "url" => "https://gitlab.com/acme/app/-/jobs/4"}
           ]

    pipeline(dir, ~w(SUCCESS RUNNING))
    summary = GitLab.summary(project, 12)
    assert summary["checksState"] == "pending"
    refute Map.has_key?(summary, "failedChecks")

    pipeline(dir, ~w(SUCCESS SUCCESS))
    summary = GitLab.summary(project, 12)
    assert summary["checksState"] == "passing"
    refute Map.has_key?(summary, "failedChecks")
  end

  test "a 403, or a project GitLab does not show this account, is refused",
       %{tmp_dir: dir, project: project} do
    for said <- ["glab: 403 Forbidden (HTTP 403)", "glab: 404 Project Not Found (HTTP 404)"] do
      glab_fails(dir, said)
      assert {:error, {:forbidden, message}} = GitLab.summary(project, 12)
      assert message == "acme/app!12: #{said}"
    end
  end

  test "a merge request GitLab does not have, or the sign-in refused, is a failed read",
       %{tmp_dir: dir, project: project} do
    glab_fails(dir, "glab: 404 Not found (HTTP 404)")
    assert GitLab.summary(project, 12) == {:error, :not_found}

    glab_fails(dir, "glab: 401 Unauthorized (HTTP 401)")
    assert GitLab.summary(project, 12) == {:error, :unauthenticated}
  end
end
