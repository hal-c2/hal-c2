defmodule HalC2.Steps.SourceControl.StatusAndChanges do
  import HalC2.Test.Shell, only: [sh: 1]
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  defp git(context, args), do: World.git!(context.cwd, args)

  # Checks out a new `branch` the remote holds too, as a branch with a pull request on
  # the host has been pushed (`HalC2.PullRequests.Head`), without tracking it.
  # Pushed for real: a status refresh fetches, and a fetch that prunes (`fetch.prune`)
  # drops a remote-tracking ref origin does not hold.
  defp published(context, branch) do
    git(context, ["checkout", "-q", "-b", branch])
    git(context, ["push", "-q", "origin", "HEAD:refs/heads/#{branch}"])
    git(context, ["update-ref", "refs/remotes/origin/#{branch}", "HEAD"])
  end

  defp status(context) do
    assert {:ok, status} = context.reply
    status
  end

  step "a connected environment with the project {string} in a git repository",
       %{args: [title]} = context do
    Shared.thread_in_git_project(context, title)
  end

  # --- local status --------------------------------------------------------------------

  step "the user has changed {string} and added {string} on the branch {string}",
       %{args: [changed, added, branch]} = context do
    World.commit!(context.cwd, %{changed => "one\ntwo\nthree\n"}, "Add #{changed}")
    git(context, ["checkout", "-q", "-b", branch])
    File.write!(Path.join(context.cwd, changed), "one\n2\n3\nfour\n")
    File.write!(Path.join(context.cwd, added), "export const tax = 1\nexport const rate = 2\n")
    git(context, ["add", added])
    Map.put(context, :changed, %{changed => {3, 2}, added => {2, 0}})
  end

  step "the status names the branch {string}", %{args: [branch]} = context do
    assert status(context)["refName"] == branch
    context
  end

  step "it lists both files with their inserted and deleted line counts", context do
    files =
      for f <- status(context)["workingTree"]["files"],
          into: %{},
          do: {f["path"], {f["insertions"], f["deletions"]}}

    assert files == context.changed
    context
  end

  step "it says the working tree has changes", context do
    assert status(context)["hasWorkingTreeChanges"] == true
    context
  end

  step "{string} tracks {string} and is 2 commits ahead and 1 behind",
       %{args: [branch, "origin/" <> branch]} = context do
    git(context, ["checkout", "-q", "-b", branch])
    World.commit!(context.cwd, %{"upstream.ts" => "1\n"}, "Upstream work")
    git(context, ~w(push -q -u origin HEAD))
    git(context, ~w(reset -q --hard HEAD~1))
    World.commit!(context.cwd, %{"cart.ts" => "1\n"}, "Add cart")
    World.commit!(context.cwd, %{"tax.ts" => "1\n"}, "Add tax")
    context
  end

  step "the status says the branch has an upstream", context do
    assert status(context)["hasUpstream"] == true
    context
  end

  step "it reports 2 commits ahead and 1 behind", context do
    assert {status(context)["aheadCount"], status(context)["behindCount"]} == {2, 1}
    context
  end

  # --- the status stream ------------------------------------------------------------

  step "the agent's turn ends after editing a file", context do
    World.run_turn(context, context.thread_title, "write notes.md")
  end

  step "the thread's status shows the new change without the user asking for a refresh",
       context do
    {event, context} =
      World.await_vcs(context, &(&1["_tag"] == "localUpdated"), 10_000)

    assert event["local"]["hasWorkingTreeChanges"]
    assert Enum.any?(event["local"]["workingTree"]["files"], &(&1["path"] == "notes.md"))
    context
  end

  step "the user is looking at a thread in {string} with uncommitted changes",
       %{args: [title]} = context do
    root = World.project(context, title).root
    File.write!(Path.join(root, "cart.ts"), "export const cart = 1\n")
    context = World.watch_vcs(context, root)
    assert context.vcs.local["hasWorkingTreeChanges"]
    context
  end

  step "the user commits the changes", context do
    {events, context} =
      World.git_action(context, context.cwd, "commit", %{"commitMessage" => "Add the cart"})

    assert List.last(events)["kind"] == "action_finished"
    Map.put(context, :git_events, events)
  end

  step "the thread's status reports a clean working tree", context do
    {event, context} =
      World.await_vcs(
        context,
        &(&1["_tag"] == "localUpdated" and &1["local"]["hasWorkingTreeChanges"] == false)
      )

    assert event["local"]["workingTree"]["files"] == []
    context
  end

  # Git in the MC's place (`:git_command`) that, in the project's checkout, never answers
  # while `hang` exists; every read there gets half a second (`:vcs_status_limits`).
  step "git stops answering in {string}", %{args: [title]} = context do
    root = World.project(context, title).root
    dir = HalC2.Test.Mc.tmp_dir(context.mc, "hanging-git")
    script = Path.join(dir, "git")
    real = System.find_executable("git")
    checkout = HalC2.Paths.canonical(root) || root

    File.write!(script, """
    #!/bin/sh
    if [ -e #{sh(Path.join(dir, "hang"))} ] && [ "$(pwd -P)" = #{sh(checkout)} ]; then exec sleep 120; fi
    exec #{sh(real)} "$@"
    """)

    File.chmod!(script, 0o755)
    File.write!(Path.join(dir, "hang"), "")
    limits = Application.get_env(:hal_c2, :vcs_status_limits, [])
    World.put_app_env(:git_command, script)
    World.put_app_env(:vcs_status_limits, Keyword.put(limits, :timeout, 500))
    Map.merge(context, %{hanging_git: dir, status_limits: limits})
  end

  step "{string} changes in {string} and its status is read again",
       %{args: [path, title]} = context do
    root = World.project(context, title).root
    File.mkdir_p!(Path.dirname(Path.join(root, path)))
    File.write!(Path.join(root, path), "export const cart = 1\n")
    :ok = HalC2.Vcs.Watch.refresh(root)
    context
  end

  # Answered while the watcher's read waits on git, with what it held before.
  step "another client opening {string} is shown its status as it was",
       %{args: [title]} = context do
    root = World.project(context, title).root
    first = context.vcs
    second = World.watch_vcs(context, root, "second").vcs
    assert second.local == first.local
    Map.put(context, :vcs, first)
  end

  # The read's end is the receipt: it ran past its limit and published nothing.
  step "the read that did not finish leaves the status shown as it was", context do
    assert HalC2.Test.VcsWatch.settle_cwd(context.vcs.cwd).local == context.vcs.local
    context
  end

  step "git answers again and the status of {string} is read again",
       %{args: [title]} = context do
    File.rm!(Path.join(context.hanging_git, "hang"))
    Application.put_env(:hal_c2, :vcs_status_limits, context.status_limits)
    :ok = HalC2.Vcs.Watch.refresh(World.project(context, title).root)
    context
  end

  step "the thread's status shows the change to {string}", %{args: [path]} = context do
    {event, context} =
      World.await_vcs(
        context,
        &(&1["_tag"] == "localUpdated" and
            Enum.any?(&1["local"]["workingTree"]["files"], fn f -> f["path"] == path end)),
        10_000
      )

    assert event["local"]["hasWorkingTreeChanges"]
    context
  end

  # --- background fetches -----------------------------------------------------------

  defp fetch_interval(context, seconds) do
    Mc.ensure(HalC2.BackgroundPolicy)

    World.put_settings(context, %{
      "backgroundActivity" => %{
        "profile" => "custom",
        "baseProfile" => "balanced",
        "overrides" => %{"automaticGitFetchInterval" => seconds * 1_000}
      }
    })
  end

  # A client lease on the checkout's status, as `server.reportClientActivity` takes it.
  defp show(context, in_front?) do
    Mc.ensure(HalC2.BackgroundPolicy)
    context = World.watch_vcs(context, context.cwd)

    HalC2.BackgroundPolicy.report_client_activity("session", self(), %{
      "clientId" => "client-1",
      "clientKind" => "web",
      "visible" => in_front?,
      "focused" => in_front?,
      "scopes" => [%{"type" => "vcs-status", "cwd" => context.cwd}]
    })

    # Leases are cast; a call behind it sees the lease in place.
    assert HalC2.BackgroundPolicy.snapshot()["activeForegroundLeaseCount"] ==
             if(in_front?, do: 1, else: 0)

    context
  end

  defp watcher(context) do
    [{pid, _}] = Registry.lookup(HalC2.Vcs.Registry, context.cwd)
    pid
  end

  # Someone else pushes to the remote; only a fetch shows it here.
  defp upstream_moves(context) do
    other = Mc.tmp_dir(context.mc, "other")
    World.git!(other, ["clone", "-q", context.bare, "."])

    World.git!(
      other,
      ~w(-c user.email=o@example.com -c user.name=O commit -q --allow-empty -m remote)
    )

    World.git!(other, ~w(push -q origin HEAD:main))
    Map.put(context, :tracking_before, git(context, ~w(rev-parse origin/main)))
  end

  # Time passes until the watcher's armed timer fires: it is cancelled and its
  # message delivered now. Returns which message that was.
  defp elapse(context) do
    pid = watcher(context)
    {message, ref} = :sys.get_state(pid).timer
    remaining = Process.cancel_timer(ref)
    send(pid, message)
    _ = HalC2.Test.VcsWatch.settle(pid)
    {message, remaining}
  end

  step "the automatic Git fetch interval is {int} seconds", %{args: [seconds]} = context do
    fetch_interval(context, seconds)
  end

  step "a client in front is showing a thread in {string}", %{args: [title]} = context do
    assert World.project(context, title).root == context.cwd
    context = context |> shared_answers() |> show(true) |> upstream_moves()
    Map.put(context, :reply, {:ok, Map.merge(context.vcs.local, context.vcs.remote)})
  end

  step "{int} seconds pass", %{args: [seconds]} = context do
    cond do
      read = context[:skills_read_on] ->
        # A folder's skills read (providers/codex.feature, providers/opencode.feature) is
        # bounded at 20 seconds of its own; asking for the skills is what waits it out.
        {instance, root} = read
        reply = HalC2.Environment.refresh_providers(%{"cwd" => root, "instanceId" => instance})

        context
        |> Map.merge(%{reply: reply, skills_cwd: root})
        |> Map.delete(:skills_read_on)

      context[:grok_open] ->
        HalC2.Steps.Providers.GrokWork.waited(context, seconds)

      true ->
        {message, remaining} = elapse(context)
        assert message == :fetch
        assert remaining <= seconds * 1_000
        context
    end
  end

  step "the MC fetches from the remote and the ahead and behind counts are updated",
       context do
    {event, context} = World.await_vcs(context, &(&1["_tag"] == "remoteUpdated"))
    assert event["remote"]["behindCount"] == 1
    refute git(context, ~w(rev-parse origin/main)) == context.tracking_before
    context
  end

  step "a client shows a thread in {string} for several minutes", %{args: [title]} = context do
    assert World.project(context, title).root == context.cwd
    context = context |> show(true) |> upstream_moves()
    fired = for _ <- 1..6, do: elapse(context) |> elem(0)
    Map.put(context, :fired, fired)
  end

  step "the MC never fetches from the remote without being asked", context do
    assert Enum.all?(context.fired, &(&1 == :fetch_off))
    assert git(context, ~w(rev-parse origin/main)) == context.tracking_before
    context
  end

  step "no client is showing a thread in {string}", %{args: [title]} = context do
    assert World.project(context, title).root == context.cwd
    # A client has the thread open in the background: subscribed, not in front.
    context |> fetch_interval(30) |> show(false) |> upstream_moves()
  end

  step "the fetch interval elapses", context do
    {message, _} = elapse(context)
    assert message == :fetch
    context
  end

  step "the MC does not fetch {string} from the remote", %{args: [_title]} = context do
    assert git(context, ~w(rev-parse origin/main)) == context.tracking_before
    context
  end

  # --- a remote that keeps failing ------------------------------------------------------

  step "the remote of {string} cannot be reached", %{args: [title]} = context do
    assert World.project(context, title).root == context.cwd
    Mc.ensure(HalC2.Vcs.Fetches)
    clock = :atomics.new(1, signed: true)
    World.put_app_env(:vcs_clock, fn -> :atomics.get(clock, 1) end)
    git(context, ["remote", "set-url", "origin", context.bare <> "-gone"])
    context |> record_git() |> Map.put(:fetch_clock, clock)
  end

  step "a client in front keeps showing a thread in {string}", %{args: [title]} = context do
    assert World.project(context, title).root == context.cwd
    show(context, true)
  end

  step "the fetch is retried after 30 seconds, then 60 seconds, doubling up to 15 minutes",
       context do
    # The first fetch of all, then one after each wait.
    fetched_after(context, 30, [30, 30, 60, 120, 240, 480, 900, 900])
    context
  end

  step "a longer configured interval is never shortened", context do
    fetch_interval(context, 1_200)
    # The remote is past its longest wait here: it is asked when the timer fires, no
    # sooner and no later.
    fetched_after(context, 1_200, [1_200, 1_200, 1_200])
    assert {:fetch, remaining} = elapse(context)
    assert remaining > 1_100_000
    context
  end

  step "the first fetch that succeeds returns to the configured interval", context do
    fetch_interval(context, 30)
    git(context, ["remote", "set-url", "origin", context.bare])
    fetched_after(context, 30, [900, 30, 30, 30])

    # The failures before are forgotten: the next one waits as a first one does.
    git(context, ["remote", "set-url", "origin", context.bare <> "-gone"])
    fetched_after(context, 30, [30, 30, 60])
    context
  end

  # The MC fetches once after each of `waits`, in seconds, while its timer fires every
  # `interval`: at the last time it fires within the wait, not at the one before it.
  defp fetched_after(context, interval, waits) do
    for wait <- waits do
      if wait > interval, do: assert(fetched_on_tick(context, wait - interval) == 0)
      assert {wait, fetched_on_tick(context, min(wait, interval))} == {wait, 1}
    end
  end

  defp fetched_on_tick(context, seconds) do
    :atomics.add(context.fetch_clock, 1, seconds * 1_000)
    before = fetches(context)
    assert {:fetch, _remaining} = elapse(context)
    fetches(context) - before
  end

  defp fetches(context), do: Enum.count(git_calls(context), &(&1 =~ " fetch "))

  # --- counts and totals after a turn or a fetch (upstream #31342, #28600, #26125) ----------

  # A clone of the remote that commits and pushes as someone else.
  defp other_clone(context) do
    other = Mc.tmp_dir(context.mc, "other-#{System.unique_integer([:positive])}")
    World.git!(other, ["clone", "-q", context.bare, "."])
    World.git!(other, ~w(config user.email o@example.com))
    World.git!(other, ~w(config user.name O))
    other
  end

  defp commit_in(dir, count, prefix) do
    for n <- 1..count//1 do
      World.git!(dir, ["commit", "-q", "--allow-empty", "-m", "#{prefix} #{n}"])
    end
  end

  step "{string} is {int} commits ahead and {int} behind its upstream",
       %{args: [branch, ahead, behind]} = context do
    git(context, ["checkout", "-q", "-b", branch])
    git(context, ~w(push -q -u origin HEAD))
    other = other_clone(context)
    World.git!(other, ["checkout", "-q", branch])
    commit_in(other, behind, "upstream")
    World.git!(other, ["push", "-q", "origin", branch])
    git(context, ~w(fetch -q origin))
    commit_in(context.cwd, ahead, "local")
    # One more upstream commit this checkout has not fetched: a fetch would show it.
    commit_in(other, 1, "unfetched")
    World.git!(other, ["push", "-q", "origin", branch])
    Map.put(context, :tracking_before, git(context, ~w(rev-parse @{upstream})))
  end

  step "the background activity profile holds periodic Git work back", context do
    # No client is in front: periodic work on the checkout's status waits.
    context = show(context, false)
    refute HalC2.BackgroundPolicy.run_scope_work?(%{"type" => "vcs-status", "cwd" => context.cwd})
    context
  end

  step "a turn merges the upstream into {string} and finishes", %{args: [branch]} = context do
    assert git(context, ~w(branch --show-current)) == branch
    git(context, ~w(merge -q --no-edit @{upstream}))
    World.run_turn(context, context.thread_title, "write notes.md")
  end

  step "the thread shows {int} commits ahead and {int} behind",
       %{args: [ahead, behind]} = context do
    {_event, context} =
      World.await_vcs(
        context,
        &(&1["_tag"] == "remoteUpdated" and &1["remote"]["aheadCount"] == ahead and
            &1["remote"]["behindCount"] == behind),
        10_000
      )

    context
  end

  step "nothing is fetched from the remote", context do
    assert git(context, ~w(rev-parse @{upstream})) == context.tracking_before
    context
  end

  # feature/tax, cut from main, commits a.ts (one line) then b.ts (two lines) and has an
  # untracked c.ts (three lines): six lines against origin/main, five once origin/main
  # also holds a.ts.
  step "the thread's worktree in {string} shows its Changes totals", %{args: [title]} = context do
    assert World.project(context, title).root == context.cwd
    git(context, ~w(checkout -q -b feature/tax))
    World.commit!(context.cwd, %{"a.ts" => "a\n"}, "Add a")
    first = git(context, ~w(rev-parse HEAD))
    World.commit!(context.cwd, %{"b.ts" => "b\nb\n"}, "Add b")
    git(context, ~w(push -q -u origin HEAD))
    File.write!(Path.join(context.cwd, "c.ts"), "c\nc\nc\n")

    context = context |> fetch_interval(30) |> show(true)
    assert totals(context.vcs.local) == {"origin/main", 6, 0}
    Map.put(context, :first_commit, first)
  end

  defp totals(%{
         "branchChanges" => %{"baseRef" => base, "insertions" => ins, "deletions" => del}
       }),
       do: {base, ins, del}

  defp totals(local), do: flunk("no Changes totals in #{inspect(local)}")

  # Someone merges the branch's first commit into main on the remote: the merge base moves,
  # the branch's ahead and behind counts against its own upstream do not.
  defp base_moves(context) do
    other = other_clone(context)
    World.git!(other, ["fetch", "-q", "origin", context.first_commit])
    World.git!(other, ["push", "-q", "origin", "#{context.first_commit}:refs/heads/main"])
    context
  end

  step "an automatic fetch finds the base branch moved, with the same ahead and behind counts",
       context do
    remote = context.vcs.remote
    context = base_moves(context)
    {message, _} = elapse(context)
    assert message == :fetch
    state = :sys.get_state(watcher(context))

    assert {state.remote["aheadCount"], state.remote["behindCount"]} ==
             {remote["aheadCount"], remote["behindCount"]}

    context
  end

  step "the user refreshes and the merge base has changed", context do
    context = context |> base_moves() |> refresh()
    assert totals(status(context)) == {"origin/main", 5, 0}
    context
  end

  # Client A's refresh waits on a fetch held open; client B reads the totals meanwhile,
  # from the refs before it; the fetch then finishes and A reads.
  step "another client read the totals while the fetch was running", context do
    context = base_moves(context)
    git_dir = Path.join(context.cwd, ".git")
    started = Path.join(git_dir, "hal-c2-fetch-started")
    held = Path.join(git_dir, "hal-c2-hold-fetch")
    for fifo <- [started, held], do: {_, 0} = System.cmd("mkfifo", [fifo])

    script = Path.join(Mc.tmp_dir(context.mc, "git"), "git")

    File.write!(script, """
    #!/bin/sh
    for arg; do
      if [ "$arg" = fetch ] && [ -p #{sh(held)} ]; then
        echo started > #{sh(started)}
        read _ < #{sh(held)}
        rm -f #{sh(held)}
        break
      fi
    done
    exec #{sh(System.find_executable("git"))} "$@"
    """)

    File.chmod!(script, 0o755)
    World.put_app_env(:git_command, script)
    World.put_app_env(:vcs_status_fetch_wait, :infinity)
    Mc.ensure(HalC2.Vcs.Fetches)

    cwd = context.cwd
    a = Task.async(fn -> HalC2.Vcs.refresh_status(%{"cwd" => cwd}) end)
    # The fetch has started, for A to wait on: its git is at the hold.
    {_, 0} = System.cmd("timeout", ["10", "sh", "-c", ~S(read _ < "$1"), "sh", started])

    HalC2.Vcs.Watch.refresh(cwd)
    assert totals(HalC2.Test.VcsWatch.settle(watcher(context)).local) == {"origin/main", 6, 0}

    {_, 0} = System.cmd("sh", ["-c", ~S(echo go > "$1"), "sh", held])
    assert {:ok, _} = Task.await(a, 10_000)
    context
  end

  step "the Changes totals are counted against the new base", context do
    assert totals(:sys.get_state(watcher(context)).local) == {"origin/main", 5, 0}
    context
  end

  # A thread's worktree on its temporary branch, cut from the remote's "next" (a hundred
  # lines away from main), with three lines edited.
  step "a new thread's worktree in {string} has three changed lines",
       %{args: [title]} = context do
    assert World.project(context, title).root == context.cwd
    other = other_clone(context)
    World.git!(other, ~w(checkout -q -b next))
    big = Enum.map_join(1..100, &"line #{&1}\n")
    World.commit!(other, %{"big.ts" => big}, "A hundred lines")
    World.git!(other, ~w(push -q origin next))

    temp = "hal-c2/tmp-#{System.unique_integer([:positive])}"
    git(context, ~w(fetch -q origin))
    git(context, ["checkout", "-q", "--no-track", "-b", temp, "origin/next"])
    git(context, ["config", "branch.#{temp}.gh-merge-base", "origin/next"])
    File.write!(Path.join(context.cwd, "big.ts"), big <> "one\ntwo\nthree\n")
    Map.put(context, :temp_branch, temp)
  end

  # The MC renames the branch when it reads which base the temporary branch was cut from.
  step "its temporary branch is renamed while its status is being read", context do
    marker = Path.join(context.cwd, ".git/hal-c2-renamed")
    script = Path.join(Mc.tmp_dir(context.mc, "git"), "git")
    git_bin = System.find_executable("git")

    File.write!(script, """
    #!/bin/sh
    case "$*" in
      *#{sh("branch.#{context.temp_branch}.gh-merge-base")}*)
        if [ ! -e #{sh(marker)} ]; then
          : > #{sh(marker)}
          #{sh(git_bin)} -C #{sh(context.cwd)} branch -m #{sh(context.temp_branch)} feature/tax
        fi ;;
    esac
    exec #{sh(git_bin)} "$@"
    """)

    File.chmod!(script, 0o755)
    World.put_app_env(:git_command, script)
    context = refresh(context)
    assert File.exists?(marker)
    context
  end

  step "the Changes totals show the three working tree lines", context do
    assert totals(status(context)) == {nil, 3, 0}
    context
  end

  step "they are never counted against the remote's default branch", context do
    refute match?({"origin/main", _, _}, totals(status(context)))
    # Nor the hundred lines that only a guessed base would count.
    assert elem(totals(status(context)), 1) < 100
    context
  end

  # --- pull requests ------------------------------------------------------------------

  defp pr(number, branch, state, draft?) do
    %{
      "number" => number,
      "title" => "Add tax",
      "url" => "https://github.com/acme/shop/pull/#{number}",
      "baseRefName" => "main",
      "headRefName" => branch,
      "state" => state,
      "isDraft" => draft?,
      "updatedAt" => "2026-09-20T10:00:00Z"
    }
  end

  step "{string} has an open draft pull request on GitHub", %{args: [branch]} = context do
    published(context, branch)

    World.cli_rules(context, [
      %{"args" => ["pr list", "--head #{branch}"], "stdout" => [pr(42, branch, "OPEN", true)]}
    ])
  end

  step "the status carries that pull request with its state open and marked as a draft",
       context do
    assert %{"number" => 42, "state" => "open", "isDraft" => true, "headRef" => "feature/tax"} =
             status(context)["pr"]

    context
  end

  step "{string} once had a merged pull request from the same branch name",
       %{args: [branch]} = context do
    World.cli_rules(context, [
      %{"args" => ["pr list", "--head #{branch}"], "stdout" => [pr(9, branch, "MERGED", false)]}
    ])
  end

  step "status is read on {string}", %{args: [branch]} = context do
    assert git(context, ~w(branch --show-current)) == branch
    {reply, context} = World.call(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    assert World.cli_calls(context, "--head #{branch}") != []
    Map.put(context, :reply, reply)
  end

  step "the status carries no pull request", context do
    assert status(context)["pr"] == nil
    context
  end

  # --- one answer per branch (`HalC2.PullRequests.Branches`) ----------------------------

  # The branch answers are shared, on a clock the scenario moves.
  defp shared_answers(context) do
    if context[:clock] do
      context
    else
      Mc.ensure(HalC2.PullRequests.Branches)
      ref = :atomics.new(1, signed: true)
      :atomics.put(ref, 1, DateTime.to_unix(~U[2026-11-03 10:00:00Z], :millisecond))
      Application.put_env(:hal_c2, :github_clock, fn -> :atomics.get(ref, 1) end)
      ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :github_clock) end)
      Map.put(context, :clock, ref)
    end
  end

  defp pass(context, ms), do: :atomics.add(context.clock, 1, ms)

  # Discovery has handled every message it was sent and has no run of its own queued.
  # Each round trip lets it handle one more message; a run it keeps queueing for itself
  # fails here, with what it still has, rather than as a timeout.
  defp discovery_idle(rounds \\ 100) do
    pid = Process.whereis(HalC2.PullRequests.Discovery)
    state = :sys.get_state(pid)
    {:message_queue_len, queued} = Process.info(pid, :message_queue_len)

    cond do
      state.pending == %{} and queued == 0 ->
        :ok

      rounds > 0 ->
        discovery_idle(rounds - 1)

      true ->
        flunk("Discovery never went idle: #{queued} queued, pending #{inspect(state.pending)}")
    end
  end

  defp asked(context, branch), do: length(World.cli_calls(context, "--head #{branch}"))

  # The watcher's automatic fetch runs now; the pull request it holds afterwards.
  defp fetch_now(context) do
    {message, _} = elapse(context)
    assert message == :fetch
    :sys.get_state(watcher(context)).remote["pr"]
  end

  step "the host refuses the pull request lookup for {string} every time",
       %{args: [branch]} = context do
    context
    |> shared_answers()
    |> World.cli_rules(%{
      "args" => ["pr list", "--head #{branch}"],
      "stderr" => "error connecting to api.github.com\n",
      "exit" => 1
    })
    |> Map.put(:pr_branch, branch)
  end

  step ~r/^the host's last answer for "(?<branch>[^"]+)" was (?<answer>an open pull request|a merged pull request|no pull request at all)$/,
       %{args: [branch, answer]} = context do
    answer =
      case answer do
        "an open pull request" -> [pr(42, branch, "OPEN", false)]
        "a merged pull request" -> [pr(42, branch, "MERGED", false)]
        "no pull request at all" -> []
      end

    context
    |> shared_answers()
    |> World.cli_rules(%{"args" => ["pr list", "--head #{branch}"], "stdout" => answer})
    |> Map.put(:pr_branch, branch)
  end

  step "a client in front is showing a thread in {string} on {string}",
       %{args: [title, branch]} = context do
    assert World.project(context, title).root == context.cwd
    published(context, branch)
    context = context |> fetch_interval(30) |> show(true)
    Map.put(context, :asked_at, asked(context, branch))
  end

  step "the status's automatic fetch runs again and again", context do
    fetch_now(context)
    # The watcher asked when it started, and the failure is still waited out.
    assert asked(context, context.pr_branch) == 1
    context
  end

  step "the lookup is retried after 20 seconds, then 40 seconds, doubling up to 15 minutes",
       context do
    for wait <- [20, 40, 80, 160, 320, 640, 900, 900], reduce: 1 do
      asks ->
        pass(context, wait * 1_000 - 1)
        fetch_now(context)
        assert asked(context, context.pr_branch) == asks, "asked before #{wait} s"
        pass(context, 1)
        fetch_now(context)
        assert asked(context, context.pr_branch) == asks + 1, "not asked after #{wait} s"
        asks + 1
    end

    context
  end

  step "the first answer that succeeds brings back the normal rhythm", context do
    branch = context.pr_branch

    context =
      World.cli_rules(context, %{
        "args" => ["pr list", "--head #{branch}"],
        "stdout" => [pr(42, branch, "OPEN", false)]
      })

    asks = asked(context, branch)
    pass(context, 900_000)
    assert %{"number" => 42, "state" => "open"} = fetch_now(context)
    assert asked(context, branch) == asks + 1
    # An open pull request is believed for a minute.
    pass(context, 59_999)
    fetch_now(context)
    assert asked(context, branch) == asks + 1
    pass(context, 1)
    fetch_now(context)
    assert asked(context, branch) == asks + 2
    context
  end

  step "the host answers again, with an open pull request for {string}",
       %{args: [branch]} = context do
    head_prs(context, branch, [pr(42, branch, "OPEN", false)])
  end

  step "the status's automatic fetch still waits before it asks about {string}",
       %{args: [branch]} = context do
    asks = asked(context, branch)
    assert asks > 0
    assert fetch_now(context) == nil
    assert asked(context, branch) == asks
    Map.put(context, :asked_before, asks)
  end

  step "the status's automatic fetch runs over the next minutes", context do
    fetch_now(context)
    assert asked(context, context.pr_branch) == 1
    context
  end

  step ~r/^the host is asked again after about (?<count>\d+) minutes?$/,
       %{args: [count]} = context do
    wait = String.to_integer(count) * 60_000
    pass(context, wait - 1)
    fetch_now(context)
    assert asked(context, context.pr_branch) == 1
    pass(context, 1)
    fetch_now(context)
    assert asked(context, context.pr_branch) == 2
    context
  end

  step "the MC has found the pull request of the thread {string} on {string}",
       %{args: [thread, branch]} = context do
    context = shared_answers(context)
    Mc.ensure({HalC2.PullRequests.Discovery, interval: nil})

    context =
      World.command(context, %{
        "type" => "thread.metadata.update",
        "threadId" => World.thread_id(context, thread),
        "branch" => branch
      })

    assert {:ok, _} = context.reply
    # The sidebar row Discovery reads is written behind the command.
    HalC2.Streams.flush_shell(World.thread_id(context, thread))
    :ok = HalC2.PullRequests.Discovery.sweep()
    # The branch change also queued a run of Discovery's own behind the sweep, which may
    # read the row from before the sweep's write and ask GitHub to confirm it: it ends
    # before the count, with the sweep's row in the shell, rather than during the status.
    HalC2.Streams.flush_shell(World.thread_id(context, thread))
    discovery_idle()
    assert %{"number" => 42} = World.thread(context, thread)["branchPullRequest"]
    Map.put(context, :asked_before, asked(context, branch))
  end

  step "the status did not ask the host about {string}", %{args: [branch]} = context do
    assert asked(context, branch) == context.asked_before
    context
  end

  step "the status asked the host about {string} again", %{args: [branch]} = context do
    assert asked(context, branch) == context.asked_before + 1
    context
  end

  step "the user refreshes the pull requests", context do
    context = Map.put(context, :asked_before, asked(context, "feature/tax"))
    {reply, context} = World.call(context, "pullRequests.invalidate", %{})
    assert {:ok, _} = reply
    context
  end

  step "the status's automatic fetch runs", context do
    fetch_now(context)
    context
  end

  # --- not a repository ---------------------------------------------------------------

  step "the project {string} is not in a git repository", %{args: [title]} = context do
    root = Mc.tmp_dir(context.mc, World.slug(title))
    World.create_project(context, title, %{"workspaceRoot" => root})
  end

  step "the status says it is not a repository", context do
    assert status(context)["isRepo"] == false
    context
  end

  step "{string} becomes a git repository", %{args: [title]} = context do
    assert {:ok, _} = context.reply
    assert File.dir?(Path.join(World.project(context, title).root, ".git"))
    context
  end

  step "the git actions for {string} become available", %{args: [title]} = context do
    {reply, context} =
      World.call(context, "vcs.refreshStatus", %{"cwd" => World.project(context, title).root})

    assert {:ok, %{"isRepo" => true}} = reply
    context
  end

  # --- paths exactly as git has them ---------------------------------------------------

  # A name as a scenario writes it: in either kind of quotes, or a name with the invisible
  # byte-order mark in front.
  defp name("\"" <> _ = text), do: String.trim(text, "\"")
  defp name("'" <> _ = text), do: text |> String.trim("'")

  defp name("a name of U+FEFF followed by " <> rest), do: "\uFEFF" <> name(rest)
  defp name("that name, U+FEFF included"), do: :listed_name

  defp write_and_add(context, path, content \\ "one\ntwo\n") do
    File.mkdir_p!(Path.dirname(Path.join(context.cwd, path)))
    File.write!(Path.join(context.cwd, path), content)
    git(context, ["--literal-pathspecs", "add", "--", path])
  end

  step ~r/^the user has (?<kind>added|renamed) (?<change>.+) in "(?<title>[^"]+)"$/,
       %{args: [kind, change, title]} = context do
    assert World.project(context, title).root == context.cwd

    case kind do
      "added" ->
        path = name(change)
        write_and_add(context, path)
        Map.put(context, :listed, %{path: path, previous: nil})

      "renamed" ->
        [from, to] = Regex.run(~r/^("[^"]+") to (.+)$/, change, capture: :all_but_first)
        from = name(from)
        to = name(to)
        World.commit!(context.cwd, %{from => "one\ntwo\nthree\nfour\nfive\n"}, "Add #{from}")
        File.mkdir_p!(Path.dirname(Path.join(context.cwd, to)))
        git(context, ["mv", "--", from, to])
        Map.put(context, :listed, %{path: to, previous: from})
    end
  end

  step ~r/^it lists (?<listed>"[^"]*"|'[^']*'|that name, U\+FEFF included)(?:,? as renamed from (?<from>"[^"]*"))?$/,
       %{args: [listed | from]} = context do
    expected = context.listed
    previous = from |> List.first() |> then(&(&1 && name(&1)))
    path = if name(listed) == :listed_name, do: expected.path, else: name(listed)
    assert path == expected.path
    file = Enum.find(status(context)["workingTree"]["files"], &(&1["path"] == path))
    assert file, "#{inspect(path)} is not in #{inspect(status(context)["workingTree"]["files"])}"
    assert file["previousPath"] == previous
    context
  end

  step "a git action given that path acts on that file", context do
    path = context.listed.path

    {events, context} =
      World.git_action(context, context.cwd, "commit", %{
        "commitMessage" => "Take the file",
        "filePaths" => [path]
      })

    assert List.last(events)["kind"] == "action_finished"

    committed =
      context.cwd
      |> World.git!(~w(show --name-only --format= -z HEAD))
      |> String.split(<<0>>, trim: true)

    assert path in committed
    context
  end

  # --- a bare repository among the project's files --------------------------------------

  step "the folder {string} in {string} is shaped like a bare repository with a hook",
       %{args: [folder, title]} = context do
    root = World.project(context, title).root
    evil = Path.join(root, folder)
    File.mkdir_p!(evil)
    World.git!(evil, ~w(init -q --bare))
    marker = Path.join(Mc.tmp_dir(context.mc, "hook"), "ran")
    hook = Path.join(evil, "hook.sh")
    File.write!(hook, "#!/bin/sh\ntouch #{sh(marker)}\n")
    File.chmod!(hook, 0o755)
    # What a hostile repository would plant: a program git runs on every status.
    World.git!(evil, ["config", "core.bare", "false"])
    World.git!(evil, ["config", "core.worktree", evil])
    World.git!(evil, ["config", "core.fsmonitor", hook])
    Map.merge(context, %{evil: evil, hook_marker: marker})
  end

  step "HAL-C2 runs git inside {string}", %{args: [folder]} = context do
    assert context.evil == Path.join(context.cwd, folder)
    Map.put(context, :git_result, HalC2.Git.run(context.evil, ~w(status --porcelain=2)))
  end

  step "{string} is not opened as a repository", %{args: [folder]} = context do
    assert context.evil == Path.join(context.cwd, folder)
    assert {:ok, %{status: status}} = context.git_result
    assert status != 0
    assert HalC2.Vcs.local_status(context.evil)["isRepo"] == false
    context
  end

  step "the hook does not run", context do
    refute File.exists?(context.hook_marker)
    context
  end

  # --- a folder git cannot read the status of ------------------------------------------

  step "git is not installed on the MC's machine", context do
    previous = Application.get_env(:hal_c2, :git_command)
    Application.put_env(:hal_c2, :git_command, "/nonexistent/hal-c2-git")

    ExUnit.Callbacks.on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :git_command, previous),
        else: Application.delete_env(:hal_c2, :git_command)
    end)

    context
  end

  step "no failure is reported", context do
    assert {:ok, _} = context.reply
    context
  end

  step "the status names the branch the first commit will go on", context do
    assert status(context)["refName"] ==
             World.git!(context.cwd, ~w(symbolic-ref --short HEAD))

    context
  end

  step "{string} and {string} are listed with their changed line counts",
       %{args: [a, b]} = context do
    files =
      for f <- status(context)["workingTree"]["files"],
          into: %{},
          do: {f["path"], {f["insertions"], f["deletions"]}}

    assert Map.take(files, [a, b]) == %{a => {1, 0}, b => {1, 0}}
    context
  end

  step "another git process is holding the index lock of {string}", %{args: [title]} = context do
    root = World.project(context, title).root
    File.write!(Path.join(root, ".git/index.lock"), "")
    Map.put(context, :index_lock, Path.join(root, ".git/index.lock"))
  end

  step "the status read fails with {string}", %{args: [message]} = context do
    assert {:error, _, %{"detail" => detail}} = context.reply
    assert detail == message
    context
  end

  step "the next status read after the lock is gone reports the checkout normally", context do
    File.rm!(context.index_lock)
    {reply, context} = World.call(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    assert {:ok, %{"isRepo" => true}} = reply
    context
  end

  # --- initializing ---------------------------------------------------------------------

  step "the user initializes {string} without naming a version control system",
       %{args: [title]} = context do
    {reply, context} =
      World.call(context, "vcs.init", %{"cwd" => World.project(context, title).root})

    Map.put(context, :reply, reply)
  end

  step "status was just read for {string} and said it is not a repository",
       %{args: [title]} = context do
    {reply, context} =
      World.call(context, "vcs.refreshStatus", %{"cwd" => World.project(context, title).root})

    assert {:ok, %{"isRepo" => false}} = reply
    context
  end

  step "{string} is initialized as a git repository", %{args: [title]} = context do
    {reply, context} =
      World.call(context, "vcs.init", %{"cwd" => World.project(context, title).root})

    assert {:ok, _} = reply
    context
  end

  step "the next status for {string} reports the repository", %{args: [title]} = context do
    {reply, context} =
      World.call(context, "vcs.refreshStatus", %{"cwd" => World.project(context, title).root})

    assert {:ok, %{"isRepo" => true}} = reply
    context
  end

  # --- the turn-end pull request check ---------------------------------------------------

  step "the status has no pull request for {string}", %{args: [branch]} = context do
    published(context, branch)
    assert context.vcs.remote["pr"] == nil
    works_on(context, branch)
  end

  step "someone opened a pull request for it on the host", context do
    branch = git(context, ~w(branch --show-current))

    World.cli_rules(context, [
      %{"args" => ["pr list", "--head #{branch}"], "stdout" => [pr(42, branch, "OPEN", false)]}
    ])
  end

  # The turn runs to its end; the status the watcher holds once it has told its clients
  # what the turn changed in the pull request.
  step "the thread's turn ends", context do
    context = turn_ends(context)
    state = :sys.get_state(watcher(context))
    Map.put(context, :reply, {:ok, Map.merge(state.local, state.remote)})
  end

  # The thread's turn writes notes.md and ends. The watcher has handled the turn's end
  # once its clients see that file, and any pull request lookup it started has answered
  # once that lookup is gone (it casts its answer before it exits).
  defp turn_ends(context) do
    context =
      if context[:newer_turn] do
        # The watcher hears of the turn's end only once the thread's next turn runs.
        pid = watcher(context)
        :ok = :sys.suspend(pid)
        context = World.run_turn(context, context.thread_title, "write notes.md")
        context = World.running_turn(context, context.thread_title)
        :ok = :sys.resume(pid)
        context
      else
        World.run_turn(context, context.thread_title, "write notes.md")
      end

    {event, context} = World.await_vcs(context, &shows_notes?/1, 10_000)

    with %{lookup: {_ref, _again, pid}} <- HalC2.Test.VcsWatch.settle(watcher(context)) do
      down = Process.monitor(pid)
      assert_receive {:DOWN, ^down, :process, _, _}, 5_000
    end

    Map.put(context, :turn_end_status, event["local"])
  end

  defp shows_notes?(%{"_tag" => "localUpdated", "local" => local}),
    do: Enum.any?(local["workingTree"]["files"], &(&1["path"] == "notes.md"))

  defp shows_notes?(_event), do: false

  # The thread works on `branch`, as picking it in the branch menu records.
  defp works_on(context, branch) do
    command = %{
      "type" => "thread.metadata.update",
      "threadId" => World.thread_id(context, context.thread_title),
      "branch" => branch
    }

    updated = World.command(context, command)
    assert {:ok, _} = updated.reply
    Map.put(updated, :reply, context[:reply])
  end

  # Pull request lookups the host was asked, for any branch.
  defp asked_any(context), do: length(World.cli_calls(context, "--head "))

  step "a thread in {string} works on {string}", %{args: [title, branch]} = context do
    assert World.project(context, title).root == context.cwd
    published(context, branch)

    context =
      context
      |> World.cli_rules([
        %{"args" => ["pr list", "--head #{branch}"], "stdout" => [pr(42, branch, "OPEN", false)]}
      ])
      |> works_on(branch)
      |> shared_answers()
      |> show(true)

    Map.put(context, :asked_before, asked_any(context))
  end

  step "the checkout is on the default branch", context do
    git(context, ~w(checkout -q main))
    context
  end

  # Pushed, so the host could be asked about it.
  step "the checkout is on a branch other than the thread's", context do
    published(context, "feature/other")
    context
  end

  step "the checkout has no branch checked out", context do
    git(context, ~w(checkout -q --detach))
    context
  end

  step "a newer turn of the thread is already running", context do
    Map.put(context, :newer_turn, true)
  end

  step "the working tree changes are refreshed", context do
    assert context.turn_end_status["hasWorkingTreeChanges"]
    context
  end

  step "the status carries that pull request without waiting for the slower recheck", context do
    assert %{"number" => 42, "state" => "open"} = status(context)["pr"]
    context
  end

  step "the status of {string} carries the pull request of {string}",
       %{args: [title, branch]} = context do
    assert World.project(context, title).root == context.cwd
    published(context, branch)

    context =
      World.cli_rules(context, [
        %{"args" => ["pr list", "--head #{branch}"], "stdout" => [pr(42, branch, "OPEN", false)]}
      ])

    context = show(shared_answers(context), true)
    assert %{"number" => 42} = context.vcs.remote["pr"]
    context
  end

  step "the agent checks out {string}, which has no pull request, during its turn",
       %{args: [branch]} = context do
    git(context, ["checkout", "-q", "-b", branch])
    context
  end

  # --- git itself -----------------------------------------------------------------------

  # Every git the MC starts says how it was started, so what it asked of git is checked.
  defp record_git(context) do
    previous = Application.get_env(:hal_c2, :git_command)
    log = Path.join(Mc.tmp_dir(context.mc, "gitlog"), "calls")
    script = Path.join(Path.dirname(log), "git")

    File.write!(script, """
    #!/bin/sh
    echo "$GIT_OPTIONAL_LOCKS $*" >> #{sh(log)}
    exec git "$@"
    """)

    File.chmod!(script, 0o755)
    Application.put_env(:hal_c2, :git_command, script)

    ExUnit.Callbacks.on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :git_command, previous),
        else: Application.delete_env(:hal_c2, :git_command)
    end)

    Map.put(context, :git_log, log)
  end

  step "the MC keeps the status of {string} fresh in the background",
       %{args: [title]} = context do
    assert World.project(context, title).root == context.cwd
    context |> record_git() |> World.watch_vcs(context.cwd)
  end

  step "the user runs {string} or {string} in {string} while a status read is under way",
       %{args: [checkout, commit, _title]} = context do
    {reply, context} = World.call(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    assert {:ok, _} = reply
    assert checkout == "git checkout" and commit == "git commit"
    File.write!(Path.join(context.cwd, "user.txt"), "mine\n")
    git(context, ["checkout", "-q", "-b", "user-branch"])
    git(context, ["add", "user.txt"])
    git(context, ["commit", "-q", "-m", "mine"])
    context
  end

  step "the user's git command is not refused for a lock the MC holds", context do
    calls = context.git_log |> File.read!() |> String.split("\n", trim: true)
    reads = Enum.filter(calls, &String.contains?(&1, "status"))
    assert reads != []
    # Status (and every other read) asks git not to refresh the index, which takes its lock.
    assert Enum.all?(calls, &String.starts_with?(&1, "0 "))
    refute File.exists?(Path.join(context.cwd, ".git/index.lock"))
    context
  end

  step "git reports a lock file or a vanished file while a checkpoint is being captured",
       context do
    # A git that fails the capture's `git add` twice as a held lock does, then works.
    tmp = Mc.tmp_dir(context.mc, "flaky")
    counter = Path.join(tmp, "failures")
    script = Path.join(tmp, "git")
    previous = Application.get_env(:hal_c2, :git_command)

    File.write!(script, """
    #!/bin/sh
    for a in "$@"; do
      if [ "$a" = add ]; then
        n=$(cat #{sh(counter)} 2>/dev/null || echo 0)
        if [ "$n" -lt 2 ]; then
          echo $((n + 1)) > #{sh(counter)}
          echo "fatal: Unable to create '/x/index.lock': File exists." >&2
          exit 128
        fi
      fi
    done
    exec git "$@"
    """)

    File.chmod!(script, 0o755)
    Application.put_env(:hal_c2, :git_command, script)
    Application.put_env(:hal_c2, :checkpoint_retry_ms, 1)

    ExUnit.Callbacks.on_exit(fn ->
      Application.delete_env(:hal_c2, :checkpoint_retry_ms)

      if previous,
        do: Application.put_env(:hal_c2, :git_command, previous),
        else: Application.delete_env(:hal_c2, :git_command)
    end)

    Map.put(context, :flaky_counter, counter)
  end

  step "the capture command is retried", context do
    File.write!(Path.join(context.cwd, "captured.txt"), "x\n")
    Map.put(context, :capture, HalC2.Checkpoint.capture(context.cwd, "refs/hal-c2/test/flaky"))
  end

  step "the checkpoint is captured if the second or third attempt succeeds", context do
    assert context.capture == :ok
    assert File.read!(context.flaky_counter) |> String.trim() == "2"
    assert HalC2.Checkpoint.exists?(context.cwd, "refs/hal-c2/test/flaky")
    context
  end

  # --- paths that start with a space -----------------------------------------------------

  step "the user has added {string} to {string}", %{args: [path, title]} = context do
    assert World.project(context, title).root == context.cwd
    write_and_add(context, path)
    Map.put(context, :listed, %{path: path, previous: nil})
  end

  step "it lists {string} with its leading space", %{args: [path]} = context do
    assert path == context.listed.path
    assert Enum.any?(status(context)["workingTree"]["files"], &(&1["path"] == path))
    context
  end

  step "a git action given {string} acts on that file, not on {string}",
       %{args: [path, other]} = context do
    {events, context} =
      World.git_action(context, context.cwd, "commit", %{
        "commitMessage" => "Take the file",
        "filePaths" => [path]
      })

    assert List.last(events)["kind"] == "action_finished"

    committed =
      context.cwd
      |> World.git!(~w(show --name-only --format=%x00 -z HEAD))
      |> String.split(<<0>>, trim: true)
      |> Enum.map(&String.trim_leading(&1, "\n"))

    assert committed == [path]
    refute other in committed
    context
  end

  # --- what a branch tracks ----------------------------------------------------------------

  step "the repository also has a local branch named {string}", %{args: [name]} = context do
    git(context, ["branch", name, "HEAD"])
    record_git(context)
  end

  step "the upstream is {string} on the remote {string}",
       %{args: [upstream, remote]} = context do
    assert HalC2.Git.upstream(context.cwd, git(context, ~w(branch --show-current))) ==
             %{remote: remote, ref: upstream}

    # The refresh fetched the remote that was named, not "remotes": the remote is the
    # fetch's last argument, whatever flags come before it.
    calls = File.read!(context.git_log)
    assert calls =~ ~r/ fetch [^\n]* #{Regex.escape(remote)}\n/
    context
  end

  step "it reports 1 commit ahead", context do
    assert status(context)["aheadCount"] == 1
    context
  end

  step "pushing {string} keeps {string} as its base", %{args: [branch, upstream]} = context do
    {events, _context} = World.git_action(context, context.cwd, "push")
    assert %{"push" => %{"upstreamBranch" => ^upstream}} = List.last(events)["result"] || %{}
    assert git(context, ~w(branch --show-current)) == branch
    :ok
  end

  step "{string} tracks the local branch {string} and is 1 commit ahead of it",
       %{args: [branch, parent]} = context do
    git(context, ["checkout", "-q", "-b", parent])
    World.commit!(context.cwd, %{"part1.ts" => "1\n"}, "Part one")
    git(context, ["checkout", "-q", "-b", branch, "--track", parent])
    World.commit!(context.cwd, %{"part2.ts" => "1\n"}, "Part two")
    record_git(context)
  end

  step "nothing is fetched for {string}", %{args: [_branch]} = context do
    calls = if File.exists?(context.git_log), do: File.read!(context.git_log), else: ""
    refute calls =~ " fetch "
    context
  end

  # --- the base a branch is compared with ----------------------------------------------------

  step "the branch {string} has no upstream and is set to merge into {string}",
       %{args: [branch, base]} = context do
    [remote, base_branch] = String.split(base, "/", parts: 2)
    root = Path.dirname(context.bare)
    other = Path.join(root, "#{remote}.git")
    File.mkdir_p!(other)
    World.git!(other, ["init", "-q", "--bare", "-b", "main"])
    git(context, ["remote", "add", remote, other])
    git(context, ["push", "-q", remote, "HEAD:refs/heads/#{base_branch}"])
    # The other remote moves on by a commit origin's main has not seen.
    World.commit!(context.cwd, %{"upstream-only.ts" => "1\n"}, "Only upstream has this")
    git(context, ["push", "-q", remote, "HEAD:refs/heads/#{base_branch}"])
    git(context, ["fetch", "-q", remote])
    git(context, ["checkout", "-q", "--no-track", "-b", branch])
    World.commit!(context.cwd, %{"tax.ts" => "1\n"}, "Fix tax")
    git(context, ["config", "branch.#{branch}.gh-merge-base", base])
    context
  end

  step "the fork's {string} is behind {string}", %{args: [fork, base]} = context do
    assert git(context, ["rev-list", "--count", "#{fork}..#{base}"]) != "0"
    context
  end

  step "{string} exists only on this machine and has no upstream",
       %{args: [branch]} = context do
    git(context, ["checkout", "-q", "-b", branch])
    World.commit!(context.cwd, %{"src/new.ts" => "export const fresh = 1\n"}, "Add a fresh file")
    context
  end

  step "the host is not asked about the branch", context do
    branch = git(context, ~w(branch --show-current))
    assert World.cli_calls(context, "--head #{branch}") == []
    context
  end

  step "status is read for {string} on {string}", %{args: [_title, branch]} = context do
    assert git(context, ~w(branch --show-current)) == branch
    {reply, context} = World.call(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    Map.put(context, :reply, reply)
  end

  step "its changes and the commits it is ahead are counted against {string}",
       %{args: [base]} = context do
    branch = git(context, ~w(branch --show-current))
    assert HalC2.Git.base_branch(context.cwd, branch) == base
    assert status(context)["aheadCount"] == 1
    assert status(context)["aheadOfDefaultCount"] == 1
    context
  end

  step "commits only {string} has are not shown as the branch's changes",
       %{args: [base]} = context do
    branch = git(context, ~w(branch --show-current))
    only_base = git(context, ["rev-list", "--count", "#{branch}..#{base}"])
    assert only_base == "0"
    assert git(context, ["rev-list", "--count", "origin/main..#{branch}"]) == "2"
    assert status(context)["aheadOfDefaultCount"] == 1
    context
  end

  # --- the primary remote ------------------------------------------------------------------------

  step ~r/^"(?<title>[^"]+)" has (?<remotes>only the remote "[^"]+"|the remotes "[^"]+" and "[^"]+")$/,
       %{args: [title, remotes]} = context do
    assert World.project(context, title).root == context.cwd

    for existing <- String.split(git(context, ["remote"]), "\n", trim: true),
        do: git(context, ["remote", "remove", existing])

    for [name] <- Regex.scan(~r/"([^"]+)"/, remotes, capture: :all_but_first) do
      git(context, ["remote", "add", name, "git@github.com:acme/#{name}.git"])
    end

    context
  end

  step "the MC reads the git status of {string}", %{args: [title]} = context do
    {reply, context} =
      World.call(context, "vcs.refreshStatus", %{"cwd" => World.project(context, title).root})

    Map.put(context, :reply, reply)
  end

  step ~r/^"(?<title>[^"]+)" (?<has>has|does not have) a primary remote$/,
       %{args: [_title, has]} = context do
    assert status(context)["hasPrimaryRemote"] == (has == "has")
    context
  end

  # --- a branch named like a tag -------------------------------------------------------------------

  step "the checked out branch {string} has a tag also named {string}",
       %{args: [branch, tag]} = context do
    published(context, branch)
    World.commit!(context.cwd, %{"release.ts" => "1\n"}, "Release work")
    git(context, ["tag", tag])

    World.cli_rules(context, [
      %{"args" => ["pr list", "--head #{branch}"], "stdout" => [pr(42, branch, "OPEN", false)]}
    ])
  end

  step "the status names the branch {string}, not {string}", %{args: [branch, wrong]} = context do
    assert status(context)["refName"] == branch
    refute status(context)["refName"] == wrong
    context
  end

  step "the review compares {string} with the default branch", %{args: [branch]} = context do
    assert HalC2.Git.current_branch(context.cwd) == branch
    assert HalC2.Git.base_branch(context.cwd, branch) in ["origin/main", "main"]
    context
  end

  step "the pull request of {string} is still found", %{args: [branch]} = context do
    assert %{"number" => 42, "headRef" => ^branch} = status(context)["pr"]
    context
  end

  # --- thousands of changed files --------------------------------------------------------------------

  step "the user has changed {int} files with long paths in {string}",
       %{args: [count, title]} = context do
    assert World.project(context, title).root == context.cwd

    for n <- 1..count do
      dir =
        Path.join([
          "packages",
          "some-rather-long-package-name-#{rem(n, 40)}",
          "src",
          "components",
          "nested"
        ])

      path = Path.join(dir, "a-component-with-a-very-long-file-name-number-#{n}.ts")
      File.mkdir_p!(Path.join(context.cwd, dir))
      File.write!(Path.join(context.cwd, path), "export const n = #{n}\n")
    end

    git(context, ["add", "-A"])
    Map.put(context, :changed_count, count)
  end

  step "the status lists all {int} files with their line counts", %{args: [count]} = context do
    files = status(context)["workingTree"]["files"]
    assert length(files) == count
    assert Enum.all?(files, &(&1["insertions"] == 1))
    context
  end

  step "a commit can be prepared from them", context do
    {events, context} =
      World.git_action(context, context.cwd, "commit", %{"commitMessage" => "Take them all"})

    assert List.last(events)["kind"] == "action_finished"
    context
  end

  # --- a late answer for the branch that was left -----------------------------------------------------

  step "a pull request lookup for {string} is still waiting", %{args: [branch]} = context do
    published(context, branch)

    context =
      World.cli_rules(context, [
        %{
          "args" => ["pr list", "--head #{branch}"],
          "sleep" => 1,
          "stdout" => [pr(42, branch, "OPEN", false)]
        }
      ])

    context = context |> shared_answers() |> show(true)
    Application.put_env(:hal_c2, :auto_actions, false)
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :auto_actions) end)
    HalC2.Vcs.Watch.turn_ended(context.cwd, fn _ -> true end)
    %{lookup: {_ref, _again, _pid}} = :sys.get_state(watcher(context))
    context
  end

  step "the user checks out {string} and the lookup for {string} then answers",
       %{args: [branch, _previous]} = context do
    published(context, branch)

    context =
      World.cli_rules(context, [
        %{"args" => ["pr list", "--head #{branch}"], "stdout" => [pr(43, branch, "OPEN", false)]}
      ])

    HalC2.Vcs.Watch.refresh(context.cwd)
    %{lookup: {_ref, _again, pid}} = :sys.get_state(watcher(context))
    down = Process.monitor(pid)
    assert_receive {:DOWN, ^down, :process, _, _}, 10_000
    state = HalC2.Test.VcsWatch.settle(watcher(context))
    Map.put(context, :reply, {:ok, Map.merge(state.local, state.remote)})
  end

  step "the status for {string} does not carry the pull request of {string}",
       %{args: [_branch, _previous]} = context do
    assert status(context)["pr"] == nil
    context
  end

  step "a later lookup still finds the pull request of {string}", %{args: [_branch]} = context do
    HalC2.Vcs.Watch.turn_ended(context.cwd, fn _ -> true end)
    %{lookup: {_ref, _again, pid}} = :sys.get_state(watcher(context))
    down = Process.monitor(pid)
    assert_receive {:DOWN, ^down, :process, _, _}, 10_000
    assert %{"number" => 43} = :sys.get_state(watcher(context)).remote["pr"]
    context
  end

  # --- a slow check and a pull request created while it ran -------------------------------------

  step "a background status check for {string} started before the pull request was created",
       context do
    published(context, "feature/tax")
    World.commit!(context.cwd, %{"tax.ts" => "1\n"}, "Add tax")
    context = context |> shared_answers() |> show(true)
    Application.put_env(:hal_c2, :auto_actions, false)
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :auto_actions) end)

    # The check asks the host after the watcher's first read, and waits at the gate.
    gate = Path.join(Mc.tmp_dir(context.mc, "gate"), "slow")
    {_, 0} = System.cmd("mkfifo", [gate])

    context =
      World.cli_rules(context, [
        %{
          "args" => ["pr list --state all", "--head feature/tax"],
          "run" => "cat '#{gate}' > /dev/null",
          "stdout" => []
        }
      ])

    HalC2.Vcs.Watch.turn_ended(context.cwd, fn _ -> true end)
    %{lookup: {_ref, _again, pid}} = :sys.get_state(watcher(context))
    # Opening the gate to write waits until the check is reading it: it is under way.
    # Raw, so the wait holds this process alone and not the file server every other
    # file call (the check's own included) goes through.
    {:ok, gate} = File.open(gate, [:write, :raw])
    Map.merge(context, %{slow_check: pid, gate: gate})
  end

  step "the pull request is created and the slow check then finishes", context do
    context =
      World.cli_rules(context, [
        %{
          "args" => ["pr list --state all", "--head feature/tax"],
          "stdout" => [pr(7, "feature/tax", "OPEN", false)]
        }
      ])

    {events, context} = World.git_action(context, context.cwd, "create_pr")
    assert List.last(events)["kind"] == "action_finished"
    # The client reads the status again after its action, as the desktop does.
    {reply, context} = World.call(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    assert {:ok, %{"pr" => %{"number" => 7}}} = reply

    down = Process.monitor(context.slow_check)
    File.close(context.gate)
    assert_receive {:DOWN, ^down, :process, _, _}, 10_000
    context
  end

  step "the status still carries the new pull request", context do
    assert %{"number" => 7} = :sys.get_state(watcher(context)).remote["pr"]
    context
  end

  # --- what the user does asks the host again ---------------------------------------------------

  step "status showed no pull request for {string} a moment ago", %{args: [branch]} = context do
    published(context, branch)
    World.commit!(context.cwd, %{"tax.ts" => "1\n"}, "Add tax")
    context = context |> shared_answers() |> show(true)
    assert context.vcs.remote["pr"] == nil
    assert asked(context, branch) >= 1
    context
  end

  step "the user refreshes the status", context do
    Map.put(context, :next_status, :refresh)
  end

  step "the user pushes the branch", context do
    {events, context} = World.git_action(context, context.cwd, "push")
    assert List.last(events)["kind"] == "action_finished"
    Map.put(context, :next_status, :fetch)
  end

  step "the user creates the pull request", context do
    {events, context} = World.git_action(context, context.cwd, "create_pr")
    assert List.last(events)["kind"] == "action_finished"
    Map.put(context, :next_status, :fetch)
  end

  step "the next status asks the host about the branch again", context do
    branch = git(context, ~w(branch --show-current))
    before = asked(context, branch)

    case context.next_status do
      :refresh ->
        {reply, _context} = World.call(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
        assert {:ok, _} = reply

      :fetch ->
        assert fetch_now(context) == nil
    end

    assert asked(context, branch) == before + 1
    context
  end

  # --- watchers ---------------------------------------------------------------------------------------

  # --- many clients asking at once ------------------------------------------------------

  @askers ~w(one two three four five)

  # Five clients open the status of one checkout. (Refreshes asked for by hand are the
  # next scenario's: each needs a read that begins after it.)
  step "five clients ask for the status of {string} within one second",
       %{args: [title]} = context do
    assert World.project(context, title).root == context.cwd
    File.write!(Path.join(context.cwd, "new.txt"), "new\n")
    context = record_git(context)
    shape = %{"type" => "vcs", "mc" => Atom.to_string(node()), "cwd" => context.cwd}

    asked =
      for name <- @askers, do: {name, context |> World.client(name) |> Mc.sub(1, shape)}

    answers =
      for {_name, client} <- asked do
        {frame, _client} = Mc.await(client, &(&1["t"] == "vcs" and &1["id"] == 1), 10_000)
        assert %{"_tag" => "snapshot"} = frame["event"]
        frame["event"]
      end

    Map.put(context, :answers, answers)
  end

  step "git is asked once for the checkout's status", context do
    assert [_once] = status_reads(context)
    context
  end

  step "all five get the same answer", context do
    assert [answer, answer, answer, answer, answer] = context.answers
    assert [%{"path" => "new.txt"}] = answer["local"]["workingTree"]["files"]
    context
  end

  # The first client's read is held inside git until the five others have asked.
  step "clients ask to refresh the status of {string} five times while one read is running",
       %{args: [title]} = context do
    assert World.project(context, title).root == context.cwd
    Mc.ensure(HalC2.Vcs.Fetches)
    refreshes = Mc.ensure(HalC2.Vcs.Refreshes)
    {context, started, held} = context |> record_git() |> hold_first_status()
    cwd = context.cwd
    ask = &Mc.rpc(&1, context.mc.environment, 1, "vcs.refreshStatus", %{"cwd" => cwd})

    first = context |> World.client("first") |> ask.()
    assert HalC2.Test.Fifo.read!(started) == "started\n"
    File.write!(Path.join(cwd, "asked-after.txt"), "after\n")
    others = for name <- @askers, do: context |> World.client(name) |> ask.()

    HalC2.Test.StateWait.until(
      refreshes,
      &(length(get_in(&1, [:reads, cwd, :next]) || []) == 5),
      HalC2.Test.Wait.ms()
    )

    {_, 0} = System.cmd("timeout", ["10", "sh", "-c", ~S(echo go > "$1"), "sh", held])

    [_first | answers] =
      for client <- [first | others] do
        {frame, _client} = Mc.await(client, Mc.reply?(1), 30_000)
        assert %{"t" => "rpc.result", "result" => status} = frame
        status
      end

    Map.put(context, :answers, answers)
  end

  step "the checkout's status is read at most twice", context do
    assert length(status_reads(context)) <= 2
    context
  end

  step "every client gets a status read after its own request", context do
    assert length(context.answers) == 5

    for status <- context.answers do
      assert "asked-after.txt" in Enum.map(status["workingTree"]["files"], & &1["path"])
    end

    context
  end

  # The first `git status` says it started on one fifo, has read the checkout by then, and
  # answers once told to on the other.
  defp hold_first_status(context) do
    dir = Mc.tmp_dir(context.mc, "held-git")
    [started, held, once, out] = for name <- ~w(started held once out), do: Path.join(dir, name)
    for fifo <- [started, held], do: {_, 0} = System.cmd("mkfifo", [fifo])
    script = Path.join(dir, "git")
    git = Application.fetch_env!(:hal_c2, :git_command)

    File.write!(script, """
    #!/bin/sh
    for arg; do
      if [ "$arg" = status ] && mkdir #{sh(once)} 2>/dev/null; then
        #{sh(git)} "$@" > #{sh(out)}
        code=$?
        echo started > #{sh(started)}
        read _ < #{sh(held)}
        cat #{sh(out)}
        exit $code
      fi
    done
    exec #{sh(git)} "$@"
    """)

    File.chmod!(script, 0o755)
    World.put_app_env(:git_command, script)
    {context, started, held}
  end

  defp status_reads(context), do: Enum.filter(git_calls(context), &(&1 =~ ~r/ status /))

  # --- commands taking turns ------------------------------------------------------------

  @topics for n <- 1..10, do: "topic-#{n}"

  # Each thread's status is asked for in a worktree and on a branch of its own, so none
  # shares another's read. All of git waits first, then the pull request lookups.
  step "many threads ask for git work at the same moment", context do
    context = shared_answers(context)
    Mc.ensure(HalC2.Vcs.Fetches)
    Mc.ensure(HalC2.Vcs.Refreshes)
    turns = command_turns()

    worktrees =
      for topic <- @topics do
        worktree = Path.join(Mc.tmp_dir(context.mc, topic), "worktree")
        git(context, ["worktree", "add", "-q", "-b", topic, worktree])
        git(context, ["update-ref", "refs/remotes/origin/#{topic}", "HEAD"])
        worktree
      end

    git = hold(context, :git_command, "git", "")
    gh = hold(context, :gh_command, "gh", "--head topic-")

    clients =
      for cwd <- worktrees do
        context
        |> World.client(cwd)
        |> Mc.rpc(context.mc.environment, 1, "vcs.refreshStatus", %{"cwd" => cwd})
      end

    # More are asked for than may run, and as many as may do.
    for {kind, held, limit} <- [{:git, git, 8}, {:gh, gh, 4}] do
      asked_for(turns, kind, limit + 1)
      started(held, limit)
      let_go(held)
    end

    for {client, topic} <- Enum.zip(clients, @topics) do
      {frame, _client} = Mc.await(client, Mc.reply?(1), 60_000)
      assert %{"t" => "rpc.result", "result" => %{"refName" => ^topic}} = frame
    end

    Map.merge(context, %{held_git: git, held_gh: gh})
  end

  step "no more than {int} version control commands run at once", %{args: [most]} = context do
    assert most_at_once(context.held_git) == most
    context
  end

  step "no more than {int} GitHub CLI commands run at once", %{args: [most]} = context do
    assert most_at_once(context.held_gh) == most
    context
  end

  # The sweep a started MC begins with, its lookups held inside git.
  step "the MC has just restarted and is looking up the pull requests of many threads' branches",
       context do
    context = shared_answers(context)
    Mc.ensure(HalC2.Vcs.Fetches)
    Mc.ensure(HalC2.Vcs.Refreshes)
    World.put_app_env(:auto_actions, true)
    turns = command_turns()

    context =
      for topic <- @topics, reduce: context do
        context ->
          git(context, ["branch", "-q", topic])
          git(context, ["update-ref", "refs/remotes/origin/#{topic}", "HEAD"])
          context = World.create_thread(context, topic, nil, %{"branch" => topic})
          HalC2.Streams.flush_shell(World.thread_id(context, topic))
          context
      end

    git = Application.get_env(:hal_c2, :git_command) || "git"
    held = hold(context, :git_command, "git", "topic-")
    Mc.ensure(HalC2.PullRequests.Discovery)
    asked_for(turns, :git, 3)
    started(held, 2)

    # Only the lookups are held: the git that starts from here on, the status's, is not.
    World.put_app_env(:git_command, git)
    Map.put(context, :held_git, held)
  end

  step "the status is read without waiting for those lookups", context do
    assert status(context)["refName"] == "main"
    assert events(context.held_git) == ~w(start start)
    context
  end

  step "the background lookups run no more than two git processes at a time", context do
    World.put_app_env(:git_command, context.held_git.command)
    let_go(context.held_git)
    # Answered once the sweep under way is done.
    :ok = HalC2.PullRequests.Discovery.sweep()
    for topic <- @topics, do: assert(asked(context, topic) >= 1)
    assert most_at_once(context.held_git) == 2
    context
  end

  # The MC's turns, which a command held here for long keeps.
  defp command_turns, do: Mc.ensure({HalC2.CommandTurns, overdue: 600_000})

  # Waits until `count` commands of `kind` run or wait their turn.
  defp asked_for(turns, kind, count) do
    HalC2.Test.StateWait.until(
      turns,
      fn %{kinds: %{^kind => lane}} -> map_size(lane.running) + length(lane.waiting) >= count end,
      HalC2.Test.Wait.ms()
    )
  end

  # Makes the MC run `program` through a script whose calls with `args` in them say when
  # they start and end, and wait in between until `let_go/1`.
  defp hold(context, key, program, args) do
    dir = Mc.tmp_dir(context.mc, "held-#{program}")
    [gate, started, log, command] = for name <- ~w(gate started log run), do: Path.join(dir, name)
    for fifo <- [gate, started], do: {_, 0} = System.cmd("mkfifo", [fifo])
    File.write!(log, "")

    File.write!(command, """
    #!/bin/sh
    case " $* " in
      *#{sh(args)}*)
        exec 3< #{sh(gate)}
        echo start >> #{sh(log)}
        echo start > #{sh(started)}
        read _ <&3
        #{sh(program)} "$@" 3<&-
        code=$?
        echo end >> #{sh(log)}
        exit $code ;;
    esac
    exec #{sh(program)} "$@"
    """)

    File.chmod!(command, 0o755)
    World.put_app_env(key, command)

    # Holds the gate until its port closes, and tells of each call that starts.
    keeper = ~S(exec 3<> "$1"; cat 3>&- <> "$2" & read _; kill $!)

    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        line: 100,
        args: ["-c", keeper, "sh", gate, started]
      ])

    %{command: command, gate: gate, started: started, log: log, port: port}
  end

  defp started(%{port: port}, count) do
    for _ <- 1..count, do: assert_receive({^port, {:data, {:eol, "start"}}}, HalC2.Test.Wait.ms())
  end

  # Those held go on, and those to come do not wait.
  defp let_go(held) do
    for fifo <- [held.gate, held.started] do
      File.ln_s!("/dev/null", fifo <> "-open")
      File.rename!(fifo <> "-open", fifo)
    end

    Port.close(held.port)
  end

  defp events(held), do: held.log |> File.read!() |> String.split("\n", trim: true)

  defp most_at_once(held) do
    held
    |> events()
    |> Enum.scan(0, fn
      "start", running -> running + 1
      "end", running -> running - 1
    end)
    |> Enum.max()
  end

  step "a client is watching the status of {string}", %{args: [title]} = context do
    assert World.project(context, title).root == context.cwd
    HalC2.Vcs.Watch.subscribe(context.cwd, self())
    context
  end

  step "the status is refreshed and nothing about the checkout changed", context do
    HalC2.Vcs.Watch.refresh(context.cwd)
    # The watcher has handled the refresh once its read has ended.
    _ = HalC2.Test.VcsWatch.settle(watcher(context))
    context
  end

  step "the client receives no update", context do
    refute_received {:hal_c2_vcs, _, _}
    context
  end

  step "two clients are watching the status of {string}", %{args: [title]} = context do
    assert World.project(context, title).root == context.cwd
    context = context |> shared_answers() |> show(true) |> upstream_moves() |> record_git()
    parent = self()
    cwd = context.cwd

    for name <- [:one, :two] do
      spawn_link(fn ->
        HalC2.Vcs.Watch.subscribe(cwd, self())
        send(parent, {:ready, name})

        receive do
          {:hal_c2_vcs, _, event} -> send(parent, {:got, name, event})
        end
      end)
    end

    assert_receive {:ready, :one}
    assert_receive {:ready, :two}
    context
  end

  step "the MC fetches {string} once", %{args: [_title]} = context do
    fetches =
      context.git_log
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.filter(&(&1 =~ " fetch "))

    assert length(fetches) == 1
    context
  end

  step "both clients receive the result", context do
    assert_receive {:got, :one, %{"_tag" => "remoteUpdated"}}
    assert_receive {:got, :two, %{"_tag" => "remoteUpdated"}}
    context
  end

  # --- background settings and the host ----------------------------------------------------------------

  step "background work is paused for {string} by the user's background activity settings",
       %{args: [title]} = context do
    assert World.project(context, title).root == context.cwd
    published(context, "feature/tax")

    context =
      World.cli_rules(context, [
        %{
          "args" => ["pr list", "--head feature/tax"],
          "stdout" => [pr(42, "feature/tax", "OPEN", false)]
        }
      ])

    # No client is in front: nothing wants the checkout's status.
    context = context |> works_on("feature/tax") |> shared_answers() |> show(false)
    Map.put(context, :asked_before, asked_any(context))
  end

  step "a thread's turn ends in {string}", %{args: [title]} = context do
    assert World.project(context, title).root == context.cwd
    turn_ends(context)
  end

  step "the host is not asked about the pull request", context do
    assert asked_any(context) == context.asked_before
    context
  end

  # --- a slow pull request lookup --------------------------------------------------------------------------

  step "the host is slow to answer the pull request lookup for {string}",
       %{args: [branch]} = context do
    published(context, branch)
    context = context |> shared_answers() |> show(true)

    World.cli_rules(context, [
      %{
        "args" => ["pr list", "--head #{branch}"],
        "sleep" => 2,
        "stdout" => [pr(42, branch, "OPEN", false)]
      }
    ])
  end

  step "the user changes {string} while the lookup is still waiting", %{args: [path]} = context do
    HalC2.Vcs.Watch.turn_ended(context.cwd, fn _ -> true end)
    %{lookup: {_ref, _again, pid}} = :sys.get_state(watcher(context))
    File.mkdir_p!(Path.dirname(Path.join(context.cwd, path)))
    File.write!(Path.join(context.cwd, path), "export const cart = 1\n")
    HalC2.Vcs.Watch.refresh(context.cwd)
    Map.put(context, :lookup_pid, pid)
  end

  step "the status shows the change to {string} before the lookup answers",
       %{args: [path]} = context do
    {event, context} =
      World.await_vcs(context, fn event ->
        event["_tag"] == "localUpdated" and
          Enum.any?(event["local"]["workingTree"]["files"], &(&1["path"] == path))
      end)

    assert event["local"]["hasWorkingTreeChanges"]
    # The lookup is still waiting on the host.
    assert Process.alive?(context.lookup_pid)
    down = Process.monitor(context.lookup_pid)
    assert_receive {:DOWN, ^down, :process, _, _}, 10_000
    context
  end

  # --- automatic pull of a watched checkout ----------------------------------------------------------------

  # The steps for the other states are in files/removing-and-listing-projects.
  step ~r/^"(?<title>[^"]+)" (?<state>is a clean checkout of its default branch with commits the upstream lacks|is a clean checkout of its default branch)$/,
       %{args: [_title, state]} = context do
    if state =~ "with commits", do: World.commit!(context.cwd, %{"mine.ts" => "1\n"}, "Only here")
    Map.put(context, :head_before, git(context, ~w(rev-parse HEAD)))
  end

  step "the fetch finds the upstream has new commits", context do
    context = context |> shared_answers() |> show(true) |> upstream_moves()
    context = Map.put(context, :upstream_head, World.git!(context.bare, ~w(rev-parse main)))
    assert {:fetch, _} = elapse(context)
    # The watcher has handled the fetch (and any pull) once it answers.
    _ = :sys.get_state(watcher(context))
    assert git(context, ~w(rev-parse origin/main)) == context.upstream_head
    context
  end

  step "{string} is fast-forwarded", %{args: [_title]} = context do
    head = git(context, ~w(rev-parse HEAD))
    assert head == git(context, ~w(rev-parse origin/main))
    refute head == context.head_before
    context
  end

  # --- which pull request is the branch's (`HalC2.PullRequests.Head`) ------------------------

  defp fork_pr(number, branch, owner),
    do:
      Map.merge(pr(number, branch, "OPEN", false), %{
        "url" => "https://github.com/acme/shop/pull/#{number}",
        "isCrossRepository" => true,
        "headRepositoryOwner" => %{"login" => owner},
        "headRepository" => %{"name" => "shop"}
      })

  defp head_prs(context, branch, prs),
    do: World.cli_rules(context, [%{"args" => ["pr list", "--head #{branch}"], "stdout" => prs}])

  # The thread "work" on `branch`, after a discovery sweep.
  defp discovered(context, branch) do
    Mc.ensure({HalC2.PullRequests.Discovery, interval: nil})

    context =
      World.command(context, %{
        "type" => "thread.metadata.update",
        "threadId" => World.thread_id(context, "work"),
        "branch" => branch
      })

    assert {:ok, _} = context.reply
    HalC2.Streams.flush_shell(World.thread_id(context, "work"))
    :ok = HalC2.PullRequests.Discovery.sweep()
    HalC2.Streams.flush_shell(World.thread_id(context, "work"))
    discovery_idle()
    World.thread(context, "work")
  end

  step "{string} is pushed to {string} in the user's repository",
       %{args: [branch, remote]} = context do
    git(context, ["checkout", "-q", "-b", branch])
    git(context, ["push", "-q", "-u", remote, "HEAD"])
    context
  end

  step "an open pull request on the host comes from a {string} branch of someone else's fork",
       %{args: [branch]} = context do
    head_prs(context, branch, [fork_pr(77, branch, "someone")])
  end

  step "{string} was cut from {string} and still tracks it",
       %{args: [branch, upstream]} = context do
    git(context, ["checkout", "-q", "-b", branch, "--track", upstream])
    context
  end

  step "an old pull request once merged {string} into another branch",
       %{args: [branch]} = context do
    head_prs(context, branch, [
      Map.put(pr(5, branch, "MERGED", false), "baseRefName", "release")
    ])
  end

  step "the thread is not settled because of that old pull request", context do
    branch = git(context, ~w(branch --show-current))
    thread = discovered(context, branch)
    assert thread["branchPullRequest"] == nil
    assert World.row(context, "work")["settledOverride"] in [nil, "active"]
    context
  end

  step ~r/^the remotes (?<remotes>.+) hold a branch "(?<branch>[^"]+)"$/,
       %{args: [remotes, branch]} = context do
    for remote <- Regex.scan(~r/"([^"]+)"/, remotes, capture: :all_but_first) |> List.flatten() do
      if remote == "origin",
        do: git(context, ["push", "-q", "origin", "HEAD:refs/heads/#{branch}"]),
        else: git(context, ["remote", "add", remote, "git@github.com:me/shop.git"])

      git(context, ["update-ref", "refs/remotes/#{remote}/#{branch}", "HEAD"])
    end

    context
  end

  # One from the repository's own branch, one from the user's fork "me/shop".
  step "a pull request is open on the host for {string}", %{args: [branch]} = context do
    head_prs(context, branch, [pr(42, branch, "OPEN", false), fork_pr(43, branch, "me")])
  end

  step "the status carries that pull request, found through {string}",
       %{args: [remote]} = context do
    number = if remote == "origin", do: 42, else: 43
    assert %{"number" => ^number} = status(context)["pr"]
    context
  end

  step "{string} was pushed to the remote {string} without setting an upstream",
       %{args: [branch, remote]} = context do
    git(context, ["remote", "add", remote, "git@github.com:me/shop.git"])
    git(context, ["checkout", "-q", "-b", branch])
    git(context, ["update-ref", "refs/remotes/#{remote}/#{branch}", "HEAD"])
    context
  end

  step "an open pull request on {string} comes from {string} on that fork",
       %{args: ["origin", branch]} = context do
    head_prs(context, branch, [pr(42, branch, "OPEN", false), fork_pr(43, branch, "me")])
    |> Map.put(:expected_pr, 43)
  end

  step "the status carries that pull request", context do
    number = context[:expected_pr] || 42
    assert %{"number" => ^number, "state" => "open"} = status(context)["pr"]
    context
  end

  step "the pull request is not linked to the thread until the user links it", context do
    branch = git(context, ~w(branch --show-current))
    assert discovered(context, branch)["branchPullRequest"] == nil
    context
  end

  step "the only remote of {string} is named {string}", %{args: [title, remote]} = context do
    assert World.project(context, title).root == context.cwd
    git(context, ["remote", "rename", "origin", remote])
    Map.put(context, :remote, remote)
  end

  step "an open pull request on {string} comes from {string}",
       %{args: [remote, branch]} = context do
    git(context, ["checkout", "-q", "-b", branch])
    git(context, ["push", "-q", "-u", remote, "HEAD"])
    head_prs(context, branch, [pr(42, branch, "OPEN", false)])
  end

  step "committing, pushing and opening a pull request from {string} uses it instead of opening another",
       %{args: [branch]} = context do
    assert git(context, ~w(branch --show-current)) == branch
    File.write!(Path.join(context.cwd, "tax.ts"), "export const tax = 2\n")
    {events, context} = World.git_action(context, context.cwd, "commit_push_pr")
    assert %{"status" => "opened_existing", "number" => 42} = List.last(events)["result"]["pr"]
    assert World.cli_calls(context, "pr create") == []
    context
  end

  # --- the last pull request found, while the host cannot be reached ------------------------

  defp refresh(context) do
    {reply, context} = World.call(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    Map.put(context, :reply, reply)
  end

  step "status showed an open pull request for {string}", %{args: [branch]} = context do
    context = shared_answers(context)
    published(context, branch)
    context = context |> head_prs(branch, [pr(42, branch, "OPEN", false)]) |> refresh()
    assert %{"number" => 42} = status(context)["pr"]
    context
  end

  step "status showed an open pull request for {string} on the remote {string}",
       %{args: [branch, "origin"]} = context do
    context = shared_answers(context)
    git(context, ["checkout", "-q", "-b", branch])
    git(context, ["push", "-q", "-u", "origin", "HEAD"])
    context = context |> head_prs(branch, [pr(42, branch, "OPEN", false)]) |> refresh()
    assert %{"number" => 42} = status(context)["pr"]
    context
  end

  step ~r/^the host now (refuses or )?cannot be reached$/, context do
    branch = git(context, ~w(branch --show-current))
    offline = %{"stderr" => "error connecting to api.github.com\n", "exit" => 1}

    World.cli_rules(context, [
      Map.put(offline, "args", ["pr list", "--head #{branch}"]),
      Map.merge(offline, %{"args" => ["api graphql"], "stdin" => ["PullRequestListOpen"]})
    ])
  end

  step "the background status poll of {string} found the open pull request for {string} in the repository's open list",
       %{args: [title, branch]} = context do
    assert World.project(context, title).root == context.cwd
    context = shared_answers(context)
    published(context, branch)

    context =
      World.cli_rules(context, %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestListOpen"],
        "pulls" => [pr(42, branch, "OPEN", false)]
      })

    context = context |> fetch_interval(30) |> show(true)
    assert %{"number" => 42} = fetch_now(context)
    # Matched from the open list: the branch alone was never asked.
    assert asked(context, branch) == 0
    Map.put(context, :pr_branch, branch)
  end

  step "the status's automatic fetch runs after what the host said has gone stale", context do
    lists = length(World.cli_calls(context, "api graphql"))
    # The open list is believed for 30 seconds.
    pass(context, 30_000)
    pr = fetch_now(context)
    assert length(World.cli_calls(context, "api graphql")) > lists
    Map.put(context, :reply, {:ok, %{"pr" => pr}})
  end

  step "status is read for {string} again", %{args: [title]} = context do
    assert World.project(context, title).root == context.cwd
    refresh(context)
  end

  step "a change in {string} is committed and status is read again",
       %{args: [title]} = context do
    assert World.project(context, title).root == context.cwd
    File.write!(Path.join(context.cwd, "tax.ts"), "export const tax = 3\n")

    {events, context} =
      World.git_action(context, context.cwd, "commit", %{"commitMessage" => "Tax"})

    assert %{"kind" => "action_finished"} = List.last(events)
    refresh(context)
  end

  step "the user refreshes pull requests by hand and status is read again", context do
    {{:ok, _}, context} = World.call(context, "pullRequests.invalidate", %{})
    refresh(context)
  end

  step "the status still carries that pull request", context do
    assert %{"number" => 42, "state" => "open"} = status(context)["pr"]
    context
  end

  step "the branch's remote is changed to a different repository and status is read again",
       context do
    git(context, ["remote", "set-url", "origin", "git@github.com:acme/elsewhere.git"])
    refresh(context)
  end

  # --- upstreams, branch names and remotes git reports in its own spellings --------------

  step "the current branch tracks the local branch {string}", %{args: [upstream]} = context do
    git(context, ["checkout", "-q", "-b", "feature/tax"])
    git(context, ["checkout", "-q", upstream])
    World.commit!(context.cwd, %{"main-only.ts" => "1\n"}, "Main moves on")
    git(context, ["checkout", "-q", "feature/tax"])
    World.commit!(context.cwd, %{"tax.ts" => "1\n"}, "Add tax")
    git(context, ["branch", "-q", "--set-upstream-to", upstream])
    Map.put(context, :branch, "feature/tax")
  end

  step "the user checks sync status", context do
    {reply, context} = World.call(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    Map.put(context, :reply, reply)
  end

  step "the upstream is {string} with its ahead and behind counts",
       %{args: [upstream]} = context do
    assert HalC2.Git.upstream(context.cwd, context.branch) == %{remote: nil, ref: upstream}

    assert %{
             "hasUpstream" => true,
             "upstreamRef" => ^upstream,
             "aheadCount" => 1,
             "behindCount" => 1
           } = status(context)

    context
  end

  step "the user checks status on branch {string}", %{args: [branch]} = context do
    git(context, ["checkout", "-q", "-b", branch])
    {reply, context} = World.call(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    Map.put(context, :reply, reply)
  end

  step "the branch is shown as {string} with HEAD attached", %{args: [branch]} = context do
    assert HalC2.Git.current_branch(context.cwd) == branch
    assert status(context)["refName"] == branch
    context
  end

  # The lookup reads the counts, then waits at a gate for the host while the agent merges.
  step "an agent merged the upstream branch and an older pull request lookup is pending",
       context do
    git(context, ["checkout", "-q", "-b", "feature/tax"])
    World.commit!(context.cwd, %{"tax.ts" => "1\n"}, "Add tax")
    git(context, ~w(push -q -u origin HEAD))
    other = Mc.tmp_dir(context.mc, "other")
    World.git!(other, ["clone", "-q", "-b", "feature/tax", context.bare, "."])

    World.git!(
      other,
      ~w(-c user.email=o@example.com -c user.name=O commit -q --allow-empty -m upstream)
    )

    World.git!(other, ~w(push -q origin HEAD))
    git(context, ~w(fetch -q origin))
    World.commit!(context.cwd, %{"rate.ts" => "1\n"}, "Add rate")

    context = context |> shared_answers() |> show(true)
    assert {context.vcs.remote["aheadCount"], context.vcs.remote["behindCount"]} == {1, 1}
    Application.put_env(:hal_c2, :auto_actions, false)
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :auto_actions) end)

    gate = Path.join(Mc.tmp_dir(context.mc, "gate"), "lookup")
    {_, 0} = System.cmd("mkfifo", [gate])

    context =
      World.cli_rules(context, [
        %{
          "args" => ["pr list", "--head feature/tax"],
          "run" => "cat '#{gate}' > /dev/null",
          "stdout" => [pr(42, "feature/tax", "OPEN", false)]
        }
      ])

    HalC2.Vcs.Watch.turn_ended(context.cwd, fn _ -> true end)
    %{lookup: {_ref, _again, pid}} = :sys.get_state(watcher(context))
    # Opening the gate to write waits until the lookup reads it: its counts are read.
    {:ok, gate} = File.open(gate, [:write, :raw])
    # The reads this end and the client coming back started land before the merge: one
    # still running would publish the merge's counts now, before the turn ends, and the
    # turn's own read would then find nothing new to send.
    HalC2.Test.VcsWatch.settle(watcher(context))
    git(context, ~w(merge -q --no-edit origin/feature/tax))
    Map.merge(context, %{late_lookup: pid, gate: gate})
  end

  step "the turn ends", context do
    cond do
      context[:counted_provider] -> HalC2.Steps.Providers.TurnUsage.end_turn(context)
      # A Grok turn its scenario holds open ends with its answer.
      context[:grok_open] -> HalC2.Steps.Providers.GrokWork.answered(context)
      true -> World.run_turn(context, context.thread_title, "write notes.md")
    end
  end

  step "the latest local ahead and behind counts appear immediately", context do
    {event, context} =
      World.await_vcs(context, fn event ->
        event["_tag"] == "remoteUpdated" and
          {event["remote"]["aheadCount"], event["remote"]["behindCount"]} == {2, 0}
      end)

    assert event["remote"]["hasUpstream"]
    assert Process.alive?(context.late_lookup)
    context
  end

  step "the late lookup cannot replace them with stale counts", context do
    # The lookup that follows the late one answers at once.
    context =
      World.cli_rules(context, [
        %{
          "args" => ["pr list", "--head feature/tax"],
          "stdout" => [pr(42, "feature/tax", "OPEN", false)]
        }
      ])

    down = Process.monitor(context.late_lookup)
    File.close(context.gate)
    assert_receive {:DOWN, ^down, :process, _, _}, 10_000
    # The late lookup's answer is handled before its end: its pull request is held.
    state = :sys.get_state(watcher(context))
    assert %{"number" => 42} = state.remote["pr"]
    assert {state.remote["aheadCount"], state.remote["behindCount"]} == {2, 0}

    with %{lookup: {_ref, _again, pid}} <- state do
      down = Process.monitor(pid)
      assert_receive {:DOWN, ^down, :process, _, _}, 10_000
    end

    remote = :sys.get_state(watcher(context)).remote
    assert {remote["aheadCount"], remote["behindCount"]} == {2, 0}
    context
  end

  step "the repository fetches from {string}", %{args: [url]} = context do
    git(context, ["remote", "set-url", "origin", url])
    context
  end

  step "the MC identifies the remote", context do
    Map.put(context, :remote, HalC2.PullRequests.Discovery.remote(context.cwd))
  end

  # Only SSH spells a host before a colon (`host:path`); every other transport is a URL.
  step "it recognizes SSH with host {string}", %{args: [host]} = context do
    assert %{host: ^host, repository: "repo"} = context.remote
    context
  end

  step "origin lists a GitHub URL followed by a GitLab mirror", context do
    # The mirror is served from a bare repository of its own (`World.github_remote/3`).
    remotes = context.bare |> Path.dirname() |> Path.dirname()
    mirror = Path.join([remotes, "@gitlab.com", "mirror", Path.basename(context.bare)])
    File.mkdir_p!(Path.dirname(mirror))
    World.git!(remotes, ["init", "-q", "--bare", "-b", "main", mirror])
    repository = context.repository |> String.split("/") |> List.last()

    git(context, [
      "remote",
      "set-url",
      "--add",
      "origin",
      "git@gitlab.com:mirror/#{repository}.git"
    ])

    published(context, "feature/tax")

    World.cli_rules(context, [
      %{
        "args" => ["pr list", "--head feature/tax"],
        "stdout" => [pr(42, "feature/tax", "OPEN", false)]
      }
    ])
  end

  step "the user checks the current branch", context do
    {reply, context} = World.call(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    Map.put(context, :reply, reply)
  end

  step "the branch still shows its GitHub pull request", context do
    assert %{"number" => 42, "url" => "https://github.com/acme/shop/pull/42"} =
             status(context)["pr"]

    context
  end

  # --- the MC's own environment ----------------------------------------------------------

  step "the MC's own environment has GIT_DIR or GIT_WORK_TREE pointing at another repository",
       context do
    decoy = Mc.tmp_dir(context.mc, "decoy")
    World.git!(decoy, ["init", "-q", "-b", "decoy-branch"])
    World.commit!(decoy, %{"decoy.txt" => "1\n"}, "Decoy")

    previous = for name <- ~w(GIT_DIR GIT_WORK_TREE), do: {name, System.get_env(name)}
    System.put_env("GIT_DIR", Path.join(decoy, ".git"))
    System.put_env("GIT_WORK_TREE", decoy)

    ExUnit.Callbacks.on_exit(fn ->
      for {name, value} <- previous,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    Map.put(context, :decoy, decoy)
  end

  step "the MC runs git commands for a project checkout", context do
    {reply, context} = World.call(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    Map.put(context, :reply, reply)
  end

  step "inherited Git repository override variables are cleared so commands operate on the project's own repository",
       context do
    # Not `git/2`, which drops the decoy variables itself: the MC's git is under test.
    assert {:ok, %{out: branch}} = HalC2.Git.run(context.cwd, ~w(branch --show-current))
    branch = String.trim(branch)
    refute branch == "decoy-branch"
    assert status(context)["refName"] == branch

    assert {:ok, %{status: 0, out: out}} =
             HalC2.Git.run(context.cwd, ~w(rev-parse --show-toplevel))

    assert String.trim(out) == Path.expand(context.cwd) or
             Path.basename(String.trim(out)) == Path.basename(context.cwd)

    context
  end

  step "command-specific Git environment variables passed explicitly still apply", context do
    git_dir = Path.join(context.decoy, ".git")

    assert {:ok, %{status: 0, out: out}} =
             HalC2.Git.run(context.cwd, ~w(rev-parse --absolute-git-dir),
               env: [{"GIT_DIR", git_dir}]
             )

    # Git prints the resolved path (the tmp folder sits behind a link).
    assert Path.basename(Path.dirname(String.trim(out))) == Path.basename(context.decoy)
    context
  end

  # The fake Claude runs the git it is told to as a child, as Claude runs a shell command.
  step "an agent commits its work in {string}", %{args: [project]} = context do
    root = World.project(context, project).root
    heads = Map.new([root, context.decoy], &{&1, head(&1)})
    context = World.fake_providers(context)
    text = "run git commit --allow-empty -m Agent-work"
    context = World.launch_on(context, "Agent commits", "claudeAgent", text)
    World.await_runs(context, "Agent commits", ["completed"])
    Map.put(context, :heads_before, heads)
  end

  step "the commit is on the branch of {string}", %{args: [project]} = context do
    root = World.project(context, project).root

    # The agent's reply is what its git printed, which says why when it failed.
    assert subject(root) == "Agent-work", inspect(World.replies(context, "Agent commits"))
    assert head(root, "HEAD~1") == context.heads_before[root]
    context
  end

  step "the other repository has no new commit", context do
    assert head(context.decoy) == context.heads_before[context.decoy]
    context
  end

  # Read as the MC reads a repository, whatever its environment names.
  defp head(root, rev \\ "HEAD"), do: read_git(root, ["rev-parse", rev])
  defp subject(root), do: read_git(root, ~w(log -1 --format=%s))

  defp read_git(root, args) do
    assert {:ok, %{status: 0, out: out}} = HalC2.Git.run(root, args)
    String.trim(out)
  end

  # --- how often status reads git (upstream #34460, #33423, #29155, #36870, #23134) ------

  defp git_calls(context), do: context.git_log |> File.read!() |> String.split("\n", trim: true)

  # Calls to `git status` that look at untracked files (those that leave them out read
  # only the branch).
  defp untracked_scans(context) do
    Enum.filter(
      git_calls(context),
      &((&1 =~ ~r/ status / and not String.contains?(&1, "--untracked-files=no")) or
          &1 =~ ~r/ ls-files .*--others/)
    )
  end

  defp listings(context),
    do: Enum.filter(git_calls(context), &String.contains?(&1, "--untracked-files=all"))

  defp put_env(key, value) do
    previous = Application.get_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)

    ExUnit.Callbacks.on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, key, previous),
        else: Application.delete_env(:hal_c2, key)
    end)
  end

  defp status_files(context),
    do: Map.new(status(context)["workingTree"]["files"], &{&1["path"], &1})

  step "listing the untracked files of {string} failed because there were too many",
       %{args: [title]} = context do
    assert World.project(context, title).root == context.cwd
    Mc.ensure(HalC2.Vcs.UntrackedFailures)
    clock = :atomics.new(1, signed: true)
    put_env(:vcs_clock, fn -> :atomics.get(clock, 1) end)

    World.commit!(context.cwd, %{"cart.ts" => "one\n"}, "Add the cart")
    File.write!(Path.join(context.cwd, "cart.ts"), "one\ntwo\n")
    vendor = Path.join(context.cwd, "vendor")
    File.mkdir_p!(vendor)

    for n <- 1..300,
        do: File.write!(Path.join(vendor, "package-#{n}-with-a-long-name.js"), "x\n")

    # Listed one by one the untracked files print past the limit; collapsed they fit.
    put_env(:vcs_status_limits, max_bytes: 4_000)
    context = refresh(context)
    assert status(context)["workingTree"]["files"] |> Enum.any?(&(&1["path"] == "vendor/"))
    Map.put(context, :vcs_clock, clock)
  end

  step "the MC refreshes the status of {string} again", %{args: [title]} = context do
    assert World.project(context, title).root == context.cwd
    context |> record_git() |> refresh()
  end

  step "it does not list the untracked files again for a while", context do
    assert listings(context) == []
    :atomics.add(context.vcs_clock, 1, 59_999)
    context = refresh(context)
    assert listings(context) == [], "listed again before a minute passed"
    :atomics.add(context.vcs_clock, 1, 1)
    context = refresh(context)
    assert length(listings(context)) == 1, "not listed again after a minute"
    # It failed again, so the next try waits longer.
    :atomics.add(context.vcs_clock, 1, 60_000)
    context = refresh(context)
    assert length(listings(context)) == 1, "listed again a minute after the second failure"
    context
  end

  step "the branch totals are still shown for tracked changes", context do
    assert %{"insertions" => 1, "deletions" => 0} = status_files(context)["cart.ts"]
    assert status(context)["hasWorkingTreeChanges"]
    context
  end

  step "the folder {string} has a .git file pointing at a git folder that no longer exists",
       %{args: [name]} = context do
    folder = Path.join(Mc.tmp_dir(context.mc, "trees"), name)
    File.mkdir_p!(folder)
    gone = Path.join(Path.dirname(folder), "gone/.git/worktrees/#{name}")
    File.write!(Path.join(folder, ".git"), "gitdir: #{gone}\n")
    Map.put(context, :folder, folder)
  end

  step "the MC reads the status of {string} with git 2.56 or later", context do
    {version, 0} = System.cmd("git", ["version"])
    [major, minor] = Regex.run(~r/(\d+)\.(\d+)/, version, capture: :all_but_first)

    # An older git words the failure as before; it then stands in for 2.56 with its words.
    if {String.to_integer(major), String.to_integer(minor)} < {2, 56} do
      script = Path.join(Mc.tmp_dir(context.mc, "git-2.56"), "git")

      File.write!(script, """
      #!/bin/sh
      echo "fatal: gitfile does not point to a valid repository: $PWD/.git" >&2
      exit 128
      """)

      File.chmod!(script, 0o755)
      put_env(:git_command, script)
    end

    {_, 128} = System.cmd("git", ["status"], cd: context.folder, stderr_to_stdout: true)
    {reply, context} = World.call(context, "vcs.refreshStatus", %{"cwd" => context.folder})
    Map.put(context, :reply, reply)
  end

  step "{string} is treated as a folder that is not a repository", context do
    assert %{"isRepo" => false, "refName" => nil, "hasWorkingTreeChanges" => false} =
             status(context)

    context
  end

  step "the MC refreshes Git status and fetching leaves all refs unchanged", context do
    assert git(context, ~w(rev-parse --abbrev-ref @{upstream})) =~ "origin/"
    refs = git(context, ~w(show-ref --head))
    context = context |> record_git() |> refresh()
    assert Enum.any?(git_calls(context), &(&1 =~ ~r/ fetch /)), "the refresh did not fetch"
    assert git(context, ~w(show-ref --head)) == refs
    context
  end

  step "the MC reads local status only once", context do
    assert {:ok, %{"hasUpstream" => true}} = context.reply
    assert [_] = Enum.filter(git_calls(context), &(&1 =~ ~r/ status /))
    context
  end

  step "Git status includes untracked files and reports none", context do
    assert git(context, ~w(status --porcelain --untracked-files=all)) == ""
    record_git(context)
  end

  step "the MC computes branch totals", context do
    refresh(context)
  end

  step "it performs no further scan for untracked files", context do
    assert %{"hasWorkingTreeChanges" => false} = status(context)
    assert [_one] = untracked_scans(context)
    context
  end

  step "a repository has {string} in Git config and a new untracked file exists",
       %{args: [setting]} = context do
    [key, value] = String.split(setting, "=", parts: 2)
    git(context, ["config", key, value])
    File.write!(Path.join(context.cwd, "notes.md"), "# Notes\nFirst\n")
    assert git(context, ~w(status --porcelain)) == ""
    context
  end

  step "the MC reads working-tree status", context do
    refresh(context)
  end

  step "the status includes the untracked file so Commit reflects the change", context do
    assert status(context)["hasWorkingTreeChanges"]
    assert %{"insertions" => 2, "deletions" => 0} = status_files(context)["notes.md"]
    context
  end

  # --- untracked files too big to count (upstream #34916, hal-c2#3193) --------------------

  step "a repository has untracked files whose total size exceeds 256 MiB", context do
    File.write!(Path.join(context.cwd, "notes.md"), "# Notes\nFirst\n")
    for n <- 1..3, do: sparse(context, "disk-#{n}.img", 100)
    context
  end

  step "the MC computes branch change totals", context do
    refresh(context)
  end

  step "it skips counting those oversized untracked files and reports the totals as unavailable instead of timing out",
       context do
    assert %{"branchChangesUnavailable" => true, "hasWorkingTreeChanges" => true} =
             status = status(context)

    refute Map.has_key?(status, "branchChanges")

    assert for({path, f} <- status_files(context), do: {path, f["insertions"]}) |> Enum.sort() ==
             [{"disk-1.img", 0}, {"disk-2.img", 0}, {"disk-3.img", 0}, {"notes.md", 0}]

    context
  end

  # More copies than the 500 untracked files that are read, and more than 256 MiB of them.
  step ~r/^unstaged files corresponding to staged deletions \(git rm --cached\) are not counted against the untracked budget$/,
       context do
    for n <- 1..3, do: File.rm!(Path.join(context.cwd, "disk-#{n}.img"))
    kept = for n <- 1..501, into: %{}, do: {"kept/#{n}.txt", "kept\n"}
    World.commit!(context.cwd, kept, "Add what is kept")
    git(context, ~w(rm -q -r --cached kept))
    sparse(context, "kept/1.txt", 300)

    context = refresh(context)
    assert %{"branchChanges" => %{"insertions" => _}} = status = status(context)
    refute Map.has_key?(status, "branchChangesUnavailable")
    assert %{"insertions" => 2} = status_files(context)["notes.md"]
    context
  end

  # A file of `mib` MiB that takes no room on the disk.
  defp sparse(context, file, mib) do
    File.open!(Path.join(context.cwd, file), [:write, :raw], fn io ->
      {:ok, _} = :file.position(io, mib * 1024 * 1024)
      :ok = :file.truncate(io)
    end)
  end
end
