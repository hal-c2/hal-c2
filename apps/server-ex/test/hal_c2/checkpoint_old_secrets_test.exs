defmodule HalC2.Checkpoint.OldSecretsTest do
  # Checkpoints from before hal-c2#3163 of a repository with the MC's directories in it
  # (hal-c2#3833). Not async: the MC's home and git command are the whole node's.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.{Checkpoint, Store, StreamState, Streams}
  alias HalC2.Checkpoint.OldSecrets

  @moduletag :tmp_dir
  @secret "mc-master-secret"
  @state ~w(access-token secrets/key hal-c2.sqlite settings.json)
  @at "2026-01-01T00:00:00Z"

  setup %{tmp_dir: dir} do
    dir = HalC2.Paths.canonical(dir)
    start_supervised!({Store, path: Path.join(dir, "store.sqlite")})
    start_supervised!(Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!({Registry, keys: :unique, name: HalC2.Vcs.Registry})
    start_supervised!({DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one})
    put_env(:checkpoint_retry_ms, 1)

    repo = repo!(Path.join(dir, "repo"))
    home = Path.join(repo, "mc-home")
    put_env(:home, home)
    for name <- @state, do: write!(home, name, @secret <> "\n")
    # The user's own files, of the same names.
    for name <- @state, do: write!(repo, "docs/" <> name, "the user's\n")
    project("p1", "The app", repo)
    %{dir: dir, repo: repo, home: home}
  end

  test "a checkpoint with the MC's files is written again without them", %{repo: repo} do
    thread("t1", repo)
    ref = by_hand(repo, "t1", 0)
    old = sha(repo, ref)
    assert reachable(repo) =~ @secret

    write!(repo, "a.txt", "staged\n")
    git!(repo, ~w(add a.txt))
    before = users(repo)
    :ok = OldSecrets.run()

    refute reachable(repo) =~ @secret
    refute sha(repo, ref) == old
    assert files(repo, ref) == ["a.txt" | Enum.sort(for name <- @state, do: "docs/" <> name)]
    assert git!(repo, ["show", "#{ref}:docs/access-token"]) == "the user's\n"
    assert users(repo) == before
    # What git still keeps of it is the user's to clear.
    assert git!(repo, ["show", "#{old}:mc-home/access-token"]) == @secret <> "\n"
  end

  test "restores and turn diffs go on with a cleaned checkpoint", %{repo: repo} do
    thread("t1", repo)
    first = old_capture(repo, "t1", 1)
    write!(repo, "a.txt", "two\n")
    write!(repo, "mc-home/access-token", "#{@secret} again\n")
    second = old_capture(repo, "t1", 2)
    parent = sha(repo, "#{second}^1:hal-c2-state")
    assert reachable(repo) =~ @secret

    :ok = OldSecrets.run()

    refute reachable(repo) =~ @secret
    # What the next turn's diff starts from is still kept with it.
    assert sha(repo, "#{second}^1:hal-c2-state") == parent
    assert git!(repo, ["diff", "--name-only", first, second]) == "a.txt\n"

    write!(repo, "a.txt", "three\n")
    :ok = Checkpoint.restore(repo, first)
    assert File.read!(Path.join(repo, "a.txt")) == "one\n"
    assert File.read!(Path.join(repo, "mc-home/access-token")) == "#{@secret} again\n"
    assert %{"status" => "ready"} = checkpoint("t1", 1)
  end

  test "the start of a turn's diff kept with a checkpoint is cleaned", %{repo: repo} do
    thread("t1", repo)
    ref = by_hand(repo, "t1", 1)
    kept = tree(repo, "HEAD^{tree}", mc: true)
    blob = put(repo, ~w(hash-object -w --stdin), "v1\n")

    state =
      put(
        repo,
        ~w(mktree),
        "100644 blob #{blob}\thal-c2-state\n040000 tree #{kept}\thal-c2-turn-start\n"
      )

    parent = put(repo, ["commit-tree", state, "-m", "hal-c2 checkpoint state"], "")
    # Only the start holds them.
    clean = sha(repo, "HEAD^{tree}")
    git!(repo, ["update-ref", ref, put(repo, ["commit-tree", clean, "-p", parent], "c\n")])
    assert reachable(repo) =~ @secret

    :ok = OldSecrets.run()

    refute reachable(repo) =~ @secret
    assert Checkpoint.TurnStart.tree(repo, ref) == clean
    assert git!(repo, ["show", "#{ref}^1:hal-c2-state"]) == "v1\n"
  end

  test "the user is told once, on the thread used last", %{repo: repo, home: home} do
    # A thread was used at its last event, to the millisecond.
    thread("t1", repo)
    later()
    thread("t2", repo)
    later()
    thread("archived", repo, %{"archivedAt" => @at})
    thread("never-run", repo, %{}, nil)
    by_hand(repo, "t1", 0)

    :ok = OldSecrets.run()
    # Nothing is looked at again for the same directories.
    ref = by_hand(repo, "t1", 1)
    again = sha(repo, ref)
    :ok = OldSecrets.run()
    assert sha(repo, ref) == again

    for id <- ["t1", "archived"], do: assert(notices(id) == [])
    assert [%{"level" => "error", "runId" => "run-t2", "message" => message}] = notices("t2")
    assert message =~ "The app (#{repo})"
    assert message =~ "access token and secrets"
    assert message =~ "ever copied or shared, replace the token"
    assert message =~ "delete #{Path.join(home, "access-token")}"
    assert message =~ "git -C '#{repo}' gc --prune=now"
    refute message =~ "own commits"
  end

  test "the user is told that commits of their own hold the files too", %{repo: repo} do
    git!(repo, ~w(add -A))
    git!(repo, ~w(commit -q -m all))
    head = sha(repo, "HEAD")
    thread("t1", repo)
    ref = old_capture(repo, "t1", 1)

    :ok = OldSecrets.run()

    assert [%{"message" => message}] = notices("t1")
    assert message =~ "own commits hold some of these files too"
    assert sha(repo, "HEAD") == head
    refute Enum.any?(files(repo, ref), &String.starts_with?(&1, "mc-home"))
  end

  test "a project without the MC's files costs no git and keeps its checkpoints", context do
    %{dir: dir, repo: repo} = context
    put_env(:home, Path.join(dir, "home"))
    thread("t1", repo)
    ref = by_hand(repo, "t1", 0)
    before = sha(repo, ref)
    ran = Path.join(dir, "ran")
    git_command(dir, "echo \"$@\" >> #{sh(ran)}")

    :ok = OldSecrets.run()

    refute File.exists?(ran)
    assert sha(repo, ref) == before
    assert notices("t1") == []
    assert Store.metas(Store.path(), "checkpoint-secrets:") == %{}
  end

  test "a repository whose checkpoints hold none of them keeps them as they are", context do
    %{repo: repo} = context
    thread("t1", repo)
    :ok = Checkpoint.baseline(repo, Checkpoint.scope_id("t1"), 0)
    before = sha(repo, ref("t1", 0))

    :ok = OldSecrets.run()

    assert sha(repo, ref("t1", 0)) == before
    assert notices("t1") == []
  end

  describe "at the same time" do
    # `$REAL update-ref <ref> ...` runs just before the MC's own.
    test "a checkpoint captured again stays as that left it", %{dir: dir, repo: repo} do
      thread("t1", repo)
      ref = by_hand(repo, "t1", 0)
      other = put(repo, ["commit-tree", "HEAD^{tree}", "-m", "hal-c2 checkpoint ref=#{ref}"], "")
      race(dir, "$REAL update-ref #{ref} #{other}")

      :ok = OldSecrets.run()

      assert sha(repo, ref) == other
      refute reachable(repo) =~ @secret
    end

    test "a checkpoint deleted stays gone", %{dir: dir, repo: repo} do
      thread("t1", repo)
      ref = by_hand(repo, "t1", 0)
      race(dir, "$REAL update-ref -d #{ref}")

      :ok = OldSecrets.run()

      assert {_, 1} = git(repo, ["show-ref", "--verify", "--quiet", ref])
      refute reachable(repo) =~ @secret
    end

    test "another MC that cleans them too ends at the same refs", %{dir: dir, repo: repo} do
      thread("t1", repo)
      refs = for n <- 0..3, do: by_hand(repo, "t1", n)
      bare = Path.join(dir, "copy")
      File.cp_r!(repo, bare)

      :ok = OldSecrets.run()

      cleaned = for ref <- refs, do: sha(repo, ref)
      File.rm_rf!(repo)
      File.cp_r!(bare, repo)
      Store.delete_meta("checkpoint-secrets:" <> repo)
      :ok = OldSecrets.run()
      assert for(ref <- refs, do: sha(repo, ref)) == cleaned
    end
  end

  test "one stopped after some refs moved goes on at the next start", %{dir: dir, repo: repo} do
    thread("t1", repo)
    refs = for n <- 0..2, do: by_hand(repo, "t1", n)
    count = Path.join(dir, "count")

    # The second ref's update, and every git after it, fails as with the MC gone.
    git_command(dir, """
    case "$*" in *update-ref*) echo x >> #{sh(count)};; esac
    [ "$(wc -l < #{sh(count)} 2>/dev/null || echo 0)" -ge 2 ] && { echo stopped >&2; exit 200; }
    """)

    assert capture_log(fn -> :ok = OldSecrets.run() end) =~ "again at the next start: stopped"
    assert notices("t1") == []
    assert reachable(repo) =~ @secret

    Application.delete_env(:hal_c2, :git_command)
    # Clean by now: what was found is told all the same.
    for ref <- refs, do: git!(repo, ["update-ref", ref, "HEAD"])
    :ok = OldSecrets.run()
    refute reachable(repo) =~ @secret
    assert [_] = notices("t1")
  end

  describe "a checkpoint git cannot write again" do
    test "is deleted, and its thread says why", %{dir: dir, repo: repo} do
      thread("t1", repo)
      thread("fork", repo, %{"lineage" => lineage("t1", "fork")})
      thread("child", repo, %{"lineage" => lineage("t1", "subagent")})
      ref = by_hand(repo, "t1", 3)
      record("t1", 3)
      record("fork", "t1", 3)
      git_command(dir, ~s(case "$*" in *mktree*\) echo "cannot make a tree" >&2; exit 128;; esac))

      :ok = OldSecrets.run()

      assert {_, 1} = git(repo, ["show-ref", "--verify", "--quiet", ref])

      for id <- ["t1", "fork"] do
        assert %{"status" => "missing", "files" => []} = checkpoint(id, "t1", 3)

        assert %{"message" => message} =
                 Enum.find(notices(id), &(&1["title"] == "Checkpoint deleted"))

        assert message =~ "after turn 3"
        assert message =~ "cannot make a tree"
      end

      told = notices("t1") ++ notices("fork")
      assert [_] = Enum.filter(told, &(&1["title"] =~ "Access token"))
      refute Enum.any?(notices("child"), &(&1["title"] == "Checkpoint deleted"))
    end

    test "stays for the next start while nothing can be written", %{dir: dir, repo: repo} do
      thread("t1", repo)
      ref = by_hand(repo, "t1", 0)
      record("t1", 0)
      before = sha(repo, ref)

      git_command(dir, """
      case "$*" in *mktree*|*hash-object*|*update-ref*) echo "No space left" >&2; exit 128;; esac
      """)

      log = capture_log(fn -> :ok = OldSecrets.run() end)

      assert log =~ "No space left"
      assert sha(repo, ref) == before
      assert %{"status" => "ready"} = checkpoint("t1", 0)
    end
  end

  describe "a git that hangs" do
    test "while the user is told leaves that to the next start", %{dir: dir, repo: repo} do
      thread("t1", repo)
      by_hand(repo, "t1", 0)
      put_env(:worktree_timeout, 2_000)

      # Only the notice asks what HEAD holds.
      git_command(dir, """
      case "$*" in *--batch-check*)
        names=$(cat)
        case "$names" in HEAD:*) exec sleep 60;; esac
        printf '%s\\n' "$names" | $REAL "$@"
        exit;;
      esac
      """)

      told_at_the_next_start(repo)
    end

    test "while the thread to tell is chosen leaves that to the next start", context do
      %{dir: dir, repo: repo} = context
      thread("t1", repo)
      by_hand(repo, "t1", 0)
      put_env(:vcs_status_limits, timeout: 2_000)
      moved = sh(Path.join(dir, "moved"))

      git_command(dir, """
      case "$*" in
        *update-ref*) touch #{moved};;
        *--show-toplevel*) [ -e #{moved} ] && exec sleep 60;;
      esac
      """)

      told_at_the_next_start(repo)
    end

    test "on a project's folder leaves the project to the next start", context do
      %{dir: dir, repo: repo} = context
      thread("t1", repo)
      by_hand(repo, "t1", 0)
      put_env(:vcs_status_limits, timeout: 2_000)
      git_command(dir, ~s(case "$*" in *--show-toplevel*\) exec sleep 60;; esac))

      log = capture_log(fn -> :ok = OldSecrets.run() end)
      assert log =~ "old checkpoints of #{repo} may still hold"
      assert log =~ "timed out after"

      Application.delete_env(:hal_c2, :git_command)
      :ok = OldSecrets.run()
      refute reachable(repo) =~ @secret
      assert [_] = notices("t1")
    end

    test "on another checkout does not make its files the MC's", %{dir: dir, repo: repo} do
      worktree = Path.join(dir, "worktree")
      git!(repo, ["worktree", "add", "-q", "-b", "topic", worktree, "main"])
      write!(worktree, "mc-home/access-token", "the user's\n")
      thread("t1", repo)
      thread("t2", worktree, %{"worktreePath" => worktree})
      theirs = old_capture(worktree, "t2", 1)
      before = sha(repo, theirs)
      put_env(:vcs_status_limits, timeout: 2_000)

      git_command(dir, """
      case "$PWD $*" in #{sh(worktree)}" "*--show-toplevel*) exec sleep 60;; esac
      """)

      assert capture_log(fn -> :ok = OldSecrets.run() end) =~ "timed out after"
      assert sha(repo, theirs) == before
    end

    # The checkpoints are clean after the first start, and it is not done before the user
    # is told.
    defp told_at_the_next_start(repo) do
      assert capture_log(fn -> :ok = OldSecrets.run() end) =~ "timed out after"
      refute reachable(repo) =~ @secret
      assert notices("t1") == []

      Application.delete_env(:hal_c2, :git_command)
      :ok = OldSecrets.run()
      :ok = OldSecrets.run()
      assert [%{"message" => message}] = notices("t1")
      assert message =~ "The app (#{repo})"
    end
  end

  # The checkpoint around it would name a commit no ref keeps. Git may fail for the
  # submodule's own alone, or again when the one around it is read.
  for {how, times} <- [{"for a moment", 2}, {"at all", 99}] do
    test "a submodule's checkpoint git cannot write #{how} takes the one around it along", %{
      dir: dir
    } do
      {outer, lib} = submodule(dir)

      [first, second, third] =
        for n <- 1..3 do
          write!(lib, "a.txt", "turn #{n}\n")
          old_capture(outer, "t1", n)
        end

      # Commits and branches of the user's own beside them.
      for repo <- [outer, lib] do
        git!(repo, ~w(checkout -q -b topic))
        write!(repo, "b.txt", "theirs\n")
        git!(repo, ~w(add b.txt))
        git!(repo, ~w(-c user.name=t -c user.email=t@t commit -q -m theirs))
      end

      before = for repo <- [outer, lib], do: users(repo)
      failed = sh(Path.join(dir, "failed"))
      bad = sha(lib, "#{second}^{tree}")

      git_command(dir, """
      case "$*" in *ls-tree*#{bad}*)
        [ "$(wc -l < #{failed} 2>/dev/null || echo 0)" -lt #{unquote(times)} ] &&
          { echo x >> #{failed}; echo "cannot read the tree" >&2; exit 128; };;
      esac
      """)

      :ok = OldSecrets.run()

      for repo <- [outer, lib], do: assert(refs(repo) == [first, third])
      refute reachable(lib) =~ @secret
      for ref <- [first, third], do: assert(sha(outer, "#{ref}:lib") == sha(lib, ref))
      assert %{"status" => "missing", "files" => []} = checkpoint("t1", 2)
      for n <- [1, 3], do: assert(%{"status" => "ready"} = checkpoint("t1", n))

      # Said once that it is gone, beside the notice of what was found.
      assert [found, deleted] = Enum.sort_by(notices("t1"), & &1["title"])
      assert found["title"] == "Access token found in old checkpoints"
      assert deleted["title"] == "Checkpoint deleted"
      assert deleted["message"] =~ "after turn 2"
      assert deleted["message"] =~ "cannot read the tree"
      assert for(repo <- [outer, lib], do: users(repo)) == before
    end
  end

  test "checkpoints of a submodule are cleaned, and the ones around them", %{dir: dir} do
    {outer, lib} = submodule(dir)
    ref = old_capture(outer, "t1", 1)
    assert reachable(lib) =~ @secret
    link = sha(outer, "#{ref}:lib")

    :ok = OldSecrets.run()

    refute reachable(lib) =~ @secret
    assert files(lib, ref) == ["a.txt"]
    refute sha(outer, "#{ref}:lib") == link
    assert sha(outer, "#{ref}:lib") == sha(lib, ref)
    assert [%{"message" => message}] = notices("t1")
    assert message =~ "git -C '#{lib}' gc"

    write!(outer, "lib/a.txt", "changed\n")
    :ok = Checkpoint.restore(outer, ref)
    assert File.read!(Path.join(outer, "lib/a.txt")) == "one\n"
    assert File.read!(Path.join(outer, "lib/mc-home/access-token")) == @secret <> "\n"
  end

  test "another checkout's files at that path are the user's", %{dir: dir, repo: repo} do
    git!(repo, ~w(checkout -q -b other))
    worktree = Path.join(dir, "worktree")
    git!(repo, ["worktree", "add", "-q", "-b", "topic", worktree, "main"])
    write!(worktree, "mc-home/access-token", "the user's\n")
    thread("t1", repo)
    thread("t2", worktree, %{"worktreePath" => worktree})
    # Its files were in the worktree only from its second turn on.
    thread("moved", repo, %{"worktreePath" => worktree})
    scope("moved", worktree)
    theirs = old_capture(worktree, "t2", 1)
    before = sha(repo, theirs)
    mine = by_hand(repo, "t1", 1)
    moved = by_hand(repo, "moved", 1)

    :ok = OldSecrets.run()

    assert sha(repo, theirs) == before
    assert "mc-home/access-token" in files(repo, theirs)
    for ref <- [mine, moved], do: refute(files(repo, ref) |> Enum.any?(&(&1 =~ "mc-home")))
    refute reachable(repo) =~ @secret
  end

  test "a project registered inside the MC's directory keeps its files", context do
    %{repo: repo, home: home} = context
    inside = Path.join(home, "work/app")
    write!(inside, "main.txt", "the user's\n")
    project("p2", "Inside", inside)
    thread("t1", repo)
    ref = by_hand(repo, "t1", 1)

    :ok = OldSecrets.run()

    assert "mc-home/work/app/main.txt" in files(repo, ref)
    refute reachable(repo) =~ @secret
  end

  test "refs of an import, a rewind and a thread that is gone are cleaned", %{repo: repo} do
    thread("t1", repo)
    # An imported checkpoint's parent can be the user's commit, whose history holds them.
    git!(repo, ~w(checkout -q -b leak))
    git!(repo, ~w(add -A))
    git!(repo, ~w(commit -q -m leak))
    leak = sha(repo, "HEAD")
    clean = sha(repo, "main^{tree}")
    imported = String.replace(ref("t1", 4), "refs/hal-c2/", "refs/t3/")
    commit = put(repo, ["commit-tree", clean, "-p", leak, "-m", "t3 checkpoint"], "")
    git!(repo, ["update-ref", imported, commit])
    git!(repo, ~w(checkout -q main))
    undo = "refs/hal-c2/orchestration-v2/rewind-undo/1"
    git!(repo, ["update-ref", undo, sha(repo, by_hand(repo, "gone", 1))])
    branches = users(repo)

    :ok = OldSecrets.run()

    refute reachable(repo) =~ @secret
    assert sha(repo, "#{imported}^{tree}") == clean
    assert users(repo) == branches
    assert sha(repo, "leak") == leak
  end

  test "a log git kept of a checkpoint's ref no longer names the old one", %{repo: repo} do
    thread("t1", repo)
    ref = ref("t1", 0)
    git!(repo, ~w(config core.logAllRefUpdates always))
    by_hand(repo, "t1", 0)
    assert git!(repo, ["reflog", "show", ref]) != ""

    :ok = OldSecrets.run()

    assert git!(repo, ["reflog", "show", ref]) == ""
  end

  # The thread `t1` in a repository whose submodule `lib` the MC's directory is in.
  defp submodule(dir) do
    sub = repo!(Path.join(dir, "sub"))
    outer = repo!(Path.join(dir, "outer"))
    git!(outer, ["-c", "protocol.file.allow=always", "submodule", "add", "-q", sub, "lib"])
    git!(outer, ~w(commit -q -m sub))
    put_env(:home, Path.join(outer, "lib/mc-home"))
    write!(outer, "lib/mc-home/access-token", @secret <> "\n")
    project("p2", "Outer", outer)
    thread("t1", outer, %{"projectId" => "p2"})
    {outer, Path.join(outer, "lib")}
  end

  ## Checkpoints

  defp ref(thread_id, n), do: Checkpoint.ref(Checkpoint.scope_id(thread_id), n)

  # What a checkpoint was before: all that is not ignored, the MC's files with the rest.
  defp by_hand(repo, thread_id, n) do
    ref = ref(thread_id, n)
    tree = tree(repo, "HEAD^{tree}", all: true)
    commit = put(repo, ["commit-tree", tree, "-m", "hal-c2 checkpoint ref=#{ref}"], "")
    git!(repo, ["update-ref", ref, commit])
    ref
  end

  defp tree(repo, base, what) do
    index = {"GIT_INDEX_FILE", Path.join(repo, ".git/by-hand")}
    git!(repo, ["read-tree", base], [index])
    git!(repo, ["add", if(what[:all], do: ".", else: "mc-home")], [index])
    String.trim(git!(repo, ~w(write-tree), [index]))
  end

  # The MC's own capture of a turn, as with its directories somewhere else.
  defp old_capture(repo, thread_id, n) do
    home = Application.get_env(:hal_c2, :home)
    # Somewhere of the test's: unset, it is the developer's own.
    Application.put_env(:hal_c2, :home, Path.join(Path.dirname(repo), "home-elsewhere"))
    scope = Checkpoint.scope_id(thread_id)
    checkpoint = Checkpoint.capture_run(repo, scope, n, "run-#{thread_id}", "n", thread_id, @at)
    Application.put_env(:hal_c2, :home, home)
    assert %{"status" => "ready"} = checkpoint
    commit(thread_id, "checkpoint", checkpoint["id"], checkpoint)
    checkpoint["ref"]
  end

  defp record(thread_id, scope_of \\ nil, n) do
    scope = Checkpoint.scope_id(scope_of || thread_id)
    id = Checkpoint.checkpoint_id(scope, n)

    commit(thread_id, "checkpoint", id, %{
      "id" => id,
      "threadId" => thread_id,
      "scopeId" => scope,
      "ordinalWithinScope" => n,
      "appRunOrdinal" => n,
      "ref" => Checkpoint.ref(scope, n),
      "status" => "ready",
      "files" => [%{"path" => "a.txt"}],
      "capturedAt" => @at
    })
  end

  defp checkpoint(thread_id, scope_of \\ nil, n) do
    id = Checkpoint.checkpoint_id(Checkpoint.scope_id(scope_of || thread_id), n)
    StreamState.fetch(Streams.state(thread_id), "checkpoint", id)
  end

  ## Threads and projects

  defp project(id, title, root) do
    row = %{"id" => id, "title" => title, "workspaceRoot" => root, "deletedAt" => nil}
    {:ok, _} = Streams.commit(id, :project, [{"project", id, %{"s" => row}}])
    :ok = Streams.flush_shell(id)
  end

  defp thread(id, cwd, extra \\ %{}, run \\ 1) do
    row = %{"id" => id, "projectId" => "p1", "title" => id, "updatedAt" => @at}
    commit(id, "thread", id, Map.merge(Map.put(row, "deletedAt", nil), extra))

    if run do
      run = %{"id" => "run-" <> id, "threadId" => id, "ordinal" => run, "status" => "completed"}
      run = Map.merge(run, %{"rootNodeId" => "n", "providerThreadId" => "pt"})
      commit(id, "run", run["id"], run)
      scope(id, cwd)
    end

    :ok = Streams.flush_shell(id)
  end

  defp later(now \\ System.os_time(:millisecond)) do
    if System.os_time(:millisecond) <= now, do: later(now)
  end

  defp scope(id, cwd) do
    scope = Checkpoint.scope(id, "run-" <> id, "n", "pt", cwd, @at)
    commit(id, "checkpoint-scope", scope["id"], scope)
  end

  defp commit(thread_id, kind, id, entity),
    do: {:ok, _} = Streams.commit(thread_id, :thread, [{kind, id, %{"s" => entity}}])

  defp lineage(parent, relationship),
    do: %{"parentThreadId" => parent, "relationshipToParent" => relationship}

  defp notices(thread_id) do
    for %{"type" => "system_notice"} = item <-
          StreamState.list(Streams.state(thread_id), "turn-item"),
        do: item
  end

  ## Git

  # A git that runs `script` first, with the real one in `$REAL`.
  defp git_command(dir, script) do
    path = Path.join(dir, "git-command")
    real = System.find_executable("git")
    File.write!(path, "#!/bin/sh\nREAL=#{sh(real)}\n#{script}\nexec $REAL \"$@\"\n")
    File.chmod!(path, 0o755)
    put_env(:git_command, path)
  end

  # Has `command` get in just before the MC's first update of a ref.
  defp race(dir, command) do
    once = Path.join(dir, "raced")

    git_command(dir, """
    case "$*" in *update-ref*) [ -e #{sh(once)} ] || { touch #{sh(once)}; #{command} >&2; };; esac
    """)
  end

  # All that git finds from the checkpoint refs: names, and what the files hold.
  defp reachable(repo) do
    case refs(repo) do
      [] ->
        ""

      refs ->
        objects = git!(repo, ["rev-list", "--objects" | refs])
        ids = for line <- String.split(objects, "\n", trim: true), do: hd(String.split(line, " "))
        objects <> put(repo, ~w(cat-file --batch), Enum.join(ids, "\n") <> "\n")
    end
  end

  defp refs(repo) do
    repo
    |> git!(~w(for-each-ref --format=%\(refname\) refs/hal-c2 refs/t3))
    |> String.split("\n", trim: true)
  end

  # What is the user's: their refs, HEAD, the index and the files.
  defp users(repo) do
    for args <- [
          ~w(for-each-ref refs/heads refs/tags refs/remotes),
          ~w(symbolic-ref HEAD),
          ~w(ls-files --stage),
          ~w(status --porcelain -uall)
        ],
        do: git!(repo, args)
  end

  defp files(repo, ref),
    do: repo |> git!(["ls-tree", "-r", "--name-only", ref]) |> String.split("\n", trim: true)

  defp sha(repo, revision),
    do: repo |> git!(["rev-parse", "--verify", "--quiet", revision]) |> String.trim()

  defp put(repo, args, input) do
    path = Path.join(System.tmp_dir!(), "input-#{System.unique_integer([:positive])}")
    File.write!(path, input)

    {out, 0} =
      System.cmd("sh", ["-c", "exec git \"$@\" < \"$0\"", path | args],
        cd: repo,
        env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
      )

    File.rm!(path)
    if hd(args) == "cat-file", do: out, else: String.trim(out)
  end

  defp repo!(path) do
    File.mkdir_p!(path)
    git!(path, ~w(init -q -b main))
    git!(path, ~w(config user.name t))
    git!(path, ~w(config user.email t@t))
    # Where the MC marks each git it runs.
    File.write!(Path.join(path, ".git/info/exclude"), "/mc-home/git/\n")
    write!(path, "a.txt", "one\n")
    git!(path, ~w(add a.txt))
    git!(path, ~w(commit -q -m init))
    path
  end

  defp git!(cwd, args, env \\ []) do
    {out, status} = git(cwd, args, env)
    assert status == 0, "git #{Enum.join(args, " ")}: #{out}"
    out
  end

  defp git(cwd, args, env \\ []) do
    System.cmd("git", args,
      cd: cwd,
      stderr_to_stdout: true,
      env: [{"GIT_CONFIG_GLOBAL", "/dev/null"} | env]
    )
  end

  defp put_env(key, value) do
    previous = Application.get_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:hal_c2, key),
        else: Application.put_env(:hal_c2, key, previous)
    end)
  end

  defp write!(root, name, text) do
    path = Path.join(root, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end
end
