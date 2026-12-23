defmodule HalC2.PullRequests.ForgejoConversationTest do
  @moduledoc """
  What the review page reads of a Forgejo or Gitea pull request, against a fake server
  signed in with fj's token: its conversation, its checks, and the reactions it gives.
  """

  use ExUnit.Case, async: false

  alias HalC2.PullRequests.Forgejo
  alias HalC2.Test.FakeHttp

  @moduletag :tmp_dir

  @repo "/api/v1/repos/acme/shop"
  @page "https://forgejo.test/acme/shop/pulls/7"

  setup %{tmp_dir: tmp} do
    keys = Path.join(tmp, "keys.json")
    fj = Path.join(tmp, "fj")
    File.write!(fj, "#!/bin/sh\nexit 0\n")
    File.chmod!(fj, 0o755)
    put_app_env(:fj_keys_paths, [keys])
    put_app_env(:fj_command, fj)
    {:ok, keys: keys}
  end

  defp put_app_env(key, value) do
    before = Application.fetch_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)

    on_exit(fn ->
      case before do
        {:ok, old} -> Application.put_env(:hal_c2, key, old)
        :error -> Application.delete_env(:hal_c2, key)
      end
    end)
  end

  # The context of pull request 7 on a server with these routes, and its request log.
  defp serve(keys, overrides) do
    routes =
      Map.merge(
        %{
          "/api/v1/user" => {200, user("octocat")},
          "#{@repo}/pulls/7" =>
            {200,
             %{
               "number" => 7,
               "state" => "open",
               "html_url" => @page,
               "created_at" => at(0),
               "user" => user("hubot"),
               "head" => %{"sha" => "abc123"}
             }},
          # As Go writes a list with nothing in it.
          "#{@repo}/pulls/7/reviews" => {200, nil},
          "#{@repo}/pulls/7/commits" => {200, nil},
          "#{@repo}/issues/7/comments" => {200, nil},
          "#{@repo}/issues/7/reactions" => {200, nil},
          "#{@repo}/commits/abc123/status" => {200, %{"statuses" => nil}}
        },
        overrides
      )

    {base, log} = FakeHttp.start(routes)
    host = String.replace_prefix(base, "http://", "")

    File.write!(
      keys,
      JSON.encode!(%{"hosts" => %{host => %{"type" => "Application", "token" => "t0ken"}}})
    )

    {%{cwd: nil, remote_url: base <> "/acme/shop.git", repository: "acme/shop", number: 7}, log}
  end

  defp user(login), do: %{"login" => login}

  defp at(minute),
    do: DateTime.to_iso8601(DateTime.add(~U[2030-01-01 10:00:00Z], minute, :minute))

  defp review(id, state, body, minute, extra \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "state" => state,
        "body" => body,
        "user" => user("mona"),
        "submitted_at" => at(minute),
        "comments_count" => 0,
        "html_url" => "#{@page}#issuecomment-#{id + 100}"
      },
      extra
    )
  end

  defp comment(id, body, minute, extra \\ %{}),
    do:
      Map.merge(
        %{"id" => id, "body" => body, "user" => user("mona"), "created_at" => at(minute)},
        extra
      )

  defp reactions(names),
    do: {200, for({name, login} <- names, do: %{"content" => name, "user" => user(login)})}

  test "a pull request with nothing said has an empty conversation", %{keys: keys} do
    {ctx, _} = serve(keys, %{})

    assert {:ok,
            %{
              "author" => %{"login" => "hubot"},
              "comments" => [],
              "commentCount" => 0,
              "commentsTruncated" => false,
              "reviewThreads" => [],
              "reactions" => [],
              "commits" => []
            }} = Forgejo.conversation(ctx)
  end

  test "comments, reviews and line comments are told oldest first, in GitHub's states",
       %{keys: keys} do
    reviews = [
      review(1, "APPROVED", "", 2),
      review(2, "REQUEST_CHANGES", "Not yet.", 4),
      review(3, "COMMENT", "", 5, %{"comments_count" => 2}),
      review(4, "APPROVED", "Was fine.", 7, %{"dismissed" => true}),
      # Asked for, or not yet submitted: neither has said anything.
      review(5, "REQUEST_REVIEW", "", 1),
      review(6, "PENDING", "draft", 1, %{"comments_count" => 1})
    ]

    lines = [
      comment(31, "New side.", 5, %{"path" => "a.ex", "position" => 3, "original_position" => 0}),
      comment(32, "Old side.", 6, %{
        "path" => "a.ex",
        "position" => 0,
        "original_position" => 9,
        "resolver" => user("hubot")
      })
    ]

    {ctx, log} =
      serve(keys, %{
        "#{@repo}/pulls/7/reviews" => {200, reviews},
        "#{@repo}/pulls/7/reviews/3/comments" => {200, lines},
        "#{@repo}/issues/7/comments" => {200, [comment(20, "Hello", 3)]},
        "#{@repo}/issues/comments/20/reactions" =>
          reactions([{"heart", "octocat"}, {"heart", "mona"}, {"unknown", "mona"}]),
        "#{@repo}/issues/comments/102/reactions" => {500, %{"message" => "no"}}
      })

    assert {:ok, activity} = Forgejo.conversation(ctx)

    assert [
             {"review:1", "review", "APPROVED"},
             {"20", "issue-comment", nil},
             {"review:2", "review", "CHANGES_REQUESTED"},
             {"31", "review-comment", nil},
             {"32", "review-comment", nil},
             {"review:4", "review", "DISMISSED"}
           ] = Enum.map(activity["comments"], &{&1["id"], &1["kind"], &1["reviewState"]})

    assert activity["commentCount"] == 6
    refute activity["commentsTruncated"]

    assert [
             %{"id" => "31", "side" => "right", "line" => 3, "isResolved" => false},
             %{"id" => "32", "side" => "left", "line" => 9, "isResolved" => true}
           ] = activity["reviewThreads"]

    by_id = Map.new(activity["comments"], &{&1["id"], &1["reactions"]})

    assert [
             %{
               "content" => "heart",
               "count" => 2,
               "actors" => ["mona"],
               "viewerHasReacted" => true
             }
           ] = by_id["20"]

    # Reactions that cannot be read leave the words standing.
    assert by_id["review:2"] == []

    # The draft's comments are not asked for.
    refute Enum.any?(FakeHttp.requests(log), &(&1["path"] =~ "/reviews/6/comments"))
  end

  # A review's line comments are all made the moment it is submitted.
  test "what was said in the same second keeps the host's order", %{keys: keys} do
    lines = for id <- [999, 1000], do: comment(id, "Line", 5, %{"path" => "a.ex"})

    {ctx, _} =
      serve(keys, %{
        "#{@repo}/pulls/7/reviews" =>
          {200, [review(3, "COMMENT", "", 5, %{"comments_count" => 2})]},
        "#{@repo}/pulls/7/reviews/3/comments" => {200, lines}
      })

    assert {:ok, %{"comments" => [%{"id" => "999"}, %{"id" => "1000"}]}} =
             Forgejo.conversation(ctx)
  end

  test "line comments that cannot be read are an error, not a shorter conversation",
       %{keys: keys} do
    {ctx, _} =
      serve(keys, %{
        "#{@repo}/pulls/7/reviews" =>
          {200, [review(3, "COMMENT", "", 5, %{"comments_count" => 1})]},
        "#{@repo}/pulls/7/reviews/3/comments" => {500, %{"message" => "no"}}
      })

    assert {:error, _} = Forgejo.conversation(ctx)
  end

  test "past five hundred entries no further line comments are read, and it says so",
       %{keys: keys} do
    lines =
      for i <- 1..600, do: comment(i, "Line", i, %{"path" => "a.ex", "position" => i})

    {ctx, log} =
      serve(keys, %{
        "#{@repo}/pulls/7/reviews" =>
          {200,
           [
             review(1000, "COMMENT", "", 1, %{"comments_count" => 600}),
             review(1001, "COMMENT", "", 700, %{"comments_count" => 4})
           ]},
        "#{@repo}/pulls/7/reviews/1000/comments" => {200, lines}
      })

    assert {:ok, activity} = Forgejo.conversation(ctx)
    assert length(activity["comments"]) == 500
    assert length(activity["reviewThreads"]) == 500
    assert activity["commentsTruncated"]
    assert activity["commentCount"] == 604
    refute Enum.any?(FakeHttp.requests(log), &(&1["path"] =~ "/reviews/1001/comments"))
  end

  test "commits given newest first are told oldest first", %{keys: keys} do
    commit = fn sha, parent ->
      %{
        "sha" => sha,
        "parents" => [%{"sha" => parent}],
        "commit" => %{"message" => "#{sha} title\n\nbody", "committer" => %{"date" => at(1)}},
        "author" => user("mona")
      }
    end

    {ctx, _} =
      serve(keys, %{
        "#{@repo}/pulls/7/commits" => {200, [commit.("c2", "c1"), commit.("c1", "c0")]}
      })

    assert {:ok,
            %{
              "commits" => [
                %{"oid" => "c1", "messageHeadline" => "c1 title"},
                %{"oid" => "c2", "authors" => [%{"login" => "mona"}]}
              ]
            }} = Forgejo.conversation(ctx)
  end

  # Gitea alone has `running`; a state neither names today has not passed either.
  test "each status is read as a check, and one not known as pending", %{keys: keys} do
    states = ~w(success skipped failure error warning pending running invented)
    statuses = for state <- states, do: %{"context" => state, "status" => state}

    {ctx, _} =
      serve(keys, %{"#{@repo}/commits/abc123/status" => {200, %{"statuses" => statuses}}})

    assert {:ok, %{"state" => "open", "checks" => checks}} = Forgejo.checks(ctx)

    assert Map.new(checks, &{&1["name"], &1["status"]}) == %{
             "success" => "success",
             "skipped" => "skipped",
             "failure" => "failure",
             "error" => "failure",
             "warning" => "neutral",
             "pending" => "pending",
             "running" => "pending",
             "invented" => "pending"
           }
  end

  test "a check opens on its server when given by path, and never a link that is no page",
       %{keys: keys} do
    links = %{
      "path" => "/acme/shop/actions/runs/12",
      "address" => "https://ci.test/1",
      "script" => "javascript:alert(1)",
      "file" => "file:///etc/passwd",
      "blank" => ""
    }

    statuses =
      for {name, link} <- links,
          do: %{"context" => name, "status" => "failure", "target_url" => link}

    {ctx, _} =
      serve(keys, %{"#{@repo}/commits/abc123/status" => {200, %{"statuses" => statuses}}})

    assert {:ok, %{"checks" => checks}} = Forgejo.checks(ctx)

    assert Map.new(checks, &{&1["name"], &1["url"]}) == %{
             "path" => "https://forgejo.test/acme/shop/actions/runs/12",
             "address" => "https://ci.test/1",
             "script" => nil,
             "file" => nil,
             "blank" => nil
           }
  end

  test "checks that cannot be read are an error, not none", %{keys: keys} do
    {ctx, _} = serve(keys, %{"#{@repo}/commits/abc123/status" => {500, %{"message" => "no"}}})
    assert {:error, _} = Forgejo.checks(ctx)
  end

  test "a reaction goes to the pull request, a comment or a review's comment, and comes back",
       %{keys: keys} do
    {ctx, log} =
      serve(keys, %{
        "#{@repo}/issues/7/reactions" => {201, %{}},
        "#{@repo}/issues/comments/20/reactions" => {204, nil},
        "#{@repo}/issues/comments/101/reactions" => {200, %{}},
        "#{@repo}/pulls/7/reviews/1" => {200, review(1, "APPROVED", "Yes", 1)}
      })

    assert :ok = Forgejo.react(ctx, nil, "rocket", true)
    assert :ok = Forgejo.react(ctx, "20", "thumbs-down", false)
    assert :ok = Forgejo.react(ctx, "review:1", "thumbs-up", true)

    assert [
             {"POST", "#{@repo}/issues/7/reactions", %{"content" => "rocket"}},
             {"DELETE", "#{@repo}/issues/comments/20/reactions", %{"content" => "-1"}},
             {"POST", "#{@repo}/issues/comments/101/reactions", %{"content" => "+1"}}
           ] ==
             for(
               %{"method" => method, "path" => path, "body" => body} <- FakeHttp.requests(log),
               method != "GET",
               do: {method, path, JSON.decode!(body)}
             )
  end

  test "a reaction to what is no comment here, or of no known kind, is refused unsent",
       %{keys: keys} do
    {ctx, log} =
      serve(keys, %{
        "#{@repo}/pulls/7/reviews/1" =>
          {200, review(1, "APPROVED", "", 1, %{"html_url" => @page})}
      })

    for {subject, content, detail} <- [
          {"review:1", "heart", "Forgejo did not return a comment ID for this review."},
          {"review:1/../2", "heart", "Invalid Forgejo review ID."},
          {"20/../../7", "heart", "Invalid Forgejo comment ID."},
          {"review:1\n", "heart", "Invalid Forgejo review ID."},
          {"20\n", "heart", "Invalid Forgejo comment ID."},
          {"20", "shrug", "Forgejo has no such reaction."}
        ] do
      assert {:error, {:failed, ^detail}} = Forgejo.react(ctx, subject, content, true)
    end

    refute Enum.any?(FakeHttp.requests(log), &(&1["method"] != "GET"))
  end
end
