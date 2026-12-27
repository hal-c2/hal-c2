defmodule HalC2.PullRequests.ForgejoSummariesTest do
  @moduledoc """
  `HalC2.PullRequests.Forgejo.summaries/3` against a fake Forgejo server signed in
  with fj's token: the pull request, its reviews and their inline comments, its
  comments and its head's commit statuses make the summary a GitHub link's would.
  """

  use ExUnit.Case, async: false

  alias HalC2.PullRequests.Forgejo
  alias HalC2.Test.FakeHttp

  @moduletag :tmp_dir

  @t1 "2030-01-01T10:00:00+02:00"
  @t2 "2030-01-01T09:00:00Z"
  @t3 "2030-01-01T09:30:00Z"
  @t4 "2030-01-01T09:40:00Z"
  @t5 "2030-01-01T09:50:00Z"

  defp pull(extra \\ %{}) do
    Map.merge(
      %{
        "number" => 7,
        "title" => "Fix the cart",
        "html_url" => "https://forgejo.test/acme/shop/pulls/7",
        "state" => "open",
        "merged" => false,
        "draft" => false,
        "mergeable" => true,
        "head" => %{"ref" => "fix-cart", "sha" => "abc123"},
        "base" => %{"ref" => "main", "repo" => %{"owner" => %{"login" => "acme"}}},
        "updated_at" => @t5,
        "closed_at" => nil,
        "merged_at" => nil,
        "additions" => 3,
        "deletions" => 1,
        "changed_files" => 2,
        "user" => %{"login" => "agent", "full_name" => "Agent", "avatar_url" => "https://a/1"},
        "requested_reviewers" => [%{"login" => "rev"}]
      },
      extra
    )
  end

  defp review(id, login, state, at, extra \\ %{}),
    do:
      Map.merge(
        %{
          "id" => id,
          "user" => %{"login" => login},
          "state" => state,
          "submitted_at" => at,
          "comments_count" => 0,
          "official" => false
        },
        extra
      )

  defp serve(tmp, routes) do
    {base, log} = FakeHttp.start(routes)
    host = String.replace_prefix(base, "http://", "")
    keys = Path.join(tmp, "keys.json")

    File.write!(
      keys,
      JSON.encode!(%{"hosts" => %{host => %{"type" => "Application", "token" => "t"}}})
    )

    fj = Path.join(tmp, "fj")
    File.write!(fj, "#!/bin/sh\nexit 0\n")
    File.chmod!(fj, 0o755)
    put_app_env(:fj_keys_paths, [keys])
    put_app_env(:fj_command, fj)
    {base, log}
  end

  defp routes(overrides) do
    Map.merge(
      %{
        "/api/v1/user" => {200, %{"login" => "agent"}},
        "/api/v1/repos/acme/shop" => {200, %{"full_name" => "acme/shop"}},
        "/api/v1/repos/acme/shop/collaborators" => {200, [%{"login" => "maint"}]},
        "/api/v1/repos/acme/shop/pulls/7" => {200, pull()},
        "/api/v1/repos/acme/shop/pulls/7/reviews" =>
          {200,
           [
             review(1, "maint", "APPROVED", @t1),
             review(2, "rev", "REQUEST_CHANGES", @t2, %{"comments_count" => 2}),
             review(3, "drive-by", "COMMENT", @t5),
             review(4, "maint", "PENDING", @t5),
             review(5, "rev", "REQUEST_REVIEW", @t5)
           ]},
        "/api/v1/repos/acme/shop/pulls/7/reviews/2/comments" =>
          {200,
           [
             %{"user" => %{"login" => "rev"}, "created_at" => @t2, "body" => "here"},
             %{"user" => %{"login" => "rev"}, "created_at" => @t4, "body" => "and a reply"}
           ]},
        "/api/v1/repos/acme/shop/issues/7/comments" =>
          {200,
           [
             %{"user" => %{"login" => "agent"}, "created_at" => @t3, "body" => "fixed"},
             %{"user" => %{"login" => "stranger"}, "created_at" => @t5, "body" => "+1"}
           ]},
        "/api/v1/repos/acme/shop/commits/abc123/status" =>
          {200,
           %{
             "state" => "failure",
             "total_count" => 2,
             "statuses" => [
               %{"context" => "ci / build", "status" => "success"},
               %{"context" => "ci / test", "status" => "failure"}
             ]
           }}
      },
      overrides
    )
  end

  defp summarize(base),
    do: Forgejo.summaries(nil, base <> "/acme/shop.git", [{"acme/shop", 7}])[{"acme/shop", 7}]

  test "a pull request's summary carries its reviews, trusted activity and failing checks",
       %{tmp_dir: tmp} do
    {base, log} = serve(tmp, routes(%{}))

    assert %{
             "number" => 7,
             "title" => "Fix the cart",
             "url" => "https://forgejo.test/acme/shop/pulls/7",
             "state" => "open",
             "isDraft" => false,
             "headBranch" => "fix-cart",
             "baseBranch" => "main",
             "updatedAt" => @t5,
             "author" => %{"login" => "agent", "name" => "Agent"},
             "additions" => 3,
             "changedFiles" => 2,
             "mergeability" => "mergeable",
             # maint approved, rev (asked to review) wants changes: rev's verdict holds.
             "reviewDecision" => "changes-requested",
             "checksState" => "failing",
             # The reply on rev's review is newest among the trusted; the drive-by
             # review and the stranger's comment are not activity.
             "activity" => %{"at" => @t4, "author" => "rev", "kind" => "comment"},
             "ownActivity" => %{"at" => @t3, "author" => "agent", "kind" => "comment"}
           } = summarize(base)

    assert Enum.all?(FakeHttp.requests(log), &(&1["authorization"] == "token t"))
  end

  test "a review's verdict is its activity state, in the server's zone made UTC",
       %{tmp_dir: tmp} do
    {base, _log} =
      serve(
        tmp,
        routes(%{
          "/api/v1/repos/acme/shop/pulls/7/reviews" =>
            {200, [review(1, "maint", "APPROVED", "2030-01-02T10:00:00+02:00")]},
          "/api/v1/repos/acme/shop/issues/7/comments" => {200, []}
        })
      )

    assert %{
             "reviewDecision" => "approved",
             "activity" => %{
               "at" => "2030-01-02T08:00:00Z",
               "kind" => "review",
               "state" => "approved"
             },
             "ownActivity" => nil
           } = summarize(base)
  end

  test "an official reviewer is trusted although not a collaborator", %{tmp_dir: tmp} do
    {base, _log} =
      serve(
        tmp,
        routes(%{
          "/api/v1/repos/acme/shop/collaborators" => {403, %{"message" => "no"}},
          "/api/v1/repos/acme/shop/pulls/7" => {200, pull(%{"requested_reviewers" => []})},
          "/api/v1/repos/acme/shop/pulls/7/reviews" =>
            {200, [review(1, "bot", "COMMENT", @t2, %{"official" => true})]},
          "/api/v1/repos/acme/shop/issues/7/comments" => {200, []}
        })
      )

    assert %{
             "reviewDecision" => nil,
             "activity" => %{"author" => "bot", "kind" => "review", "state" => "commented"}
           } = summarize(base)
  end

  test "checks still running are pending; none at all say nothing", %{tmp_dir: tmp} do
    {base, _log} =
      serve(
        tmp,
        routes(%{
          "/api/v1/repos/acme/shop/commits/abc123/status" =>
            {200,
             %{
               "state" => "warning",
               "total_count" => 2,
               "statuses" => [%{"status" => "warning"}, %{"status" => "pending"}]
             }},
          "/api/v1/repos/acme/shop/commits/def456/status" =>
            {200, %{"state" => "", "total_count" => 0, "statuses" => []}}
        })
      )

    assert %{"checksState" => "pending"} = summarize(base)

    {base, _log} =
      serve(
        tmp,
        routes(%{
          "/api/v1/repos/acme/shop/pulls/7" =>
            {200, pull(%{"head" => %{"ref" => "fix-cart", "sha" => "def456"}})},
          "/api/v1/repos/acme/shop/commits/def456/status" =>
            {200, %{"state" => "", "total_count" => 0, "statuses" => []}}
        })
      )

    assert %{"checksState" => nil} = summarize(base)
  end

  # A snapshot's failed checks hold trimmed nonempty names (the contract's
  # `failedChecks`): a blank context fails the state but is not named, and a
  # blank link is no link.
  test "a failing status with a blank context fails the checks but is not named",
       %{tmp_dir: tmp} do
    statuses = fn rows ->
      %{
        "/api/v1/repos/acme/shop/commits/abc123/status" =>
          {200, %{"state" => "failure", "total_count" => length(rows), "statuses" => rows}}
      }
    end

    {base, _log} =
      serve(
        tmp,
        routes(
          statuses.([
            %{"context" => "", "status" => "failure"},
            %{"context" => "  ", "status" => "error"},
            %{
              "context" => " ci / test ",
              "status" => "failure",
              "target_url" => "https://forgejo.test/run/1"
            },
            %{"context" => "lint", "status" => "failure", "target_url" => " "}
          ])
        )
      )

    summary = summarize(base)
    assert summary["checksState"] == "failing"

    assert summary["failedChecks"] == [
             %{"name" => "ci / test", "url" => "https://forgejo.test/run/1"},
             %{"name" => "lint", "url" => nil}
           ]

    {base, _log} =
      serve(tmp, routes(statuses.([%{"context" => "", "status" => "failure"}])))

    summary = summarize(base)
    assert summary["checksState"] == "failing"
    refute Map.has_key?(summary, "failedChecks")
  end

  # With a branch protection that requires checks, only the statuses it names decide
  # `checksState`; without one every status counts (the first test above: one
  # failing status of two fails the checks).
  describe "required checks" do
    defp protected(tmp, required, statuses) do
      serve(
        tmp,
        routes(%{
          "/api/v1/repos/acme/shop/branch_protections" =>
            {200,
             [
               %{
                 "rule_name" => "main",
                 "enable_status_check" => true,
                 "status_check_contexts" => required
               }
             ]},
          "/api/v1/repos/acme/shop/commits/abc123/status" =>
            {200,
             %{
               "state" => "failure",
               "total_count" => length(statuses),
               "statuses" =>
                 for(
                   {context, status} <- statuses,
                   do: %{"context" => context, "status" => status}
                 )
             }}
        })
      )
    end

    test "an unrelated failing status does not fail a passing required one", %{tmp_dir: tmp} do
      {base, _log} =
        protected(tmp, ["ci / build"], [{"ci / build", "success"}, {"lint", "failure"}])

      summary = summarize(base)
      assert summary["checksState"] == "passing"
      assert summary["checksPassed"] == 1
      refute Map.has_key?(summary, "failedChecks")
    end

    test "a required failing status fails the checks, whatever the others say", %{tmp_dir: tmp} do
      {base, _log} =
        protected(tmp, ["ci / build"], [
          {"ci / build", "failure"},
          {"lint", "success"},
          {"deploy", "pending"}
        ])

      summary = summarize(base)
      assert summary["checksState"] == "failing"
      assert [%{"name" => "ci / build"}] = summary["failedChecks"]
    end

    test "a required pending status keeps the checks pending", %{tmp_dir: tmp} do
      {base, _log} =
        protected(tmp, ["ci / build"], [{"ci / build", "pending"}, {"lint", "success"}])

      assert %{"checksState" => "pending"} = summarize(base)
    end

    # Upstream #23904: the required checks passing says nothing of the others.
    test "the others are counted once they have all finished", %{tmp_dir: tmp} do
      all = fn lint, docs ->
        statuses = [{"ci / build", "success"}, {"lint", lint}, {"docs", docs}]
        {base, _log} = protected(tmp, ["ci / build"], statuses)

        assert %{"checksState" => "passing", "checksPassed" => 1} = summary = summarize(base)
        Map.fetch!(summary, "checksAllPassed")
      end

      assert all.("success", "pending") == nil
      assert all.("success", "failure") == nil
      assert all.("success", "success") == 3
    end

    test "a protection that requires no checks counts every status", %{tmp_dir: tmp} do
      {base, _log} = protected(tmp, [], [{"ci / build", "success"}, {"lint", "failure"}])
      assert %{"checksState" => "failing"} = failing = summarize(base)
      refute Map.has_key?(failing, "checksPassed")

      {base, _log} = protected(tmp, [], [{"ci / build", "success"}, {"lint", "success"}])
      assert %{"checksState" => "passing", "checksPassed" => 2} = passing = summarize(base)
      refute Map.has_key?(passing, "checksAllPassed")
    end
  end

  test "a merged pull request is merged; a conflicting one says so", %{tmp_dir: tmp} do
    {base, _log} =
      serve(
        tmp,
        routes(%{
          "/api/v1/repos/acme/shop/pulls/7" =>
            {200,
             pull(%{
               "state" => "closed",
               "merged" => true,
               "merged_at" => @t5,
               "closed_at" => @t5,
               "mergeable" => false
             })}
        })
      )

    assert %{
             "state" => "merged",
             "mergedAt" => @t5,
             "closedAt" => @t5,
             "mergeability" => "conflicting"
           } = summarize(base)
  end

  test "a pull request the server does not have is absent, read once", %{tmp_dir: tmp} do
    {base, log} = serve(tmp, routes(%{"/api/v1/repos/acme/shop/pulls/7" => {404, %{}}}))
    assert summarize(base) == nil

    # The batch's collaborators read already showed the repository, so the absent pull
    # request costs its own read and no second one of the repository, every sweep.
    paths = for request <- FakeHttp.requests(log), do: request["path"]
    assert Enum.count(paths, &(&1 == "/api/v1/repos/acme/shop/pulls/7")) == 1
    refute "/api/v1/repos/acme/shop" in paths
  end

  test "an absent pull request in a repository whose collaborators are not shown reads " <>
         "the repository",
       %{tmp_dir: tmp} do
    {base, log} =
      serve(
        tmp,
        routes(%{
          "/api/v1/repos/acme/shop/collaborators" => {404, %{}},
          "/api/v1/repos/acme/shop/pulls/7" => {404, %{}}
        })
      )

    assert summarize(base) == nil
    paths = for request <- FakeHttp.requests(log), do: request["path"]
    assert "/api/v1/repos/acme/shop" in paths
  end

  test "a pull request whose repository is hidden from this account is refused",
       %{tmp_dir: tmp} do
    {base, _log} =
      serve(
        tmp,
        routes(%{
          "/api/v1/repos/acme/shop" => {404, %{"message" => "The target couldn't be found."}},
          "/api/v1/repos/acme/shop/collaborators" => {404, %{}},
          "/api/v1/repos/acme/shop/pulls/7" => {404, %{}}
        })
      )

    assert {:error, {:forbidden, said}} = summarize(base)
    assert said =~ "acme/shop#7: this account cannot see its repository"
    assert said =~ "Forgejo repository or pull request was not found."
  end

  test "a pull request the server denies this account is refused", %{tmp_dir: tmp} do
    {base, _log} =
      serve(
        tmp,
        routes(%{"/api/v1/repos/acme/shop/pulls/7" => {403, %{"message" => "no access"}}})
      )

    assert {:error, {:forbidden, said}} = summarize(base)
    assert said =~ "acme/shop#7: Forgejo API request failed (HTTP 403)"
    assert said =~ "no access"
  end

  test "a failed read is an error, not an absent pull request", %{tmp_dir: tmp} do
    {base, _log} = serve(tmp, routes(%{"/api/v1/repos/acme/shop/pulls/7" => {500, %{}}}))
    assert {:error, _} = summarize(base)

    {base, _log} =
      serve(tmp, routes(%{"/api/v1/repos/acme/shop/pulls/7/reviews" => {500, %{}}}))

    assert {:error, _} = summarize(base)

    {base, _log} =
      serve(tmp, routes(%{"/api/v1/repos/acme/shop/collaborators" => {500, %{}}}))

    assert {:error, _} = summarize(base)
  end

  defp put_app_env(key, value) do
    previous = Application.get_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)
    on_exit(fn -> Application.put_env(:hal_c2, key, previous) end)
  end
end
