defmodule HalC2.ReviewTest do
  use ExUnit.Case, async: false

  alias HalC2.Review

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)

    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    git!(repo, ~w(init -q -b main))
    File.write!(Path.join(repo, "a.txt"), "one\n")
    git!(repo, ~w(add a.txt))
    commit!(repo, "init")
    git!(repo, ~w(checkout -q -b feature))
    File.write!(Path.join(repo, "b.txt"), "b\n")
    git!(repo, ~w(add b.txt))
    commit!(repo, "feature")

    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "workspaceRoot" => repo
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", _}]}}, 1_000
    %{repo: repo}
  end

  test "the dirty worktree and the branch against main, untracked files included", %{repo: repo} do
    File.write!(Path.join(repo, "a.txt"), "one\ntwo\n")
    File.write!(Path.join(repo, "new.txt"), "fresh\n")

    assert {:ok, %{"sources" => [dirty, branch]}} = Review.diff_preview(%{"cwd" => repo})

    assert %{"kind" => "working-tree", "baseRef" => "HEAD", "truncated" => false} = dirty

    assert Enum.map(dirty["files"], &{&1["path"], &1["additions"]}) == [
             {"a.txt", 1},
             {"new.txt", 1}
           ]

    assert dirty["diff"] =~ "+++ b/new.txt"

    assert %{"baseRef" => "main", "headRef" => "feature", "title" => "Against main"} = branch
    assert [%{"path" => "b.txt"}] = branch["files"]

    # The untracked file was only added to a scratch index.
    assert git!(repo, ~w(status --porcelain)) =~ "?? new.txt"

    assert {:ok, %{"oldContents" => "", "newContents" => "fresh\n"}} =
             Review.file_contents(%{
               "cwd" => repo,
               "sourceKind" => "working-tree",
               "changeType" => "new",
               "baseRef" => "HEAD",
               "headRef" => nil,
               "oldPath" => "new.txt",
               "newPath" => "new.txt"
             })

    assert {:ok, %{"oldContents" => "", "newContents" => "b\n"}} =
             Review.file_contents(%{
               "cwd" => repo,
               "sourceKind" => "branch-range",
               "changeType" => "new",
               "baseRef" => "main",
               "headRef" => "feature",
               "oldPath" => "b.txt",
               "newPath" => "b.txt"
             })
  end

  # Upstream #29615: a listing past its cap failed the whole review.
  test "untracked files too many to list leave the tracked changes, marked incomplete",
       %{repo: repo} do
    File.write!(Path.join(repo, "a.txt"), "one\ntwo\n")
    for i <- 1..20, do: File.write!(Path.join(repo, "untracked-#{i}.txt"), "x\n")
    previous = Application.fetch_env(:hal_c2, :review_untracked_listing_max)
    Application.put_env(:hal_c2, :review_untracked_listing_max, 64)

    on_exit(fn ->
      case previous do
        {:ok, max} -> Application.put_env(:hal_c2, :review_untracked_listing_max, max)
        :error -> Application.delete_env(:hal_c2, :review_untracked_listing_max)
      end
    end)

    assert {:ok, %{"sources" => [dirty, _branch]}} = Review.diff_preview(%{"cwd" => repo})
    assert %{"truncated" => true} = dirty
    assert dirty["diff"] =~ "+two"
    refute dirty["diff"] =~ "untracked-"
    # Statistics without the untracked files would not cover every change.
    refute Map.has_key?(dirty, "files")

    # Asked for tracked changes only, nothing is left out.
    assert {:ok, %{"sources" => [tracked, _]}} =
             Review.diff_preview(%{"cwd" => repo, "trackedOnly" => true})

    assert %{"truncated" => false, "files" => [%{"path" => "a.txt"}]} = tracked
  end

  test "the MC's own files in the reviewed repository are not shown", %{repo: repo} do
    previous = Application.get_env(:hal_c2, :home)
    home = Path.join(repo, "mc")
    Application.put_env(:hal_c2, :home, home)
    on_exit(fn -> Application.put_env(:hal_c2, :home, previous) end)

    File.mkdir_p!(home)
    File.write!(Path.join(home, "access-token"), "master-token\n")
    File.ln_s!(Path.join(home, "access-token"), Path.join(repo, "token-link"))

    for path <- ["mc/access-token", "token-link"] do
      assert {:error, %{"message" => message}} =
               Review.file_contents(%{
                 "cwd" => repo,
                 "sourceKind" => "working-tree",
                 "changeType" => "new",
                 "baseRef" => "HEAD",
                 "headRef" => nil,
                 "oldPath" => path,
                 "newPath" => path
               })

      assert message =~ "outside the review workspace"
    end
  end

  test "only this MC's projects can be reviewed", %{tmp_dir: dir} do
    assert {:error, %{"_tag" => "VcsRepositoryDetectionError"}} =
             Review.diff_preview(%{"cwd" => dir})
  end

  test "a thread in its own worktree reviews that worktree", %{repo: repo, tmp_dir: dir} do
    # Outside the project's root and outside the MC's worktrees directory.
    worktree = Path.join(dir, "elsewhere/tax")
    git!(repo, ["worktree", "add", "-q", "-b", "tax", worktree, "feature"])
    File.write!(Path.join(worktree, "a.txt"), "one\ntwo\n")
    File.write!(Path.join(worktree, "new.txt"), "fresh\n")

    assert {:error, %{"_tag" => "VcsRepositoryDetectionError"}} =
             Review.diff_preview(%{"cwd" => worktree})

    for command <- [
          %{"type" => "thread.create", "projectId" => "p1", "title" => "Tax"},
          %{"type" => "thread.metadata.update", "worktreePath" => worktree, "branch" => "tax"}
        ] do
      {:ok, _} = HalC2.Orchestration.dispatch(Map.put(command, "threadId", "t1"))
    end

    assert_receive {:hal_c2_shell,
                    {:rows, _, [{"t1", {"thread", %{"worktreePath" => ^worktree}}}]}},
                   1_000

    assert {:ok, %{"sources" => [dirty, _branch]}} = Review.diff_preview(%{"cwd" => worktree})
    assert Enum.map(dirty["files"], & &1["path"]) == ["a.txt", "new.txt"]
    # The project's own checkout is untouched by the worktree's changes.
    assert {:ok, %{"sources" => [%{"files" => []}, _]}} = Review.diff_preview(%{"cwd" => repo})

    assert {:ok, %{"oldContents" => "one\n", "newContents" => "one\ntwo\n"}} =
             Review.file_contents(%{
               "cwd" => worktree,
               "sourceKind" => "working-tree",
               "changeType" => "change",
               "baseRef" => "HEAD",
               "headRef" => nil,
               "oldPath" => "a.txt",
               "newPath" => "a.txt"
             })
  end

  test "a worktree under the MC's worktrees directory is reviewed before a thread names it",
       %{repo: repo, tmp_dir: dir} do
    HalC2.Test.Mc.World.put_app_env(:home, Path.join(dir, "home"))

    worktree = elem(HalC2.Vcs.worktree_path(repo, "fix/tax"), 1)
    git!(repo, ["worktree", "add", "-q", "-b", "fix/tax", worktree, "feature"])
    File.write!(Path.join(worktree, "new.txt"), "fresh\n")

    assert {:ok, %{"sources" => [%{"files" => [%{"path" => "new.txt"}]}, _]}} =
             Review.diff_preview(%{"cwd" => worktree})
  end

  test "numstat keeps renames' previous paths" do
    assert [%{"path" => "new.ex", "previousPath" => "old.ex", "additions" => 2}] =
             Review.numstat("2\t0\t\u0000old.ex\u0000new.ex\u0000")
  end

  # hal-c2#3525: a review diff whose git hangs past a checkout's limit fails the request,
  # naming the git.
  @tag timeout: 20_000
  test "a diff whose git hangs is told which git timed out", %{repo: repo, tmp_dir: dir} do
    script = Path.join(dir, "git-blocks")
    gate = script <> ".fifo"
    {_, 0} = System.cmd("mkfifo", [gate])

    File.write!(script, """
    #!/bin/sh
    case " $* " in *" --numstat "*) read _ < '#{gate}'; exit 1;; esac
    exec #{System.find_executable("git")} "$@"
    """)

    File.chmod!(script, 0o755)
    Application.put_env(:hal_c2, :git_command, script)
    Application.put_env(:hal_c2, :worktree_timeout, 500)

    on_exit(fn ->
      System.cmd("sh", ["-c", ~s(: 3<>"$1"), "sh", gate])
      Application.delete_env(:hal_c2, :git_command)
      Application.delete_env(:hal_c2, :worktree_timeout)
    end)

    assert {:error,
            %{
              "_tag" => "GitCommandError",
              "operation" => "review.getDiffPreview",
              "detail" => "git diff timed out after 500 ms"
            }} = Review.diff_preview(%{"cwd" => repo, "trackedOnly" => true})
  end

  test "a ref that is written as a git option is a ref, never one", %{repo: repo} do
    for {base, head, written} <- [
          {"--output=stolen", "feature", "stolen...feature"},
          {"main", "--output=stolen", "stolen:b.txt"},
          {"--output=stolen", "--output=stolen", "stolen:a.txt"}
        ] do
      Review.diff_preview(%{"cwd" => repo, "baseRef" => base})

      Review.file_contents(%{
        "cwd" => repo,
        "sourceKind" => "branch-range",
        "changeType" => "change",
        "baseRef" => base,
        "headRef" => head,
        "oldPath" => "a.txt",
        "newPath" => "b.txt"
      })

      refute File.exists?(Path.join(repo, written))
    end

    assert Enum.sort(File.ls!(repo)) == [".git", "a.txt", "b.txt"]
  end

  defp commit!(repo, message),
    do: git!(repo, ~w(-c user.name=t -c user.email=t@t commit -q -m) ++ [message])

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir)
    out
  end
end
