defmodule HalC2.McStateInRepositoryTest do
  # An MC whose directories sit inside a project's repository: nothing git is asked
  # there names those files, commits them, stores them or writes over them.
  use ExUnit.Case, async: false

  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.{Checkpoint, GitActions, Review, Vcs, Workspace}

  @moduletag :tmp_dir
  @secret "mc-master-secret"
  @state ~w(access-token secrets/key hal-c2.sqlite settings.json)
  @marker ".hal-c2-mc"

  setup %{tmp_dir: dir} do
    start_supervised!({HalC2.Store, path: Path.join(dir, "store.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!({Registry, keys: :unique, name: HalC2.Vcs.Registry})
    start_supervised!({DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one})

    repo = Path.join(dir, "repo")
    git!(dir, ["init", "-q", "-b", "main", repo])
    git!(repo, ~w(config user.name t))
    git!(repo, ~w(config user.email t@t))
    write!(repo, "a.txt", "one\n")
    commit!(repo, "init")

    # The MC marks each git it runs with a short-lived file here, which can go while a
    # test's own `git add -A` reads the folder.
    File.write!(Path.join(repo, ".git/info/exclude"), "/mc-home/git/\n")

    home = Path.join(repo, "mc-home")
    put_env(:home, home)
    for name <- @state, do: write!(home, name, @secret <> "\n")

    # The user's own files, of the same names.
    for name <- @state, do: write!(repo, "docs/" <> name, "the user's\n")

    %{repo: repo, home: home}
  end

  describe "status" do
    test "leaves out untracked, staged, tracked and renamed state files", %{repo: repo} do
      theirs = Enum.sort(for name <- @state, do: "docs/" <> name)

      assert status_paths(repo) == theirs
      assert %{"insertions" => 4, "deletions" => 0} = status!(repo)["workingTree"]

      git!(repo, ~w(add mc-home/access-token mc-home/secrets/key))
      assert status_paths(repo) == theirs

      git!(repo, ~w(add -A))
      git!(repo, ~w(commit -q -m tracked))
      assert %{"hasWorkingTreeChanges" => false} = status!(repo)

      write!(repo, "mc-home/access-token", "#{@secret}\nchanged\n")
      git!(repo, ~w(mv mc-home/settings.json mc-home/renamed.json))

      status = status!(repo)
      assert %{"hasWorkingTreeChanges" => false} = status
      assert %{"files" => [], "insertions" => 0, "deletions" => 0} = status["workingTree"]
      hidden!(status)
    end

    test "the branch's totals leave them out", %{repo: repo} do
      git!(repo, ~w(checkout -q -b topic))
      write!(repo, "b.txt", "b\n")
      git!(repo, ~w(add b.txt mc-home))
      git!(repo, ~w(commit -q -m topic))

      # b.txt, and the user's four untracked files.
      assert %{"baseRef" => "main", "insertions" => 5} = status!(repo)["branchChanges"]
    end

    test "from a folder of the repository", %{repo: repo} do
      status = status!(Path.join(repo, "docs"))
      assert length(status["workingTree"]["files"]) == 4
      hidden!(status)
    end
  end

  describe "review" do
    setup %{repo: repo} do
      project!(repo)
    end

    test "lists and patches leave them out, untracked, staged and tracked", %{repo: repo} do
      assert {:ok, %{"sources" => [dirty, _]} = preview} = Review.diff_preview(%{"cwd" => repo})
      assert length(dirty["files"]) == 4
      assert dirty["diff"] =~ "+++ b/docs/access-token"
      hidden!(preview)

      git!(repo, ~w(checkout -q -b topic))
      git!(repo, ~w(add -A))
      assert {:ok, %{"sources" => [dirty, _]} = preview} = Review.diff_preview(%{"cwd" => repo})
      assert length(dirty["files"]) == 4
      hidden!(preview)

      git!(repo, ~w(commit -q -m topic))
      write!(repo, "mc-home/access-token", "#{@secret} again\n")

      assert {:ok, %{"sources" => [dirty, branch]} = preview} =
               Review.diff_preview(%{"cwd" => repo})

      assert dirty["files"] == []
      assert length(branch["files"]) == 4
      hidden!(preview)
    end

    test "a file asked for by name is not shown, at any revision", %{repo: repo} do
      git!(repo, ~w(checkout -q -b topic))
      git!(repo, ~w(add -A))
      git!(repo, ~w(commit -q -m topic))
      write!(repo, "mc-home/access-token", "#{@secret} again\n")

      for kind <- ["working-tree", "branch-range"] do
        file = %{"path" => "mc-home/access-token", "sourceKind" => kind}

        assert {:ok, %{"sources" => sources}} =
                 Review.diff_preview(%{"cwd" => repo, "file" => file})

        assert Enum.all?(sources, &(&1["files"] == [] and &1["diff"] == ""))
      end

      for {kind, change, base} <- [
            {"working-tree", "deleted", "HEAD"},
            {"branch-range", "deleted", "topic"},
            {"branch-range", "new", "main"}
          ],
          {path, shown?} <- [{"mc-home/access-token", false}, {"docs/access-token", true}] do
        answer =
          Review.file_contents(%{
            "cwd" => repo,
            "sourceKind" => kind,
            "changeType" => change,
            "baseRef" => base,
            "headRef" => "topic",
            "oldPath" => path,
            "newPath" => path
          })

        if shown?,
          do: assert({:ok, _} = answer),
          else: assert({:error, %{"message" => _}} = answer)

        refute inspect(answer) =~ @secret
      end
    end
  end

  describe "checkpoints" do
    test "do not store them, nor name them in a run's files or its diff", %{repo: repo} do
      scope = Checkpoint.scope_id("t")
      File.rm_rf!(Path.join(repo, "docs"))
      :ok = Checkpoint.baseline(repo, scope, 0)
      write!(repo, "mc-home/later", @secret)
      write!(repo, "docs/access-token", "the user's\n")
      git!(repo, ~w(add mc-home/access-token))
      checkpoint = Checkpoint.capture_run(repo, scope, 1, "run-1", "n", "t", nil)

      assert Enum.map(checkpoint["files"], & &1["path"]) == ["docs/access-token"]

      for ordinal <- [0, 1] do
        hidden!(
          git!(repo, ["ls-tree", "-r", "--name-only", "#{Checkpoint.ref(scope, ordinal)}^{tree}"])
        )
      end

      assert {:ok, %{"diff" => diff}} = turn_diff(repo, scope, checkpoint)
      assert diff =~ "+++ b/docs/access-token"
      hidden!(diff)
    end

    # One an MC took before it left them out.
    test "an older one that holds them shows none of them", %{repo: repo} do
      scope = Checkpoint.scope_id("t")
      git!(repo, ["update-ref", Checkpoint.ref(scope, 0), "HEAD"])
      git!(repo, ~w(add -A))
      git!(repo, ~w(commit -q -m old))
      git!(repo, ["update-ref", Checkpoint.ref(scope, 1), "HEAD"])

      checkpoint = %{
        "id" => Checkpoint.checkpoint_id(scope, 1),
        "status" => "ready",
        "ref" => Checkpoint.ref(scope, 1),
        "scopeId" => scope,
        "runId" => "run-1",
        "appRunOrdinal" => 1,
        "ordinalWithinScope" => 1
      }

      assert {:ok, %{"diff" => diff}} = turn_diff(repo, scope, checkpoint)
      assert diff =~ "+++ b/docs/access-token"
      hidden!(diff)
    end

    # The turn's start is built from the checkpoint before, which may be such an older one.
    test "a turn's start does not take them over from an older one", %{repo: repo, home: home} do
      scope = Checkpoint.scope_id("t")
      git!(repo, ~w(checkout -q -b topic))
      write!(repo, "b.txt", "b\n")
      git!(repo, ~w(add b.txt))
      git!(repo, ~w(commit -q -m topic))
      git!(repo, ~w(checkout -q main))

      # Somewhere of the test's: unset, it is the developer's own.
      Application.put_env(:hal_c2, :home, Path.join(Path.dirname(repo), "home-elsewhere"))
      :ok = Checkpoint.baseline(repo, scope, 0)
      Application.put_env(:hal_c2, :home, home)
      assert git!(repo, ["ls-tree", "-r", Checkpoint.ref(scope, 0)]) =~ "mc-home/access-token"

      # git brings in b.txt, so the diff starts from a tree of the turn's own.
      write!(repo, "a.txt", "changed\n")
      git!(repo, ~w(merge -q --ff-only topic))
      checkpoint = Checkpoint.capture_run(repo, scope, 1, "run-1", "n", "t", nil)
      assert Enum.map(checkpoint["files"], & &1["path"]) == ["a.txt"]

      kept = git!(repo, ["ls-tree", "-r", "--name-only", checkpoint["ref"] <> "^1"])
      assert kept =~ "hal-c2-turn-start/docs/access-token"
      hidden!(kept)

      assert {:ok, %{"diff" => diff}} = turn_diff(repo, scope, checkpoint)
      assert diff =~ "+changed"
      hidden!(diff)
    end

    test "restoring leaves the MC's live files as they are", %{repo: repo, home: home} do
      # Three kinds of state file: tracked, staged, untracked, in a checkpoint that holds
      # an older copy of all of them.
      git!(repo, ~w(add -A))
      git!(repo, ~w(commit -q -m old))
      git!(repo, ~w(update-ref refs/hal-c2/test/old HEAD))
      git!(repo, ~w(rm -q --cached mc-home/secrets/key mc-home/hal-c2.sqlite))
      git!(repo, ~w(commit -q -m less))
      :ok = Checkpoint.capture(repo, "refs/hal-c2/test/new")

      live = for name <- @state ++ ["made/later"], do: {name, "live #{name}\n"}
      for {name, text} <- live, do: write!(home, name, text)
      git!(repo, ~w(add mc-home/made))

      for ref <- ["refs/hal-c2/test/old", "refs/hal-c2/test/new"] do
        write!(repo, "a.txt", "changed\n")
        write!(repo, "extra.txt", "extra\n")
        assert :ok = Checkpoint.restore(repo, ref)

        assert File.read!(Path.join(repo, "a.txt")) == "one\n"
        refute File.exists?(Path.join(repo, "extra.txt"))
        for {name, text} <- live, do: assert(File.read!(Path.join(home, name)) == text)
      end
    end

    test "restoring keeps a home whose folder name git would read as a pattern", %{repo: repo} do
      home = Path.join(repo, "docs/[mc] *?\\ ")
      put_env(:home, home)
      write!(home, "access-token", @secret)
      write!(repo, ".gitignore", "!*\n")

      :ok = Checkpoint.capture(repo, "refs/hal-c2/test/one")
      write!(repo, "docs/m/extra", "extra\n")
      assert :ok = Checkpoint.restore(repo, "refs/hal-c2/test/one")

      assert File.read!(Path.join(home, "access-token")) == @secret
      refute File.exists?(Path.join(repo, "docs/m/extra"))
      refute git!(repo, ~w(ls-tree -r --name-only refs/hal-c2/test/one)) =~ "[mc]"
    end
  end

  test "a checkpoint with a file where the MC's folder now is is not restored", %{repo: repo} do
    File.rm_rf!(Path.join(repo, "docs"))
    write!(repo, "nest", "a file\n")
    :ok = Checkpoint.capture(repo, "refs/hal-c2/test/one")
    File.rm!(Path.join(repo, "nest"))
    put_env(:home, Path.join(repo, "nest/mc-home"))
    write!(repo, "nest/mc-home/access-token", @secret)

    assert {:error, {1, message}} = Checkpoint.restore(repo, "refs/hal-c2/test/one")
    assert message =~ "has a file at nest"
    assert File.read!(Path.join(repo, "nest/mc-home/access-token")) == @secret
  end

  # Found by `HalC2.CheckpointPropTest`: the user's file beside a folder above the MC's
  # was taken for one in its place.
  test "an MC directory folders deep, beside the user's files, does not hinder a restore", %{
    repo: repo
  } do
    put_env(:home, Path.join(repo, "docs/deep/mc"))
    write!(repo, "docs/deep/mc/access-token", @secret)
    :ok = Checkpoint.capture(repo, "refs/hal-c2/test/one")
    write!(repo, "docs/settings.json", "changed\n")

    assert :ok = Checkpoint.restore(repo, "refs/hal-c2/test/one")
    assert File.read!(Path.join(repo, "docs/settings.json")) == "the user's\n"
    assert File.read!(Path.join(repo, "docs/deep/mc/access-token")) == @secret
  end

  describe "commits" do
    test "commit everything leaves them out, staged by hand or not", %{repo: repo} do
      git!(repo, ~w(add mc-home/access-token))
      assert {:ok, result} = commit(repo, %{"commitMessage" => "All"})
      assert %{"commit" => %{"status" => "created"}} = result
      assert length(committed(repo)) == 4
      hidden!(committed(repo))
    end

    test "with nothing else changed there is nothing to commit", %{repo: repo} do
      File.rm_rf!(Path.join(repo, "docs"))
      git!(repo, ~w(add mc-home/access-token))
      head = git!(repo, ~w(rev-parse HEAD))
      commit(repo, %{"commitMessage" => "None"})
      assert git!(repo, ~w(rev-parse HEAD)) == head
    end

    test "picked paths never take them in", %{repo: repo} do
      picked = ["docs/access-token", "mc-home/access-token", "mc-home/"]
      assert {:ok, _} = commit(repo, %{"commitMessage" => "Picked", "filePaths" => picked})
      assert committed(repo) == ["docs/access-token"]
    end

    test "the text written for a commit and a pull request is not given them", %{
      repo: repo,
      tmp_dir: dir
    } do
      seen = Path.join(dir, "seen")
      fake = Path.join(dir, "fake_claude.sh")

      File.write!(fake, """
      #!/bin/sh
      cat >> #{sh(seen)}
      printf '{"type":"result","structured_output":{"subject":"Add docs","body":"b","branch":"docs","title":"t"}}\\n'
      """)

      File.chmod!(fake, 0o755)
      put_env(:text_claude_command, fake)

      git!(repo, ~w(add mc-home/access-token))
      assert {:ok, _} = commit(repo, %{})
      assert File.read!(seen) =~ "docs/access-token"
      hidden!(File.read!(seen))
      hidden!(committed(repo))
    end

    test "a state file someone staged as deleted is taken out of the repository", %{repo: repo} do
      git!(repo, ~w(add mc-home))
      git!(repo, ~w(commit -q -m tracked))
      git!(repo, ~w(rm -q --cached mc-home/access-token))
      assert {:ok, _} = commit(repo, %{"commitMessage" => "Untrack"})
      refute git!(repo, ~w(ls-tree -r --name-only HEAD)) =~ "mc-home/access-token"
    end

    test "a merge keeps what it brings, and one in conflict is refused without a name", %{
      repo: repo
    } do
      git!(repo, ~w(checkout -q -b topic))
      git!(repo, ~w(add mc-home/settings.json))
      git!(repo, ~w(commit -q -m theirs))
      theirs = git!(repo, ~w(rev-parse HEAD:mc-home/settings.json))
      git!(repo, ~w(checkout -q main))
      git!(repo, ~w(merge -q --no-ff --no-commit topic))
      git!(repo, ~w(add mc-home/access-token))
      assert {:ok, _} = commit(repo, %{"commitMessage" => "Merge"})
      assert git!(repo, ~w(rev-parse HEAD:mc-home/settings.json)) == theirs
      refute git!(repo, ~w(ls-tree -r --name-only HEAD)) =~ "mc-home/access-token"

      git!(repo, ~w(checkout -q topic))
      write!(repo, "mc-home/settings.json", "topic\n")
      git!(repo, ~w(commit -q -a -m topic))
      git!(repo, ~w(checkout -q main))
      write!(repo, "mc-home/settings.json", "main\n")
      git!(repo, ~w(commit -q -a -m main))
      {_, 1} = System.cmd("git", ~w(merge topic), cd: repo, stderr_to_stdout: true)

      assert {:error, error} = commit(repo, %{"commitMessage" => "Conflict"})
      assert inspect(error) =~ "the MC's own is in conflict"
      refute inspect(error) =~ "settings.json"
    end

    test "a picked folder that holds them is committed without them", %{repo: repo} do
      put_env(:home, Path.join(repo, "docs/mc-home"))
      write!(repo, "docs/mc-home/access-token", @secret)
      git!(repo, ~w(add docs/mc-home))
      docs = Enum.sort(for name <- @state, do: "docs/" <> name)

      assert {:ok, _} = commit(repo, %{"commitMessage" => "Docs", "filePaths" => ["docs/"]})
      assert committed(repo) == docs
    end

    # The client is shown a new file, and not that one of the MC's is gone.
    test "a file moved out of them is picked as a new one", %{repo: repo} do
      git!(repo, ~w(add mc-home/settings.json))
      git!(repo, ~w(commit -q -m tracked))
      git!(repo, ~w(mv mc-home/settings.json moved.json))
      hidden!(status!(repo))
      assert "moved.json" in status_paths(repo)

      assert {:ok, _} = commit(repo, %{"commitMessage" => "New", "filePaths" => ["moved.json"]})
      assert committed(repo) == ["moved.json"]
    end

    test "a file moved in among them is picked as a deleted one", %{repo: repo} do
      git!(repo, ~w(mv a.txt mc-home/a.txt))
      hidden!(status!(repo))
      assert "a.txt" in status_paths(repo)

      assert {:ok, _} = commit(repo, %{"commitMessage" => "Gone", "filePaths" => ["a.txt"]})
      assert git!(repo, ~w(show --format= --name-status --no-renames HEAD)) == "D\ta.txt\n"
    end

    test "a merge that moves files out of them and in is concluded as it brings them", %{
      repo: repo
    } do
      File.rm_rf!(Path.join(repo, "docs"))
      git!(repo, ~w(add mc-home/settings.json))
      git!(repo, ~w(commit -q -m tracked))
      git!(repo, ~w(checkout -q -b topic))
      git!(repo, ~w(mv mc-home/settings.json moved.json))
      git!(repo, ~w(mv a.txt mc-home/a.txt))
      git!(repo, ~w(commit -q -m topic))
      git!(repo, ~w(checkout -q main))
      git!(repo, ~w(merge -q --no-ff --no-commit topic))
      git!(repo, ~w(add mc-home/access-token))

      picked = status_paths(repo)
      assert Enum.sort(picked) == ["a.txt", "moved.json"]
      assert {:ok, _} = commit(repo, %{"commitMessage" => "Merge", "filePaths" => picked})
      assert git!(repo, ~w(rev-parse HEAD^{tree})) == git!(repo, ~w(rev-parse topic^{tree}))
    end

    # Git commits a merge whole, so what the client cannot see must not stop it.
    test "a merge is concluded with the files the client was shown", %{repo: repo} do
      File.rm_rf!(Path.join(repo, "docs"))
      git!(repo, ~w(checkout -q -b topic))
      write!(repo, "b.txt", "b\n")
      git!(repo, ~w(add b.txt))
      git!(repo, ~w(commit -q -m topic))
      git!(repo, ~w(checkout -q main))
      git!(repo, ~w(merge -q --no-ff --no-commit topic))

      assert status_paths(repo) == ["b.txt"]
      assert {:ok, _} = commit(repo, %{"commitMessage" => "Merge", "filePaths" => ["b.txt"]})
      assert git!(repo, ~w(log -1 --format=%P)) |> String.split() |> length() == 2
      hidden!(git!(repo, ~w(ls-tree -r --name-only HEAD)))
    end
  end

  # git refuses a pathspec that names a path inside a submodule, an exclusion as well,
  # so a workspace with an MC directory in one had no checkpoints and no commits.
  for {shape, held_by} <- [
        submodule: "a submodule",
        gitlink: "a submodule .gitmodules does not name",
        nested: "a repository of its own, untracked"
      ] do
    describe "an MC directory in #{held_by}" do
      setup %{repo: repo, home: home, tmp_dir: dir} do
        File.rm_rf!(home)
        sub = Path.join(repo, "src/sub")
        nest!(unquote(shape), repo, sub, dir)
        home = Path.join(sub, "mc-home")
        put_env(:home, home)
        for name <- @state, do: write!(home, name, @secret <> "\n")
        %{sub: sub, home: home}
      end

      test "the repository around it is captured and restored", %{
        repo: repo,
        sub: sub,
        home: home
      } do
        write!(sub, "lib.txt", "first\n")
        assert :ok = Checkpoint.capture(repo, "refs/hal-c2/test/one")
        write!(repo, "a.txt", "changed\n")
        write!(repo, "extra.txt", "extra\n")
        write!(sub, "lib.txt", "second\n")
        write!(home, "access-token", "live\n")
        write!(home, "made/later", "live\n")
        assert :ok = Checkpoint.capture(repo, "refs/hal-c2/test/two")

        for {ref, text, lib} <- [{"one", "one\n", "first\n"}, {"two", "changed\n", "second\n"}] do
          assert :ok = Checkpoint.restore(repo, "refs/hal-c2/test/" <> ref)
          assert File.read!(Path.join(repo, "a.txt")) == text
          assert File.exists?(Path.join(repo, "extra.txt")) == (ref == "two")
          # A checkpoint takes along the submodules .gitmodules names, and no others.
          lib = if unquote(shape) == :submodule, do: lib, else: "second\n"
          assert File.read!(Path.join(sub, "lib.txt")) == lib
          assert File.read!(Path.join(home, "access-token")) == "live\n"
          assert File.read!(Path.join(home, "made/later")) == "live\n"
          assert File.read!(Path.join(home, "secrets/key")) == @secret <> "\n"

          assert git!(repo, ["ls-tree", "refs/hal-c2/test/" <> ref, "src/sub"]) =~ "160000 commit"

          if unquote(shape) == :submodule,
            do: hidden!(git!(sub, ["ls-tree", "-r", "--name-only", "refs/hal-c2/test/" <> ref]))
        end
      end

      test "everything and picked paths of the repository around it are committed", %{repo: repo} do
        assert {:ok, _} = commit(repo, %{"commitMessage" => "All"})
        docs = Enum.sort(for name <- @state, do: "docs/" <> name)
        assert Enum.filter(committed(repo), &(&1 =~ "docs/")) == docs

        # The nested repository is a submodule from its first commit on.
        write!(repo, "a.txt", "changed\n")
        write!(repo, "b.txt", "b\n")
        assert {:ok, _} = commit(repo, %{"commitMessage" => "Picked", "filePaths" => ["a.txt"]})
        assert committed(repo) == ["a.txt"]
        assert {:ok, _} = commit(repo, %{"commitMessage" => "Rest"})
        assert committed(repo) == ["b.txt"]
        assert git!(repo, ~w(ls-tree HEAD src/sub)) =~ "160000 commit"
      end

      test "its own status, diffs, commits and checkpoints leave the MC's files out", %{
        sub: sub,
        home: home
      } do
        write!(sub, "lib.txt", "edited\n")
        git!(sub, ~w(add mc-home/access-token))
        assert status_paths(sub) == ["lib.txt"]
        hidden!(status!(sub))
        project!(sub)
        assert {:ok, %{"sources" => [dirty, _]} = preview} = Review.diff_preview(%{"cwd" => sub})
        assert Enum.map(dirty["files"], & &1["path"]) == ["lib.txt"]
        hidden!(preview)

        :ok = Checkpoint.capture(sub, "refs/hal-c2/test/own")
        hidden!(git!(sub, ~w(ls-tree -r --name-only refs/hal-c2/test/own)))
        write!(home, "access-token", "live\n")
        assert :ok = Checkpoint.restore(sub, "refs/hal-c2/test/own")
        assert File.read!(Path.join(home, "access-token")) == "live\n"

        picked = ["lib.txt", "mc-home/access-token"]
        assert {:ok, _} = commit(sub, %{"commitMessage" => "Lib", "filePaths" => picked})
        assert committed(sub) == ["lib.txt"]
        write!(sub, "new.txt", "n\n")
        assert {:ok, _} = commit(sub, %{"commitMessage" => "All"})
        assert committed(sub) == ["new.txt"]
      end

      test "a worktree with it inside is not removed", %{repo: repo, tmp_dir: dir} do
        worktree = Path.join(dir, "worktree")
        git!(repo, ["worktree", "add", "-q", "-b", "topic", worktree])
        sub = Path.join(worktree, "nest/sub")
        nest!(unquote(shape), worktree, sub, Path.join(dir, "more"))
        put_env(:home, Path.join(sub, "mc-home"))
        write!(sub, "mc-home/access-token", @secret)

        input = %{"cwd" => repo, "path" => worktree, "force" => true}
        assert {:error, %{"message" => message}} = Vcs.remove_worktree(input)
        assert message =~ "holds the MC's own files"
        assert File.read!(Path.join(sub, "mc-home/access-token")) == @secret
      end
    end
  end

  # The checkpoint records a commit there, which git leaves the folder alone for.
  test "a checkpoint with a submodule where the MC's folder now is is restored", %{
    repo: repo,
    tmp_dir: dir
  } do
    nest!(:gitlink, repo, Path.join(repo, "nest"), dir)
    :ok = Checkpoint.capture(repo, "refs/hal-c2/test/one")
    File.rm_rf!(Path.join(repo, "nest"))
    put_env(:home, Path.join(repo, "nest/mc-home"))
    write!(repo, "nest/mc-home/access-token", @secret)
    write!(repo, "a.txt", "changed\n")

    assert :ok = Checkpoint.restore(repo, "refs/hal-c2/test/one")
    assert File.read!(Path.join(repo, "a.txt")) == "one\n"
    assert File.read!(Path.join(repo, "nest/mc-home/access-token")) == @secret
  end

  test "a checkpoint with files where a submodule holding the MC's now is keeps the MC's", %{
    repo: repo,
    tmp_dir: dir
  } do
    write!(repo, "nest/lib.txt", "the user's\n")
    :ok = Checkpoint.capture(repo, "refs/hal-c2/test/one")
    File.rm_rf!(Path.join(repo, "nest"))
    nest!(:gitlink, repo, Path.join(repo, "nest"), dir)
    put_env(:home, Path.join(repo, "nest/mc-home"))
    write!(repo, "nest/mc-home/access-token", @secret)

    assert :ok = Checkpoint.restore(repo, "refs/hal-c2/test/one")
    assert File.read!(Path.join(repo, "nest/lib.txt")) == "the user's\n"
    assert File.read!(Path.join(repo, "nest/mc-home/access-token")) == @secret
  end

  # A second MC, run with a scratch home inside a project (#3834). This MC knows its
  # home by the marker the other wrote there when it started.
  describe "another MC's home" do
    setup %{repo: repo, home: home, tmp_dir: dir} do
      File.rm_rf!(home)
      put_env(:home, Path.join(dir, "own"))
      other = other_home!(repo, "tools/mc-home")
      %{other: other}
    end

    test "is left out of status, the review, commits and checkpoints", %{repo: repo, other: other} do
      theirs = Enum.sort(for name <- @state, do: "docs/" <> name)
      assert status_paths(repo) == theirs
      hidden!(status!(repo))

      project!(repo)
      assert {:ok, %{"sources" => [dirty, _]} = preview} = Review.diff_preview(%{"cwd" => repo})
      assert Enum.map(dirty["files"], & &1["path"]) == theirs
      hidden!(preview)

      :ok = Checkpoint.capture(repo, "refs/hal-c2/test/one")
      hidden!(git!(repo, ~w(ls-tree -r --name-only refs/hal-c2/test/one)))
      write!(other, "access-token", "live\n")
      write!(other, "made/later", "live\n")
      write!(repo, "a.txt", "changed\n")
      write!(repo, "extra.txt", "extra\n")
      assert :ok = Checkpoint.restore(repo, "refs/hal-c2/test/one")
      assert File.read!(Path.join(repo, "a.txt")) == "one\n"
      refute File.exists?(Path.join(repo, "extra.txt"))
      assert File.read!(Path.join(other, "access-token")) == "live\n"
      assert File.read!(Path.join(other, "made/later")) == "live\n"

      assert {:ok, %{"toast" => %{"description" => told}}} =
               commit(repo, %{"commitMessage" => "All"})

      assert told == "All\nLeft out as another MC's: tools/mc-home."
      assert committed(repo) == theirs
      assert %{"hasWorkingTreeChanges" => false} = status!(repo)
    end

    test "is left out of a status whose untracked files are too many to list", %{repo: repo} do
      write!(repo, "many/" <> String.duplicate("n", 200), "n\n")
      for n <- 1..30, do: write!(repo, "many/#{String.duplicate("n", 200)}#{n}", "n\n")
      limit!(5_000)
      assert status_paths(repo) == ["docs/", "many/"]
      write!(repo, "tools/mine.txt", "mine\n")
      assert status_paths(repo) == ["docs/", "many/", "tools/"]
    end

    # Listing the untracked files again to find it would take each refresh as long.
    test "is left out of the statuses after one that was too long, without another listing", %{
      repo: repo,
      tmp_dir: dir
    } do
      start_supervised!(HalC2.Vcs.UntrackedFailures)
      for n <- 1..30, do: write!(repo, "many/#{String.duplicate("n", 200)}#{n}", "n\n")
      limit!(5_000)
      log = git_log!(dir)

      assert status_paths(repo) == ["docs/", "many/"]
      assert [_status, _markers] = listings(log)
      assert status_paths(repo) == ["docs/", "many/"]
      assert [_status, _markers] = listings(log)
    end

    # Looking for its marker takes as long as the listing that ran past the limit.
    @tag timeout: 60_000
    test "is left out of a status whose untracked files take too long to list", %{
      repo: repo,
      tmp_dir: dir
    } do
      File.rm_rf!(Path.join(repo, "tools"))
      other_home!(repo, "mc-other")
      git_log!(dir, "exec sleep 120")
      put_env(:vcs_status_limits, timeout: 3_000)
      assert status_paths(repo) == ["docs/"]
    end

    # The time-out finds no markers, and the folder around the home shows without them.
    @tag timeout: 60_000
    test "found with one failed listing is left out after the retry takes too long", %{
      repo: repo,
      tmp_dir: dir
    } do
      start_supervised!(HalC2.Vcs.UntrackedFailures)
      for n <- 1..30, do: write!(repo, "many/#{String.duplicate("n", 200)}#{n}", "n\n")
      put_env(:vcs_clock, fn -> 0 end)
      limit!(5_000)
      assert status_paths(repo) == ["docs/", "many/"]

      put_env(:vcs_clock, fn -> 60_000 end)
      put_env(:vcs_status_limits, max_bytes: 5_000, timeout: 3_000)
      log = git_log!(dir, "exec sleep 120")
      assert status_paths(repo) == ["docs/", "many/"]
      assert [_status] = listings(log)
    end

    # Git tracks nothing in it, whatever became of the files beside it.
    test "is in no diff of the tracked files, which lists no untracked ones", %{
      repo: repo,
      tmp_dir: dir
    } do
      project!(repo)
      names = ~w(edited staged gone unstaged moved)
      for name <- names, do: write!(repo, "tools/#{name}", name)
      git!(repo, ["add" | Enum.map(names, &"tools/#{&1}")])
      git!(repo, ~w(commit -q -m tools))
      git!(repo, ~w(checkout -q -b topic))
      write!(repo, "tools/branch", "branch")
      git!(repo, ~w(add tools/branch))
      git!(repo, ~w(commit -q -m branch))

      write!(repo, "tools/edited", "again")
      write!(repo, "tools/staged", "again")
      write!(repo, "tools/added", "added")
      git!(repo, ~w(add tools/staged tools/added))
      git!(repo, ~w(rm -q tools/gone))
      git!(repo, ~w(rm -q --cached tools/unstaged))
      git!(repo, ~w(mv tools/moved tools/renamed))
      log = git_log!(dir)

      assert {:ok, %{"sources" => [dirty, branch]} = preview} =
               Review.diff_preview(%{"cwd" => repo, "trackedOnly" => true})

      assert Enum.map(dirty["files"], & &1["path"]) ==
               for(name <- ~w(added edited gone renamed staged unstaged), do: "tools/" <> name)

      assert Enum.map(branch["files"], & &1["path"]) == ["tools/branch"]
      hidden!(preview)
      assert listings(log) == []

      # The complete read lists them once, and none of them for a file it is asked for.
      assert {:ok, %{"sources" => [dirty, _]} = preview} = Review.diff_preview(%{"cwd" => repo})
      assert "docs/access-token" in Enum.map(dirty["files"], & &1["path"])
      hidden!(preview)
      assert [_listing] = listings(log)

      file = %{"path" => "tools/mc-home/access-token", "sourceKind" => "working-tree"}

      assert {:ok, %{"sources" => [%{"files" => [], "diff" => ""}, _]}} =
               Review.diff_preview(%{"cwd" => repo, "file" => file})

      # Opening one file looks for markers in the folders it is in, and lists nothing else.
      assert [_listing, one] = listings(log)
      assert [_, asked] = String.split(one, " -- ")

      assert asked |> String.split(" ") |> Enum.reject(&(&1 =~ "exclude")) == [
               ":(top,literal)tools/mc-home/access-token",
               ":(top,literal)tools/.hal-c2-mc",
               ":(top,literal)tools/mc-home/.hal-c2-mc"
             ]
    end

    # Its files staged by hand are git's from then on, and show as they did.
    test "with a file git was given shows it in a diff of the tracked files", %{repo: repo} do
      project!(repo)
      git!(repo, ~w(add -f tools/mc-home/settings.json))
      input = %{"cwd" => repo, "trackedOnly" => true}
      assert {:ok, %{"sources" => [dirty, _]}} = Review.diff_preview(input)
      assert Enum.map(dirty["files"], & &1["path"]) == ["tools/mc-home/settings.json"]
    end

    test "counts from a folder of the repository, beside it or not", %{repo: repo} do
      hidden!(status!(Path.join(repo, "docs")))
      write!(repo, "tools/mine.txt", "mine\n")
      tools = Path.join(repo, "tools")
      assert "tools/mine.txt" in status_paths(tools)
      hidden!(status!(tools))
      :ok = Checkpoint.capture(tools, "refs/hal-c2/test/one")
      hidden!(git!(repo, ~w(ls-tree -r --name-only refs/hal-c2/test/one)))
    end

    test "before the first commit is left out too", %{tmp_dir: dir} do
      young = Path.join(dir, "young")
      git!(dir, ["init", "-q", "-b", "main", young])
      write!(young, "a.txt", "a\n")
      other_home!(young, "mc-home")
      assert status_paths(young) == ["a.txt"]
      assert %{held: [":(top,literal)mc-home"]} = Workspace.git_scope(young)
      git!(young, ~w(add mc-home/access-token))
      assert Workspace.git_scope(young).held == []
    end

    test "with a name git would read as a pattern is left out alone", %{repo: repo} do
      odd = ~S(o*d [x] \!? home)
      other_home!(repo, odd)
      write!(repo, "odd x home/mine.txt", "mine\n")
      paths = status_paths(repo)
      assert "odd x home/mine.txt" in paths
      refute Enum.any?(paths, &String.starts_with?(&1, odd))

      :ok = Checkpoint.capture(repo, "refs/hal-c2/test/one")
      File.rm_rf!(Path.join(repo, "odd x home"))
      assert :ok = Checkpoint.restore(repo, "refs/hal-c2/test/one")
      assert File.exists?(Path.join(repo, "odd x home/mine.txt"))
      assert File.read!(Path.join([repo, odd, "access-token"])) == @secret <> "\n"
    end

    test "with a name that breaks the line is told on one", %{repo: repo} do
      other_home!(repo, "a\nb")

      assert {:ok, %{"toast" => %{"description" => told}}} =
               commit(repo, %{"commitMessage" => "All"})

      assert told == "All\nLeft out as another MC's: a\uFFFDb, tools/mc-home."
    end

    # No git command can be given its name, so only the guard can keep it.
    test "with a name that is no text hides nothing, and stays closed", %{repo: repo} do
      odd = other_home!(repo, "bad" <> <<255>>)
      assert Workspace.git_scope(repo).held == [":(top,literal)tools/mc-home"]
      assert Workspace.mc_protected?(Path.join(odd, "access-token"))
      assert %{"hasWorkingTreeChanges" => true} = status!(repo)
      assert {:ok, _} = commit(repo, %{"commitMessage" => "All"})
      hidden!(git!(repo, ~w(show --name-only)))
    end

    test "a commit of picked files says nothing of it", %{repo: repo} do
      input = %{"commitMessage" => "One", "filePaths" => ["docs/access-token"]}
      assert {:ok, %{"toast" => %{"description" => "One"}}} = commit(repo, input)
      assert committed(repo) == ["docs/access-token"]
      hidden!(status!(repo))
    end

    test "in a worktree keeps the worktree from being removed", %{repo: repo, tmp_dir: dir} do
      worktree = Path.join(dir, "worktree")
      git!(repo, ["worktree", "add", "-q", "-b", "topic", worktree])
      home = other_home!(worktree, "scratch")
      input = %{"cwd" => repo, "path" => worktree, "force" => true}
      assert {:error, %{"message" => message}} = Vcs.remove_worktree(input)
      assert message =~ "holds the files of another MC in 'scratch' and is kept"
      File.rm_rf!(home)
      assert {:ok, _} = Vcs.remove_worktree(input)
    end

    # The checkpoint is from before the other MC marked its home.
    test "a checkpoint with files of it is not restored over it, and says why", %{
      repo: repo,
      other: other
    } do
      File.rm!(Path.join(other, @marker))
      :ok = Checkpoint.capture(repo, "refs/hal-c2/test/one")
      mark!(other)
      write!(other, "access-token", "live\n")
      write!(repo, "a.txt", "changed\n")

      assert {:error, {1, message}} = Checkpoint.restore(repo, "refs/hal-c2/test/one")
      assert message =~ "has files in tools/mc-home, which is marked as another MC's folder"
      assert message =~ "remove tools/mc-home/.hal-c2-mc"
      assert File.read!(Path.join(repo, "a.txt")) == "changed\n"
      assert File.read!(Path.join(other, "access-token")) == "live\n"

      File.rm!(Path.join(other, @marker))
      assert :ok = Checkpoint.restore(repo, "refs/hal-c2/test/one")
      assert File.read!(Path.join(other, "access-token")) == @secret <> "\n"
    end

    # Ignored when the turn began, not by the `.gitignore` the restore brings back.
    test "a home the restored .gitignore no longer ignores is not cleaned away", %{
      repo: repo,
      other: other
    } do
      :ok = Checkpoint.capture(repo, "refs/hal-c2/test/one")
      write!(repo, ".gitignore", "/tools/\n")
      assert :ok = Checkpoint.restore(repo, "refs/hal-c2/test/one")
      refute File.exists?(Path.join(repo, ".gitignore"))
      assert File.read!(Path.join(other, "access-token")) == @secret <> "\n"
    end

    test "clients may not read, list or search it", %{repo: repo, other: other} do
      assert Workspace.mc_protected?(other)
      assert Workspace.mc_protected?(Path.join(other, "settings.json"))
      assert Workspace.mc_protected?(Path.join(other, "not/there/yet"))
      assert Workspace.mc_credential?(Path.join(other, "secrets/key"))
      refute Workspace.mc_credential?(Path.join(other, "settings.json"))
      refute Workspace.mc_protected?(Path.join(repo, "tools"))
      refute Workspace.mc_protected?(Path.join(repo, "docs/access-token"))

      check = Workspace.mc_protected_check([other, Path.join(repo, "docs")])
      assert check.(other)
      refute check.(Path.join(repo, "docs"))

      File.ln_s!(other, Path.join(repo, "docs/link"))
      assert Workspace.mc_protected?(Path.join(repo, "docs/link/access-token"))
    end

    test "no file call answers with it, whatever way it is asked for", %{repo: repo, other: other} do
      start_supervised!({Task.Supervisor, name: HalC2.TaskSupervisor})
      start_supervised!(Workspace)
      project!(repo)
      File.ln_s!("../tools/mc-home/access-token", Path.join(repo, "docs/link"))
      write!(repo, ".gitignore", "*.sqlite\n")
      tools = Path.join(repo, "tools")

      for {cwd, path} <- [
            {repo, "tools/mc-home/access-token"},
            {repo, "docs/link"},
            {tools, "mc-home/settings.json"},
            {tools, Path.join(other, "secrets/key")},
            {other, "access-token"}
          ] do
        input = %{"cwd" => cwd, "relativePath" => path}
        assert {:error, %{"_tag" => "ProjectReadFileError"}} = Workspace.read_file(input)

        assert {:error, %{"_tag" => "ProjectWriteFileError"}} =
                 Workspace.write_file(Map.put(input, "contents", "x"))
      end

      assert File.read!(Path.join(other, "access-token")) == @secret <> "\n"
      assert {:error, _} = Workspace.list_entries(%{"cwd" => other})

      listed = fn {:ok, %{"entries" => entries}} -> Enum.map(entries, & &1["path"]) end
      all = listed.(Workspace.list_entries(%{"cwd" => repo}))
      assert "docs/access-token" in all
      hidden!(all)
      refute "docs/link" in all
      assert listed.(Workspace.list_entries(%{"cwd" => repo, "directoryPath" => "tools"})) == []
      search = %{"cwd" => repo, "query" => "access-token", "limit" => 50}
      assert listed.(Workspace.search_entries(search)) == ["docs/access-token"]

      assert {:ok, %{"files" => [%{"path" => "docs/hal-c2.sqlite"}]}} =
               Workspace.list_ignored_files(%{"cwd" => repo})

      hidden!(elem(Workspace.search_contents(%{"cwd" => repo, "query" => "mc-master"}), 1))
      assert {:error, _} = Workspace.search_contents(%{"cwd" => other, "query" => "mc-master"})
    end

    # The marker is believed inside a repository, where git says that it tracks nothing
    # there. Anywhere else a planted one would hide the user's files from them.
    test "a marked folder outside every repository stays readable" do
      # `:tmp_dir` is inside this checkout's own repository.
      outside =
        Path.join(System.tmp_dir!(), "hal-c2-no-repo-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf!(outside) end)
      plain = other_home!(outside, "mc-home")

      {around, status} =
        System.cmd("git", ~w(rev-parse --show-toplevel), cd: outside, stderr_to_stdout: true)

      assert status != 0,
             "this test needs a TMPDIR outside every repository: #{outside} is in #{around}"

      refute Workspace.mc_protected?(plain)
      refute Workspace.mc_protected?(Path.join(plain, "settings.json"))
      refute Workspace.mc_protected_check([plain]).(plain)

      start_supervised!({Task.Supervisor, name: HalC2.TaskSupervisor})
      start_supervised!(Workspace)
      project!(outside)
      input = %{"cwd" => outside, "relativePath" => "mc-home/settings.json"}
      assert {:ok, %{"contents" => @secret <> "\n"}} = Workspace.read_file(input)
    end

    # What this MC's own rule leaves open, another's does: threads' worktrees, and a
    # project registered inside it, all but the credentials.
    test "worktrees and a registered project inside it stay open", %{repo: repo, other: other} do
      write!(other, "worktrees/shop/topic/a.txt", "a\n")
      refute Workspace.mc_protected?(Path.join(other, "worktrees/shop/topic/a.txt"))

      project = Path.join(other, "shell/mine")
      write!(project, "shell.qml", "Item {}\n")
      write!(other, "shell/theirs", @secret)
      project!(project)
      refute Workspace.mc_protected?(Path.join(project, "shell.qml"))
      assert Workspace.mc_protected?(Path.join(other, "shell/theirs"))

      # Its files are the user's in git too, without what is beside it.
      paths = status_paths(project)
      assert "tools/mc-home/shell/mine/shell.qml" in paths
      refute Enum.any?(paths, &(&1 =~ ~r{mc-home/(?!shell/mine/)}))
      refute JSON.encode!(status!(project)) =~ @secret
      # From outside the home it is all the other MC's.
      hidden!(status!(repo))
    end
  end

  # Anyone who can write a file can write a marker: an agent, or whoever made the
  # repository. None of them may hide what the user is to review.
  describe "a marker someone planted" do
    setup %{home: home, repo: repo, tmp_dir: dir} do
      File.rm_rf!(home)
      File.rm_rf!(Path.join(repo, "docs"))
      put_env(:home, Path.join(dir, "own"))
      write!(repo, "src/app.txt", "one\n")
      commit!(repo, "app")
      :ok
    end

    test "among tracked files hides nothing", %{repo: repo} do
      mark!(Path.join(repo, "src"))
      write!(repo, "src/app.txt", "two\n")
      write!(repo, "src/new.txt", "new\n")
      shown!(repo, ["src/.hal-c2-mc", "src/app.txt", "src/new.txt"])
      refute Workspace.mc_protected?(Path.join(repo, "src/app.txt"))
    end

    test "that git tracks hides nothing", %{repo: repo} do
      mark!(Path.join(repo, "lib"))
      commit!(repo, "a cloned repository brings one")
      write!(repo, "lib/new.txt", "new\n")
      shown!(repo, ["lib/new.txt"])
      refute Workspace.mc_protected?(Path.join(repo, "lib/new.txt"))
    end

    test "that is staged hides nothing", %{repo: repo} do
      mark!(Path.join(repo, "lib"))
      write!(repo, "lib/new.txt", "new\n")
      git!(repo, ~w(add -f lib/.hal-c2-mc))
      shown!(repo, ["lib/.hal-c2-mc", "lib/new.txt"])
    end

    test "above tracked files hides nothing", %{repo: repo} do
      write!(repo, "deep/er/mine.txt", "mine\n")
      commit!(repo, "deeper")
      mark!(Path.join(repo, "deep"))
      write!(repo, "deep/new.txt", "new\n")
      shown!(repo, ["deep/.hal-c2-mc", "deep/new.txt"])
    end

    # HEAD still has the files, so what became of them is the user's to see.
    test "in a folder taken out of the index hides no deletion", %{repo: repo} do
      git!(repo, ~w(rm -q -r --cached src))
      mark!(Path.join(repo, "src"))
      assert "src/app.txt" in status_paths(repo)
      git!(repo, ~w(add -A))
      git!(repo, ~w(rm -q -r --cached src))
      File.rm!(Path.join(repo, "src/app.txt"))
      assert "src/app.txt" in status_paths(repo)
    end

    test "at the repository's top hides nothing", %{repo: repo} do
      mark!(repo)
      write!(repo, "new.txt", "new\n")
      shown!(repo, [".hal-c2-mc", "new.txt"])
      refute Workspace.mc_protected?(Path.join(repo, "new.txt"))
    end

    test "above the folder someone works in hides nothing there", %{repo: repo} do
      work = Path.join(repo, "work/here")
      write!(work, "new.txt", "new\n")
      mark!(Path.join(repo, "work"))
      assert "work/here/new.txt" in status_paths(work)
      :ok = Checkpoint.capture(work, "refs/hal-c2/test/one")
      assert git!(repo, ~w(ls-tree -r --name-only refs/hal-c2/test/one)) =~ "work/here/new.txt"
    end

    test "at the top of a repository inside hides nothing of that one", %{repo: repo} do
      inner = Path.join(repo, "inner")
      repository!(inner)
      mark!(inner)
      write!(inner, "new.txt", "new\n")
      assert "inner/" in status_paths(repo)
      assert "new.txt" in status_paths(inner)
      refute Workspace.mc_protected?(Path.join(inner, "new.txt"))
    end

    test "that is no file with the marker's line hides nothing", %{repo: repo} do
      write!(repo, "wrong/#{@marker}", "This folder belongs to someone.\n")
      write!(repo, "empty/#{@marker}", "")
      write!(repo, "dir/#{@marker}/x", "x\n")
      File.mkdir_p!(Path.join(repo, "link"))
      mark!(Path.join(repo, "away"))
      File.ln_s!("../away/#{@marker}", Path.join(repo, "link/#{@marker}"))
      # Reading it would never end.
      File.mkdir_p!(Path.join(repo, "pipe"))
      {_, 0} = System.cmd("mkfifo", [Path.join(repo, "pipe/#{@marker}")])

      for folder <- ~w(wrong empty dir link pipe), do: write!(repo, folder <> "/new.txt", "new\n")

      paths = status_paths(repo)
      for folder <- ~w(wrong empty dir link pipe), do: assert("#{folder}/new.txt" in paths)
      refute "away/#{@marker}" in paths
      refute Workspace.mc_protected?(Path.join(repo, "pipe/new.txt"))
    end

    # Each adds pathspecs to every git run there, and a command has room for only so many.
    test "in more folders than anyone runs MCs hides none of them", %{repo: repo} do
      for n <- 1..65, do: mark!(Path.join(repo, "h#{n}"))
      assert length(status_paths(repo)) == 65
      assert Workspace.git_scope(repo).held == []
      File.rm!(Path.join(repo, "h65/#{@marker}"))
      assert status_paths(repo) == []
    end

    # Neither side of these diffs is the working tree, so the marker says nothing of them.
    test "where committed files were hides their deletion from no diff", %{repo: repo} do
      project!(repo)
      git!(repo, ~w(checkout -q -b topic))
      :ok = Checkpoint.capture(repo, "refs/hal-c2/test/one")
      git!(repo, ~w(rm -q -r src))
      git!(repo, ~w(commit -q -m gone))
      mark!(Path.join(repo, "src"))
      write!(repo, "src/app.txt", "hidden\n")

      assert {:ok, %{"sources" => [_, branch]}} = Review.diff_preview(%{"cwd" => repo})
      assert Enum.map(branch["files"], & &1["path"]) == ["src/app.txt"]
      assert %{"deletions" => 1} = status!(repo)["branchChanges"]

      :ok = Checkpoint.capture(repo, "refs/hal-c2/test/two")

      checkpoint = fn n, ref ->
        %{
          "id" => Checkpoint.checkpoint_id("s", n),
          "scopeId" => "s",
          "runId" => "run-#{n}",
          "appRunOrdinal" => n,
          "ordinalWithinScope" => n,
          "status" => "ready",
          "ref" => ref
        }
      end

      state = %HalC2.StreamState{
        entities: %{
          "run" => Map.new(["run-0", "run-1"], &{&1, %{"id" => &1, "status" => "completed"}}),
          "checkpoint" =>
            Map.new(
              [
                checkpoint.(0, "refs/hal-c2/test/one"),
                checkpoint.(1, "refs/hal-c2/test/two")
              ],
              &{&1["id"], &1}
            ),
          "checkpoint-scope" => %{
            "s" => Checkpoint.scope("t", "run-1", "n", "pt", repo, "2026-01-01T00:00:00Z")
          }
        }
      }

      assert {:ok, %{"diff" => diff}} = Checkpoint.turn_diff(state, "t", 1, 2)
      assert diff =~ "-one"
    end
  end

  # #3841: the MC's files show the submodule as changed, and nothing in it can be committed.
  describe "a submodule whose only change is the MC's own files" do
    setup %{repo: repo, home: home, tmp_dir: dir} do
      File.rm_rf!(home)
      File.rm_rf!(Path.join(repo, "docs"))
      sub = Path.join(repo, "src/sub")
      nest!(:submodule, repo, sub, dir)
      put_env(:home, Path.join(sub, "mc-home"))
      for name <- @state, do: write!(sub, "mc-home/" <> name, @secret <> "\n")
      %{sub: sub}
    end

    test "is unchanged in the repository around it", %{repo: repo} do
      assert %{"hasWorkingTreeChanges" => false, "workingTree" => %{"files" => []}} =
               status!(repo)

      assert %{"insertions" => 0, "deletions" => 0} = status!(repo)["branchChanges"]

      project!(repo)
      assert {:ok, %{"sources" => [dirty, _]}} = Review.diff_preview(%{"cwd" => repo})
      assert %{"files" => [], "diff" => ""} = dirty

      assert {:ok, %{"commit" => %{"status" => "skipped_no_changes"}}} =
               commit(repo, %{"commitMessage" => "Nothing"})

      write!(repo, "a.txt", "two\n")
      assert status_paths(repo) == ["a.txt"]
      assert {:ok, %{"sources" => [dirty, _]}} = Review.diff_preview(%{"cwd" => repo})
      assert Enum.map(dirty["files"], & &1["path"]) == ["a.txt"]
    end

    test "is unchanged when the files are another MC's", %{repo: repo, sub: sub, tmp_dir: dir} do
      put_env(:home, Path.join(dir, "own"))
      assert status_paths(repo) == ["src/sub"]
      mark!(Path.join(sub, "mc-home"))
      assert status_paths(repo) == []
      # A marker in a folder of the submodule's own files changes nothing.
      mark!(sub)
      assert status_paths(repo) == ["src/sub"]
    end

    test "is unchanged with the files in a submodule of its own", %{repo: repo, tmp_dir: dir} do
      outer = Path.join(dir, "outer")
      repository!(outer)
      git!(outer, ~w(-c protocol.file.allow=always submodule add -q) ++ [repo, "mid"])
      git!(outer, ~w(-c protocol.file.allow=always submodule update -q --init --recursive))
      git!(outer, ~w(commit -q -m mid))
      put_env(:home, Path.join(outer, "mid/src/sub/mc-home"))
      write!(outer, "mid/src/sub/mc-home/access-token", @secret)
      assert git!(outer, ~w(status --porcelain)) =~ "mid"
      assert status_paths(outer) == []
      write!(outer, "mid/src/sub/lib.txt", "changed\n")
      assert status_paths(outer) == ["mid"]
    end

    # Its untracked files can take as long to list as the repository's around it.
    test "is left out of a diff of the tracked files, which lists none of its untracked ones", %{
      repo: repo,
      sub: sub,
      tmp_dir: dir
    } do
      project!(repo)
      git!(sub, ~w(add -f mc-home/settings.json))
      git!(sub, ~w(commit -q -m settings))
      git!(repo, ~w(add src/sub))
      git!(repo, ~w(commit -q -m settings))
      write!(sub, "mc-home/settings.json", "changed\n")
      log = git_log!(dir)
      input = %{"cwd" => repo, "trackedOnly" => true}
      paths = fn sources -> Enum.map(hd(sources)["files"], & &1["path"]) end

      assert {:ok, %{"sources" => sources}} = Review.diff_preview(input)
      assert paths.(sources) == []
      write!(sub, "lib.txt", "changed\n")
      assert {:ok, %{"sources" => sources}} = Review.diff_preview(input)
      assert paths.(sources) == ["src/sub"]

      # With this MC's directory elsewhere there is nothing of it to tell apart.
      put_env(:home, Path.join(dir, "own"))
      assert {:ok, %{"sources" => sources}} = Review.diff_preview(input)
      assert paths.(sources) == ["src/sub"]
      assert listings(log) == []
    end

    test "shows with the user's own changes, or another commit", %{repo: repo, sub: sub} do
      write!(sub, "new.txt", "new\n")
      assert status_paths(repo) == ["src/sub"]
      File.rm!(Path.join(sub, "new.txt"))
      assert status_paths(repo) == []

      write!(sub, "lib.txt", "changed\n")
      assert status_paths(repo) == ["src/sub"]
      git!(sub, ~w(checkout -q lib.txt))
      assert status_paths(repo) == []

      git!(sub, ~w(commit -q --allow-empty -m next))
      assert status_paths(repo) == ["src/sub"]
      project!(repo)
      assert {:ok, %{"sources" => [dirty, _]}} = Review.diff_preview(%{"cwd" => repo})
      assert Enum.map(dirty["files"], & &1["path"]) == ["src/sub"]

      git!(repo, ~w(add src/sub))
      assert status_paths(repo) == ["src/sub"]
      assert {:ok, _} = commit(repo, %{"commitMessage" => "Next"})
      assert committed(repo) == ["src/sub"]
      assert %{"hasWorkingTreeChanges" => false} = status!(repo)
    end

    test "counts in the branch's totals when the branch moved it", %{repo: repo, sub: sub} do
      git!(repo, ~w(checkout -q -b topic))
      git!(sub, ~w(commit -q --allow-empty -m next))
      git!(repo, ~w(commit -q -a -m next))
      assert %{"hasWorkingTreeChanges" => false, "branchChanges" => totals} = status!(repo)
      assert %{"baseRef" => "main", "insertions" => 1, "deletions" => 1} = totals
    end

    test "does not keep picked files from being all there is", %{repo: repo} do
      write!(repo, "a.txt", "two\n")
      input = %{"commitMessage" => "One", "filePaths" => ["a.txt"]}
      assert {:ok, _} = commit(repo, input)
      assert committed(repo) == ["a.txt"]
    end

    test "is the same in checkpoints before and after the files", %{repo: repo, home: home} do
      sub = Path.join(repo, "src/sub")
      File.rm_rf!(home)
      File.rm_rf!(Path.join(sub, "mc-home"))
      :ok = Checkpoint.capture(repo, "refs/hal-c2/test/one")
      write!(sub, "mc-home/access-token", @secret)
      :ok = Checkpoint.capture(repo, "refs/hal-c2/test/two")
      assert git!(repo, ~w(diff refs/hal-c2/test/one refs/hal-c2/test/two)) == ""
      assert :ok = Checkpoint.restore(repo, "refs/hal-c2/test/one")
      assert File.read!(Path.join(sub, "mc-home/access-token")) == @secret
    end
  end

  describe "a repository that holds no MC directory" do
    test "is asked as before, one inside an MC directory included", %{repo: repo, tmp_dir: dir} do
      none = %{all: [], exclude: [], held: [], clean: []}
      plain = Path.join(dir, "plain")
      git!(dir, ["init", "-q", plain])
      assert Workspace.git_scope(plain) == none

      worktree = Path.join(repo, "mc-home/worktrees/repo/topic")
      git!(repo, ["worktree", "add", "-q", "-b", "topic", worktree])
      write!(worktree, "new.txt", "n\n")
      assert Workspace.git_scope(worktree) == none
      assert status_paths(worktree) == ["new.txt"]
      # The repository around it does not offer the worktree as a change of its own.
      hidden!(status!(repo))
    end
  end

  test "a project inside an MC directory of its repository has its own files alone", %{
    repo: repo,
    home: home
  } do
    project = Path.join(home, "shell/mine")
    write!(home, "shell/mine/shell.qml", "Item {}\n")
    write!(home, "shell/theirs", @secret)
    git!(repo, ~w(add mc-home/access-token))
    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p2",
        "workspaceRoot" => project
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{"p2", _}]}}, 1_000
    assert status_paths(project) == ["mc-home/shell/mine/shell.qml"]
    hidden!(status!(repo))

    assert {:ok, %{"sources" => [dirty, _]}} = Review.diff_preview(%{"cwd" => project})
    assert Enum.map(dirty["files"], & &1["path"]) == ["mc-home/shell/mine/shell.qml"]

    :ok = Checkpoint.capture(project, "refs/hal-c2/test/one")
    stored = git!(repo, ~w(ls-tree -r --name-only refs/hal-c2/test/one))
    assert stored == "a.txt\nmc-home/shell/mine/shell.qml\n"

    write!(project, "shell.qml", "Text {}\n")
    assert :ok = Checkpoint.restore(project, "refs/hal-c2/test/one")
    assert File.read!(Path.join(project, "shell.qml")) == "Item {}\n"
    assert File.read!(Path.join(home, "shell/theirs")) == @secret

    assert {:ok, _} = commit(project, %{"commitMessage" => "Shell"})
    assert committed(repo) == ["mc-home/shell/mine/shell.qml"]
  end

  # `~/.config/hal-c2` kept as a link, as a dotfiles manager makes it.
  test "a link the MC reaches its directories through is left alone", %{
    repo: repo,
    home: home,
    tmp_dir: dir
  } do
    away = Path.join(dir, "away")
    File.rename!(home, away)
    File.ln_s!(away, home)

    refute "mc-home" in status_paths(repo)
    :ok = Checkpoint.capture(repo, "refs/hal-c2/test/one")
    assert :ok = Checkpoint.restore(repo, "refs/hal-c2/test/one")
    assert File.read!(Path.join(home, "access-token")) == @secret <> "\n"
    refute git!(repo, ~w(ls-tree -r --name-only refs/hal-c2/test/one)) =~ "mc-home"
  end

  test "a worktree holding an MC directory is not removed", %{repo: repo, tmp_dir: dir} do
    worktree = Path.join(dir, "worktree")
    git!(repo, ["worktree", "add", "-q", "-b", "topic", worktree])
    put_env(:home, Path.join(worktree, "mc-home"))
    write!(worktree, "mc-home/access-token", @secret)

    input = %{"cwd" => repo, "path" => worktree, "force" => true}
    assert {:error, %{"message" => message}} = Vcs.remove_worktree(input)
    assert message =~ "holds the MC's own files"
    assert File.read!(Path.join(worktree, "mc-home/access-token")) == @secret
  end

  # Logs every git the MC runs; those that list all untracked files do `listing` first.
  defp git_log!(dir, listing \\ ":") do
    script = Path.join(dir, "logged-git")

    File.write!(script, """
    #!/bin/sh
    echo "$*" >> "$0.log"
    case " $* " in *" --untracked-files=all "*|*" --others "*) #{listing};; esac
    exec #{System.find_executable("git")} "$@"
    """)

    File.chmod!(script, 0o755)
    put_env(:git_command, script)
    script <> ".log"
  end

  defp listings(log) do
    log
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.filter(&(&1 =~ ~r/ --others | --untracked-files=all /))
  end

  # A home as another MC keeps it, marked as that MC marks it.
  defp other_home!(repo, name) do
    other = Path.join(repo, name)
    for file <- @state, do: write!(other, file, @secret <> "\n")
    mark!(other)
    other
  end

  # `paths` are what the user is shown of the repository, and what a commit takes.
  defp shown!(repo, paths) do
    assert status_paths(repo) == paths
    assert Workspace.git_scope(repo).held == []
    :ok = Checkpoint.capture(repo, "refs/hal-c2/test/planted")
    stored = git!(repo, ~w(ls-tree -r --name-only refs/hal-c2/test/planted))
    for path <- paths, do: assert(path in String.split(stored, "\n"))
    assert {:ok, _} = commit(repo, %{"commitMessage" => "All"})
    assert committed(repo) == paths
  end

  defp limit!(bytes), do: put_env(:vcs_status_limits, max_bytes: bytes)

  defp mark!(dir), do: write!(dir, @marker, "This folder belongs to a HAL-C2 MC.\n")

  # A repository of its own at `sub`, inside `repo`: recorded in its last commit, as a
  # submodule or as no more than a gitlink, or not tracked there at all.
  defp nest!(:submodule, repo, sub, dir) do
    source = Path.join(dir, "source")
    repository!(source)
    name = Path.relative_to(sub, repo)
    git!(repo, ~w(-c protocol.file.allow=always submodule add -q) ++ [source, name])

    for {key, value} <- [{"user.name", "t"}, {"user.email", "t@t"}],
        do: git!(sub, ["config", key, value])

    git!(repo, ~w(commit -q -m submodule))
  end

  defp nest!(:gitlink, repo, sub, _dir) do
    repository!(sub)
    git!(repo, ["add", Path.relative_to(sub, repo)])
    git!(repo, ~w(commit -q -m gitlink))
  end

  defp nest!(:nested, _repo, sub, _dir), do: repository!(sub)

  defp repository!(path) do
    File.mkdir_p!(path)
    git!(path, ~w(init -q -b main))
    git!(path, ~w(config user.name t))
    git!(path, ~w(config user.email t@t))
    write!(path, "lib.txt", "lib\n")
    commit!(path, "lib")
  end

  defp project!(root) do
    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "workspaceRoot" => root
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", _}]}}, 1_000
    :ok
  end

  defp status!(cwd), do: Vcs.local_status(cwd)
  defp status_paths(cwd), do: Enum.map(status!(cwd)["workingTree"]["files"], & &1["path"])

  defp commit(repo, input),
    do:
      GitActions.run(
        Map.merge(%{"cwd" => repo, "action" => "commit", "actionId" => "a1"}, input),
        fn _event -> :ok end
      )

  defp committed(repo) do
    repo
    |> git!(~w(diff-tree --root --no-commit-id --name-only -r HEAD))
    |> String.split("\n", trim: true)
  end

  defp turn_diff(repo, scope, checkpoint) do
    state = %HalC2.StreamState{
      entities: %{
        "run" => %{"run-1" => %{"id" => "run-1", "status" => "completed"}},
        "checkpoint" => %{checkpoint["id"] => checkpoint},
        "checkpoint-scope" => %{
          scope => Checkpoint.scope("t", "run-1", "n", "pt", repo, "2026-01-01T00:00:00Z")
        }
      }
    }

    Checkpoint.turn_diff(state, "t", 0, 1)
  end

  # Neither the name of a state file nor what one holds is anywhere in `answer`, which
  # may name the checkout the tests run in, itself called something like `fix-mc-home`.
  defp hidden!(answer) do
    text = if is_binary(answer), do: answer, else: JSON.encode!(answer)
    refute text =~ ~r{(?<![\w-])mc-home/}
    refute text =~ @secret
  end

  defp put_env(key, value), do: HalC2.Test.Mc.World.put_app_env(key, value)

  defp write!(root, name, text) do
    path = Path.join(root, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp commit!(repo, message) do
    git!(repo, ~w(add -A))
    git!(repo, ["commit", "-q", "-m", message])
  end

  defp git!(cwd, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
    {out, 0} = System.cmd("git", args, cd: cwd, env: env, stderr_to_stdout: true)
    out
  end
end
