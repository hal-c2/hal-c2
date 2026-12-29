defmodule HalC2.PullRequests.BitbucketReviewTest do
  @moduledoc """
  A Bitbucket pull request's conversation, patch and viewed marks
  (`HalC2.PullRequests.Bitbucket`, `HalC2.PullRequests.ViewedMarks`), against a Bitbucket on
  loopback (`HalC2.Test.FakeBitbucketPull`).
  """
  use ExUnit.Case, async: false

  alias HalC2.PullRequests.{Bitbucket, Identities, Reads, ViewedMarks}
  alias HalC2.Test.{Env, FakeBitbucketPull, FakeHttp}

  @project %{kind: "bitbucket", host: "bitbucket.org", repository: "acme/shop", root: "."}
  @pull FakeBitbucketPull.pull()
  @patch FakeBitbucketPull.patch()
  @head FakeBitbucketPull.head()
  @at "2030-01-02T10:00:00+00:00"

  defp serve(routes, pull \\ %{}) do
    fake = FakeBitbucketPull.start(pull, routes)
    Env.put_system("HAL_C2_BITBUCKET_API_BASE_URL", fake.base)
    Env.put_system("HAL_C2_BITBUCKET_ACCESS_TOKEN", "token")
    fake
  end

  defp asked(fake, path),
    do: Enum.count(FakeHttp.requests(fake.log), &(&1["path"] == path))

  defp comment(id, body, fields \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "content" => %{"raw" => body},
        "user" => %{"nickname" => "ada", "display_name" => "Ada"},
        "created_on" => "2030-01-02T10:00:#{String.pad_leading("#{rem(id, 60)}", 2, "0")}+00:00",
        "links" => %{"html" => %{"href" => "https://bitbucket.org/c/#{id}"}}
      },
      fields
    )
  end

  defp on(path, place), do: %{"inline" => Map.put(place, "path", path)}
  defp reply(to), do: %{"parent" => %{"id" => to}}

  defp activity(pages, routes \\ %{}, pull \\ %{}) do
    serve(Map.put(routes, @pull <> "/comments", FakeBitbucketPull.values(pages)), pull)
    assert {:ok, activity} = Bitbucket.activity(@project, 7)
    activity
  end

  describe "the conversation" do
    test "is what was said, in order, without what nobody wrote or published" do
      read =
        activity([
          [
            comment(3, "    indented = code"),
            comment(1, "First"),
            comment(4, "Gone", %{"deleted" => true}),
            comment(5, "Not yet", %{"pending" => true}),
            comment(6, " "),
            comment(2, "On a line", on("src/cart.ts", %{"to" => 12}))
          ]
        ])

      assert [
               %{
                 "id" => "1",
                 "kind" => "issue-comment",
                 "author" => %{"login" => "ada"},
                 "createdAt" => "2030-01-02T10:00:01Z",
                 "url" => "https://bitbucket.org/c/1",
                 "path" => nil
               },
               %{"id" => "2", "kind" => "review-comment", "path" => "src/cart.ts"},
               %{"id" => "3", "body" => "    indented = code"}
             ] = read["comments"]

      assert %{"commentCount" => 3, "commentsTruncated" => false, "commits" => []} = read
      assert %{"author" => %{"login" => "ada"}, "reviewers" => [%{"login" => "kim"}]} = read
    end

    test "makes one thread of a comment on a file and all below it" do
      read =
        activity([
          [
            comment(1, "Why?", on("a.ts", %{"to" => 12, "from" => 9})),
            comment(2, "Because", reply(1)),
            comment(3, "Taken back", Map.merge(reply(2), %{"deleted" => true})),
            comment(4, "I see", reply(3)),
            comment(5, "Old", on("b.ts", %{"from" => 3, "to" => nil, "outdated" => true})),
            comment(6, "All of it", Map.put(on("c.ts", %{}), "resolution", %{"type" => "x"})),
            comment(7, "A reply to one that is gone", reply(99)),
            comment(8, "General")
          ]
        ])

      assert [
               %{
                 "id" => "1",
                 "path" => "a.ts",
                 "line" => 12,
                 "side" => "right",
                 "isResolved" => false,
                 "isOutdated" => false,
                 "comments" => [%{"id" => "1"}, %{"id" => "2"}, %{"id" => "4"}]
               },
               %{"path" => "b.ts", "line" => 3, "side" => "left", "isOutdated" => true},
               %{"path" => "c.ts", "line" => nil, "isResolved" => true}
             ] = read["reviewThreads"]

      paths = Map.new(read["comments"], &{&1["id"], &1["path"]})
      assert %{"4" => "a.ts", "7" => nil, "8" => nil} = paths
    end

    test "replies that name each other end" do
      read = activity([[comment(1, "a", reply(2)), comment(2, "b", reply(1))]])
      assert %{"commentCount" => 2, "reviewThreads" => []} = read
    end

    test "has a review for each vote" do
      people = [
        %{
          "user" => %{"nickname" => "alice", "uuid" => "{1}"},
          "state" => "approved",
          "participated_on" => @at
        },
        %{
          "user" => %{"nickname" => "carol"},
          "state" => "changes_requested",
          "participated_on" => @at
        },
        %{"user" => %{"nickname" => "bob"}, "state" => nil, "participated_on" => nil}
      ]

      assert [
               %{
                 "kind" => "review",
                 "reviewState" => "approved",
                 "author" => %{"login" => "alice"}
               },
               %{"reviewState" => "changes_requested", "author" => %{"login" => "carol"}}
             ] = activity([[]], %{}, %{"participants" => people})["comments"]
    end

    test "has the commits oldest first, by account or by the name on them" do
      commits = [
        %{
          "hash" => "b2",
          "date" => @at,
          "message" => "Second\n\nWhy.",
          "author" => %{"raw" => "Kim Lee <kim@acme.test>"}
        },
        %{
          "hash" => "a1",
          "date" => @at,
          "message" => "First",
          "author" => %{"raw" => "x", "user" => %{"nickname" => "ada"}}
        }
      ]

      routes = %{(@pull <> "/commits") => {200, %{"values" => commits}}}

      assert [
               %{
                 "oid" => "a1",
                 "messageHeadline" => "First",
                 "committedDate" => "2030-01-02T10:00:00Z",
                 "authors" => [%{"login" => "ada"}]
               },
               %{
                 "oid" => "b2",
                 "messageHeadline" => "Second",
                 "authors" => [%{"login" => "Kim Lee"}]
               }
             ] = activity([[]], routes)["commits"]
    end

    test "is read page by page, and says so when it was not read whole" do
      assert %{"commentCount" => 2, "commentsTruncated" => false} =
               activity([[comment(1, "a")], [comment(2, "b")]])

      endless = for n <- 1..11, do: [comment(n, "c")]
      assert %{"commentCount" => 10, "commentsTruncated" => true} = activity(endless)

      # A page that fails leaves those before it, and commits that fail the comments.
      pages = FakeBitbucketPull.values([[comment(1, "a")], []])

      failing = fn conn ->
        if conn.query_string =~ "page=2", do: {500, %{}}, else: pages.(conn)
      end

      serve(%{(@pull <> "/comments") => failing})

      assert {:ok, %{"commentCount" => 1, "commentsTruncated" => true}} =
               Bitbucket.activity(@project, 7)

      assert %{"commentCount" => 1, "commentsTruncated" => true} =
               activity([[comment(1, "a")]], %{(@pull <> "/commits") => {500, %{}}})
    end

    test "fails where the comments cannot be read at all" do
      serve(%{(@pull <> "/comments") => {401, %{}}})
      assert {:error, {:unauthenticated, _}} = Bitbucket.activity(@project, 7)
    end
  end

  defp section(path, blob, more \\ ""),
    do:
      "diff --git a/#{path} b/#{path}\nindex 1111111..#{blob} 100644\n--- a/#{path}\n+++ b/#{path}\n" <>
        "@@ -1 +1 @@\n-a\n+b#{more}\n"

  test "a client is told it can read the patch, and that the marks are kept here" do
    assert %{"diff" => true, "viewedFiles" => "environment"} = Bitbucket.capabilities()
    assert ViewedMarks.keeps?("bitbucket")
  end

  describe "the patch" do
    test "comes whole, from where Bitbucket serves it" do
      patch = section("a.ts", "2222222")
      fake = serve(%{@patch => FakeBitbucketPull.text(patch)})

      assert Bitbucket.diff(@project, 7, nil, nil) ==
               {:ok, %{"patch" => patch, "truncated" => false, "nextCursor" => nil}}

      assert [_, %{"path" => @patch, "authorization" => "Bearer token"}] =
               FakeHttp.requests(fake.log)

      assert {:error, {:failed, "The diff cursor was not one" <> _}} =
               Bitbucket.diff(@project, 7, "2", nil)
    end

    test "can be sent as JSON whatever a file is written in" do
      serve(%{@patch => FakeBitbucketPull.text("+caf" <> <<0xE9>> <> "\n")})
      assert {:ok, %{"patch" => patch}} = Bitbucket.diff(@project, 7, nil, nil)
      assert String.valid?(patch)
    end

    test "of a fork's commit is asked of the fork" do
      whole = String.duplicate("c", 40)
      path = "/2.0/repositories/kim/shop/diff/" <> whole
      link = %{"diff" => %{"href" => "https://api.bitbucket.org" <> path}}

      serve(%{
        (@pull <> "/commits") => {200, %{"values" => [%{"hash" => whole, "links" => link}]}},
        path => FakeBitbucketPull.text("theirs")
      })

      assert {:ok, %{"patch" => "theirs"}} = Bitbucket.diff(@project, 7, nil, whole)
    end

    test "of a commit is of one of the pull request's" do
      whole = String.duplicate("c", 40)

      fake =
        serve(%{
          (@pull <> "/commits") => {200, %{"values" => [%{"hash" => whole}]}},
          ("/2.0/repositories/acme/shop/diff/" <> whole) => FakeBitbucketPull.text("one")
        })

      assert {:ok, %{"patch" => "one"}} = Bitbucket.diff(@project, 7, nil, "CCCCCCCC")

      assert {:error, {:failed, "The named commit is not one" <> _}} =
               Bitbucket.diff(@project, 7, nil, "dddddddd")

      requests = length(FakeHttp.requests(fake.log))

      assert {:error, {:failed, "The named commit was not a commit sha."}} =
               Bitbucket.diff(@project, 7, nil, "../../../user")

      assert length(FakeHttp.requests(fake.log)) == requests
    end
  end

  describe "the versions of its files" do
    test "are the blobs its patch names" do
      patch =
        section("a.ts", "2222222222", "\n+diff --git a/no b/no") <>
          "diff --git a/gone.ts b/gone.ts\ndeleted file mode 100644\nindex 3333333..0000000\n" <>
          "--- a/gone.ts\n+++ /dev/null\n@@ -1 +0,0 @@\n-a\n" <>
          "diff --git a/old.ts b/new.ts\nsimilarity index 100%\nrename from old.ts\nrename to new.ts\n" <>
          "diff --git a/run.sh b/run.sh\nold mode 100644\nnew mode 100755\n" <>
          "diff --git a/my logo.png b/my logo.png\nindex 1111111..4444444 100644\n" <>
          "Binary files a/my logo.png and b/my logo.png differ\n" <>
          ~S(diff --git "a/caf\303\251.ts" "b/caf\303\251.ts") <>
          "\nindex 1111111..5555555 100644\n" <>
          ~S(--- "a/caf\303\251.ts") <>
          "\n" <> ~S(+++ "b/caf\303\251.ts") <> "\n@@ -1 +1 @@\n-a\n+b\n"

      serve(%{@patch => FakeBitbucketPull.text(patch)})
      assert {:ok, {"aaaaaaaaaaaa", versions}} = Bitbucket.versions(@project, 7, nil, nil)

      assert %{
               "a.ts" => "2222222",
               "gone.ts" => "",
               "my logo.png" => "4444444",
               "café.ts" => "5555555",
               "new.ts" => <<_::binary-size(64)>>,
               "run.sh" => <<_::binary-size(64)>>
             } = versions

      assert map_size(versions) == 6
    end

    test "are read again only for another head" do
      fake = serve(%{@patch => FakeBitbucketPull.text(section("a.ts", "2222222"))})
      {:ok, known} = Bitbucket.versions(@project, 7, nil, nil)
      reads = length(FakeHttp.requests(fake.log))

      # Named, the commit is known without a question.
      assert Bitbucket.versions(@project, 7, @head, known) == {:ok, known}
      assert length(FakeHttp.requests(fake.log)) == reads
      assert Bitbucket.versions(@project, 7, nil, known) == {:ok, known}
      assert asked(fake, @patch) == 1

      push(fake, "bbbbbbbbbbbb")
      assert {:ok, {"bbbbbbbbbbbb", _}} = Bitbucket.versions(@project, 7, nil, known)
      assert asked(fake, @patch) == 2
    end
  end

  defp push(fake, head) do
    source = put_in(FakeBitbucketPull.now(fake)["source"], ["commit", "hash"], head)
    FakeBitbucketPull.change(fake, %{"source" => source})
  end

  describe "viewed marks" do
    @describetag :tmp_dir

    setup %{tmp_dir: home} do
      Env.put_app(:home, home)
      start_supervised!({HalC2.Store, path: Path.join(home, "hal-c2.sqlite")})
      start_supervised!(Reads)
      Identities.forget()
      on_exit(&Identities.forget/0)
      {:ok, blob} = Agent.start_link(fn -> "2222222" end)

      patch = fn conn ->
        body = section("a.ts", Agent.get(blob, & &1)) <> section("b.ts", "3333333")
        Plug.Conn.send_resp(conn, 200, body)
      end

      %{fake: serve(%{@patch => patch}), blob: blob}
    end

    @key {{"digest", nil}, "bitbucket.org", "acme/shop", 7, :versions}
    @memory {@key, 1_000}

    defp mark(paths, seen) do
      files = for path <- paths, do: %{"path" => path, "viewed" => true}
      ViewedMarks.set_files_viewed(@project, 7, files, seen, @memory)
    end

    defp states do
      assert {:ok, %{"files" => files}} = ViewedMarks.files_viewed(@project, 7, @memory)
      Map.new(files, &{&1["path"], &1["state"]})
    end

    test "last until the file changes", %{fake: fake, blob: blob} do
      assert mark(["a.ts", "b.ts"], @head) == :ok
      assert states() == %{"a.ts" => "viewed", "b.ts" => "viewed"}
      assert asked(fake, @patch) == 1

      push(fake, "bbbbbbbbbbbb")
      Agent.update(blob, fn _ -> "4444444" end)
      assert states() == %{"a.ts" => "dismissed", "b.ts" => "viewed"}

      # As the reader saw the files before the push, nothing is known of them now.
      assert {:error, {:failed, "Bitbucket did not say" <> _}} = mark(["b.ts"], @head)
      assert mark(["a.ts"], nil) == :ok
      assert states() == %{"a.ts" => "viewed", "b.ts" => "viewed"}
      assert ViewedMarks.forget_finished(@project, [%{"state" => "merged", "number" => 7}]) == :ok
      assert states() == %{}
    end

    test "are each account's own" do
      assert mark(["a.ts"], @head) == :ok
      Identities.forget()
      serve(%{"/2.0/user" => {200, %{"uuid" => "{kim}"}}})
      assert states() == %{}
    end

    test "of a token that is nobody's account are kept", %{blob: blob} do
      patch = FakeBitbucketPull.text(section("a.ts", Agent.get(blob, & &1)))
      serve(%{"/2.0/user" => {403, %{}}, @patch => patch})
      assert mark(["a.ts"], @head) == :ok
      assert states() == %{"a.ts" => "viewed"}
    end

    test "stay when the patch cannot be read" do
      assert mark(["a.ts"], @head) == :ok
      Reads.forget_all()
      serve(%{@patch => {500, %{}}})

      ExUnit.CaptureLog.capture_log(fn -> assert states() == %{"a.ts" => "viewed"} end)
    end
  end
end
