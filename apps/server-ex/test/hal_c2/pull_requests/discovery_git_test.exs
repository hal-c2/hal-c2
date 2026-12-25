defmodule HalC2.PullRequests.DiscoveryGitTest do
  @moduledoc """
  The git commands `HalC2.PullRequests.Discovery` runs a sweep, for a thread in a worktree
  of its own whose pull request is finished (hal-c2#4023).
  """
  # Not async: the counted git is the app's `:git_command` for the whole node.
  use ExUnit.Case, async: false

  alias HalC2.Orchestration
  alias HalC2.Projection.PullRequests, as: Links
  alias HalC2.PullRequests.{Branches, Discovery}

  @moduletag :tmp_dir
  @fake_gh Path.expand("../../support/fake_gh.py", __DIR__)
  @url "https://github.com/acme/widgets/pull/"

  # Reftables came with git 2.45.
  @reftable with {out, 0} <- System.cmd("git", ["version"]),
                 [version] <- Regex.run(~r/\d+\.\d+/, out),
                 do: Version.match?(version <> ".0", ">= 2.45.0"),
                 else: (_ -> false)

  setup %{tmp_dir: dir} = context do
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, 1_000_000)
    counted = Path.join(dir, "counted-git")

    # Logs the command. A file beside the log names those that fail, another holds what git
    # answers for HEAD's reflog whatever the repository's files say, and a third is a script
    # to run once git has listed its configuration.
    File.write!(counted, """
    #!/bin/sh
    dir=$(dirname "$0")
    printf '%s\\n' "$*" >> "$dir/git.log"
    if [ -s "$dir/git-fails" ] && printf '%s' "$*" | grep -qF -f "$dir/git-fails"; then
      exit 1
    fi
    case "$*" in *"reflog show"*) [ -s "$dir/git-reflog" ] && exec cat "$dir/git-reflog" ;; esac
    case "$*" in *--list*)
      if [ -s "$dir/git-listed" ]; then
        '#{System.find_executable("git")}' "$@"
        mv "$dir/git-listed" "$dir/git-listed-ran"
        exec sh "$dir/git-listed-ran"
      fi ;;
    esac
    exec '#{System.find_executable("git")}' "$@"
    """)

    File.chmod!(counted, 0o755)

    # What finds its Python may need this machine's home, which a test takes from git.
    gh = Path.join(dir, "gh")
    File.write!(gh, "#!/bin/sh\nHOME='#{System.get_env("HOME")}' exec '#{@fake_gh}' \"$@\"\n")
    File.chmod!(gh, 0o755)

    put_env(:home, dir)
    put_env(:gh_command, gh)
    put_env(:git_command, counted)
    put_env(:github_clock, fn -> :atomics.get(clock, 1) end)
    put_system_env("FAKE_GH_RULES", Path.join(dir, "rules.json"))
    put_system_env("FAKE_GH_LOG", Path.join(dir, "gh.log"))

    # The user's configuration as the counted git sees it, not there until a test writes it.
    user = Path.join(dir, "gitconfig")
    put_system_env("GIT_CONFIG_GLOBAL", user)
    put_system_env("GIT_CONFIG_SYSTEM", "/dev/null")

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    :ok = HalC2.Shell.subscribe(self())

    root = Path.join(dir, "p1")
    File.mkdir_p!(root)
    git!(root, ~w(init -q -b main) ++ List.wrap(context[:init]))
    git!(root, ~w(config user.name t))
    git!(root, ~w(config user.email t@t))
    if context[:reflogs] == false, do: git!(root, ~w(config core.logAllRefUpdates false))
    git!(root, ~w(remote add origin https://github.com/acme/widgets.git))
    git!(root, ~w(commit -q --allow-empty -m init))

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "title" => "p1",
        "workspaceRoot" => root
      })

    await_row("p1", & &1)
    ctx = %{dir: dir, root: root, clock: clock, user: user}
    answers!(ctx)
    ctx
  end

  for {state, at} <- [{"MERGED", "mergedAt"}, {"CLOSED", "closedAt"}] do
    test "a sweep in which nothing changed runs no git for a thread whose pull request is #{state}",
         ctx do
      worktree = worktree!(ctx, "feature")

      # #8 is someone else's: an open pull request to compare the worktree's commit with.
      answers!(ctx,
        open: [open_pull(8, "other", "a")],
        feature: finished(5, unquote(state), unquote(at))
      )

      own = thread!("t-own", %{"branch" => "feature", "worktreePath" => worktree})
      folder = thread!("t-folder", %{"branch" => "feature"})
      start_discovery()

      assert git_of(ctx, &sweep/1) == []
      assert git_of(ctx, &sweep/1) == []
      for id <- [own, folder], do: assert(linked(id) == [5])
    end
  end

  # More open pull requests than one read takes in: the branch is asked about every sweep.
  test "a sweep of a repository with too many open pull requests to read runs no git either",
       ctx do
    worktree = worktree!(ctx, "feature")
    answers!(ctx, feature: finished(5))
    shown = thread!("t-shown", %{"branch" => "feature", "worktreePath" => worktree})
    truncated = fn _, _, _ -> {:ok, %{pulls: [open_read(8, "a")], complete: false}} end
    start_discovery(fetch_open: truncated)
    assert linked(shown) == [5]

    # Its pull request finished before this one was made, so whether HAL-C2 checked it out
    # onto the branch is looked up.
    answers!(ctx, feature: %{finished(5) | "mergedAt" => "2001-01-01T00:00:00Z"})
    later = thread!("t-later", %{"branch" => "feature", "worktreePath" => worktree})
    start_discovery(fetch_open: truncated)
    assert linked(later) == []
    assert linked(shown) == [5]

    # Within the time the branch's own answer is held.
    asks = asks(ctx)
    assert git_of(ctx, fn _ -> :ok = Discovery.sweep() end) == []
    assert git_of(ctx, fn _ -> :ok = Discovery.sweep() end) == []
    assert asks(ctx) == asks
  end

  # A deletion that stopped halfway leaves one.
  test "a thread whose project is gone does not keep the others from being swept", ctx do
    worktree = worktree!(ctx, "feature")
    answers!(ctx, feature: finished(5))
    lost = thread!("t-a-lost", %{"projectId" => "gone", "branch" => "feature"})
    id = thread!("t-found", %{"branch" => "feature", "worktreePath" => worktree})
    start_discovery()
    assert linked(id) == [5]
    assert linked(lost) == []
  end

  test "a second pull request from the same branch is linked at the next sweep", ctx do
    {id, _worktree} = finished_thread!(ctx)
    sweep(ctx)

    answers!(ctx, open: [open_pull(6, "feature", "a")], feature: finished(5))
    sweep(ctx)
    assert linked(id) == [6]
  end

  # How each repository keeps HEAD and its reflog, and what tells that they changed.
  for {name, tags} <- [
        {"a worktree's files", []},
        {"a worktree's reftable", [init: "--ref-format=reftable", skip: not @reftable]}
      ] do
    describe name do
      for {tag, value} <- tags, do: @describetag([{tag, value}])

      test "tell a commit made since the last sweep, pushed under another name", ctx do
        {id, worktree} = finished_thread!(ctx)
        first = head(worktree)

        # A commit already looked at.
        answers!(ctx, open: [open_pull(8, "other", "a")], feature: finished(5))
        sweep(ctx)
        assert git_of(ctx, &sweep/1) == []
        answers!(ctx, open: [open_pull(6, "fix/x", first)], feature: finished(5))
        assert git_of(ctx, &sweep/1) == []
        assert linked(id) == [5, 6]

        # One made after.
        second = commit!(worktree)
        pulls = [open_pull(6, "fix/x", first), open_pull(7, "fix/y", second)]
        answers!(ctx, open: pulls, feature: finished(5))
        git = git_of(ctx, &sweep/1)

        # A reftable holds the default branch as well, so that is asked for too.
        assert [_reflog] =
                 if(ctx[:init], do: Enum.reject(git, &(&1 =~ "symbolic-ref")), else: git)

        assert linked(id) == [5, 6, 7]
        assert git_of(ctx, &sweep/1) == []
      end

      test "tell a switch to another branch and back", ctx do
        {id, worktree} = finished_thread!(ctx)
        first = head(worktree)
        git!(worktree, ~w(switch -q -c elsewhere))
        second = commit!(worktree)

        # HEAD is the second commit, so the first one's pull request waits.
        first_pull = open_pull(6, "fix/x", first)
        answers!(ctx, open: [first_pull], feature: finished(5))
        sweep(ctx)
        assert linked(id) == [5]
        assert git_of(ctx, &sweep/1) == []

        git!(worktree, ~w(switch -q feature))
        sweep(ctx)
        assert linked(id) == [5, 6]

        git!(worktree, ~w(switch -q --detach elsewhere))
        answers!(ctx, open: [first_pull, open_pull(7, "fix/y", second)], feature: finished(5))
        sweep(ctx)
        assert linked(id) == [5, 6, 7]
      end
    end
  end

  @tag reflogs: false
  test "a repository without reflogs is not asked again until it keeps one", ctx do
    {id, worktree} = finished_thread!(ctx)
    answers!(ctx, open: [open_pull(6, "fix/x", head(worktree))], feature: finished(5))
    sweep(ctx)
    assert git_of(ctx, &sweep/1) == []

    # Without one, a commit made here cannot be told from one the worktree moved onto.
    commit = commit!(worktree)
    answers!(ctx, open: [open_pull(6, "fix/x", commit)], feature: finished(5))
    assert git_of(ctx, &sweep/1) == []
    assert linked(id) == [5]

    git!(worktree, ~w(config core.logAllRefUpdates true))
    commit = commit!(worktree)
    answers!(ctx, open: [open_pull(6, "fix/x", commit)], feature: finished(5))
    sweep(ctx)
    assert linked(id) == [5, 6]
  end

  test "git is asked about a worktree whose files cannot be read, every sweep", ctx do
    {id, worktree} = finished_thread!(ctx)
    first = head(worktree)
    second = String.reverse(first)

    # A folder in its place reads for nobody, whoever runs the tests.
    file = worktree |> HalC2.AgentSessions.git_dir() |> Path.join("HEAD")
    File.rm!(file)
    File.mkdir!(file)

    answers!(ctx,
      open: [open_pull(6, "fix/x", first), open_pull(7, "fix/y", second)],
      feature: finished(5)
    )

    for {sha, linked} <- [{first, [5, 6]}, {second, [5, 6, 7]}] do
      File.write!(Path.join(ctx.dir, "git-reflog"), "#{sha} commit: x\n")
      assert ["reflog show" <> _] = git_of(ctx, &sweep/1)
      assert linked(id) == linked
    end
  end

  test "a read of the worktree's commit that failed is made again at the next sweep", ctx do
    {id, worktree} = finished_thread!(ctx)
    answers!(ctx, open: [open_pull(6, "fix/x", head(worktree))], feature: finished(5))

    fail_git!(ctx, "reflog show")
    sweep(ctx)
    assert linked(id) == [5]

    fail_git!(ctx, nil)
    sweep(ctx)
    assert linked(id) == [5, 6]
  end

  # Without the list of its configuration git still says which remote it is.
  for {command, linked} <- [{"remote get-url", []}, {"--list", [5]}] do
    test "a sweep whose git #{command} failed asks for the remote again", ctx do
      worktree = worktree!(ctx, "feature")
      answers!(ctx, feature: finished(5))
      id = thread!("t-failed", %{"branch" => "feature", "worktreePath" => worktree})

      fail_git!(ctx, unquote(command))
      start_discovery()
      assert linked(id) == unquote(linked)
      assert Enum.any?(git_of(ctx, &sweep/1), &String.starts_with?(&1, "remote"))

      fail_git!(ctx, nil)
      sweep(ctx)
      assert linked(id) == [5]
      assert git_of(ctx, &sweep/1) == []
    end
  end

  test "a remote that changed is noticed at the next sweep", ctx do
    finished_thread!(ctx)

    for repository <- ["gadgets", "widgets"] do
      git!(ctx.root, ~w(remote set-url origin https://github.com/acme/#{repository}.git))
      assert swept_repository(ctx) == repository
    end
  end

  # Git names no file it read nothing in, so neither is among those it lists.
  for {kind, text} <- [{"an empty", ""}, {"an absent", nil}] do
    test "a rule written to #{kind} included file is noticed at the next sweep", ctx do
      finished_thread!(ctx)
      included = Path.join(ctx.dir, "included")
      if unquote(text), do: File.write!(included, unquote(text))
      git!(ctx.root, ["config", "include.path", included])
      assert swept_repository(ctx) == "widgets"

      for repository <- ["gadgets", "gizmos"] do
        File.write!(included, instead(repository))
        assert swept_repository(ctx) == repository
      end

      File.rm!(included)
      assert swept_repository(ctx) == "widgets"
    end
  end

  test "an included file is found where git finds it", ctx do
    finished_thread!(ctx)
    put_system_env("HOME", ctx.dir)

    # From the folder of the file that names it, whatever names that one.
    git!(ctx.root, ~w(config include.path sub/first))
    File.mkdir_p!(Path.join(ctx.root, ".git/sub"))
    File.write!(Path.join(ctx.root, ".git/sub/first"), "[include]\n\tpath = ../second\n")
    assert swept_repository(ctx) == "widgets"
    File.write!(Path.join(ctx.root, ".git/second"), instead("gadgets"))
    assert swept_repository(ctx) == "gadgets"

    # From the home folder.
    File.write!(Path.join(ctx.root, ".git/second"), "[include]\n\tpath = ~/third\n")
    assert swept_repository(ctx) == "widgets"
    File.write!(Path.join(ctx.dir, "third"), instead("gizmos"))
    assert swept_repository(ctx) == "gizmos"
  end

  for {file, unset} <- [
        {"gitconfig", []},
        {".gitconfig", ["GIT_CONFIG_GLOBAL", "XDG_CONFIG_HOME"]},
        {".config/git/config", ["GIT_CONFIG_GLOBAL", "XDG_CONFIG_HOME"]}
      ] do
    test "the user's first setting in #{file} is noticed at the next sweep", ctx do
      put_system_env("HOME", ctx.dir)
      for name <- unquote(unset), do: put_system_env(name, nil)
      finished_thread!(ctx)
      assert swept_repository(ctx) == "widgets"

      file = Path.join(ctx.dir, unquote(file))
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, instead("gadgets"))
      assert swept_repository(ctx) == "gadgets"
    end
  end

  # What it includes rests on the branch, which no configuration file tells.
  test "a remote under a condition is asked for every sweep, and no more than that", ctx do
    finished_thread!(ctx)
    included = Path.join(ctx.dir, "included")
    File.write!(included, instead("gadgets"))
    git!(ctx.root, ["config", "includeIf.onbranch:side.path", included])

    asked = ["remote", "remote get-url -- origin"]
    assert swept_repository(ctx, asked) == "widgets"
    git!(ctx.root, ~w(switch -q -c side))
    assert swept_repository(ctx, asked) == "gadgets"
    git!(ctx.root, ~w(switch -q main))
    assert swept_repository(ctx, asked) == "widgets"

    git!(ctx.root, ~w(config --unset includeIf.onbranch:side.path))
    assert swept_repository(ctx) == "widgets"
  end

  test "a file included while the configuration is read is not missed", ctx do
    included = Path.join(ctx.dir, "included")

    File.write!(Path.join(ctx.dir, "git-listed"), """
    printf '[include]\\n\\tpath = %s\\n' '#{included}' >> '#{ctx.root}/.git/config'
    """)

    finished_thread!(ctx)
    assert File.exists?(Path.join(ctx.dir, "git-listed-ran"))
    assert File.read!(Path.join(ctx.root, ".git/config")) =~ included

    File.write!(included, instead("gadgets"))
    assert swept_repository(ctx) == "gadgets"
  end

  for {name, complete?} <- [{"", true}, {" with too many open pull requests to read", false}] do
    test "a finished pull request is decided on again once the default branch changes, " <>
           "in a repository#{name}",
         ctx do
      {id, _worktree} = finished_thread!(ctx)
      open = fn _, _, _ -> {:ok, %{pulls: [], complete: unquote(complete?)}} end
      start_discovery(fetch_open: open)

      default =
        &git!(ctx.root, ~w(symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/#{&1}))

      # A pull request from the default branch is no thread's.
      for {branch, linked} <- [{"main", [5]}, {"feature", []}, {"main", [5]}] do
        default.(branch)
        sweep(ctx)
        assert linked(id) == linked
        assert git_of(ctx, &sweep/1) == []
      end
    end
  end

  for {change, command} <- [
        {"settled", %{"type" => "thread.settle"}},
        {"archived", %{"type" => "thread.archive"}},
        {"deleted", %{"type" => "thread.delete"}}
      ] do
    test "what git said of a thread's worktree goes once it is #{change}", ctx do
      {id, worktree} = finished_thread!(ctx)
      answers!(ctx, open: [open_pull(8, "other", "a")], feature: finished(5))
      other = worktree!(ctx, "elsewhere")
      thread!("t-other", %{"branch" => "elsewhere", "worktreePath" => other})

      sweep(ctx)
      kept = [{:head, worktree}, {:head, other}, {:remote, ctx.root}]
      assert Enum.sort(reads()) == Enum.sort(kept)

      {:ok, _} = Orchestration.dispatch(Map.put(unquote(Macro.escape(command)), "threadId", id))
      sweep(ctx)
      assert Enum.sort(reads()) == [{:head, other}, {:remote, ctx.root}]
    end
  end

  # A release upgrade takes the running process through `code_change/3`.
  test "a discovery upgraded from before it kept what git said sweeps as before", ctx do
    {id, worktree} = finished_thread!(ctx)

    :ok = :sys.suspend(Discovery)

    # It also remembered what a thread was asked with alone, without the answer.
    :sys.replace_state(Discovery, fn state ->
      asked = Map.new(state.asked, fn {id, asked} -> {id, elem(asked, 0)} end)
      state |> Map.delete(:reads) |> Map.put(:asked, asked)
    end)

    :ok = :sys.change_code(Discovery, Discovery, nil, nil)
    :ok = :sys.resume(Discovery)

    answers!(ctx, open: [open_pull(6, "fix/x", head(worktree))], feature: finished(5))
    sweep(ctx)
    assert linked(id) == [5, 6]
    assert git_of(ctx, &sweep/1) == []
  end

  # --- helpers -------------------------------------------------------------------------

  # A minute passes, so the repository's open pull requests are read again, and a sweep
  # runs.
  defp sweep(ctx) do
    for {{_mc, id}, {"thread", _}} <- HalC2.Shell.query(mc: :local, kind: "thread"),
        do: :ok = HalC2.Streams.flush_shell(id)

    :atomics.add(ctx.clock, 1, 61_000)
    :ok = Discovery.sweep()
  end

  # The git commands `fun` ran.
  defp git_of(ctx, fun) do
    log = Path.join(ctx.dir, "git.log")
    File.write!(log, "")
    fun.(ctx)

    # Without the settings `HalC2.Git` puts before every command.
    for line <- log |> File.read!() |> String.split("\n", trim: true),
        do: String.replace(line, ~r/^(-c \S+ )+/, "")
  end

  # The repository whose open pull requests a sweep read, and that one more with nothing
  # changed runs only the `git` commands.
  defp swept_repository(ctx, git \\ []) do
    sweep(ctx)
    repository = List.last(listed(ctx))
    assert git_of(ctx, &sweep/1) == git
    assert List.last(listed(ctx)) == repository
    repository
  end

  # Settings that have git read the project's remote as another repository's.
  defp instead(repository),
    do: """
    [url "https://github.com/acme/#{repository}"]
    \tinsteadOf = https://github.com/acme/widgets
    """

  # Has git fail each command holding `text`, or none.
  defp fail_git!(ctx, text), do: File.write!(Path.join(ctx.dir, "git-fails"), text || "")

  # A thread in a worktree of its own, with a commit, whose pull request #5 merged.
  defp finished_thread!(ctx) do
    worktree = worktree!(ctx, "feature")
    answers!(ctx, feature: finished(5))
    id = thread!("t-finished", %{"branch" => "feature", "worktreePath" => worktree})
    start_discovery()
    assert linked(id) == [5]
    {id, worktree}
  end

  # The pull requests of a thread: its branch's, and those linked by its commit.
  defp linked(id) do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
    thread = HalC2.StreamState.get(state, "thread")[id]
    for pr <- [thread["branchPullRequest"] | Links.of(thread)], pr != nil, do: pr["number"]
  end

  # What discovery keeps of git's answers.
  defp reads, do: Map.keys(:sys.get_state(Discovery).reads)

  defp asks(ctx), do: Enum.count(gh_calls(ctx), &(Enum.take(&1["args"], 2) == ["pr", "list"]))

  # The repositories whose open pull requests were read, in order.
  defp listed(ctx) do
    for call <- gh_calls(ctx),
        call["stdin"] =~ "PullRequestListOpen",
        do: JSON.decode!(call["stdin"])["variables"]["name"]
  end

  defp gh_calls(ctx) do
    ctx.dir
    |> Path.join("gh.log")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
  end

  # Discovery with nothing remembered, once swept.
  defp start_discovery(branches \\ []) do
    for child <- [Discovery, Branches], do: stop_supervised(child)
    start_supervised!({Branches, branches})
    start_supervised!({Discovery, interval: nil})
    :ok = Discovery.sweep()
  end

  # A worktree on `branch` with a commit of its own.
  defp worktree!(ctx, branch) do
    worktree = Path.join(ctx.dir, "wt-#{branch}")
    git!(ctx.root, ["worktree", "add", "-q", "-b", branch, worktree])
    commit!(worktree)
    worktree
  end

  defp commit!(worktree) do
    git!(worktree, ~w(commit -q --allow-empty -m #{System.unique_integer([:positive])}))
    head(worktree)
  end

  defp head(worktree), do: worktree |> git!(~w(rev-parse HEAD)) |> String.trim()

  # A fixture's git, run apart from the counted one, from this machine's git settings and
  # from a repository the tests run in (a hook's `GIT_DIR`).
  defp git!(cwd, args) do
    {out, 0} =
      System.cmd("git", args,
        cd: cwd,
        env: HalC2.Subprocess.Env.overlay([{"GIT_CONFIG_GLOBAL", "/dev/null"}]),
        stderr_to_stdout: true
      )

    out
  end

  # What GitHub says: the repository's `open:` pull requests, and the newest one of the
  # branch `feature:`.
  defp answers!(ctx, answers \\ []) do
    File.write!(
      Path.join(ctx.dir, "rules.json"),
      JSON.encode!([
        %{"repository" => "acme/widgets", "pulls" => answers[:open] || []},
        %{
          "args" => ["pr list", "--head feature"],
          "stdout" => List.wrap(answers[:feature])
        },
        %{"args" => ["pr list"], "stdout" => []}
      ])
    )
  end

  defp open_pull(number, branch, sha),
    do: %{
      "number" => number,
      "url" => "#{@url}#{number}",
      "state" => "OPEN",
      "headRefName" => branch,
      "headRefOid" => sha
    }

  # One as `HalC2.PullRequests.GitHub.open_pull_requests/3` reads it.
  defp open_read(number, sha),
    do: %{
      "number" => number,
      "url" => "#{@url}#{number}",
      "state" => "open",
      "headRef" => "other",
      "headSha" => sha,
      "crossRepository" => false
    }

  defp finished(number, state \\ "MERGED", at \\ "mergedAt"),
    do: %{
      "number" => number,
      "url" => "#{@url}#{number}",
      "state" => state,
      "headRefName" => "feature",
      at => "2099-01-01T00:00:00Z"
    }

  defp thread!(id, fields) do
    {:ok, _} =
      Orchestration.dispatch(
        Map.merge(
          %{
            "type" => "thread.create",
            "threadId" => id,
            "projectId" => "p1",
            "title" => id,
            "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
          },
          fields
        )
      )

    await_row(id, & &1)
    id
  end

  # Waits on the sidebar until the stream's row satisfies `fun`.
  defp await_row(id, fun) do
    row =
      case HalC2.Shell.row(node(), id) do
        {_kind, row} -> row
        nil -> nil
      end

    if row && fun.(row) do
      row
    else
      receive do
        {:hal_c2_shell, {:rows, _, _rows}} -> await_row(id, fun)
      after
        30_000 -> flunk("#{id}'s row never changed as expected")
      end
    end
  end

  # Sets the variable, or unsets it with nil, until the test ends.
  defp put_system_env(name, value) do
    previous = System.get_env(name)
    System.put_env([{name, value}])
    on_exit(fn -> System.put_env([{name, previous}]) end)
  end

  defp put_env(key, value) do
    previous = Application.fetch_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:hal_c2, key, value)
        :error -> Application.delete_env(:hal_c2, key)
      end
    end)
  end
end
