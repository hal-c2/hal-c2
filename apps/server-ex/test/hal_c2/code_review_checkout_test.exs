unless Code.ensure_loaded?(HalC2Plugins.CodeReview.Checkout),
  do: Code.require_file("../../../../plugins/code-review/mc/checkout.ex", __DIR__)

defmodule HalC2.CodeReviewCheckoutTest do
  @moduledoc """
  `HalC2Plugins.CodeReview.Checkout` against a real repository: `same_patch?/4`, which
  tells a push that only rebased a reviewed change, the repository of its own a
  sandboxed review's checkout is of, and what the clone keeps (`prepare/8`).
  """
  use ExUnit.Case, async: false

  alias HalC2Plugins.CodeReview.Checkout

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    git!(dir, ~w(init -q -b main))
    commit!(dir, "README.md", "start\n", "Start")
    start = rev!(dir, "HEAD")

    # The change, on the first base.
    git!(dir, ~w(checkout -q -b change))
    commit!(dir, "src/limits.ts", "export const limit = 1;\n", "Limit")
    head = rev!(dir, "HEAD")

    # The base moves on, and the change is rebased onto it.
    git!(dir, ~w(checkout -q main))
    commit!(dir, "NOTES.md", "notes\n", "Notes")
    moved = rev!(dir, "HEAD")
    git!(dir, ~w(checkout -q -b rebased change))
    git!(dir, ["rebase", "-q", "main"])
    rebased = rev!(dir, "HEAD")

    # The plugin's clone is bare, as the one `prepare/5` makes.
    clone = Path.join(dir, "clone.git")
    git!(dir, ["clone", "-q", "--mirror", dir, clone])

    %{dir: clone, start: start, head: head, moved: moved, rebased: rebased}
  end

  test "a change only rebased onto a newer base is the same patch", c do
    assert c.rebased != c.head

    assert Checkout.same_patch?(c.dir, c.start, c.head, %{
             "mergeBase" => c.moved,
             "headSha" => c.rebased
           })
  end

  test "a change that differs after the rebase is not", c do
    work = Path.dirname(c.dir)
    git!(work, ~w(checkout -q rebased))
    commit!(work, "src/limits.ts", "export const limit = 2;\n", "More")
    git!(work, ["push", "-q", c.dir, "HEAD:refs/heads/more"])
    pushed = rev!(work, "HEAD")

    refute Checkout.same_patch?(c.dir, c.start, c.head, %{
             "mergeBase" => c.moved,
             "headSha" => pushed
           })
  end

  test "a reviewed head the repository no longer has, or no merge base, is not", c do
    gone = String.duplicate("1", 40)
    new = %{"mergeBase" => c.moved, "headSha" => c.rebased}

    refute Checkout.same_patch?(c.dir, c.start, gone, new)
    refute Checkout.same_patch?(c.dir, nil, c.head, new)
    refute Checkout.same_patch?(c.dir, c.start, c.head, %{new | "mergeBase" => nil})
  end

  test "an empty change is not the same as another empty one", c do
    refute Checkout.same_patch?(c.dir, c.head, c.head, %{
             "mergeBase" => c.rebased,
             "headSha" => c.rebased
           })
  end

  describe "a checkout of a repository of its own" do
    setup %{tmp_dir: dir} = c do
      # The table of the attempts being held, the plugin's server's.
      start_supervised!({Agent, &Checkout.start/0})

      git!(dir, ["update-ref", "refs/pull/1/head", c.head])
      git!(dir, ["update-ref", "refs/pull/3/head", c.rebased])
      # Another pull request, of a private branch say, reviewed before.
      git!(dir, ~w(checkout -q -b other main))
      commit!(dir, "secret.txt", "s3cret\n", "Other")
      other = rev!(dir, "HEAD")
      git!(dir, ["update-ref", "refs/pull/2/head", other])

      clone = Path.join(dir, "shared.git")
      remote = %{"url" => dir}
      path = Path.join(dir, "checkouts/pr-1/thread")

      {:ok, _} =
        Checkout.prepare(clone, Path.join(dir, "checkouts/pr-2/x"), remote, 2, "main", :any)

      %{shared: clone, remote: remote, path: path, other: other}
    end

    test "has the pull request's commits and no other pull request's", c do
      {:ok, checkout} = Checkout.prepare(c.shared, c.path, c.remote, 1, "main", :any, nil, [])
      own = checkout["repository"]

      assert checkout["headSha"] == c.head
      assert Path.dirname(own) == Path.dirname(c.path)
      assert File.read!(Path.join(c.path, "src/limits.ts")) =~ "limit = 1"
      # The worktree is of that repository, which names no other.
      assert git!(c.path, ~w(rev-parse --path-format=absolute --git-common-dir)) =~ own
      refute File.exists?(Path.join(own, "objects/info/alternates"))
      refute File.read!(Path.join(own, "config")) =~ "remote"

      # What the agent is told to run.
      assert git!(c.path, ["diff", checkout["mergeBase"], "HEAD"]) =~ "limit = 1"
      assert git!(c.path, ["show", checkout["baseSha"] <> ":NOTES.md"]) == "notes\n"

      assert has?(c.shared, c.other)
      refute has?(own, c.other)

      :ok = Checkout.remove(c.shared, c.path)
      assert File.ls!(Path.dirname(c.path)) == []
    end

    test "has the commit reviewed last, though a rebase took it off the head", c do
      {:ok, _} = Checkout.prepare(c.shared, c.path, c.remote, 1, "main", :any)
      gone = String.duplicate("1", 40)
      path = Path.join(c.tmp_dir, "checkouts/pr-3/thread")

      {:ok, checkout} =
        Checkout.prepare(c.shared, path, c.remote, 3, "main", :any, nil, [c.head, gone, nil])

      assert checkout["headSha"] == c.rebased
      assert git!(path, ["diff", "--stat", c.head, "HEAD"]) =~ "NOTES.md"
    end

    # A submodule's folder is empty here, and the sandboxed agent can write a repository
    # into it whose own config names programs. The host's git goes into a submodule's
    # folder for a status, a diff or an add, and would run them outside the sandbox.
    test "keeps git out of the folders of submodules", c do
      module = Path.join(c.tmp_dir, "module")
      File.mkdir_p!(module)
      git!(module, ~w(init -q))
      commit!(module, "a.txt", "a\n", "Module")

      git!(c.tmp_dir, ["checkout", "-q", "-b", "modules", c.head])
      link = "160000,#{rev!(module, "HEAD")},deep/lib"
      git!(c.tmp_dir, ["update-index", "--add", "--cacheinfo", link])
      git!(c.tmp_dir, ["commit", "-q", "-m", "Add a module"])
      git!(c.tmp_dir, ["update-ref", "refs/pull/5/head", "HEAD"])

      {:ok, _} = Checkout.prepare(c.shared, c.path, c.remote, 5, "main", :any, nil, [])

      # What the agent writes.
      ran = Path.join(c.tmp_dir, "ran")
      planted = Path.join(c.path, "deep/lib")
      File.rm_rf!(planted)
      File.cp_r!(module, planted)
      git!(planted, ["config", "filter.x.clean", ~s(echo ran >> "#{ran}"; cat)])
      File.write!(Path.join(planted, ".gitattributes"), "* filter=x\n")
      File.write!(Path.join(planted, "a.txt"), "b\n")

      File.write!(
        Path.join(c.path, ".gitmodules"),
        ~s([submodule "x"]\n\tpath = deep/lib\n\turl = x\n\tignore = none\n)
      )

      for args <- [
            ~w(status --porcelain=2 --branch -z --untracked-files=all),
            ~w(status --porcelain --ignore-submodules=none),
            ~w(diff --numstat HEAD),
            ~w(add -A)
          ] do
        assert {:ok, %{status: 0}} = HalC2.Git.run(c.path, args)
        refute File.exists?(ran), "git #{hd(args)} ran the agent's program"
      end
    end

    # A `.gitmodules` may name any folder of the pull request's. One that is not a
    # commit it pins can hold a bare repository's files, whose config names programs.
    test "takes no folder a pull request commits for a submodule", c do
      ran = Path.join(c.tmp_dir, "ran")
      work = Path.join(c.tmp_dir, "work")
      git!(c.tmp_dir, ["clone", "-q", c.tmp_dir, work])

      commit!(work, "deep/HEAD", String.duplicate("1", 40) <> "\n", "Files")
      commit!(work, "deep/objects/keep", "", "Files")
      commit!(work, "deep/refs/keep", "", "Files")

      # A promised commit that is missing is fetched, over the SSH command named here.
      commit!(
        work,
        "deep/config",
        """
        [core]
        \trepositoryformatversion = 1
        \tbare = true
        \tsshCommand = "touch #{ran}; false"
        [extensions]
        \tpartialClone = origin
        [remote "origin"]
        \turl = ssh://git.example.test/deep.git
        \tpromisor = true
        """,
        "Files"
      )

      commit!(
        work,
        ".gitmodules",
        """
        [submodule "deep"]
        \tpath = deep
        \turl = https://git.example.test/deep.git
        """,
        "Submodule"
      )

      git!(c.tmp_dir, ["fetch", "-q", work, "+HEAD:refs/pull/4/head"])
      {:ok, _} = Checkout.prepare(c.shared, c.path, c.remote, 4, "main", :any)
      assert File.regular?(Path.join(c.path, "deep/config"))

      remote = %{"url" => "https://git.example.test/api.git"}
      assert Checkout.submodules(c.shared, c.path, remote) == :ok
      refute File.exists?(ran)
    end

    test "leaves nothing behind when it cannot be made", c do
      sha = c.head

      assert {:error, {:head, ^sha, _}} =
               Checkout.prepare(c.shared, c.path, c.remote, 1, "main", "another", nil, [])

      refute File.exists?(Path.dirname(c.path))

      # A file no file system can hold, which git fetches and cannot check out.
      blob = c.tmp_dir |> git!(["rev-parse", "HEAD:README.md"]) |> String.trim()
      name = String.duplicate("n", 300)
      git!(c.tmp_dir, ["update-index", "--add", "--cacheinfo", "100644,#{blob},#{name}"])
      git!(c.tmp_dir, ["commit", "-q", "-m", "Long"])
      git!(c.tmp_dir, ["update-ref", "refs/pull/4/head", "HEAD"])

      assert {:error, "git worktree failed: " <> _} =
               Checkout.prepare(c.shared, c.path, c.remote, 4, "main", :any, nil, [])

      assert File.ls!(Path.dirname(c.path)) == []
    end
  end

  describe "the clone the reviews share" do
    setup %{tmp_dir: dir} = c do
      start_supervised!({Agent, &Checkout.start/0})
      git!(dir, ["update-ref", "refs/pull/1/head", c.head])
      git!(dir, ["update-ref", "refs/pull/2/head", c.rebased])
      %{shared: Path.join(dir, "shared.git"), remote: %{"url" => dir}}
    end

    defp prepare(c, number, only, path \\ "thread"),
      do:
        Checkout.prepare(
          c.shared,
          Path.join([c.tmp_dir, "checkouts", path]),
          c.remote,
          number,
          "main",
          only
        )

    test "keeps nothing of a head or base that is refused", c do
      {head, moved} = {c.head, c.moved}

      for only <- [moved, nil, fn _ -> false end, %{"headSha" => moved, "mergeBase" => c.start}] do
        assert {:error, {:head, ^head, [^head]}} = prepare(c, 1, only)
        refute has?(c.shared, head)
      end

      start = c.start

      assert {:error, {:merge_base, ^start}} =
               prepare(c, 1, %{"headSha" => head, "mergeBase" => moved})

      refute has?(c.shared, head)
      assert File.ls(Path.join(c.shared, "objects/pack")) in [{:ok, []}, {:error, :enoent}]
      assert File.ls!(Path.join(c.shared, "hal-c2-incoming")) == []

      assert {:ok, _} = prepare(c, 1, %{"headSha" => head, "mergeBase" => start})
      assert has?(c.shared, head)
    end

    test "is made anew past its bound, once no run holds it and no checkout is of it", c do
      path = Path.join(c.tmp_dir, "checkouts/thread")
      {:ok, _} = prepare(c, 1, :any)
      HalC2.Test.Env.put_app(:code_review_clone_bytes, 1)

      # This run holds the first.
      {:ok, _} = prepare(c, 2, :any, "second")
      assert has?(c.shared, c.head)
      :ok = Checkout.release()

      # Its checkout is there still.
      :ok = Checkout.remove(c.shared, Path.join(c.tmp_dir, "checkouts/second"))
      {:ok, _} = prepare(c, 2, :any, "second")
      assert has?(c.shared, c.head)
      :ok = Checkout.release()

      :ok = Checkout.remove(c.shared, path)
      :ok = Checkout.remove(c.shared, Path.join(c.tmp_dir, "checkouts/second"))
      {:ok, _} = prepare(c, 2, :any, "second")
      refute has?(c.shared, c.head)
      assert has?(c.shared, c.rebased)
      assert git!(c.shared, ~w[for-each-ref --format=%(refname) refs/hal-c2]) =~ "/2/"
    end
  end

  defp has?(repository, sha) do
    match?(
      {_, 0},
      System.cmd("git", ["--git-dir", repository, "cat-file", "-e", sha], stderr_to_stdout: true)
    )
  end

  defp commit!(dir, file, text, message) do
    path = Path.join(dir, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
    git!(dir, ["add", file])
    git!(dir, ["commit", "-q", "-m", message])
  end

  defp rev!(dir, rev), do: git!(dir, ["rev-parse", rev]) |> String.trim()

  defp git!(dir, args) do
    env = [
      {"GIT_CONFIG_GLOBAL", "/dev/null"},
      {"GIT_CONFIG_NOSYSTEM", "1"},
      {"GIT_AUTHOR_NAME", "Test"},
      {"GIT_AUTHOR_EMAIL", "test@example.com"},
      {"GIT_COMMITTER_NAME", "Test"},
      {"GIT_COMMITTER_EMAIL", "test@example.com"}
    ]

    {out, 0} = System.cmd("git", args, cd: dir, env: env, stderr_to_stdout: true)
    out
  end
end
