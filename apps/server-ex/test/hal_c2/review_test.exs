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

    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", _}]}}, HalC2.Test.Wait.ms()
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
    assert %{"truncated" => true, "tooManyUntracked" => true} = dirty
    assert dirty["diff"] =~ "+two"
    refute dirty["diff"] =~ "untracked-"
    # Statistics without the untracked files would not cover every change.
    refute Map.has_key?(dirty, "files")

    # Asked for tracked changes only, nothing is left out.
    assert {:ok, %{"sources" => [tracked, _]}} =
             Review.diff_preview(%{"cwd" => repo, "trackedOnly" => true})

    assert %{"truncated" => false, "files" => [%{"path" => "a.txt"}]} = tracked
    refute Map.has_key?(tracked, "tooManyUntracked")
  end

  # A listing gets git status's limit, not the minutes the diff itself may take.
  @tag timeout: 60_000
  test "untracked files that take too long to list leave the tracked changes, marked incomplete",
       %{repo: repo, tmp_dir: dir} do
    File.write!(Path.join(repo, "a.txt"), "one\ntwo\n")
    script = Path.join(dir, "git-lists-slowly")

    File.write!(script, """
    #!/bin/sh
    case " $* " in *" --others "*) exec sleep 120;; esac
    exec #{System.find_executable("git")} "$@"
    """)

    File.chmod!(script, 0o755)
    HalC2.Test.Mc.World.put_app_env(:git_command, script)
    HalC2.Test.Mc.World.put_app_env(:vcs_status_limits, timeout: 500)

    assert {:ok, %{"sources" => [dirty, _branch]}} = Review.diff_preview(%{"cwd" => repo})
    assert %{"truncated" => true} = dirty
    assert dirty["diff"] =~ "+two"
    # How many there are is not known, only that listing them took too long.
    refute Map.has_key?(dirty, "tooManyUntracked")
  end

  # Upstream #28632: git 2.53 adds a nested repository with no commits and then fails the
  # diff; an older one refuses to add it, and every other untracked file with it.
  test "a nested repository with no commits is left out of the diff", %{repo: repo} do
    File.write!(Path.join(repo, "a.txt"), "one\ntwo\n")
    File.write!(Path.join(repo, "new.txt"), "fresh\n")
    nested!(repo, "scaffold")
    nested!(repo, "-lib\n[x]*") |> commit!("nested", ["--allow-empty"])

    assert {:ok, %{"sources" => [dirty, _branch]}} = Review.diff_preview(%{"cwd" => repo})
    assert Enum.map(dirty["files"], & &1["path"]) == ["-lib\n[x]*", "a.txt", "new.txt"]
    assert dirty["truncated"] == false
  end

  # Upstream #29693: git lists a nested repository as a folder, with a slash at its end.
  test "a nested repository asked for by its path is shown as a new subproject",
       %{repo: repo} do
    path = "vendor/-lib [x]*"
    nested = nested!(repo, path)
    commit!(nested, "nested", ["--allow-empty"])
    head = String.trim(git!(nested, ~w(rev-parse HEAD)))
    # Neither is the path asked for, though the first matches it as a pattern.
    File.write!(Path.join(repo, "vendor/-lib xy"), "x\n")
    nested!(repo, "vendor/-lib [x]*2") |> commit!("other", ["--allow-empty"])

    assert {:ok, %{"sources" => [dirty, _branch]}} = Review.diff_preview(file(repo, path))
    assert [%{"path" => ^path, "additions" => 1, "changeType" => "new"}] = dirty["files"]
    assert dirty["diff"] =~ "+Subproject commit #{head}"
  end

  # Upstream #29571: git pairs the two into a rename, which is not a deletion by name.
  test "a staged deletion paired with a staged copy stays a rename", %{repo: repo} do
    body = Enum.map_join(1..20, &"line #{&1}\n")
    File.write!(Path.join(repo, "old.txt"), body)
    git!(repo, ~w(add old.txt))
    commit!(repo, "old")
    git!(repo, ~w(rm -q --cached old.txt))
    File.write!(Path.join(repo, "new.txt"), body <> "more\n")
    git!(repo, ~w(add new.txt))

    assert {:ok, %{"sources" => [dirty, _branch]}} = Review.diff_preview(%{"cwd" => repo})

    assert [
             %{
               "path" => "new.txt",
               "previousPath" => "old.txt",
               "changeType" => "rename-changed"
             }
           ] = dirty["files"]
  end

  # Upstream #36302. The oversized file is a hole: it takes no room on disk.
  test "untracked files too large to read are left out, smallest first, marked incomplete",
       %{repo: repo} do
    File.write!(Path.join(repo, "a.txt"), "one\ntwo\n")
    File.write!(Path.join(repo, "small.txt"), "small\n")
    hole!(Path.join(repo, "huge.bin"), 257 * 1024 * 1024)

    assert {:ok, %{"sources" => [dirty, _branch]}} = Review.diff_preview(%{"cwd" => repo})
    assert %{"truncated" => true} = dirty
    assert dirty["diff"] =~ "+++ b/a.txt"
    assert dirty["diff"] =~ "+++ b/small.txt"
    refute dirty["diff"] =~ "huge.bin"
    refute Map.has_key?(dirty, "files")

    # Asked for on its own, it is said to be incomplete, not unchanged.
    assert {:ok, %{"sources" => [dirty, _branch]}} =
             Review.diff_preview(file(repo, "huge.bin"))

    assert %{"truncated" => true, "diff" => ""} = dirty

    # A staged deletion's file on disk is no untracked file to read.
    git!(repo, ~w(add huge.bin small.txt))
    commit!(repo, "huge")
    git!(repo, ~w(rm -q --cached huge.bin))
    File.write!(Path.join(repo, "new.txt"), "new\n")
    assert {:ok, %{"sources" => [dirty, _branch]}} = Review.diff_preview(%{"cwd" => repo})

    assert Enum.map(dirty["files"], &{&1["path"], &1["changeType"]}) == [
             {"a.txt", "change"},
             {"huge.bin", "deleted"},
             {"new.txt", "new"}
           ]
  end

  # Upstream #33310.
  test "every file's change type comes with its counts", %{repo: repo} do
    body = Enum.map_join(1..20, &"line #{&1}\n")
    for name <- ~w(gone moved edited), do: File.write!(Path.join(repo, name), name <> body)
    git!(repo, ~w(add .))
    commit!(repo, "files")
    git!(repo, ~w(rm -q gone))
    # A name that reads as a raw entry of the listing it is in.
    odd = ":100644 100644 a b D"
    git!(repo, ["mv", "moved", odd])
    git!(repo, ~w(mv edited renamed))
    File.write!(Path.join(repo, "renamed"), "edited" <> body <> "more\n")
    File.write!(Path.join(repo, "a.txt"), "two\n")
    File.write!(Path.join(repo, "1\t1\tnew"), "new\n")

    assert {:ok, %{"sources" => [dirty, branch]}} = Review.diff_preview(%{"cwd" => repo})

    assert Map.new(dirty["files"], &{&1["path"], {&1["changeType"], &1["previousPath"]}}) == %{
             "1\t1\tnew" => {"new", nil},
             "a.txt" => {"change", nil},
             "gone" => {"deleted", nil},
             odd => {"rename-pure", "moved"},
             "renamed" => {"rename-changed", "edited"}
           }

    assert Enum.all?(branch["files"], &(&1["changeType"] == "new"))
  end

  # Upstream #36774: git diffs a file with `ident` with its keywords collapsed.
  test "ident keywords are collapsed only where git collapses them", %{repo: repo} do
    expanded = "$Id: 1234 $ x $Id: unclosed\n$Id$ $Id: 5 $\n"
    collapsed = "$Id$ x $Id: unclosed\n$Id$ $Id$\n"

    File.write!(Path.join(repo, ".gitattributes"), """
    "-k\\\\[x]*" ident
    set.txt ident=set
    filtered.txt ident filter=unspecified
    """)

    for {path, contents} <- [
          {"-k[x]*", collapsed},
          {"set.txt", expanded},
          {"filtered.txt", expanded},
          {"plain.txt", expanded}
        ] do
      File.write!(Path.join(repo, path), expanded)

      assert {path, {:ok, %{"oldContents" => "", "newContents" => contents}}} ==
               {path,
                Review.file_contents(%{
                  "cwd" => repo,
                  "sourceKind" => "working-tree",
                  "changeType" => "new",
                  "oldPath" => path,
                  "newPath" => path
                })}
    end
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
    Application.put_env(:hal_c2, :worktree_timeout, 2_000)

    on_exit(fn ->
      System.cmd("sh", ["-c", ~s(: 3<>"$1"), "sh", gate])
      Application.delete_env(:hal_c2, :git_command)
      Application.delete_env(:hal_c2, :worktree_timeout)
    end)

    assert {:error,
            %{
              "_tag" => "GitCommandError",
              "operation" => "review.getDiffPreview",
              "detail" => "git diff timed out after 2000 ms"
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

    # Nothing resolves the ref of a working tree's file before `git show` is given it.
    assert {:error, %{"detail" => "Could not read 'a.txt' at --output=stolen."}} =
             Review.file_contents(%{
               "cwd" => repo,
               "sourceKind" => "working-tree",
               "changeType" => "change",
               "baseRef" => "--output=stolen",
               "oldPath" => "a.txt",
               "newPath" => "a.txt"
             })

    assert Enum.sort(File.ls!(repo)) == [".git", "a.txt", "b.txt"]
  end

  # One file of the working tree's diff, asked for on its own.
  defp file(repo, path),
    do: %{
      "cwd" => repo,
      "file" => %{"path" => path, "previousPath" => nil, "sourceKind" => "working-tree"}
    }

  defp nested!(repo, path) do
    dir = Path.join(repo, path)
    File.mkdir_p!(dir)
    git!(dir, ~w(init -q))
    dir
  end

  defp hole!(path, size) do
    {:ok, file} = :file.open(path, [:write, :raw])
    {:ok, _} = :file.position(file, size)
    :ok = :file.truncate(file)
    :ok = :file.close(file)
  end

  defp commit!(repo, message, args \\ []),
    do:
      git!(
        repo,
        ~w(-c user.name=t -c user.email=t@t commit -q) ++ args ++ ["-m", message]
      )

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir)
    out
  end
end
