defmodule HalC2.Steps.SourceControl.PullRequestReviewBitbucket do
  @moduledoc """
  Bitbucket steps of `features/source-control/pull-request-review.feature`: whether a pull
  request can be merged, its builds, votes and replies, reading it while its host limits
  requests, and the marks this environment keeps for it. The
  Bitbucket is `HalC2.Test.FakeBitbucketPull`, whose log says what it was asked.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.PullRequests.Bitbucket
  alias HalC2.SourceControl.HostGate
  alias HalC2.Steps.SourceControl.{PullRequestActionsHosts, Shared}
  alias HalC2.Test.{FakeBitbucketPull, FakeHttp, Mc}
  alias HalC2.Test.Mc.World

  # --- what Bitbucket says of a pull request ------------------------------------------------

  step ~r/^a Bitbucket pull request whose conflicts list has (?<paths>no conflicting paths|a conflicting path)$/,
       %{args: [paths]} = context do
    conflicts = if paths == "a conflicting path", do: [%{"path" => "src/cart.ts"}], else: []

    PullRequestActionsHosts.bitbucket(context, %{}, %{
      (FakeBitbucketPull.pull() <> "/conflicts") => {200, %{"values" => conflicts}}
    })
  end

  step "a commit of a Bitbucket pull request has a build in the state {string}",
       %{args: [state]} = context do
    build = %{"key" => "unit", "name" => "Unit tests", "state" => state}

    PullRequestActionsHosts.bitbucket(context, %{}, %{
      (FakeBitbucketPull.pull() <> "/statuses") => {200, %{"values" => [build]}}
    })
  end

  step ~r/^that build is reported as (?<result>success|failure|cancelled|pending|neutral)$/,
       %{args: [result]} = context do
    assert [%{"name" => "Unit tests", "status" => ^result}] = context.checks
    context
  end

  # Whoever is asked to review is a participant too, without a vote.
  step "on a Bitbucket pull request {string} approved and {string} was only added as a reviewer",
       %{args: [approver, asked]} = context do
    person = &%{"nickname" => &1, "display_name" => &1, "uuid" => "{#{&1}}"}

    PullRequestActionsHosts.bitbucket(context, %{
      "reviewers" => [person.(approver), person.(asked)],
      "participants" => [
        %{
          "user" => person.(approver),
          "role" => "REVIEWER",
          "approved" => true,
          "state" => "approved",
          "participated_on" => "2030-01-02T11:00:00+00:00"
        },
        %{
          "user" => person.(asked),
          "role" => "REVIEWER",
          "approved" => false,
          "state" => nil,
          "participated_on" => nil
        }
      ]
    })
  end

  step "{string} appears with a review", %{args: [login]} = context do
    assert [%{"kind" => "review", "reviewState" => "approved"}] = said_by(context, login)
    context
  end

  step "{string} does not", %{args: [login]} = context do
    assert login in Enum.map(context.activity["reviewers"], & &1["login"])
    assert said_by(context, login) == []
    context
  end

  # --- replies -----------------------------------------------------------------------------

  @on_line %{"inline" => %{"path" => "src/cart.ts", "to" => 12}}

  # Newest first, so that the order of the thread is the MC's.
  step "a Bitbucket line comment, a reply to it, and a reply to that reply", context do
    conversation(context, [
      remark(3, "Then keep it.", reply_to(2)),
      remark(2, "It is the reduced one.", reply_to(1)),
      remark(1, "Why this rate?", @on_line)
    ])
  end

  step "the three comments form one thread, in order", context do
    assert [%{"comments" => comments}] = context.activity["reviewThreads"]

    assert Enum.map(comments, & &1["body"]) ==
             ["Why this rate?", "It is the reduced one.", "Then keep it."]

    context
  end

  step "the thread is placed on the line of the first comment", context do
    assert [%{"path" => "src/cart.ts", "line" => 12, "side" => "right"}] =
             context.activity["reviewThreads"]

    context
  end

  # Bitbucket keeps listing a deleted comment. Whatever it still says is not shown.
  step "a Bitbucket reply whose parent comment was deleted", context do
    conversation(context, [
      remark(1, "Why this rate?", Map.put(@on_line, "deleted", true)),
      remark(2, "I disagree.", reply_to(1)),
      remark(3, "Ship it.")
    ])
  end

  step "the reply is listed with the other comments", context do
    assert [
             %{"body" => "I disagree.", "kind" => "issue-comment"},
             %{"body" => "Ship it.", "kind" => "issue-comment"}
           ] = context.activity["comments"]

    context
  end

  step "no review thread is made of it", context do
    assert context.activity["reviewThreads"] == []
    context
  end

  defp conversation(context, remarks) do
    PullRequestActionsHosts.bitbucket(context, %{}, %{
      (FakeBitbucketPull.pull() <> "/comments") => FakeBitbucketPull.values([remarks])
    })
  end

  defp remark(id, body, fields \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "content" => %{"raw" => body},
        "user" => %{"nickname" => "kim"},
        "created_on" => "2030-01-02T10:0#{id}:00+00:00"
      },
      fields
    )
  end

  defp reply_to(id), do: %{"parent" => %{"id" => id}}

  defp said_by(context, login),
    do: Enum.filter(context.activity["comments"], &(&1["author"]["login"] == login))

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
