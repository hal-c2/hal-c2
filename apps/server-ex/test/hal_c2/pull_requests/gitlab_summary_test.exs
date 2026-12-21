defmodule HalC2.PullRequests.GitLabSummaryTest do
  @moduledoc """
  What a watch of a GitLab merge request reads through `glab`: its state, branches and
  checks when GitLab answers; a refusal naming the merge request and what GitLab said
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

  defp glab(dir, rule) do
    File.write!(
      Path.join(dir, "rules.json"),
      JSON.encode!([Map.merge(%{"cmd" => "glab", "args" => ["api", @path]}, rule)])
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
