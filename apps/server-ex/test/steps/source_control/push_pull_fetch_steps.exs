defmodule HalC2.Steps.SourceControl.PushPullFetch do
  @moduledoc """
  Pulls and the background fetches beside them: large and slow pulls, stale ref locks,
  fetches that status does not wait out, `FETCH_HEAD`, and a pull's place in the fetch
  queue (`HalC2.Vcs.Fetches`). The Background is `PushPullAndDefaultBranch`'s.
  """

  use Cucumber.StepDefinition
  import HalC2.Test.Shell, only: [sh: 1]
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Vcs.Fetches

  defp git(context, args), do: World.git!(context.cwd, args)
  defp head(cwd), do: World.git!(cwd, ~w(rev-parse HEAD))

  defp bare_head(context, branch),
    do: World.git!(context.bare, ["rev-parse", "refs/heads/#{branch}"])

  defp change(cwd, files, message), do: World.commit!(cwd, files, message)

  # Commits a change, publishes it and forgets it locally: the branch is 1 behind.
  defp behind(context, files \\ nil) do
    n = System.unique_integer([:positive])

    change(
      context.cwd,
      files || %{"src/upstream#{n}.ts" => "export const n = #{n}\n"},
      "Upstream #{n}"
    )

    git(context, ~w(push -q origin HEAD))
    git(context, ~w(reset -q --hard HEAD~1))
    context
  end

  defp pull(context) do
    {reply, context} = World.call(context, "vcs.pull", %{"cwd" => context.cwd})
    Map.put(context, :reply, reply)
  end

  defp auto_pull_on(context) do
    id = World.project(context, "shop").id

    World.put_settings(context, %{
      "projectSettingsOverrides" => %{id => %{"defaultAutoPull" => true}}
    })
  end

  # --- holding git ----------------------------------------------------------------------

  # Git as the MC runs it, except that a `fetch` in a checkout holding the fifo
  # `.git/hal-c2-hold-fetch` waits for a line written to it; fetches let through and
  # pulls are logged to `.git/hal-c2-git.log` in the order they ran.
  defp holding_git(context) do
    script = Path.join(Mc.tmp_dir(context.mc, "git"), "git")

    File.write!(script, """
    #!/bin/sh
    for arg; do
      case "$arg" in
        fetch)
          if [ -p .git/hal-c2-hold-fetch ]; then
            read _ < .git/hal-c2-hold-fetch
            echo "fetch released" >> .git/hal-c2-git.log
          fi
          break ;;
        pull)
          [ -d .git ] && echo pull >> .git/hal-c2-git.log
          break ;;
      esac
    done
    exec #{sh(System.find_executable("git"))} "$@"
    """)

    File.chmod!(script, 0o755)
    World.put_app_env(:git_command, script)
    Mc.ensure(HalC2.Vcs.Fetches)
    context
  end

  defp hold(fifo), do: {_, 0} = System.cmd("mkfifo", [fifo])

  # Lets the one git waiting on `fifo` go on, and the next ones through unheld.
  defp let_go(fifo) do
    {_, 0} = System.cmd("sh", ["-c", ~S(echo go > "$1" && rm -f "$1"), "sh", fifo])
    :ok
  end

  defp hold_fetch(cwd), do: hold(Path.join(cwd, ".git/hal-c2-hold-fetch"))
  defp let_fetch_go(cwd), do: let_go(Path.join(cwd, ".git/hal-c2-hold-fetch"))

  defp phase(cwd), do: Fetches.phases()[Fetches.key(cwd, "origin")]

  # Another repository with a remote of its own to fetch.
  defp other_repository(context, name) do
    dir = Mc.tmp_dir(context.mc, name)
    World.git!(dir, ["clone", "-q", context.bare, "."])
    dir
  end

  # --- a large fast-forward -------------------------------------------------------------

  @files 13_000

  # One commit of 13,000 files with long paths, written straight into the remote: its
  # `--stat --summary` (what `git pull` prints) runs past 1.5 MB.
  defp large_commit(context, ref, parent) do
    dir = String.duplicate("generated/catalogue/", 4)

    stream = [
      "blob\nmark :1\ndata 2\nx\n\n",
      "commit #{ref}\ncommitter Test <test@example.com> 1700000000 +0000\n",
      "data 12\n13,000 files\n",
      "from #{parent}\n",
      for(i <- 1..@files, do: "M 100644 :1 src/#{dir}product-listing-#{i}.ts\n"),
      "\n"
    ]

    file = Path.join(Mc.tmp_dir(context.mc, "fast-import"), "stream")
    File.write!(file, stream)

    {_, 0} =
      System.cmd("sh", ["-c", ~S(git fast-import --quiet < "$1"), "sh", file], cd: context.bare)

    bare_head(context, String.replace_prefix(ref, "refs/heads/", ""))
  end

  step "{string} is 13,000 files behind its upstream and git prints 1.5 MB while pulling",
       %{args: [name]} = context do
    old = head(context.cwd)
    large = large_commit(context, "refs/heads/#{name}", old)
    World.git!(context.bare, ["update-ref", "refs/heads/main", large])

    printed = World.git!(context.bare, ["diff", "--stat", "--summary", old, large])
    assert byte_size(printed) > 1_500_000

    git(context, ~w(fetch -q origin))
    git(context, ["branch", "-q", name, old])
    git(context, ["branch", "-q", "--set-upstream-to=origin/#{name}", name])
    Map.merge(context, %{branch: name, large: large, old: old})
  end

  step "the user pulls, or the MC pulls it automatically", context do
    # The MC's boot pull of the default branch, then the user's pull of the branch.
    context = context |> auto_pull_on() |> World.capture_log()
    assert git(context, ~w(branch --show-current)) == "main"
    :ok = HalC2.Projects.auto_pull()
    automatic = head(context.cwd)

    git(context, ["checkout", "-q", context.branch])
    context |> pull() |> Map.put(:automatic, automatic)
  end

  step "the pull is reported as done and the branch is at its upstream", context do
    refute World.logged(context) =~ "automatic pull"
    assert context.automatic == context.large

    assert {:ok, %{"status" => "pulled", "refName" => name}} = context.reply
    assert name == context.branch
    assert head(context.cwd) == context.large
    assert git(context, ["rev-parse", "origin/#{name}"]) == context.large
    context
  end

  step "pulling again reports it is already up to date", context do
    context = pull(context)
    assert {:ok, %{"status" => "skipped_up_to_date"}} = context.reply
    context
  end

  # --- a stale lock ---------------------------------------------------------------------

  step "the remote-tracking ref of another branch is locked by a git process that is gone",
       context do
    git(context, ~w(checkout -q -b feature/tax))
    git(context, ~w(push -q -u origin HEAD))
    git(context, ~w(push -q origin HEAD:refs/heads/feature/other))
    git(context, ~w(fetch -q origin))
    context = behind(context)

    # The other branch moved on, and its remote-tracking ref's lock outlived its git.
    World.git!(context.bare, [
      "update-ref",
      "refs/heads/feature/other",
      bare_head(context, "feature/tax")
    ])

    lock = Path.join(context.cwd, ".git/refs/remotes/origin/feature/other.lock")
    File.mkdir_p!(Path.dirname(lock))
    File.write!(lock, "")

    # Fetching everything fails on it, as the pull's own fetch would.
    assert {_, status} =
             System.cmd("git", ~w(fetch -q origin), cd: context.cwd, stderr_to_stdout: true)

    assert status != 0

    Map.put(context, :pushed, bare_head(context, "feature/tax"))
  end

  step "the user pulls {string}", %{args: [name]} = context do
    assert git(context, ~w(branch --show-current)) == name
    pull(context)
  end

  step "{string} is brought up to date with its upstream", %{args: [_name]} = context do
    assert head(context.cwd) == context.pushed
    context
  end

  step "the pull is not reported as failed", context do
    assert {:ok, %{"status" => "pulled", "refName" => "feature/tax"}} = context.reply
    context
  end

  # --- status beside a running fetch ----------------------------------------------------

  step "a background fetch of the checkout is still running", context do
    context = holding_git(context)
    hold_fetch(context.cwd)
    :ok = Fetches.enqueue(context.cwd, "origin")
    assert phase(context.cwd) == :running
    context
  end

  step "a client asks for the branch status", context do
    started = System.monotonic_time(:millisecond)
    {reply, context} = World.call(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    Map.merge(context, %{reply: reply, took: System.monotonic_time(:millisecond) - started})
  end

  step "the status is answered within 5 seconds", context do
    assert {:ok, %{"isRepo" => true, "hasUpstream" => true}} = context.reply
    assert context.took < 5_000, "the status took #{context.took} ms"
    context
  end

  step "the fetch goes on", context do
    assert phase(context.cwd) == :running
    fetched = Task.async(fn -> Fetches.fetch(context.cwd, "origin", :infinity) end)
    let_fetch_go(context.cwd)
    assert Task.await(fetched, 60_000) == :ok
    assert File.read!(Path.join(context.cwd, ".git/hal-c2-git.log")) == "fetch released\n"
    context
  end

  # --- slow checkout filters ------------------------------------------------------------

  # A smudge filter, as Git LFS's, that waits on a fifo while it is there.
  step "a repository uses slow checkout filters such as Git LFS that take longer than 30 seconds",
       context do
    fifo = Path.join(context.cwd, ".git/hal-c2-hold-smudge")

    change(
      context.cwd,
      %{".gitattributes" => "*.bin filter=slow\n", "asset.bin" => "1\n"},
      "Assets"
    )

    git(context, ~w(push -q origin HEAD))

    git(context, [
      "config",
      "filter.slow.smudge",
      ~s(f="#{fifo}"; [ -p "$f" ] && read _ < "$f"; cat)
    ])

    git(context, ["config", "filter.slow.clean", "cat"])

    context
    |> behind(%{"asset.bin" => "2\n"})
    |> auto_pull_on()
    |> Map.put(:smudge, fifo)
  end

  # Runs `fun` in a task while the filter holds the checkout, and returns the options
  # the git command (`first`) was run with, once it is let go and has finished.
  defp held(context, first, fun) do
    hold(context.smudge)
    :erlang.trace_pattern({HalC2.Git, :run, 3}, true, [:local])
    :erlang.trace(:new_processes, true, [:call])
    task = Task.async(fun)
    :erlang.trace(:new_processes, false, [:call])

    opts =
      receive do
        {:trace, pid, :call, {HalC2.Git, :run, [_, [^first | _], opts]}} when pid == task.pid ->
          opts
      after
        60_000 -> flunk("git #{first} never ran")
      end

    let_go(context.smudge)
    result = Task.await(task, 120_000)
    :erlang.trace_pattern({HalC2.Git, :run, 3}, false, [:local])
    flush_traces()
    {opts, result}
  end

  defp flush_traces do
    receive do
      {:trace, _, _, _} -> flush_traces()
    after
      0 -> :ok
    end
  end

  step "the MC runs an automatic pull or refreshes a pull request branch", context do
    {pull, :ok} = held(context, "pull", &HalC2.Projects.auto_pull/0)
    assert head(context.cwd) == bare_head(context, "main")

    context = behind(context, %{"asset.bin" => "3\n"})
    target = bare_head(context, "main")
    git(context, ~w(fetch -q origin))

    {merge, refreshed} =
      held(context, "merge", fn ->
        HalC2.PullRequests.Checkout.refresh(context.cwd, target, nil)
      end)

    assert refreshed
    assert head(context.cwd) == target
    Map.put(context, :git_opts, %{pull: pull, merge: merge})
  end

  step "the Git command is allowed to finish instead of being aborted at 30 seconds", context do
    # A pull has a checkout's minutes, so a hung one still ends; the refresh has no limit.
    assert context.git_opts.pull[:timeout] == HalC2.Vcs.worktree_timeout()
    assert HalC2.Vcs.worktree_timeout() >= 300_000
    assert context.git_opts.merge[:timeout] in [nil, :infinity]
    assert File.read!(Path.join(context.cwd, "asset.bin")) == "3\n"
    context
  end

  # --- FETCH_HEAD -----------------------------------------------------------------------

  step "a thread is open in a repository where the user runs {string}", %{args: [_]} = context do
    context = behind(context)
    git(context, ~w(fetch -q origin))
    fetch_head = Path.join(context.cwd, ".git/FETCH_HEAD")
    File.write!(fetch_head, File.read!(fetch_head) <> "# the user's own fetch\n")
    Map.put(context, :fetch_head, File.read!(fetch_head))
  end

  step "the MC performs a background fetch to refresh upstream branch counts", context do
    assert %{"hasUpstream" => true} = HalC2.Vcs.remote_status(context.cwd, fetch: true)
    context
  end

  step "the fetch does not overwrite {string}", %{args: [path]} = context do
    assert File.read!(Path.join(context.cwd, path)) == context.fetch_head
    context
  end

  step "a concurrent {string} in the checkout is not disrupted",
       %{args: ["git pull"]} = context do
    git(context, ~w(pull -q --ff-only))
    assert head(context.cwd) == bare_head(context, "main")
    context
  end

  # --- the default branch of a sole remote ----------------------------------------------

  step "a repository has a single remote named {string} whose default branch is {string}",
       %{args: [remote, branch]} = context do
    git(context, ["remote", "rename", "origin", remote])
    git(context, ["checkout", "-q", "-b", branch])
    git(context, ["push", "-q", "-u", remote, branch])
    World.git!(context.bare, ["symbolic-ref", "HEAD", "refs/heads/#{branch}"])
    git(context, ["remote", "set-head", remote, "--auto"])
    git(context, ~w(checkout -q main))
    assert git(context, ["remote"]) == remote
    context
  end

  step "the MC reads git status for the repository", context do
    {reply, context} = World.call(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    Map.put(context, :reply, reply)
  end

  step "the default branch is detected as {string} from {string} rather than guessing {string} or {string}",
       %{args: [branch, _remote, _main, _master]} = context do
    assert {:ok, %{"defaultRefName" => ^branch, "isDefaultRef" => false}} = context.reply
    context
  end

  # --- a pull's place in the fetch queue ------------------------------------------------

  step "several repositories have background status fetches queued ahead of the active repository",
       context do
    World.put_app_env(:vcs_fetch_slots, 1)
    context = holding_git(context)
    [first, second] = for name <- ~w(catalog billing), do: other_repository(context, name)

    hold_fetch(first)
    :ok = Fetches.enqueue(first, "origin")
    :ok = Fetches.enqueue(second, "origin")
    context = behind(context)
    :ok = Fetches.enqueue(context.cwd, "origin")

    assert {phase(first), phase(second), phase(context.cwd)} == {:running, :queued, :queued}
    Map.put(context, :others, [first, second])
  end

  step "the user triggers Pull on the active repository", context do
    pull(context)
  end

  step "Pull claims its queued background fetch and starts immediately while still waiting if a fetch for the same repository is already running",
       context do
    [first, second] = context.others

    # The pull ran while the other repositories' fetches held the only slot, and did
    # the work of its own queued fetch.
    assert {:ok, %{"status" => "pulled"}} = context.reply
    assert head(context.cwd) == bare_head(context, "main")
    assert {phase(first), phase(second), phase(context.cwd)} == {:running, :queued, nil}

    let_fetch_go(first)
    for dir <- [first, second], do: assert(Fetches.fetch(dir, "origin", :infinity) == :ok)

    # A fetch of its repository already running holds the pull until it ends.
    context = behind(context)
    log = Path.join(context.cwd, ".git/hal-c2-git.log")
    File.write!(log, "")
    hold_fetch(context.cwd)
    :ok = Fetches.enqueue(context.cwd, "origin")
    assert phase(context.cwd) == :running

    server = Process.whereis(Fetches)
    :erlang.trace(server, true, [:receive])
    pull = Task.async(fn -> HalC2.Vcs.pull(%{"cwd" => context.cwd}) end)

    receive do
      {:trace, ^server, :receive, {:"$gen_call", _, {:claim, _, _}}} -> :ok
    after
      60_000 -> flunk("the pull never asked for its fetch")
    end

    :erlang.trace(server, false, [:receive])
    assert phase(context.cwd) == :running
    assert File.read!(log) == ""

    let_fetch_go(context.cwd)
    assert {:ok, %{"status" => "pulled"}} = Task.await(pull, 60_000)
    assert File.read!(log) == "fetch released\npull\n"
    context
  end
end
