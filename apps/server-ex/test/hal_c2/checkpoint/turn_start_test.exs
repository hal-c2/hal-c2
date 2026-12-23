defmodule HalC2.Checkpoint.TurnStartTest do
  # What a turn's list of files and its diff leave out, on a real checkout with a remote:
  # `turn!/2` plays one turn and says what both of them show.
  use ExUnit.Case, async: true

  alias HalC2.Checkpoint

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    remote = Path.join(tmp, "remote.git")
    dir = Path.join(tmp, "shop")
    theirs = Path.join(tmp, "theirs")
    git!(tmp, ["init", "-q", "--bare", "-b", "main", remote])
    git!(tmp, ["init", "-q", "-b", "main", dir])
    identify(dir)
    git!(dir, ["remote", "add", "origin", remote])
    commit!(dir, %{"cart.ts" => "cart\n", "tax.ts" => "tax\n", "old/a.ts" => "a\n"})
    git!(dir, ~w(push -q -u origin main))
    git!(tmp, ["clone", "-q", remote, theirs])
    identify(theirs)
    %{dir: dir, theirs: theirs, tmp: tmp}
  end

  describe "what git brought in is left out:" do
    test "a pull that fast-forwards", %{dir: dir, theirs: theirs} do
      upstream!(theirs, %{"up.ts" => "up\n", "cart.ts" => "theirs\n"})
      assert turn!(dir, fn -> git!(dir, ~w(pull -q)) end) == []
    end

    test "a pull beside the agent's own edit", %{dir: dir, theirs: theirs} do
      upstream!(theirs, %{"up.ts" => "up\n"})

      assert turn!(dir, fn ->
               git!(dir, ~w(pull -q))
               write!(dir, %{"cart.ts" => "edited\n"})
             end) == ["cart.ts"]
    end

    test "a merge with no conflict, its commit made by the agent", %{dir: dir, theirs: theirs} do
      upstream!(theirs, %{"up.ts" => "up\n"})

      assert turn!(dir, fn ->
               commit!(dir, %{"cart.ts" => "mine\n"})
               git!(dir, ~w(fetch -q))
               git!(dir, ~w(merge -q --no-edit origin/main))
             end) == ["cart.ts"]
    end

    test "a pull that rebases the agent's commit", %{dir: dir, theirs: theirs} do
      upstream!(theirs, %{"up.ts" => "up\n"})

      assert turn!(dir, fn ->
               commit!(dir, %{"cart.ts" => "mine\n"})
               git!(dir, ~w(pull -q --rebase))
             end) == ["cart.ts"]
    end

    test "a pull that stashes and brings back the user's edits", %{dir: dir, theirs: theirs} do
      upstream!(theirs, %{"up.ts" => "up\n"})
      write!(dir, %{"tax.ts" => "the user's\n"})

      assert turn!(dir, fn -> git!(dir, ~w(pull -q --rebase --autostash)) end) == []
      assert File.read!(Path.join(dir, "tax.ts")) == "the user's\n"
    end

    test "a branch of the user's own merged here", %{dir: dir} do
      git!(dir, ~w(checkout -q -b feature))
      commit!(dir, %{"feature.ts" => "feature\n"})
      git!(dir, ~w(checkout -q main))
      assert turn!(dir, fn -> git!(dir, ~w(merge -q feature)) end) == []
    end

    test "a pull on a detached HEAD", %{dir: dir, theirs: theirs} do
      git!(dir, ~w(checkout -q --detach))
      upstream!(theirs, %{"up.ts" => "up\n"})

      assert turn!(dir, fn ->
               commit!(dir, %{"cart.ts" => "mine\n"})
               git!(dir, ~w(fetch -q))
               git!(dir, ~w(merge -q --no-edit origin/main))
             end) == ["cart.ts"]
    end

    test "what the user pulled between two turns", %{dir: dir, theirs: theirs} do
      upstream!(theirs, %{"up.ts" => "up\n"})
      scope = Checkpoint.scope_id("t")
      baseline!(dir, scope)
      Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)
      git!(dir, ~w(pull -q))
      write!(dir, %{"cart.ts" => "edited\n"})

      assert %{"files" => [%{"path" => "cart.ts"}]} =
               Checkpoint.capture_run(dir, scope, 2, "run-2", "n", "t", nil)
    end

    test "a commit with an old date, pulled", %{dir: dir, theirs: theirs} do
      write!(theirs, %{"up.ts" => "up\n"})
      git!(theirs, ~w(add -A))
      git!(theirs, ~w(commit -q -m old --date=2001-01-01T00:00:00Z))
      git!(theirs, ~w(push -q))
      assert turn!(dir, fn -> git!(dir, ~w(pull -q)) end) == []
    end

    test "a moved submodule and what else a pull brought", %{dir: dir, theirs: theirs, tmp: tmp} do
      lib = Path.join(tmp, "lib")
      git!(tmp, ["init", "-q", "-b", "main", lib])
      identify(lib)
      commit!(lib, %{"lib.ts" => "lib\n"})
      git!(theirs, ~w(-c protocol.file.allow=always submodule add -q) ++ [lib, "vendor/lib"])
      git!(theirs, ~w(commit -q -m lib))
      upstream!(theirs, %{"up.ts" => "up\n"})
      # Not checked out here: the folder is empty, as a pull leaves it.
      assert turn!(dir, fn -> git!(dir, ~w(pull -q)) end) == []
    end
  end

  describe "the turn's own stays:" do
    test "a commit made and amended, and one of an earlier turn amended", %{dir: dir} do
      assert turn!(dir, fn ->
               commit!(dir, %{"cart.ts" => "mine\n"})
               write!(dir, %{"new.ts" => "new\n"})
               git!(dir, ~w(add -A))
               git!(dir, ~w(commit -q --amend --no-edit))
             end) == ["cart.ts", "new.ts"]
    end

    test "a file an amend took out of an earlier commit", %{dir: dir, theirs: theirs} do
      commit!(dir, %{"cart.ts" => "mine\n", "extra.ts" => "extra\n"})
      upstream!(theirs, %{"up.ts" => "up\n"})

      assert turn!(dir, fn ->
               git!(dir, ~w(rm -q extra.ts))
               git!(dir, ~w(commit -q --amend --no-edit))
               git!(dir, ~w(pull -q --rebase))
             end) == ["extra.ts"]
    end

    test "commits a reset left behind", %{dir: dir, theirs: theirs} do
      commit!(dir, %{"cart.ts" => "mine\n"})
      upstream!(theirs, %{"up.ts" => "up\n"})

      assert turn!(dir, fn ->
               git!(dir, ~w(fetch -q))
               git!(dir, ~w(reset -q --hard origin/main))
             end) == ["cart.ts"]

      assert File.read!(Path.join(dir, "cart.ts")) == "cart\n"
    end

    test "a cherry-pick, a revert and a commit with an old date", %{dir: dir, theirs: theirs} do
      upstream!(theirs, %{"picked.ts" => "picked\n"})
      upstream!(theirs, %{"up.ts" => "up\n"})
      commit!(dir, %{"tax.ts" => "raised\n"})

      assert turn!(dir, fn ->
               git!(dir, ~w(fetch -q))
               git!(dir, ~w(cherry-pick origin/main~1))
               git!(dir, ~w(revert --no-edit HEAD~1))
               write!(dir, %{"late.ts" => "late\n"})
               git!(dir, ~w(add -A))
               git!(dir, ~w(commit -q -m late --date=2001-01-01T00:00:00Z))
               git!(dir, ~w(merge -q --no-edit origin/main))
             end) == ["late.ts", "picked.ts", "tax.ts"]
    end

    test "a squash merge made here", %{dir: dir, theirs: theirs} do
      upstream!(theirs, %{"squashed.ts" => "squashed\n"})

      assert turn!(dir, fn ->
               git!(dir, ~w(fetch -q))
               git!(dir, ~w(merge -q --squash origin/main))
               git!(dir, ~w(commit -q -m squash))
             end) == ["squashed.ts"]
    end

    test "a conflict the agent resolved, whichever side it took", %{dir: dir, theirs: theirs} do
      upstream!(theirs, %{"cart.ts" => "theirs\n", "tax.ts" => "theirs\n", "up.ts" => "up\n"})
      commit!(dir, %{"cart.ts" => "mine\n", "tax.ts" => "mine\n"})

      assert turn!(dir, fn ->
               git!(dir, ~w(fetch -q))
               {_, 1} = git(dir, ~w(merge -q origin/main))
               write!(dir, %{"cart.ts" => "both\n", "tax.ts" => "theirs\n"})
               git!(dir, ~w(add -A))
               git!(dir, ~w(commit -q --no-edit))
             end) == ["cart.ts", "tax.ts"]
    end

    test "a stash popped and a file edited before the turn", %{dir: dir, theirs: theirs} do
      write!(dir, %{"cart.ts" => "stashed\n"})
      git!(dir, ~w(stash -q))
      write!(dir, %{"tax.ts" => "unfinished\n"})
      upstream!(theirs, %{"up.ts" => "up\n"})

      assert turn!(dir, fn ->
               git!(dir, ~w(pull -q))
               git!(dir, ~w(stash pop -q))
               git!(dir, ~w(checkout -q -- tax.ts))
             end) == ["cart.ts", "tax.ts"]
    end

    test "a commit pushed, and fetched back in a merge", %{dir: dir, theirs: theirs} do
      assert turn!(dir, fn ->
               git!(dir, ~w(checkout -q -b mine))
               commit!(dir, %{"new.ts" => "new\n"})
               git!(dir, ~w(push -q origin mine))
               git!(theirs, ~w(fetch -q))
               git!(theirs, ~w(merge -q --no-ff --no-edit origin/mine))
               upstream!(theirs, %{"up.ts" => "up\n"})
               git!(dir, ~w(checkout -q main))
               git!(dir, ~w(pull -q))
             end) == ["new.ts"]
    end

    test "a commit made in another worktree and pulled here",
         %{dir: dir, theirs: theirs, tmp: tmp} do
      other = Path.join(tmp, "other")

      assert turn!(dir, fn ->
               git!(dir, ["worktree", "add", "-q", "-b", "side", other])
               commit!(other, %{"side.ts" => "side\n"})
               git!(other, ~w(push -q origin side:main))
               upstream!(theirs, %{"up.ts" => "up\n"})
               git!(dir, ~w(pull -q))
             end) == ["side.ts"]
    end

    test "a file and a folder that changed places", %{dir: dir, theirs: theirs} do
      upstream!(theirs, %{"up.ts" => "up\n"})

      assert turn!(dir, fn ->
               git!(dir, ~w(pull -q))
               File.rm_rf!(Path.join(dir, "old"))
               File.rm!(Path.join(dir, "cart.ts"))
               write!(dir, %{"old" => "a file\n", "cart.ts/a.ts" => "in a folder\n"})
             end) == ["cart.ts", "cart.ts/a.ts", "old", "old/a.ts"]
    end
  end

  describe "a switch to another branch" do
    setup %{dir: dir} do
      git!(dir, ~w(checkout -q -b b))
      commit!(dir, %{"b.ts" => "b\n", "cart.ts" => "cart on b\n"})
      git!(dir, ~w(checkout -q main))
      git!(dir, ~w(checkout -q -b a))
      commit!(dir, %{"a.ts" => "a\n"})
      :ok
    end

    test "compares an edit with that branch", %{dir: dir} do
      diff =
        turn_diff!(dir, fn ->
          git!(dir, ~w(checkout -q b))
          write!(dir, %{"cart.ts" => "cart on b\nedited\n"})
        end)

      assert paths(diff) == ["cart.ts"]
      assert diff =~ "+edited"
      refute diff =~ "-cart"
    end

    test "and back again shows nothing", %{dir: dir} do
      assert turn!(dir, fn ->
               git!(dir, ~w(checkout -q b))
               git!(dir, ~w(checkout -q a))
             end) == []
    end

    test "and back again leaves out a commit that stayed there", %{dir: dir} do
      assert turn!(dir, fn ->
               git!(dir, ~w(checkout -q b))
               commit!(dir, %{"cart.ts" => "fixed on b\n"})
               git!(dir, ~w(checkout -q a))
             end) == []
    end

    test "keeps a file the agent committed before it", %{dir: dir} do
      assert turn!(dir, fn ->
               commit!(dir, %{"a.ts" => "a, changed\n"})
               git!(dir, ~w(checkout -q b))
             end) == ["a.ts"]
    end
  end

  describe "everything is shown" do
    test "when HEAD has no reflog", %{dir: dir, theirs: theirs} do
      git!(dir, ~w(config core.logAllRefUpdates false))
      File.rm_rf!(Path.join(dir, ".git/logs"))
      upstream!(theirs, %{"up.ts" => "up\n"})
      assert turn!(dir, fn -> git!(dir, ~w(pull -q)) end) == ["up.ts"]
    end

    test "when git does not say what moved HEAD", %{dir: dir, theirs: theirs} do
      upstream!(theirs, %{"up.ts" => "up\n"})

      assert turn!(dir, fn ->
               git!(dir, ~w(fetch -q))
               git!(dir, ~w(update-ref -m something refs/heads/main origin/main))
               git!(dir, ~w(restore --source=HEAD --staged --worktree .))
             end) == ["up.ts"]
    end

    test "when the reflog was cleared during the turn", %{dir: dir, theirs: theirs} do
      upstream!(theirs, %{"up.ts" => "up\n"})

      assert turn!(dir, fn ->
               git!(dir, ~w(reflog expire --expire=now --all))
               git!(dir, ~w(pull -q))
             end) == ["up.ts"]
    end

    test "when the repository had no commit yet", %{tmp: tmp} do
      dir = Path.join(tmp, "unborn")
      git!(tmp, ["init", "-q", "-b", "main", dir])
      identify(dir)
      write!(dir, %{"before.ts" => "before\n"})
      assert turn!(dir, fn -> commit!(dir, %{"first.ts" => "first\n"}) end) == ["first.ts"]
    end

    test "for a pull into a repository that had no commit", %{tmp: tmp} do
      dir = Path.join(tmp, "unborn")
      git!(tmp, ["init", "-q", "-b", "main", dir])
      git!(dir, ["remote", "add", "origin", Path.join(tmp, "remote.git")])

      assert turn!(dir, fn -> git!(dir, ~w(pull -q origin main)) end) ==
               ["cart.ts", "old/a.ts", "tax.ts"]
    end

    test "after a checkpoint from before turns kept their start", %{dir: dir, theirs: theirs} do
      scope = Checkpoint.scope_id("t")
      :ok = Checkpoint.capture(dir, Checkpoint.ref(scope, 0))
      upstream!(theirs, %{"up.ts" => "up\n"})
      git!(dir, ~w(pull -q))

      assert %{"files" => [%{"path" => "up.ts"}]} =
               Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)
    end
  end

  test "a shallow clone leaves out what it pulled", %{tmp: tmp, theirs: theirs} do
    upstream!(theirs, %{"second.ts" => "second\n"})
    dir = Path.join(tmp, "shallow")
    git!(tmp, ["clone", "-q", "--depth=1", "file://#{Path.join(tmp, "remote.git")}", dir])
    identify(dir)
    upstream!(theirs, %{"up.ts" => "up\n"})

    assert turn!(dir, fn ->
             git!(dir, ~w(fetch -q --depth=1))
             git!(dir, ~w(rebase -q origin/main))
             commit!(dir, %{"cart.ts" => "mine\n"})
           end) == ["cart.ts"]
  end

  test "the list and the diff stay the same once the branches and reflogs are gone",
       %{dir: dir, theirs: theirs} do
    upstream!(theirs, %{"up.ts" => "up\n"})

    {before, state} =
      play(dir, fn ->
        commit!(dir, %{"cart.ts" => "mine\n"})
        git!(dir, ~w(pull -q --rebase))
      end)

    git!(dir, ~w(checkout -q --orphan fresh))
    git!(dir, ~w(commit -q -m fresh))
    git!(dir, ~w(branch -q -D main))
    git!(dir, ~w(remote remove origin))
    git!(dir, ~w(reflog expire --expire=now --all))
    git!(dir, ~w(gc -q --prune=now))

    assert {:ok, %{"diff" => ^before}} = Checkpoint.turn_diff(state, "t", 0, 1)
    assert paths(before) == ["cart.ts"]
  end

  # A thread's checkpoints go along to another machine, with all they reach.
  test "a checkpoint keeps no commit's message", %{dir: dir} do
    write!(dir, %{"cart.ts" => "mine\n"})
    git!(dir, ["commit", "-q", "-a", "-m", "the unannounced sale"])
    assert git!(dir, ~w(reflog)) =~ "the unannounced sale"

    ref = capture(dir, Checkpoint.scope_id("t"))["ref"]
    objects = dir |> git!(["rev-list", "--objects", ref]) |> String.split("\n", trim: true)
    kept = for line <- objects, do: git!(dir, ["cat-file", "-p", binary_part(line, 0, 40)])

    assert Enum.any?(kept, &(&1 =~ "mark 1 "))
    refute Enum.any?(kept, &(&1 =~ "the unannounced sale"))
  end

  # A thread moved to another machine takes its checkpoints along in a bundle.
  test "the diff is the same in another clone of the repository",
       %{dir: dir, theirs: theirs, tmp: tmp} do
    upstream!(theirs, %{"up.ts" => "up\n"})
    {before, state} = play(dir, fn -> git!(dir, ~w(pull -q)) end)
    assert before == ""

    bundle = Path.join(tmp, "checkpoints.bundle")
    git!(dir, ["bundle", "create", "-q", bundle, "--glob=refs/hal-c2/*"])
    git!(theirs, ["fetch", "-q", bundle, "refs/hal-c2/*:refs/hal-c2/*"])
    scope = Checkpoint.scope_id("t")
    state = put_in(state.entities["checkpoint-scope"][scope]["cwd"], theirs)
    assert {:ok, %{"diff" => ""}} = Checkpoint.turn_diff(state, "t", 0, 1)
  end

  # A diff over several turns is everything between them, as before.
  test "a rewind puts back all the turn's files, and the turn after it starts from there",
       %{dir: dir, theirs: theirs} do
    upstream!(theirs, %{"up.ts" => "up\n", "cart.ts" => "theirs\n"})
    scope = Checkpoint.scope_id("t")
    baseline!(dir, scope)
    git!(dir, ~w(pull -q))
    write!(dir, %{"tax.ts" => "edited\n"})
    assert %{"files" => [%{"path" => "tax.ts"}]} = run = capture(dir, scope)

    :ok = Checkpoint.restore(dir, Checkpoint.ref(scope, 0))
    assert File.read!(Path.join(dir, "cart.ts")) == "cart\n"
    assert File.read!(Path.join(dir, "tax.ts")) == "tax\n"
    refute File.exists?(Path.join(dir, "up.ts"))

    :ok = Checkpoint.restore(dir, run["ref"])
    assert File.read!(Path.join(dir, "cart.ts")) == "theirs\n"
    assert File.read!(Path.join(dir, "tax.ts")) == "edited\n"
    assert File.read!(Path.join(dir, "up.ts")) == "up\n"

    :ok = Checkpoint.restore(dir, Checkpoint.ref(scope, 0))
    :ok = Checkpoint.baseline(dir, scope, 0)
    write!(dir, %{"cart.ts" => "again\n"})
    assert %{"files" => [%{"path" => "cart.ts"}]} = capture(dir, scope)
  end

  defp capture(dir, scope), do: Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)

  test "a diff over several turns leaves out nothing", %{dir: dir, theirs: theirs} do
    scope = Checkpoint.scope_id("t")
    baseline!(dir, scope)
    write!(dir, %{"cart.ts" => "edited\n"})
    first = Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)
    git!(dir, ~w(commit -q -a -m edited))
    upstream!(theirs, %{"up.ts" => "up\n"})
    git!(dir, ~w(pull -q --rebase))
    second = Checkpoint.capture_run(dir, scope, 2, "run-2", "n", "t", nil)

    assert {:ok, %{"diff" => whole}} =
             Checkpoint.turn_diff(state(dir, scope, [first, second]), "t", 0, 2)

    assert paths(whole) == ["cart.ts", "up.ts"]
  end

  describe "a submodule checked out here" do
    setup %{dir: dir, tmp: tmp} do
      lib = Path.join(tmp, "lib")
      git!(tmp, ["init", "-q", "-b", "main", lib])
      identify(lib)
      commit!(lib, %{"lib.ts" => "lib\n"})
      git!(dir, ~w(-c protocol.file.allow=always submodule add -q) ++ [lib, "vendor/lib"])
      git!(dir, ~w(commit -q -m lib))
      git!(dir, ~w(push -q))
      sub = Path.join(dir, "vendor/lib")
      identify(sub)
      %{sub: sub}
    end

    test "is no change of a turn that left it alone, edited or not", %{dir: dir, sub: sub} do
      assert turn!(dir, fn -> write!(dir, %{"cart.ts" => "edited\n"}) end) == ["cart.ts"]
      write!(sub, %{"lib.ts" => "the user's\n"})
      scope = Checkpoint.scope_id("dirty")
      baseline!(dir, scope)
      assert %{"files" => []} = Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)
    end

    test "is a change of the turn that edited it", %{dir: dir, sub: sub} do
      assert turn!(dir, fn -> write!(sub, %{"lib.ts" => "edited\n"}) end) == ["vendor/lib"]
    end

    test "is a change of the turn that moved it, between the commits it was at",
         %{dir: dir, sub: sub} do
      from = String.trim(git!(sub, ~w(rev-parse HEAD)))

      # The user's git config lists what the submodule's commits say instead.
      git!(dir, ~w(config diff.submodule log))
      git!(dir, ~w(config diff.ignoreSubmodules all))
      diff = turn_diff!(dir, fn -> commit!(sub, %{"lib.ts" => "moved\n"}) end)
      to = String.trim(git!(sub, ~w(rev-parse HEAD)))
      assert diff =~ "-Subproject commit #{from}\n+Subproject commit #{to}\n"
    end

    test "is left out when a pull moved it", %{dir: dir, sub: sub, theirs: theirs, tmp: tmp} do
      commit!(Path.join(tmp, "lib"), %{"lib.ts" => "newer\n"})
      newer = String.trim(git!(Path.join(tmp, "lib"), ~w(rev-parse HEAD)))
      git!(theirs, ~w(pull -q --rebase))
      git!(theirs, ["update-index", "--cacheinfo", "160000,#{newer},vendor/lib"])
      git!(theirs, ~w(commit -q -m newer))
      git!(theirs, ~w(push -q origin HEAD:main))

      assert turn!(dir, fn ->
               git!(dir, ~w(pull -q))
               git!(dir, ~w(-c protocol.file.allow=always submodule update -q))
               assert String.trim(git!(sub, ~w(rev-parse HEAD))) == newer
             end) == []
    end
  end

  describe "the user's git config changes nothing:" do
    test "diff.relative, with the project in a folder of its repository",
         %{dir: dir, theirs: theirs} do
      git!(dir, ~w(config diff.relative true))
      upstream!(theirs, %{"old/up.ts" => "up\n", "up.ts" => "up\n"})

      assert turn!(Path.join(dir, "old"), fn ->
               commit!(dir, %{"old/a.ts" => "mine\n"})
               git!(dir, ~w(pull -q --rebase))
             end) == ["old/a.ts"]
    end

    test "log.showSignature, with signed commits", %{dir: dir, theirs: theirs, tmp: tmp} do
      sign(dir, tmp)
      upstream!(theirs, %{"up.ts" => "up\n"})

      assert turn!(dir, fn ->
               commit!(dir, %{"cart.ts" => "mine\n"})
               git!(dir, ~w(pull -q --rebase))
               # The signature is printed in front of what a log says.
               assert git!(dir, ~w(log -1 --format=%H)) =~ ~s(Good "git" signature)
             end) == ["cart.ts"]
    end

    test "how it lists and names files", %{dir: dir, theirs: theirs} do
      for {key, value} <- [
            {"diff.noprefix", "true"},
            {"diff.mnemonicPrefix", "true"},
            {"diff.renames", "false"},
            {"core.quotePath", "true"},
            {"log.follow", "true"},
            {"log.diffMerges", "off"},
            {"log.showRoot", "false"},
            {"color.ui", "always"}
          ],
          do: git!(dir, ["config", key, value])

      upstream!(theirs, %{"up.ts" => "up\n"})

      assert turn!(dir, fn ->
               write!(dir, %{" leading.ts" => "a\n", "héllo wörld.ts" => "b\n"})
               commit!(dir, %{"cart.ts" => "mine\n"})
               git!(dir, ~w(pull -q --rebase))
             end) == [" leading.ts", "cart.ts", "héllo wörld.ts"]
    end
  end

  # One turn between two checkpoints: the files both its list and its diff show, once it
  # is certain they are the same ones and the checkpoint holds the whole workspace.
  defp turn!(dir, fun), do: dir |> turn_diff!(fun) |> paths()

  defp turn_diff!(dir, fun), do: dir |> play(fun) |> elem(0)

  defp play(dir, fun) do
    scope = Checkpoint.scope_id("t")
    baseline!(dir, scope)
    fun.()
    checkpoint = Checkpoint.capture_run(dir, scope, 1, "run-1", "n", "t", nil)
    assert checkpoint["status"] == "ready"

    state = state(dir, scope, [checkpoint])
    assert {:ok, %{"diff" => diff}} = Checkpoint.turn_diff(state, "t", 0, 1, false)
    assert Enum.map(checkpoint["files"], & &1["path"]) == paths(diff)

    :ok = Checkpoint.capture(dir, "refs/hal-c2/test/whole")

    assert git!(dir, ["rev-parse", checkpoint["ref"] <> "^{tree}"]) ==
             git!(dir, ~w(rev-parse refs/hal-c2/test/whole^{tree}))

    {diff, state}
  end

  # The thread as the turn writer leaves it: the baselines are recorded with each run.
  defp state(dir, scope, runs) do
    baselines =
      for run <- runs,
          baseline <-
            Checkpoint.baselines(dir, scope, run["ordinalWithinScope"], "n", "t", nil),
          do: baseline

    checkpoints = baselines ++ runs

    %HalC2.StreamState{
      entities: %{
        "run" => Map.new(runs, &{&1["runId"], %{"id" => &1["runId"], "status" => "completed"}}),
        "checkpoint" => Map.new(checkpoints, &{&1["id"], &1}),
        "checkpoint-scope" => %{
          scope => Checkpoint.scope("t", "run-1", "n", "pt", dir, "2026-01-01T00:00:00Z")
        }
      }
    }
  end

  defp paths(diff) do
    for([_, path] <- Regex.scan(~r/^diff --git a\/.* b\/(.*)$/m, diff), do: path) |> Enum.sort()
  end

  # What `Checkpoint.baseline/3` takes, without the 5 s it has: a busy disk outlasts them.
  defp baseline!(dir, scope),
    do: %{"status" => "ready"} = Checkpoint.capture_run(dir, scope, 0, nil, "n", "t", nil)

  defp upstream!(theirs, files) do
    git!(theirs, ~w(pull -q --rebase))
    commit!(theirs, files)
    git!(theirs, ~w(push -q origin HEAD:main))
  end

  defp commit!(dir, files) do
    write!(dir, files)
    git!(dir, ~w(add -A))
    git!(dir, ["commit", "-q", "-m", "change #{files |> Map.keys() |> Enum.join(" ")}"])
  end

  defp write!(dir, files) do
    for {name, text} <- files do
      path = Path.join(dir, name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end
  end

  # Commits in `dir` are signed, with a key of the test's own, and a log checks them.
  defp sign(dir, tmp) do
    key = Path.join(tmp, "key")
    {_, 0} = System.cmd("ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "t@t", "-f", key])
    File.write!(Path.join(tmp, "signers"), "t@t " <> File.read!(key <> ".pub"))

    for {name, value} <- [
          {"gpg.format", "ssh"},
          {"user.signingKey", key},
          {"gpg.ssh.allowedSignersFile", Path.join(tmp, "signers")},
          {"commit.gpgSign", "true"},
          {"log.showSignature", "true"}
        ],
        do: git!(dir, ["config", name, value])
  end

  defp identify(dir) do
    git!(dir, ~w(config user.name t))
    git!(dir, ~w(config user.email t@t))
    git!(dir, ~w(config pull.rebase false))
  end

  defp git!(dir, args) do
    {out, status} = git(dir, args)
    assert status == 0, "git #{Enum.join(args, " ")}: #{out}"
    out
  end

  # Without the developer's own settings: some change what a pull or a rebase does.
  defp git(dir, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
    System.cmd("git", args, cd: dir, stderr_to_stdout: true, env: env)
  end
end
