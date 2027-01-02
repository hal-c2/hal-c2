defmodule HalC2.ReviewCommitsTest do
  @moduledoc "One commit in review: `HalC2.Review.branch_commits/1`, `commit_diff/1` and `commit_link/1`."
  use ExUnit.Case, async: false

  alias HalC2.Review
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)

    :ok = HalC2.Shell.subscribe(self())

    # Every repository of a test is under the project's folder.
    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "workspaceRoot" => dir
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", _}]}}, HalC2.Test.Wait.ms()

    repo = Path.join(dir, "repo")
    first = repo |> init!() |> commit!(%{"a.txt" => "one\n"}, "init")
    %{repo: repo, first: first}
  end

  describe "branch_commits/1" do
    test "lists the commits over the base, newest first, cleaned", %{repo: repo} do
      git!(repo, ~w(checkout -q -b feature))

      one =
        commit!(
          repo,
          %{"b.txt" => "b\n"},
          "One \e[31mred\e[0m\u202E" <> String.duplicate("x", 400)
        )

      two = commit!(repo, %{"c.txt" => "c\n"}, "Two\n\nA body")
      git!(repo, ~w(checkout -q main))
      commit!(repo, %{"main.txt" => "m\n"}, "On main only")
      git!(repo, ~w(checkout -q feature))
      git!(repo, ~w(merge -q --no-edit main))

      assert {:ok, %{"baseRef" => "main", "truncated" => false, "commits" => commits}} =
               Review.branch_commits(%{"cwd" => repo})

      assert [merge, %{"sha" => ^two, "subject" => "Two"} = second, %{"sha" => ^one} = last] =
               commits

      assert merge["subject"] =~ "Merge branch"
      assert second["authorName"] == "Ada"
      assert {:ok, _, _} = DateTime.from_iso8601(second["committedAt"])
      assert "One red xxx" <> _ = last["subject"]
      assert String.length(last["subject"]) == 300
      refute last["subject"] =~ ~r/[\p{Cc}\p{Cf}]/u
    end

    test "says when there are more than a hundred", %{repo: repo} do
      git!(repo, ~w(checkout -q -b feature))
      tree = git!(repo, ~w(rev-parse HEAD^{tree}))

      head =
        Enum.reduce(1..101, "HEAD", fn n, parent ->
          git!(repo, ["commit-tree", "-p", parent, "-m", "Commit #{n}", tree])
        end)

      git!(repo, ["reset", "-q", "--hard", "#{head}~1"])

      assert {:ok, %{"truncated" => false, "commits" => all}} =
               Review.branch_commits(%{"cwd" => repo})

      assert length(all) == 100

      git!(repo, ["reset", "-q", "--hard", head])

      assert {:ok, %{"truncated" => true, "commits" => some}} =
               Review.branch_commits(%{"cwd" => repo})

      assert length(some) == 100
      assert hd(some)["subject"] == "Commit 101"
    end

    test "never lists the whole history", %{repo: repo} do
      none = {:ok, %{"commits" => [], "truncated" => false, "baseRef" => nil}}
      # The default branch has no base.
      assert Review.branch_commits(%{"cwd" => repo}) == none

      git!(repo, ~w(checkout -q --orphan alone))
      commit!(repo, %{"alone.txt" => "1\n"}, "Alone")

      assert {:error, %{"_tag" => "GitCommandError", "detail" => detail}} =
               Review.branch_commits(%{"cwd" => repo, "baseRef" => "main"})

      assert detail == "This branch and main have no commit in common."

      for base <- ["nowhere", "--all", "main..alone"] do
        assert {:error, %{"_tag" => "GitCommandError"}} =
                 Review.branch_commits(%{"cwd" => repo, "baseRef" => base})
      end
    end

    # The program would run for every commit listed.
    test "runs no program the repository's config names", %{repo: repo, tmp_dir: dir} do
      ran = Path.join(dir, "ran")
      program = script!(dir, "program", "echo ran >> #{ran}\ncat \"$1\" 2>/dev/null")

      signed =
        script!(dir, "sign", "cat >/dev/null; echo '[GNUPG:] SIG_CREATED ' >&2; echo signature")

      File.write!(Path.join(repo, ".gitattributes"), "*.txt diff=own filter=own\n")
      git!(repo, ~w(checkout -q -b feature))
      git!(repo, ["config", "gpg.program", signed])
      File.write!(Path.join(repo, "a.txt"), "two\n")
      git!(repo, ~w(add .))
      git!(repo, ~w(commit -q -S -m Signed))
      sha = git!(repo, ~w(rev-parse HEAD))
      assert git!(repo, ~w(cat-file commit HEAD)) =~ "gpgsig"

      for {key, value} <- [
            {"gpg.program", program},
            {"log.showSignature", "true"},
            {"diff.external", program},
            {"diff.own.textconv", program},
            {"diff.own.command", program},
            {"filter.own.smudge", program},
            {"filter.own.clean", program}
          ],
          do: git!(repo, ["config", key, value])

      assert {:ok, %{"commits" => [%{"sha" => ^sha, "subject" => "Signed"}]}} =
               Review.branch_commits(%{"cwd" => repo})

      assert {:ok, %{"source" => %{"diff" => diff}}} = commit_diff(repo, sha)
      assert diff =~ "+two"
      assert {:ok, %{"oldContents" => "one\n", "newContents" => "two\n"}} = contents(repo, sha)
      refute File.exists?(ran)
    end
  end

  describe "commit_diff/1" do
    test "shows what one commit changed, by any part of its hash", %{repo: repo, first: first} do
      body = Enum.map_join(1..20, &"line #{&1}\n")
      commit!(repo, %{"old.txt" => body, "space.txt" => "a b\n"}, "Before")
      git!(repo, ~w(mv old.txt new.txt))

      sha =
        commit!(
          repo,
          %{"new.txt" => body <> "more\n", "space.txt" => "a  b\n", "a.txt" => "two\n"},
          "The one"
        )

      commit!(repo, %{"a.txt" => "three\n"}, "After")
      # What is not committed plays no part, and a branch named like a hash is not it.
      File.write!(Path.join(repo, "a.txt"), "dirty\n")
      git!(repo, ["branch", String.slice(sha, 0, 8), first])
      before = git!(repo, ~w(status --porcelain=2))

      for asked <- [sha, String.slice(sha, 0, 8), String.upcase(sha)] do
        assert {:ok, %{"commit" => commit, "source" => source}} = commit_diff(repo, asked)
        assert %{"sha" => ^sha, "subject" => "The one", "authorName" => "Ada"} = commit
        parent = git!(repo, ["rev-parse", "#{sha}~1"])
        assert %{"kind" => "commit", "headRef" => ^sha, "baseRef" => ^parent} = source
        assert source["truncated"] == false

        assert Map.new(source["files"], &{&1["path"], {&1["changeType"], &1["previousPath"]}}) ==
                 %{
                   "a.txt" => {"change", nil},
                   "new.txt" => {"rename-changed", "old.txt"},
                   "space.txt" => {"change", nil}
                 }

        assert source["diff"] =~ "-one\n+two"
        refute source["diff"] =~ "three"
      end

      assert {:ok, %{"source" => %{"files" => files}}} =
               commit_diff(repo, sha, %{"ignoreWhitespace" => true})

      refute "space.txt" in Enum.map(files, & &1["path"])

      assert {:ok, %{"source" => %{"files" => [%{"path" => "new.txt"}], "diff" => diff}}} =
               commit_diff(repo, sha, %{
                 "file" => %{"path" => "new.txt", "previousPath" => "old.txt"}
               })

      assert diff =~ "rename from old.txt"

      assert {:ok, %{"oldContents" => ^body, "newContents" => new}} =
               contents(repo, sha, "rename-changed", "old.txt", "new.txt")

      assert new == body <> "more\n"
      assert git!(repo, ~w(status --porcelain=2)) == before
    end

    test "a patch past the limit is cut, its statistics whole", %{repo: repo} do
      line = String.duplicate("x", 99) <> "\n"
      sha = commit!(repo, %{"big.txt" => String.duplicate(line, 2_000), "z.txt" => "z\n"}, "Big")

      assert {:ok, %{"source" => source}} = commit_diff(repo, sha)
      assert source["truncated"] == true
      assert String.ends_with?(source["diff"], "[truncated]")

      assert [%{"path" => "big.txt", "additions" => 2_000}, %{"path" => "z.txt"}] =
               source["files"]

      assert {:ok, %{"source" => %{"truncated" => false}}} =
               commit_diff(repo, sha, %{"file" => %{"path" => "big.txt", "previousPath" => nil}})
    end

    test "a merge is compared with its first parent, a first commit with nothing",
         %{repo: repo, first: first} do
      git!(repo, ~w(checkout -q -b side))
      commit!(repo, %{"side.txt" => "side\n"}, "Side")
      git!(repo, ~w(checkout -q main))
      main = commit!(repo, %{"main.txt" => "main\n"}, "Main")
      git!(repo, ~w(merge -q --no-edit side))

      assert {:ok, %{"source" => %{"baseRef" => ^main, "files" => [%{"path" => "side.txt"}]}}} =
               commit_diff(repo, git!(repo, ~w(rev-parse HEAD)))

      assert {:ok, %{"source" => source}} = commit_diff(repo, first)

      assert %{"baseRef" => nil, "files" => [%{"path" => "a.txt", "changeType" => "new"}]} =
               source

      assert source["diff"] =~ "+one"

      assert {:ok, %{"oldContents" => "", "newContents" => "one\n"}} =
               contents(repo, first, "new")
    end

    test "an empty commit changes nothing", %{repo: repo} do
      git!(repo, ~w(commit -q --allow-empty -m Nothing))
      sha = git!(repo, ~w(rev-parse HEAD))
      assert {:ok, %{"source" => %{"files" => [], "diff" => ""}}} = commit_diff(repo, sha)
    end

    test "refuses what is no commit here", %{repo: repo, first: first} do
      tree = git!(repo, ~w(rev-parse HEAD^{tree}))
      git!(repo, ~w(tag -a v1 -m v1))
      tag = git!(repo, ~w(rev-parse v1))

      for asked <- [
            "deadbeef",
            String.duplicate("0", 40),
            # Objects, but no commits.
            tree,
            tag,
            # Not hashes.
            "HEAD",
            "main",
            "abc",
            "#{first}~0",
            first <> "\n",
            "--output=#{Path.join(repo, "written")}",
            ""
          ] do
        assert {:error, %{"_tag" => "ReviewCommitUnavailableError"} = error} =
                 commit_diff(repo, asked)

        assert {asked, error["reason"]} == {asked, "commit-not-found"}

        assert {:error, %{"reason" => "commit-not-found"}} = contents(repo, asked)
      end

      refute File.exists?(Path.join(repo, "written"))
    end

    test "refuses a hash more than one commit starts with", %{repo: repo, first: first} do
      # Two of 2000 commits share their first four characters all but surely: of 600, one run
      # in sixteen had none that did.
      input =
        for n <- 1..2000,
            do:
              "commit refs/heads/many\ncommitter A <a@a> #{n} +0000\ndata 1\nx\nfrom #{first}\n\n"

      fast_import!(repo, ["feature done\n", input, "done\n"])

      shas =
        for "commit " <> sha <-
              repo
              |> git!([
                "cat-file",
                "--batch-all-objects",
                "--batch-check=%(objecttype) %(objectname)"
              ])
              |> String.split("\n"),
            do: sha

      {short, [one | _]} =
        shas |> Enum.group_by(&String.slice(&1, 0, 4)) |> Enum.find(&match?({_, [_, _ | _]}, &1))

      assert {:error, %{"reason" => "ambiguous-hash", "message" => message}} =
               commit_diff(repo, short)

      assert message =~ "commits start with #{short}"
      assert {:ok, _} = commit_diff(repo, one)
    end

    test "tells a shallow clone's edge from a first commit",
         %{repo: repo, first: first} = context do
      second = commit!(repo, %{"a.txt" => "two\n"}, "Second")
      third = commit!(repo, %{"a.txt" => "three\n"}, "Third")

      edge = clone!(context, "edge", ~w(--depth 2))
      assert {:ok, %{"source" => %{"baseRef" => ^second}}} = commit_diff(edge, third)

      assert {:error, %{"reason" => "parent-missing", "message" => message}} =
               commit_diff(edge, second)

      assert message =~ "shallow clone"
      assert {:error, %{"reason" => "parent-missing"}} = contents(edge, second)
      assert {:error, %{"reason" => "commit-not-found"}} = commit_diff(edge, first)

      # Git records this first commit as shallow too, as the clone's depth ends at it.
      whole = clone!(context, "whole", ~w(--depth 3))
      assert File.read!(Path.join(whole, ".git/shallow")) =~ first
      assert {:ok, %{"source" => %{"baseRef" => nil}}} = commit_diff(whole, first)

      # A parent gone without git recording it is a broken repository, not a shallow one.
      object =
        Path.join([
          repo,
          ".git/objects",
          String.slice(first, 0, 2),
          String.slice(first, 2..-1//1)
        ])

      File.rename!(object, object <> ".away")
      assert {:error, %{"_tag" => "GitCommandError"}} = commit_diff(repo, second)
    end

    test "fetches nothing a partial clone left out", %{repo: repo} = context do
      sha = commit!(repo, %{"a.txt" => "two\n"}, "Second")
      git!(repo, ~w(config uploadpack.allowFilter true))
      partial = clone!(context, "partial", ~w(--no-checkout --filter=blob:none))
      objects = fn -> git!(partial, ~w(count-objects -v)) end
      before = objects.()

      assert {:error, %{"_tag" => "GitCommandError"}} = commit_diff(partial, sha)
      assert {:error, %{"_tag" => "GitCommandError"}} = contents(partial, sha)
      assert objects.() == before
    end

    test "is for the folders of this MC's projects alone", %{repo: repo, first: first} do
      outside = Path.join(System.tmp_dir!(), "elsewhere")

      for call <- [
            &Review.commit_diff(%{"cwd" => &1, "sha" => first}),
            &Review.branch_commits(%{"cwd" => &1}),
            &Review.commit_link(%{"cwd" => &1, "url" => "https://github.com/a/b/commit/#{first}"})
          ] do
        assert {:error, %{"_tag" => "VcsRepositoryDetectionError"}} = call.(outside)
        assert {:ok, _} = call.(repo)
      end
    end
  end

  test "a folder under no version control has no commits", %{tmp_dir: dir} do
    plain = Path.join(dir, "plain")
    File.mkdir_p!(plain)
    # Not the checkout the tests themselves are in.
    World.put_app_env(:git_command, script!(dir, "no-repository", "exit 128"))

    assert {:ok, %{"commits" => [], "baseRef" => nil}} = Review.branch_commits(%{"cwd" => plain})
    assert {:ok, %{"link" => nil}} = Review.commit_link(%{"cwd" => plain, "url" => "https://a.b"})
    assert {:error, %{"_tag" => "VcsUnsupportedOperationError"}} = commit_diff(plain, "deadbeef")
  end

  test "clients are told the MC has these calls" do
    assert %{"commitDiffs" => true} = HalC2.Environment.descriptor()["capabilities"]
  end

  test "a file past the expansion limit is refused, not cut", %{repo: repo} do
    big = String.duplicate("x\n", 600_000)
    sha = commit!(repo, %{"a.txt" => big}, "Big")
    assert {:error, %{"message" => message}} = contents(repo, sha)
    assert message =~ "exceeds the 1 MB"
  end

  test "commit_link/1 names the remote and the pull request", %{repo: repo, first: first} do
    git!(repo, ~w(remote add origin git@github.com:me/shop.git))
    git!(repo, ~w(remote add upstream https://github.com/Acme/Shop.git))
    link = &Review.commit_link(%{"cwd" => repo, "url" => &1})

    assert link.("https://github.com/acme/shop/commit/#{first}") ==
             {:ok,
              %{
                "link" => %{
                  "sha" => first,
                  "remote" => "upstream",
                  "repository" => "github.com/acme/shop"
                }
              }}

    assert {:ok, %{"link" => %{"pullRequestNumber" => 12, "remote" => "origin"}}} =
             link.("https://github.com/me/shop/pull/12/commits/#{first}")

    assert link.("https://github.com/other/shop/commit/#{first}") == {:ok, %{"link" => nil}}
  end

  defp commit_diff(repo, sha, extra \\ %{}),
    do: Review.commit_diff(Map.merge(%{"cwd" => repo, "sha" => sha}, extra))

  defp contents(repo, sha, type \\ "change", old \\ "a.txt", new \\ "a.txt") do
    Review.file_contents(%{
      "cwd" => repo,
      "sourceKind" => "commit",
      "changeType" => type,
      "baseRef" => nil,
      "headRef" => sha,
      "oldPath" => old,
      "newPath" => new
    })
  end

  defp init!(repo) do
    File.mkdir_p!(repo)
    git!(repo, ~w(init -q -b main))
    repo
  end

  defp clone!(%{repo: repo, tmp_dir: dir}, name, args) do
    git!(dir, ["clone", "-q"] ++ args ++ ["file://#{repo}", name])
    Path.join(dir, name)
  end

  defp commit!(repo, files, message) do
    for {path, contents} <- files, do: File.write!(Path.join(repo, path), contents)
    git!(repo, ~w(add -A))
    git!(repo, ["commit", "-q", "-m", message])
    git!(repo, ~w(rev-parse HEAD))
  end

  defp script!(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n#{body}\n")
    File.chmod!(path, 0o755)
    path
  end

  @identity ~w(-c user.name=Ada -c user.email=ada@example.com -c protocol.file.allow=always)
  @env [{"GIT_CONFIG_COUNT", nil}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", @identity ++ args, cd: dir, env: @env, stderr_to_stdout: true)
    String.trim(out)
  end

  defp fast_import!(repo, input) do
    File.write!(Path.join(repo, ".git/import"), input)

    {_, 0} =
      System.cmd("sh", ["-c", "git fast-import --quiet < .git/import"], cd: repo, env: @env)
  end
end
