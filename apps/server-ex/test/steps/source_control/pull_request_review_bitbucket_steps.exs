defmodule HalC2.Steps.SourceControl.PullRequestReviewBitbucket do
  @moduledoc """
  Bitbucket steps of `features/source-control/pull-request-review.feature`: reading a pull
  request while its host limits requests, and the marks this environment keeps for it. The
  Bitbucket is `HalC2.Test.FakeBitbucketPull`, whose log says what it was asked.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.PullRequests.Bitbucket
  alias HalC2.SourceControl.HostGate
  alias HalC2.Steps.SourceControl.{PullRequestActionsHosts, Shared}
  alias HalC2.Test.{FakeBitbucketPull, FakeHttp, Mc}
  alias HalC2.Test.Mc.World

  # --- a host that limits requests ---------------------------------------------------------

  @limited "/2.0/repositories/acme/shop/pullrequests/9"
  @paused_ms 600_000

  step "the MC paused its reads of Bitbucket after a rate limit", context do
    Mc.ensure(HostGate)
    clock = ExUnit.Callbacks.start_supervised!({Agent, fn -> 1_000_000 end}, id: :bitbucket_clock)
    World.put_app_env(:bitbucket_clock, fn -> Agent.get(clock, & &1) end)

    remark = %{
      "id" => 1,
      "content" => %{"raw" => "Why this rate?"},
      "user" => %{"nickname" => "kim"},
      "created_on" => "2030-01-02T10:00:00+00:00",
      "inline" => %{"path" => "src/cart.ts", "to" => 12}
    }

    commit = %{
      "hash" => FakeBitbucketPull.head(),
      "date" => "2030-01-01T10:00:00+00:00",
      "message" => "Add the totals"
    }

    context =
      PullRequestActionsHosts.bitbucket(context, %{}, %{
        @limited => fn conn ->
          conn
          |> Plug.Conn.put_resp_header("retry-after", "600")
          |> Plug.Conn.send_resp(429, "{}")
        end,
        (FakeBitbucketPull.pull() <> "/comments") => FakeBitbucketPull.values([[remark]]),
        (FakeBitbucketPull.pull() <> "/commits") => FakeBitbucketPull.values([[commit]])
      })

    assert %{{"acme/shop", 9} => {:error, :unreadable}} = Bitbucket.summaries([{"acme/shop", 9}])
    assert %{until: until} = HostGate.state("bitbucket.org")
    assert until == 1_000_000 + @paused_ms
    Map.put(context, :bitbucket_clock, clock)
  end

  step "the user opens a pull request on Bitbucket", context do
    for {method, name} <- [{"detail", :opened}, {"activity", :conversation}], reduce: context do
      context ->
        {reply, context} = World.call(context, "pullRequests.#{method}", Shared.pr_ref(context))
        Map.put(context, name, reply)
    end
  end

  step "the pull request and its activity are read and shown", context do
    assert {:ok, %{"title" => "Cart totals", "checks" => [%{"name" => "Build"}]}} = context.opened

    assert {:ok,
            %{
              "comments" => [%{"body" => "Why this rate?", "author" => %{"login" => "kim"}}],
              "reviewThreads" => [%{"path" => "src/cart.ts", "line" => 12}],
              "commits" => [%{"messageHeadline" => "Add the totals"}],
              "commentsTruncated" => false
            }} = context.conversation

    context
  end

  step "the MC's background reads of Bitbucket stay paused until the limit resets", context do
    background = fn at ->
      Agent.update(context.bitbucket_clock, fn _ -> at end)
      before = requests(context)
      summary = Bitbucket.summaries([{"acme/shop", 7}])[{"acme/shop", 7}]
      {summary, requests(context) - before}
    end

    assert background.(1_000_000 + @paused_ms - 1) == {{:error, :unreadable}, 0}
    assert {%{"title" => "Cart totals"}, 1} = background.(1_000_000 + @paused_ms)
    context
  end

  # --- marks kept in the environment -------------------------------------------------------

  step "a Bitbucket pull request that changes {int} files", %{args: [count]} = context do
    Mc.ensure(HalC2.PullRequests.Reads)

    patch =
      for n <- 1..count, into: "" do
        """
        diff --git a/src/#{n}.ts b/src/#{n}.ts
        index 1111111..#{String.pad_leading("#{n}", 7, "a")} 100644
        --- a/src/#{n}.ts
        +++ b/src/#{n}.ts
        @@ -1 +1 @@
        -a
        +b
        """
      end

    PullRequestActionsHosts.bitbucket(context, %{}, %{
      FakeBitbucketPull.patch() => FakeBitbucketPull.text(patch)
    })
  end

  # As a client does, naming the commit it shows.
  step "the user marks {int} files viewed one after another", %{args: [count]} = context do
    {{:ok, %{"headSha" => head}}, context} =
      World.call(context, "pullRequests.detail", Shared.pr_ref(context))

    paths = for n <- 1..count, do: "src/#{n}.ts"

    for path <- paths, reduce: Map.put(context, :marked, paths) do
      context ->
        input =
          Map.merge(Shared.pr_ref(context), %{
            "files" => [%{"path" => path, "viewed" => true}],
            "expectedHeadSha" => head
          })

        {{:ok, _}, context} = World.call(context, "pullRequests.setFilesViewed", input)
        context
    end
  end

  step "the host is asked for the pull request's patch once for the whole run", context do
    {{:ok, %{"files" => files}}, context} =
      World.call(context, "pullRequests.filesViewed", Shared.pr_ref(context))

    assert Enum.sort(files) ==
             Enum.sort(for path <- context.marked, do: %{"path" => path, "state" => "viewed"})

    patches =
      Enum.filter(
        FakeHttp.requests(context.bitbucket.log),
        &(&1["path"] == FakeBitbucketPull.patch())
      )

    assert [_] = patches
    context
  end

  defp requests(context), do: length(FakeHttp.requests(context.bitbucket.log))
end
