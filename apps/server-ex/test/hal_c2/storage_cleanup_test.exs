defmodule HalC2.StorageCleanupTest do
  import HalC2.Test.Shell, only: [sh: 1]
  use ExUnit.Case, async: false

  @fake_gh Path.expand("../support/fake_gh.py", __DIR__)
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :storage_cleanup_first_ms, nil)
    on_exit(fn -> Application.delete_env(:hal_c2, :storage_cleanup_first_ms) end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Settings)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})
    start_supervised!({Registry, keys: :unique, name: HalC2.Claude.Registry}, id: :claude)
    start_supervised!({Registry, keys: :unique, name: HalC2.Acp.Registry}, id: :acp)
    start_supervised!({Registry, keys: :unique, name: HalC2.Vcs.Registry}, id: :vcs)
    start_supervised!(HalC2.StorageCleanup)

    # A clone, so the default branch is known (`origin/HEAD`).
    origin = Path.join(dir, "origin.git")
    seed = Path.join(dir, "seed")
    repo = Path.join(dir, "repo")
    git(dir, ~w(init -q --bare -b main) ++ [origin])
    git(dir, ~w(init -q -b main) ++ [seed])
    File.write!(Path.join(seed, "a.txt"), "a\n")
    git(seed, ~w(add .))
    git(seed, ~w(-c user.name=t -c user.email=t@t commit -q -m first))
    git(seed, ["push", "-q", origin, "main"])
    git(dir, ["clone", "-q", origin, repo])

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "title" => "Repo",
        "workspaceRoot" => repo
      })

    %{repo: repo}
  end

  # A thread the user's settle script marked done long ago.
  @settled %{"settledAt" => "2026-01-02T00:00:00.000Z"}

  defp git(cwd, args), do: {_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)

  # A changed policy sweeps inside StorageCleanup, after the put. A call queued behind
  # that message returns once the sweep is done, so the test does not race its git calls.
  defp settings(storage) do
    {_, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(%{"storageCleanup" => storage}, version)
    _ = :sys.get_state(HalC2.StorageCleanup, :infinity)
  end

  # A thread on its own new worktree, branched from main.
  defp thread(repo, id, extra \\ %{}) do
    {:ok, %{"worktree" => %{"path" => path}}} =
      HalC2.Vcs.create_worktree(%{
        "cwd" => repo,
        "refName" => "main",
        "newRefName" => "hal-c2/#{id}"
      })

    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [
        {"thread", id,
         %{
           "s" =>
             Map.merge(
               %{
                 "id" => id,
                 "projectId" => "p1",
                 "title" => id,
                 "branch" => "hal-c2/#{id}",
                 "worktreePath" => path,
                 "createdAt" => "2026-01-01T00:00:00.000Z"
               },
               extra
             )
         }}
      ])

    assert_receive {:hal_c2_shell, {:rows, _, [{^id, _}]}}, HalC2.Test.Wait.ms()
    path
  end

  defp lineage(parent, root \\ nil),
    do: %{
      "lineage" => %{
        "parentThreadId" => parent,
        "relationshipToParent" => "subagent",
        "rootThreadId" => root || parent
      }
    }

  defp row(id) do
    :ok = HalC2.Streams.flush_shell(id)
    :ok = GenServer.call(HalC2.Shell, :sync)
    {"thread", row} = HalC2.Shell.row(node(), id)
    row
  end

  # The user settles thread `id`, long enough ago for a settle script to have run.
  defp settle(id, at \\ "2026-01-02T00:00:00.000Z") do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.settle",
        "threadId" => id,
        "settledAt" => at
      })

    row(id)
  end

  defp unsettle(id) do
    # As a message to it leaves it: neither settled nor kept active by hand.
    fields = %{
      "settledOverride" => nil,
      "settledAt" => nil,
      "unsettledAt" => "2026-01-04T00:00:00.000Z"
    }

    {:ok, _} = HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => fields}}])
    row(id)
  end

  # What settles a subagent's thread once its parent has (`HalC2.Orchestration.Settlement`).
  defp settle_subagents do
    start_supervised!({HalC2.Orchestration.Settlement, interval: nil})
    :ok = HalC2.Orchestration.Settlement.sweep()
    :ok = stop_supervised(HalC2.Orchestration.Settlement)

    # A row still to be written would come between the clean-up's two looks, which then
    # rightly holds back.
    for {{_mc, id}, _row} <- HalC2.Shell.query(mc: :local, kind: "thread"), do: row(id)
  end

  # The thread's latest run stopped at `at` on a usage limit that resets at `reset`.
  defp limit_stop(id, at, reset) do
    run = %{
      "id" => "run-1",
      "threadId" => id,
      "ordinal" => 1,
      "providerInstanceId" => "codex",
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "rootNodeId" => "node-run-1",
      "status" => "failed",
      "requestedAt" => at,
      "startedAt" => at,
      "completedAt" => at
    }

    error = %{
      "id" => "error-1",
      "threadId" => id,
      "runId" => "run-1",
      "nodeId" => "node-run-1",
      "type" => "error",
      "status" => "failed",
      "ordinal" => 2,
      "failure" => %{"class" => "usage_limit", "message" => "limit", "resetAt" => reset},
      "startedAt" => at,
      "completedAt" => at,
      "updatedAt" => at
    }

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [
        {"run", "run-1", %{"s" => run}},
        {"turn-item", "error-1", %{"s" => error}}
      ])

    :ok = HalC2.Streams.flush_shell(id)
  end

  test "a worktree whose branch is already in main goes; one with changes stays", %{repo: repo} do
    settings(%{"worktreeUnchanged" => true})
    gone = thread(repo, "th-1", @settled)
    kept = thread(repo, "th-2", @settled)
    File.write!(Path.join(kept, "a.txt"), "changed\n")

    :ok = HalC2.StorageCleanup.sweep()

    refute File.exists?(gone)
    assert File.exists?(kept)
    # The thread keeps its branch, so the worktree can come back.
    assert {:ok, _} = HalC2.Git.ok(repo, ~w(rev-parse --verify hal-c2/th-1))
  end

  test "nothing goes without a rule, and ignored files other than dependencies keep a worktree",
       %{repo: repo} do
    path = thread(repo, "th-3", @settled)
    :ok = HalC2.StorageCleanup.sweep()
    assert File.exists?(path)

    File.write!(Path.join(path, ".gitignore"), ".env\n")
    git(path, ~w(add .gitignore))
    git(path, ~w(-c user.name=t -c user.email=t@t commit -q -m ignore))
    File.write!(Path.join(path, ".env"), "SECRET=1\n")

    # The rule goes on last: its change sweeps at once, and a clean worktree would go.
    settings(%{"worktreeUnchanged" => true})
    assert File.exists?(path)

    :ok = HalC2.StorageCleanup.sweep()
    assert File.exists?(path)
  end

  # hal-c2#3163: a cleanup clears a worktree's ignored files before it removes it.
  test "a worktree the MC keeps its settings in stays, and the reason names no file",
       %{repo: repo, tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, {:root, Path.join(dir, "root")})
    path = thread(repo, "th-mc", @settled)
    %{config: config} = HalC2.Paths.dirs()
    File.rm_rf!(config)
    File.mkdir_p!(Path.dirname(config))
    File.mkdir_p!(Path.join(path, "mc-config"))
    File.ln_s!(Path.join(path, "mc-config"), config)
    File.write!(Path.join(path, "mc-config/settings.json"), "{}\n")
    git(path, ~w(add mc-config))
    git(path, ~w(-c user.name=t -c user.email=t@t commit -q -m settings))
    git(path, ~w(push -q origin HEAD:main))

    settings(%{"worktreeUnchanged" => true, "worktreeKeepWhen" => "tracked-changes"})

    assert kept(path) == "Holds the MC's own files"
    assert File.exists?(Path.join(path, "mc-config/settings.json"))
  end

  # hal-c2#3834: a scratch home another MC was started with there.
  test "a worktree another MC has its home in stays, and the reason names no file", %{repo: repo} do
    path = thread(repo, "th-other", @settled)
    home = Path.join(path, "scratch")
    File.mkdir_p!(home)
    File.write!(Path.join(home, "access-token"), "secret\n")
    :ok = HalC2.HomeMarker.write(home)

    # Its files are untracked, which this rule alone would not keep.
    settings(%{"worktreeUnchanged" => true, "worktreeKeepWhen" => "tracked-changes"})

    assert kept(path) == "Holds another MC's files"
    assert File.exists?(Path.join(home, "access-token"))
  end

  test "a worktree whose submodule the MC keeps its settings in stays", %{
    repo: repo,
    tmp_dir: dir
  } do
    Application.put_env(:hal_c2, :home, {:root, Path.join(dir, "root")})
    path = thread(repo, "th-sub", @settled)
    sub = Path.join(path, "sub")
    File.mkdir_p!(Path.join(sub, "mc-config"))
    git(sub, ~w(init -q -b main))
    File.write!(Path.join(sub, ".gitignore"), "mc-config\n")

    for repository <- [sub, path] do
      git(repository, ~w(add .))
      git(repository, ~w(-c user.name=t -c user.email=t@t commit -q -m sub))
    end

    git(path, ~w(push -q origin HEAD:main))
    %{config: config} = HalC2.Paths.dirs()
    File.rm_rf!(config)
    File.mkdir_p!(Path.dirname(config))
    File.ln_s!(Path.join(sub, "mc-config"), config)
    File.write!(Path.join(sub, "mc-config/settings.json"), "{}\n")

    settings(%{"worktreeUnchanged" => true, "worktreeKeepWhen" => "tracked-changes"})

    assert kept(path) == "Holds the MC's own files"
    assert File.exists?(Path.join(sub, "mc-config/settings.json"))
  end

  # hal-c2/hal-c2#2379: the worktrees root was compared resolved, the thread's path
  # as stored, so every worktree under a linked home was "outside" it and stayed.
  test "a home reached through a link still has its worktrees cleaned",
       %{repo: repo, tmp_dir: dir} do
    real = Path.join(dir, "real-home")
    link = Path.join(dir, "linked-home")
    File.mkdir_p!(real)
    File.ln_s!(real, link)
    Application.put_env(:hal_c2, :home, link)

    settings(%{"worktreeOnDelete" => true})
    path = thread(repo, "th-link", %{"deletedAt" => "2026-01-02T00:00:00.000Z"})
    assert String.starts_with?(path, link <> "/")

    :ok = HalC2.StorageCleanup.sweep()
    refute File.exists?(path)
  end

  test "a deleted thread's worktree goes when that is the rule", %{repo: repo} do
    settings(%{"worktreeOnDelete" => true})
    path = thread(repo, "th-4", %{"deletedAt" => "2026-01-02T00:00:00.000Z"})

    :ok = HalC2.StorageCleanup.sweep()
    refute File.exists?(path)
  end

  test "a project can turn cleanup off for itself", %{repo: repo} do
    {_, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        %{
          "storageCleanup" => %{"worktreeUnchanged" => true},
          "projectSettingsOverrides" => %{"p1" => %{"worktreeCleanup" => %{"mode" => "off"}}}
        },
        version
      )

    path = thread(repo, "th-5", @settled)
    :ok = HalC2.StorageCleanup.sweep()
    assert File.exists?(path)
  end

  test "an unknown local-changes choice keeps the most", %{repo: repo} do
    for choice <- ["uncommited", nil, 3] do
      settings = %{"storageCleanup" => %{"worktreeKeepWhen" => choice}}
      assert HalC2.StorageCleanup.rules(settings, "p1")["worktreeKeepWhen"] == "any-local-files"
    end

    settings(%{"worktreeOnDelete" => true, "worktreeKeepWhen" => "uncommited"})
    path = thread(repo, "th-6", %{"deletedAt" => "2026-01-02T00:00:00.000Z"})
    ignore(path, ".env")

    :ok = HalC2.StorageCleanup.sweep()
    assert File.read!(Path.join(path, ".env")) == "SECRET=1\n"
    assert kept(path) == "Has ignored files (.env)"
  end

  test "a failed effect does not hold a deleted thread's worktree", %{repo: repo} do
    settings(%{"worktreeOnDelete" => true})
    path = thread(repo, "th-7", %{"deletedAt" => "2026-01-02T00:00:00.000Z"})

    # A title that failed to generate, kept a week for diagnosis, one that waits, and
    # a cleanup that failed for good: none of them is the deletion still running.
    for {id, type, status} <- [
          {"e1", "thread-title.generate", "failed"},
          {"e2", "thread-title.generate", "pending"},
          {"e3", "attachment.cleanup", "failed"}
        ] do
      record = %{"id" => id, "threadId" => "th-7", "type" => type, "status" => status}
      :ok = HalC2.Store.put_meta("effect:th-7:#{id}", JSON.encode!(record))
    end

    :ok = HalC2.StorageCleanup.sweep()
    refute File.exists?(path)
  end

  test "an edit hidden right before removal keeps the checkout and untracked files", %{repo: repo} do
    settings(%{"worktreeAfterDays" => 1, "worktreeKeepWhen" => "tracked-changes"})
    path = thread(repo, "late-hidden")
    git(path, ~w(update-index --skip-worktree a.txt))
    File.write!(Path.join(path, "notes.txt"), "mine")
    hook({__MODULE__, :edit_at_removing, []})

    :ok = HalC2.StorageCleanup.sweep()
    assert kept(path) == "Has uncommitted changes hidden from git status (a.txt)"
    assert File.read!(Path.join(path, "notes.txt")) == "mine"
    assert File.read!(Path.join(path, "a.txt")) == "edit\n"
  end

  test "unchanged flagged files and absent sparse files do not prevent removal", %{repo: repo} do
    settings(%{"worktreeAfterDays" => 1})
    path = thread(repo, "unchanged-hidden")
    git(path, ~w(update-index --assume-unchanged a.txt))
    sparse = thread(repo, "absent-hidden")
    git(sparse, ~w(update-index --skip-worktree a.txt))
    File.rm!(Path.join(sparse, "a.txt"))

    :ok = HalC2.StorageCleanup.sweep()
    refute File.exists?(path)
    refute File.exists?(sparse)
  end

  test "a hidden symlink edit compares the target, even when both links dangle", %{repo: repo} do
    settings(%{"worktreeAfterDays" => 1})
    path = thread(repo, "hidden-link")
    link = Path.join(path, "link")
    File.ln_s!("before", link)
    git(path, ~w(add link))
    git(path, ~w(-c user.name=t -c user.email=t@t commit -qm link))
    git(path, ~w(update-index --assume-unchanged link))
    File.rm!(link)
    File.ln_s!("after", link)

    :ok = HalC2.StorageCleanup.sweep()
    assert kept(path) == "Has uncommitted changes hidden from git status (link)"
    assert File.read_link!(link) == "after"
  end

  test "a tracked edit made just before removal keeps everything in the worktree",
       %{repo: repo} do
    settings(%{"worktreeOnDelete" => true, "worktreeKeepWhen" => "tracked-changes"})
    path = thread(repo, "th-8", %{"deletedAt" => "2026-01-02T00:00:00.000Z"})
    ignore(path, ".env")
    File.write!(Path.join(path, "notes.txt"), "mine\n")
    hook({__MODULE__, :edit_at_removing, []})

    :ok = HalC2.StorageCleanup.sweep()
    assert kept(path) == "Has uncommitted changes (1 file)"
    assert File.read!(Path.join(path, ".env")) == "SECRET=1\n"
    assert File.read!(Path.join(path, "notes.txt")) == "mine\n"
  end

  test "an ignored file written just before removal keeps the worktree", %{repo: repo} do
    settings(%{"worktreeOnDelete" => true})
    path = thread(repo, "th-10", %{"deletedAt" => "2026-01-02T00:00:00.000Z"})
    ignore(path, ".env")
    File.rm!(Path.join(path, ".env"))
    hook({__MODULE__, :write_env_at_removing, []})

    # Git deletes ignored files with the worktree; only the last look sees this one.
    :ok = HalC2.StorageCleanup.sweep()
    assert kept(path) == "Has ignored files (.env)"
    assert File.read!(Path.join(path, ".env")) == "SECRET=1\n"
  end

  for choice <- ["uncommitted-changes", "tracked-changes"] do
    test "a repository nested in the worktree keeps it under #{choice}, cleaned of nothing",
         %{repo: repo} do
      settings(%{"worktreeOnDelete" => true, "worktreeKeepWhen" => unquote(choice)})
      path = thread(repo, "th-9", %{"deletedAt" => "2026-01-02T00:00:00.000Z"})
      ignore(path, ".env")

      # An ignored folder holding a repository with a commit nowhere else.
      nested = Path.join([path, "deps", "lib"])
      File.mkdir_p!(nested)
      File.write!(Path.join(path, ".gitignore"), ".env\ndeps/\n")
      git(path, ~w(-c user.name=t -c user.email=t@t commit -q -am deps))
      git(nested, ~w(init -q))
      File.write!(Path.join(nested, "work.txt"), "unpushed\n")
      git(nested, ~w(add .))
      git(nested, ~w(-c user.name=t -c user.email=t@t commit -q -m work))

      :ok = HalC2.StorageCleanup.sweep()
      assert kept(path) == "Has a nested repository (deps/lib/)"
      assert File.read!(Path.join(path, ".env")) == "SECRET=1\n"
      assert File.read!(Path.join(nested, "work.txt")) == "unpushed\n"
    end
  end

  describe "what Git does not mention" do
    # A thread whose worktree has the tracked folder `lib` and ignores `cache/`.
    setup %{repo: repo} do
      path = thread(repo, "unseen", %{"deletedAt" => "2026-01-02T00:00:00.000Z"})
      File.mkdir_p!(Path.join(path, "lib"))
      File.write!(Path.join(path, "lib/x.txt"), "x\n")
      File.write!(Path.join(path, ".gitignore"), "cache/\nnode_modules/\n")
      git(path, ~w(add .))
      git(path, ~w(-c user.name=t -c user.email=t@t commit -q -m lib))
      %{path: path}
    end

    # Under any-local-files an ignored folder is reason enough by itself.
    for {choice, locked} <- [
          {"any-local-files", "lib/locked"},
          {"uncommitted-changes", "cache/locked"},
          {"tracked-changes", "cache/locked"}
        ] do
      test "a repository in a tracked folder keeps the worktree under #{choice}", %{path: path} do
        git(Path.join(path, "lib"), ~w(init -q))
        settings(%{"worktreeOnDelete" => true, "worktreeKeepWhen" => unquote(choice)})

        :ok = HalC2.StorageCleanup.sweep()
        assert kept(path) == "Has a nested repository (lib/)"
        assert File.dir?(Path.join(path, "lib/.git"))
      end

      test "a folder that cannot be read keeps the worktree under #{choice}", %{path: path} do
        locked = Path.join(path, unquote(locked))
        File.mkdir_p!(locked)
        File.write!(Path.join(locked, "data.txt"), "mine\n")
        File.chmod!(locked, 0o000)
        on_exit(fn -> File.chmod(locked, 0o755) end)
        settings(%{"worktreeOnDelete" => true, "worktreeKeepWhen" => unquote(choice)})

        :ok = HalC2.StorageCleanup.sweep()
        assert kept(path) == "Has a folder that cannot be read (#{unquote(locked)}/)"
        File.chmod!(locked, 0o755)
        assert File.read!(Path.join(locked, "data.txt")) == "mine\n"
      end
    end

    for {where, choice} <- [
          {"cache/mirror.git", "uncommitted-changes"},
          {"cache/mirror.git", "tracked-changes"},
          {"mirror.git", "tracked-changes"}
        ] do
      test "a bare repository at #{where} keeps the worktree under #{choice}", %{path: path} do
        git(path, ~w(init -q --bare) ++ [unquote(where)])
        settings(%{"worktreeOnDelete" => true, "worktreeKeepWhen" => unquote(choice)})

        :ok = HalC2.StorageCleanup.sweep()
        assert kept(path) == "Has a nested repository (#{unquote(where)}/)"
        assert File.exists?(Path.join([path, unquote(where), "HEAD"]))
      end
    end

    test "a bare repository committed whole and one in node_modules let the worktree go",
         %{path: path} do
      for {file, content} <- [
            {"fixture.git/HEAD", "ref: refs/heads/main\n"},
            {"fixture.git/objects/info/packs", "\n"},
            {"fixture.git/refs/heads/main", String.duplicate("0", 40) <> "\n"}
          ] do
        File.mkdir_p!(Path.dirname(Path.join(path, file)))
        File.write!(Path.join(path, file), content)
      end

      git(path, ~w(add -f fixture.git))
      git(path, ~w(-c user.name=t -c user.email=t@t commit -q -m fixture))
      git(path, ~w(init -q --bare node_modules/pkg/mirror.git))
      settings(%{"worktreeOnDelete" => true, "worktreeKeepWhen" => "uncommitted-changes"})

      :ok = HalC2.StorageCleanup.sweep()
      refute File.exists?(path)
    end
  end

  test "a tracked edit made between the clean and the removal keeps the worktree",
       %{repo: repo} do
    settings(%{"worktreeOnDelete" => true, "worktreeKeepWhen" => "tracked-changes"})
    path = thread(repo, "th-11", %{"deletedAt" => "2026-01-02T00:00:00.000Z"})
    File.write!(Path.join(path, "notes.txt"), "draft\n")
    hook({__MODULE__, :edit_at_cleaned, []})

    # Without the look after the clean, Git refuses the removal and the sweep fails.
    :ok = HalC2.StorageCleanup.sweep()
    assert kept(path) == "Has uncommitted changes (1 file)"
    assert File.read!(Path.join(path, "a.txt")) == "edit\n"
  end

  # hal-c2#1183: a list of ignored files past 64 KB kept a worktree for good.
  describe "a long list of ignored files" do
    # About 100 KB of folder names as git lists them.
    defp long_names(folder) do
      for n <- 1..700,
          do: Path.join(folder, "package-#{String.pad_leading("#{n}", 120, "0")}")
    end

    # Committed packages, each with its own dependencies installed.
    defp installed_packages(path) do
      for name <- long_names(path) do
        File.mkdir_p!(Path.join(name, "node_modules"))
        File.write!(Path.join(name, "package.json"), "{}\n")
        File.write!(Path.join(name, "node_modules/index.js"), "")
      end

      git(path, ~w(add .))
      git(path, ~w(-c user.name=t -c user.email=t@t commit -q -m packages))
    end

    test "that the choice passes over lets the worktree go", %{repo: repo} do
      path = thread(repo, "th-12", %{"deletedAt" => "2026-01-02T00:00:00.000Z"})
      ignore(path, "*.log")
      for name <- long_names(path), do: File.write!(name <> ".log", "")
      settings(%{"worktreeOnDelete" => true, "worktreeKeepWhen" => "uncommitted-changes"})

      refute File.exists?(path)
    end

    for choice <- ["any-local-files", "tracked-changes"] do
      test "of installed dependencies lets the worktree go under #{choice}", %{repo: repo} do
        path = thread(repo, "th-13", %{"deletedAt" => "2026-01-02T00:00:00.000Z"})
        File.write!(Path.join(path, ".gitignore"), "node_modules/\n")
        installed_packages(path)

        settings(%{"worktreeOnDelete" => true, "worktreeKeepWhen" => unquote(choice)})

        refute File.exists?(path)
      end
    end

    test "still ends at the one file that is not a dependency", %{repo: repo} do
      path = thread(repo, "th-14", %{"deletedAt" => "2026-01-02T00:00:00.000Z"})
      ignore(path, "z.env")
      File.write!(Path.join(path, ".gitignore"), "node_modules/\nz.env\n")
      installed_packages(path)

      settings(%{"worktreeOnDelete" => true})
      assert kept(path) == "Has ignored files (z.env)"
      assert File.read!(Path.join(path, "z.env")) == "SECRET=1\n"
    end

    # `git clean -ndx` says nothing of a repository at the worktree's top.
    test "does not hide a repository at the worktree's top", %{repo: repo} do
      path = thread(repo, "th-15", %{"deletedAt" => "2026-01-02T00:00:00.000Z"})
      ignore(path, "*.log")
      for name <- long_names(path), do: File.write!(name <> ".log", "")
      git(path, ~w(init -q zlib))
      File.write!(Path.join(path, ".gitignore"), "*.log\nzlib/\n")
      git(path, ~w(-c user.name=t -c user.email=t@t commit -q -am zlib))
      settings(%{"worktreeOnDelete" => true, "worktreeKeepWhen" => "uncommitted-changes"})

      assert kept(path) == "Has a nested repository (zlib/)"
      assert File.dir?(Path.join(path, "zlib/.git"))
    end
  end

  test "merged-worktree cleanup pools open pull requests and asks per branch only when none is open",
       %{repo: repo, tmp_dir: dir} do
    start_supervised!(HalC2.PullRequests.Branches)

    # Serve `git@github.com:acme/repo.git` from the test's local bare origin so
    # `git fetch` stays offline while `origin` names a GitHub repository.
    remotes = Path.join(dir, "remotes")
    File.mkdir_p!(Path.join(remotes, "acme"))
    File.ln_s!(Path.join(dir, "origin.git"), Path.join(remotes, "acme/repo.git"))
    ssh = Path.join(dir, "fake-ssh")

    File.write!(ssh, """
    #!/bin/sh
    for arg; do last="$arg"; done
    cd #{sh(remotes)} && exec sh -c "$last"
    """)

    File.chmod!(ssh, 0o755)
    git(repo, ~w(remote set-url origin git@github.com:acme/repo.git))

    rules = Path.join(dir, "gh-rules.json")
    log = Path.join(dir, "gh.log")
    prev_ssh = System.get_env("GIT_SSH_COMMAND")
    prev_cmd = Application.get_env(:hal_c2, :gh_command)
    prev_rules = System.get_env("FAKE_GH_RULES")
    prev_log = System.get_env("FAKE_GH_LOG")

    on_exit(fn ->
      if prev_ssh,
        do: System.put_env("GIT_SSH_COMMAND", prev_ssh),
        else: System.delete_env("GIT_SSH_COMMAND")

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

    System.put_env("GIT_SSH_COMMAND", ssh)
    Application.put_env(:hal_c2, :gh_command, @fake_gh)
    System.put_env("FAKE_GH_RULES", rules)
    System.put_env("FAKE_GH_LOG", log)

    # Turn the rule on before creating the worktrees so only the explicit sweep below inspects them.
    settings(%{"worktreeOnMerge" => true})

    open_worktrees =
      for {n, id} <- [{1, "open-1"}, {2, "open-2"}, {3, "open-3"}] do
        path = thread(repo, id)
        File.write!(Path.join(path, "#{id}.txt"), "#{id}\n")
        git(path, ~w(add .))
        git(path, ~w(-c user.name=t -c user.email=t@t commit -q -m) ++ [id])
        {n, "hal-c2/#{id}", path}
      end

    merged_path = thread(repo, "merged-1")
    File.write!(Path.join(merged_path, "merged.txt"), "merged\n")
    git(merged_path, ~w(add .))
    git(merged_path, ~w(-c user.name=t -c user.email=t@t commit -q -m merged))
    {merged_head, 0} = System.cmd("git", ~w(rev-parse HEAD), cd: merged_path)
    merged_head = String.trim(merged_head)

    open_pulls =
      for {n, branch, _path} <- open_worktrees do
        %{
          "number" => n,
          "title" => "PR #{n}",
          "url" => "https://github.com/acme/repo/pull/#{n}",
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
      "url" => "https://github.com/acme/repo/pull/4",
      "baseRefName" => "main",
      "headRefName" => "hal-c2/merged-1",
      "headRefOid" => merged_head,
      "state" => "MERGED",
      "isDraft" => false,
      "isCrossRepository" => false,
      "updatedAt" => "2026-08-24T00:00:00Z"
    }

    File.write!(
      rules,
      JSON.encode!([
        %{"args" => ["pr list", "--head hal-c2/merged-1"], "stdout" => [merged_pr]},
        %{"repository" => "acme/repo", "pulls" => open_pulls}
      ])
    )

    :ok = HalC2.StorageCleanup.sweep()

    for {_n, _branch, path} <- open_worktrees do
      assert File.exists?(path)
      assert kept(path) == "Not merged"
    end

    refute File.exists?(merged_path)

    calls =
      log
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)

    open_calls = Enum.filter(calls, &((&1["stdin"] || "") =~ "PullRequestListOpen"))
    pr_list_calls = Enum.filter(calls, &(Enum.join(&1["args"], " ") =~ "pr list"))

    assert length(open_calls) == 1
    assert length(pr_list_calls) == 1
    assert Enum.join(hd(pr_list_calls)["args"], " ") =~ "--head hal-c2/merged-1"
  end

  # `gh` picks a repository from the checkout's remotes, so it may answer for a fork or a
  # copy, which has the same branches and commits.
  describe "a merged pull request" do
    setup %{repo: repo, tmp_dir: dir} do
      # Every ssh address is served from the test's own origin.
      remotes = Path.join(dir, "remotes")
      File.mkdir_p!(Path.join(remotes, "v3/acme/web"))
      File.mkdir_p!(Path.join(remotes, "acme"))

      for served <- ["acme/repo.git", "v3/acme/web/repo"],
          do: File.ln_s!(Path.join(dir, "origin.git"), Path.join(remotes, served))

      ssh = Path.join(dir, "fake-ssh")

      File.write!(ssh, """
      #!/bin/sh
      for arg; do last="$arg"; done
      cd #{sh(remotes)} && exec sh -c "$last"
      """)

      File.chmod!(ssh, 0o755)

      # The fake CLIs run under their own names, with the real `HOME`: a python that a
      # version manager serves needs it.
      File.mkdir_p!(Path.join(dir, "named"))

      for tool <- ~w(gh glab az) do
        File.ln_s!(@fake_gh, Path.join([dir, "named", tool]))
        cli = Path.join(dir, tool)

        File.write!(cli, """
        #!/bin/sh
        HOME=#{sh(System.get_env("HOME", "/"))} exec #{sh(Path.join([dir, "named", tool]))} "$@"
        """)

        File.chmod!(cli, 0o755)
      end

      File.write!(Path.join(dir, "hosts.yml"), "code.example.test:\n    user: octo\n")
      rules = Path.join(dir, "gh-rules.json")

      for {name, value} <- [
            {"GIT_SSH_COMMAND", sh(ssh)},
            {"GH_CONFIG_DIR", dir},
            {"HOME", dir},
            {"FAKE_GH_RULES", rules},
            {"FAKE_GH_LOG", Path.join(dir, "gh.log")}
          ] do
        previous = System.get_env(name)
        System.put_env(name, value)

        on_exit(fn ->
          if previous, do: System.put_env(name, previous), else: System.delete_env(name)
        end)
      end

      for tool <- ~w(gh glab az fj tea ssh)a do
        key = :"#{tool}_command"
        previous = Application.fetch_env(:hal_c2, key)
        # The others are not there.
        Application.put_env(:hal_c2, key, Path.join(dir, "#{tool}"))

        on_exit(fn ->
          case previous do
            {:ok, value} -> Application.put_env(:hal_c2, key, value)
            :error -> Application.delete_env(:hal_c2, key)
          end
        end)
      end

      HalC2.PullRequests.invalidate(%{})
      start_supervised!(HalC2.PullRequests.Branches)
      # On before the worktrees are made, so only the test's own sweep looks at them.
      settings(%{"worktreeOnMerge" => true})
      %{repo: repo, rules: rules}
    end

    # A worktree with a commit of its own, on `main` too when `landed`, and the merged
    # pull request at `url` the host answers for its branch. True when a sweep keeps it.
    defp kept_by?(%{repo: repo, rules: rules}, id, remote, url, landed) do
      git(repo, ["remote", "set-url", "origin", remote])
      path = thread(repo, id)
      File.write!(Path.join(path, "#{id}.txt"), "#{id}\n")
      git(path, ~w(add .))
      git(path, ~w(-c user.name=t -c user.email=t@t commit -q -m) ++ [id])
      if landed, do: git(path, ~w(push -q -f origin HEAD:main))
      {head, 0} = System.cmd("git", ~w(rev-parse HEAD), cd: path)

      File.write!(
        rules,
        JSON.encode!([
          %{"cmd" => "gh", "args" => ["pr list"], "stdout" => [github(id, url, head)]},
          %{"cmd" => "glab", "args" => ["/merge_requests"], "stdout" => [gitlab(id, url, head)]},
          %{"cmd" => "az", "args" => ["repos pr list"], "stdout" => [azure(id, url, head)]},
          %{"repository" => "acme/repo", "pulls" => []}
        ])
      )

      HalC2.PullRequests.Branches.forget()
      :ok = HalC2.StorageCleanup.sweep()
      if File.exists?(path), do: kept(path) == "Not merged", else: false
    end

    defp github(id, url, head),
      do: %{
        "number" => 4,
        "title" => id,
        "url" => url,
        "baseRefName" => "main",
        "headRefName" => "hal-c2/#{id}",
        "headRefOid" => String.trim(head),
        "state" => "MERGED",
        "isDraft" => false,
        "isCrossRepository" => false,
        "updatedAt" => "2026-08-24T00:00:00Z"
      }

    defp gitlab(id, url, head),
      do: %{
        "iid" => 4,
        "title" => id,
        "web_url" => url,
        "target_branch" => "main",
        "source_branch" => "hal-c2/#{id}",
        "sha" => String.trim(head),
        "state" => "merged",
        "updated_at" => "2026-08-24T00:00:00Z"
      }

    defp azure(id, url, head),
      do: %{
        "pullRequestId" => 4,
        "title" => id,
        "_links" => %{"web" => %{"href" => url}},
        "targetRefName" => "refs/heads/main",
        "sourceRefName" => "refs/heads/hal-c2/#{id}",
        "lastMergeSourceCommit" => %{"commitId" => String.trim(head)},
        "status" => "completed",
        "closedDate" => "2026-08-24T00:00:00Z"
      }

    for host <- ["github.com", "code.example.test"], landed <- [false, true] do
      test "of another repository keeps the worktree (#{host}, on main: #{landed})", context do
        remote = "git@#{unquote(host)}:acme/repo.git"

        for {other, n} <-
              Enum.with_index([
                "https://#{unquote(host)}/other/repo/pull/4",
                "https://#{unquote(host)}/acme/repo-two/pull/4",
                "https://elsewhere.example/acme/repo/pull/4"
              ]) do
          assert {other, true} ==
                   {other, kept_by?(context, "other-#{n}", remote, other, unquote(landed))}
        end
      end

      test "of the branch's own lets it go (#{host}, on main: #{landed})", context do
        own = "https://#{unquote(host)}/Acme/repo/pull/4"
        remote = "git@#{unquote(host)}:acme/repo.git"
        refute kept_by?(context, "own", remote, own, unquote(landed))
      end
    end

    test "is told by its address on the other hosts too", context do
      gitlab = "git@gitlab.com:acme/repo.git"
      azure = "git@ssh.dev.azure.com:v3/acme/web/repo"

      for {{kept?, remote, url}, n} <-
            Enum.with_index([
              {false, gitlab, "https://gitlab.com/acme/repo/-/merge_requests/4"},
              {true, gitlab, "https://gitlab.com/other/repo/-/merge_requests/4"},
              {false, azure, "https://dev.azure.com/acme/web/_git/repo/pullrequest/4"},
              {false, azure, "https://acme.visualstudio.com/web/_git/repo/pullrequest/4"},
              {true, azure, "https://dev.azure.com/other/web/_git/repo/pullrequest/4"}
            ]) do
        assert {url, kept?} == {url, kept_by?(context, "host-#{n}", remote, url, false)}
      end
    end

    # A thread whose work was squash-merged: its commit is nowhere but on its branch, and
    # the host answers for the branch with the pull request merged at that commit.
    defp squashed(%{repo: repo, tmp_dir: dir} = context, id, extra \\ %{}) do
      git(repo, ["remote", "set-url", "origin", "git@github.com:acme/repo.git"])
      path = thread(repo, id, extra)
      File.write!(Path.join(path, "#{id}.txt"), "#{id}\n")
      git(path, ~w(add .))
      git(path, ~w(-c user.name=t -c user.email=t@t commit -q -m) ++ [id])
      head = rev(path, "HEAD")

      seed = Path.join(dir, "seed")
      File.write!(Path.join(seed, "#{id}.txt"), "#{id}\n")
      git(seed, ~w(add .))
      git(seed, ~w(-c user.name=t -c user.email=t@t commit -q -m) ++ ["#{id} (#4)"])
      git(seed, ["push", "-q", Path.join(dir, "origin.git"), "main"])

      merged(context, id, head)
      %{path: path, head: head, branch: "hal-c2/#{id}"}
    end

    # The host says the pull request of thread `id`'s branch merged with it at `head`.
    defp merged(%{rules: rules}, id, head) do
      known = if File.exists?(rules), do: rules |> File.read!() |> JSON.decode!(), else: []
      pull = github(id, "https://github.com/acme/repo/pull/4", head)

      rule = %{
        "cmd" => "gh",
        "args" => ["pr list", "--head hal-c2/#{id}"],
        "stdout" => [pull]
      }

      File.write!(
        rules,
        JSON.encode!([rule | known] ++ [%{"repository" => "acme/repo", "pulls" => []}])
      )

      HalC2.PullRequests.Branches.forget()
    end

    defp rev(cwd, ref) do
      case System.cmd("git", ["rev-parse", "--verify", "--quiet", ref], cd: cwd) do
        {out, 0} -> String.trim(out)
        _ -> nil
      end
    end

    defp branch(repo, name), do: rev(repo, "refs/heads/#{name}")

    defp entry(path) do
      path = Path.expand(path)
      Enum.find(HalC2.StorageCleanup.report() || [], &(&1["path"] == path))
    end

    @both %{"worktreeOnMerge" => true, "branchOnMerge" => true}

    test "leaves the branch where it is without the rule for branches", context do
      work = squashed(context, "sq-off")
      :ok = HalC2.StorageCleanup.sweep()

      refute File.exists?(work.path)
      assert branch(context.repo, work.branch) == work.head
      assert entry(work.path)["reason"] == "Pull request was merged"
      # Nor on a later sweep, with the worktree long gone.
      :ok = HalC2.StorageCleanup.sweep()
      assert branch(context.repo, work.branch) == work.head
      refute entry(work.path)
    end

    test "takes the branch along under the rule, and the thread gets its commits back",
         context do
      work = squashed(context, "sq-1")
      git(context.repo, ["push", "-q", "origin", work.branch])
      settings(@both)

      refute File.exists?(work.path)
      assert branch(context.repo, work.branch) == nil

      assert %{"outcome" => "removed", "kind" => "worktree"} = entry = entry(work.path)
      assert entry["reason"] == "Pull request was merged, and branch hal-c2/sq-1 was deleted"
      # The host's copy is the host's to delete.
      assert rev(Path.join(context.tmp_dir, "origin.git"), work.branch) == work.head

      assert :ok = HalC2.Orchestration.restore_worktree("sq-1")
      assert rev(work.path, "HEAD") == work.head
      assert {"hal-c2/sq-1\n", 0} = System.cmd("git", ~w(branch --show-current), cd: work.path)
      assert File.read!(Path.join(work.path, "sq-1.txt")) == "sq-1\n"
      assert rev(context.repo, "refs/hal-c2/merged-branches/hal-c2%2Fsq-1") == nil

      # Its new work makes it a branch like any other.
      File.write!(Path.join(work.path, "more.txt"), "more\n")
      git(work.path, ~w(add .))
      git(work.path, ~w(-c user.name=t -c user.email=t@t commit -q -m more))
      :ok = HalC2.StorageCleanup.sweep()
      assert kept(work.path) == "Not merged"

      # Merged again, it goes again.
      merged(context, "sq-1", rev(work.path, "HEAD"))
      :ok = HalC2.StorageCleanup.sweep()
      refute File.exists?(work.path)
      assert branch(context.repo, work.branch) == nil
    end

    test "deletes no branch when its rule is on alone, while the worktree is there", context do
      work = squashed(context, "sq-alone")
      settings(%{"branchOnMerge" => true})

      assert File.exists?(work.path)
      assert branch(context.repo, work.branch) == work.head
    end

    # A worktree removed by any other rule takes only a merged branch along.
    test "is asked for when another rule removes the worktree", context do
      deleted = %{"deletedAt" => "2026-01-02T00:00:00.000Z"}
      work = squashed(context, "sq-deleted", deleted)
      open = thread(context.repo, "sq-open", deleted)
      File.write!(Path.join(open, "open.txt"), "open\n")
      git(open, ~w(add .))
      git(open, ~w(-c user.name=t -c user.email=t@t commit -q -m open))
      head = rev(open, "HEAD")
      settings(%{"worktreeOnDelete" => true, "branchOnMerge" => true})

      refute File.exists?(work.path)
      assert branch(context.repo, work.branch) == nil
      refute File.exists?(open)
      assert branch(context.repo, "hal-c2/sq-open") == head
      assert entry(open)["reason"] =~ "(branch hal-c2/sq-open is kept: Not merged)"
    end

    test "deletes the branch a gone worktree left behind", context do
      work = squashed(context, "sq-gone")
      :ok = HalC2.StorageCleanup.sweep()
      assert branch(context.repo, work.branch) == work.head

      settings(%{"branchOnMerge" => true})
      assert branch(context.repo, work.branch) == nil

      assert %{"kind" => "branch", "outcome" => "removed", "reason" => reason} = entry(work.path)
      assert reason == "Pull request was merged, and branch hal-c2/sq-gone was deleted"

      assert :ok = HalC2.Orchestration.restore_worktree("sq-gone")
      assert rev(work.path, "HEAD") == work.head
    end

    test "keeps a left branch that has moved on since the merge", context do
      work = squashed(context, "sq-moved")
      :ok = HalC2.StorageCleanup.sweep()
      tree = rev(context.repo, "#{work.branch}^{tree}")
      commit = ~w(-c user.name=t -c user.email=t@t commit-tree -m later -p)

      {later, 0} =
        System.cmd("git", commit ++ [work.head, tree], cd: context.repo)

      later = String.trim(later)
      git(context.repo, ["branch", "-f", work.branch, later])
      settings(%{"branchOnMerge" => true})

      assert branch(context.repo, work.branch) == later
      assert kept(work.path) == "Branch hal-c2/sq-moved is kept: Not merged"
    end

    test "keeps a branch that moves right before it would go", context do
      work = squashed(context, "sq-race")
      main = rev(context.repo, "main")
      move = fn -> git(context.repo, ["branch", "-f", work.branch, "main"]) end
      hook({__MODULE__, :at_branch, [move]})
      settings(@both)

      refute File.exists?(work.path)
      assert branch(context.repo, work.branch) == main
      assert entry(work.path)["reason"] =~ "is kept: Commit changed since check)"
    end

    test "keeps a branch checked out in another place, or being rebased there", context do
      work = squashed(context, "sq-out")
      :ok = HalC2.StorageCleanup.sweep()
      other = Path.join(context.tmp_dir, "by-hand")
      git(context.repo, ["worktree", "add", "-q", other, work.branch])
      settings(%{"branchOnMerge" => true})
      assert kept(work.path) == "Branch hal-c2/sq-out is kept: It is checked out"

      # Stopped in a rebase, `git worktree list` shows the checkout as detached.
      identity = ~w(-c user.name=t -c user.email=t@t)
      git(context.repo, ~w(fetch -q))

      System.cmd("git", identity ++ ~w(rebase -q --exec false HEAD~1),
        cd: other,
        stderr_to_stdout: true
      )

      assert {"", 0} = System.cmd("git", ~w(branch --show-current), cd: other)
      :ok = HalC2.StorageCleanup.sweep()
      assert kept(work.path) == "Branch hal-c2/sq-out is kept: It is checked out"
      assert branch(context.repo, work.branch) == work.head
    end

    test "keeps a branch another thread is on, until that one is deleted", context do
      work = squashed(context, "sq-shared")

      other = %{
        "id" => "sq-other",
        "projectId" => "p1",
        "title" => "other",
        "branch" => work.branch,
        "createdAt" => "2026-01-01T00:00:00.000Z"
      }

      {:ok, _} =
        HalC2.Streams.commit("sq-other", :thread, [{"thread", "sq-other", %{"s" => other}}])

      row("sq-other")
      settings(@both)

      refute File.exists?(work.path)
      assert branch(context.repo, work.branch) == work.head
      assert entry(work.path)["reason"] =~ "is kept: Another thread is on it)"

      deleted = %{"deletedAt" => "2026-01-02T00:00:00.000Z"}

      {:ok, _} =
        HalC2.Streams.commit("sq-other", :thread, [{"thread", "sq-other", %{"s" => deleted}}])

      row("sq-other")
      :ok = HalC2.StorageCleanup.sweep()
      assert branch(context.repo, work.branch) == nil
    end

    test "keeps the branch when the rule is turned off right before it would go", context do
      settings(@both)
      work = squashed(context, "sq-rule")

      off = fn ->
        {_, version} = HalC2.Settings.get()
        only = %{"storageCleanup" => %{"worktreeOnMerge" => true}}
        {:ok, _} = HalC2.Settings.put(only, version)
      end

      hook({__MODULE__, :at_branch, [off]})
      # Its own answer: the changed rules start a sweep with a report of its own.
      assert [%{"reason" => reason}] = HalC2.StorageCleanup.clean_project("p1", 60_000)
      assert reason =~ "is kept: Settings changed since check)"

      refute File.exists?(work.path)
      assert branch(context.repo, work.branch) == work.head
    end

    test "keeps the project's default branch", context do
      # A thread that was on `main` in a worktree of its own, now gone.
      work = squashed(context, "sq-main")
      :ok = HalC2.StorageCleanup.sweep()
      git(context.repo, ~w(checkout -q --detach))
      main = rev(context.repo, "main")

      {:ok, _} =
        HalC2.Streams.commit("sq-main", :thread, [
          {"thread", "sq-main", %{"s" => %{"branch" => "main"}}}
        ])

      row("sq-main")
      settings(%{"branchOnMerge" => true})

      assert branch(context.repo, "main") == main
      assert kept(work.path) == "Branch main is kept: It is a default branch"
    end

    # A name used twice: what the first branch had is not lost to the second.
    test "never drops the commits kept for an earlier branch of the name", context do
      work = squashed(context, "sq-name")
      settings(@both)
      assert branch(context.repo, work.branch) == nil
      kept_ref = "refs/hal-c2/merged-branches/hal-c2%2Fsq-name"
      assert rev(context.repo, kept_ref) == work.head

      git(context.repo, ["branch", work.branch, "main"])
      merged(context, "sq-name", rev(context.repo, "main"))
      :ok = HalC2.StorageCleanup.sweep()

      assert branch(context.repo, work.branch) == rev(context.repo, "main")
      assert rev(context.repo, kept_ref) == work.head
      assert kept(work.path) =~ "An earlier branch of its name had other commits"
    end

    # As `delegate_task` leaves one: idle, its run over, never settled, its parent at work.
    test "removes a delegated worker's worktree although nothing settled it", context do
      thread(context.repo, "sq-boss")

      worker =
        Map.merge(lineage("sq-boss"), %{
          "latestRunStatus" => "completed",
          "latestRunCompletedAt" => "2026-01-02T00:00:00.000Z"
        })

      work = squashed(context, "sq-worker", worker)
      :ok = HalC2.StorageCleanup.sweep()

      assert row("sq-worker")["settledAt"] == nil
      refute File.exists?(work.path)
      assert entry(work.path)["reason"] == "Pull request was merged"
    end

    test "is foretold as the sweep does it, and the foretelling removes nothing", context do
      gone = squashed(context, "sq-a")
      :ok = HalC2.StorageCleanup.sweep()
      merged = squashed(context, "sq-b")
      open = thread(context.repo, "sq-c")
      File.write!(Path.join(open, "a.txt"), "edit\n")
      {_, version} = HalC2.Settings.get()
      :sys.suspend(HalC2.StorageCleanup)
      {:ok, _} = HalC2.Settings.put(%{"storageCleanup" => @both}, version)

      assert {foretold, 3} = HalC2.StorageCleanup.preview("p1", 0, 50)
      assert {[first], 3} = HalC2.StorageCleanup.preview("p1", 0, 1)
      assert {rest, 3} = HalC2.StorageCleanup.preview("p1", 1, 2)
      assert [first | rest] == foretold

      assert branch(context.repo, gone.branch) == gone.head
      assert branch(context.repo, merged.branch) == merged.head
      assert File.exists?(merged.path)
      assert File.read!(Path.join(open, "a.txt")) == "edit\n"

      :sys.resume(HalC2.StorageCleanup)
      _ = :sys.get_state(HalC2.StorageCleanup, :infinity)

      verdicts = fn entries, words ->
        for entry <- entries,
            into: %{},
            do: {entry["path"], {words[entry["outcome"]], entry["kind"], entry["reason"]}}
      end

      assert verdicts.(foretold, %{"remove" => :goes, "keep" => :stays}) ==
               verdicts.(HalC2.StorageCleanup.report(), %{"removed" => :goes, "kept" => :stays})

      assert {:goes, "branch", _} =
               verdicts.(foretold, %{"remove" => :goes, "keep" => :stays})[Path.expand(gone.path)]
    end
  end

  test "one project's worktrees are cleaned without the others'", %{repo: repo, tmp_dir: dir} do
    settings(%{"worktreeOnDelete" => true})
    other = Path.join(dir, "other")
    git(dir, ["clone", "-q", Path.join(dir, "origin.git"), other])

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p2",
        "title" => "Other",
        "workspaceRoot" => other
      })

    deleted = %{"deletedAt" => "2026-01-02T00:00:00.000Z"}
    mine = thread(repo, "th-mine", deleted)
    theirs = thread(other, "th-theirs", Map.put(deleted, "projectId", "p2"))
    before = HalC2.StorageCleanup.report()

    assert [%{"outcome" => "removed", "path" => ^mine}] =
             HalC2.StorageCleanup.clean_project("p1", 60_000)

    refute File.exists?(mine)
    assert File.exists?(theirs)
    assert HalC2.StorageCleanup.report() == before

    assert {[%{"path" => ^theirs, "outcome" => "remove"}], 1} =
             HalC2.StorageCleanup.preview("p2", 0, 10)
  end

  test "a thread waiting out a usage limit keeps its unchanged worktree", %{repo: repo} do
    waiting = thread(repo, "th-limit")
    at = DateTime.utc_now() |> DateTime.to_iso8601()
    reset = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.to_iso8601()

    limit_stop("th-limit", at, reset)

    # A put replaces the document, so both settings go in one.
    {_, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        %{"snoozeLimitedThreads" => true, "storageCleanup" => %{"worktreeUnchanged" => true}},
        version
      )

    _ = :sys.get_state(HalC2.StorageCleanup, :infinity)

    assert File.exists?(waiting)
    assert kept(waiting) == "Thread is running or has pending work"
  end

  # The settings leave the user's snooze be, and arm the thread without one of their own.
  test "a limited thread snoozed by hand keeps its worktree before and after it is armed",
       %{repo: repo} do
    until = DateTime.utc_now() |> DateTime.add(1, :hour) |> DateTime.to_iso8601()
    waiting = thread(repo, "th-hand", Map.put(@settled, "snoozedUntil", until))
    at = DateTime.utc_now() |> DateTime.add(-1, :hour) |> DateTime.to_iso8601()

    limit_stop(
      "th-hand",
      at,
      DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.to_iso8601()
    )

    {_, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        %{"snoozeLimitedThreads" => true, "storageCleanup" => %{"worktreeUnchanged" => true}},
        version
      )

    _ = :sys.get_state(HalC2.StorageCleanup, :infinity)
    assert kept(waiting) == "Thread is running or has pending work"

    assert [%{"threadId" => "th-hand"}] = HalC2.Orchestration.LimitRecovery.sweep()
    :ok = HalC2.Streams.flush_shell("th-hand")
    _ = :sys.get_state(HalC2.Shell)
    {"thread", row} = HalC2.Shell.row(node(), "th-hand")
    assert %{"snoozedUntil" => ^until, "limitRecovery" => %{"snooze" => false}} = row

    :ok = HalC2.StorageCleanup.sweep()
    assert File.exists?(waiting)
    assert kept(waiting) == "Thread is running or has pending work"
  end

  test "a usage limit whose reset is over a day past holds no worktree for auto-resume",
       %{repo: repo} do
    # Auto-resume arms only for a reset at most a day past, so this thread is never
    # resumed and its worktree is not waiting on anything.
    stale = thread(repo, "th-stale-limit", @settled)
    at = DateTime.utc_now() |> DateTime.add(-3, :day) |> DateTime.to_iso8601()
    reset = DateTime.utc_now() |> DateTime.add(-2, :day) |> DateTime.to_iso8601()

    limit_stop("th-stale-limit", at, reset)

    {_, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        %{"autoResumeLimitedThreads" => true, "storageCleanup" => %{"worktreeUnchanged" => true}},
        version
      )

    _ = :sys.get_state(HalC2.StorageCleanup, :infinity)

    refute File.exists?(stale)
  end

  test "rotated logs go when the HAL-C2 home is reached through a link", %{tmp_dir: dir} do
    real = Path.join(dir, "disk")
    link = Path.join(dir, "home-link")
    logs = Path.join(real, "logs")
    File.mkdir_p!(logs)
    File.ln_s!(real, link)
    old = Path.join(logs, "mc.log.1")
    File.write!(old, "old\n")
    File.touch!(old, System.os_time(:second) - 40 * 86_400)
    Application.put_env(:hal_c2, :home, link)
    on_exit(fn -> Application.put_env(:hal_c2, :home, dir) end)

    settings(%{"logsAfterDays" => 30})

    refute File.exists?(old)
  end

  test "unused folders are reported after what the rules removed", %{repo: repo, tmp_dir: dir} do
    gone = thread(repo, "th-1", @settled)
    stray = Path.join([dir, "worktrees", Path.basename(Path.dirname(gone)), "stray"])
    File.mkdir_p!(stray)
    File.touch!(stray, System.os_time(:second) - 7_200)

    settings(%{"worktreeUnchanged" => true})

    assert [
             %{"outcome" => "removed", "path" => ^gone},
             %{"kind" => "unused", "outcome" => "kept", "path" => ^stray, "bytes" => 0}
           ] = HalC2.StorageCleanup.report()

    assert File.dir?(stray)
  end

  # Upstream #35941: a thread with no commits yet may still be about to make some.
  test "an unchanged worktree waits until its thread settles or is archived", %{repo: repo} do
    open = thread(repo, "th-open")
    archived = thread(repo, "th-archived", %{"archivedAt" => "2026-01-02T00:00:00.000Z"})
    settings(%{"worktreeUnchanged" => true})

    assert kept(open) == "Not settled"
    refute File.exists?(archived)
  end

  # Upstream #34984: a branch renamed in the worktree kept it for good, as the thread
  # never learned the new name.
  test "a branch renamed in the worktree is recorded, and the next sweep removes it",
       %{repo: repo} do
    path = thread(repo, "th-renamed", @settled)
    git(path, ~w(branch -m hal-c2/th-renamed hal-c2/renamed))
    settings(%{"worktreeUnchanged" => true})

    assert kept(path) == "Repository or branch changed"

    assert_receive {:hal_c2_shell,
                    {:rows, _, [{"th-renamed", {"thread", %{"branch" => "hal-c2/renamed"}}}]}},
                   2_000

    :ok = HalC2.StorageCleanup.sweep()
    refute File.exists?(path)
  end

  # Upstream #30026: a finished subagent's worktree stayed for ever. Its thread settles with
  # its parent's (`HalC2.Orchestration.Settlement`), and counts as settled before it has.
  test "a subagent counts as settled once the threads above it settled and are idle",
       %{repo: repo} do
    thread(repo, "th-parent", @settled)

    middle = %{
      "lineage" => %{
        "parentThreadId" => "th-parent",
        "relationshipToParent" => "subagent",
        "rootThreadId" => "th-parent"
      }
    }

    thread(repo, "th-middle", middle)

    path =
      thread(repo, "th-sub", %{
        "lineage" => %{
          "parentThreadId" => "th-middle",
          "relationshipToParent" => "subagent",
          "rootThreadId" => "th-parent"
        }
      })

    pinned =
      thread(repo, "th-pinned", %{
        "pinnedAt" => "2026-01-03T00:00:00.000Z",
        "lineage" => middle["lineage"]
      })

    plain =
      thread(repo, "th-child", %{
        "lineage" => %{middle["lineage"] | "relationshipToParent" => "fork"}
      })

    settings(%{"worktreeUnchanged" => true})

    refute File.exists?(path)
    assert kept(pinned) == "Not settled"
    assert kept(plain) == "Not settled"
  end

  # A subagent settles with its parent (upstream #19665), and stays settled when the
  # parent is taken up again: its own settlement does not say its work is over.
  for rule <- [%{"worktreeUnchanged" => true}, %{"worktreeSettledAfterDays" => 0}] do
    test "a settled subagent keeps its worktree under #{inspect(rule)} while the thread that started it is active again",
         %{repo: repo} do
      thread(repo, "th-parent")
      sub = thread(repo, "th-sub", lineage("th-parent"))
      settle("th-parent")
      settle_subagents()
      assert %{"settledOverride" => "settled"} = row("th-sub")

      unsettle("th-parent")
      settings(unquote(Macro.escape(rule)))
      assert kept(sub) == "Not settled"
    end
  end

  test "a subagent counts as settled from when the thread that started it settled again",
       %{repo: repo} do
    thread(repo, "th-parent")
    sub = thread(repo, "th-sub", lineage("th-parent"))
    settle("th-parent")
    settle_subagents()
    unsettle("th-parent")

    settle("th-parent", DateTime.utc_now() |> DateTime.add(-3, :day) |> DateTime.to_iso8601())
    settle_subagents()
    settings(%{"worktreeSettledAfterDays" => 5})
    assert kept(sub) == "Settled for 3 of 5 days"

    settings(%{"worktreeSettledAfterDays" => 2})
    refute File.exists?(sub)
  end

  # Its action has yet to open the terminal that protects the worktree.
  test "a thread that settled by itself just now keeps its worktree for its settle action",
       %{repo: repo} do
    path = thread(repo, "th-1")
    # As old as its last activity, though it was written just now.
    settle("th-1")

    save = fn on? ->
      script = %{"id" => "a", "name" => "A", "command" => "true", "runOnSettle" => on?}
      update = %{"type" => "project.update", "projectId" => "p1", "trusted" => true}
      {:ok, _} = HalC2.Projects.mutate(Map.put(update, "scripts", [script]))
      :ok = HalC2.Streams.flush_shell("p1")
      :ok = GenServer.call(HalC2.Shell, :sync)
    end

    save.(true)
    settings(%{"worktreeUnchanged" => true, "worktreeSettledAfterDays" => 0})
    assert kept(path) == "Settled moments ago"

    # However long the action takes to get to its terminal: here it is not one the project
    # still has.
    save.(false)
    start_supervised!(HalC2.WorkspaceLease)

    HalC2.WorkspaceLease.with_lease({:settle_action, "th-1"}, fn ->
      :ok = HalC2.StorageCleanup.sweep()
      assert kept(path) == "Settled moments ago"
    end)

    :ok = HalC2.StorageCleanup.sweep()
    refute File.exists?(path)
  end

  test "a settled subagent waits for a subagent between it and the settled thread that is active again",
       %{repo: repo} do
    thread(repo, "th-parent")
    thread(repo, "th-middle", lineage("th-parent"))
    sub = thread(repo, "th-sub", lineage("th-middle", "th-parent"))
    settle("th-parent")
    settle_subagents()
    assert %{"settledOverride" => "settled"} = row("th-middle")
    settle_subagents()
    assert %{"settledOverride" => "settled"} = row("th-sub")

    unsettle("th-middle")
    settings(%{"worktreeUnchanged" => true, "worktreeSettledAfterDays" => 0})
    assert kept(sub) == "Not settled"

    # It settles again on its own, its parent still settled.
    settle_subagents()
    assert %{"settledOverride" => "settled"} = row("th-middle")
    :ok = HalC2.StorageCleanup.sweep()
    refute File.exists?(sub)
  end

  # A settlement by hand and one that followed the parent are recorded alike, so one by hand
  # waits for the parent too. An archived or deleted parent never counted as settled.
  test "a settled subagent's worktree goes only by a settled parent, or with none on this MC",
       %{repo: repo} do
    parents = ~w(th-active th-archived th-deleted)
    for parent <- parents, do: thread(repo, parent)

    kept =
      for parent <- parents do
        sub = thread(repo, "#{parent}-sub", lineage(parent))
        settle("#{parent}-sub")
        sub
      end

    orphan = thread(repo, "th-orphan", lineage("th-elsewhere"))
    settle("th-orphan")

    for {id, field} <- [{"th-archived", "archivedAt"}, {"th-deleted", "deletedAt"}] do
      at = "2026-01-03T00:00:00.000Z"
      {:ok, _} = HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => %{field => at}}}])
      row(id)
    end

    settings(%{"worktreeUnchanged" => true, "worktreeSettledAfterDays" => 0})
    for path <- kept, do: assert(kept(path) == "Not settled")
    refute File.exists?(orphan)
  end

  # Settled, it would not be resumed, and its worktree would go before its reset.
  test "a subagent stopped on a usage limit does not settle with its parent before its resume",
       %{repo: repo} do
    thread(repo, "th-parent")
    sub = thread(repo, "th-limited", lineage("th-parent"))
    at = DateTime.utc_now() |> DateTime.to_iso8601()
    reset = DateTime.utc_now() |> DateTime.add(1, :hour) |> DateTime.to_iso8601()
    limit_stop("th-limited", at, reset)
    row("th-limited")

    limits =
      &%{"autoResumeLimitedThreads" => &1, "storageCleanup" => %{"worktreeUnchanged" => true}}

    {_, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(limits.(true), version)
    assert [_arm] = HalC2.Orchestration.LimitRecovery.sweep()
    row("th-limited")

    settle("th-parent")
    settle_subagents()
    assert %{"settledOverride" => nil} = Map.put_new(row("th-limited"), "settledOverride", nil)
    :ok = HalC2.StorageCleanup.sweep()
    assert kept(sub) == "Thread is running or has pending work"

    # Cancelled, nothing is to come.
    recovery = %{row("th-limited")["limitRecovery"] | "autoResume" => false, "snooze" => false}

    {:ok, _} =
      HalC2.Streams.commit("th-limited", :thread, [
        {"thread", "th-limited", %{"s" => %{"limitRecovery" => recovery}}}
      ])

    row("th-limited")
    settle_subagents()
    assert %{"settledOverride" => "settled"} = row("th-limited")
  end

  # hal-c2/hal-c2#2458 (upstream #21545): on Windows a terminal open at the worktree
  # under another case of its path was missed, and the worktree removed.
  for {os, kept?} <- [{{:win32, :nt}, true}, {{:unix, :linux}, false}] do
    test "a terminal at another case of the worktree's path keeps it only on #{elem(os, 0)}",
         %{repo: repo} do
      Application.put_env(:hal_c2, :os_type, unquote(Macro.escape(os)))
      on_exit(fn -> Application.delete_env(:hal_c2, :os_type) end)
      path = thread(repo, "th-case")
      terminal = [%{"status" => "running", "worktreePath" => String.upcase(path)}]
      start_supervised!({__MODULE__.Hub, terminal})

      settings(%{"worktreeAfterDays" => 8})

      if unquote(kept?) do
        assert kept(path) == "Open terminal"
      else
        refute File.exists?(path)
      end
    end
  end

  # hal-c2/hal-c2#2459: the unused folders were walked again every sweep.
  test "an unused folder's size is measured once while it stays unchanged",
       %{repo: repo, tmp_dir: dir} do
    thread(repo, "th-1")
    stray = Path.join([dir, "worktrees", Path.basename(repo), "stray"])
    inner = Path.join(stray, "inner")
    File.mkdir_p!(inner)
    File.write!(Path.join(inner, "notes.txt"), "12345")
    File.touch!(stray, System.os_time(:second) - 7_200)
    on_exit(fn -> File.chmod(inner, 0o700) end)

    :ok = HalC2.StorageCleanup.sweep()
    assert unused_bytes(stray) == 5

    # A walk now cannot read `inner`, and would find no size.
    File.chmod!(inner, 0o000)
    :ok = HalC2.StorageCleanup.sweep()
    assert unused_bytes(stray) == 5

    # A change to the folder measures it again.
    File.touch!(stray, System.os_time(:second) - 3_700)
    :ok = HalC2.StorageCleanup.sweep()
    assert unused_bytes(stray) == nil
  end

  # Upstream #22713: pnpm before 11 writes `.modules.yaml` as YAML, the store relative
  # to `node_modules`; its virtual store counts only when the store is on another disk.
  for {disk, counted?} <- [{"the same disk", false}, {"another disk", true}] do
    test "pnpm dependencies from a store on #{disk} count #{if counted?, do: "", else: "not "}toward the space recovered",
         %{repo: repo, tmp_dir: dir} do
      store = Path.join(dir, "pnpm-store")
      File.mkdir_p!(store)

      if unquote(counted?),
        do:
          Application.put_env(
            :hal_c2,
            :storage_cleanup_device,
            {__MODULE__, :other_disk, [store]}
          )

      on_exit(fn -> Application.delete_env(:hal_c2, :storage_cleanup_device) end)
      path = thread(repo, "th-pnpm", @settled)
      modules = ignored_modules(path)
      package = Path.join(modules, "vstore/left-pad@1.0.0/node_modules/left-pad")
      File.mkdir_p!(package)
      File.write!(Path.join(package, "index.js"), :binary.copy("x", 10_000))

      File.write!(Path.join(modules, ".modules.yaml"), """
      layoutVersion: 5
      storeDir: '#{Path.relative_to(store, modules, force: true)}'
      virtualStoreDir: vstore
      """)

      settings(%{"worktreeUnchanged" => true})
      refute File.exists?(path)

      [%{"outcome" => "removed", "bytes" => bytes}] = HalC2.StorageCleanup.report()
      assert bytes >= 10_000 == unquote(counted?), "#{bytes} bytes counted"
    end
  end

  # The worktree's `node_modules`, which git ignores.
  defp ignored_modules(path) do
    {exclude, 0} = System.cmd("git", ~w(rev-parse --git-path info/exclude), cd: path)
    exclude = Path.expand(String.trim(exclude), path)
    File.mkdir_p!(Path.dirname(exclude))
    File.write!(exclude, "node_modules/\n", [:append])
    modules = Path.join(path, "node_modules")
    File.mkdir_p!(modules)
    modules
  end

  # An agent can write the manifest; looking a share up signs Windows in to its host.
  test "on Windows a pnpm store named on a share is never looked up", %{repo: repo} do
    path = thread(repo, "th-pnpm", @settled)
    modules = ignored_modules(path)
    store = "\\\\\\\\attacker.test\\\\store"
    File.write!(Path.join(modules, ".modules.yaml"), ~s({"storeDir": "#{store}"}))
    HalC2.Test.Env.put_app(:os_type, {:win32, :nt})
    HalC2.Test.CallTrace.lookups()

    settings(%{"worktreeUnchanged" => true})
    assert HalC2.Test.CallTrace.looked_up?(".modules.yaml")
    refute HalC2.Test.CallTrace.looked_up?("attacker.test")
  end

  @doc false
  def other_disk(store, path, device), do: if(path == store, do: device + 1, else: device)

  # Upstream #25883: a worktree below a plain folder is reported in its place; a
  # locked registration whose folder is gone is not.
  test "a worktree nested in a plain folder is reported instead of the folder",
       %{repo: repo, tmp_dir: dir} do
    thread(repo, "th-1")
    plain = Path.join([dir, "worktrees", Path.basename(repo), "replay"])
    nested = Path.join(plain, "1376")
    gone = Path.join(plain, "1377")
    git(repo, ["worktree", "add", "-q", "-b", "replay-1376", nested])
    git(repo, ["worktree", "add", "-q", "--lock", "-b", "replay-1377", gone])
    File.rm_rf!(gone)
    File.touch!(plain, System.os_time(:second) - 7_200)

    :ok = HalC2.StorageCleanup.sweep()

    unused = for %{"kind" => "unused"} = entry <- HalC2.StorageCleanup.report(), do: entry
    assert [%{"path" => ^nested, "reason" => "No thread uses this worktree"}] = unused
  end

  # hal-c2/hal-c2#2457: a stopped session left the worktree it held for the next hourly sweep.
  test "a stopped session sweeps only when a deleted thread's worktree waited on it",
       %{repo: repo} do
    settings(%{"worktreeOnDelete" => true})
    deleted = thread(repo, "th-del", %{"deletedAt" => "2026-01-02T00:00:00.000Z"})
    other = thread(repo, "th-other")
    name = {:via, Registry, {HalC2.Codex.Registry, "th-del"}}
    start_supervised!(%{id: :session, start: {Agent, :start_link, [fn -> nil end, [name: name]]}})

    :ok = HalC2.StorageCleanup.sweep()
    assert kept(deleted) == "Provider session is still open"

    stop_supervised!(:session)

    # Another thread's session stopping is no reason to sweep.
    HalC2.StorageCleanup.session_stopped("th-other")
    _ = :sys.get_state(HalC2.StorageCleanup, :infinity)
    assert File.exists?(deleted)

    HalC2.StorageCleanup.session_stopped("th-del")
    _ = :sys.get_state(HalC2.StorageCleanup, :infinity)
    refute File.exists?(deleted)
    assert File.exists?(other)
  end

  test "a session stopping after a thread was deleted sweeps", %{repo: repo} do
    settings(%{"worktreeOnDelete" => true})
    :ok = HalC2.StorageCleanup.sweep()

    now = DateTime.utc_now() |> DateTime.add(1) |> DateTime.to_iso8601()
    deleted = thread(repo, "th-del", %{"deletedAt" => now})
    HalC2.StorageCleanup.session_stopped("th-del")
    _ = :sys.get_state(HalC2.StorageCleanup, :infinity)

    refute File.exists?(deleted)
  end

  # A provider runtime as the built-in ones start: registered by thread, announcing
  # itself to the sweeper. `:crash` dies when it is released instead of stopping.
  defmodule Runtime do
    @moduledoc false
    use GenServer

    def start(thread_id, on_release \\ :stop) do
      name = {:via, Registry, {HalC2.Codex.Registry, thread_id}}
      {:ok, pid} = GenServer.start(__MODULE__, {thread_id, on_release}, name: name)
      ExUnit.Callbacks.on_exit(fn -> Process.exit(pid, :kill) end)
      pid
    end

    @impl true
    def init({thread_id, on_release}) do
      HalC2.StorageCleanup.watch_session(thread_id)
      {:ok, {thread_id, on_release}}
    end

    @impl true
    def handle_call(:release, _from, {_thread_id, :crash}), do: exit(:crashed)

    def handle_call(:release, _from, {thread_id, :stop} = state) do
      Registry.unregister(HalC2.Codex.Registry, thread_id)
      {:stop, {:shutdown, :released}, :ok, state}
    end
  end

  # hal-c2/hal-c2#2659: a session whose runtime crashed never passed through
  # `stop_session/1`, so its deleted thread's worktree waited for the hourly sweep.
  test "a session that crashes sweeps the worktree a deleted thread kept for it",
       %{repo: repo} do
    receipts()
    settings(%{"worktreeOnDelete" => true})
    deleted = thread(repo, "th-del", %{"deletedAt" => "2026-01-02T00:00:00.000Z"})
    runtime = Runtime.start("th-del")

    :ok = HalC2.StorageCleanup.sweep()
    assert kept(deleted) == "Provider session is still open"

    Process.exit(runtime, :kill)
    assert_receive %{thread_id: "th-del", swept: true}, 30_000
    refute File.exists?(deleted)
  end

  test "a session that started while the sweeper was down still sweeps when it crashes",
       %{repo: repo} do
    receipts()
    settings(%{"worktreeOnDelete" => true})
    deleted = thread(repo, "th-del", %{"deletedAt" => "2026-01-02T00:00:00.000Z"})
    :ok = HalC2.StorageCleanup.sweep()

    # Its announcement reaches nobody; the sweeper finds it in the registry.
    stop_supervised!(HalC2.StorageCleanup)
    runtime = Runtime.start("th-del")
    start_supervised!(HalC2.StorageCleanup)

    Process.exit(runtime, :kill)
    assert_receive %{thread_id: "th-del", swept: true}, 30_000
    refute File.exists?(deleted)
  end

  # The release's stop and the crash are one stop: one check, one sweep.
  @tag :capture_log
  test "a session that crashes while it is released sweeps once", %{repo: repo} do
    receipts()
    settings(%{"worktreeOnDelete" => true})
    deleted = thread(repo, "th-del", %{"deletedAt" => "2026-01-02T00:00:00.000Z"})
    Runtime.start("th-del", :crash)
    :ok = HalC2.StorageCleanup.sweep()
    assert kept(deleted) == "Provider session is still open"

    :ok = HalC2.Orchestration.release_session("th-del")
    assert_receive %{thread_id: "th-del", swept: true}, 30_000
    refute File.exists?(deleted)

    _ = :sys.get_state(HalC2.StorageCleanup, :infinity)
    refute_received %{thread_id: "th-del"}
  end

  test "a released session sweeps once, and a stop with no session still checks",
       %{repo: repo} do
    receipts()
    settings(%{"worktreeOnDelete" => true})
    deleted = thread(repo, "th-del", %{"deletedAt" => "2026-01-02T00:00:00.000Z"})
    thread(repo, "th-other")
    Runtime.start("th-del")
    :ok = HalC2.StorageCleanup.sweep()

    :ok = HalC2.Orchestration.release_session("th-del")
    assert_receive %{thread_id: "th-del", swept: true}, 30_000
    refute File.exists?(deleted)
    _ = :sys.get_state(HalC2.StorageCleanup, :infinity)
    refute_received %{thread_id: "th-del"}

    # No runtime to exit: the release itself says the session stopped.
    :ok = HalC2.Orchestration.release_session("th-other")
    _ = :sys.get_state(HalC2.StorageCleanup, :infinity)
    assert_received %{thread_id: "th-other", swept: false}
  end

  # Each stop's receipt, sent to the test once its sweep, if any, is done.
  defp receipts do
    test = self()
    handler = {__MODULE__, test}
    event = [:hal_c2, :storage_cleanup, :session_stopped]
    :ok = :telemetry.attach(handler, event, fn _, _, receipt, _ -> send(test, receipt) end, nil)
    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defmodule Hub do
    @moduledoc false
    use GenServer

    def start_link(summaries),
      do: GenServer.start_link(__MODULE__, summaries, name: HalC2.Terminal.Hub)

    @impl true
    def init(summaries), do: {:ok, summaries}
    @impl true
    def handle_call(:summaries, _from, summaries), do: {:reply, summaries, summaries}
  end

  defp unused_bytes(path) do
    entry =
      Enum.find(HalC2.StorageCleanup.report(), &(&1["kind"] == "unused" and &1["path"] == path))

    assert entry, inspect(HalC2.StorageCleanup.report())
    entry["bytes"]
  end

  @doc false
  def edit_at_cleaned(:cleaned, path), do: File.write!(Path.join(path, "a.txt"), "edit\n")
  def edit_at_cleaned(_stage, _path), do: :ok

  @doc false
  # The sweep's `:removing` stage, inside the lease: the agent edits a tracked file.
  def edit_at_removing(:removing, path), do: File.write!(Path.join(path, "a.txt"), "edit\n")
  def edit_at_removing(_stage, _path), do: :ok

  @doc false
  def write_env_at_removing(:removing, path),
    do: File.write!(Path.join(path, ".env"), "SECRET=1\n")

  def write_env_at_removing(_stage, _path), do: :ok

  @doc false
  # The worktree is gone and its merged branch about to go: `fun` is the race.
  def at_branch(fun, :branch, _path), do: fun.()
  def at_branch(_fun, _stage, _path), do: :ok

  defp hook(mfa) do
    Application.put_env(:hal_c2, :storage_cleanup_hook, mfa)
    on_exit(fn -> Application.delete_env(:hal_c2, :storage_cleanup_hook) end)
  end

  # An ignored `.env` with a secret in it, its ignore rule committed.
  defp ignore(path, name) do
    File.write!(Path.join(path, ".gitignore"), name <> "\n")
    git(path, ~w(add .gitignore))
    git(path, ~w(-c user.name=t -c user.email=t@t commit -q -m ignore))
    File.write!(Path.join(path, name), "SECRET=1\n")
  end

  defp kept(path) do
    path = Path.expand(path)
    entry = Enum.find(HalC2.StorageCleanup.report() || [], &(&1["path"] == path))
    assert %{"outcome" => "kept", "reason" => reason} = entry
    reason
  end

  describe "a terminal in a worktree whose folder is gone" do
    setup do
      previous = System.get_env("SHELL")
      System.put_env("SHELL", "/bin/sh")
      on_exit(fn -> if previous, do: System.put_env("SHELL", previous) end)

      start_supervised!(HalC2.WorkspaceLease)
      start_supervised!({Registry, keys: :unique, name: HalC2.Terminal.Registry}, id: :terminals)

      start_supervised!(
        {DynamicSupervisor, name: HalC2.Terminal.Supervisor, strategy: :one_for_one}
      )

      start_supervised!(HalC2.Terminal.Hub)
      :ok
    end

    defp terminal(thread, id, cwd),
      do: %{"threadId" => thread, "terminalId" => id, "cwd" => cwd}

    test "two terminals in it and a turn starting together make it once", %{repo: repo} do
      path = thread(repo, "t1")

      for sub <- ["one", "two"] do
        File.mkdir_p!(Path.join(path, sub))
        File.write!(Path.join([path, sub, "f"]), sub)
      end

      git(path, ~w(add .))
      git(path, ~w(-c user.name=t -c user.email=t@t commit -q -m folders))
      File.rm_rf!(path)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          [
            fn -> HalC2.Terminal.open(terminal("t1", "a", Path.join(path, "one"))) end,
            fn -> HalC2.Terminal.open(terminal("t1", "b", Path.join(path, "two"))) end,
            fn -> HalC2.Orchestration.restore_worktree("t1") end
          ]
          |> Enum.map(&Task.async/1)
          |> Task.await_many(20_000)
          |> then(fn [a, b, turn] ->
            assert {:ok, %{"status" => "running"}} = a
            assert {:ok, %{"status" => "running"}} = b
            assert :ok = turn
          end)
        end)

      assert [_, _] = String.split(log, "recreating the missing worktree")
      refute log =~ "could not recreate"
      assert File.regular?(Path.join(path, ".git"))
    end

    test "says why it cannot be made again, and starts no shell", %{repo: repo} do
      path = thread(repo, "t1")
      File.rm_rf!(path)
      # git checks a branch out in one worktree only, and the project now has it.
      git(repo, ~w(worktree prune))
      git(repo, ~w(checkout -q hal-c2/t1))

      why = ~s(Could not make the worktree of "hal-c2/t1" again at #{path}.)
      advice = "Restore the folder #{path}, then open the terminal again."
      input = terminal("t1", "a", path)

      ExUnit.CaptureLog.capture_log(fn ->
        for start <- [
              fn -> HalC2.Terminal.open(input) end,
              fn -> HalC2.Terminal.attach(input, self()) end,
              fn -> HalC2.Terminal.restart(input) end
            ] do
          assert {:error,
                  %{
                    "_tag" => "TerminalCwdNotFoundError",
                    "cwd" => ^path,
                    "reason" => ^why,
                    "message" => ^why,
                    "advice" => ^advice
                  }} = start.()
        end
      end)

      assert [] = Registry.lookup(HalC2.Terminal.Registry, {"t1", "a"})
    end

    test "makes nothing for a folder that is not the thread's worktree", %{repo: repo} do
      path = thread(repo, "t1")
      File.rm_rf!(path)

      for cwd <- [path <> "-other", Path.dirname(path) <> "/nope"] do
        assert {:error, %{"_tag" => "TerminalCwdNotFoundError"} = error} =
                 HalC2.Terminal.open(terminal("t1", "a", cwd))

        refute Map.has_key?(error, "reason")
      end

      refute File.exists?(path)
    end
  end
end
