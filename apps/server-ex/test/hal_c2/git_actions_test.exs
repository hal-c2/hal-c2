defmodule HalC2.GitActionsTest do
  import HalC2.Test.Shell, only: [sh: 1]
  use ExUnit.Case, async: false

  alias HalC2.GitActions

  @moduletag :tmp_dir
  @fake_claude Path.expand("../support/fake_claude_text.sh", __DIR__)
  # What these tests' own git does must not depend on this machine's settings.
  @no_global [{"GIT_CONFIG_GLOBAL", "/dev/null"}]

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :text_claude_command)
    Application.put_env(:hal_c2, :text_claude_command, @fake_claude)
    on_exit(fn -> Application.put_env(:hal_c2, :text_claude_command, previous) end)

    origin = Path.join(dir, "origin.git")
    repo = Path.join(dir, "repo")
    git!(dir, ["init", "-q", "--bare", "-b", "main", origin])
    git!(dir, ["clone", "-q", origin, repo])
    git!(repo, ~w(config user.name t))
    git!(repo, ~w(config user.email t@t))
    File.write!(Path.join(repo, "a.txt"), "one\n")
    git!(repo, ~w(add a.txt))
    git!(repo, ~w(commit -q -m init))
    git!(repo, ~w(push -q -u origin main))
    %{repo: repo, origin: origin}
  end

  defp run(input) do
    me = self()
    result = GitActions.run(Map.put(input, "actionId", "a1"), &send(me, {:event, &1}))
    {result, events()}
  end

  defp events(acc \\ []) do
    receive do
      {:event, e} -> events([e | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "a commit with the user's message, offering to push next", %{repo: repo} do
    File.write!(Path.join(repo, "b.txt"), "b\n")

    {{:ok, result}, events} =
      run(%{"cwd" => repo, "action" => "commit", "commitMessage" => "Add b\n\nBecause."})

    assert %{"commit" => %{"status" => "created", "subject" => "Add b", "commitSha" => sha}} =
             result

    assert %{
             "title" => "Committed " <> short,
             "cta" => %{"kind" => "run_action", "label" => "Push"}
           } = result["toast"]

    assert String.starts_with?(sha, short)
    assert git!(repo, ~w(log -1 --format=%B)) =~ "Add b\n\nBecause."

    assert [%{"kind" => "action_started", "phases" => ["commit"]} | _] = events
    assert %{"kind" => "action_finished"} = List.last(events)
    # A message was given, so none was generated.
    refute Enum.any?(events, &(&1["label"] == "Generating commit message..."))
  end

  test "a commit on a branch behind its upstream offers no push", %{repo: repo} do
    other = repo <> "-other"
    git!(Path.dirname(repo), ["clone", "-q", Path.join(Path.dirname(repo), "origin.git"), other])
    git!(other, ~w(config user.name t))
    git!(other, ~w(config user.email t@t))
    File.write!(Path.join(other, "up.txt"), "up\n")
    git!(other, ~w(add up.txt))
    git!(other, ~w(commit -q -m up))
    git!(other, ~w(push -q origin main))
    git!(repo, ~w(fetch -q))

    File.write!(Path.join(repo, "b.txt"), "b\n")

    assert {{:ok, %{"commit" => %{"status" => "created"}, "toast" => %{"cta" => cta}}}, _} =
             run(%{"cwd" => repo, "action" => "commit", "commitMessage" => "Add b"})

    assert cta == %{"kind" => "none"}
  end

  # The upstream's branch was deleted and pruned: its config remains but its ref is gone.
  test "push publishes a branch again after its upstream was deleted and pruned", %{
    repo: repo,
    origin: origin
  } do
    git!(repo, ~w(checkout -q -b topic))
    git!(repo, ~w(push -q -u origin topic))
    git!(origin, ~w(branch -D topic))
    git!(repo, ~w(fetch -q --prune))
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m later))

    assert {{:ok, %{"push" => %{"status" => "pushed", "setUpstream" => true}}}, _} =
             run(%{"cwd" => repo, "action" => "push"})

    assert git!(origin, ~w(log -1 --format=%s topic)) == "later\n"
  end

  # Upstream #29619: Commit & push takes the same path as Push.
  test "commit and push publishes a branch again after its upstream was deleted and pruned", %{
    repo: repo,
    origin: origin
  } do
    git!(repo, ~w(checkout -q -b topic))
    git!(repo, ~w(push -q -u origin topic))
    git!(origin, ~w(branch -D topic))
    git!(repo, ~w(fetch -q --prune))
    File.write!(Path.join(repo, "t.txt"), "t\n")

    assert {{:ok, %{"push" => %{"status" => "pushed", "upstreamBranch" => "origin/topic"}}}, _} =
             run(%{"cwd" => repo, "action" => "commit_push", "commitMessage" => "later"})

    assert git!(origin, ~w(log -1 --format=%s topic)) == "later\n"
  end

  # Legacy pushCurrentBranch's `remoteName`: the branch is published to the
  # chosen remote and tracks it from then on.
  test "push to a chosen remote publishes the branch there and tracks it", %{
    repo: repo,
    origin: origin
  } do
    fork = fork_remotes!(repo, origin)
    git!(repo, ~w(checkout -q -b topic))
    git!(repo, ~w(push -q -u origin topic))
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m later))

    assert {{:ok, %{"push" => %{"status" => "pushed", "upstreamBranch" => "fork/topic"}}}, _} =
             run(%{"cwd" => repo, "action" => "push", "remoteName" => "fork"})

    assert git!(fork, ~w(log -1 --format=%s topic)) == "later\n"
    assert git!(origin, ~w(log -1 --format=%s topic)) == "init\n"
    assert git!(repo, ~w(rev-parse --abbrev-ref topic@{upstream})) == "fork/topic\n"

    assert {{:error, message}, _} =
             run(%{"cwd" => repo, "action" => "push", "remoteName" => "nowhere"})

    assert message =~ "no such git remote"
  end

  # Upstream #24047: a tracked branch's commits go to `branch.<b>.pushRemote`,
  # and it keeps tracking its upstream.
  test "push honours a tracked branch's configured push remote", %{repo: repo, origin: origin} do
    fork = fork_remotes!(repo, origin)
    git!(repo, ~w(checkout -q -b topic))
    git!(repo, ~w(push -q -u origin topic))
    git!(repo, ~w(config branch.topic.pushRemote fork))
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m later))

    assert {{:ok, %{"push" => %{"status" => "pushed", "upstreamBranch" => "fork/topic"}}}, _} =
             run(%{"cwd" => repo, "action" => "push"})

    assert git!(fork, ~w(log -1 --format=%s topic)) == "later\n"
    assert git!(origin, ~w(log -1 --format=%s topic)) == "init\n"
    assert git!(repo, ~w(rev-parse --abbrev-ref topic@{upstream})) == "origin/topic\n"
  end

  # Upstream #24047: a branch level with its upstream is still published to a
  # `remote.pushDefault` that lacks it; once there, a push does nothing.
  test "push publishes a level branch to a push default that lacks it", %{
    repo: repo,
    origin: origin
  } do
    fork = fork_remotes!(repo, origin)
    git!(repo, ~w(checkout -q -b topic))
    git!(repo, ~w(push -q -u origin topic))
    git!(repo, ~w(config remote.pushDefault fork))

    assert {{:ok, %{"push" => %{"status" => "pushed", "upstreamBranch" => "fork/topic"}}}, _} =
             run(%{"cwd" => repo, "action" => "push"})

    assert git!(fork, ~w(branch --list topic)) =~ "topic"

    assert {{:ok, %{"push" => %{"status" => "skipped_up_to_date"}}}, _} =
             run(%{"cwd" => repo, "action" => "push"})
  end

  # Upstream #35386: only git's per-ref status line stays in English under a
  # translated locale, so the rejection is recognized from it.
  test "a rejected push explains itself under a translated git", %{
    repo: repo,
    origin: origin,
    tmp_dir: dir
  } do
    other = Path.join(dir, "other")
    git!(dir, ["clone", "-q", origin, other])
    git!(other, ~w(config user.name t))
    git!(other, ~w(config user.email t@t))
    File.write!(Path.join(other, "up.txt"), "up\n")
    git!(other, ~w(add up.txt))
    git!(other, ~w(commit -q -m up))
    git!(other, ~w(push -q origin main))
    File.write!(Path.join(repo, "b.txt"), "b\n")
    git!(repo, ~w(add b.txt))
    git!(repo, ~w(commit -q -m local))

    german = Path.join(dir, "git-de")

    File.write!(german, """
    #!/bin/sh
    case " $* " in
      *" push "*)
        err=$(mktemp)
        git "$@" 2>"$err"
        status=$?
        sed -e 's/^error: .*/Fehler: Fehler beim Versenden einiger Referenzen/' \
            -e 's/^hint: .*/Hinweis: Aktualisierungen wurden zurückgewiesen./' "$err" >&2
        rm -f "$err"
        exit $status;;
    esac
    exec git "$@"
    """)

    File.chmod!(german, 0o755)
    stand_in_git!(german)

    assert {{:error, message}, _} = run(%{"cwd" => repo, "action" => "push"})

    assert message ==
             "The remote has commits this branch doesn't have. Pull or rebase, then push again."
  end

  test "commit and push with a generated message", %{repo: repo, origin: origin} do
    File.write!(Path.join(repo, "b.txt"), "b\n")
    {{:ok, result}, events} = run(%{"cwd" => repo, "action" => "commit_push"})

    assert %{
             "commit" => %{"subject" => "Add greeting file"},
             "push" => %{"status" => "pushed", "upstreamBranch" => "origin/main"}
           } = result

    assert Enum.any?(events, &(&1["label"] == "Generating commit message..."))
    assert git!(origin, ~w(log -1 --format=%s main)) == "Add greeting file\n"
  end

  test "a feature branch named by the agent is created and published", %{
    repo: repo,
    origin: origin
  } do
    File.write!(Path.join(repo, "b.txt"), "b\n")

    {{:ok, result}, _} =
      run(%{"cwd" => repo, "action" => "commit_push", "featureBranch" => true})

    assert %{"branch" => %{"status" => "created", "name" => "feature/add-greeting"}} = result

    assert %{
             "push" => %{"setUpstream" => true, "upstreamBranch" => "origin/feature/add-greeting"}
           } = result

    assert git!(origin, ~w(branch --list feature/add-greeting)) =~ "feature/add-greeting"
  end

  test "nothing to commit is not an error; a push without a remote is", %{repo: repo} do
    {{:ok, %{"commit" => %{"status" => "skipped_no_changes"}}}, _} =
      run(%{"cwd" => repo, "action" => "commit"})

    git!(repo, ~w(remote remove origin))
    git!(repo, ~w(checkout -q -b lonely))
    File.write!(Path.join(repo, "c.txt"), "c\n")

    {{:error, message}, events} =
      run(%{"cwd" => repo, "action" => "commit_push", "commitMessage" => "c"})

    assert message =~ "no git remote"
    assert %{"kind" => "action_failed", "phase" => "push"} = List.last(events)
  end

  # hal-c2#3777: the picked files were staged in the checkout's own index, so a file
  # another git staged before `git commit` read it went into the commit.
  describe "a commit of picked files" do
    setup %{repo: repo} do
      File.write!(Path.join(repo, "a.txt"), "two\n")
      File.write!(Path.join(repo, "b.txt"), "b\n")
      :ok
    end

    for {name, input} <- [
          {"with the user's message", %{"commitMessage" => "Change a"}},
          {"with a generated message", %{}},
          {"on a new branch", %{"commitMessage" => "Change a", "featureBranch" => true}}
        ] do
      test "#{name} leaves out a file another git stages right before it", %{repo: repo} do
        done = meanwhile!(repo, "commit", "git add b.txt")

        input = Map.merge(unquote(Macro.escape(input)), %{"filePaths" => ["a.txt"]})
        assert {{:ok, result}, _} = run(Map.merge(input, %{"cwd" => repo, "action" => "commit"}))

        assert File.exists?(done)
        assert result["commit"]["status"] == "created"
        assert committed(repo) == ["M\ta.txt"]
        # The other process's staging is its own.
        assert git!(repo, ~w(status --porcelain)) == "A  b.txt\n"
      end
    end

    test "leaves out a file staged between the staging and the commit's own check", %{repo: repo} do
      done = meanwhile!(repo, "symbolic-ref -q HEAD", "git add b.txt")

      assert {{:ok, _}, _} =
               run(%{
                 "cwd" => repo,
                 "action" => "commit",
                 "commitMessage" => "Change a",
                 "filePaths" => ["a.txt"]
               })

      assert File.exists?(done)
      assert committed(repo) == ["M\ta.txt"]
      assert git!(repo, ~w(status --porcelain)) == "A  b.txt\n"
    end

    test "keeps a picked rename's old name out when another git stages it again", %{repo: repo} do
      git!(repo, ~w(mv a.txt c.txt))

      done =
        meanwhile!(
          repo,
          "symbolic-ref -q HEAD",
          "printf 'secret\\n' > a.txt; git add a.txt b.txt"
        )

      File.write!(Path.join(repo, "c.txt"), "one\n")

      assert {{:ok, _}, _} =
               run(%{
                 "cwd" => repo,
                 "action" => "commit",
                 "commitMessage" => "Move a",
                 "filePaths" => ["c.txt"]
               })

      assert File.exists?(done)
      assert committed(repo) == ["D\ta.txt", "A\tc.txt"]
      assert git!(repo, ~w(status --porcelain)) == "A  a.txt\nA  b.txt\n"
    end

    test "holds what its hook stages, and leaves the index as the commit has it", %{repo: repo} do
      hook = Path.join([repo, ".git", "hooks", "pre-commit"])

      File.write!(hook, """
      #!/bin/sh
      echo formatting
      printf 'formatted\\n' > a.txt
      git add a.txt
      """)

      File.chmod!(hook, 0o755)

      assert {{:ok, _}, events} =
               run(%{
                 "cwd" => repo,
                 "action" => "commit",
                 "commitMessage" => "Change a",
                 "filePaths" => ["a.txt"]
               })

      assert git!(repo, ~w(show HEAD:a.txt)) == "formatted\n"
      assert git!(repo, ~w(status --porcelain)) == "?? b.txt\n"

      # git's own summary of the commit follows.
      assert ["hook_started", "hook_output", "hook_finished" | _] =
               for(%{"kind" => "hook_" <> _ = kind} <- events, do: kind)
    end

    test "stands when its hook commits on top of it", %{repo: repo} do
      hook = Path.join([repo, ".git", "hooks", "post-commit"])

      File.write!(hook, """
      #!/bin/sh
      rm "$0"
      echo 2 > version
      git add version
      git commit -qm bump
      """)

      File.chmod!(hook, 0o755)

      assert {{:ok, _}, _} =
               run(%{
                 "cwd" => repo,
                 "action" => "commit",
                 "commitMessage" => "Change a",
                 "filePaths" => ["a.txt"]
               })

      assert git!(repo, ~w(log -2 --format=%s)) == "bump\nChange a\n"
      assert git!(repo, ~w(status --porcelain)) == "?? b.txt\n"
    end

    test "is taken back when another commit lands right before it", %{repo: repo} do
      meanwhile!(repo, "commit", "git reset -q; git add b.txt; git commit -qm theirs -- b.txt")

      assert {{:error, message}, _} =
               run(%{
                 "cwd" => repo,
                 "action" => "commit_push",
                 "commitMessage" => "Change a",
                 "filePaths" => ["a.txt"]
               })

      assert message =~ "Another commit was made"
      assert git!(repo, ~w(log -1 --format=%s)) == "theirs\n"
      assert git!(repo, ~w(show HEAD:b.txt)) == "b\n"
      assert File.read!(Path.join(repo, "a.txt")) == "two\n"
      assert git!(repo, ~w(log -1 --format=%s origin/main)) == "init\n"
    end
  end

  # The deletion was looked for in the index and then given to `git add`, which refuses a
  # path in neither the index nor the working tree.
  describe "a picked deletion another git stages right before the MC does" do
    test "is committed", %{repo: repo} do
      File.rm!(Path.join(repo, "a.txt"))
      done = meanwhile!(repo, ["add", "update-index"], "git add -A a.txt", :own_index)

      assert {{:ok, %{"commit" => %{"status" => "created"}}}, _} =
               run(%{
                 "cwd" => repo,
                 "action" => "commit",
                 "commitMessage" => "Remove a",
                 "filePaths" => ["a.txt"]
               })

      assert File.exists?(done)
      assert committed(repo) == ["D\ta.txt"]
      assert git!(repo, ~w(status --porcelain)) == ""
    end

    test "is committed with the merge it is part of", %{repo: repo} do
      {_head, merge_head} = merge_in_progress!(repo)
      File.rm!(Path.join(repo, "a.txt"))
      done = meanwhile!(repo, ["add", "update-index"], "git add -A a.txt", :own_index)

      assert {{:ok, %{"commit" => %{"status" => "created"}}}, _} =
               run(%{
                 "cwd" => repo,
                 "action" => "commit",
                 "commitMessage" => "Merge other",
                 "filePaths" => ["a.txt", "b.txt", "d.txt"]
               })

      assert File.exists?(done)
      assert git!(repo, ~w(rev-list --parents -1 HEAD)) =~ merge_head
      assert git!(repo, ~w(ls-tree --name-only HEAD)) == "b.txt\nc.txt\nd.txt\n"
      assert git!(repo, ~w(status --porcelain)) == ""
    end
  end

  # hal-c2#3776: with nothing to commit in the picked files, the action went on and
  # pushed commits the user had not asked about.
  # Status lists it (`AD`), so a client can pick it: it is in no commit and not on disk.
  describe "a picked file staged as new and deleted since" do
    setup %{repo: repo} do
      File.write!(Path.join(repo, "gone.txt"), "gone\n")
      git!(repo, ~w(add gone.txt))
      File.rm!(Path.join(repo, "gone.txt"))
      :ok
    end

    test "does not stop the commit of the others", %{repo: repo} do
      File.write!(Path.join(repo, "a.txt"), "two\n")

      assert {{:ok, %{"commit" => %{"status" => "created"}}}, _} =
               run(%{
                 "cwd" => repo,
                 "action" => "commit",
                 "commitMessage" => "Change a",
                 "filePaths" => ["a.txt", "gone.txt"]
               })

      assert git!(repo, ~w(show --name-status --format= HEAD)) == "M\ta.txt\n"
    end

    test "has nothing to commit alone, and stays staged", %{repo: repo} do
      assert {{:error, "None of the chosen files" <> _}, _} =
               run(%{
                 "cwd" => repo,
                 "action" => "commit",
                 "commitMessage" => "Gone",
                 "filePaths" => ["gone.txt"]
               })

      assert git!(repo, ~w(status --porcelain)) == "AD gone.txt\n"
    end
  end

  test "a staged rename picked by both of its paths is committed", %{repo: repo} do
    git!(repo, ~w(mv a.txt moved.txt))

    assert {{:ok, %{"commit" => %{"status" => "created"}}}, _} =
             run(%{
               "cwd" => repo,
               "action" => "commit",
               "commitMessage" => "Move a",
               "filePaths" => ["a.txt", "moved.txt"]
             })

    assert git!(repo, ~w(show --name-status --format= HEAD)) == "R100\ta.txt\tmoved.txt\n"
    assert git!(repo, ~w(status --porcelain)) == ""
  end

  describe "picked files without a change" do
    setup %{repo: repo} do
      git!(repo, ~w(checkout -q -b work))
      File.write!(Path.join(repo, "a.txt"), "two\n")
      git!(repo, ~w(commit -q -am unpushed))
      File.write!(Path.join(repo, "b.txt"), "b\n")
      File.write!(Path.join(repo, "c.txt"), "c\n")
      git!(repo, ~w(add b.txt))
      :ok
    end

    for action <- ~w(commit commit_push commit_push_pr),
        {name, input} <- [
          {"the user's message", %{"commitMessage" => "Change a"}},
          {"a generated message", %{}},
          {"a new branch", %{"commitMessage" => "Change a", "featureBranch" => true}}
        ] do
      test "stop #{action} with #{name}", %{repo: repo, origin: origin, tmp_dir: dir} do
        fake_gh!(dir, "gh must not run")
        input = Map.merge(unquote(Macro.escape(input)), %{"filePaths" => ["a.txt"]})
        input = Map.merge(input, %{"cwd" => repo, "action" => unquote(action)})

        assert {{:error, message}, events} = run(input)
        assert message =~ "changes to commit"
        assert %{"kind" => "action_failed"} = List.last(events)

        assert git!(repo, ~w(log -1 --format=%s)) == "unpushed\n"
        assert git!(origin, ~w(branch --format=%\(refname:short\))) == "main\n"
        assert git!(repo, ~w(branch --format=%\(refname:short\))) == "main\nwork\n"
        assert git!(repo, ~w(status --porcelain)) == "A  b.txt\n?? c.txt\n"
      end
    end

    test "still conclude a merge resolved to what the branch had", %{repo: repo} do
      git!(repo, ~w(rm -q --cached b.txt))
      for name <- ~w(b.txt c.txt), do: File.rm!(Path.join(repo, name))
      git!(repo, ~w(checkout -q -b other HEAD~1))
      File.write!(Path.join(repo, "a.txt"), "theirs\n")
      git!(repo, ~w(commit -q -am theirs))
      git!(repo, ~w(checkout -q work))
      git!(repo, ~w(merge -q -s ours --no-commit other))

      assert {{:ok, %{"commit" => %{"status" => "created"}}}, _} =
               run(%{
                 "cwd" => repo,
                 "action" => "commit",
                 "commitMessage" => "Merge",
                 "filePaths" => ["a.txt"]
               })

      assert [_, _, _] = repo |> git!(~w(rev-list --parents -1 HEAD)) |> String.split()
    end
  end

  # Upstream #24473: a git outside the MC switched the branch while the commit message was
  # being written, and the action committed and pushed there.
  test "an action whose checkout moved while its message was written stops there", %{
    repo: repo,
    origin: origin,
    tmp_dir: dir
  } do
    Application.put_env(
      :hal_c2,
      :text_claude_command,
      Path.expand("../support/fake_text_cli.py", __DIR__)
    )

    [started, hold] = for name <- ~w(started hold), do: Path.join(dir, name)
    for fifo <- [started, hold], do: {_, 0} = System.cmd("mkfifo", [fifo])
    System.put_env("FAKE_TEXT_STARTED", started)
    System.put_env("FAKE_TEXT_HOLD", hold)

    on_exit(fn ->
      System.delete_env("FAKE_TEXT_STARTED")
      System.delete_env("FAKE_TEXT_HOLD")
    end)

    git!(repo, ~w(checkout -q -b feature/tax))
    File.write!(Path.join(repo, "b.txt"), "b\n")
    main = git!(repo, ~w(rev-parse main))
    action = Task.async(fn -> run(%{"cwd" => repo, "action" => "commit_push"}) end)

    "started" = HalC2.Test.Fifo.read!(started)
    git!(repo, ~w(checkout -q main))
    File.write!(hold, "go\n", [:raw])

    assert {{:error, message}, _} = Task.await(action)
    assert message =~ "moved from feature/tax to main"
    assert git!(repo, ~w(rev-parse main)) == main
    assert git!(repo, ~w(rev-parse feature/tax)) == git!(repo, ~w(rev-parse main))
    assert git!(origin, ~w(rev-parse main)) == main

    assert {_, 128} =
             System.cmd("git", ~w(rev-parse --verify feature/tax),
               cd: origin,
               stderr_to_stdout: true
             )
  end

  test "a commit while another git holds the index says so", %{repo: repo} do
    File.write!(Path.join(repo, "b.txt"), "b\n")
    File.write!(Path.join(repo, ".git/index.lock"), "")

    assert {{:error, message}, _} = run(%{"cwd" => repo, "action" => "commit"})
    assert message =~ "index is locked"
    refute message =~ "not a git repository"
  end

  # Upstream #24744: a reset ends a merge, so picking files committed it with one parent.
  test "a merge in progress commits all its files or none, on every commit path", %{repo: repo} do
    {head, merge_head} = merge_in_progress!(repo)

    # On a new branch too, a file left out refuses before the branch or index changes.
    assert {{:error, message}, _} =
             run(%{
               "cwd" => repo,
               "action" => "commit",
               "featureBranch" => true,
               "commitMessage" => "Merge other",
               "filePaths" => ["b.txt"]
             })

    assert message =~ "A merge must be committed whole"
    assert git!(repo, ~w(branch --show-current)) == "main\n"
    assert git!(repo, ~w(rev-parse MERGE_HEAD)) == merge_head <> "\n"
    assert git!(repo, ~w(diff --cached --name-only)) == "b.txt\n"

    # Without picking, every file goes in and the merge ends with both parents.
    assert {{:ok, %{"commit" => %{"status" => "created"}}}, _} =
             run(%{"cwd" => repo, "action" => "commit", "commitMessage" => "Merge other"})

    assert [_, ^head, ^merge_head] = git!(repo, ~w(rev-list --parents -1 HEAD)) |> String.split()
    assert git!(repo, ~w(show --name-only --format= HEAD)) =~ "d.txt"
  end

  # hal-c2#3658. A merge resolved to HEAD's tree leaves the working tree clean, so
  # only the merge itself says there is something to commit first.
  test "a pull request waits for a merge to be committed; push and commit_push_pr do not", %{
    repo: repo,
    origin: origin
  } do
    log = fake_gh!(Path.dirname(repo), "[]")
    git!(repo, ~w(checkout -q -b topic))
    commit!(repo, "t.txt", "topic")
    git!(repo, ~w(push -q -u origin topic))
    commit!(repo, "u.txt", "unpushed")
    pushed = git!(origin, ~w(rev-parse topic))

    # Started just before the click.
    merge_to_head!(repo)
    assert git!(repo, ~w(status --porcelain)) == ""

    assert {{:error, "Commit the merge before creating a PR."}, events} =
             run(%{"cwd" => repo, "action" => "create_pr"})

    assert [%{"kind" => "action_failed", "phase" => nil}] = events
    assert git!(origin, ~w(rev-parse topic)) == pushed
    refute File.exists?(log)

    # With changed files too, the merge is what is said.
    File.write!(Path.join(repo, "d.txt"), "d\n")

    assert {{:error, "Commit the merge before creating a PR."}, _} =
             run(%{"cwd" => repo, "action" => "create_pr"})

    File.rm!(Path.join(repo, "d.txt"))

    # A plain push sends the commits there are, and leaves the merge waiting.
    assert {{:ok, %{"push" => %{"status" => "pushed"}}}, _} =
             run(%{"cwd" => repo, "action" => "push"})

    assert git!(origin, ~w(log -1 --format=%s topic)) == "unpushed\n"
    assert git!(repo, ~w(rev-parse -q --verify MERGE_HEAD)) != ""

    # Committed just before the click.
    git!(repo, ~w(commit -q --no-edit))

    assert {{:ok, %{"push" => %{"status" => "pushed"}, "pr" => %{"status" => "created"}}}, _} =
             run(%{"cwd" => repo, "action" => "create_pr"})
  end

  describe "a pull request on a host whose plugin is off" do
    setup %{repo: repo} do
      HalC2.Test.Env.put_app(:home, Path.join(Path.dirname(repo), "home"))
      HalC2.Test.Env.put_app(:bundled_plugins, [])
      HalC2.Test.Env.put_app(:bundled_packages, ["github", "forgejo"])

      HalC2.Test.Env.put_app(
        :bundled_packages_dir,
        Path.expand("../../../../plugins", __DIR__)
      )

      HalC2.Test.Env.put_app(:settings_check_ms, nil)
      start_supervised!(HalC2.Settings)
      start_supervised!(HalC2.Plugins)
      git!(repo, ~w(checkout -q -b feature/tax))
      File.write!(Path.join(repo, "tax.txt"), "tax\n")
      %{log: fake_gh!(Path.dirname(repo), "[]")}
    end

    # The remote is only named: nothing may be asked of it.
    defp on_host!(repo, url), do: git!(repo, ["remote", "set-url", "origin", url])

    defp off!(id), do: assert({:ok, _} = HalC2.Plugins.handle("disable", %{"id" => id}))

    test "is refused before anything is committed, pushed or asked", %{repo: repo, log: log} do
      off!("github")
      off!("forgejo")
      head = git!(repo, ~w(rev-parse HEAD))

      for {url, plugin} <- [
            {"git@github.com:acme/shop.git", "github"},
            {"git@codeberg.org:acme/shop.git", "forgejo"},
            # `gh` is what would be asked of a host nothing tells the kind of.
            {"git@code.example.test:acme/shop.git", "github"}
          ],
          extra <- [
            %{"action" => "create_pr"},
            %{"action" => "commit_push_pr", "commitMessage" => "Add the tax"},
            %{"action" => "commit_push_pr", "featureBranch" => true}
          ] do
        on_host!(repo, url)
        assert {{:error, message}, [event]} = run(Map.put(extra, "cwd", repo))

        assert message ==
                 "The #{plugin} plugin is off, so a pull request cannot be created. Turn it on in Settings › Plugins."

        assert event["kind"] == "action_failed"
      end

      assert git!(repo, ~w(rev-parse HEAD)) == head
      assert git!(repo, ~w(branch --show-current)) == "feature/tax\n"
      refute File.exists?(log)
    end

    test "is made while its own plugin is on, and other actions go on without", %{
      repo: repo,
      origin: origin
    } do
      off!("forgejo")
      commit = %{"cwd" => repo, "action" => "commit_push_pr", "commitMessage" => "Add the tax"}
      assert {{:ok, %{"pr" => %{"status" => "created"}}}, _} = run(commit)

      off!("github")
      File.write!(Path.join(repo, "tax.txt"), "taxes\n")
      push = %{"cwd" => repo, "action" => "commit_push", "commitMessage" => "Add taxes"}
      assert {{:ok, %{"push" => %{"status" => "pushed"}}}, _} = run(push)
      assert git!(origin, ~w(log -1 --format=%s feature/tax)) == "Add taxes\n"
    end
  end

  # Upstream #15625, hal-c2#3775.
  describe "Create PR beside changed files" do
    setup %{repo: repo} do
      git!(repo, ~w(checkout -q -b feature/tax))
      dir = Path.dirname(repo)
      %{dir: dir, log: fake_gh!(dir, "[]")}
    end

    test "opens the pull request for the branch's commits and leaves the files as they are", %{
      repo: repo,
      origin: origin,
      dir: dir,
      log: log
    } do
      commit!(repo, "tax.txt", "tax")
      changed_files!(repo)
      before = working_tree(repo)

      assert {{:ok, result}, _} = run(%{"cwd" => repo, "action" => "create_pr"})

      assert %{
               "commit" => %{"status" => "skipped_not_requested"},
               "push" => %{"status" => "pushed"},
               "pr" => %{"status" => "created", "headBranch" => "feature/tax"}
             } = result

      assert git!(origin, ~w(log --format=%s main..feature/tax)) == "tax\n"
      assert working_tree(repo) == before

      changes = pr_changes(dir)
      assert changes =~ "tax.txt"
      for file <- ~w(a.txt staged.txt untracked.txt), do: refute(changes =~ file)
      assert File.read!(log) =~ "pr create"
    end

    test "is refused while the branch has no commits of its own", %{
      repo: repo,
      origin: origin,
      log: log
    } do
      changed_files!(repo)
      before = working_tree(repo)

      assert {{:error, "Commit local changes before creating a PR."}, events} =
               run(%{"cwd" => repo, "action" => "create_pr"})

      assert [%{"kind" => "action_failed", "phase" => nil}] = events
      assert working_tree(repo) == before
      assert git!(origin, ~w(branch --list feature/tax)) == ""
      refute File.exists?(log)
    end

    # Level with its own upstream, and with the base it was cut from.
    test "is refused when its published commits are all in its base", %{repo: repo, log: log} do
      commit!(repo, "tax.txt", "tax")
      git!(repo, ~w(push -q -u origin feature/tax feature/tax:main))
      git!(repo, ~w(fetch -q origin))
      changed_files!(repo)

      assert {{:error, "Commit local changes before creating a PR."}, _} =
               run(%{"cwd" => repo, "action" => "create_pr"})

      refute File.exists?(log)
    end
  end

  # A staged file, a file staged and edited again, an unstaged and an untracked one.
  defp changed_files!(repo) do
    File.write!(Path.join(repo, "staged.txt"), "staged\n")
    git!(repo, ~w(add staged.txt))
    File.write!(Path.join(repo, "staged.txt"), "staged, then edited\n")
    File.write!(Path.join(repo, "a.txt"), "edited\n")
    File.write!(Path.join(repo, "untracked.txt"), "untracked\n")
  end

  # What is staged and what is not, byte for byte.
  defp working_tree(repo),
    do:
      {git!(repo, ~w(status --porcelain=2)), git!(repo, ~w(ls-files --stage)),
       Map.new(~w(a.txt staged.txt untracked.txt), &{&1, File.read!(Path.join(repo, &1))})}

  # Upstream #33695.
  describe "a pull request from the base branch into itself" do
    test "is refused before anything is committed or pushed", %{repo: repo, origin: origin} do
      log = fake_gh!(Path.dirname(repo), "[]")
      File.write!(Path.join(repo, "a.txt"), "edited\n")
      before = {git!(repo, ~w(status --porcelain=2 --branch)), git!(origin, ~w(show-ref))}

      assert {{:error, message}, events} =
               run(%{"cwd" => repo, "action" => "commit_push_pr", "commitMessage" => "Edit"})

      assert message == "main is the base branch. Work on another branch to open a pull request."
      assert [%{"kind" => "action_failed", "phase" => nil}] = events

      assert {git!(repo, ~w(status --porcelain=2 --branch)), git!(origin, ~w(show-ref))} ==
               before

      refute (File.exists?(log) && File.read!(log)) =~ "pr create"
    end

    test "is refused on a default branch of another name, and on a local alias of it", %{
      repo: repo,
      origin: origin
    } do
      fake_gh!(Path.dirname(repo), "[]")
      only_branch!(repo, origin, "develop")

      for branch <- ["develop", "origin/develop"] do
        if branch != "develop",
          do: git!(repo, ["checkout", "-q", "-b", branch, "--track", "remotes/origin/develop"])

        commit!(repo, "c.txt", "on #{branch}")
        refs = git!(origin, ~w(show-ref))

        for action <- ~w(commit_push_pr create_pr) do
          assert {{:error, "develop is the base branch." <> _}, _} =
                   run(%{"cwd" => repo, "action" => action, "commitMessage" => "Edit"})
        end

        assert git!(origin, ~w(show-ref)) == refs
      end
    end

    test "goes ahead on a new branch", %{repo: repo, origin: origin} do
      fake_gh!(Path.dirname(repo), "[]")
      File.write!(Path.join(repo, "a.txt"), "edited\n")
      main = git!(origin, ~w(rev-parse main))

      assert {{:ok, %{"pr" => %{"status" => "created", "baseBranch" => "main"}}}, _} =
               run(%{"cwd" => repo, "action" => "commit_push_pr", "featureBranch" => true})

      assert git!(origin, ~w(rev-parse main)) == main
    end

    test "goes ahead from a fork's base branch", %{repo: repo, origin: origin} do
      log = fake_gh!(Path.dirname(repo), "[]")
      fork = fork_remotes!(repo, origin)
      git!(repo, ~w(config remote.pushDefault fork))
      File.write!(Path.join(repo, "a.txt"), "edited\n")
      main = git!(origin, ~w(rev-parse main))

      assert {{:ok, %{"pr" => %{"status" => "created"}}}, _} =
               run(%{"cwd" => repo, "action" => "commit_push_pr", "commitMessage" => "Edit"})

      assert git!(origin, ~w(rev-parse main)) == main
      assert git!(fork, ~w(log -1 --format=%s main)) == "Edit\n"
      assert File.read!(log) =~ "--head forker:main"
    end

    # Upstream #35055: `gh` opens it in `upstream`, or where `gh repo set-default` says,
    # so a branch on the fork's own `origin` needs its owner in front.
    test "names the fork's owner in a checkout of the fork itself", %{repo: repo, origin: origin} do
      log = fake_gh!(Path.dirname(repo), "[]")
      fork_remotes!(repo, origin)
      git!(repo, ~w(remote rename origin upstream))
      git!(repo, ~w(remote rename fork origin))
      git!(repo, ~w(checkout -q -b feature/tax))
      git!(repo, ~w(config remote.pushDefault origin))
      commit!(repo, "tax.txt", "tax")

      heads = fn ->
        File.rm(log)

        assert {{:ok, %{"pr" => %{"status" => "created", "baseBranch" => "main"}}}, _} =
                 run(%{"cwd" => repo, "action" => "create_pr"})

        Regex.run(~r/pr create .*--head (\S+)/, File.read!(log)) |> Enum.at(1)
      end

      assert heads.() == "forker:feature/tax"

      # Marked as its own base, the fork takes the branch as its own.
      git!(repo, ~w(config remote.origin.gh-resolved base))
      assert heads.() == "feature/tax"

      git!(repo, ~w(config remote.origin.gh-resolved acme/shop))
      assert heads.() == "forker:feature/tax"
    end

    # A release train: the base branch has an open pull request into another one.
    test "goes ahead when the branch has a pull request into another one", %{
      repo: repo,
      origin: origin
    } do
      release =
        ~s([{"number":43,"title":"Release","url":"https://github.com/acme/shop/pull/43","baseRefName":"release","headRefName":"main","headRepositoryOwner":{"login":"acme"}}])

      fake_gh!(Path.dirname(repo), release)
      fork_remotes!(repo, origin)
      File.write!(Path.join(repo, "a.txt"), "edited\n")

      assert {{:ok, %{"pr" => %{"status" => "opened_existing", "number" => 43}}}, _} =
               run(%{"cwd" => repo, "action" => "commit_push_pr", "commitMessage" => "Edit"})

      assert git!(origin, ~w(log -1 --format=%s main)) == "Edit\n"
    end

    # `gh pr list --head main` names every fork's `main` too.
    test "is refused when the pull request listed is a fork's", %{repo: repo, origin: origin} do
      theirs =
        ~s([{"number":44,"title":"Theirs","url":"https://github.com/acme/shop/pull/44","baseRefName":"main","headRefName":"main","headRepositoryOwner":{"login":"someone"}}])

      fake_gh!(Path.dirname(repo), theirs)
      fork_remotes!(repo, origin)
      commit!(repo, "c.txt", "local")
      refs = git!(origin, ~w(show-ref))

      assert {{:error, "main is the base branch." <> _}, _} =
               run(%{"cwd" => repo, "action" => "create_pr"})

      assert git!(origin, ~w(show-ref)) == refs
    end
  end

  # `name` is the one branch there is, here and at the origin.
  defp only_branch!(repo, origin, name) do
    git!(repo, ["branch", "-m", "main", name])
    git!(repo, ["push", "-q", "-u", "origin", name])
    git!(origin, ["symbolic-ref", "HEAD", "refs/heads/#{name}"])
    git!(origin, ~w(branch -q -D main))
    git!(repo, ~w(fetch -q --prune origin))
    git!(repo, ~w(remote set-head origin --auto))
  end

  # Upstream #23242: the host opened it, whatever became of reading its address.
  describe "a pull request opened without its address" do
    setup %{repo: repo} do
      git!(repo, ~w(checkout -q -b feature/tax))
      commit!(repo, "tax.txt", "tax")
      :ok
    end

    test "is reported as created when GitHub cannot be asked for it", %{repo: repo} do
      log = quiet_gh!(repo, "exit 1")
      assert {{:ok, result}, _} = run(%{"cwd" => repo, "action" => "create_pr"})

      assert result["pr"] == %{
               "status" => "created",
               "baseBranch" => "main",
               "headBranch" => "feature/tax",
               "title" => "Add greeting"
             }

      assert result["toast"]["title"] == "Created PR"
      refute result["toast"]["cta"]["kind"] == "open_pr"
      assert ["pr create"] = calls(log, "pr create")
    end

    test "is linked when GitHub lists it", %{repo: repo} do
      listed =
        ~s([{"number":7,"title":"Add greeting","url":"https://github.com/acme/shop/pull/7","baseRefName":"main","headRefName":"feature/tax"}])

      log = quiet_gh!(repo, "echo '#{listed}'")
      assert {{:ok, result}, _} = run(%{"cwd" => repo, "action" => "create_pr"})

      assert %{"status" => "created", "number" => 7, "url" => "https://github.com/" <> _} =
               result["pr"]

      assert result["toast"]["cta"]["kind"] == "open_pr"
      assert ["pr create"] = calls(log, "pr create")
    end

    test "is reported as created on Forgejo", %{repo: repo, origin: origin} do
      log = fake_forgejo!(Path.dirname(repo), [], fn -> {201, %{"message" => "ok"}} end)
      forgejo_fork_remotes!(repo, origin)
      assert {{:ok, result}, _} = run(%{"cwd" => repo, "action" => "create_pr"})

      assert result["pr"] == %{
               "status" => "created",
               "baseBranch" => "main",
               "headBranch" => "feature/tax",
               "title" => "Add greeting"
             }

      assert [_only] = forgejo_posts(log)
    end
  end

  # A `gh` whose `pr create` says nothing of what it opened, and which answers `pr list`
  # with `listing` from then on. Returns its log.
  defp quiet_gh!(repo, listing) do
    dir = Path.dirname(repo)
    log = fake_gh!(dir, "[]")

    File.write!(Path.join(dir, "gh"), """
    #!/bin/sh
    echo "$1 $2" >> #{sh(log)}
    if [ "$1 $2" = "pr create" ]; then exit 0; fi
    if [ "$1 $2" = "pr list" ]; then
      if grep -q "pr create" #{sh(log)}; then #{listing}; else echo '[]'; fi
      exit
    fi
    echo '{}'
    """)

    log
  end

  defp calls(log, call),
    do: log |> File.read!() |> String.split("\n", trim: true) |> Enum.filter(&(&1 == call))

  test "commit_push_pr commits the waiting merge and opens the pull request", %{
    repo: repo,
    origin: origin
  } do
    fake_gh!(Path.dirname(repo), "[]")
    git!(repo, ~w(checkout -q -b topic))
    commit!(repo, "t.txt", "topic")
    merge_to_head!(repo)

    assert {{:ok, result}, _} =
             run(%{
               "cwd" => repo,
               "action" => "commit_push_pr",
               "commitMessage" => "Merge theirs"
             })

    assert %{
             "commit" => %{"status" => "created", "commitSha" => sha},
             "push" => %{"status" => "pushed"},
             "pr" => %{"status" => "created"}
           } = result

    assert git!(origin, ~w(rev-parse topic)) == sha <> "\n"
    assert [_, _, _] = git!(repo, ~w(rev-list --parents -1 HEAD)) |> String.split()
  end

  # `rev-parse --git-path` answers relative to the physical folder, which expands to
  # somewhere else from a subfolder reached through a symlink.
  test "a merge is seen from a project opened through a symlink to a subfolder", %{repo: repo} do
    git!(repo, ~w(checkout -q -b topic))
    File.mkdir!(Path.join(repo, "web"))
    commit!(repo, "web/w.txt", "web")
    link = Path.join(Path.dirname(repo), "web-link")
    File.ln_s!(Path.join(repo, "web"), link)
    merge_to_head!(repo)

    assert {{:error, "Commit the merge before creating a PR."}, _} =
             run(%{"cwd" => link, "action" => "create_pr"})
  end

  defp commit!(repo, file, subject) do
    File.write!(Path.join(repo, file), subject <> "\n")
    git!(repo, ["add", file])
    git!(repo, ["commit", "-q", "-m", subject])
  end

  # A merge waiting on its commit whose tree is HEAD's.
  defp merge_to_head!(repo) do
    branch = String.trim(git!(repo, ~w(branch --show-current)))
    git!(repo, ~w(checkout -q -b theirs))
    commit!(repo, "theirs.txt", "theirs")
    git!(repo, ["checkout", "-q", branch])
    git!(repo, ~w(merge -q --no-commit --no-ff -s ours theirs))
  end

  # `rev-parse --verify MERGE_HEAD` also finds a branch of that name, which read as a
  # merge in progress and refused every partial commit.
  test "a branch named like a pseudoref is not an operation in progress", %{repo: repo} do
    git!(repo, ~w(branch MERGE_HEAD))
    git!(repo, ~w(branch CHERRY_PICK_HEAD))
    File.write!(Path.join(repo, "a.txt"), "two\n")
    File.write!(Path.join(repo, "b.txt"), "b\n")

    assert {{:ok, %{"commit" => %{"status" => "created"}}}, _} =
             run(%{
               "cwd" => repo,
               "action" => "commit",
               "commitMessage" => "Only b",
               "filePaths" => ["b.txt"]
             })

    assert git!(repo, ~w(show --name-only --format= HEAD)) == "b.txt\n"
    assert git!(repo, ~w(status --porcelain)) == " M a.txt\n"
  end

  # Review of #3106: `checkout -b` ended the merge, so a merge committed on a new
  # branch had one parent.
  test "a merge with every file picked is finished on a new branch", %{repo: repo} do
    {head, merge_head} = merge_in_progress!(repo)

    assert {{:ok, %{"branch" => %{"status" => "created", "name" => name}} = result}, _} =
             run(%{
               "cwd" => repo,
               "action" => "commit",
               "featureBranch" => true,
               "commitMessage" => "Merge other",
               "filePaths" => ["b.txt", "d.txt"]
             })

    assert %{"commit" => %{"status" => "created"}} = result
    assert git!(repo, ~w(branch --show-current)) == name <> "\n"
    assert git!(repo, ~w(rev-parse main)) == head <> "\n"
    assert [_, ^head, ^merge_head] = git!(repo, ~w(rev-list --parents -1 HEAD)) |> String.split()
    assert git!(repo, ~w(status --porcelain --untracked-files=all)) == ""
  end

  # Review of #3106: under `diff.ignoreSubmodules=all` status hid an advanced
  # submodule, so a merge was committed without it.
  test "a merge refuses when an advanced submodule is left out, whatever the config says",
       %{repo: repo, tmp_dir: dir} do
    lib = Path.join(dir, "lib")
    git!(dir, ["init", "-q", "-b", "main", lib])
    File.write!(Path.join(lib, "x.txt"), "x\n")
    git!(lib, ~w(add x.txt))
    git!(lib, ~w(-c user.name=t -c user.email=t@t commit -q -m x))
    git!(repo, ["-c", "protocol.file.allow=always", "submodule", "add", "-q", lib, "lib"])
    git!(repo, ~w(commit -q -m lib))
    {_head, merge_head} = merge_in_progress!(repo)

    sub = Path.join(repo, "lib")
    File.write!(Path.join(sub, "y.txt"), "y\n")
    git!(sub, ~w(add y.txt))
    git!(sub, ~w(-c user.name=t -c user.email=t@t commit -q -m y))
    git!(repo, ~w(config diff.ignoreSubmodules all))

    assert {{:error, message}, _} =
             run(%{
               "cwd" => repo,
               "action" => "commit",
               "commitMessage" => "Merge other",
               "filePaths" => ["b.txt", "d.txt"]
             })

    assert message =~ "A merge must be committed whole"
    assert git!(repo, ~w(rev-parse MERGE_HEAD)) == merge_head <> "\n"
  end

  # Review of #1837: a branch cut from another branch is published where its
  # pushRemote says, not necessarily to the remote it was cut from; the branch
  # it was cut from stays its recorded base.
  test "a branch cut from another is published to its push remote", %{
    repo: repo,
    origin: origin
  } do
    fork = Path.join(Path.dirname(repo), "fork.git")
    git!(Path.dirname(repo), ["clone", "-q", "--bare", origin, fork])
    git!(repo, ["remote", "add", "fork", fork])
    git!(repo, ~w(push -q origin main:dev))
    git!(repo, ~w(fetch -q origin))
    git!(repo, ~w(checkout -q -b feature/tax origin/dev))
    git!(repo, ~w(config branch.feature/tax.pushRemote fork))
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m tax))
    dev_before = git!(origin, ~w(rev-parse dev))

    assert {{:ok, %{"push" => push}}, _} = run(%{"cwd" => repo, "action" => "push"})
    assert push["status"] == "pushed"
    assert push["upstreamBranch"] == "fork/feature/tax"
    assert git!(fork, ~w(log -1 --format=%s feature/tax)) == "tax\n"
    assert git!(origin, ~w(rev-parse dev)) == dev_before
    assert git!(origin, ~w(branch --list feature/tax)) == ""
    assert git!(repo, ~w(config --get branch.feature/tax.gh-merge-base)) == "dev\n"
    assert git!(repo, ~w(config --get branch.feature/tax.remote)) == "fork\n"
  end

  # Follow-up to #1837 (#1851): a branch tracking a local branch was cut
  # from it, so publishing records it as the base before `push -u`
  # replaces the tracking that named it.
  test "a branch tracking a local branch keeps it as its base when published", %{
    repo: repo,
    origin: origin
  } do
    git!(repo, ~w(branch develop))
    git!(repo, ~w(checkout -q -b feature/tax))
    git!(repo, ["config", "branch.feature/tax.remote", "."])
    git!(repo, ["config", "branch.feature/tax.merge", "refs/heads/develop"])
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m tax))

    assert {{:ok, %{"push" => push}}, _} = run(%{"cwd" => repo, "action" => "push"})
    assert push["status"] == "pushed"
    assert push["upstreamBranch"] == "origin/feature/tax"
    assert git!(origin, ~w(log -1 --format=%s feature/tax)) == "tax\n"
    assert HalC2.Git.base_branch(repo, "feature/tax") == "develop"
    assert git!(repo, ~w(config --get branch.feature/tax.gh-merge-base)) == "develop\n"
    assert git!(repo, ~w(config --get branch.feature/tax.remote)) == "origin\n"
  end

  # Review of #1837: publishing a branch cut from a non-primary remote's
  # branch replaces its tracking, so the remembered base keeps its remote —
  # the bare name would resolve on the primary remote instead.
  test "a branch cut from a non-primary remote keeps that remote as its base after publishing",
       %{repo: repo, origin: origin} do
    dir = Path.dirname(repo)
    upstream = Path.join(dir, "upstream.git")
    git!(dir, ["clone", "-q", "--bare", origin, upstream])
    git!(repo, ["remote", "add", "upstream", upstream])
    git!(repo, ~w(push -q origin main:develop))
    git!(repo, ~w(push -q upstream main:develop))
    git!(repo, ~w(fetch -q origin))
    git!(repo, ~w(fetch -q upstream))
    git!(repo, ~w(checkout -q -b feature/tax upstream/develop))
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m tax))

    assert {{:ok, %{"push" => push}}, _} = run(%{"cwd" => repo, "action" => "push"})
    assert push["upstreamBranch"] == "upstream/feature/tax"

    assert git!(repo, ~w(config --get branch.feature/tax.gh-merge-base)) ==
             "upstream/develop\n"

    assert HalC2.Git.base_branch(repo, "feature/tax") == "upstream/develop"
  end

  # Review of #1837: the writer's log and patch for a pull request based on
  # a non-primary remote's branch are taken from that branch, not the
  # primary remote's branch of the same name; only `--base` is the bare name.
  test "pull request content is taken from the non-primary remote's base branch", %{
    repo: repo,
    origin: origin
  } do
    dir = Path.dirname(repo)
    log = fake_gh!(dir, "[]")
    upstream = Path.join(dir, "upstream.git")
    git!(dir, ["clone", "-q", "--bare", origin, upstream])
    git!(repo, ["remote", "add", "upstream", upstream])
    git!(repo, ~w(push -q origin main:develop))
    git!(repo, ~w(checkout -q -b tmpdev))
    File.write!(Path.join(repo, "up.txt"), "up\n")
    git!(repo, ~w(add up.txt))
    git!(repo, ~w(commit -q -m upstream-only))
    git!(repo, ~w(push -q upstream tmpdev:develop))
    git!(repo, ~w(checkout -q main))
    git!(repo, ~w(branch -q -D tmpdev))
    git!(repo, ~w(fetch -q origin))
    git!(repo, ~w(fetch -q upstream))
    git!(repo, ~w(checkout -q -b feature/tax upstream/develop))
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m tax))

    assert {{:ok, result}, _} = run(%{"cwd" => repo, "action" => "create_pr"})

    assert %{"pr" => %{"status" => "created", "number" => 7, "baseBranch" => "develop"}} =
             result

    # Only the commits and diff since the base are claimed here; the prompt
    # also lists recent subjects from the whole repository as style examples.
    [_style, compared] =
      dir |> Path.join("claude.log") |> File.read!() |> String.split("Commits:\n", parts: 2)

    assert compared =~ "tax"
    refute compared =~ "upstream-only"
    refute compared =~ "up.txt"
    assert File.read!(log) =~ "--base develop"
  end

  # Review of #1837: an alias branch is published under its upstream's name, so
  # the pull request is looked up and created with that name as its head.
  test "a pull request for an alias branch uses the published name as its head", %{
    repo: repo,
    origin: origin
  } do
    dir = Path.dirname(repo)
    log = Path.join(dir, "gh.log")

    gh = Path.join(dir, "gh")

    File.write!(gh, """
    #!/bin/sh
    echo "$@" >> #{log}
    if [ "$1 $2" = "pr list" ]; then echo '[]'; exit 0; fi
    if [ "$1 $2" = "pr create" ]; then echo 'https://github.com/acme/shop/pull/7'; exit 0; fi
    echo '{}'
    """)

    File.chmod!(gh, 0o755)

    claude = Path.join(dir, "claude")

    File.write!(claude, """
    #!/bin/sh
    cat > /dev/null
    printf '{"type":"result","structured_output":{"subject":"Add greeting file.","title":"Add greeting","body":"- says hello","branch":"add greeting"}}\\n'
    """)

    File.chmod!(claude, 0o755)

    HalC2.Test.Env.put_app(:gh_command, gh)
    Application.put_env(:hal_c2, :text_claude_command, claude)

    git!(repo, ["remote", "add", "upstream", origin])
    git!(repo, ~w(push -q origin main:effect-atom))
    git!(repo, ~w(fetch -q origin))
    git!(repo, ~w(checkout -q -b upstream/effect-atom origin/effect-atom))
    File.write!(Path.join(repo, "e.txt"), "e\n")
    git!(repo, ~w(add e.txt))
    git!(repo, ~w(commit -q -m effect))

    assert {{:ok, result}, _} = run(%{"cwd" => repo, "action" => "create_pr"})

    assert %{"push" => %{"status" => "pushed", "branch" => "upstream/effect-atom"}} = result
    assert %{"pr" => %{"status" => "created", "headBranch" => "effect-atom"}} = result

    calls = File.read!(log)
    assert calls =~ "--head effect-atom"
    refute calls =~ "--head upstream/effect-atom"
  end

  # Review finding r4714064268 on #1886: a branch cut from `origin/dev` and level
  # with it has no commits to push, but `dev` is its base, not where it is
  # published, so creating its pull request publishes it first. The fake `gh`
  # refuses a head the repository does not have, as GitHub does.
  test "creating a pull request publishes a branch cut from another that is level with it", %{
    repo: repo,
    origin: origin
  } do
    dir = Path.dirname(repo)
    log = Path.join(dir, "gh.log")
    gh = Path.join(dir, "gh")

    File.write!(gh, """
    #!/bin/sh
    echo "$@" >> #{sh(log)}
    if [ "$1 $2" = "pr list" ]; then echo '[]'; exit 0; fi
    if [ "$1 $2" = "pr create" ]; then
      while [ $# -gt 0 ]; do
        if [ "$1" = "--head" ]; then head="$2"; fi
        shift
      done
      git --git-dir=#{sh(origin)} rev-parse -q --verify "refs/heads/$head" > /dev/null ||
        { echo "pull request create failed: Head sha can't be blank" >&2; exit 1; }
      echo 'https://github.com/acme/shop/pull/7'; exit 0
    fi
    echo '{}'
    """)

    File.chmod!(gh, 0o755)
    fake_claude!(dir)
    HalC2.Test.Env.put_app(:gh_command, gh)

    git!(repo, ~w(push -q origin main:dev))
    git!(repo, ~w(fetch -q origin))
    git!(repo, ~w(checkout -q -b feature/tax origin/dev))

    assert {{:ok, result}, _} = run(%{"cwd" => repo, "action" => "create_pr"})

    assert %{"push" => %{"status" => "pushed", "upstreamBranch" => "origin/feature/tax"}} = result
    assert %{"pr" => %{"status" => "created", "headBranch" => "feature/tax"}} = result
    assert git!(repo, ~w(config --get branch.feature/tax.gh-merge-base)) == "dev\n"
  end

  # Review finding on #3190: a create has no pull request to be missing, so gh's
  # 404 there names the repository or branch, not "Pull request not found."
  test "a pull request create refused with a 404 names the repository or branch", %{repo: repo} do
    dir = Path.dirname(repo)
    gh = Path.join(dir, "gh")

    File.write!(gh, """
    #!/bin/sh
    if [ "$1 $2" = "pr list" ]; then echo '[]'; exit 0; fi
    if [ "$1 $2" = "pr create" ]; then echo 'HTTP 404: Not Found' >&2; exit 1; fi
    echo '{}'
    """)

    File.chmod!(gh, 0o755)
    fake_claude!(dir)
    HalC2.Test.Env.put_app(:gh_command, gh)
    git!(repo, ~w(checkout -q -b feature/tax))
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m tax))

    assert {{:error, "Repository or branch not found."}, events} =
             run(%{"cwd" => repo, "action" => "create_pr"})

    assert %{"kind" => "action_failed", "retryable" => false} = List.last(events)
  end

  # Review finding r4705513530 on #1837: a branch published to a fork push
  # remote opens its pull request from the fork owner's head, and the
  # existing-PR lookup does not take a same-named branch on the base
  # repository for the fork's pull request. The remotes are given GitHub
  # addresses whose fetches and pushes git rewrites to the local bare
  # repositories (`insteadOf`), so the push still lands locally.
  test "a pull request for a branch published to a fork uses the fork owner's head", %{
    repo: repo,
    origin: origin
  } do
    dir = Path.dirname(repo)
    log = fake_gh!(dir, base_repo_pr_list())
    fork = fork_remotes!(repo, origin)
    git!(repo, ~w(push -q origin main:dev))
    git!(repo, ~w(fetch -q origin))
    git!(repo, ~w(checkout -q -b feature/tax origin/dev))
    git!(repo, ~w(config branch.feature/tax.pushRemote fork))
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m tax))

    assert {{:ok, result}, _} = run(%{"cwd" => repo, "action" => "create_pr"})

    assert %{"push" => %{"status" => "pushed", "upstreamBranch" => "fork/feature/tax"}} = result
    assert git!(fork, ~w(log -1 --format=%s feature/tax)) == "tax\n"

    # The open pull request #99 is from the base repository's own
    # feature/tax, so it is not this branch's pull request: a new one is
    # created from the fork.
    assert %{"pr" => %{"status" => "created", "number" => 7, "headBranch" => "feature/tax"}} =
             result

    create =
      log
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.find("", &String.starts_with?(&1, "pr create"))

    assert create =~ "--head forker:feature/tax"
    refute create =~ "--head feature/tax"
  end

  # The triangular case of the same finding: the branch tracks
  # `origin/feature/tax`, but `pushRemote` names the fork, so a plain
  # `git push` publishes it there and the pull request head must follow.
  test "a pull request for a branch tracking origin but pushing to a fork uses the fork owner's head",
       %{repo: repo, origin: origin} do
    dir = Path.dirname(repo)
    log = fake_gh!(dir, base_repo_pr_list())
    fork = fork_remotes!(repo, origin)
    git!(repo, ~w(checkout -q -b feature/tax))
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m tax))
    git!(repo, ~w(push -q -u origin feature/tax))
    git!(repo, ~w(config branch.feature/tax.pushRemote fork))
    File.write!(Path.join(repo, "t2.txt"), "t2\n")
    git!(repo, ~w(add t2.txt))
    git!(repo, ~w(commit -q -m tax-two))

    assert {{:ok, result}, _} = run(%{"cwd" => repo, "action" => "create_pr"})

    assert %{"push" => %{"status" => "pushed"}} = result
    assert git!(fork, ~w(log -1 --format=%s feature/tax)) == "tax-two\n"
    assert git!(origin, ~w(log -1 --format=%s feature/tax)) == "tax\n"

    assert %{"pr" => %{"status" => "created", "number" => 7, "headBranch" => "feature/tax"}} =
             result

    create =
      log
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.find("", &String.starts_with?(&1, "pr create"))

    assert create =~ "--head forker:feature/tax"
    refute create =~ "--head feature/tax"
  end

  # The branch is cut from the remote's main, one commit ahead of the local one.
  defp branch_past_local_main!(repo) do
    git!(repo, ~w(checkout -q -b feature/tax))

    for {file, message} <- [{"theirs.txt", "someone else"}, {"mine.txt", "mine"}] do
      File.write!(Path.join(repo, file), file <> "\n")
      git!(repo, ["add", file])
      git!(repo, ["commit", "-q", "-m", message])
    end

    git!(repo, ~w(config branch.feature/tax.gh-merge-base main))
  end

  # The commits and diff the writer was given, without the style's recent subjects.
  defp pr_changes(dir) do
    [_, changes] = dir |> Path.join("claude.log") |> File.read!() |> String.split("\nCommits:\n")
    changes
  end

  test "a pull request is written from the base as its remote has it, whatever the remote's name",
       %{repo: repo} do
    dir = Path.dirname(repo)
    fake_gh!(dir, "[]")
    branch_past_local_main!(repo)
    git!(repo, ~w(remote rename origin company))
    git!(repo, ~w(push -q company HEAD~1:main))

    assert {{:ok, _}, _} = run(%{"cwd" => repo, "action" => "create_pr"})
    changes = pr_changes(dir)
    assert changes =~ "mine.txt"
    refute changes =~ "someone else"
    refute changes =~ "theirs.txt"
  end

  test "a pull request is written from the local base when the remote has none", %{repo: repo} do
    dir = Path.dirname(repo)
    fake_gh!(dir, "[]")
    branch_past_local_main!(repo)
    git!(repo, ~w(update-ref -d refs/remotes/origin/main))

    assert {{:ok, _}, _} = run(%{"cwd" => repo, "action" => "create_pr"})
    changes = pr_changes(dir)
    assert changes =~ "someone else"
    assert changes =~ "mine.txt"
  end

  test "the description's file goes when the action is killed while the host is asked", %{
    repo: repo
  } do
    dir = Path.dirname(repo)
    fake_gh!(dir, "[]")
    started = Path.join(dir, "started")
    {_, 0} = System.cmd("mkfifo", [started])

    # Says it runs and which file it was given, then hangs.
    File.write!(Path.join(dir, "gh"), """
    #!/bin/sh
    if [ "$1 $2" = "pr list" ]; then echo '[]'; exit 0; fi
    if [ "$1 $2" = "pr create" ]; then
      for last; do :; done
      echo "$$ $(cat "$last") $last" > #{sh(started)}
      exec sleep 60
    fi
    echo '{}'
    """)

    git!(repo, ~w(checkout -q -b feature/tax))
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m tax))

    me = self()

    pid =
      spawn(fn ->
        Process.put(:scratch_notify, me)

        GitActions.run(%{"cwd" => repo, "action" => "create_pr", "actionId" => "a1"}, fn _ ->
          :ok
        end)
      end)

    [gh, said] =
      started |> HalC2.Test.Fifo.read!() |> String.trim() |> String.split(" ", parts: 2)

    on_exit(fn -> System.cmd("kill", [gh], stderr_to_stdout: true) end)
    assert "- says hello " <> file = said
    assert File.exists?(file)

    Process.exit(pid, :kill)
    folder = Path.dirname(file)
    assert_receive {:scratch_removed, ^folder}, 5_000
    refute File.exists?(folder)
  end

  # The reuse side of the same finding: when the fork's own pull request is
  # already open, it is the one opened — not the base repository's
  # same-named one listed before it, and nothing new is created. The fork
  # owner's login comes back in a different case, as `gh` may return it.
  test "an open pull request from the fork is reused", %{repo: repo, origin: origin} do
    dir = Path.dirname(repo)

    both =
      ~s([{"number":99,"title":"Base repo tax","url":"https://github.com/acme/shop/pull/99","baseRefName":"main","headRefName":"feature/tax","headRepositoryOwner":{"login":"acme"},"isCrossRepository":false},{"number":100,"title":"Fork tax","url":"https://github.com/acme/shop/pull/100","baseRefName":"main","headRefName":"feature/tax","headRepositoryOwner":{"login":"Forker"},"isCrossRepository":true}])

    log = fake_gh!(dir, both)
    fork = fork_remotes!(repo, origin)
    git!(repo, ~w(push -q origin main:dev))
    git!(repo, ~w(fetch -q origin))
    git!(repo, ~w(checkout -q -b feature/tax origin/dev))
    git!(repo, ~w(config branch.feature/tax.pushRemote fork))
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m tax))

    assert {{:ok, result}, _} = run(%{"cwd" => repo, "action" => "create_pr"})

    assert %{"push" => %{"status" => "pushed", "upstreamBranch" => "fork/feature/tax"}} = result
    assert git!(fork, ~w(log -1 --format=%s feature/tax)) == "tax\n"

    assert %{
             "pr" => %{
               "status" => "opened_existing",
               "number" => 100,
               "url" => "https://github.com/acme/shop/pull/100",
               "headBranch" => "feature/tax"
             }
           } = result

    refute File.read!(log) =~ "pr create"
  end

  test "the toast for a GitLab merge request names it with !", %{repo: repo} do
    mr =
      ~s([{"number":12,"title":"Tax","url":"https://gitlab.example.com/acme/shop/-/merge_requests/12","baseRefName":"main","headRefName":"feature/tax","headRepositoryOwner":{"login":"acme"}}])

    fake_gh!(Path.dirname(repo), mr)
    git!(repo, ~w(checkout -q -b feature/tax))
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m tax))

    assert {{:ok, %{"toast" => %{"title" => "Opened PR !12"}}}, _} =
             run(%{"cwd" => repo, "action" => "create_pr"})
  end

  # Review of #1837, then upstream #24047: a branch in sync with its origin
  # upstream whose `pushRemote` lacks it is published there first, and the
  # origin's open pull request is still found and reused.
  test "a branch in sync with origin is published to its fork push remote and reuses its pull request",
       %{
         repo: repo,
         origin: origin
       } do
    dir = Path.dirname(repo)
    log = fake_gh!(dir, base_repo_pr_list())
    fork = fork_remotes!(repo, origin)
    git!(repo, ~w(checkout -q -b feature/tax))
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m tax))
    git!(repo, ~w(push -q -u origin feature/tax))
    git!(repo, ~w(config branch.feature/tax.pushRemote fork))

    assert {{:ok, result}, _} = run(%{"cwd" => repo, "action" => "create_pr"})

    assert %{"pr" => %{"status" => "opened_existing", "number" => 99}} = result
    assert %{"push" => %{"status" => "pushed", "upstreamBranch" => "fork/feature/tax"}} = result
    assert git!(fork, ~w(log -1 --format=%s feature/tax)) == "tax\n"
    assert git!(repo, ~w(rev-parse --abbrev-ref feature/tax@{upstream})) == "origin/feature/tax\n"
    refute File.read!(log) =~ "pr create"
  end

  # Review of #1837: the fork owner comes from the remote's push URL — a
  # remote that fetches from the base repository but pushes to a fork
  # (`pushurl`) publishes there.
  test "a pull request for a branch pushed through a pushurl uses the fork owner's head", %{
    repo: repo,
    origin: origin
  } do
    dir = Path.dirname(repo)
    log = fake_gh!(dir, base_repo_pr_list())
    fork = Path.join(dir, "fork.git")
    git!(dir, ["clone", "-q", "--bare", origin, fork])
    git!(repo, ["config", "url.#{origin}.insteadOf", "https://github.com/acme/shop.git"])
    git!(repo, ["config", "url.#{fork}.insteadOf", "https://github.com/forker/shop.git"])
    git!(repo, ["remote", "set-url", "origin", "https://github.com/acme/shop.git"])
    git!(repo, ["remote", "set-url", "--push", "origin", "https://github.com/forker/shop.git"])
    git!(repo, ~w(checkout -q -b feature/tax))
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m tax))

    assert {{:ok, result}, _} = run(%{"cwd" => repo, "action" => "create_pr"})

    assert git!(fork, ~w(log -1 --format=%s feature/tax)) == "tax\n"
    assert git!(origin, ~w(branch --list feature/tax)) == ""

    assert %{"pr" => %{"status" => "created", "number" => 7, "headBranch" => "feature/tax"}} =
             result

    create =
      log
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.find("", &String.starts_with?(&1, "pr create"))

    assert create =~ "--head forker:feature/tax"
  end

  # Follow-up to #1837 (#1851), then upstream #36695: the branch was
  # published to the base repository and is in sync with it; `pushurl` has
  # since been aimed at a fork that lacks it, so it is published there, and
  # the base repository's open pull request is still found and reused.
  test "an in-sync branch is published to a pushurl fork and reuses the base repository's pull request",
       %{
         repo: repo,
         origin: origin
       } do
    dir = Path.dirname(repo)
    log = fake_gh!(dir, base_repo_pr_list())
    fork = Path.join(dir, "fork.git")
    git!(dir, ["clone", "-q", "--bare", origin, fork])
    git!(repo, ["config", "url.#{origin}.insteadOf", "https://github.com/acme/shop.git"])
    git!(repo, ["config", "url.#{fork}.insteadOf", "https://github.com/forker/shop.git"])
    git!(repo, ["remote", "set-url", "origin", "https://github.com/acme/shop.git"])
    git!(repo, ~w(checkout -q -b feature/tax))
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m tax))
    git!(repo, ~w(push -q -u origin feature/tax))
    git!(repo, ["remote", "set-url", "--push", "origin", "https://github.com/forker/shop.git"])

    assert {{:ok, result}, _} = run(%{"cwd" => repo, "action" => "create_pr"})

    assert %{"pr" => %{"status" => "opened_existing", "number" => 99}} = result
    assert git!(fork, ~w(log -1 --format=%s feature/tax)) == "tax\n"
    refute File.read!(log) =~ "pr create"
  end

  # #1887 and upstream #36695: an in-sync branch with no open pull request,
  # whose remote fetches from the base repository but pushes to a fork
  # (`pushurl`). Git's refs cannot tell where the branch lives, so the fork
  # is asked; a branch it lacks is published there first. Either way the
  # pull request opens from the fork.
  for where <- [:base, :fork, :both] do
    test "an in-sync pushurl-fork branch on the #{where} repository opens its pull request from the fork",
         %{repo: repo, origin: origin} do
      dir = Path.dirname(repo)
      log = fake_gh!(dir, "[]")
      fork = pushurl_fork!(repo, origin, "github.com")
      git!(repo, ~w(checkout -q -b feature/tax))
      File.write!(Path.join(repo, "t.txt"), "t\n")
      git!(repo, ~w(add t.txt))
      git!(repo, ~w(commit -q -m tax))
      publish_in_sync!(repo, unquote(where))

      assert {{:ok, result}, _} = run(%{"cwd" => repo, "action" => "create_pr"})

      assert result["push"]["status"] == "pushed" == (unquote(where) == :base)
      assert git!(fork, ~w(log -1 --format=%s feature/tax)) == "tax\n"

      assert %{"pr" => %{"status" => "created", "number" => 7, "headBranch" => "feature/tax"}} =
               result

      create =
        log
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.find("", &String.starts_with?(&1, "pr create"))

      assert create =~ "--head forker:feature/tax "
    end
  end

  # The Forgejo twin of the base-repository case above.
  test "a Forgejo in-sync pushurl-fork branch on the target repository is published to the fork first",
       %{repo: repo, origin: origin} do
    dir = Path.dirname(repo)
    log = fake_forgejo!(dir, [])
    fork = pushurl_fork!(repo, origin, "codeberg.org")
    git!(repo, ~w(checkout -q -b feature/tax))
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m tax))
    publish_in_sync!(repo, :base)

    assert {{:ok, result}, _} = run(%{"cwd" => repo, "action" => "create_pr"})

    assert %{"pr" => %{"status" => "created", "number" => 43}} = result
    assert git!(fork, ~w(log -1 --format=%s feature/tax)) == "tax\n"
    assert [post] = forgejo_posts(log)
    assert %{"head" => "forker:feature/tax", "base" => "main"} = JSON.decode!(post["body"])
  end

  # The Forgejo twin of the in-sync `pushurl` case above.
  test "a Forgejo in-sync branch is published to a pushurl fork and reuses the target repository's pull request",
       %{repo: repo, origin: origin} do
    dir = Path.dirname(repo)
    log = fake_forgejo!(dir, [forgejo_pull(99, "feature/tax", "acme/shop")])
    fork = Path.join(dir, "fork.git")
    git!(dir, ["clone", "-q", "--bare", origin, fork])
    git!(repo, ["config", "url.#{origin}.insteadOf", "https://codeberg.org/acme/shop.git"])
    git!(repo, ["config", "url.#{fork}.insteadOf", "https://codeberg.org/forker/shop.git"])
    git!(repo, ["remote", "set-url", "origin", "https://codeberg.org/acme/shop.git"])
    git!(repo, ~w(checkout -q -b feature/tax))
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m tax))
    git!(repo, ~w(push -q -u origin feature/tax))
    git!(repo, ["remote", "set-url", "--push", "origin", "https://codeberg.org/forker/shop.git"])

    assert {{:ok, result}, _} = run(%{"cwd" => repo, "action" => "create_pr"})

    assert %{"pr" => %{"status" => "opened_existing", "number" => 99}} = result
    assert forgejo_posts(log) == []
  end

  # The Forgejo twin of the triangular GitHub case above: the branch
  # tracks `origin/feature/tax` (the target repository on codeberg.org),
  # but `pushRemote` names the fork, so the push lands there and the pull
  # request must be opened from the fork — not reuse the target
  # repository's own pull request #99 from a branch of the same name.
  test "a Forgejo pull request for a branch tracking origin but pushing to a fork uses the fork owner's head",
       %{repo: repo, origin: origin} do
    dir = Path.dirname(repo)
    log = fake_forgejo!(dir, [forgejo_pull(99, "feature/tax", "acme/shop")])
    fork = forgejo_fork_remotes!(repo, origin)
    git!(repo, ~w(checkout -q -b feature/tax))
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m tax))
    git!(repo, ~w(push -q -u origin feature/tax))
    git!(repo, ~w(config branch.feature/tax.pushRemote fork))
    File.write!(Path.join(repo, "t2.txt"), "t2\n")
    git!(repo, ~w(add t2.txt))
    git!(repo, ~w(commit -q -m tax-two))

    assert {{:ok, result}, _} = run(%{"cwd" => repo, "action" => "create_pr"})

    assert %{"push" => %{"status" => "pushed"}} = result
    assert git!(fork, ~w(log -1 --format=%s feature/tax)) == "tax-two\n"
    assert git!(origin, ~w(log -1 --format=%s feature/tax)) == "tax\n"

    assert %{"pr" => %{"status" => "created", "number" => 43, "headBranch" => "feature/tax"}} =
             result

    assert [post] = forgejo_posts(log)
    assert %{"head" => "forker:feature/tax", "base" => "main"} = JSON.decode!(post["body"])
  end

  # The Forgejo twin of the `pushurl` case above: the remote fetches from
  # the target repository but pushes to a fork, so the fork's owner is
  # the pull request's head owner.
  test "a Forgejo pull request for a branch pushed through a pushurl uses the fork owner's head",
       %{repo: repo, origin: origin} do
    dir = Path.dirname(repo)
    log = fake_forgejo!(dir, [forgejo_pull(99, "feature/tax", "acme/shop")])
    fork = Path.join(dir, "fork.git")
    git!(dir, ["clone", "-q", "--bare", origin, fork])
    git!(repo, ["config", "url.#{origin}.insteadOf", "https://codeberg.org/acme/shop.git"])
    git!(repo, ["config", "url.#{fork}.insteadOf", "https://codeberg.org/forker/shop.git"])
    git!(repo, ["remote", "set-url", "origin", "https://codeberg.org/acme/shop.git"])
    git!(repo, ["remote", "set-url", "--push", "origin", "https://codeberg.org/forker/shop.git"])
    git!(repo, ~w(checkout -q -b feature/tax))
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m tax))

    assert {{:ok, result}, _} = run(%{"cwd" => repo, "action" => "create_pr"})

    assert git!(fork, ~w(log -1 --format=%s feature/tax)) == "tax\n"
    assert git!(origin, ~w(branch --list feature/tax)) == ""

    assert %{"pr" => %{"status" => "created", "number" => 43, "headBranch" => "feature/tax"}} =
             result

    assert [post] = forgejo_posts(log)
    assert %{"head" => "forker:feature/tax", "base" => "main"} = JSON.decode!(post["body"])
  end

  # A branch cut from another (`feature/tax` from `origin/dev`) keeps its
  # own name as the pull request's head, though `branch.feature/tax.merge`
  # names `dev`, the branch it was cut from. The commit has since landed
  # on `dev`, so the branch is level with it, but `dev` is not where it is
  # published: the action publishes it before posting it as the head
  # (r4714064268 on #1886). Its remembered base, main, is kept, and its
  # commits are read against it.
  test "a Forgejo pull request for a branch cut from another uses the branch's own name as its head",
       %{repo: repo, origin: origin} do
    dir = Path.dirname(repo)
    log = fake_forgejo!(dir, [])
    forgejo_fork_remotes!(repo, origin)
    git!(repo, ~w(push -q origin main:dev))
    git!(repo, ~w(fetch -q origin))
    git!(repo, ~w(checkout -q -b feature/tax origin/dev))
    File.write!(Path.join(repo, "t.txt"), "t\n")
    git!(repo, ~w(add t.txt))
    git!(repo, ~w(commit -q -m tax))
    git!(repo, ~w(push -q origin feature/tax:dev))
    git!(repo, ~w(fetch -q origin))
    git!(repo, ~w(config branch.feature/tax.gh-merge-base main))

    assert {{:ok, result}, _} = run(%{"cwd" => repo, "action" => "create_pr"})

    assert %{"push" => %{"status" => "pushed", "upstreamBranch" => "origin/feature/tax"}} = result
    assert git!(origin, ~w(log -1 --format=%s feature/tax)) == "tax\n"
    assert git!(repo, ~w(config --get branch.feature/tax.gh-merge-base)) == "main\n"

    assert %{"pr" => %{"status" => "created", "number" => 43, "headBranch" => "feature/tax"}} =
             result

    assert [post] = forgejo_posts(log)
    assert %{"head" => "feature/tax", "base" => "main"} = JSON.decode!(post["body"])
  end

  # What the fake `gh` answers `pr list` with in the fork tests: an open
  # pull request from the base repository's own `feature/tax`.
  # `origin` named `acme/shop` on `host`, with a fork `forker/shop` beside
  # it, both rewritten (`insteadOf`) to local bare repositories. The fork
  # is not yet origin's `pushurl` (`publish_in_sync!/2` aims it). Returns
  # the fork's path.
  defp pushurl_fork!(repo, origin, host) do
    dir = Path.dirname(repo)
    fork = Path.join(dir, "fork.git")
    git!(dir, ["clone", "-q", "--bare", origin, fork])
    git!(repo, ["config", "url.#{origin}.insteadOf", "https://#{host}/acme/shop.git"])
    git!(repo, ["config", "url.#{fork}.insteadOf", "https://#{host}/forker/shop.git"])
    git!(repo, ["remote", "set-url", "origin", "https://#{host}/acme/shop.git"])
    fork
  end

  # Publishes the current branch so that it is in sync with
  # `origin/<branch>` and origin pushes to the fork: on the base
  # repository only (pushed before `pushurl` was set), the fork only
  # (pushed through `pushurl`), or both.
  defp publish_in_sync!(repo, where) do
    fork_url = repo |> git!(~w(config --get remote.origin.url)) |> String.trim()
    fork_url = String.replace(fork_url, "/acme/", "/forker/")
    if where in [:base, :both], do: git!(repo, ~w(push -q -u origin HEAD:feature/tax))
    git!(repo, ["remote", "set-url", "--push", "origin", fork_url])
    if where in [:fork, :both], do: git!(repo, ~w(push -q -u origin HEAD:feature/tax))
  end

  defp base_repo_pr_list,
    do:
      ~s([{"number":99,"title":"Base repo tax","url":"https://github.com/acme/shop/pull/99","baseRefName":"main","headRefName":"feature/tax","headRepositoryOwner":{"login":"acme"},"isCrossRepository":false}])

  # Installs a fake `gh` answering `pr list` with `pr_list_json` and
  # `pr create` with pull request 7, plus the fake text generator the
  # create path asks for a title. Returns the `gh` call log's path.
  defp fake_gh!(dir, pr_list_json) do
    log = Path.join(dir, "gh.log")
    gh = Path.join(dir, "gh")

    File.write!(gh, """
    #!/bin/sh
    echo "$@" >> #{sh(log)}
    if [ "$1 $2" = "pr list" ]; then echo '#{pr_list_json}'; exit 0; fi
    if [ "$1 $2" = "pr create" ]; then echo 'https://github.com/acme/shop/pull/7'; exit 0; fi
    echo '{}'
    """)

    File.chmod!(gh, 0o755)
    fake_claude!(dir)

    HalC2.Test.Env.put_app(:gh_command, gh)
    log
  end

  # The fake text generator the create path asks for a title and body.
  defp fake_claude!(dir) do
    claude = Path.join(dir, "claude")

    File.write!(claude, """
    #!/bin/sh
    cat > #{sh(Path.join(dir, "claude.log"))}
    printf '{"type":"result","structured_output":{"subject":"Add greeting file.","title":"Add greeting","body":"- says hello","branch":"add greeting"}}\\n'
    """)

    File.chmod!(claude, 0o755)
    Application.put_env(:hal_c2, :text_claude_command, claude)
  end

  # A fake Forgejo server (codeberg.org) signed in with fj's token: its
  # pull list answers `listed`, a create answers `create`'s answer or pull
  # request 43. Returns the request log (`HalC2.Test.FakeHttp.requests/1`).
  defp fake_forgejo!(dir, listed, create \\ nil) do
    keys = Path.join(dir, "keys.json")

    File.write!(
      keys,
      JSON.encode!(%{
        "hosts" => %{"codeberg.org" => %{"type" => "Application", "token" => "fj-token"}},
        "aliases" => %{}
      })
    )

    fj = Path.join(dir, "fj")
    File.write!(fj, "#!/bin/sh\nexit 0\n")
    File.chmod!(fj, 0o755)

    previous_keys = Application.get_env(:hal_c2, :fj_keys_paths)
    previous_fj = Application.get_env(:hal_c2, :fj_command)
    Application.put_env(:hal_c2, :fj_keys_paths, [keys])
    Application.put_env(:hal_c2, :fj_command, fj)

    on_exit(fn ->
      Application.put_env(:hal_c2, :fj_keys_paths, previous_keys)
      Application.put_env(:hal_c2, :fj_command, previous_fj)
    end)

    created = %{
      "number" => 43,
      "html_url" => "https://codeberg.org/acme/shop/pulls/43",
      "title" => "Add greeting"
    }

    {base, log} =
      HalC2.Test.FakeHttp.start(%{
        "/api/v1/repos/acme/shop/pulls" => fn
          %{method: "POST"} ->
            if create, do: create.(), else: {201, created}

          conn ->
            {200, if(conn.query_string =~ "page=1", do: listed, else: [])}
        end
      })

    previous_base = System.get_env("HAL_C2_FORGEJO_API_BASE_URL")
    System.put_env("HAL_C2_FORGEJO_API_BASE_URL", base)

    on_exit(fn ->
      if previous_base,
        do: System.put_env("HAL_C2_FORGEJO_API_BASE_URL", previous_base),
        else: System.delete_env("HAL_C2_FORGEJO_API_BASE_URL")
    end)

    fake_claude!(dir)
    log
  end

  defp forgejo_pull(number, head, head_repository),
    do: %{
      "number" => number,
      "title" => "Change #{number}",
      "html_url" => "https://codeberg.org/acme/shop/pulls/#{number}",
      "state" => "open",
      "merged" => false,
      "base" => %{"ref" => "main"},
      "head" => %{"ref" => head, "repo" => %{"full_name" => head_repository}}
    }

  defp forgejo_posts(log),
    do: for(r <- HalC2.Test.FakeHttp.requests(log), r["method"] == "POST", do: r)

  # As `fork_remotes!/2`, on codeberg.org (a Forgejo host) instead of GitHub.
  defp forgejo_fork_remotes!(repo, origin) do
    dir = Path.dirname(repo)
    fork = Path.join(dir, "fork.git")
    git!(dir, ["clone", "-q", "--bare", origin, fork])
    git!(repo, ["config", "url.#{origin}.insteadOf", "https://codeberg.org/acme/shop.git"])
    git!(repo, ["config", "url.#{fork}.insteadOf", "https://codeberg.org/forker/shop.git"])
    git!(repo, ["remote", "set-url", "origin", "https://codeberg.org/acme/shop.git"])
    git!(repo, ["remote", "add", "fork", "https://codeberg.org/forker/shop.git"])
    fork
  end

  # Gives `repo` an `origin` naming `acme/shop` and a `fork` naming
  # `forker/shop`, both rewritten (`insteadOf`) to local bare repositories
  # so fetches and pushes still land locally. Returns the fork's path.
  defp fork_remotes!(repo, origin) do
    dir = Path.dirname(repo)
    fork = Path.join(dir, "fork.git")
    git!(dir, ["clone", "-q", "--bare", origin, fork])
    git!(repo, ["config", "url.#{origin}.insteadOf", "https://github.com/acme/shop.git"])
    git!(repo, ["config", "url.#{fork}.insteadOf", "https://github.com/forker/shop.git"])
    git!(repo, ["remote", "set-url", "origin", "https://github.com/acme/shop.git"])
    git!(repo, ["remote", "add", "fork", "https://github.com/forker/shop.git"])
    fork
  end

  test "feature branch names" do
    assert GitActions.feature_branch_name("Add Login Form!") == "feature/add-login-form"
    assert GitActions.feature_branch_name("feature/x y") == "feature/x-y"
    assert GitActions.feature_branch_name("...") == "feature/update"
  end

  # Leaves `main` mid-merge of a branch adding b.txt, with an untracked d.txt beside
  # it; returns both sides of the merge.
  # Review of #3764: status lists a rename as its new path, and picking that one alone
  # committed a copy: the old file stayed in HEAD beside it.
  for {how, message} <- [{"the user's", "Move a"}, {"a generated", ""}] do
    test "a picked rename is committed as a move with #{how} message", %{repo: repo} do
      git!(repo, ~w(mv a.txt moved.txt))
      File.write!(Path.join(repo, "b.txt"), "b\n")

      assert %{"path" => "moved.txt", "previousPath" => "a.txt"} =
               HalC2.Vcs.local_status(repo)["workingTree"]["files"]
               |> Enum.find(&(&1["path"] == "moved.txt"))

      assert {{:ok, %{"commit" => %{"status" => "created"}}}, _} =
               run(%{
                 "cwd" => repo,
                 "action" => "commit",
                 "commitMessage" => unquote(message),
                 "filePaths" => ["moved.txt"]
               })

      assert git!(repo, ~w(ls-tree --name-only HEAD)) == "moved.txt\n"
      assert git!(repo, ~w(status --porcelain)) == "?? b.txt\n"
    end
  end

  test "a file made again under a picked rename's old name stays out", %{repo: repo} do
    git!(repo, ~w(mv a.txt moved.txt))
    File.write!(Path.join(repo, "a.txt"), "secret\n")

    assert {{:ok, %{"commit" => %{"status" => "created"}}}, _} =
             run(%{
               "cwd" => repo,
               "action" => "commit",
               "commitMessage" => "Move a",
               "filePaths" => ["moved.txt"]
             })

    assert git!(repo, ~w(ls-tree --name-only HEAD)) == "moved.txt\n"
    assert git!(repo, ~w(status --porcelain)) == "?? a.txt\n"
  end

  test "a picked rename leaves out the folder that took its old name", %{repo: repo} do
    git!(repo, ~w(mv a.txt moved.txt))
    File.mkdir!(Path.join(repo, "a.txt"))
    File.write!(Path.join(repo, "a.txt/left.txt"), "secret\n")
    # From a folder of the repository: paths are still from its top.
    sub = Path.join(repo, "sub")
    File.mkdir!(sub)

    assert {{:ok, %{"commit" => %{"status" => "created"}}}, _} =
             run(%{
               "cwd" => sub,
               "action" => "commit",
               "commitMessage" => "Move a",
               "filePaths" => ["moved.txt"]
             })

    assert git!(repo, ~w(ls-tree -r --name-only HEAD)) == "moved.txt\n"
    assert git!(repo, ~w(status --porcelain)) == "?? a.txt/\n"
  end

  test "a merge with its rename picked by the new name is committed whole", %{repo: repo} do
    {_head, merge_head} = merge_in_progress!(repo)
    # The new name is staged and the old file only deleted: still one row.
    File.rename!(Path.join(repo, "a.txt"), Path.join(repo, "moved.txt"))
    git!(repo, ~w(add moved.txt))

    assert {{:ok, %{"commit" => %{"status" => "created"}}}, _} =
             run(%{
               "cwd" => repo,
               "action" => "commit",
               "commitMessage" => "Merge other",
               "filePaths" => ["b.txt", "d.txt", "moved.txt"]
             })

    assert String.trim(git!(repo, ~w(rev-parse HEAD^2))) == merge_head
    assert git!(repo, ~w(status --porcelain)) == ""
  end

  test "a rename the user's git lists as two files is picked as two", %{repo: repo} do
    git!(repo, ~w(config diff.renames false))
    git!(repo, ~w(mv a.txt moved.txt))

    assert {{:ok, %{"commit" => %{"status" => "created"}}}, _} =
             run(%{
               "cwd" => repo,
               "action" => "commit",
               "commitMessage" => "Copy a",
               "filePaths" => ["moved.txt"]
             })

    assert git!(repo, ~w(status --porcelain)) == " D a.txt\n"
  end

  # Review of #3293: status lists a folder of untracked files as `new/` when their
  # listing runs past its bound, and that pick covered none of them.
  test "a merge with a folder picked as status collapses it is committed whole", %{repo: repo} do
    {_head, merge_head} = merge_in_progress!(repo)
    File.mkdir_p!(Path.join(repo, "new"))
    File.write!(Path.join(repo, "new/x.txt"), "x\n")

    assert {{:ok, %{"commit" => %{"status" => "created"}}}, _} =
             run(%{
               "cwd" => repo,
               "action" => "commit",
               "commitMessage" => "Merge other",
               "filePaths" => ["b.txt", "d.txt", "new/"]
             })

    assert git!(repo, ~w(rev-list --parents -1 HEAD)) =~ merge_head
    assert git!(repo, ~w(show --name-only --format= HEAD)) =~ "new/x.txt"
  end

  # Review of #3293: the scratch object directory read the repository's through one
  # alternate level more, so at git's limit of five the oldest objects were gone, git
  # said so and exited 0, and an unchanged checkout read as changed.
  test "a generated message in a checkout at git's alternates limit sees no change", %{
    repo: repo,
    tmp_dir: dir
  } do
    shared =
      Enum.reduce(1..6, repo, fn n, from ->
        to = Path.join(dir, "shared#{n}")
        git!(dir, ["clone", "-q", "--shared", from, to])
        to
      end)

    assert git!(shared, ~w(status --porcelain)) == ""

    assert {{:ok, %{"commit" => %{"status" => "skipped_no_changes"}}}, _} =
             run(%{"cwd" => shared, "action" => "commit"})

    assert git!(shared, ~w(rev-list --count HEAD)) == "1\n"
  end

  # Review of #3293: the repository's paths were read from one output split at its
  # newlines, so a folder with one in its name lost its index and objects.
  test "a generated message for picked files in a folder named with a newline", %{
    repo: repo,
    tmp_dir: dir
  } do
    odd = Path.join(dir, "new\nline")
    git!(dir, ["clone", "-q", repo, odd])
    git!(odd, ~w(config user.name t))
    git!(odd, ~w(config user.email t@t))
    File.write!(Path.join(odd, "a.txt"), "two\n")
    File.write!(Path.join(odd, "b.txt"), "b\n")

    assert {{:ok, %{"commit" => %{"status" => "created", "subject" => "Add greeting file"}}}, _} =
             run(%{"cwd" => odd, "action" => "commit", "filePaths" => ["b.txt"]})

    assert git!(odd, ~w(show --name-only --format= HEAD)) == "b.txt\n"
    assert git!(odd, ~w(status --porcelain)) == " M a.txt\n"
  end

  # Review of #3293: the listing of changed files is cut at git's output bound (50
  # MB), and a staged file left out past it was not seen, so the merge was committed
  # with it.
  test "a merge whose changed files list past git's output bound refuses a selection", %{
    repo: repo,
    tmp_dir: dir
  } do
    {_head, merge_head} = merge_in_progress!(repo)
    git!(repo, ~w(add d.txt))
    padded_git!(dir, "status --porcelain -z --untracked-files=all", "M  pad/")

    assert {{:error, message}, _} =
             run(%{
               "cwd" => repo,
               "action" => "commit",
               "commitMessage" => "Merge other",
               "filePaths" => ["b.txt", "pad"]
             })

    assert message =~ "Too many changed files"
    assert git!(repo, ~w(rev-parse MERGE_HEAD)) == merge_head <> "\n"
  end

  # Review of #3293: the unmerged files were listed whole and cut at git's output
  # bound, so a picked one with markers past it was committed as it was.
  test "unmerged files listed past git's output bound refuse the commit", %{
    repo: repo,
    tmp_dir: dir
  } do
    git!(repo, ~w(checkout -q -b other))
    File.write!(Path.join(repo, "a.txt"), "theirs\n")
    git!(repo, ~w(commit -q -am theirs))
    git!(repo, ~w(checkout -q main))
    File.write!(Path.join(repo, "a.txt"), "ours\n")
    git!(repo, ~w(commit -q -am ours))
    {_, 1} = System.cmd("git", ~w(merge -q other), cd: repo, stderr_to_stdout: true)
    padded_git!(dir, "--diff-filter=U", "pad/")

    assert {{:error, message}, _} =
             run(%{
               "cwd" => repo,
               "action" => "commit",
               "commitMessage" => "Merge",
               "filePaths" => ["a.txt"]
             })

    assert message =~ "too many unmerged files"
    assert git!(repo, ~w(diff --name-only --diff-filter=U)) == "a.txt\n"
  end

  # Stands in a git whose output for a command containing `match` starts with a little
  # over 50 MB of entries `<prefix><name>`, NUL-terminated, before git's own.
  defp padded_git!(dir, match, prefix) do
    name = String.duplicate("x", 1000)
    entries = for n <- 1..50_100, do: [prefix, Integer.to_string(n), name, 0]
    pad = Path.join(dir, "pad")
    File.write!(pad, entries)
    script = Path.join(dir, "padded-git")

    File.write!(script, """
    #!/bin/sh
    case "$*" in *#{sh(match)}*) cat #{sh(pad)} ;; esac
    exec git "$@"
    """)

    File.chmod!(script, 0o755)
    stand_in_git!(script)
  end

  # Stands in a git that runs the shell `script` in `repo`, as another process would,
  # right before the first command that has the argument `command` (or one of several),
  # with `:own_index` the first of them on the checkout's own index.
  defp meanwhile!(repo, command, script, index \\ :any_index) do
    dir = Path.dirname(repo)
    file = Path.join(dir, "meanwhile-git")
    once = Path.join(dir, "meanwhile-done")
    commands = command |> List.wrap() |> Enum.map_join("|", &~s(*" "#{sh(&1)}" "*))
    here = if index == :own_index, do: ~s([ -z "$GIT_INDEX_FILE" ] && )

    File.write!(file, """
    #!/bin/sh
    case " $* " in
      #{commands})
        if #{here}mkdir #{sh(once)} 2>/dev/null; then
          (
            unset GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
            unset GIT_TRACE2_EVENT
            cd #{sh(repo)} && { #{script}
            }
          ) >/dev/null 2>&1 3>&- || exit 99 ;
        fi ;;
    esac
    exec git "$@"
    """)

    File.chmod!(file, 0o755)
    stand_in_git!(file)
    once
  end

  defp stand_in_git!(script) do
    previous = Application.fetch_env(:hal_c2, :git_command)
    Application.put_env(:hal_c2, :git_command, script)

    on_exit(fn ->
      case previous do
        {:ok, command} -> Application.put_env(:hal_c2, :git_command, command)
        :error -> Application.delete_env(:hal_c2, :git_command)
      end
    end)
  end

  defp committed(repo),
    do:
      repo
      |> git!(~w(show --format= --name-status --no-renames HEAD))
      |> String.split("\n", trim: true)

  defp merge_in_progress!(repo) do
    git!(repo, ~w(checkout -q -b other))
    File.write!(Path.join(repo, "b.txt"), "b\n")
    git!(repo, ~w(add b.txt))
    git!(repo, ~w(commit -q -m b))
    git!(repo, ~w(checkout -q main))
    File.write!(Path.join(repo, "c.txt"), "c\n")
    git!(repo, ~w(add c.txt))
    git!(repo, ~w(commit -q -m c))
    git!(repo, ~w(merge -q --no-commit --no-ff other))
    File.write!(Path.join(repo, "d.txt"), "d\n")
    [head, merge_head] = git!(repo, ~w(rev-parse HEAD MERGE_HEAD)) |> String.split()
    {head, merge_head}
  end

  describe "conflict_markers?/1" do
    test "an opening and a closing marker line are a conflict" do
      assert GitActions.conflict_markers?(
               "a\n<<<<<<< HEAD\nours\n=======\ntheirs\n>>>>>>> other\n"
             )

      assert GitActions.conflict_markers?("<<<<<<< HEAD\r\nours\r\n>>>>>>> other\r\n")
    end

    test "a lone separator line, as under a Markdown heading, is not" do
      refute GitActions.conflict_markers?("Title\n=======\n\nText\n")
    end

    test "an opening line without a closing one, or markers inside a line, are not" do
      refute GitActions.conflict_markers?("<<<<<<< HEAD\nours\n")
      refute GitActions.conflict_markers?("x <<<<<<< y\nx >>>>>>> y\n")
      refute GitActions.conflict_markers?(">>>>>>> other\n<<<<<<< HEAD\n")
    end

    test "a marker line split across chunks is still seen, a long line still is not one" do
      assert GitActions.conflict_markers?(["x\n<<<", "<<<< HEAD\nours\n>>>>>>", ">"])
      assert GitActions.conflict_markers?(["<<<<<<<", "\r\n>>>>>>> o", "ther\n"])
      refute GitActions.conflict_markers?(["<<<<<<<\r", "x\n>>>>>>> other\n"])
      refute GitActions.conflict_markers?(["<<<<<<<", String.duplicate("x", 100), "\n>>>>>>>"])
    end
  end

  # Only unmerged paths are checked: markers in a file git does not list as
  # conflicted are the user's text.
  test "markers in a file outside a merge are committed", %{repo: repo} do
    File.write!(Path.join(repo, "a.txt"), "<<<<<<< ours\nx\n>>>>>>> theirs\n")

    assert {{:ok, %{"commit" => %{"status" => "created"}}}, _} =
             run(%{"cwd" => repo, "action" => "commit", "commitMessage" => "Quote markers"})
  end

  test "a picked unmerged file with markers is refused before the index is touched", %{
    repo: repo
  } do
    git!(repo, ~w(checkout -q -b other))
    File.write!(Path.join(repo, "a.txt"), "theirs\n")
    git!(repo, ~w(commit -q -am theirs))
    git!(repo, ~w(checkout -q main))
    File.write!(Path.join(repo, "a.txt"), "ours\n")
    git!(repo, ~w(commit -q -am ours))
    {_, 1} = System.cmd("git", ~w(merge -q other), cd: repo, stderr_to_stdout: true)

    {{:error, message}, events} =
      run(%{
        "cwd" => repo,
        "action" => "commit",
        "commitMessage" => "Merge",
        "filePaths" => ["a.txt"]
      })

    assert message =~ "a.txt"
    assert message =~ "conflict markers"
    assert %{"kind" => "action_failed"} = List.last(events)
    # Still unmerged: neither the reset nor the staging ran.
    assert git!(repo, ~w(diff --name-only --diff-filter=U)) == "a.txt\n"
  end

  # The file is read in 64 KiB chunks: a marker past the first one still counts.
  test "an unmerged file with markers past its first 64 KiB is refused", %{repo: repo} do
    padding = String.duplicate("line of text\n", 10_000)
    File.write!(Path.join(repo, "a.txt"), padding <> "base\n")
    git!(repo, ~w(commit -q -am base))
    git!(repo, ~w(checkout -q -b other))
    File.write!(Path.join(repo, "a.txt"), padding <> "theirs\n")
    git!(repo, ~w(commit -q -am theirs))
    git!(repo, ~w(checkout -q main))
    File.write!(Path.join(repo, "a.txt"), padding <> "ours\n")
    git!(repo, ~w(commit -q -am ours))
    {_, 1} = System.cmd("git", ~w(merge -q other), cd: repo, stderr_to_stdout: true)
    assert File.read!(Path.join(repo, "a.txt")) |> :binary.match("<<<<<<<") |> elem(0) > 64 * 1024

    {{:error, message}, _events} =
      run(%{"cwd" => repo, "action" => "commit", "commitMessage" => "Merge"})

    assert message =~ "a.txt"
    assert message =~ "conflict markers"
    assert git!(repo, ~w(diff --name-only --diff-filter=U)) == "a.txt\n"
  end

  # hal-c2#3525: a commit or push whose hook hangs past `:git_hook_timeout` fails,
  # naming the git, and the hook goes with it.
  describe "a hook that hangs" do
    setup do
      Application.put_env(:hal_c2, :git_hook_timeout, 500)
      on_exit(fn -> Application.delete_env(:hal_c2, :git_hook_timeout) end)
    end

    @tag timeout: 20_000
    test "stops the commit", %{repo: repo} do
      child = hang(repo, "pre-commit")
      File.write!(Path.join(repo, "b.txt"), "b\n")

      assert {{:error, "git commit timed out after 500 ms"}, events} =
               run(%{"cwd" => repo, "action" => "commit", "commitMessage" => "Add b"})

      assert %{"kind" => "action_failed", "phase" => "commit"} = List.last(events)
      refute alive?(String.trim(File.read!(child)))
      assert git!(repo, ~w(log -1 --format=%s)) == "init\n"
    end

    @tag timeout: 20_000
    test "stops the push", %{repo: repo, origin: origin} do
      child = hang(repo, "pre-push")
      File.write!(Path.join(repo, "b.txt"), "b\n")

      assert {{:error, "git push failed: git push timed out after 500 ms"}, events} =
               run(%{"cwd" => repo, "action" => "commit_push", "commitMessage" => "Add b"})

      assert %{"kind" => "action_failed", "phase" => "push"} = List.last(events)
      refute alive?(String.trim(File.read!(child)))
      assert git!(origin, ~w(log -1 --format=%s main)) == "init\n"
    end
  end

  # A `hook` that blocks on a fifo in a child it records until the test ends; the
  # file the child's pid is written to.
  defp hang(repo, hook) do
    path = Path.join([repo, ".git", "hooks", hook])
    fifo = path <> ".fifo"
    {_, 0} = System.cmd("mkfifo", [fifo])
    on_exit(fn -> System.cmd("sh", ["-c", ~s(: 3<>"$1"), "sh", fifo]) end)

    File.write!(path, """
    #!/bin/sh
    read x < '#{fifo}' & echo $! > '#{path}.child'; wait; exit 1
    """)

    File.chmod!(path, 0o755)
    path <> ".child"
  end

  defp alive?(pid),
    do: match?({_, 0}, System.cmd("sh", ["-c", ~s(kill -0 "$1" 2>/dev/null), "sh", pid]))

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true, env: @no_global)
    out
  end
end
