defmodule HalC2.McStateInRepositoryTest do
  # An MC whose directories sit inside a project's repository: nothing git is asked
  # there names those files, commits them, stores them or writes over them.
  use ExUnit.Case, async: false

  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.{Checkpoint, GitActions, Review, Vcs, Workspace}

  @moduletag :tmp_dir
  @secret "mc-master-secret"
  @state ~w(access-token secrets/key hal-c2.sqlite settings.json)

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

  # Neither the name of a state file nor what one holds is anywhere in `answer`.
  defp hidden!(answer) do
    text = if is_binary(answer), do: answer, else: JSON.encode!(answer)
    refute text =~ "mc-home/"
    refute text =~ @secret
  end

  defp put_env(key, value) do
    previous = Application.get_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)
    on_exit(fn -> Application.put_env(:hal_c2, key, previous) end)
  end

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
    {out, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)
    out
  end
end
