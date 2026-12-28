defmodule HalC2.PullRequests.GitHubActTest do
  @moduledoc """
  `HalC2.PullRequests.GitHub.act/6` against the fake `gh`: which actions GitHub is asked
  for a reply to, which are left to `gh pr`, and what a reply is worth. The mutations and
  their fields are those of https://docs.github.com/en/graphql/reference/mutations.
  """
  use ExUnit.Case, async: false

  alias HalC2.PullRequests.GitHub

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
end
