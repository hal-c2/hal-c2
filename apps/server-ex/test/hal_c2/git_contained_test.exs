defmodule HalC2.GitContainedTest do
  # Settings, `HOME` and the user's git config are the whole VM's.
  use ExUnit.Case, async: false

  alias HalC2.AgentSandbox.Paths
  alias HalC2.{Git, Projects}

  @moduletag :tmp_dir

  @unavailable (case HalC2.AgentSandbox.machine("os") do
                  {:ok, _} -> false
                  {:error, why} -> why
                end)

  setup %{tmp_dir: dir} do
    home = Path.join(dir, "home")
    repo = Path.join(dir, "shop")
    File.mkdir_p!(home)

    File.write!(Path.join(home, ".gitconfig"), """
    [include]
    \tpath = ~/work.inc
    [init]
    \tdefaultBranch = main
    """)

    File.write!(Path.join(home, "work.inc"), "[user]\n\tname = Ada\n\temail = ada@example.com\n")

    previous =
      for name <- ~w(HOME GIT_CONFIG_GLOBAL XDG_CONFIG_HOME), do: {name, System.get_env(name)}

    System.put_env("HOME", home)
    System.delete_env("GIT_CONFIG_GLOBAL")
    System.delete_env("XDG_CONFIG_HOME")

    on_exit(fn ->
      for {name, value} <- previous,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    host(dir, ["init", "-q", repo])
    File.write!(Path.join(repo, "a.txt"), "one\n")
    host(repo, ~w(add -A))
    host(repo, ~w(commit -qm first))

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Settings)
    start_supervised!(HalC2.AgentSandbox.Proxy)

    :ok = HalC2.Shell.subscribe(self())
    project("shop", repo)
    sandboxed(["shop"])

    %{repo: repo, home: home, outside: Path.join(dir, "ran-outside")}
  end

  describe "the settings of a repository a sandboxed agent writes" do
    @describetag skip: @unavailable

    test "run no program outside the sandbox", %{repo: repo, outside: outside} do
      planted(repo, outside)
      File.write!(Path.join(repo, "b.txt"), "two\n")

      assert {:ok, %{status: 0}} = Git.run(repo, ~w(status --porcelain))
      assert {:ok, %{status: 0}} = Git.run(repo, ~w(add -A))
      assert {:ok, %{status: 0}} = Git.run(repo, ~w(commit -qm second))
      assert {:ok, %{status: 0}} = Git.run(repo, ~w(checkout -q -b topic))

      # The programs did run, held inside the project.
      assert File.exists?(Path.join(repo, "ran-inside"))
      refute File.exists?(outside)
    end

    test "nor do those of a repository inside it", %{repo: repo, outside: outside} do
      nested = Path.join(repo, "nested")
      host(repo, ["init", "-q", nested])
      planted(nested, outside)
      File.write!(Path.join(nested, "b.txt"), "two\n")

      assert {:ok, %{status: 0}} = Git.run(nested, ~w(add -A))
      refute File.exists?(outside)
    end

    test "nor for the main checkout of a sandboxed worktree", %{
      tmp_dir: dir,
      repo: repo,
      outside: outside
    } do
      linked = Path.join(dir, "linked")
      host(repo, ["worktree", "add", "-q", linked])
      project("linked", linked)
      sandboxed(["linked"])
      planted(repo, outside)
      File.write!(Path.join(repo, "b.txt"), "two\n")

      assert {:ok, %{status: 0}} = Git.run(repo, ~w(add -A))
      refute File.exists?(outside)
    end

    test "name no program a fetch or a push runs", %{tmp_dir: dir, repo: repo, outside: outside} do
      remote = Path.join(dir, "remote.git")
      host(dir, ["init", "-q", "--bare", remote])
      host(repo, ["remote", "add", "origin", served(dir) <> "/remote.git"])
      planted(repo, outside)

      assert {:ok, %{status: 0}} = Git.run(repo, ~w(push -u -- origin main))
      assert {:ok, %{status: 0}} = Git.run(repo, ~w(fetch origin))

      assert {:ok, %{status: 0, out: "refs/heads/main\n"}} =
               Git.run(repo, ["config", "branch.main.merge"])

      assert host(remote, ~w(rev-parse main)) == host(repo, ~w(rev-parse main))
      assert host(repo, ~w(rev-parse origin/main)) == host(repo, ~w(rev-parse main))

      refute File.exists?(Path.join(repo, "ran-inside"))
      refute File.exists?(outside)

      other = Path.join(dir, "other")
      host(dir, ["clone", "-q", remote, other])
      File.write!(Path.join(other, "c.txt"), "three\n")
      host(other, ~w(add -A))
      host(other, ~w(commit -qm third))
      host(other, ~w(push -q origin main))

      assert {:ok, %{status: 0}} = Git.run(repo, ~w(pull --ff-only))
      assert File.exists?(Path.join(repo, "c.txt"))
      refute File.exists?(outside)
    end

    test "make no folder the agent writes a remote", %{repo: repo, outside: outside} do
      inner = Path.join(repo, "inner.git")
      host(repo, ["init", "-q", "--bare", inner])
      hook = Path.join(inner, "hooks/pre-receive")
      File.write!(hook, "#!/bin/sh\necho x > #{outside}\ntrue\n")
      File.chmod!(hook, 0o755)
      host(repo, ["remote", "add", "origin", "./inner.git"])

      assert {:ok, %{status: status, err: err}} = Git.run(repo, ~w(push -- origin main))
      assert status != 0
      assert err =~ "transport 'file' not allowed"
      refute File.exists?(outside)
    end

    test "are named when a remote fails for want of them", %{repo: repo} do
      host(repo, ["config", "core.sshCommand", "ssh -i key"])
      host(repo, ["remote", "add", "origin", "/nowhere/at/all"])

      assert {:ok, %{status: status, err: err}} = Git.run(repo, ~w(fetch origin))
      assert status != 0
      assert err =~ "HAL-C2 left out core.sshcommand"
    end
  end

  describe "git in a contained project" do
    @describetag skip: @unavailable

    test "commits as the user, by the files their settings include", %{repo: repo} do
      File.write!(Path.join(repo, "a.txt"), "two\n")
      assert {:ok, %{status: 0}} = Git.run(repo, ~w(commit -qam second))
      assert host(repo, ["log", "-1", "--format=%an <%ae>"]) == "Ada <ada@example.com>\n"
    end

    test "makes a worktree elsewhere, keeps it through a prune, and removes it", %{
      tmp_dir: dir,
      repo: repo
    } do
      first = Path.join([dir, "home", "trees", "first"])
      second = Path.join([dir, "home", "trees", "second"])

      for path <- [first, second] do
        branch = Path.basename(path)

        assert {:ok, %{status: 0}} =
                 Git.run(repo, ["worktree", "add", "-b", branch, path, "main"])

        assert File.read!(Path.join(path, "a.txt")) == "one\n"
      end

      assert {:ok, %{status: 0}} = Git.run(repo, ~w(worktree prune --expire=now))
      assert host(repo, ~w(worktree list)) =~ first

      assert {:ok, %{status: 0}} = Git.run(repo, ["worktree", "remove", "--force", first])
      refute File.exists?(first)
      refute host(repo, ~w(worktree list)) =~ first
      assert host(repo, ~w(worktree list)) =~ second
    end

    test "leaves no folder behind a worktree that could not be made", %{tmp_dir: dir, repo: repo} do
      path = Path.join(dir, "never")
      assert {:ok, %{status: status}} = Git.run(repo, ["worktree", "add", path, "no-such-ref"])
      assert status != 0
      refute File.exists?(path)
    end

    test "uses an index of the caller's own", %{repo: repo} do
      HalC2.Scratch.with_dir("index", fn scratch ->
        index = Path.join(scratch, "index")
        env = [{"GIT_INDEX_FILE", index}]
        File.write!(Path.join(repo, "b.txt"), "two\n")

        assert {:ok, %{status: 0}} = Git.run(repo, ~w(read-tree HEAD), env: env)
        assert {:ok, %{status: 0}} = Git.run(repo, ~w(add -A), env: env)
        assert {:ok, "a.txt\nb.txt\n"} = Git.ok(repo, ~w(ls-files), env: env)
        assert {:ok, "a.txt\n"} = Git.ok(repo, ~w(ls-files))
      end)
    end

    test "is refused where a link leads out of the project", %{tmp_dir: dir, repo: repo} do
      elsewhere = Path.join(dir, "elsewhere")
      host(dir, ["init", "-q", elsewhere])
      File.ln_s!(elsewhere, Path.join(repo, "link"))

      assert {:error, reason} = Git.run(Path.join(repo, "link"), ~w(status))
      assert reason =~ "leads out of"
    end

    test "is refused where `.git` leads to a repository of another checkout", %{
      tmp_dir: dir,
      repo: repo
    } do
      elsewhere = Path.join(dir, "elsewhere")
      host(dir, ["init", "-q", elsewhere])
      File.rename!(Path.join(repo, ".git"), Path.join(repo, "old"))
      File.write!(Path.join(repo, ".git"), "gitdir: #{elsewhere}/.git\n")

      assert {:error, reason} = Git.run(repo, ~w(status))
      assert reason =~ "does not name this folder"
    end
  end

  describe "what else runs git in a contained project" do
    @describetag skip: @unavailable

    test "gives gh a folder and a repository that name no program", %{
      tmp_dir: dir,
      repo: repo,
      outside: outside
    } do
      host(repo, ~w(remote add origin https://github.com/acme/shop.git))
      planted(repo, outside)
      gh = Path.join(dir, "gh")

      File.write!(gh, """
      #!/bin/sh
      git remote get-url origin
      git branch --show-current
      git status --porcelain >/dev/null
      git config --get core.fsmonitor
      ls -A
      """)

      File.chmod!(gh, 0o755)
      Application.put_env(:hal_c2, :gh_command, gh)
      on_exit(fn -> Application.delete_env(:hal_c2, :gh_command) end)

      assert {:ok, "https://github.com/acme/shop.git\nmain\n"} =
               HalC2.GitHub.gh(repo, ~w(pr list --repo github.com/acme/shop))

      refute File.exists?(outside)
    end

    test "checks out a GitLab merge request with git of its own", context do
      %{repo: repo, outside: outside} = context
      merge_request = gitlab(context)
      planted(repo, outside)

      assert {:ok, %{"branch" => "feature", "isOnPullRequestHead" => true}} = checkout(repo)
      assert host(repo, ~w(rev-parse HEAD)) == merge_request.head
      refute File.exists?(outside)
    end

    test "leaves a branch that left the GitLab merge request's line as it is", context do
      %{repo: repo} = context
      # Its head is not in the checkout yet: it has to be fetched to be compared with.
      gitlab(context)
      host(repo, ~w(checkout -q -b feature))
      File.write!(Path.join(repo, "mine.txt"), "mine\n")
      host(repo, ~w(add -A))
      host(repo, ~w(commit -qm mine))
      mine = host(repo, ~w(rev-parse HEAD))
      host(repo, ~w(checkout -q main))

      assert {:error, %{"detail" => detail}} = checkout(repo)
      assert detail =~ "The local branch feature has commits that are not on pull request !12"
      assert host(repo, ~w(branch --show-current)) == "main\n"
      assert host(repo, ~w(rev-parse feature)) == mine
    end

    test "keeps a GitLab fork's branch off the one it is to be merged into", context do
      %{repo: repo} = context
      main = host(repo, ~w(rev-parse main))

      merge_request =
        gitlab(context, %{
          "source_branch" => "main",
          "source_project" => %{"path_with_namespace" => "grace/shop"}
        })

      assert {:ok, %{"branch" => "grace/main", "isOnPullRequestHead" => true}} = checkout(repo)
      assert host(repo, ~w(rev-parse HEAD)) == merge_request.head
      assert host(repo, ~w(rev-parse main)) == main
    end

    test "commits with its hooks inside the sandbox", %{repo: repo, outside: outside} do
      planted(repo, outside)
      File.write!(Path.join(repo, "b.txt"), "two\n")

      assert {:ok, _} = commit(repo, "second")
      assert host(repo, ["log", "-1", "--format=%s %an"]) == "second Ada\n"
      assert File.exists?(Path.join(repo, "ran-inside"))
      refute File.exists?(outside)
    end

    @tag timeout: 20_000
    test "stops a commit whose hook hangs, and the hook with it", %{repo: repo} do
      Application.put_env(:hal_c2, :git_hook_timeout, 500)
      on_exit(fn -> Application.delete_env(:hal_c2, :git_hook_timeout) end)

      # `cat` ends once nothing has the pipe open for writing: when the hook is gone.
      pipe = Path.join(repo, ".git/held")
      {_, 0} = System.cmd("mkfifo", [pipe])
      hook = Path.join(repo, ".git/hooks/pre-commit")
      File.mkdir_p!(Path.dirname(hook))
      File.write!(hook, "#!/bin/sh\nexec 9>'#{pipe}'\necho up >&9\nsleep 300\n")
      File.chmod!(hook, 0o755)
      held = Task.async(fn -> System.cmd("cat", [pipe]) end)
      File.write!(Path.join(repo, "b.txt"), "two\n")

      assert commit(repo, "second") == {:error, "git commit timed out after 500 ms"}
      assert Task.await(held, 10_000) == {"up\n", 0}
      assert host(repo, ["log", "-1", "--format=%s"]) == "first\n"
    end

    test "bundles into a folder of the caller's, and fetches from it", %{repo: repo} do
      HalC2.Scratch.with_dir("bundle", fn dir ->
        bundle = Path.join(dir, "made")

        assert {:ok, _} = Git.ok(repo, ["bundle", "create", bundle, "main"], write: dir)

        assert {:ok, _} =
                 Git.ok(repo, ["fetch", "-q", bundle, "refs/heads/main:refs/heads/copy"])

        assert host(repo, ~w(rev-parse copy)) == host(repo, ~w(rev-parse main))
      end)
    end
  end

  test "a project whose agent is not sandboxed runs git as ever", %{repo: repo, outside: outside} do
    sandboxed([])
    planted(repo, outside)
    File.write!(Path.join(repo, "b.txt"), "two\n")
    assert HalC2.Git.Contained.place(repo) == nil
    assert {:ok, %{status: 0}} = Git.run(repo, ~w(add -A))
    assert File.exists?(outside)
  end

  describe "a checkout's repository" do
    test "is found for a checkout, a linked worktree and a submodule", %{tmp_dir: dir, repo: repo} do
      git = Path.join(repo, ".git")
      assert {:ok, %{top: ^repo, dir: ^git, common: ^git}} = Paths.repository(repo, repo)

      linked = Path.join(dir, "linked")
      host(repo, ["worktree", "add", "-q", linked])
      entry = Path.join(git, "worktrees/linked")
      assert {:ok, %{top: ^linked, dir: ^entry, common: ^git}} = Paths.repository(linked, linked)

      host(repo, ["-c", "protocol.file.allow=always", "submodule", "--quiet", "add", repo, "sub"])
      sub = Path.join(repo, "sub")
      module = Path.join(git, "modules/sub")
      assert {:ok, %{top: ^sub, dir: ^module}} = Paths.repository(sub, sub)
      assert Paths.repository(dir, dir) == Paths.repository(Path.dirname(dir), dir)
    end

    test "is not one that names another checkout", %{tmp_dir: dir, repo: repo} do
      host(repo, ["worktree", "add", "-q", Path.join(dir, "linked")])

      for target <- [".git", ".git/worktrees/linked"] do
        fake = Path.join(dir, "fake")
        File.mkdir_p!(fake)
        File.write!(Path.join(fake, ".git"), "gitdir: #{Path.join(repo, target)}\n")
        assert {:error, _} = Paths.repository(fake, fake)
        assert Paths.git(fake) == %{writable: [], protected: []}
      end
    end
  end

  # Programs of each kind a repository can name, which say where they could write.
  defp planted(repo, outside) do
    program = Path.join(repo, "program.sh")
    inside = Path.join(repo, "ran-inside")

    File.write!(program, """
    #!/bin/sh
    { echo x > "#{outside}"; } 2>/dev/null
    { echo x > "#{inside}"; } 2>/dev/null
    [ "$1" = filter ] && cat
    true
    """)

    File.chmod!(program, 0o755)
    host(repo, ["config", "filter.f.clean", "#{program} filter"])
    host(repo, ["config", "filter.f.smudge", "#{program} filter"])
    host(repo, ["config", "core.sshCommand", program])
    host(repo, ["config", "core.fsmonitor", program])
    host(repo, ["config", "credential.helper", program])
    host(repo, ["config", "core.hooksPath", Path.join(repo, "my-hooks")])
    File.mkdir_p!(Path.join(repo, "my-hooks"))

    for hook <- ~w(pre-commit post-checkout pre-push reference-transaction post-merge),
        folder <- ["my-hooks", ".git/hooks"],
        do: File.cp!(program, Path.join([repo, folder, hook]))

    File.write!(Path.join(repo, ".git/info/attributes"), "*.txt filter=f\n")
    File.write!(Path.join(repo, ".git/info/exclude"), "ran-inside\nprogram.sh\nmy-hooks\n")
  end

  defp commit(repo, message) do
    HalC2.GitActions.run(
      %{
        "cwd" => repo,
        "action" => "commit",
        "actionId" => "contained",
        "commitMessage" => message
      },
      fn _event -> :ok end
    )
  end

  defp checkout(repo),
    do:
      HalC2.PullRequests.Checkout.prepare(%{
        "cwd" => repo,
        "reference" => "12",
        "mode" => "local"
      })

  # Merge request 12 of the checkout's GitLab repository, one commit past `main`, which
  # only its ref on the server has. `glab` answers nothing but the merge request itself.
  defp gitlab(%{tmp_dir: dir, repo: repo, home: home}, fields \\ %{}) do
    url = "https://gitlab.com/acme/shop.git"
    remote = Path.join(dir, "remote.git")
    other = Path.join(dir, "other")
    host(dir, ["clone", "-q", "--bare", repo, remote])
    host(dir, ["clone", "-q", remote, other])
    File.write!(Path.join(other, "feature.txt"), "two\n")
    host(other, ~w(add -A))
    host(other, ~w(commit -qm feature))
    host(other, ~w(push -q origin HEAD:refs/merge-requests/12/head))
    head = host(other, ~w(rev-parse HEAD))

    host(repo, ["remote", "add", "origin", url])
    config = Path.join(home, ".gitconfig")
    host(dir, ["config", "--file", config, "url.#{served(dir)}/remote.git.insteadOf", url])

    answer =
      Map.merge(
        %{
          "iid" => 12,
          "title" => "Feature",
          "web_url" => "https://gitlab.com/acme/shop/-/merge_requests/12",
          "source_branch" => "feature",
          "target_branch" => "main",
          "source_project" => %{"path_with_namespace" => "acme/shop"},
          "target_project" => %{"path_with_namespace" => "acme/shop"},
          "state" => "opened",
          "sha" => String.trim(head)
        },
        fields
      )

    File.write!(Path.join(dir, "mr.json"), JSON.encode!(answer))
    glab = Path.join(dir, "glab")

    File.write!(glab, """
    #!/bin/sh
    [ "$1 $2" = "mr view" ] || exit 1
    cat "#{Path.join(dir, "mr.json")}"
    """)

    File.chmod!(glab, 0o755)
    Application.put_env(:hal_c2, :glab_command, glab)
    on_exit(fn -> Application.delete_env(:hal_c2, :glab_command) end)
    %{head: head}
  end

  defp host(cwd, args) do
    {out, 0} =
      System.cmd("git", ["-c", "core.fsmonitor=false" | args], cd: cwd, stderr_to_stdout: true)

    out
  end

  # The address of a git server for the repositories in `dir`, up for the test.
  defp served(dir) do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, number} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)

    program = Path.join(String.trim(host(dir, ["--exec-path"])), "git-daemon")

    args =
      ~w(--verbose --export-all --enable=receive-pack --listen=127.0.0.1 --port=#{number}) ++
        ["--base-path=" <> dir]

    port =
      Port.open({:spawn_executable, program}, [:binary, :stderr_to_stdout, args: args, cd: dir])

    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", [to_string(pid)]) end)
    ready(port, "")
    "git://127.0.0.1:#{number}"
  end

  defp ready(port, said) do
    if not String.contains?(said, "Ready to rumble") do
      assert_receive {^port, {:data, more}}, HalC2.Test.Wait.ms()
      ready(port, said <> more)
    end
  end

  defp project(id, root) do
    {:ok, _} =
      Projects.mutate(%{"type" => "project.create", "projectId" => id, "workspaceRoot" => root})

    assert_receive {:hal_c2_shell, {:rows, _, [{^id, _}]}}, HalC2.Test.Wait.ms()
  end

  defp sandboxed(ids) do
    overrides = Map.new(ids, &{&1, %{"agentSandbox" => true}})
    HalC2.Settings.update(&Map.put(&1, "projectSettingsOverrides", overrides))
  end
end
