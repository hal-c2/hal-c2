defmodule HalC2.VcsTest do
  use ExUnit.Case, async: false

  alias HalC2.Vcs

  @fake_gh Path.expand("../support/fake_gh.py", __DIR__)
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, Path.join(dir, "home"))
    start_supervised!({Registry, keys: :unique, name: HalC2.Vcs.Registry})
    start_supervised!({DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one})

    origin = Path.join(dir, "origin.git")
    repo = Path.join(dir, "repo")
    other = Path.join(dir, "other")
    git!(dir, ["init", "-q", "--bare", "-b", "main", origin])
    git!(dir, ["clone", "-q", origin, repo])
    File.write!(Path.join(repo, "a.txt"), "one\n")
    git!(repo, ~w(add a.txt))
    commit!(repo, "init")
    git!(repo, ~w(push -q -u origin main))
    git!(repo, ~w(remote set-head origin main))
    git!(dir, ["clone", "-q", origin, other])
    %{repo: repo, other: other}
  end

  test "a ref that looks like a git option is refused before git runs", %{repo: repo} do
    for ref <- ["--force", "--orphan=x", "-D", "--delete-merged=main", "a b", "a..b"] do
      assert {:error, %{"_tag" => "GitCommandError"}} =
               Vcs.switch_ref(%{"cwd" => repo, "refName" => ref}),
             ref

      assert {:error, %{"_tag" => "GitCommandError"}} =
               Vcs.create_ref(%{"cwd" => repo, "refName" => ref}),
             ref

      for input <- [%{"refName" => ref}, %{"refName" => "main", "newRefName" => ref}] do
        assert {:error, %{"_tag" => "GitCommandError"}} =
                 Vcs.create_worktree(Map.put(input, "cwd", repo)),
               inspect(input)
      end
    end

    # The checkout is untouched: still on main, no new branches.
    assert Vcs.local_status(repo)["refName"] == "main"

    assert git!(repo, ["branch", "--format=%(refname:short)"]) |> String.split("\n", trim: true) ==
             ["main"]

    assert [_only] = Regex.scan(~r/^worktree /m, git!(repo, ~w(worktree list --porcelain)))
  end

  # Git 2.56 says this of a `.git` file whose folder is gone, where older gits said "not a
  # git repository" (upstream #33423).
  test "a git action in a checkout whose gitfile points nowhere fails as not a repository", %{
    repo: repo,
    tmp_dir: dir
  } do
    git = Path.join(dir, "git-gitfile-gone")

    File.write!(git, """
    #!/bin/sh
    case "$*" in *checkout*)
      echo "fatal: gitfile does not point to a valid repository: $PWD/.git" >&2
      exit 128;;
    esac
    exec git "$@"
    """)

    File.chmod!(git, 0o755)
    Application.put_env(:hal_c2, :git_command, git)
    on_exit(fn -> Application.delete_env(:hal_c2, :git_command) end)

    assert {:error, %{"reason" => "not_a_repository", "message" => message}} =
             Vcs.switch_ref(%{"cwd" => repo, "refName" => "main"})

    assert message =~ "(not_a_repository)"
  end

  test "switching to a ref that is gone says so, one that is no commit does not", %{repo: repo} do
    assert {:error, %{"reason" => "ref_not_found", "message" => said, "detail" => said}} =
             Vcs.switch_ref(%{"cwd" => repo, "refName" => "feature/old"})

    assert said == "The ref could not be found. It may have been deleted or renamed."

    # A tag of a file's contents is there, and is nothing to check out.
    blob = repo |> git!(~w(hash-object -w a.txt)) |> String.trim()
    git!(repo, ["tag", "file", blob])

    assert {:error, %{"message" => said} = error} =
             Vcs.switch_ref(%{"cwd" => repo, "refName" => "file"})

    refute Map.has_key?(error, "reason")
    refute said =~ "could not be found"
  end

  # `tmp` sits inside the checkout: without `GIT_CEILING_DIRECTORIES` (test_helper.exs) git
  # would find the checkout from a scratch folder, and a git action there would commit
  # and push the developer's work.
  test "a scratch folder under tmp is not the checkout around it", %{tmp_dir: dir} do
    plain = Path.join(dir, "plain")
    File.mkdir_p!(plain)
    refute Vcs.local_status(plain)["isRepo"]
  end

  # Every conflict resolved toward the current branch leaves the tree clean while the
  # merge still waits on its commit (hal-c2#3548, upstream #35778).
  test "local status says when a merge is in progress, also on a clean tree", %{repo: repo} do
    refute Map.has_key?(Vcs.local_status(repo), "mergeInProgress")
    git!(repo, ~w(checkout -q -b theirs))
    File.write!(Path.join(repo, "a.txt"), "theirs\n")
    git!(repo, ~w(add a.txt))
    commit!(repo, "theirs")
    git!(repo, ~w(checkout -q main))
    File.write!(Path.join(repo, "a.txt"), "ours\n")
    git!(repo, ~w(add a.txt))
    commit!(repo, "ours")
    {_, 1} = System.cmd("git", ~w(merge -q theirs), cd: repo, stderr_to_stdout: true)
    git!(repo, ~w(checkout --ours a.txt))
    git!(repo, ~w(add a.txt))

    assert %{"hasWorkingTreeChanges" => false, "mergeInProgress" => true} =
             Vcs.local_status(repo)

    git!(repo, ~w(-c user.name=t -c user.email=t@t commit -q --no-edit))
    refute Map.has_key?(Vcs.local_status(repo), "mergeInProgress")
  end

  # An untracked text file counts its lines as inserted, as a staged one does.
  test "local status lists every change with its line counts", %{repo: repo} do
    File.write!(Path.join(repo, "a.txt"), "one\ntwo\n")
    File.write!(Path.join(repo, "staged.txt"), "s\n")
    git!(repo, ~w(add staged.txt))
    File.write!(Path.join(repo, "new file.txt"), "n\n")

    assert %{
             "isRepo" => true,
             "refName" => "main",
             "isDefaultRef" => true,
             "hasPrimaryRemote" => true,
             "hasWorkingTreeChanges" => true,
             "workingTree" => %{"files" => files, "insertions" => 3, "deletions" => 0}
           } = Vcs.local_status(repo)

    assert Enum.map(files, &{&1["path"], &1["insertions"]}) == [
             {"a.txt", 1},
             {"new file.txt", 1},
             {"staged.txt", 1}
           ]

    # The tmp dir sits inside this checkout, so use the system temp dir.
    plain =
      Path.join(System.tmp_dir!(), "hal-c2-not-a-repo-#{System.unique_integer([:positive])}")

    File.mkdir_p!(plain)
    on_exit(fn -> File.rm_rf!(plain) end)
    assert %{"isRepo" => false} = Vcs.local_status(plain)
  end

  # A new worktree started from origin bases on the default branch, wherever the checkout is.
  # Upstream #36716: staged and unstaged counts were added together before the first commit.
  test "before the first commit a file counts what it holds, not each edit of it", %{
    tmp_dir: dir
  } do
    repo = Path.join(dir, "unborn")
    git!(dir, ["init", "-q", "-b", "main", repo])

    for name <- ~w(edited.txt staged.txt deleted.txt),
        do: File.write!(Path.join(repo, name), "one\n")

    git!(repo, ~w(add .))
    File.write!(Path.join(repo, "edited.txt"), "two\nthree\n")
    File.rm!(Path.join(repo, "deleted.txt"))

    assert %{"workingTree" => %{"files" => files, "insertions" => 3, "deletions" => 0}} =
             Vcs.local_status(repo)

    assert %{"edited.txt" => {2, 0}, "staged.txt" => {1, 0}, "deleted.txt" => {0, 0}} ==
             Map.new(files, &{&1["path"], {&1["insertions"], &1["deletions"]}})
  end

  test "a project in a subfolder counts lines by the paths status lists, whatever diff.relative says",
       %{repo: repo} do
    sub = Path.join(repo, "sub")
    File.mkdir_p!(sub)
    File.write!(Path.join(sub, "b.txt"), "one\n")
    git!(repo, ~w(add sub/b.txt))
    commit!(repo, "sub")
    git!(repo, ~w(config diff.relative true))
    File.write!(Path.join(sub, "b.txt"), "one\ntwo\nthree\n")

    assert %{"workingTree" => %{"files" => files, "insertions" => 2, "rootPath" => root}} =
             Vcs.local_status(sub)

    assert Enum.map(files, &{&1["path"], &1["insertions"]}) == [{"sub/b.txt", 2}]
    assert File.exists?(Path.join(root, "sub/b.txt"))
  end

  test "local status names the default branch from another branch", %{repo: repo} do
    git!(repo, ~w(switch -q -c feature/tax))

    assert %{"refName" => "feature/tax", "isDefaultRef" => false, "defaultRefName" => "main"} =
             Vcs.local_status(repo)
  end

  # Upstream #14942: every status read of a plain folder on a machine without git says
  # it is no repository, rather than failing to start git or crashing on the answer.
  test "without git, a plain folder reads as no repository on every status read" do
    plain =
      Path.join(System.tmp_dir!(), "hal-c2-no-git-#{System.unique_integer([:positive])}")

    File.mkdir_p!(plain)
    on_exit(fn -> File.rm_rf!(plain) end)

    previous = Application.get_env(:hal_c2, :git_command)
    Application.put_env(:hal_c2, :git_command, "/nonexistent/hal-c2-git")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :git_command, previous),
        else: Application.delete_env(:hal_c2, :git_command)
    end)

    assert %{"isRepo" => false} = Vcs.local_status(plain)
    assert {:ok, %{"isRepo" => false}} = Vcs.read_status(plain)
    assert {:ok, %{"isRepo" => false}} = Vcs.refresh_status(%{"cwd" => plain})
  end

  test "a locked index leaves the checkout a repository, and the watcher's first snapshot too",
       %{repo: repo} do
    File.write!(Path.join(repo, ".git/index.lock"), "")

    assert %{"isRepo" => true, "refName" => "main"} = Vcs.local_status(repo)
    assert {:error, "Git index is locked" <> _} = Vcs.read_status(repo)

    assert %{"_tag" => "snapshot", "local" => %{"isRepo" => true, "refName" => "main"}} =
             HalC2.Vcs.Watch.subscribe(repo, self())
  end

  test "untracked files are read only up to a budget", %{repo: repo} do
    for n <- 1..520,
        do: File.write!(Path.join(repo, "u#{String.pad_leading("#{n}", 3, "0")}.txt"), "x\n")

    assert %{"workingTree" => %{"files" => files, "insertions" => 500}} = Vcs.local_status(repo)
    assert length(files) == 520
    assert Enum.count(files, &(&1["insertions"] == 0)) == 20
  end

  test "binary files spend the untracked budget as text files do", %{repo: repo} do
    for n <- 1..520,
        do: File.write!(Path.join(repo, "b#{String.pad_leading("#{n}", 3, "0")}.bin"), <<0, 1>>)

    File.write!(Path.join(repo, "z-text.txt"), "x\n")

    assert %{"workingTree" => %{"insertions" => 0}} = Vcs.local_status(repo)
  end

  # Upstream #34916, hal-c2#3193.
  test "untracked files over 256 MiB together leave the branch totals unavailable", %{repo: repo} do
    File.write!(Path.join(repo, "a.txt"), "one\ntwo\n")
    File.write!(Path.join(repo, "notes.txt"), "n\n")
    sparse!(Path.join(repo, "one.img"), 128 * 1024 * 1024)
    sparse!(Path.join(repo, "two.img"), 128 * 1024 * 1024 - 2)

    # 256 MiB to the byte.
    assert %{"branchChanges" => %{"insertions" => 2}} = status = Vcs.local_status(repo)
    refute Map.has_key?(status, "branchChangesUnavailable")

    File.write!(Path.join(repo, "notes.txt"), "n\nm\n")

    assert %{"branchChangesUnavailable" => true, "workingTree" => tree} =
             status = Vcs.local_status(repo)

    refute Map.has_key?(status, "branchChanges")
    # The tracked change still counts, and no untracked file was read.
    assert for(f <- tree["files"], do: {f["path"], f["insertions"]}) ==
             [{"a.txt", 1}, {"notes.txt", 0}, {"one.img", 0}, {"two.img", 0}]
  end

  test "the copies of staged deletions are no part of what untracked files may come to",
       %{repo: repo} do
    kept = for n <- 1..501, do: "kept/#{n}.txt"
    File.mkdir_p!(Path.join(repo, "kept"))
    for file <- kept, do: File.write!(Path.join(repo, file), "x\n")
    git!(repo, ~w(add kept))
    commit!(repo, "kept")
    git!(repo, ~w(rm -q -r --cached kept))
    sparse!(Path.join(repo, "kept/1.txt"), 256 * 1024 * 1024 + 1)
    File.write!(Path.join(repo, "notes.txt"), "n\nm\n")

    assert %{"branchChanges" => _, "workingTree" => %{"insertions" => 2, "deletions" => 501}} =
             Vcs.local_status(repo)
  end

  test "a pull request found late does not roll back newer counts", %{repo: repo} do
    HalC2.Vcs.Watch.subscribe(repo, self())
    [{pid, _}] = Registry.lookup(HalC2.Vcs.Registry, repo)

    File.write!(Path.join(repo, "c.txt"), "c\n")
    git!(repo, ~w(add c.txt))
    commit!(repo, "local")
    :ok = HalC2.Vcs.Watch.refresh(repo)
    assert %{remote: %{"aheadCount" => 1}} = HalC2.Test.VcsWatch.settle(pid)

    stale = %{"aheadCount" => 0, "pr" => %{"number" => 42}}
    GenServer.cast(pid, {:pr_found, "main", stale, HalC2.Vcs.Watch.stamp()})
    assert %{remote: %{"aheadCount" => 1, "pr" => %{"number" => 42}}} = :sys.get_state(pid)
  end

  # hal-c2#2465
  test "a pull request check that began before a newer one cannot hide its answer",
       %{repo: repo} do
    HalC2.Vcs.Watch.subscribe(repo, self())
    [{pid, _}] = Registry.lookup(HalC2.Vcs.Registry, repo)
    %{local: local, remote: remote} = :sys.get_state(pid)

    slow = HalC2.Vcs.Watch.stamp()
    newer = HalC2.Vcs.Watch.stamp()
    found = Map.put(remote, "pr", %{"number" => 42})
    HalC2.Vcs.Watch.publish(repo, local, found, newer)
    assert %{remote: %{"pr" => %{"number" => 42}}} = :sys.get_state(pid)

    GenServer.cast(pid, {:pr_found, "main", Map.put(remote, "pr", nil), slow})
    assert %{remote: %{"pr" => %{"number" => 42}}} = :sys.get_state(pid)

    HalC2.Vcs.Watch.publish(repo, local, Map.put(remote, "pr", nil), slow)
    assert %{remote: %{"pr" => %{"number" => 42}}} = :sys.get_state(pid)
  end

  # hal-c2#2854: `vcs.refreshStatus` reads the local status, fetches, then publishes; a
  # branch switched while it fetched is read and shown first, and must stay shown.
  test "a fetching refresh that began before a newer read finishes last and loses",
       %{repo: repo, other: other} do
    File.write!(Path.join(other, "b.txt"), "b\n")
    git!(other, ~w(add b.txt))
    commit!(other, "from other")
    git!(other, ~w(push -q))

    HalC2.Vcs.Watch.subscribe(repo, self())
    [{pid, _}] = Registry.lookup(HalC2.Vcs.Registry, repo)

    slow = HalC2.Vcs.Watch.stamp()
    {:ok, %{"refName" => "main"} = local} = Vcs.read_status(repo)
    %{"behindCount" => 1} = remote = Vcs.remote_status(repo, fetch: true)

    git!(repo, ~w(switch -q -c feature/tax))
    :ok = HalC2.Vcs.Watch.refresh(repo)

    assert %{local: %{"refName" => "feature/tax"}, remote: %{"hasUpstream" => false} = newer} =
             HalC2.Test.VcsWatch.settle(pid)

    # The watcher sent what the switch changed before it answered.
    assert_received {:hal_c2_vcs, ^repo, %{"_tag" => "localUpdated"}}
    flush_vcs(repo)
    HalC2.Vcs.Watch.publish(repo, local, remote, slow)

    assert %{local: %{"refName" => "feature/tax"}, remote: ^newer} = :sys.get_state(pid)
    refute_received {:hal_c2_vcs, ^repo, _}
  end

  # Upstream #36072: the timed fetch runs off the watcher, so a branch switched while the
  # remote is slow shows at once, with nothing of the branch left (its upstream, its
  # counts), and the fetch reads the checkout once it is through.
  test "a branch switched during a slow background fetch shows at once", %{repo: repo} do
    test = self()
    hold_fetch_wait()
    commit!(repo, "local", ["--allow-empty"])

    start_supervised!(
      {HalC2.Vcs.Fetches,
       run: fn _cwd, _remote ->
         send(test, {:fetching, self()})
         receive(do: (:go -> :ok))
       end}
    )

    assert %{"remote" => %{"upstreamRef" => "origin/main", "aheadCount" => 1}} =
             HalC2.Vcs.Watch.subscribe(repo, self())

    [{pid, _}] = Registry.lookup(HalC2.Vcs.Registry, repo)
    send(pid, :fetch)
    assert_receive {:fetching, fetch}, 30_000

    git!(repo, ~w(switch -q -c feature/tax))
    :ok = HalC2.Vcs.Watch.switched(repo)

    assert_received {:hal_c2_vcs, ^repo,
                     %{"_tag" => "localUpdated", "local" => %{"refName" => "feature/tax"}}}

    assert_received {:hal_c2_vcs, ^repo, %{"_tag" => "remoteUpdated", "remote" => remote}}
    assert_nothing_read(remote)

    send(fetch, :go)

    assert %{local: %{"refName" => "feature/tax"}, remote: %{"hasUpstream" => false}} =
             HalC2.Test.VcsWatch.settle(pid)
  end

  # A fetch stamps its read once fetched; one that lands after a newer refresh leaves out
  # what it read before it: here the pull request of the branch switched away from.
  test "a background fetch that lands after a newer refresh does not show what it read before",
       %{repo: repo} do
    HalC2.Vcs.Watch.subscribe(repo, self())
    [{pid, _}] = Registry.lookup(HalC2.Vcs.Registry, repo)
    host = fetch_asking_host(repo, pid)

    git!(repo, ~w(switch -q -c feature/tax))
    :ok = HalC2.Vcs.Watch.switched(repo)

    assert_received {:hal_c2_vcs, ^repo,
                     %{"_tag" => "localUpdated", "local" => %{"refName" => "feature/tax"}}}

    send(host, :go)

    assert %{local: %{"refName" => "feature/tax"}, remote: %{"pr" => nil} = remote} =
             HalC2.Test.VcsWatch.settle(pid)

    assert remote["hasUpstream"] == false
  end

  # The fetch reads the upstream, the counts and the pull request, then the working tree: a
  # terminal that switches the branch in between leaves the first three another branch's,
  # and the new branch's own are read at once.
  test "a background fetch the branch was switched under shows nothing of the one left",
       %{repo: repo} do
    commit!(repo, "local", ["--allow-empty"])

    assert %{"remote" => %{"upstreamRef" => "origin/main", "aheadCount" => 1}} =
             HalC2.Vcs.Watch.subscribe(repo, self())

    [{pid, _}] = Registry.lookup(HalC2.Vcs.Registry, repo)
    host = fetch_asking_host(repo, pid)
    git!(repo, ~w(switch -q -c feature/tax --track main))
    send(host, :go)

    assert %{local: %{"refName" => "feature/tax"}, remote: %{"upstreamRef" => "main"}} =
             HalC2.Test.VcsWatch.settle(pid)

    assert_received {:hal_c2_vcs, ^repo, %{"_tag" => "remoteUpdated", "remote" => remote}}
    assert_nothing_read(remote)
  end

  # hal-c2#2861: the newest read shows a branch the watcher has not read yet, with that
  # branch's pull request; a refresh on the same branch keeps it.
  test "a newest refresh on a new branch keeps the pull request it read there",
       %{repo: repo} do
    HalC2.Vcs.Watch.subscribe(repo, self())
    [{pid, _}] = Registry.lookup(HalC2.Vcs.Registry, repo)
    git!(repo, ~w(switch -q -c feature/tax))

    read_at = HalC2.Vcs.Watch.stamp()
    {:ok, %{"refName" => "feature/tax"} = local} = Vcs.read_status(repo)
    remote = Map.put(Vcs.remote_status(repo), "pr", %{"number" => 7})
    HalC2.Vcs.Watch.publish(repo, local, remote, read_at)

    assert %{local: %{"refName" => "feature/tax"}, remote: %{"pr" => %{"number" => 7}}} =
             :sys.get_state(pid)

    :ok = HalC2.Vcs.Watch.refresh(repo)

    assert %{local: %{"refName" => "feature/tax"}, remote: %{"pr" => %{"number" => 7}}} =
             HalC2.Test.VcsWatch.settle(pid)
  end

  test "a watcher upgraded from unstamped reads keeps running and keeps its pull request",
       %{repo: repo} do
    HalC2.Vcs.Watch.subscribe(repo, self())
    [{pid, _}] = Registry.lookup(HalC2.Vcs.Registry, repo)
    %{local: local, remote: remote} = :sys.get_state(pid)

    HalC2.Vcs.Watch.publish(
      repo,
      local,
      Map.put(remote, "pr", %{"number" => 42}),
      HalC2.Vcs.Watch.stamp()
    )

    :ok = :sys.suspend(pid)
    :sys.replace_state(pid, &Map.drop(&1, [:pr_read, :git_dir, :closed]))
    :ok = :sys.change_code(pid, HalC2.Vcs.Watch, nil, nil)
    :ok = :sys.resume(pid)

    GenServer.cast(pid, {:publish, local, Map.put(remote, "pr", nil)})
    GenServer.cast(pid, {:pr_found, "main", Map.put(remote, "pr", nil)})
    assert %{remote: %{"pr" => %{"number" => 42}}} = :sys.get_state(pid)
    assert Process.alive?(pid)
  end

  test "ahead and behind, after a fetch", %{repo: repo, other: other} do
    File.write!(Path.join(other, "b.txt"), "b\n")
    git!(other, ~w(add b.txt))
    commit!(other, "from other")
    git!(other, ~w(push -q))

    File.write!(Path.join(repo, "c.txt"), "c\n")
    git!(repo, ~w(add c.txt))
    commit!(repo, "local")

    assert %{"hasUpstream" => true, "aheadCount" => 1, "behindCount" => 0} =
             Vcs.remote_status(repo)

    assert {:ok, %{"aheadCount" => 1, "behindCount" => 1, "refName" => "main"}} =
             Vcs.refresh_status(%{"cwd" => repo})
  end

  describe "the upstream the counts are against" do
    test "is named as git names it, a remote's and a local branch", %{repo: repo} do
      File.write!(Path.join(repo, "c.txt"), "c\n")
      git!(repo, ~w(add c.txt))
      commit!(repo, "local")

      assert %{"upstreamRef" => "origin/main", "aheadCount" => 1} = Vcs.remote_status(repo)

      assert %{"upstreamRef" => "origin/main", "aheadCount" => 1} =
               Vcs.remote_status(repo, fetch: true)

      git!(repo, ~w(switch -q -c feature/tax --track main))
      File.write!(Path.join(repo, "tax.txt"), "tax\n")
      git!(repo, ~w(add tax.txt))
      commit!(repo, "tax")

      for opts <- [[], [fetch: true]] do
        assert %{"upstreamRef" => "main", "aheadCount" => 1, "behindCount" => 0} =
                 Vcs.remote_status(repo, opts)
      end

      # A tag of the same name does not take the branch's place in the count.
      git!(repo, ~w(tag main HEAD))

      assert %{"upstreamRef" => "heads/main", "aheadCount" => 1} =
               Vcs.remote_status(repo, fetch: true)
    end

    # Git takes 40 hex digits for a commit's id wherever a revision is asked for.
    test "is counted as the branch it is when its name reads as a commit's id", %{repo: repo} do
      id = String.duplicate("a", 40)
      git!(repo, ["update-ref", "refs/heads/#{id}", "HEAD"])
      git!(repo, ~w(switch -q -c feature/tax))
      git!(repo, ~w(config branch.feature/tax.remote .))
      git!(repo, ["config", "branch.feature/tax.merge", "refs/heads/#{id}"])
      commit!(repo, "tax", ["--allow-empty"])

      for opts <- [[], [fetch: true]] do
        assert %{"upstreamRef" => ^id, "aheadCount" => 1, "behindCount" => 0} =
                 Vcs.remote_status(repo, opts)
      end

      # Nor does a tag of the same name take its place.
      git!(repo, ["update-ref", "refs/tags/#{id}", "HEAD"])

      for opts <- [[], [fetch: true]] do
        assert %{"upstreamRef" => "heads/" <> ^id, "aheadCount" => 1, "behindCount" => 0} =
                 Vcs.remote_status(repo, opts)
      end
    end

    test "is left out when the branch tracks nothing", %{repo: repo} do
      git!(repo, ~w(switch -q -c feature/tax))
      assert %{"hasUpstream" => false} = status = Vcs.remote_status(repo)
      refute Map.has_key?(status, "upstreamRef")
    end

    test "is left out once its ref is gone, before the fetch or by it",
         %{repo: repo, other: other} do
      git!(repo, ~w(switch -q -c feature/tax))
      git!(repo, ~w(push -q -u origin feature/tax))
      assert %{"upstreamRef" => "origin/feature/tax"} = Vcs.remote_status(repo)

      git!(other, ~w(push -q origin --delete feature/tax))
      git!(repo, ~w(config fetch.prune true))

      for opts <- [[fetch: true], []] do
        assert %{"hasUpstream" => true} = status = Vcs.remote_status(repo, opts)
        refute Map.has_key?(status, "upstreamRef")
      end
    end
  end

  # The branch, its upstream and its repository are read for the fetch before git status,
  # within its time limit: a git that hangs there never holds the refresh past it.
  describe "a refresh with a git that hangs" do
    setup %{tmp_dir: dir} do
      on_exit(fn ->
        Application.delete_env(:hal_c2, :git_command)
        Application.delete_env(:hal_c2, :vcs_status_limits)
      end)

      Application.put_env(:hal_c2, :vcs_status_limits, timeout: 200)
      %{git: Path.join(dir, "git-hangs")}
    end

    @tag timeout: 20_000
    test "is told git timed out", %{repo: repo, git: git} do
      stand_in(git, "*) exec sleep 120;;")

      assert {:error, %{"_tag" => "GitCommandError", "detail" => detail}} =
               Vcs.refresh_status(%{"cwd" => repo})

      assert detail =~ "timed out"
    end

    @tag timeout: 20_000
    test "reading the branch skips the fetch and reads status", %{repo: repo, git: git} do
      stand_in(git, "*\"symbolic-ref -q HEAD\"*) exec sleep 120;;")
      assert {:ok, %{"refName" => "main"}} = Vcs.refresh_status(%{"cwd" => repo})
      assert fetches(git) == []
    end

    @tag timeout: 20_000
    test "reading the upstream skips the fetch and reads status", %{repo: repo, git: git} do
      # Only the first read hangs: the status read reads the upstream again for the
      # branch's base, unbounded as before #3234.
      stand_in(
        git,
        "*\"config --get branch.main.remote\"*) mkdir \"$0.once\" 2>/dev/null && exec sleep 120;;"
      )

      assert {:ok, %{"refName" => "main"}} = Vcs.refresh_status(%{"cwd" => repo})
      assert fetches(git) == []
    end

    @tag timeout: 20_000
    test "finding the repository skips the fetch and reads status", %{repo: repo, git: git} do
      stand_in(git, "*\"rev-parse --path-format=absolute --git-common-dir\"*) exec sleep 120;;")
      assert {:ok, %{"refName" => "main"}} = Vcs.refresh_status(%{"cwd" => repo})
      assert fetches(git) == []
    end
  end

  # The watcher's reads get git status's time limit (hal-c2#3312): a git that hangs holds
  # neither the watcher nor its subscribers, and a read past the limit publishes nothing.
  describe "a status watcher with a git that hangs" do
    setup %{tmp_dir: dir} do
      on_exit(fn ->
        Application.delete_env(:hal_c2, :git_command)
        Application.delete_env(:hal_c2, :vcs_status_limits)
      end)

      %{git: Path.join(dir, "git-hangs")}
    end

    @tag timeout: 20_000
    test "keeps answering and keeps the status it held", %{repo: repo, git: git} do
      assert %{"local" => %{"hasWorkingTreeChanges" => false} = held} =
               HalC2.Vcs.Watch.subscribe(repo, self())

      File.write!(Path.join(repo, "a.txt"), "changed\n")
      hang(git)
      :ok = HalC2.Vcs.Watch.refresh(repo)

      # Another client is answered while the read waits on git, with what was held.
      other = Task.async(fn -> HalC2.Vcs.Watch.subscribe(repo, self()) end)
      assert %{"local" => ^held} = Task.await(other)

      # The read's end is the receipt: it ran past the limit and published nothing.
      assert HalC2.Test.VcsWatch.settle_cwd(repo).local == held
      refute_received {:hal_c2_vcs, _, _}

      answer()
      :ok = HalC2.Vcs.Watch.refresh(repo)

      assert_receive {:hal_c2_vcs, ^repo,
                      %{"_tag" => "localUpdated", "local" => %{"hasWorkingTreeChanges" => true}}},
                     5_000
    end

    @tag timeout: 20_000
    test "a new watcher answers, and reads the checkout again when told", %{repo: repo, git: git} do
      hang(git)

      assert %{"_tag" => "snapshot", "local" => %{"isRepo" => false}, "remote" => nil} =
               HalC2.Vcs.Watch.subscribe(repo, self())

      answer()
      :ok = HalC2.Vcs.Watch.refresh(repo)

      assert_receive {:hal_c2_vcs, ^repo,
                      %{"_tag" => "localUpdated", "local" => %{"isRepo" => true}}},
                     5_000
    end

    defp hang(git) do
      Application.put_env(:hal_c2, :vcs_status_limits, timeout: 300)
      stand_in(git, "*) exec sleep 120;;")
    end

    # Normal reads get the whole default limit again.
    defp answer do
      Application.delete_env(:hal_c2, :git_command)
      Application.delete_env(:hal_c2, :vcs_status_limits)
    end
  end

  # A pull gets a checkout's time limit and a direct status read git status's
  # (hal-c2#3394): a git that hangs past it is stopped, with what it started, and the
  # caller is told which git timed out.
  describe "a pull or a status read with a git that hangs" do
    setup %{tmp_dir: dir} do
      on_exit(fn ->
        Application.delete_env(:hal_c2, :git_command)
        Application.delete_env(:hal_c2, :vcs_status_limits)
        Application.delete_env(:hal_c2, :worktree_timeout)
      end)

      %{git: Path.join(dir, "git-blocks")}
    end

    @tag timeout: 20_000
    test "a pull is stopped, git's children with it", %{repo: repo, other: other, git: git} do
      File.write!(Path.join(other, "b.txt"), "b\n")
      git!(other, ~w(add b.txt))
      commit!(other, "from other")
      git!(other, ~w(push -q))

      Application.put_env(:hal_c2, :worktree_timeout, 500)
      block(git, ~s(*"pull --ff-only"*))

      assert {:error, %{"_tag" => "GitCommandError", "detail" => detail}} =
               Vcs.pull(%{"cwd" => repo})

      assert detail =~ "git pull timed out after 500 ms"
      refute alive?(String.trim(File.read!(git <> ".child")))
      refute File.exists?(Path.join(repo, "b.txt"))
    end

    @tag timeout: 20_000
    test "a status read is told which git timed out", %{repo: repo, git: git} do
      Application.put_env(:hal_c2, :vcs_status_limits, timeout: 500)
      block(git, ~s(*"rev-parse --show-toplevel"*))

      assert {:error, "git rev-parse timed out after 500 ms"} = Vcs.read_status(repo)
      assert %{"isRepo" => false} = Vcs.local_status(repo)

      assert {:error, %{"_tag" => "GitCommandError", "detail" => detail}} =
               Vcs.refresh_status(%{"cwd" => repo})

      assert detail =~ "git rev-parse timed out after 500 ms"
    end

    @tag timeout: 20_000
    test "listing refs is told which git timed out", %{repo: repo, git: git} do
      Application.put_env(:hal_c2, :vcs_status_limits, timeout: 500)
      block(git, ~s(*"rev-parse --show-toplevel"*))

      assert {:error, %{"_tag" => "GitCommandError", "detail" => detail}} =
               Vcs.list_refs(%{"cwd" => repo})

      assert detail =~ "git rev-parse timed out after 500 ms"
    end

    # hal-c2#3525: switching, creating a branch and `git init` are bounded too.
    @tag timeout: 20_000
    test "a switch is stopped, its checkout's children with it", %{repo: repo, git: git} do
      git!(repo, ~w(branch other))
      Application.put_env(:hal_c2, :worktree_timeout, 500)
      block(git, ~s(*"checkout other"*))

      assert {:error, %{"_tag" => "GitCommandError", "detail" => detail}} =
               Vcs.switch_ref(%{"cwd" => repo, "refName" => "other"})

      assert detail =~ "git checkout timed out after 500 ms"
      refute alive?(String.trim(File.read!(git <> ".child")))
      assert HalC2.Git.current_branch(repo) == "main"
    end

    @tag timeout: 20_000
    test "creating a branch is told which git timed out", %{repo: repo, git: git} do
      Application.put_env(:hal_c2, :vcs_status_limits, timeout: 500)
      block(git, ~s(*"branch -- feature"*))

      assert {:error, %{"_tag" => "GitCommandError", "detail" => detail}} =
               Vcs.create_ref(%{"cwd" => repo, "refName" => "feature"})

      assert detail =~ "git branch timed out after 500 ms"
    end

    @tag timeout: 20_000
    test "an init is told it timed out", %{tmp_dir: dir, git: git} do
      fresh = Path.join(dir, "fresh")
      File.mkdir_p!(fresh)
      Application.put_env(:hal_c2, :vcs_status_limits, timeout: 500)
      block(git, ~s(*"init"))

      assert {:error, %{"operation" => "vcs.init", "detail" => detail}} =
               Vcs.init(%{"cwd" => fresh})

      assert detail =~ "git init timed out after 500 ms"
    end
  end

  # A git that blocks on a fifo in a child it records, on the runs `pattern` matches,
  # until the test ends.
  defp block(git, pattern) do
    fifo = git <> ".fifo"
    {_, 0} = System.cmd("mkfifo", [fifo])
    on_exit(fn -> System.cmd("sh", ["-c", ~s(: 3<>"$1"), "sh", fifo]) end)
    stand_in(git, ~s|#{pattern}) read x < "$0.fifo" & echo $! > "$0.child"; wait; exit 1;;|)
  end

  defp alive?(pid),
    do: match?({_, 0}, System.cmd("sh", ["-c", ~s(kill -0 "$1" 2>/dev/null), "sh", pid]))

  # A git that hangs on the reads `hang` matches and logs every fetch it is asked for.
  defp stand_in(git, hang) do
    File.write!(git, """
    #!/bin/sh
    case " $* " in *" fetch "*) echo "$*" >> "$0.fetches";; esac
    case "$*" in #{hang} esac
    exec git "$@"
    """)

    File.chmod!(git, 0o755)
    Application.put_env(:hal_c2, :git_command, git)
  end

  defp fetches(git) do
    case File.read(git <> ".fetches") do
      {:ok, log} -> String.split(log, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  # Upstream #19686, for the actions beside the pull: git can fail with the checkout
  # already changed, and only a fresh read shows what it left.
  describe "an action that fails part-way has the checkout's watcher read it again" do
    # Git writes the files it can before the one its filter refuses, and stays on the
    # branch it was on.
    test "a switch", %{repo: repo} do
      git!(repo, ~w(checkout -q -b other))
      File.write!(Path.join(repo, ".gitattributes"), "z.txt filter=broken\n")
      for name <- ~w(b.txt z.txt), do: File.write!(Path.join(repo, name), name)
      git!(repo, ~w(add .))
      commit!(repo, "other")
      git!(repo, ~w(checkout -q main))

      for {key, value} <- [smudge: "false", clean: "cat", required: "true"],
          do: git!(repo, ["config", "filter.broken.#{key}", value])

      assert %{"hasWorkingTreeChanges" => false} = watch(repo)

      assert {:error, %{"operation" => "vcs.switchRef"}} =
               Vcs.switch_ref(%{"cwd" => repo, "refName" => "other"})

      assert HalC2.Git.current_branch(repo) == "main"

      read_again(repo)

      assert_received {:hal_c2_vcs, ^repo,
                       %{"local" => %{"hasWorkingTreeChanges" => true} = local}}

      assert "b.txt" in Enum.map(local["workingTree"]["files"], & &1["path"])
    end

    # A checkout hook that fails leaves the worktree git made. The folder was watched
    # while it was no checkout yet.
    test "a new worktree", %{repo: repo, tmp_dir: dir} do
      hooks = Path.join(dir, "hooks")
      File.mkdir_p!(hooks)
      File.write!(Path.join(hooks, "post-checkout"), "#!/bin/sh\nexit 1\n")
      File.chmod!(Path.join(hooks, "post-checkout"), 0o755)
      git!(repo, ["config", "core.hooksPath", hooks])
      path = Path.join(dir, "worktree")
      File.mkdir_p!(path)
      assert %{"isRepo" => false} = watch(path)

      assert {:error, %{"operation" => "vcs.createWorktree"}} =
               Vcs.create_worktree(%{
                 "cwd" => repo,
                 "refName" => "main",
                 "newRefName" => "feature",
                 "path" => path
               })

      read_again(path)
      assert_received {:hal_c2_vcs, ^path, %{"local" => %{"refName" => "feature"}}}
    end

    # Git deletes what it can of a worktree before it reports what it could not.
    test "a worktree removal", %{repo: repo, tmp_dir: dir} do
      path = Path.join(dir, "worktree")
      git!(repo, ["worktree", "add", "-q", "-b", "feature", path])
      assert %{"hasWorkingTreeChanges" => false} = watch(path)

      cut_short(dir, ~s|*"worktree remove"*) for last; do :; done; rm "$last/a.txt"|)

      assert {:error, %{"operation" => "vcs.removeWorktree"}} =
               Vcs.remove_worktree(%{"cwd" => repo, "path" => path})

      read_again(path)
      assert_received {:hal_c2_vcs, ^path, %{"local" => %{"hasWorkingTreeChanges" => true}}}
    end

    test "an init", %{tmp_dir: dir} do
      fresh = Path.join(dir, "fresh")
      File.mkdir_p!(fresh)
      assert %{"isRepo" => false} = watch(fresh)
      cut_short(dir, ~s|*" init") git "$@"|)

      assert {:error, %{"operation" => "vcs.init"}} = Vcs.init(%{"cwd" => fresh})

      read_again(fresh)
      assert_received {:hal_c2_vcs, ^fresh, %{"local" => %{"isRepo" => true}}}
    end
  end

  # Watches `cwd` and answers the status its first read found, with that read over.
  # No timed fetch: it would read the checkout whether or not an action asked.
  defp watch(cwd) do
    :ok =
      HalC2.Settings.update(&Map.put(&1, "backgroundActivity", %{"profile" => "battery-saver"}))

    %{"local" => local} = HalC2.Vcs.Watch.subscribe(cwd, self())
    read_again(cwd)
    flush_vcs(cwd)
    local
  end

  # Ends the reads of `cwd` already asked for.
  defp read_again(cwd), do: HalC2.Test.VcsWatch.settle_cwd(cwd)

  # A git that does `run` in place of the command its `case` pattern matches, then fails.
  defp cut_short(dir, run) do
    stand_in(Path.join(dir, "git-cut-short"), run <> "; exit 128;;")
    on_exit(fn -> Application.delete_env(:hal_c2, :git_command) end)
  end

  test "refs: current first, remote mirrors hidden, remote-only branches trackable", %{
    repo: repo,
    other: other
  } do
    git!(other, ~w(checkout -q -b remote-only))
    git!(other, ~w(push -q -u origin remote-only))
    git!(repo, ~w(fetch -q))

    {:ok, %{"refName" => "feature"}} =
      Vcs.create_ref(%{"cwd" => repo, "refName" => "feature", "switchRef" => true})

    assert {:ok, %{"refs" => refs, "isRepo" => true, "totalCount" => 3}} =
             Vcs.list_refs(%{"cwd" => repo})

    assert [%{"name" => "feature", "current" => true} | _] = refs
    names = Enum.map(refs, & &1["name"])
    assert "main" in names and "origin/remote-only" in names
    refute "origin/main" in names

    assert {:ok, %{"refs" => [%{"name" => "origin/remote-only"}]}} =
             Vcs.list_refs(%{"cwd" => repo, "refKind" => "remote", "query" => "ONLY"})

    # Switching to a remote ref checks out a local branch tracking it.
    assert {:ok, %{"refName" => "remote-only"}} =
             Vcs.switch_ref(%{"cwd" => repo, "refName" => "origin/remote-only"})

    assert %{"hasUpstream" => true} = Vcs.remote_status(repo)
  end

  # A git that fails in a repository is not "no repository here", which offers to make one.
  test "refs git cannot read are an error with what git said", %{repo: repo} do
    File.write!(Path.join(repo, ".git/refs/heads/broken"), String.duplicate("1", 40) <> "\n")

    assert {:error, %{"_tag" => "GitCommandError", "detail" => detail}} =
             Vcs.list_refs(%{"cwd" => repo})

    assert detail =~ "missing object"
    assert detail =~ "refs/heads/broken"
  end

  test "a repository with a broken config is an error, not a folder without a repository",
       %{repo: repo} do
    File.write!(Path.join(repo, ".git/config"), "[bad\n", [:append])

    assert {:error, %{"_tag" => "GitCommandError", "detail" => detail}} =
             Vcs.list_refs(%{"cwd" => repo})

    assert detail =~ "bad config line"
  end

  test "a git that cannot be started is an error only where there is a repository",
       %{repo: repo} do
    plain = Path.join(outside_any_repository(), "plain")
    File.mkdir_p!(plain)
    previous = Application.get_env(:hal_c2, :git_command)
    Application.put_env(:hal_c2, :git_command, "/nonexistent/hal-c2-git")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :git_command, previous),
        else: Application.delete_env(:hal_c2, :git_command)
    end)

    assert {:ok, %{"isRepo" => false}} = Vcs.list_refs(%{"cwd" => plain})

    assert {:error, %{"detail" => "git could not be started" <> _}} =
             Vcs.list_refs(%{"cwd" => repo})
  end

  test "folders without a checkout list no refs and are no repository", %{repo: repo} do
    dir = outside_any_repository()
    plain = Path.join(dir, "plain")
    bare = Path.join(dir, "bare.git")
    # A worktree whose repository is gone.
    orphan = Path.join(dir, "orphan")
    Enum.each([plain, orphan], &File.mkdir_p!/1)
    File.write!(Path.join(orphan, ".git"), "gitdir: #{dir}/gone/.git/worktrees/orphan\n")
    git!(dir, ["init", "-q", "--bare", bare])

    for cwd <- [plain, bare, orphan, Path.join(repo, ".git"), Path.join(dir, "missing")] do
      assert {:ok, %{"isRepo" => false, "refs" => []}} = Vcs.list_refs(%{"cwd" => cwd})
    end
  end

  # `tmp_dir` is inside this checkout, which a folder in it would read as its own.
  defp outside_any_repository do
    dir = Path.join(System.tmp_dir!(), "hal-c2-refs-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  test "a remote ref without a commit date is listed after the ones that have it",
       %{repo: repo} do
    git!(repo, ~w(-c user.name=T -c user.email=t@example.com tag -a v1 -m v1))
    tag = repo |> git!(~w(rev-parse refs/tags/v1)) |> String.trim()
    git!(repo, ["update-ref", "refs/remotes/origin/v1", tag])
    git!(repo, ~w(update-ref refs/remotes/origin/topic main))

    assert {:ok, %{"refs" => refs}} = Vcs.list_refs(%{"cwd" => repo, "refKind" => "remote"})

    assert ["origin/v1", "origin/topic"] =
             refs |> Enum.map(& &1["name"]) |> Enum.reverse() |> Enum.take(2)
  end

  test "pull fast-forwards, and says when there is nothing to pull", %{repo: repo, other: other} do
    assert {:ok, %{"status" => "skipped_up_to_date"}} = Vcs.pull(%{"cwd" => repo})

    File.write!(Path.join(other, "b.txt"), "b\n")
    git!(other, ~w(add b.txt))
    commit!(other, "from other")
    git!(other, ~w(push -q))

    assert {:ok, %{"status" => "pulled", "refName" => "main", "upstreamRef" => "origin/main"}} =
             Vcs.pull(%{"cwd" => repo})

    assert File.exists?(Path.join(repo, "b.txt"))
  end

  test "a branch tracking a local branch pulls from it", %{repo: repo} do
    git!(repo, ~w(checkout -q -b topic --track main))
    git!(repo, ~w(checkout -q main))
    File.write!(Path.join(repo, "b.txt"), "b\n")
    git!(repo, ~w(add b.txt))
    commit!(repo, "on main")
    git!(repo, ~w(checkout -q topic))

    assert {:ok, %{"status" => "pulled", "refName" => "topic"}} = Vcs.pull(%{"cwd" => repo})
    assert File.exists?(Path.join(repo, "b.txt"))
  end

  test "a stale lock on another branch's remote-tracking ref does not fail the pull", %{
    repo: repo,
    other: other
  } do
    git!(other, ~w(push -q origin HEAD:refs/heads/elsewhere))
    git!(repo, ~w(fetch -q))
    File.write!(Path.join(other, "b.txt"), "b\n")
    git!(other, ~w(add b.txt))
    commit!(other, "from other")
    git!(other, ~w(push -q origin HEAD:main HEAD:elsewhere))
    File.write!(Path.join(repo, ".git/refs/remotes/origin/elsewhere.lock"), "")

    assert {:ok, %{"status" => "pulled"}} = Vcs.pull(%{"cwd" => repo})
    assert File.exists?(Path.join(repo, "b.txt"))
  end

  test "a lock failure on the branch's own upstream is still a failure", %{
    repo: repo,
    other: other
  } do
    File.write!(Path.join(other, "b.txt"), "b\n")
    git!(other, ~w(add b.txt))
    commit!(other, "from other")
    git!(other, ~w(push -q))
    File.write!(Path.join(repo, ".git/refs/remotes/origin/main.lock"), "")

    assert {:error, %{"detail" => detail}} = Vcs.pull(%{"cwd" => repo})
    assert detail =~ "lock"
    refute File.exists?(Path.join(repo, "b.txt"))
  end

  test "a background fetch leaves FETCH_HEAD to the user's own fetches", %{
    repo: repo,
    other: other
  } do
    git!(repo, ~w(fetch -q))
    fetch_head = Path.join(repo, ".git/FETCH_HEAD")
    before = File.read!(fetch_head)

    File.write!(Path.join(other, "b.txt"), "b\n")
    git!(other, ~w(add b.txt))
    commit!(other, "from other")
    git!(other, ~w(push -q))

    assert %{"behindCount" => 1} = Vcs.remote_status(repo, fetch: true)
    assert File.read!(fetch_head) == before
  end

  test "worktrees are created under the HAL-C2 home and removed again", %{
    repo: repo,
    tmp_dir: dir
  } do
    assert {:ok, %{"worktree" => %{"path" => path, "refName" => "wt/branch"}}} =
             Vcs.create_worktree(%{
               "cwd" => repo,
               "refName" => "main",
               "newRefName" => "wt/branch",
               "path" => nil
             })

    assert path == Path.join([dir, "home", "worktrees", "repo", "wt-branch"])
    assert File.exists?(Path.join(path, "a.txt"))

    assert {:ok, %{"refs" => refs}} = Vcs.list_refs(%{"cwd" => repo})
    assert %{"worktreePath" => ^path} = Enum.find(refs, &(&1["name"] == "wt/branch"))

    assert {:ok, nil} = Vcs.remove_worktree(%{"cwd" => repo, "path" => path})
    refute File.exists?(path)
    # Already gone is not an error.
    assert {:ok, nil} = Vcs.remove_worktree(%{"cwd" => repo, "path" => path})
  end

  # The pushed copy was looked for on `origin` alone, so a branch pushed to a remote of
  # another name was remade from the checkout's branch, without its commits.
  test "a deleted worktree's branch is remade from the primary remote's copy", %{
    repo: repo,
    tmp_dir: dir
  } do
    path = Path.join(dir, "again")
    git!(repo, ~w(remote rename origin upstream))
    git!(repo, ~w(switch -q -c fix/cart))
    commit!(repo, "cart", ~w(--allow-empty))
    pushed = git!(repo, ~w(rev-parse HEAD))
    git!(repo, ~w(push -q upstream fix/cart))
    git!(repo, ~w(switch -q main))
    git!(repo, ~w(branch -D fix/cart))

    assert {:ok, _} = Vcs.restore_worktree(repo, "fix/cart", path)
    assert git!(path, ~w(rev-parse HEAD)) == pushed
    assert git!(path, ~w(rev-parse --abbrev-ref @{upstream})) == "upstream/fix/cart\n"

    # A branch that is still there keeps the commits nobody pushed.
    commit!(path, "not pushed", ~w(--allow-empty))
    local = git!(path, ~w(rev-parse HEAD))
    File.rm_rf!(path)
    assert {:ok, _} = Vcs.restore_worktree(repo, "fix/cart", path)
    assert git!(path, ~w(rev-parse HEAD)) == local
  end

  describe "a worktree folder left without its checkout" do
    setup %{repo: repo} do
      path = Path.join(HalC2.WorktreeLocation.default(), "repo/left")
      git!(repo, ["worktree", "add", "-q", "-b", "left", path])
      commit!(path, "work", ~w(--allow-empty))
      File.write!(Path.join(path, "a.txt"), "edited\n")
      File.write!(Path.join(path, "new.txt"), "new\n")
      head = git!(path, ~w(rev-parse HEAD))
      File.rm!(Path.join(path, ".git"))
      {:ok, path: path, head: head}
    end

    test "gets one around the files in it", %{repo: repo, path: path, head: head} do
      assert Vcs.leftover?(path, "left")

      assert {:ok, %{"worktree" => %{"path" => ^path}}} =
               Vcs.reattach_worktree(repo, "left", path)

      refute Vcs.leftover?(path, "left")
      assert git!(path, ~w(rev-parse HEAD)) == head
      assert git!(path, ~w(symbolic-ref --short HEAD)) == "left\n"
      assert git!(path, ~w(status --porcelain)) == " M a.txt\n?? new.txt\n"
      assert_alone(repo, path)
    end

    test "gets a branch that is gone again too", %{repo: repo, path: path} do
      git!(repo, ~w(worktree prune))
      git!(repo, ~w(branch -D left))
      assert {:ok, _} = Vcs.reattach_worktree(repo, "left", path)
      assert git!(path, ~w(symbolic-ref --short HEAD)) == "left\n"
      assert File.read!(Path.join(path, "a.txt")) == "edited\n"
    end

    test "is as it was when the branch is checked out elsewhere",
         %{repo: repo, path: path, tmp_dir: dir} do
      git!(repo, ~w(worktree prune))
      git!(repo, ["worktree", "add", "-q", Path.join(dir, "taken"), "left"])
      assert {:error, _} = Vcs.reattach_worktree(repo, "left", path)
      assert_as_it_was(path)
      assert git!(repo, ~w(worktree list --porcelain)) =~ "taken"
    end

    # The checkout has moved in by then, and has to move out again.
    test "is as it was when git does not take the checkout in its new place",
         %{repo: repo, path: path, tmp_dir: dir} do
      stand_in(Path.join(dir, "git-refusing"), ~s|*"worktree repair"*) exit 1;;|)
      on_exit(fn -> Application.delete_env(:hal_c2, :git_command) end)
      assert {:error, _} = Vcs.reattach_worktree(repo, "left", path)
      assert_as_it_was(path)
      refute git!(repo, ~w(worktree list --porcelain)) =~ "refs/heads/left"
      assert git!(repo, ~w(branch --list left)) =~ "left"
    end

    # The storage sweep's deletion keeps a merged branch's commits, which may be nowhere else.
    test "leaves a merged branch that came back for it, when git does not take the checkout",
         %{repo: repo, path: path, head: head, tmp_dir: dir} do
      git!(repo, ~w(worktree prune))
      assert :ok = Vcs.delete_merged_branch(repo, "left", String.trim(head))
      assert git!(repo, ~w(branch --list left)) == ""

      stand_in(Path.join(dir, "git-refusing"), ~s|*"worktree repair"*) exit 1;;|)
      on_exit(fn -> Application.delete_env(:hal_c2, :git_command) end)
      assert {:error, _} = Vcs.reattach_worktree(repo, "left", path)
      assert_as_it_was(path)
      assert git!(repo, ~w(rev-parse left)) == head
    end

    test "takes over from an MC that stopped halfway", %{repo: repo, path: path} do
      git!(repo, ~w(worktree prune))
      beside = path <> ".hal-c2-checkout"
      git!(repo, ["worktree", "add", "-q", "--no-checkout", "--lock", beside, "left"])
      assert {:ok, _} = Vcs.reattach_worktree(repo, "left", path)
      assert git!(path, ~w(status --porcelain)) == " M a.txt\n?? new.txt\n"
      assert_alone(repo, path)
    end

    test "is told from a folder of a checkout, and from one that is gone",
         %{repo: repo, path: path} do
      # In a checkout around the worktrees folder, and in the project's own.
      git!(Path.dirname(HalC2.WorktreeLocation.default()), ~w(init -q))
      assert Vcs.leftover?(path, "left")
      inside = Path.join(repo, ".worktrees/left")
      File.mkdir_p!(inside)
      File.write!(Path.join(inside, "new.txt"), "new\n")
      assert Vcs.leftover?(inside, "left")

      refute Vcs.leftover?(inside, "main")
      git!(repo, ~w(add .worktrees))
      refute Vcs.leftover?(inside, "left")
      refute Vcs.leftover?(repo, "left")
      refute Vcs.leftover?(Path.join(repo, "gone"), "left")
    end

    # Upstream #34894.
    test "gets the branch's files it lacks for a turn, and keeps the ones it has",
         %{repo: repo, path: path} do
      add_files(repo)
      assert {:ok, _} = Vcs.reattach_worktree(repo, "left", path, fill: true)
      assert File.read!(Path.join(path, "lib/é b.txt")) == "branch\n"
      assert git!(path, ~w(status --porcelain)) == " M a.txt\n M new.txt\n"
      assert File.read!(Path.join(path, "new.txt")) == "new\n"
      assert_alone(repo, path)
    end

    test "is as it was when its files cannot be checked out",
         %{repo: repo, path: path, tmp_dir: dir} do
      add_files(repo)
      stand_in(Path.join(dir, "git-refusing"), ~s|*"checkout-index"*) exit 1;;|)
      on_exit(fn -> Application.delete_env(:hal_c2, :git_command) end)
      assert {:error, _} = Vcs.reattach_worktree(repo, "left", path, fill: true)
      assert_as_it_was(path)
      refute git!(repo, ~w(worktree list --porcelain)) =~ "refs/heads/left"
    end

    test "is told from a plain folder a thread works in", %{repo: repo, path: path, tmp_dir: dir} do
      assert Vcs.lost_checkout?(repo, path, "left")
      git!(repo, ~w(worktree prune))
      assert Vcs.lost_checkout?(repo, path, "left")
      # The folder the MC keeps its worktrees in is none itself.
      refute Vcs.lost_checkout?(repo, HalC2.WorktreeLocation.default(), "left")

      # Elsewhere, only what git still has as a worktree of the checkout.
      own = Path.join(dir, "own")
      git!(repo, ["worktree", "add", "-q", "-b", "own", own])
      File.rm!(Path.join(own, ".git"))
      assert Vcs.lost_checkout?(repo, own, "own")
      git!(repo, ~w(worktree prune))
      assert Vcs.leftover?(own, "own")
      refute Vcs.lost_checkout?(repo, own, "own")
    end

    # The branch gains a file the folder lacks, and one it has its own of.
    defp add_files(repo) do
      git!(repo, ~w(worktree prune))
      git!(repo, ~w(checkout -q left))
      File.mkdir_p!(Path.join(repo, "lib"))
      File.write!(Path.join(repo, "lib/é b.txt"), "branch\n")
      File.write!(Path.join(repo, "new.txt"), "branch\n")
      git!(repo, ~w(add -A))
      commit!(repo, "files")
      git!(repo, ~w(checkout -q main))
    end

    defp assert_as_it_was(path) do
      assert Enum.sort(File.ls!(path)) == ~w(a.txt new.txt)
      assert File.read!(Path.join(path, "a.txt")) == "edited\n"
      refute File.exists?(path <> ".hal-c2-checkout")
    end

    defp assert_alone(repo, path) do
      refute File.exists?(path <> ".hal-c2-checkout")
      refute git!(repo, ~w(worktree list --porcelain)) =~ ~r/^(locked|prunable)/m
      assert git!(repo, ~w(worktree list)) =~ path <> " "
    end
  end

  # Git resolves a relative path against the repository, and so do the MC's checks.
  test "a relative worktree path is the repository's", %{repo: repo, tmp_dir: dir} do
    assert {:ok, %{"worktree" => %{"path" => path}}} =
             Vcs.create_worktree(%{
               "cwd" => repo,
               "refName" => "main",
               "newRefName" => "rel",
               "path" => "../rel-wt"
             })

    assert path == Path.join(dir, "rel-wt")
    assert File.exists?(Path.join(path, "a.txt"))

    assert {:ok, nil} = Vcs.remove_worktree(%{"cwd" => repo, "path" => "../rel-wt"})
    refute File.exists?(path)
  end

  test "a long branch's folder keeps its start, whole characters, and a hash of the branch",
       %{repo: repo} do
    long = &(String.duplicate("a", 45) <> &1)
    one = Path.basename(elem(Vcs.worktree_path(repo, long.("/one")), 1))
    two = Path.basename(elem(Vcs.worktree_path(repo, long.("/two")), 1))

    assert String.length(one) == 40 and String.length(two) == 40
    assert String.starts_with?(one, String.duplicate("a", 31) <> "-")
    assert one != two

    emoji = Path.basename(elem(Vcs.worktree_path(repo, "a" <> String.duplicate("😀", 60)), 1))
    assert String.valid?(emoji) and String.length(emoji) == 40
    assert Path.basename(elem(Vcs.worktree_path(repo, "fix/cart"), 1)) == "fix-cart"
  end

  test "a folder another branch's or repository's worktree has gets a hash",
       %{repo: repo, tmp_dir: dir} do
    made = fn cwd, branch ->
      {:ok, %{"worktree" => %{"path" => path}}} =
        Vcs.create_worktree(%{"cwd" => cwd, "refName" => "main", "newRefName" => branch})

      Path.basename(path)
    end

    assert made.(repo, "feat/a") == "feat-a"
    assert made.(repo, "feat-a") =~ ~r/^feat-a-[0-9a-f]{8}$/
    # One folder on macOS and Windows.
    assert made.(repo, "Feat/A") =~ ~r/^Feat-A-[0-9a-f]{8}$/

    # The branch's own worktree does not make its folder another one.
    assert Path.basename(elem(Vcs.worktree_path(repo, "feat/a"), 1)) == "feat-a"

    same_name = Path.join(dir, "elsewhere/repo")
    git!(dir, ["clone", "-q", Path.join(dir, "origin.git"), same_name])
    assert made.(same_name, "feat/a") =~ ~r/^feat-a-[0-9a-f]{8}$/
  end

  # Git takes an empty folder and refuses one with files; neither is another worktree.
  test "a folder that is no checkout keeps the plain name", %{repo: repo} do
    {:ok, path} = Vcs.worktree_path(repo, "fix/cart")
    File.mkdir_p!(path)
    assert {:ok, ^path} = Vcs.worktree_path(repo, "fix/cart")
    File.write!(Path.join(path, "notes.txt"), "mine")
    assert {:ok, ^path} = Vcs.worktree_path(repo, "fix/cart")
  end

  test "a rename under an existing branch's path is flattened", %{repo: repo} do
    git!(repo, ~w(branch hal-c2))
    git!(repo, ~w(branch temp))
    assert {:ok, "hal-c2-fix-cart"} = Vcs.rename_branch(repo, "temp", "hal-c2/fix-cart")
    assert {:ok, "feature/cart"} = Vcs.rename_branch(repo, "hal-c2-fix-cart", "feature/cart")
  end

  test "two titles that make the same branch name each get a branch", %{repo: repo} do
    [one, two] =
      Enum.map(["fix/Café", "fix/cafe"], &HalC2.TextGeneration.branch_fragment/1)

    assert one == two
    for n <- 1..2, do: git!(repo, ["branch", "temp-#{n}"])
    assert {:ok, "fix/cafe"} = Vcs.rename_branch(repo, "temp-1", one)
    assert {:ok, "fix/cafe-1"} = Vcs.rename_branch(repo, "temp-2", two)
  end

  # `:global`'s lock let waiters retry after random sleeps of up to 8 s, in any order: a
  # dozen threads launched at once in one repository left one waiting past a scenario's
  # patience before its worktree was made.
  test "renames waiting on one repository take their turns in the order they asked",
       %{repo: repo} do
    lease = start_supervised!(HalC2.WorkspaceLease)
    test = self()
    for n <- 0..4, do: git!(repo, ["branch", "temp-#{n}"])
    :erlang.trace(lease, true, [:receive])

    rename = fn n, on_name ->
      spawn(fn ->
        send(test, {:renamed, n, Vcs.rename_branch(repo, "temp-#{n}", "fix-#{n}", on_name)})
      end)
    end

    # The first holds the turn until told to go on.
    first =
      rename.(0, fn _ ->
        send(test, :holding)
        receive do: (:go -> :ok)
      end)

    assert_receive :holding

    for n <- 1..4 do
      pid = rename.(n, fn _ -> send(test, {:turn, n}) end)
      assert_receive {:trace, ^lease, :receive, {:"$gen_call", {^pid, _}, {:acquire, _}}}
    end

    :erlang.trace(lease, false, [:receive])
    send(first, :go)

    turns = for _ <- 1..4, do: receive(do: ({:turn, n} -> n))
    assert turns == [1, 2, 3, 4]

    # Each rename's own reply, however long its git takes after its turn: a fixed
    # wait failed on a slow runner with the last rename still running.
    for n <- 0..4, do: assert({:ok, _} = receive(do: ({:renamed, ^n, result} -> result)))
  end

  test "watchers get a snapshot, then only what changed", %{repo: repo} do
    assert %{"_tag" => "snapshot", "local" => %{"hasWorkingTreeChanges" => false}} =
             HalC2.Vcs.Watch.subscribe(repo, self())

    File.write!(Path.join(repo, "a.txt"), "changed\n")
    :ok = HalC2.Vcs.Watch.refresh(repo)

    assert_receive {:hal_c2_vcs, ^repo,
                    %{"_tag" => "localUpdated", "local" => %{"hasWorkingTreeChanges" => true}}},
                   2_000

    # Nothing changed, so nothing is sent.
    :ok = HalC2.Vcs.Watch.refresh(repo)
    HalC2.Test.VcsWatch.settle_cwd(repo)
    refute_received {:hal_c2_vcs, _, _}
  end

  # Removed and made again with git, so only the watch's own looks find out.
  test "the watch of a removed worktree closes, and opens with a new one at its path",
       %{repo: repo, tmp_dir: dir} do
    path = Path.join(dir, "watched")
    git!(repo, ["worktree", "add", "-q", "-b", "one", path])
    assert %{"local" => %{"refName" => "one"}} = HalC2.Vcs.Watch.subscribe(path, self())
    [{watch, _}] = Registry.lookup(HalC2.Vcs.Registry, path)

    git!(repo, ["worktree", "remove", path])
    send(watch, :fetch)
    assert_receive {:hal_c2_vcs, ^path, %{"local" => %{"isRepo" => false}}}, 5_000
    assert %{closed: true, timer: nil, reading: nil} = :sys.get_state(watch)
    send(watch, :fetch)
    assert %{closed: true, timer: nil, reading: nil} = :sys.get_state(watch)

    git!(repo, ["worktree", "add", "-q", "-b", "two", path])

    assert %{"local" => %{"isRepo" => true, "refName" => "two"}} =
             HalC2.Vcs.Watch.subscribe(path, self(), "second")

    assert %{closed: false, timer: {_, _}} = :sys.get_state(watch)
    assert_receive {:hal_c2_vcs, ^path, %{"local" => %{"refName" => "two"}}}, 5_000
  end

  # Git keeps the git directory of a worktree whose folder was deleted, until it prunes.
  test "the watch of a worktree whose folder was deleted closes", %{repo: repo, tmp_dir: dir} do
    path = Path.join(dir, "deleted")
    git!(repo, ["worktree", "add", "-q", "-b", "one", path])
    assert %{"local" => %{"refName" => "one"}} = HalC2.Vcs.Watch.subscribe(path, self())
    [{watch, _}] = Registry.lookup(HalC2.Vcs.Registry, path)

    File.rm_rf!(path)
    send(watch, :fetch)
    HalC2.Test.VcsWatch.settle(watch)
    assert %{closed: true, timer: nil, reading: nil} = :sys.get_state(watch)
    assert_received {:hal_c2_vcs, ^path, %{"local" => %{"isRepo" => false}}}
  end

  test "a new branch started from a remote ref has no upstream", %{repo: repo} do
    assert {:ok, %{"worktree" => %{"path" => path}}} =
             Vcs.create_worktree(%{
               "cwd" => repo,
               "refName" => "origin/main",
               "newRefName" => "wt/from-origin",
               "path" => nil
             })

    {out, status} =
      System.cmd("git", ~w(rev-parse --abbrev-ref @{upstream}), cd: path, stderr_to_stdout: true)

    assert status != 0, "it tracks #{out}"
  end

  test "a checkout stopped by the time limit keeps a branch that was already there", %{
    repo: repo,
    tmp_dir: dir
  } do
    git!(repo, ~w(branch kept))
    git = Path.join(dir, "git-hangs")

    File.write!(
      git,
      "#!/bin/sh\ncase \"$*\" in *\"worktree add\"*) exec sleep 120;; esac\nexec git \"$@\"\n"
    )

    File.chmod!(git, 0o755)
    Application.put_env(:hal_c2, :git_command, git)
    Application.put_env(:hal_c2, :worktree_timeout, 300)

    on_exit(fn ->
      Application.delete_env(:hal_c2, :git_command)
      Application.delete_env(:hal_c2, :worktree_timeout)
    end)

    assert {:error, _} =
             Vcs.create_worktree(%{
               "cwd" => repo,
               "refName" => "main",
               "newRefName" => "kept",
               "path" => Path.join(dir, "free")
             })

    assert git!(repo, ~w(branch --list kept)) =~ "kept"
  end

  # Git's auto maintenance after another thread's fetch pruned the entry `git worktree add`
  # had made and not yet locked, or another add's entry was not yet written when this add
  # read it; the add failed where a second one goes through.
  for {race, message} <- [
        pruned:
          "fatal: could not open '.git/worktrees/x/locked' for writing: No such file or directory",
        unwritten: "fatal: failed to read .git/worktrees/hal-c2-008893f5/commondir: Success"
      ] do
    test "a worktree add that lost the #{race} entry race is added again", %{
      repo: repo,
      tmp_dir: dir
    } do
      add_after_race(repo, dir, unquote(message))
    end
  end

  defp add_after_race(repo, dir, message) do
    git = Path.join(dir, "git-pruned")

    # The first add fails as git does then: its branch made, its entry gone.
    File.write!(git, """
    #!/bin/sh
    case "$*" in *"worktree add"*)
      if [ ! -e "$0.failed" ]; then
        touch "$0.failed"
        for arg; do shift; [ "$arg" = "-b" ] && break; done
        git branch "$1" "$3"
        echo "#{message}" >&2
        exit 128
      fi;;
    esac
    exec git "$@"
    """)

    File.chmod!(git, 0o755)
    Application.put_env(:hal_c2, :git_command, git)
    on_exit(fn -> Application.delete_env(:hal_c2, :git_command) end)

    assert {:ok, %{"worktree" => %{"path" => path, "refName" => "pruned"}}} =
             Vcs.create_worktree(%{
               "cwd" => repo,
               "refName" => "main",
               "newRefName" => "pruned",
               "path" => Path.join(dir, "pruned")
             })

    assert File.exists?(git <> ".failed")
    assert git!(path, ~w(branch --show-current)) == "pruned\n"

    # Into a folder that was there already, the branch the failed add made goes too.
    File.rm!(git <> ".failed")
    existing = Path.join(dir, "existing")
    File.mkdir_p!(existing)

    assert {:ok, %{"worktree" => %{"path" => ^existing}}} =
             Vcs.create_worktree(%{
               "cwd" => repo,
               "refName" => "main",
               "newRefName" => "pruned-again",
               "path" => existing
             })

    assert File.exists?(git <> ".failed")
    assert git!(existing, ~w(branch --show-current)) == "pruned-again\n"
  end

  test "refs answer for a primary remote that is not called origin", %{repo: repo} do
    git!(repo, ~w(remote rename origin github))

    assert {:ok, %{"hasPrimaryRemote" => true, "refs" => refs}} =
             Vcs.list_refs(%{
               "cwd" => repo,
               "refKind" => "remote",
               "includeMatchingRemoteRefs" => true
             })

    assert %{"remoteName" => "github", "isDefault" => true} =
             Enum.find(refs, &(&1["name"] == "github/main"))
  end

  # A branch look-up that reads the host tells the sync sweep what it saw, naming the
  # repository the host named (here `acme/app`, not the `alice/app` origin). Which
  # links that syncs is the sweep's to decide (`HalC2.PullRequests.Sync.seen/1`). A
  # held answer is no read, so it tells nothing.
  test "a branch look-up tells the sync sweep what the host said", %{repo: repo} do
    git!(repo, ~w(remote set-url origin https://github.com/alice/app.git))

    test = self()
    sync = HalC2.Pump.spawn(__MODULE__.SyncDummy, test)
    Process.register(sync, HalC2.PullRequests.Sync)
    on_exit(fn -> if Process.alive?(sync), do: Process.exit(sync, :kill) end)

    fetch = fn _cwd, _branch ->
      {:ok,
       %{
         "number" => 12,
         "state" => "open",
         "url" => "https://github.com/acme/app/pull/12"
       }}
    end

    start_supervised!(
      {HalC2.PullRequests.Branches,
       fetch: fetch, fetch_open: fn _cwd, _host, _repo -> {:ok, %{pulls: [], complete: true}} end}
    )

    seen = [
      %{"host" => "github.com", "repository" => "acme/app", "number" => 12, "state" => "open"}
    ]

    publish!(repo, "feature/x")
    assert %{"number" => 12} = Vcs.branch_pull_request(repo, "feature/x")
    assert_receive {:sync_cast, {:seen, ^seen}}

    assert %{"number" => 12} = Vcs.branch_pull_request(repo, "feature/x")
    refute_receive {:sync_cast, _}, 100

    :ok = HalC2.PullRequests.Branches.forget(repo)
    assert %{"number" => 12} = Vcs.branch_pull_request(repo, "feature/x")
    assert_receive {:sync_cast, {:seen, ^seen}}
  end

  # The repository's open list is read once for every checkout polling it, so only
  # one poll per cache window reads the host. That one tells of every open pull request
  # the list holds, whichever branch it heads.
  test "a pooled read tells of every pull request in the open list once for all polling branches",
       %{repo: repo} do
    git!(repo, ~w(remote set-url origin https://github.com/acme/app.git))

    test = self()
    sync = HalC2.Pump.spawn(__MODULE__.SyncDummy, test)
    Process.register(sync, HalC2.PullRequests.Sync)
    on_exit(fn -> if Process.alive?(sync), do: Process.exit(sync, :kill) end)

    open = fn number, branch ->
      %{
        "number" => number,
        "state" => "open",
        "headRef" => branch,
        "crossRepository" => false,
        "url" => "https://github.com/acme/app/pull/#{number}"
      }
    end

    start_supervised!(
      {HalC2.PullRequests.Branches,
       fetch: fn _cwd, _branch -> {:ok, nil} end,
       fetch_open: fn _cwd, _host, _repo ->
         {:ok, %{pulls: [open.(12, "feature/y"), open.(13, "feature/z")], complete: true}}
       end}
    )

    # Pushed: a branch never pushed has no pull request to ask for.
    for branch <- ~w(feature/x feature/y), do: publish!(repo, branch)

    # The first poll reads the open list but heads none of its pull requests; it still
    # tells of both.
    assert Vcs.branch_pull_request(repo, "feature/x") == nil

    assert_receive {:sync_cast,
                    {:seen,
                     [
                       %{"repository" => "acme/app", "number" => 12, "state" => "open"},
                       %{"repository" => "acme/app", "number" => 13, "state" => "open"}
                     ]}}

    refute_receive {:sync_cast, _}, 100

    # The next poll hits the held list and has nothing to tell.
    assert %{"number" => 12} = Vcs.branch_pull_request(repo, "feature/y")
    refute_receive {:sync_cast, _}, 100
  end

  test "branch status pools open pull requests across branches and falls back when absent",
       %{repo: repo, tmp_dir: dir} do
    git!(repo, ~w(remote set-url origin https://github.com/acme/app.git))
    start_supervised!(HalC2.PullRequests.Branches)

    rules = Path.join(dir, "gh-rules.json")
    log = Path.join(dir, "gh.log")
    prev_cmd = Application.get_env(:hal_c2, :gh_command)
    prev_rules = System.get_env("FAKE_GH_RULES")
    prev_log = System.get_env("FAKE_GH_LOG")

    on_exit(fn ->
      if prev_cmd,
        do: Application.put_env(:hal_c2, :gh_command, prev_cmd),
        else: Application.delete_env(:hal_c2, :gh_command)

      if prev_rules,
        do: System.put_env("FAKE_GH_RULES", prev_rules),
        else: System.delete_env("FAKE_GH_RULES")

      if prev_log,
        do: System.put_env("FAKE_GH_LOG", prev_log),
        else: System.delete_env("FAKE_GH_LOG")
    end)

    Application.put_env(:hal_c2, :gh_command, @fake_gh)
    System.put_env("FAKE_GH_RULES", rules)
    System.put_env("FAKE_GH_LOG", log)

    open_pulls =
      for {n, branch} <- [{1, "feat/one"}, {2, "feat/two"}, {3, "feat/three"}] do
        %{
          "number" => n,
          "title" => "PR #{n}",
          "url" => "https://github.com/acme/app/pull/#{n}",
          "baseRefName" => "main",
          "headRefName" => branch,
          "state" => "OPEN",
          "isDraft" => false,
          "isCrossRepository" => false,
          "updatedAt" => "2026-08-24T00:00:00Z"
        }
      end

    merged_pr = %{
      "number" => 4,
      "title" => "PR 4",
      "url" => "https://github.com/acme/app/pull/4",
      "baseRefName" => "main",
      "headRefName" => "feat/merged",
      "state" => "MERGED",
      "isDraft" => false,
      "isCrossRepository" => false,
      "updatedAt" => "2026-08-24T00:00:00Z"
    }

    File.write!(
      rules,
      JSON.encode!([
        %{"args" => ["pr list", "--head feat/merged"], "stdout" => [merged_pr]},
        %{"repository" => "acme/app", "pulls" => open_pulls}
      ])
    )

    for {n, branch} <- [{1, "feat/one"}, {2, "feat/two"}, {3, "feat/three"}] do
      git!(repo, ["checkout", "-q", "-b", branch, "main"])
      publish!(repo, branch)
      status = Vcs.remote_status(repo, pr: true)
      assert status["pr"]["number"] == n
      assert status["pr"]["state"] == "open"
    end

    assert length(gh_calls(log, &((&1["stdin"] || "") =~ "PullRequestListOpen"))) == 1
    assert gh_calls(log, &(Enum.join(&1["args"], " ") =~ "pr list")) == []

    # A branch with no open pull request still gets its one per-branch look-up.
    git!(repo, ["checkout", "-q", "-b", "feat/merged", "main"])
    publish!(repo, "feat/merged")
    status = Vcs.remote_status(repo, pr: true)
    assert status["pr"]["number"] == 4
    assert status["pr"]["state"] == "merged"

    assert length(gh_calls(log, &((&1["stdin"] || "") =~ "PullRequestListOpen"))) == 1
    pr_list_calls = gh_calls(log, &(Enum.join(&1["args"], " ") =~ "pr list"))
    assert length(pr_list_calls) == 1
    assert Enum.join(hd(pr_list_calls)["args"], " ") =~ "--head feat/merged"
  end

  # hal-c2#3895: a remote was GitHub's when "github.com" stood anywhere in its address.
  describe "a branch's pull request on GitHub" do
    setup %{repo: repo, tmp_dir: dir} do
      git!(repo, ~w(checkout -q -b feature/x))
      publish!(repo, "feature/x")

      for tool <- ~w(ssh glab fj tea az)a,
          do: put_app_env(:"#{tool}_command", Path.join(dir, "no-#{tool}"))

      put_os_env("GH_CONFIG_DIR", dir)
      put_os_env("HOME", dir)
      File.write!(Path.join(dir, "hosts.yml"), "code.example.test:\n    user: octo\n")
      HalC2.PullRequests.invalidate(%{})

      test = self()

      start_supervised!(
        {HalC2.PullRequests.Branches,
         fetch: fn _cwd, branch ->
           send(test, {:asked, :checkout})
           {:ok, open_pull(7, branch)}
         end,
         fetch_open: fn _cwd, host, repository ->
           send(test, {:asked, {host, repository}})
           {:ok, %{pulls: [open_pull(7, "feature/x")], complete: true}}
         end}
      )

      :ok
    end

    defp found(repo, url) do
      git!(repo, ["remote", "set-url", "origin", url])
      HalC2.PullRequests.Branches.forget()
      pr = Vcs.remote_status(repo, pr: true)["pr"]

      receive do
        {:asked, whom} -> {pr["number"], whom}
      after
        0 -> pr
      end
    end

    test "is read from an Enterprise server gh is signed in to, whatever its name",
         %{repo: repo} do
      asked = {7, {"code.example.test", "acme/app"}}
      assert found(repo, "https://code.example.test/acme/app.git") == asked
      assert found(repo, "git@code.example.test:acme/two.git") |> elem(0) == 7
    end

    test "is read through the SSH names github.com goes by", %{repo: repo, tmp_dir: dir} do
      ssh = Path.join(dir, "ssh")
      File.write!(ssh, "#!/bin/sh\necho 'hostname ssh.github.com'\n")
      File.chmod!(ssh, 0o755)
      put_app_env(:ssh_command, ssh)

      for {url, n} <-
            Enum.with_index([
              "git@github.com-work:acme/app",
              "ssh://git@ssh.github.com:443/acme/app",
              "https://www.github.com/acme/app",
              "work:acme/app"
            ]) do
        assert {url, {7, :checkout}} == {url, found(repo, "#{url}#{n}.git")}
      end
    end

    test "is not asked for on a host that only has its name in the address", %{repo: repo} do
      for url <- [
            "https://github.com.evil.example/acme/app.git",
            "git@github.com.evil.example:acme/app.git",
            "https://github.com-work/acme/app.git",
            "https://evil.example/github.com/app.git",
            "https://github.com@evil.example/acme/app.git",
            "https://github.example.test/acme/app.git",
            "https://code.example.test.evil.example/acme/app.git"
          ] do
        assert {url, nil} == {url, found(repo, url)}
      end
    end
  end

  # Upstream #28494: squash and rebase merges land new commits, so the branch's own were
  # counted as unshipped for good.
  describe "a branch whose pull request was merged" do
    setup %{repo: repo, tmp_dir: dir} do
      git!(repo, ~w(checkout -q -b feat/tax))
      File.write!(Path.join(repo, "tax.txt"), "tax\n")
      git!(repo, ~w(add tax.txt))
      commit!(repo, "tax")
      git!(repo, ~w(push -q -u origin feat/tax))

      # Squash-merged on the host: a new commit on main with the branch's tree.
      git!(repo, ~w(checkout -q main))
      git!(repo, ~w(merge -q --squash feat/tax))
      commit!(repo, "tax (#4)")
      git!(repo, ~w(push -q origin main))
      git!(repo, ~w(checkout -q feat/tax))

      rules = Path.join(dir, "gh-rules.json")
      put_app_env(:gh_command, @fake_gh)
      put_os_env("FAKE_GH_RULES", rules)
      put_os_env("FAKE_GH_LOG", Path.join(dir, "gh.log"))
      start_supervised!(HalC2.PullRequests.Branches)

      head = String.trim(git!(repo, ~w(rev-parse HEAD)))

      listed = fn pull ->
        File.write!(
          rules,
          JSON.encode!([
            %{
              "args" => ["pr list"],
              "stdout" => [
                Map.merge(
                  %{
                    "number" => 4,
                    "title" => "tax",
                    "url" => "https://github.com/acme/app/pull/4",
                    "baseRefName" => "main",
                    "headRefName" => "feat/tax",
                    "headRefOid" => head,
                    "state" => "MERGED",
                    "isDraft" => false,
                    "isCrossRepository" => false,
                    "updatedAt" => "2026-08-24T00:00:00Z"
                  },
                  pull
                )
              ]
            },
            %{"repository" => "acme/app", "pulls" => []}
          ])
        )
      end

      listed.(%{})
      %{listed: listed, log: Path.join(dir, "gh.log")}
    end

    test "has nothing to ship, its remote branch kept or deleted", %{repo: repo} do
      on_github!(repo)

      assert %{"pr" => %{"state" => "merged"}, "hasUpstream" => true} =
               status = Vcs.remote_status(repo, pr: true)

      assert %{"aheadCount" => 0, "aheadOfDefaultCount" => 0} = status

      tracked = String.trim(git!(repo, ~w(rev-parse --symbolic-full-name @{upstream})))
      sha = String.trim(git!(repo, ["rev-parse", tracked]))
      git!(repo, ["update-ref", "-d", tracked])

      assert %{"pr" => %{"state" => "merged"}, "aheadCount" => 0, "aheadOfDefaultCount" => 0} =
               Vcs.remote_status(repo, pr: true)

      git!(repo, ["update-ref", tracked, sha])
      git!(repo, ~w(branch -q --unset-upstream))

      assert %{"hasUpstream" => false, "aheadCount" => 0, "aheadOfDefaultCount" => 0} =
               Vcs.remote_status(repo, pr: true)
    end

    test "has a commit made after the merge to ship", %{repo: repo} do
      on_github!(repo)
      File.write!(Path.join(repo, "more.txt"), "more\n")
      git!(repo, ~w(add more.txt))
      commit!(repo, "more")

      assert %{"pr" => %{"state" => "merged"}, "aheadCount" => 1, "aheadOfDefaultCount" => 2} =
               Vcs.remote_status(repo, pr: true)
    end

    test "still has its commits to ship when it is open, closed or merged elsewhere", %{
      repo: repo,
      listed: listed
    } do
      on_github!(repo)

      for pull <- [
            %{"state" => "OPEN"},
            %{"state" => "CLOSED"},
            %{"baseRefName" => "release"},
            %{"headRefOid" => nil}
          ] do
        listed.(pull)

        assert %{"pr" => %{"number" => 4}, "aheadOfDefaultCount" => 1} =
                 Vcs.remote_status(repo, pr: :fresh),
               inspect(pull)
      end
    end

    # The watcher reads the counts on every change and the pull request now and then, and
    # joins the two.
    test "has nothing to ship once its watcher finds it merged, however often it is read", %{
      repo: repo,
      listed: listed,
      log: log
    } do
      on_github!(repo)
      listed.(%{"state" => "OPEN"})
      HalC2.Vcs.Watch.subscribe(repo, self())
      [{pid, _}] = Registry.lookup(HalC2.Vcs.Registry, repo)

      assert %{remote: %{"pr" => %{"state" => "open"}, "aheadOfDefaultCount" => 1}} =
               HalC2.Test.VcsWatch.settle(pid)

      listed.(%{})
      %{"pr" => merged} = found = Vcs.remote_status(repo, pr: :fresh)
      asked = length(gh_calls(log, fn _ -> true end))
      GenServer.cast(pid, {:pr_found, "feat/tax", found, HalC2.Vcs.Watch.stamp()})

      assert %{remote: %{"pr" => %{"state" => "merged"}, "aheadOfDefaultCount" => 0}} =
               HalC2.Test.VcsWatch.settle(pid)

      :ok = HalC2.Vcs.Watch.refresh(repo)

      assert %{remote: %{"pr" => ^merged, "aheadCount" => 0, "aheadOfDefaultCount" => 0}} =
               HalC2.Test.VcsWatch.settle(pid)

      File.write!(Path.join(repo, "more.txt"), "more\n")
      git!(repo, ~w(add more.txt))
      commit!(repo, "more")
      :ok = HalC2.Vcs.Watch.refresh(repo)

      assert %{remote: %{"pr" => ^merged, "aheadCount" => 1, "aheadOfDefaultCount" => 2}} =
               HalC2.Test.VcsWatch.settle(pid)

      assert length(gh_calls(log, fn _ -> true end)) == asked
    end
  end

  defp on_github!(repo),
    do: git!(repo, ~w(remote set-url origin https://github.com/acme/app.git))

  describe "asking GitHub again after a failure" do
    setup %{repo: repo} do
      git!(repo, ~w(remote set-url origin https://github.com/acme/app.git))
      git!(repo, ~w(checkout -q -b feature/x))
      publish!(repo, "feature/x")

      clock = :atomics.new(1, signed: true)
      put_app_env(:github_clock, fn -> :atomics.get(clock, 1) end)
      %{pass: &:atomics.add(clock, 1, &1)}
    end

    # hal-c2#3201: the refresh was answered by the failure held for the automatic readers.
    test "a refresh by hand passes a held failure, an automatic read waits it out", %{
      repo: repo,
      pass: pass
    } do
      test = self()
      up = :atomics.new(1, [])

      read = fn answer ->
        send(test, :asked)
        if :atomics.get(up, 1) == 1, do: answer, else: {:error, {:failed, "offline"}}
      end

      start_supervised!(
        {HalC2.PullRequests.Branches,
         fetch: fn _cwd, _branch -> read.({:ok, open_pull(7, "feature/x")}) end,
         fetch_open: fn _cwd, _host, _repository ->
           read.({:ok, %{pulls: [open_pull(7, "feature/x")], complete: true}})
         end}
      )

      # The branch's own read fails and is held, as a turn's end (`pr: :fresh`) finds it.
      assert %{"pr" => nil} = Vcs.remote_status(repo, pr: :fresh)
      assert_received :asked

      :atomics.put(up, 1, 1)
      assert %{"pr" => nil} = Vcs.remote_status(repo, pr: :fresh)
      refute_received :asked

      assert {:ok, %{"pr" => %{"number" => 7}}} = Vcs.refresh_status(%{"cwd" => repo})
      assert_received :asked
      refute_received :asked

      # Refreshes that fail late in the wait leave the automatic reads due when they were:
      # 20 seconds after the first failure, however often the refresh is pressed.
      :atomics.put(up, 1, 0)
      assert {:ok, _} = Vcs.refresh_status(%{"cwd" => repo})
      assert_received :asked
      pass.(19_000)
      for _ <- 1..4, do: assert({:ok, _} = Vcs.refresh_status(%{"cwd" => repo}))
      for _ <- 1..4, do: assert_received(:asked)

      :atomics.put(up, 1, 1)
      pass.(999)
      Vcs.remote_status(repo, pr: :fresh)
      refute_received :asked
      pass.(1)
      assert %{"pr" => %{"number" => 7}} = Vcs.remote_status(repo, pr: :fresh)
      assert_received :asked
    end

    test "refreshes asked for while one is read share its read", %{repo: repo} do
      test = self()

      start_supervised!(
        {HalC2.PullRequests.Branches,
         fetch: fn _cwd, _branch ->
           send(test, {:reading, self()})
           receive do: (:answer -> {:ok, open_pull(7, "feature/x")})
         end}
      )

      refreshes = for _ <- 1..3, do: Task.async(fn -> Vcs.refresh_status(%{"cwd" => repo}) end)
      assert_receive {:reading, reader}, 10_000
      wait_for_readers(3)
      send(reader, :answer)

      for refresh <- refreshes,
          do: assert({:ok, %{"pr" => %{"number" => 7}}} = Task.await(refresh))

      refute_received {:reading, _}
    end

    test "a refresh by hand sends nothing while GitHub's rate limit is waited out", %{
      repo: repo,
      tmp_dir: dir,
      pass: pass
    } do
      rules = Path.join(dir, "gh-rules.json")
      log = Path.join(dir, "gh.log")
      put_app_env(:gh_command, @fake_gh)
      put_os_env("FAKE_GH_RULES", rules)
      put_os_env("FAKE_GH_LOG", log)
      start_supervised!(HalC2.GitHub.Limits)
      start_supervised!(HalC2.PullRequests.Branches)

      limited = %{"args" => [], "stderr" => "HTTP 429: API rate limit exceeded", "exit" => 1}
      File.write!(rules, JSON.encode!([limited]))

      assert {:ok, %{"pr" => nil}} = Vcs.refresh_status(%{"cwd" => repo})
      sent = gh_calls(log, fn _ -> true end)
      assert sent != []

      merged = %{
        "number" => 7,
        "title" => "PR 7",
        "url" => "https://github.com/acme/app/pull/7",
        "baseRefName" => "main",
        "headRefName" => "feature/x",
        "state" => "MERGED",
        "isDraft" => false,
        "isCrossRepository" => false,
        "updatedAt" => "2026-08-24T00:00:00Z"
      }

      File.write!(rules, JSON.encode!([%{"args" => ["pr list"], "stdout" => [merged]}]))
      assert {:ok, %{"pr" => nil}} = Vcs.refresh_status(%{"cwd" => repo})
      assert gh_calls(log, fn _ -> true end) == sent

      # Once GitHub may be asked again, the refresh asks it, whatever is held here.
      pass.(900_000)
      assert {:ok, %{"pr" => %{"number" => 7}}} = Vcs.refresh_status(%{"cwd" => repo})
    end
  end

  defp open_pull(number, branch) do
    %{
      "number" => number,
      "title" => "PR #{number}",
      "url" => "https://github.com/acme/app/pull/#{number}",
      "baseRef" => "main",
      "headRef" => branch,
      "state" => "open"
    }
  end

  # Until `n` callers wait on the one read under way.
  defp wait_for_readers(n) do
    waiting =
      :sys.get_state(HalC2.PullRequests.Branches).readers |> Map.values() |> List.flatten()

    if length(waiting) < n, do: wait_for_readers(n)
  end

  defp put_app_env(key, value) do
    prior = Application.fetch_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)

    on_exit(fn ->
      case prior do
        {:ok, value} -> Application.put_env(:hal_c2, key, value)
        :error -> Application.delete_env(:hal_c2, key)
      end
    end)
  end

  defp put_os_env(name, value) do
    prior = System.get_env(name)
    System.put_env(name, value)
    on_exit(fn -> if prior, do: System.put_env(name, prior), else: System.delete_env(name) end)
  end

  defp gh_calls(log, pred) do
    if File.exists?(log) do
      log
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)
      |> Enum.filter(pred)
    else
      []
    end
  end

  # As if `branch` were pushed to origin.
  # A fetch waits on the remote for as long as it takes, not the status's few seconds.
  defp hold_fetch_wait do
    prior = Application.fetch_env(:hal_c2, :vcs_status_fetch_wait)
    Application.put_env(:hal_c2, :vcs_status_fetch_wait, :infinity)

    on_exit(fn ->
      case prior do
        {:ok, wait} -> Application.put_env(:hal_c2, :vcs_status_fetch_wait, wait)
        :error -> Application.delete_env(:hal_c2, :vcs_status_fetch_wait)
      end
    end)
  end

  # What the watcher shows of a branch whose upstream, counts and pull request nobody read.
  defp assert_nothing_read(remote) do
    assert %{"hasUpstream" => false, "aheadCount" => 0, "behindCount" => 0, "pr" => nil} = remote
    refute Map.has_key?(remote, "upstreamRef")
  end

  # The watcher's timed fetch, held where it asks GitHub for the pull request of `main`,
  # which has one; the process to send `:go`.
  defp fetch_asking_host(repo, watcher) do
    test = self()
    git!(repo, ~w(remote set-url origin https://github.com/acme/app.git))
    start_supervised!({HalC2.Vcs.Fetches, run: fn _cwd, _remote -> :ok end})

    open = %{
      "number" => 12,
      "state" => "open",
      "headRef" => "main",
      "crossRepository" => false,
      "url" => "https://github.com/acme/app/pull/12"
    }

    start_supervised!(
      {HalC2.PullRequests.Branches,
       fetch: fn _cwd, _branch -> {:ok, nil} end,
       fetch_open: fn _cwd, _host, _repo ->
         send(test, {:asking, self()})

         receive do
           :go -> {:ok, %{pulls: [open], complete: true}}
         after
           30_000 -> {:error, :never_let_go}
         end
       end}
    )

    send(watcher, :fetch)
    assert_receive {:asking, host}, 30_000
    host
  end

  defp publish!(repo, branch),
    do: git!(repo, ["update-ref", "refs/remotes/origin/#{branch}", "HEAD"])

  defp commit!(repo, message, opts \\ []),
    do: git!(repo, ~w(-c user.name=t -c user.email=t@t commit -q -m) ++ [message | opts])

  defp flush_vcs(repo) do
    receive do
      {:hal_c2_vcs, ^repo, _} -> flush_vcs(repo)
    after
      0 -> :ok
    end
  end

  # A file of `size` bytes that takes no room on the disk.
  defp sparse!(path, size) do
    File.open!(path, [:write, :raw], fn file ->
      {:ok, _} = :file.position(file, size)
      :ok = :file.truncate(file)
    end)
  end

  # Without this machine's global git settings, which CI does not have.
  defp git!(dir, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
    {out, 0} = System.cmd("git", args, cd: dir, env: env, stderr_to_stdout: true)
    out
  end
end

defmodule HalC2.VcsTest.SyncDummy do
  @moduledoc false
  # Stands in for `HalC2.PullRequests.Sync`: each cast it is sent goes to the test.

  def step(test, :start), do: {:receive, %{"$gen_cast": true}, :infinity, test}

  def step(test, {:message, {:"$gen_cast", message}}) do
    send(test, {:sync_cast, message})
    step(test, :start)
  end
end
