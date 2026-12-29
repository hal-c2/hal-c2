defmodule HalC2.PullRequests.BitbucketActionsTest do
  @moduledoc """
  A Bitbucket pull request's detail and what is done to it
  (`HalC2.PullRequests.Bitbucket`), against a Bitbucket that keeps what becomes of it
  (`HalC2.Test.FakeBitbucketPull`).
  """
  use ExUnit.Case, async: false

  alias HalC2.PullRequests.Bitbucket
  alias HalC2.SourceControl.HostGate
  alias HalC2.Test.{FakeBitbucketPull, FakeHttp}

  @project %{kind: "bitbucket", host: "bitbucket.org", repository: "acme/shop", root: "."}
  @env ~w(HAL_C2_BITBUCKET_API_BASE_URL HAL_C2_BITBUCKET_ACCESS_TOKEN)
  @head FakeBitbucketPull.head()
  @pull FakeBitbucketPull.pull()

  setup do
    saved = for name <- @env, do: {name, System.get_env(name)}

    on_exit(fn ->
      for {name, value} <- saved,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)
  end

  defp serve(pull \\ %{}, routes \\ %{}) do
    fake = FakeBitbucketPull.start(pull, routes)
    System.put_env("HAL_C2_BITBUCKET_API_BASE_URL", fake.base)
    System.put_env("HAL_C2_BITBUCKET_ACCESS_TOKEN", "token")
    fake
  end

  defp detail do
    assert {:ok, detail, _raw} = Bitbucket.detail(@project, 7)
    detail
  end

  defp allowing(strategies),
    do: %{"destination" => %{"branch" => %{"name" => "main", "merge_strategies" => strategies}}}

  describe "detail" do
    test "is the pull request with its size, builds and whole head commit" do
      serve()

      assert %{
               "number" => 7,
               "title" => "Cart totals",
               "body" => "Adds them up.",
               "state" => "open",
               "isDraft" => false,
               "mergeability" => "mergeable",
               "additions" => 7,
               "deletions" => 1,
               "changedFiles" => 2,
               "headBranch" => "cart",
               "baseBranch" => "main",
               "headSha" => @head,
               "author" => %{"login" => "ada"},
               "reviewers" => [%{"login" => "kim"}],
               "checks" => [%{"name" => "Build", "status" => "success"}],
               "createdAt" => "2030-01-01T10:00:00Z",
               "mergedAt" => nil,
               "closedAt" => nil
             } = detail()
    end

    test "offers the merge methods the target branch allows" do
      serve()

      assert detail()["mergeCapabilities"] ==
               %{"merge" => true, "squash" => true, "rebase" => false, "fast-forward" => false}

      serve(allowing(["rebase_merge", "squash_fast_forward", "fast_forward"]))

      assert detail()["mergeCapabilities"] ==
               %{"merge" => false, "squash" => true, "rebase" => true, "fast-forward" => true}
    end

    test "says which files conflict, and nothing where Bitbucket does not" do
      serve(%{}, %{(@pull <> "/conflicts") => {200, %{"values" => [%{"path" => "a"}]}}})
      assert detail()["mergeability"] == "conflicting"

      serve(%{}, %{(@pull <> "/conflicts") => {404, %{}}, (@pull <> "/diffstat") => {500, %{}}})
      assert %{"mergeability" => "unknown", "additions" => 0, "changedFiles" => 0} = detail()
    end

    test "counts the files of every page, from the API it asked alone" do
      page = fn conn ->
        if conn.query_string =~ "page=2",
          do: {200, %{"values" => [%{"lines_added" => 5, "lines_removed" => 2}]}},
          else:
            {200,
             %{
               "values" => [%{"lines_added" => 1, "lines_removed" => 1}],
               "next" =>
                 "https://elsewhere.test/2.0/repositories/acme/shop/pullrequests/7/diffstat?page=2"
             }}
      end

      serve(%{}, %{(@pull <> "/diffstat") => page})
      assert %{"additions" => 6, "deletions" => 3, "changedFiles" => 2} = detail()
    end

    test "leaves out a head commit it only knows by its first digits" do
      serve(%{}, %{
        ("/2.0/repositories/acme/shop/commit/" <> String.slice(@head, 0, 12)) => {404, %{}}
      })

      refute Map.has_key?(detail(), "headSha")
    end

    test "a merged or declined one is over, at the time Bitbucket recorded" do
      closed = %{"closed_on" => "2030-01-03T10:00:00+00:00"}

      serve(Map.put(closed, "state", "MERGED"))
      assert %{"state" => "merged", "mergedAt" => "2030-01-03T10:00:00Z"} = over = detail()
      assert over["mergeability"] == "unknown"
      refute Enum.any?(Map.values(over["mergeCapabilities"]))

      serve(Map.put(closed, "state", "SUPERSEDED"))
      assert %{"state" => "closed", "closedAt" => "2030-01-03T10:00:00Z"} = detail()
    end

    test "a rate limit on any part of it is a rate limit" do
      serve(%{}, %{(@pull <> "/conflicts") => {429, %{}}})
      assert {:error, {:rate_limited, _}} = Bitbucket.detail(@project, 7)
    end
  end

  test "an account that may only read is not offered a merge" do
    fake =
      serve(%{}, %{
        FakeBitbucketPull.permission() => {200, %{"values" => [%{"permission" => "read"}]}}
      })

    assert %{"viewerPermissions" => may, "mergeCapabilities" => methods} = detail()
    assert may["actions"] == ["close"]
    assert may["comment"]
    refute Enum.any?(Map.values(methods))

    assert [%{"query" => query}] =
             Enum.filter(
               FakeHttp.requests(fake.log),
               &(&1["path"] == FakeBitbucketPull.permission())
             )

    assert URI.decode_query(query) == %{"q" => ~s(repository.full_name="acme/shop")}
  end

  test "an account given nothing on the repository by name may merge, for all this knows" do
    serve(%{}, %{FakeBitbucketPull.permission() => {200, %{"values" => []}}})
    assert "merge" in detail()["viewerPermissions"]["actions"]
  end

  describe "merge" do
    test "sends the strategy the target branch has for the method" do
      for {method, allowed, sent} <- [
            {"squash", ["squash", "squash_fast_forward"], "squash"},
            {"squash", ["squash_fast_forward"], "squash_fast_forward"},
            {"rebase", ["rebase_merge"], "rebase_merge"},
            {"fast-forward", ["fast_forward"], "fast_forward"}
          ] do
        fake = serve(allowing(allowed))
        assert :ok = Bitbucket.action(@project, 7, "merge", method, @head)
        assert FakeBitbucketPull.posts(fake) == [{"/merge", %{"merge_strategy" => sent}}]
      end
    end

    test "without a method is the target branch's default" do
      fake = serve()
      assert :ok = Bitbucket.action(@project, 7, "merge")
      assert FakeBitbucketPull.posts(fake) == [{"/merge", %{}}]
    end

    test "with a method the target branch does not allow is refused before it is asked" do
      fake = serve()
      assert {:error, {:failed, said}} = Bitbucket.action(@project, 7, "merge", "rebase")
      assert said =~ "does not allow merging with the rebase method"
      assert FakeBitbucketPull.posts(fake) == []
    end

    test "of another commit than the one seen is refused" do
      fake = serve()
      seen = String.duplicate("b", 40)
      assert {:error, {:changed, _}} = Bitbucket.action(@project, 7, "merge", nil, seen)
      assert FakeBitbucketPull.posts(fake) == []
    end

    test "whose answer was lost is a merge" do
      {:ok, fake} = Agent.start_link(fn -> nil end)

      lost = fn _conn ->
        FakeBitbucketPull.change(Agent.get(fake, & &1), %{"state" => "MERGED"})
        {502, %{}}
      end

      started = serve(%{}, %{(@pull <> "/merge") => lost})
      Agent.update(fake, fn _ -> started end)
      assert :ok = Bitbucket.action(@project, 7, "merge", nil, @head)
    end

    test "that Bitbucket carries out later is no failure" do
      serve(%{}, %{(@pull <> "/merge") => {202, %{}}})
      assert :ok = Bitbucket.action(@project, 7, "merge")
    end

    test "that Bitbucket refuses fails with its reason" do
      refused = %{"error" => %{"message" => "Two approvals are required."}}

      for status <- [400, 403, 409] do
        serve(%{}, %{(@pull <> "/merge") => {status, refused}})
        assert {:error, {_reason, said}} = Bitbucket.action(@project, 7, "merge")
        assert said =~ "Two approvals are required."
      end
    end
  end

  describe "a review" do
    test "is a comment and then the verdict" do
      for {verdict, path} <- [
            {"approve", "/approve"},
            {"request-changes", "/request-changes"}
          ] do
        fake = serve()
        input = %{"verdict" => verdict, "body" => " Looks right. "}
        assert :ok = Bitbucket.review(@project, 7, input, @head)

        assert FakeBitbucketPull.posts(fake) == [
                 {"/comments", %{"content" => %{"raw" => "Looks right."}}},
                 {path, %{}}
               ]
      end
    end

    test "without a body is the verdict alone" do
      fake = serve()
      assert :ok = Bitbucket.review(@project, 7, %{"verdict" => "approve"})
      assert FakeBitbucketPull.posts(fake) == [{"/approve", %{}}]
    end

    test "does not approve another commit than the one seen" do
      fake = serve()
      input = %{"verdict" => "approve", "body" => "Fine"}
      seen = String.duplicate("b", 40)
      assert {:error, {:changed, said}} = Bitbucket.review(@project, 7, input, seen)
      assert said =~ "not approved"
      assert FakeBitbucketPull.posts(fake) == []
    end

    test "whose comment fails gives no verdict" do
      fake = serve(%{}, %{(@pull <> "/comments") => {500, %{}}})
      input = %{"verdict" => "approve", "body" => "Fine"}
      assert {:error, _} = Bitbucket.review(@project, 7, input)
      assert [{"/comments", _}] = FakeBitbucketPull.posts(fake)
    end

    test "whose verdict fails says the comment is there" do
      serve(%{}, %{
        (@pull <> "/approve") => {400, %{"error" => %{"message" => "It is your own."}}}
      })

      input = %{"verdict" => "approve", "body" => "Fine"}
      assert {:error, {:failed, said}} = Bitbucket.review(@project, 7, input)
      assert said =~ "Your comment was posted, but not your verdict."
      assert said =~ "It is your own."
    end
  end

  test "checks are its builds" do
    states = ~w(SUCCESSFUL FAILED STOPPED INPROGRESS OTHER)
    builds = for state <- states, do: %{"key" => state, "state" => state, "url" => "https://ci"}
    serve(%{}, %{(@pull <> "/statuses") => {200, %{"values" => builds}}})

    assert {:ok, %{"state" => "open", "checks" => checks}} = Bitbucket.checks(@project, 7)
    assert Enum.map(checks, & &1["status"]) == ~w(success failure cancelled pending neutral)
  end

  test "one opened while a rate limit pauses the background reads is read, and they stay paused" do
    HalC2.Test.Mc.ensure(HostGate)
    limited = fn -> {{:limited, 60_000}, :limited} end
    now = fn -> System.monotonic_time(:millisecond) end
    assert :limited = HostGate.run("bitbucket.org", :background, limited, now)
    %{until: until} = HostGate.state("bitbucket.org")

    fake = serve()
    assert %{"title" => "Cart totals", "headSha" => @head, "additions" => 7} = detail()
    assert {:ok, %{"checks" => [%{"name" => "Build"}]}} = Bitbucket.checks(@project, 7)

    asked = FakeHttp.requests(fake.log)
    assert %{{"acme/shop", 7} => {:error, :unreadable}} = Bitbucket.summaries([{"acme/shop", 7}])
    assert FakeHttp.requests(fake.log) == asked
    assert %{until: ^until} = HostGate.state("bitbucket.org")
  end

  test "a Bitbucket Server is not asked" do
    fake = serve()
    server = %{@project | host: "bitbucket.acme.test", repository: "projects/acme/shop"}
    assert {:error, {_reason, _}} = Bitbucket.detail(server, 7)
    assert FakeHttp.requests(fake.log) == []
  end
end
