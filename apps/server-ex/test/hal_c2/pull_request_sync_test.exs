defmodule HalC2.PullRequestSyncTest do
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.{Entities, Settlement}
  alias HalC2.Projection.PullRequests, as: Links
  alias HalC2.PullRequests.{Discovery, Sync}

  @moduletag :tmp_dir
  @fake_gh Path.expand("../support/fake_gh.py", __DIR__)
  @url "https://github.com/acme/widgets/pull/"

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    previous = Application.get_env(:hal_c2, :gh_command)
    Application.put_env(:hal_c2, :gh_command, @fake_gh)
    System.put_env("FAKE_GH_RULES", Path.join(dir, "rules.json"))
    System.put_env("FAKE_GH_LOG", Path.join(dir, "gh.log"))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :gh_command, previous),
        else: Application.delete_env(:hal_c2, :gh_command)

      System.delete_env("FAKE_GH_RULES")
      System.delete_env("FAKE_GH_LOG")
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    :ok = HalC2.Shell.subscribe(self())

    root = Path.join(dir, "p1")
    File.mkdir_p!(root)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: root)

    {_, 0} =
      System.cmd("git", ~w(remote add origin https://github.com/acme/widgets.git), cd: root)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "title" => "p1",
        "workspaceRoot" => root
      })

    await_row("p1", & &1)
    rules!(dir, [])
    %{dir: dir, root: root}
  end

  test "linking twice changes nothing, unlinked stack layers stay as tombstones, and syncs are not activity" do
    id = thread!("t-links")
    {:ok, _} = link(id, 5, "manual")
    before = current(id)

    {:ok, _} = link(id, 5, "agent", "#{@url}5?again")
    assert current(id).seq == before.seq
    assert [%{"source" => "manual", "url" => "#{@url}5"}] = pull_requests(id)

    snapshot = %{"state" => "open", "title" => "PR 5", "syncedAt" => Entities.now()}
    stack = %{"kind" => "native", "id" => "9", "layers" => [%{"number" => 5}, %{"number" => 6}]}
    {:ok, _} = sync_link(id, 5, snapshot, stack)
    assert current(id).updated_at == before.updated_at
    assert thread(id)["updatedAt"] == StreamState.get(before, "thread")[id]["updatedAt"]
    assert [%{"snapshot" => ^snapshot, "stack" => ^stack}] = pull_requests(id)

    # A layer of the stack is a tombstone once unlinked; only a user or agent brings it back.
    {:ok, _} = link(id, 6, "stack")
    {:ok, _} = unlink(id, 6)
    assert [_, %{"number" => 6, "source" => "stack-dismissed"}] = pull_requests(id)
    {:ok, _} = link(id, 6, "stack")
    assert [_, %{"number" => 6, "source" => "stack-dismissed"}] = pull_requests(id)
    {:ok, _} = link(id, 6, "manual")
    assert [_, %{"number" => 6, "source" => "manual"}] = pull_requests(id)

    # A pull request outside any stack is simply removed.
    {:ok, _} = link(id, 9, "manual")
    {:ok, _} = unlink(id, 9)
    assert [5, 6] == Enum.map(pull_requests(id), & &1["number"])
  end

  test "a read that started before the merge leaves a merged link merged" do
    id = thread!("t-unmerge")
    {:ok, _} = link(id, 5, "manual")
    merged = %{"state" => "merged", "title" => "PR 5", "syncedAt" => Entities.now()}
    {:ok, _} = sync_link(id, 5, merged, nil)
    before = current(id).seq

    {:ok, _} = sync_link(id, 5, %{"state" => "open", "title" => "PR 5"}, nil)
    assert current(id).seq == before
    assert [%{"snapshot" => ^merged}] = pull_requests(id)
  end

  test "a branch pull request is kept only while what it was found from holds", %{root: root} do
    id = thread!("t-branch", %{"branch" => "feature-5"})
    before = current(id)

    found = %{
      "projectId" => "p1",
      "repository" => "acme/widgets",
      "number" => 5,
      "url" => "#{@url}5"
    }

    expected = %{
      "workspaceRoot" => root,
      "branch" => "feature-5",
      "worktreePath" => nil,
      "linkedPullRequest" => nil,
      "branchPullRequest" => nil
    }

    {:ok, _} = sync_branch(id, expected, found)
    assert thread(id)["branchPullRequest"] == found
    assert current(id).updated_at == before.updated_at

    # Written from a stale view of the thread: refused.
    assert {:error, _} = sync_branch(id, expected, nil)
    assert thread(id)["branchPullRequest"] == found

    # A first manual link keeps the branch's pull request beside it.
    {:ok, _} = link(id, 9, "manual")

    assert [{5, "manual"}, {9, "manual"}] ==
             Enum.map(pull_requests(id), &{&1["number"], &1["source"]})
  end

  test "a thread's branch finds its pull request", %{dir: dir} do
    rules!(dir, [
      %{"repository" => "acme/widgets", "pulls" => [open_pull(5, "feature-5")]}
    ])

    id = thread!("t-discover", %{"branch" => "feature-5"})
    start_supervised!(HalC2.PullRequests.Branches)
    start_supervised!({Discovery, interval: nil})
    :ok = Discovery.sweep()

    assert thread(id)["branchPullRequest"] == %{
             "projectId" => "p1",
             "repository" => "acme/widgets",
             "number" => 5,
             "url" => "#{@url}5"
           }

    # The answer is believed for a while: another sweep does not ask again.
    await_row(id, & &1["branchPullRequest"])
    :ok = Discovery.sweep()
    assert length(graphql_calls(dir, "PullRequestListOpen")) == 1
    assert calls(dir, "pr list") == []
  end

  # Upstream #30563: `--track develop` records remote "." and merge `refs/heads/develop`,
  # which is the branch's base, not where it is published.
  test "a branch tracking a local branch is not given that branch's pull request",
       %{dir: dir, root: root} do
    git = fn args -> {_, 0} = System.cmd("git", args, cd: root, stderr_to_stdout: true) end
    git.(~w(-c user.name=t -c user.email=t@t commit -q --allow-empty -m init))
    git.(~w(branch develop))
    git.(~w(update-ref refs/remotes/origin/develop develop))
    git.(~w(switch -q -c feature-6 --track develop))

    develop = open_pull(9, "develop")

    rules!(dir, [
      %{"repository" => "acme/widgets", "pulls" => [develop]},
      %{"args" => ["pr list", "--head develop"], "stdout" => [develop]},
      %{"args" => ["pr list", "--head feature-6"], "stdout" => []}
    ])

    id = thread!("t-local-upstream", %{"branch" => "feature-6"})
    start_supervised!(HalC2.PullRequests.Branches)
    start_supervised!({Discovery, interval: nil})
    :ok = Discovery.sweep()

    assert thread(id)["branchPullRequest"] == nil
    assert pull_requests(id) == []
    assert calls(dir, "--head develop") == []

    # Its own pull request, once it has one, is still found under its own name.
    rules!(dir, [
      %{"args" => ["pr list", "--head feature-6"], "stdout" => [open_pull(6, "feature-6")]}
    ])

    {"project", project} = HalC2.Shell.row(node(), "p1")

    assert {:ok, %{"number" => 6, "state" => "open"}} =
             Discovery.branch_pull_request(project, Discovery.remote(root), root, "feature-6",
               fresh: true
             )
  end

  test "worktrees of one repository share one read of its open pull requests a sweep",
       %{dir: dir} do
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, 1_000_000)
    Application.put_env(:hal_c2, :github_clock, fn -> :atomics.get(clock, 1) end)
    on_exit(fn -> Application.delete_env(:hal_c2, :github_clock) end)

    rules!(dir, [
      %{"args" => ["pr list", "--head feature-9"], "stdout" => []},
      %{
        "repository" => "acme/widgets",
        "pulls" => for(n <- 1..8, do: open_pull(n, "feature-#{n}"))
      }
    ])

    ids =
      for n <- 1..9,
          do: thread!("t-#{n}", %{"branch" => "feature-#{n}", "worktreePath" => "/wt/#{n}"})

    start_supervised!(HalC2.PullRequests.Branches)
    start_supervised!({Discovery, interval: nil})
    :ok = Discovery.sweep()

    for {id, n} <- Enum.zip(Enum.take(ids, 8), 1..8),
        do: assert(await_row(id, & &1["branchPullRequest"])["branchPullRequest"]["number"] == n)

    # One read for the repository; the branch with no open pull request is asked about
    # once, and not again while nothing about its thread changes.
    assert length(graphql_calls(dir, "PullRequestListOpen")) == 1
    assert length(calls(dir, "pr list")) == 1

    :atomics.add(clock, 1, 61_000)
    :ok = Discovery.sweep()
    assert length(graphql_calls(dir, "PullRequestListOpen")) == 2
    assert length(calls(dir, "pr list")) == 1
    assert calls(dir, "/pulls") == []
  end

  test "a branch missing from a truncated open read is asked about again every sweep",
       %{dir: dir} do
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, 1_000_000)
    Application.put_env(:hal_c2, :github_clock, fn -> :atomics.get(clock, 1) end)
    on_exit(fn -> Application.delete_env(:hal_c2, :github_clock) end)

    rules!(dir, [%{"args" => ["pr list", "--head feature-9"], "stdout" => []}])
    thread!("t-truncated", %{"branch" => "feature-9"})

    # More open pull requests than one read takes in: the branch's could be past the cap.
    truncated = fn _cwd, _host, _repository -> {:ok, %{pulls: [], complete: false}} end
    start_supervised!({HalC2.PullRequests.Branches, fetch_open: truncated})
    start_supervised!({Discovery, interval: nil})

    :ok = Discovery.sweep()
    assert length(calls(dir, "pr list")) == 1

    # Past the branch's held "none": a complete read would let this sweep skip the
    # unchanged thread.
    :atomics.add(clock, 1, 5 * 60_000 + 1_000)
    :ok = Discovery.sweep()
    assert length(calls(dir, "pr list")) == 2
  end

  test "a branch whose pull request write is rejected is asked about again", %{dir: dir} do
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, 1_000_000)
    Application.put_env(:hal_c2, :github_clock, fn -> :atomics.get(clock, 1) end)
    on_exit(fn -> Application.delete_env(:hal_c2, :github_clock) end)

    open = %{"number" => 9, "url" => "#{@url}9", "state" => "OPEN", "headRefName" => "feature-9"}

    rules!(dir, [
      %{"repository" => "acme/widgets", "pulls" => []},
      %{"args" => ["pr list", "--head feature-9"], "stdout" => [open]}
    ])

    id = thread!("t-rejected", %{"branch" => "feature-9"})
    row = await_row(id, & &1)

    # The sweep sees a worktree the thread no longer has, so the write it decides on is
    # refused as stale.
    HalC2.Shell.put_row(id, {"thread", Map.put(row, "worktreePath", "/gone")})
    :ok = HalC2.Shell.sync()

    start_supervised!(HalC2.PullRequests.Branches)
    start_supervised!({Discovery, interval: nil})

    :ok = Discovery.sweep()
    assert length(calls(dir, "pr list")) == 1

    # Past the branch's held answer: nothing was written, so the unchanged thread is not
    # taken as answered.
    :atomics.add(clock, 1, 60_000 + 1_000)
    :ok = Discovery.sweep()
    assert length(calls(dir, "pr list")) == 2
  end

  test "a held answer that cannot be confirmed is asked about again the next sweep",
       %{dir: dir, root: root} do
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, 1_000_000)
    Application.put_env(:hal_c2, :github_clock, fn -> :atomics.get(clock, 1) end)
    on_exit(fn -> Application.delete_env(:hal_c2, :github_clock) end)

    merged = %{
      "number" => 5,
      "url" => "#{@url}5",
      "state" => "MERGED",
      "headRefName" => "feature-5",
      "mergedAt" => "2030-01-01T00:00:00Z"
    }

    answering = [
      %{"repository" => "acme/widgets", "pulls" => []},
      %{"args" => ["pr list", "--head feature-5"], "stdout" => [merged]}
    ]

    rules!(dir, answering)
    id = thread!("t-unconfirmed", %{"branch" => "feature-5"})
    start_supervised!(HalC2.PullRequests.Branches)

    # Another reader (a branch status) asked first, so discovery's answer is held, and
    # the read that would confirm it fails.
    assert {:ok, %{"number" => 5}} = HalC2.PullRequests.Branches.pull_request(root, "feature-5")
    :atomics.add(clock, 1, 1)

    rules!(dir, [
      %{"repository" => "acme/widgets", "pulls" => []},
      %{"args" => ["pr list", "--head feature-5"], "stderr" => "error\n", "exit" => 1}
    ])

    start_supervised!({Discovery, interval: nil})
    :ok = Discovery.sweep()
    assert thread(id)["branchPullRequest"] == nil

    # GitHub answers again once the failure's wait has passed.
    rules!(dir, answering)
    :atomics.add(clock, 1, 61_000)
    :ok = Discovery.sweep()
    assert %{"number" => 5} = thread(id)["branchPullRequest"]
  end

  # Upstream #34218: "develop" had a pull request long before the thread, which is not its.
  test "a pull request that finished before the thread was made is not the thread's",
       %{dir: dir, root: root} do
    finished = fn state, fields ->
      pull = %{"number" => 5, "url" => "#{@url}5", "state" => state, "headRefName" => "develop"}

      rules!(dir, [
        %{"repository" => "acme/widgets", "pulls" => []},
        %{"args" => ["pr list", "--head develop"], "stdout" => [Map.merge(pull, fields)]}
      ])
    end

    id = thread!("t-develop", %{"branch" => "develop"})
    start_supervised!({Discovery, interval: nil})

    for {state, at} <- [{"MERGED", "mergedAt"}, {"CLOSED", "closedAt"}] do
      finished.(state, %{at => "2026-09-01T00:00:00Z"})
      restart_discovery()
      assert thread(id)["branchPullRequest"] == nil
    end

    # HAL-C2 checked that pull request out onto the branch.
    {:ok, _} =
      HalC2.Vcs.write_config(root, ["config", "branch.develop.hal-c2-pull-request", "#{@url}5"])

    restart_discovery()
    assert %{"number" => 5} = shown = thread(id)["branchPullRequest"]
    refute Map.has_key?(shown, "closedAt")

    # A thread that shows it keeps it, and a new one on the branch does not take it.
    {_, 0} =
      System.cmd("git", ~w(config --unset branch.develop.hal-c2-pull-request), cd: root)

    other = thread!("t-develop-2", %{"branch" => "develop"})
    restart_discovery()
    assert thread(id)["branchPullRequest"] == shown
    assert thread(other)["branchPullRequest"] == nil
  end

  test "a pull request finished at a time the host does not say is the branch's as before",
       %{dir: dir} do
    pull = %{"number" => 5, "url" => "#{@url}5", "state" => "CLOSED", "headRefName" => "feature"}

    rules!(dir, [
      %{"repository" => "acme/widgets", "pulls" => []},
      %{"args" => ["pr list", "--head feature"], "stdout" => [pull]}
    ])

    id = thread!("t-timeless", %{"branch" => "feature"})
    start_supervised!({Discovery, interval: nil})
    :ok = Discovery.sweep()
    assert %{"number" => 5} = thread(id)["branchPullRequest"]
  end

  # A settled thread is swept only when it changes: one whose kept pull request could
  # not be read then is swept until it can be, so it does not keep it for good.
  test "a settled thread whose kept pull request could not be read is decided once it can be",
       %{dir: dir, root: root} do
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, 1_000_000)
    Application.put_env(:hal_c2, :github_clock, fn -> :atomics.get(clock, 1) end)
    on_exit(fn -> Application.delete_env(:hal_c2, :github_clock) end)

    branch_rules = [
      %{"repository" => "acme/widgets", "pulls" => []},
      %{"args" => ["pr list", "--head feature-6"], "stdout" => []}
    ]

    failing_summaries = %{
      "args" => ["api graphql"],
      "stdin" => ["PullRequestSummaries"],
      "stderr" => "error connecting to api.github.com\n",
      "exit" => 1
    }

    rules!(dir, branch_rules ++ [failing_summaries])
    id = thread!("t-settled-unread", %{"branch" => "feature-5"})

    kept = %{
      "projectId" => "p1",
      "repository" => "acme/widgets",
      "number" => 5,
      "url" => "#{@url}5"
    }

    expected = %{
      "workspaceRoot" => root,
      "branch" => "feature-5",
      "worktreePath" => nil,
      "linkedPullRequest" => nil,
      "branchPullRequest" => nil
    }

    {:ok, _} = sync_branch(id, expected, kept)
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => id})
    await_row(id, &(&1["settledOverride"] == "settled"))

    start_supervised!(HalC2.PullRequests.Branches)
    start_supervised!({Discovery, interval: nil})

    # The folder moves to a branch with no pull request while summaries cannot be read.
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "threadId" => id,
        "branch" => "feature-6"
      })

    await_row(id, &(&1["branch"] == "feature-6"))
    :ok = HalC2.Shell.sync()
    # The change's own run, queued behind the rows that set it off, has run.
    _ = :sys.get_state(Discovery)
    _ = :sys.get_state(Discovery)
    assert length(graphql_calls(dir, "PullRequestSummaries")) == 1
    assert thread(id)["branchPullRequest"] == kept

    # GitHub answers again: #5 is of feature-5, so the settled thread lets it go.
    rules!(dir, branch_rules ++ [summary_rule("MERGED", "2026-03-01T00:00:00Z")])
    :atomics.add(clock, 1, 5 * 60_000 + 1_000)
    :ok = Discovery.sweep()
    assert thread(id)["branchPullRequest"] == nil
  end

  # hal-c2#2640: the mark that brings the settled thread back lived only in memory.
  # A release upgrade from before the retry set (#2634) takes the running process
  # through `code_change/3`, as the release handler does.
  test "a discovery upgraded from before its retry set starts one and still sweeps" do
    start_supervised!(HalC2.PullRequests.Branches)
    start_supervised!({Discovery, interval: nil})

    :ok = :sys.suspend(Discovery)
    :sys.replace_state(Discovery, &Map.delete(&1, :retry))
    :ok = :sys.change_code(Discovery, Discovery, nil, nil)
    :ok = :sys.resume(Discovery)

    assert :sys.get_state(Discovery).retry == MapSet.new()
    assert :ok = Discovery.sweep()
  end

  describe "the threads linked to a pull request" do
    setup %{dir: dir} do
      rules!(dir, [stack_rule(404), summary_rule("OPEN", nil)])
      start_supervised!(HalC2.PullRequests.Refreshes)
      {:ok, _} = HalC2.PullRequests.Refreshes.subscribe(self())
      start_supervised!({Sync, interval: nil})
      # The start's own.
      assert_receive {:hal_c2_pull_request_refreshes, _, _}, HalC2.Test.Wait.ms()
      :ok
    end

    # What a client that reads when told shows after `fun`, and how often it was told.
    defp told(id, fun) do
      {:ok, _} = fun.()
      for _ <- 1..2, do: told_rows(id)
      :sys.get_state(HalC2.PullRequests.Refreshes)
      ref = Map.put(ref(5), "projectId", "p1")
      {:ok, %{"threads" => threads}} = HalC2.PullRequests.linked_threads(ref)
      {bumps(0), Enum.map(threads, &{&1["title"], &1["settled"], &1["archivedAt"] != nil})}
    end

    # The thread's row reaches the sync, which may write to the thread for it.
    defp told_rows(id) do
      :ok = HalC2.Streams.flush_shell(id)
      :sys.get_state(HalC2.Shell)
      for _ <- 1..3, do: :sys.get_state(Sync)
    end

    defp bumps(n) do
      receive do
        {:hal_c2_pull_request_refreshes, _, _} -> bumps(n + 1)
      after
        0 -> n
      end
    end

    test "are told to clients when a link or its thread changes, not when a sync reads" do
      id = thread!("t-told")
      command = &Orchestration.dispatch(Map.merge(%{"threadId" => id}, &1))

      assert {1, [{"t-told", false, false}]} = told(id, fn -> link(id, 5, "manual") end)
      assert [%{"snapshot" => %{"state" => "open"}}] = pull_requests(id)

      assert {0, [_]} = told(id, fn -> {:ok, Sync.sweep()} end)

      assert {1, [{"t-told", true, false}]} =
               told(id, fn -> command.(%{"type" => "thread.settle"}) end)

      assert {1, [{"t-told", false, false}]} =
               told(id, fn -> command.(%{"type" => "thread.unsettle"}) end)

      assert {1, [{"t-told", false, true}]} =
               told(id, fn -> command.(%{"type" => "thread.archive"}) end)

      assert {1, [_]} = told(id, fn -> command.(%{"type" => "thread.unarchive"}) end)
      assert {1, []} = told(id, fn -> unlink(id, 5) end)
      # A thread that links nothing is on no pull request.
      assert {0, []} = told(id, fn -> command.(%{"type" => "thread.settle"}) end)
    end

    test "are told to clients once a sync runs again" do
      id = thread!("t-down")
      assert {1, [_]} = told(id, fn -> link(id, 5, "manual") end)
      :ok = stop_supervised(Sync)
      {:ok, _} = unlink(id, 5)
      :ok = HalC2.Streams.flush_shell(id)
      assert bumps(0) == 0

      assert {1, []} = told(id, fn -> {:ok, start_supervised!({Sync, interval: nil})} end)
    end

    # A release upgrade from before clients were told of links (upstream #35865).
    test "are told to clients by a sync upgraded from before it did" do
      id = thread!("t-upgraded")
      assert {1, [_]} = told(id, fn -> link(id, 5, "manual") end)
      new = thread!("t-new")

      :ok = :sys.suspend(Sync)
      :sys.replace_state(Sync, &Map.delete(&1, :linked))
      :ok = :sys.change_code(Sync, Sync, nil, nil)
      :ok = :sys.resume(Sync)

      assert :sys.get_state(Sync).linked == %{}
      assert {1, [_, _]} = told(new, fn -> link(new, 5, "manual") end)
    end
  end

  test "a settled thread discovery could not decide is decided after a restart",
       %{dir: dir, root: root} do
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, 1_000_000)
    Application.put_env(:hal_c2, :github_clock, fn -> :atomics.get(clock, 1) end)
    on_exit(fn -> Application.delete_env(:hal_c2, :github_clock) end)

    branch_rules = [
      %{"repository" => "acme/widgets", "pulls" => []},
      %{"args" => ["pr list", "--head feature-6"], "stdout" => []}
    ]

    failing_summaries = %{
      "args" => ["api graphql"],
      "stdin" => ["PullRequestSummaries"],
      "stderr" => "error connecting to api.github.com\n",
      "exit" => 1
    }

    rules!(dir, branch_rules ++ [failing_summaries])
    id = thread!("t-settled-restart", %{"branch" => "feature-5"})

    kept = %{
      "projectId" => "p1",
      "repository" => "acme/widgets",
      "number" => 5,
      "url" => "#{@url}5"
    }

    expected = %{
      "workspaceRoot" => root,
      "branch" => "feature-5",
      "worktreePath" => nil,
      "linkedPullRequest" => nil,
      "branchPullRequest" => nil
    }

    {:ok, _} = sync_branch(id, expected, kept)
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => id})
    await_row(id, &(&1["settledOverride"] == "settled"))

    start_supervised!(HalC2.PullRequests.Branches)
    start_supervised!({Discovery, interval: nil})

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "threadId" => id,
        "branch" => "feature-6"
      })

    await_row(id, &(&1["branch"] == "feature-6"))
    :ok = HalC2.Shell.sync()
    _ = :sys.get_state(Discovery)
    _ = :sys.get_state(Discovery)
    assert thread(id)["branchPullRequest"] == kept

    # The MC restarts before GitHub answers again.
    :ok = stop_supervised(Discovery)
    start_supervised!({Discovery, interval: nil})

    rules!(dir, branch_rules ++ [summary_rule("MERGED", "2026-03-01T00:00:00Z")])
    :atomics.add(clock, 1, 5 * 60_000 + 1_000)
    :ok = Discovery.sweep()
    assert thread(id)["branchPullRequest"] == nil
    # Decided, so the next start has nothing of it to retry.
    assert HalC2.Store.metas(HalC2.Store.path(), "pr-discovery-retry:") == %{}
  end

  test "a fresh branch look-up asks the branch alone, not the repository's open list",
       %{dir: dir, root: root} do
    rules!(dir, [
      %{"repository" => "acme/widgets", "pulls" => [open_pull(5, "feature-5")]},
      %{
        "args" => ["pr list", "--head feature-5"],
        "stdout" => [
          %{"number" => 5, "url" => "#{@url}5", "state" => "OPEN", "headRefName" => "feature-5"}
        ]
      }
    ])

    start_supervised!(HalC2.PullRequests.Branches)
    {"project", project} = HalC2.Shell.row(node(), "p1")
    remote = Discovery.remote(root)

    assert {:ok, %{"number" => 5, "state" => "open"}} =
             Discovery.branch_pull_request(project, remote, root, "feature-5", fresh: true)

    assert graphql_calls(dir, "PullRequestListOpen") == []
    assert length(calls(dir, "pr list")) == 1
  end

  test "a branch's own look-up finds the repository's pull request past a fork's of the same name",
       %{root: root} do
    fork = %{
      "number" => 9,
      "url" => "#{@url}9",
      "state" => "OPEN",
      "headRefName" => "feature-5",
      "isCrossRepository" => true
    }

    own = %{"number" => 5, "url" => "#{@url}5", "state" => "MERGED", "headRefName" => "feature-5"}

    rules!(Path.dirname(root), [
      %{"args" => ["pr list", "--head feature-5"], "stdout" => [fork, own]}
    ])

    {"project", project} = HalC2.Shell.row(node(), "p1")
    remote = Discovery.remote(root)

    assert {:ok, %{"number" => 5, "state" => "merged"}} =
             Discovery.branch_pull_request(project, remote, root, "feature-5", fresh: true)

    # A fork's alone is not the branch's.
    rules!(Path.dirname(root), [
      %{"args" => ["pr list", "--head feature-5"], "stdout" => [fork]}
    ])

    assert {:ok, nil} =
             Discovery.branch_pull_request(project, remote, root, "feature-5", fresh: true)
  end

  test "a synced link brings its stack's other layers, but never one the user unlinked", %{
    dir: dir
  } do
    rules!(dir, [summary_rule("OPEN", nil), stack_rule()])
    start_supervised!({Sync, interval: nil})
    id = thread!("t-stack")
    {:ok, _} = link(id, 5, "manual")
    await_row(id, &match?([_], &1["pullRequests"]))

    :ok = Sync.sweep()

    assert [
             %{
               "number" => 5,
               "snapshot" => %{"state" => "open", "title" => "PR"},
               "stack" => stack
             },
             %{"number" => 6, "source" => "stack", "url" => "#{@url}6"}
           ] = pull_requests(id)

    assert %{"kind" => "native", "id" => "42", "layers" => [%{"number" => 5}, %{"number" => 6}]} =
             stack

    {:ok, _} = unlink(id, 6)
    await_row(id, &match?([_, %{"source" => "stack-dismissed"}], &1["pullRequests"]))
    Sync.request(%{"repository" => "acme/widgets", "number" => 5})
    :ok = Sync.sweep()

    assert [%{"number" => 5}, %{"number" => 6, "source" => "stack-dismissed"}] =
             pull_requests(id)
  end

  test "a layer put on top of a stack reaches the links of the layers below, in every thread", %{
    dir: dir
  } do
    rules!(dir, [stack_rule()])
    counted!(late_answer({:ok, "open"}))
    start_supervised!({Sync, interval: nil})
    [below, top] = for id <- ~w(t-below t-top), do: thread!(id)
    {:ok, _} = link(below, 5, "manual")
    sweeps!(3, [below, top])

    layers = fn id, number ->
      Enum.map(numbered(id, number)["stack"]["layers"], & &1["number"])
    end

    assert [[5, 6], [5, 6]] = for(number <- [5, 6], do: layers.(below, number))
    before = snapshots(below)

    # Only the new layer is asked about: nothing changed of the ones below it.
    rules!(dir, [stack_rule([5, 6, 7])])
    asked = length(calls(dir, "stacks?"))
    {:ok, _} = link(top, 7, "manual")
    sweeps!(1, [below, top])
    assert [[5, 6, 7], [5, 6, 7]] = for(number <- [5, 6], do: layers.(below, number))
    assert Enum.take(snapshots(below), 2) == before
    assert [%{"args" => args} | _] = Enum.drop(calls(dir, "stacks?"), asked)
    assert Enum.join(args, " ") =~ "stacks?pull_request=7"

    sweeps!(3, [below, top])

    for id <- [below, top] do
      assert [5, 6, 7] == id |> pull_requests() |> Enum.map(& &1["number"]) |> Enum.sort()
      for number <- 5..7, do: assert(layers.(id, number) == [5, 6, 7])
    end
  end

  test "only the host saying a pull request is in no stack takes its stack away", %{dir: dir} do
    rules!(dir, [stack_rule()])
    counted!(late_answer({:ok, "open"}))
    start_supervised!({Sync, interval: nil})
    id = thread!("t-stack-kept")
    {:ok, _} = link(id, 5, "manual")
    sweeps!(3, [id])
    shown = pull_requests(id)
    assert [%{"stack" => %{"layers" => [_, _]}}, %{"stack" => %{"layers" => [_, _]}}] = shown

    # Both pull requests change, so the stack of each is looked up again, by every sweep
    # until one is answered.
    counted!(Map.put(late_answer({:ok, "open"}), "title", "Renamed"))

    for answer <- [
          %{"stderr" => "HTTP 502: Bad Gateway", "exit" => 1},
          %{"stdout" => %{"message" => "Try again."}},
          %{"stdout" => [%{"id" => 42, "number" => 1}]}
        ] do
      rules!(dir, [Map.put(answer, "args", ["stacks?pull_request="])])
      asked = length(calls(dir, "stacks?"))
      sweeps!(1, [id])
      assert pull_requests(id) == shown
      assert length(calls(dir, "stacks?")) == asked + 2
    end

    rules!(dir, [stack_rule(404)])
    sweeps!(1, [id])

    assert [
             %{"stack" => nil, "snapshot" => %{"title" => "Renamed"}},
             %{"stack" => nil, "snapshot" => %{"title" => "Renamed"}}
           ] = pull_requests(id)
  end

  test "a read that sees a thread's oldest finished link reopened syncs it, though its row leaves it out",
       %{dir: dir} do
    id = many_finished!("t-many")
    rules!(dir, [stack_rule(404), reopened_rule()])
    pid = start_supervised!({Sync, interval: nil})

    Sync.seen([
      %{"host" => "github.com", "repository" => "acme/widgets", "number" => 1, "state" => "open"}
    ])

    # The cast, then the read it queues.
    _ = :sys.get_state(pid)
    _ = :sys.get_state(pid)

    assert %{"snapshot" => %{"state" => "open"}} =
             Enum.find(pull_requests(id), &(&1["number"] == 1))

    assert [_] = graphql_calls(dir, "PullRequestSummaries")
  end

  # Upstream #17729: another environment's word has this one look, and changes nothing.
  test "a state told of a pull request is checked once in five minutes and never written",
       %{dir: dir} do
    rules!(dir, [stack_rule(404)])
    id = thread!("t-told")
    {:ok, _} = link(id, 5, "manual")
    {:ok, _} = sync_link(id, 5, %{"state" => "open", "title" => "PR"}, nil)
    await_row(id, &match?([%{"snapshot" => %{"state" => "open"}}], &1["pullRequests"]))
    reader!(fn _ref -> late_answer({:ok, "open"}) end)
    sync = start_supervised!({Sync, interval: nil})
    tell = &asked(fn -> told!(sync, :told, Map.put(ref(5), "state", &1)) end)

    ago = fn ms ->
      :sys.replace_state(sync, fn state ->
        %{state | told: Map.new(state.told, fn {said, at} -> {said, at - ms} end)}
      end)
    end

    assert tell.("open") == []
    assert tell.("merged") == ["p1"]
    assert %{"state" => "open"} = numbered(id, 5)["snapshot"]
    # The same said again waits, however its repository is written; news does not.
    assert tell.("merged") == []

    assert asked(fn ->
             told!(
               sync,
               :told,
               Map.merge(ref(5), %{"repository" => "Acme/Widgets", "state" => "merged"})
             )
           end) == []

    assert tell.("closed") == ["p1"]
    ago.(5 * 60_000 - 5_000)
    assert tell.("merged") == []
    ago.(5_000)
    assert tell.("merged") == ["p1"]

    # Nothing is kept of what no thread here links.
    assert asked(fn -> told!(sync, :told, Map.put(ref(6), "state", "merged")) end) == []
    assert map_size(:sys.get_state(sync).told) == 1

    # A release upgrade of a Sync from before it was told anything.
    :ok = :sys.suspend(sync)
    :sys.replace_state(sync, &Map.delete(&1, :told))
    :ok = :sys.change_code(sync, Sync, nil, nil)
    :ok = :sys.resume(sync)
    assert tell.("merged") == ["p1"]
  end

  test "only a whole report of a state is taken" do
    start_supervised!({Sync, interval: nil})
    said = Map.put(ref(5), "state", "closed")
    assert {:ok, nil} = HalC2.PullRequests.handle("reportState", said)

    for wrong <- [
          %{"state" => "draft"},
          %{"state" => nil},
          %{"host" => nil},
          %{"repository" => 5},
          %{"repository" => ""},
          %{"number" => "5"},
          %{"number" => 0}
        ] do
      assert {^wrong, {:error, message}} =
               {wrong, HalC2.PullRequests.handle("reportState", Map.merge(said, wrong))}

      assert message =~ "are needed"
    end
  end

  # Azure DevOps names may hold characters an address escapes, and a checkout's remote
  # writes them its own way; a link keeps one spelling (`HalC2.RepositoryKey.path/1`).
  test "a read or a refresh of a repository finds its links however its name is escaped" do
    id = thread!("t-escaped")
    test_pid = self()

    Application.put_env(:hal_c2, :pull_request_reader, fn refs ->
      send(test_pid, {:read, Enum.map(refs, & &1["number"])})
      for ref <- refs, into: %{}, do: {ref, %{"state" => "open", "title" => "PR"}}
    end)

    on_exit(fn -> Application.delete_env(:hal_c2, :pull_request_reader) end)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.pull-request.link",
        "threadId" => id,
        "host" => "dev.azure.com",
        "repository" => "acme/Caf%C3%A9 Shop/_git/widgets",
        "number" => 7,
        "url" => "https://dev.azure.com/acme/Caf%C3%A9%20Shop/_git/widgets/pullrequest/7",
        "source" => "manual"
      })

    await_row(id, &match?([_], &1["pullRequests"]))
    pid = start_supervised!({Sync, interval: nil})
    :ok = Sync.sweep()
    assert_received {:read, [7]}
    # What `seen/1` compares with is the row's.
    await_row(id, &match?([%{"snapshot" => %{"state" => "open"}}], &1["pullRequests"]))

    for repository <- ["acme/Café Shop/_git/widgets", "Acme/caf%c3%a9%20shop/_git/Widgets"],
        host <- ["dev.azure.com", nil],
        pull = %{"host" => host, "repository" => repository, "number" => 7},
        tell <- [
          fn -> Sync.seen([Map.put(pull, "state", "closed")]) end,
          fn -> Sync.request(pull) end
        ] do
      tell.()
      # The cast, then the read it queues.
      _ = :sys.get_state(pid)
      _ = :sys.get_state(pid)
      assert_received {:read, [7]}, "not read for #{inspect(pull)}"
    end
  end

  test "a refresh of a thread's oldest finished link syncs it, though its row leaves it out",
       %{dir: dir} do
    id = many_finished!("t-refresh")
    rules!(dir, [stack_rule(404), reopened_rule()])
    pid = start_supervised!({Sync, interval: nil})

    Sync.request(%{"repository" => "acme/widgets", "number" => 1})

    # The cast, then the read it queues.
    _ = :sys.get_state(pid)
    _ = :sys.get_state(pid)

    assert %{"snapshot" => %{"state" => "open"}} =
             Enum.find(pull_requests(id), &(&1["number"] == 1))

    assert [_] = graphql_calls(dir, "PullRequestSummaries")
  end

  # A merge the host has not timed yet (Bitbucket, upstream #19937) is not finished: the
  # row keeps it however many pull requests the thread finished after it, so the periodic
  # sweep, which reads only what rows carry, reads it until the time arrives.
  test "a merge with no time yet is read by the periodic sweep, though its thread finished many after it",
       %{dir: dir} do
    id = thread!("t-untimed")
    {:ok, _} = link(id, 1, "manual")
    {:ok, _} = sync_link(id, 1, %{"state" => "merged", "title" => "PR 1"}, nil)

    for n <- 2..22 do
      {:ok, _} = link(id, n, "manual")
      closed = %{"state" => "closed", "title" => "PR #{n}", "closedAt" => "2026-03-01T00:00:00Z"}
      {:ok, _} = sync_link(id, n, closed, nil)
    end

    await_row(id, &(&1["pullRequestsOmitted"] == 1))
    rules!(dir, [stack_rule(404)])
    test_pid = self()

    Application.put_env(:hal_c2, :pull_request_reader, fn refs ->
      send(test_pid, {:read, Enum.map(refs, & &1["number"])})

      for %{"number" => 1} = ref <- refs,
          into: %{},
          do:
            {ref, %{"state" => "merged", "title" => "PR 1", "mergedAt" => "2026-03-02T00:00:00Z"}}
    end)

    on_exit(fn -> Application.delete_env(:hal_c2, :pull_request_reader) end)
    start_supervised!({Sync, interval: nil})

    :ok = Sync.sweep()
    assert_received {:read, [1]}

    assert %{"snapshot" => %{"state" => "merged", "mergedAt" => at}} =
             Enum.find(pull_requests(id), &(&1["number"] == 1))

    assert at != nil
  end

  # hal-c2#2581: the row counts an unreadable link as left out, and reading the
  # thread's every link raised in Sync.
  test "a thread with an unreadable link still syncs the links its row carries", %{dir: dir} do
    id = thread!("t-damaged")
    {:ok, _} = link(id, 1, "manual")

    ExUnit.CaptureLog.capture_log(fn ->
      {:ok, _} =
        HalC2.Streams.commit(id, :thread, [
          {"thread", id, %{"s" => %{"pullRequests" => thread(id)["pullRequests"] ++ [7]}}}
        ])

      await_row(id, &(&1["pullRequestsOmitted"] == 1))
    end)

    rules!(dir, [stack_rule(404), reopened_rule()])
    pid = start_supervised!({Sync, interval: nil})

    Sync.request(%{"repository" => "acme/widgets", "number" => 1})

    # The cast, then the read it queues.
    _ = :sys.get_state(pid)
    _ = :sys.get_state(pid)

    assert %{"snapshot" => %{"state" => "open"}} =
             Enum.find(pull_requests(id), &(&1["number"] == 1))

    assert Process.alive?(pid)
  end

  # hal-c2#2768: an unreadable record elsewhere left Sync an empty set of every link,
  # so a left-out link was never synced again.
  @tag :capture_log
  test "a thread with an unreadable link still syncs the links its row leaves out", %{dir: dir} do
    id = many_finished!("t-damaged-omitted")
    unreadable = %{"host" => "github.com", "repository" => "acme/widgets", "number" => nil}
    ExUnit.CaptureLog.capture_log(fn -> append_stored!(id, unreadable) end)

    rules!(dir, [stack_rule(404), reopened_rule()])
    pid = start_supervised!({Sync, interval: nil})
    Sync.request(%{"repository" => "acme/widgets", "number" => 1})
    _ = :sys.get_state(pid)
    _ = :sys.get_state(pid)

    assert %{"snapshot" => %{"state" => "open"}} =
             Enum.find(pull_requests(id), &(&1["number"] == 1))

    assert unreadable in thread(id)["pullRequests"]
  end

  # hal-c2#2768: a write through the readable links stored them alone, deleting the
  # records it could not read.
  @tag :capture_log
  test "linking, syncing and unlinking keep the stored links they cannot read" do
    id = thread!("t-keep")
    {:ok, _} = link(id, 5, "manual")

    unreadable = %{
      "host" => "github.com",
      "repository" => "acme/widgets",
      "number" => nil,
      "url" => "#{@url}8"
    }

    ExUnit.CaptureLog.capture_log(fn -> append_stored!(id, unreadable) end)

    snapshot = %{"state" => "open", "title" => "PR 5", "syncedAt" => Entities.now()}
    {:ok, _} = sync_link(id, 5, snapshot, nil)
    assert [%{"snapshot" => ^snapshot}] = pull_requests(id)
    assert unreadable in thread(id)["pullRequests"]

    {:ok, _} = link(id, 6, "manual")
    assert [5, 6] == Enum.map(pull_requests(id), & &1["number"])
    assert unreadable in thread(id)["pullRequests"]

    {:ok, _} = unlink(id, 6)
    assert [5] == Enum.map(pull_requests(id), & &1["number"])
    assert unreadable in thread(id)["pullRequests"]
  end

  # hal-c2#2768: a link stored with its number's digits was unreadable, and one such
  # link on any thread made every linked-threads lookup fail.
  @tag :capture_log
  test "a link stored with its number as digits is found, and finds its thread" do
    a = thread!("t-digits")
    {:ok, _} = link(a, 5, "manual")
    b = thread!("t-digits-other")
    {:ok, _} = link(b, 7, "manual")

    ExUnit.CaptureLog.capture_log(fn ->
      append_stored!(b, digits_link("3", "manual"))
      await_row(b, &(length(&1["pullRequests"]) + (&1["pullRequestsOmitted"] || 0) == 2))
    end)

    ref = &%{"host" => "github.com", "repository" => "acme/widgets", "number" => &1}
    assert {:ok, %{"threads" => [%{"id" => ^a}]}} = HalC2.PullRequests.linked_threads(ref.(5))
    assert {:ok, %{"threads" => [%{"id" => ^b}]}} = HalC2.PullRequests.linked_threads(ref.(3))
  end

  # hal-c2#2768: an unlinked stack layer stored with its number's digits lost the
  # tombstone that keeps the MC from linking it back on its own.
  @tag :capture_log
  test "an unlinked stack layer stored with its number as digits stays unlinked" do
    id = thread!("t-digits-dismissed")
    {:ok, _} = link(id, 7, "manual")

    ExUnit.CaptureLog.capture_log(fn ->
      append_stored!(id, digits_link("12", "stack-dismissed"))
    end)

    {:ok, _} = link(id, 12, "stack")
    assert [7, "12"] == Enum.map(pull_requests(id), & &1["number"])
    assert [_] = Links.visible(pull_requests(id))

    # A user still brings it back.
    {:ok, _} = link(id, 12, "manual")
    assert [_, _] = Links.visible(pull_requests(id))
  end

  # hal-c2#2795: every pull request write read the legacy `linkedPullRequest`'s key, and
  # one with no repository (or no address) crashed it.
  @tag :capture_log
  test "a legacy link with no repository is kept and does not stop pull request writes" do
    id = thread!("t-legacy-no-repository")
    no_repository = %{"number" => 3, "url" => "#{@url}3"}
    legacy!(id, no_repository)

    {:ok, _} = link(id, 5, "manual")
    {:ok, _} = sync_link(id, 5, %{"state" => "open", "title" => "PR 5"}, nil)
    assert [5] == Enum.map(pull_requests(id), & &1["number"])
    assert thread(id)["linkedPullRequest"] == no_repository

    {:ok, _} = legacy_update(id, %{"number" => 4, "url" => "#{@url}4"})

    {:ok, _} =
      legacy_update(id, %{"number" => 7, "url" => "#{@url}7", "repository" => "acme/widgets"})

    assert [5, 7] == Enum.map(pull_requests(id), & &1["number"])

    # A legacy link with no address is read with an unknown host, as one whose address
    # names none.
    other = thread!("t-legacy-no-url")
    legacy!(other, %{"number" => 3, "repository" => "acme/widgets"})
    assert [%{"host" => "unknown", "number" => 3}] = pull_requests(other)
    {:ok, _} = link(other, 5, "manual")
    assert [3, 5] == Enum.map(pull_requests(other), & &1["number"])
  end

  # hal-c2#2795: discovery compared a legacy link with no repository to the branch's
  # pull request, and the sweep crashed.
  @tag :capture_log
  test "discovery keeps a legacy link with no repository and finds the branch's pull request",
       %{dir: dir} do
    rules!(dir, [%{"repository" => "acme/widgets", "pulls" => [open_pull(5, "feature-5")]}])
    id = thread!("t-discover-legacy", %{"branch" => "feature-5"})
    no_repository = %{"projectId" => "p1", "number" => 3, "url" => "#{@url}3"}
    legacy!(id, no_repository, [])
    await_row(id, &(&1["linkedPullRequest"] == no_repository))

    start_supervised!(HalC2.PullRequests.Branches)
    start_supervised!({Discovery, interval: nil})
    :ok = Discovery.sweep()

    assert %{"number" => 5} = thread(id)["branchPullRequest"]
    assert thread(id)["linkedPullRequest"] == no_repository
  end

  # hal-c2#2795: a legacy link with no repository went into the sweep's one batch of
  # summaries, whose read then failed for every thread in it.
  @tag :capture_log
  test "a legacy link with no repository does not hold back settling other threads",
       %{dir: dir} do
    damaged = thread!("t-settle-damaged")
    legacy!(damaged, %{"projectId" => "p1", "number" => 3, "url" => "#{@url}3"}, [])

    id = thread!("t-settle-legacy")

    legacy!(
      id,
      %{"projectId" => "p1", "repository" => "acme/widgets", "number" => 5, "url" => "#{@url}5"},
      []
    )

    await_row(id, & &1["linkedPullRequest"])
    rules!(dir, [summary_rule("MERGED", Entities.now()), stack_rule(404)])
    start_supervised!({Settlement, interval: nil})
    :ok = Settlement.sweep()

    assert %{"settledOverride" => "settled"} = thread(id)
  end

  test "a left-out link whose stack the host could not read is read again by the next sweep",
       %{dir: dir} do
    id = many_finished!("t-retry")

    rules!(dir, [
      %{"args" => ["stacks?pull_request="], "stderr" => "HTTP 502: Bad Gateway", "exit" => 1},
      reopened_rule()
    ])

    pid = start_supervised!({Sync, interval: nil})
    Sync.request(%{"repository" => "acme/widgets", "number" => 1})
    _ = :sys.get_state(pid)
    _ = :sys.get_state(pid)

    # Without its stack nothing is written, and the link waits for a retry.
    assert %{"snapshot" => %{"state" => "closed"}} =
             Enum.find(pull_requests(id), &(&1["number"] == 1))

    assert [_] = graphql_calls(dir, "PullRequestSummaries")

    rules!(dir, [stack_rule(404), reopened_rule()])
    :ok = Sync.sweep()

    assert %{"snapshot" => %{"state" => "open"}} =
             Enum.find(pull_requests(id), &(&1["number"] == 1))

    assert [_, _] = graphql_calls(dir, "PullRequestSummaries")
  end

  test "a host whose read exits does not stop the other hosts' syncs", %{dir: dir} do
    a = thread!("t-up")
    {:ok, _} = link(a, 5, "manual")
    b = thread!("t-down")

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.pull-request.link",
        "threadId" => b,
        "host" => "ghe.example.com",
        "repository" => "corp/api",
        "number" => 7,
        "url" => "https://ghe.example.com/corp/api/pull/7",
        "source" => "manual"
      })

    # Both links must be projected before the sweep, or the exiting host is never read.
    await_row(a, &match?([_], &1["pullRequests"]))
    await_row(b, &match?([_], &1["pullRequests"]))
    rules!(dir, [summary_rule("OPEN", nil), stack_rule(404)])

    # The up host's read is held until the down host has announced its exit, so the
    # exit always lands while the up host's sync is still to come.
    test_pid = self()

    gate =
      spawn_link(fn ->
        receive do
          {:up, up} ->
            receive do
              :down_exiting -> send(up, :go)
            end
        end
      end)

    Application.put_env(:hal_c2, :pull_request_reader, fn refs ->
      case Enum.map(refs, & &1["host"]) do
        ["ghe.example.com"] ->
          send(gate, :down_exiting)
          exit({:noproc, {GenServer, :call, [:down, :read, 5_000]}})

        ["github.com"] ->
          send(gate, {:up, self()})

          receive do
            :go -> :ok
          after
            5_000 -> send(test_pid, :gate_timeout)
          end

          HalC2.PullRequests.summaries(refs)
      end
    end)

    on_exit(fn -> Application.delete_env(:hal_c2, :pull_request_reader) end)
    sync = start_supervised!({Sync, interval: nil})

    :ok = Sync.sweep()
    refute_received :gate_timeout
    # The exiting host did not take the sweep down with it, and its read is left for the next.
    assert Process.alive?(sync)
    # The sweep's own return already carries the up host's sync.
    assert [%{"snapshot" => %{"state" => "open"}}] = thread(a)["pullRequests"]
    assert [%{"snapshot" => nil}] = thread(b)["pullRequests"]
  end

  # hal-c2#3225: a read is out for a link, the link is removed and the same pull request
  # linked again, and then the old answer arrives.
  for {name, source, late} <- [
        {"an open", "manual", {:ok, "open"}},
        {"a merged", "manual", {:ok, "merged"}},
        # Unlinking a pull request the thread created leaves a tombstone, which a user or
        # an agent brings back.
        {"a tombstoned", "created", {:ok, "open"}},
        {"a refused", "manual", :forbidden}
      ] do
    @source source
    @late late

    test "a late answer for #{name} pull request's removed link leaves the link added back to its own first read",
         %{dir: dir} do
      rules!(dir, [stack_rule(404)])
      answered!()
      id = thread!("t-late")
      {:ok, _} = link(id, 5, @source)
      await_row(id, &match?([%{"number" => 5}], &1["pullRequests"]))
      sync = start_supervised!({Sync, interval: nil})

      # The eighth refusal in a row is the one written to the link.
      if @late == :forbidden, do: for(_ <- 1..7, do: answer_sweep(@late))

      sweep = Task.async(fn -> Sync.sweep() end)
      assert_receive {:reading, reader}, 30_000
      relinked = relink!(id, 5)
      send(reader, {:answer, late_answer(@late)})
      :ok = Task.await(sweep, :infinity)

      assert current(id).seq == relinked.seq
      assert [%{"snapshot" => nil, "linkedAt" => linked_at} = link] = pull_requests(id)
      refute Map.has_key?(link, "accessRefused")

      # The new link is read by itself, not at some later sweep.
      assert_receive {:reading, reader}, 30_000
      send(reader, {:answer, late_answer({:ok, "closed"})})
      handled!(sync)

      assert [%{"linkedAt" => ^linked_at, "snapshot" => %{"state" => "closed"}}] =
               pull_requests(id)
    end
  end

  # The same through the calls that unlink and link several at once. The pull request the
  # thread created leaves a tombstone, which linking several brings back.
  test "a late answer leaves links removed and added back several at once to their own first read",
       %{dir: dir} do
    rules!(dir, [stack_rule(404)])
    answered!()
    id = thread!("t-late-several")
    {:ok, _} = link(id, 5, "manual")
    {:ok, _} = link(id, 6, "created")
    for number <- [5, 6], do: {:ok, _} = sync_link(id, number, %{"state" => "open"}, nil)
    await_row(id, &match?([%{"snapshot" => %{}}, %{"snapshot" => %{}}], &1["pullRequests"]))
    read = for link <- pull_requests(id), do: link["linkedAt"]
    sync = start_supervised!({Sync, interval: nil})

    # One read asks about both, and they are removed and added back before its answer.
    sweep = Task.async(fn -> Sync.sweep() end)
    assert_receive {:reading, reader}, 30_000

    {:ok, %{"unlinked" => [_, _]}} =
      several(id, "thread.pull-requests.unlink", %{"states" => ["open"]})

    {:ok, %{"linked" => [_, _]}} =
      several(id, "thread.pull-requests.link", %{
        "links" => for(n <- [5, 6], do: Map.put(ref(n), "url", "#{@url}#{n}"))
      })

    relinked = current(id)
    send(reader, {:answer, late_answer({:ok, "merged"})})
    :ok = Task.await(sweep, :infinity)

    # The new links are read by themselves, and until then show nothing.
    assert_receive {:reading, reader}, 30_000
    assert current(id).seq == relinked.seq
    assert [nil, nil] = snapshots(id)
    made = for link <- pull_requests(id), do: link["linkedAt"]
    assert Enum.all?(made, &(&1 not in read))

    send(reader, {:answer, late_answer({:ok, "closed"})})
    handled!(sync)
    assert [%{"state" => "closed"}, %{"state" => "closed"}] = snapshots(id)
    assert made == for(link <- pull_requests(id), do: link["linkedAt"])
  end

  # What was read of a pull request is kept for it, not for a link (`PullRequests.Reads`).
  test "a link added back asks the host, whatever is kept from the link before", %{dir: dir} do
    previous = System.get_env("GH_TOKEN")
    System.put_env("GH_TOKEN", "gho_kept")

    on_exit(fn ->
      if previous, do: System.put_env("GH_TOKEN", previous), else: System.delete_env("GH_TOKEN")
    end)

    start_supervised!(HalC2.PullRequests.Reads)
    id = thread!("t-kept-read")
    {:ok, _} = link(id, 5, "manual")
    await_row(id, &match?([%{"number" => 5}], &1["pullRequests"]))
    rules!(dir, [summary_rule("MERGED", Entities.now()), stack_rule(404)])
    start_supervised!({Sync, interval: nil})
    :ok = Sync.sweep()
    assert ["merged"] = for(snapshot <- snapshots(id), do: snapshot["state"])
    assert map_size(HalC2.PullRequests.merged([ref(5)])) == 1

    # An answer no merged pull request gives, so one filled in from what is kept would show.
    rules!(dir, [summary_rule("OPEN", nil), stack_rule(404)])
    relink!(id, 5)
    assert [%{"linkedAt" => made, "snapshot" => nil}] = pull_requests(id)
    await_row(id, &match?([%{"linkedAt" => ^made}], &1["pullRequests"]))
    :ok = Sync.sweep()
    assert ["open"] = for(snapshot <- snapshots(id), do: snapshot["state"])
    assert [_, _ | _] = graphql_calls(dir, "PullRequestSummaries")
  end

  test "a link added back counts its refusals from none", %{dir: dir} do
    rules!(dir, [stack_rule(404)])
    answered!()
    id = thread!("t-refused-again")
    {:ok, _} = link(id, 5, "manual")
    await_row(id, &match?([%{"number" => 5}], &1["pullRequests"]))
    sync = start_supervised!({Sync, interval: nil})
    for _ <- 1..7, do: answer_sweep(:forbidden)

    relink!(id, 5)
    assert_receive {:reading, reader}, 30_000
    send(reader, {:answer, late_answer(:forbidden)})
    handled!(sync)
    for _ <- 1..6, do: answer_sweep(:forbidden)
    refute Map.has_key?(hd(pull_requests(id)), "accessRefused")

    answer_sweep(:forbidden)
    assert [%{"accessRefused" => _, "snapshot" => nil}] = pull_requests(id)
  end

  # A request brings a thread's left-out link in beside one another thread shows, which
  # the host already refused a few times: each is told, and then the reads stop.
  test "a refused request is over once every link it reads is marked, not at the first", %{
    dir: dir
  } do
    rules!(dir, [stack_rule(404)])
    late = many_finished!("t-refused-late")
    shown = thread!("t-refused-first")
    {:ok, _} = link(shown, 1, "manual")
    await_row(shown, &match?([%{"number" => 1}], &1["pullRequests"]))
    reads = counted!({:error, {:forbidden, "Not yours."}})
    sync = start_supervised!({Sync, interval: nil})

    sweeps!(5, [shown])
    Sync.request(%{"repository" => "acme/widgets", "number" => 1})
    # The cast, then the read it queues.
    handled!(sync)
    handled!(sync)
    assert :counters.get(reads, 1) == 6

    sweeps!(2, [shown])
    assert %{"accessRefused" => _} = numbered(shown, 1)
    refute Map.has_key?(numbered(late, 1), "accessRefused")

    sweeps!(5, [shown])
    assert %{"accessRefused" => _, "snapshot" => %{"state" => "closed"}} = numbered(late, 1)
    assert :counters.get(reads, 1) == 13

    # Every link is marked: the request is over.
    sweeps!(10, [shown])
    assert :counters.get(reads, 1) == 13

    # Asked for again, it is read until the limit once more, though each link is marked.
    Sync.request(%{"repository" => "acme/widgets", "number" => 1})
    handled!(sync)
    handled!(sync)
    sweeps!(12, [shown])
    assert :counters.get(reads, 1) == 21
  end

  test "a watch the host refuses ends though the pull request's stack could not be read before",
       %{dir: dir} do
    rules!(dir, [
      %{"args" => ["stacks?pull_request="], "stderr" => "HTTP 502: Bad Gateway", "exit" => 1}
    ])

    id = thread!("t-stack-refused")
    {:ok, _} = link(id, 5, "manual")
    await_row(id, &match?([%{"number" => 5}], &1["pullRequests"]))
    counted!(late_answer({:ok, "open"}))
    start_supervised!({Sync, interval: nil})
    sweeps!(1, [id])
    assert [%{"snapshot" => nil}] = pull_requests(id)

    reads = counted!({:error, {:forbidden, "Not yours."}})
    sweeps!(8, [id])
    assert [%{"accessRefused" => _}] = pull_requests(id)
    sweeps!(3, [id])
    assert :counters.get(reads, 1) == 8

    # A request reads the stack again with the rest.
    rules!(dir, [stack_rule()])
    counted!(late_answer({:ok, "open"}))
    Sync.request(%{"repository" => "acme/widgets", "number" => 5})
    sweeps!(1, [id])

    assert %{"snapshot" => %{"state" => "open"}, "stack" => %{"layers" => [_, _]}} =
             numbered(id, 5)
  end

  # A read the host answered is not a refusal, whatever became of its stack.
  test "an answer whose stack could not be read still starts the refusals over", %{dir: dir} do
    rules!(dir, [
      %{"args" => ["stacks?pull_request="], "stderr" => "HTTP 502: Bad Gateway", "exit" => 1}
    ])

    id = thread!("t-stack-answered")
    {:ok, _} = link(id, 5, "manual")
    await_row(id, &match?([%{"number" => 5}], &1["pullRequests"]))
    counted!({:error, {:forbidden, "Not yours."}})
    start_supervised!({Sync, interval: nil})
    sweeps!(7, [id])
    counted!(late_answer({:ok, "open"}))
    sweeps!(1, [id])
    counted!({:error, {:forbidden, "Not yours."}})
    sweeps!(7, [id])
    refute Map.has_key?(numbered(id, 5), "accessRefused")
    sweeps!(1, [id])
    assert %{"accessRefused" => _} = numbered(id, 5)
  end

  # A handover rolled back and made again gives every link again, finished ones with
  # their snapshot: the row carries the same links and leaves the same one out.
  test "a refresh reads a left-out link that replaced one read before", %{dir: dir} do
    rules!(dir, [stack_rule(404)])
    id = many_finished!("t-replaced")
    counted!(numbered(id, 1)["snapshot"])
    sync = start_supervised!({Sync, interval: nil})
    Sync.request(%{"repository" => "acme/widgets", "number" => 1})
    handled!(sync)
    handled!(sync)
    row = await_row(id, & &1)
    before = pull_requests(id)

    for link <- before, do: {:ok, _} = unlink(id, link["number"])

    for link <- before do
      {:ok, %{"linked" => true}} =
        Orchestration.dispatch(
          link
          |> Map.take(~w(host repository number url source snapshot stack))
          |> Map.merge(%{
            "type" => "thread.pull-request.link",
            "threadId" => id,
            "automatic" => true
          })
        )
    end

    :ok = HalC2.Streams.flush_shell(id)
    again = await_row(id, & &1)
    assert numbered(id, 1)["linkedAt"] != hd(before)["linkedAt"]
    assert again["pullRequestsOmitted"] == row["pullRequestsOmitted"]

    assert Enum.map(again["pullRequests"], &Links.key/1) ==
             Enum.map(row["pullRequests"], &Links.key/1)

    counted!(late_answer({:ok, "open"}))
    Sync.request(%{"repository" => "acme/widgets", "number" => 1})
    handled!(sync)
    handled!(sync)
    assert %{"snapshot" => %{"state" => "open"}} = numbered(id, 1)
  end

  # As above, but the links come back with another pull request in the left-out one's
  # place: the row carries the same links and leaves out as many (hal-c2#3808).
  test "a refresh finds the link that took a left-out link's place", %{dir: dir} do
    rules!(dir, [stack_rule(404)])
    id = many_finished!("t-other-left-out")
    counted!(late_answer({:ok, "open"}))
    sync = start_supervised!({Sync, interval: nil})
    # One no thread links: every link left out is looked through for it, and known since.
    Sync.request(ref(99))
    handled!(sync)
    row = await_row(id, & &1)
    left_out_replaced!(id, 1, 30)
    :ok = HalC2.Streams.flush_shell(id)
    _ = :sys.get_state(HalC2.Shell, :infinity)
    {_kind, again} = HalC2.Shell.row(node(), id)

    shown = &{&1["pullRequestsOmitted"], Enum.map(&1["pullRequests"], fn l -> Links.key(l) end)}
    assert shown.(again) == shown.(row)
    assert %{"snapshot" => %{"state" => "closed"}} = numbered(id, 30)

    Sync.request(ref(30))
    handled!(sync)
    handled!(sync)
    assert %{"snapshot" => %{"state" => "open"}} = numbered(id, 30)
  end

  # One repository, as links stored by an older MC, a page and a remote write it.
  @spellings ["acme/widgets", "Acme/Widgets", "Acm%65/widgets"]

  # The row follows its thread up to 250 ms later, so it can say nothing of a link yet.
  for spelling <- @spellings do
    @tag spelling: spelling
    test "a refresh of #{spelling} asked for before the row knows of the link reads it once the row does",
         %{dir: dir, spelling: spelling} do
      rules!(dir, [stack_rule(404)])
      id = many_finished!("t-early-refresh")
      :ok = HalC2.Streams.flush_shell(id)
      _ = :sys.get_state(HalC2.Shell, :infinity)
      old = HalC2.Shell.row(node(), id)
      counted!(late_answer({:ok, "open"}))
      sync = start_supervised!({Sync, interval: nil})
      Sync.request(ref(99))
      handled!(sync)
      %{omitted: known} = :sys.get_state(sync, :infinity)
      left_out_replaced!(id, 1, 30)
      stale_row!(id, old)
      # The rows on the way there, which came or not as the writes were slow or quick, told
      # it nothing.
      :sys.replace_state(sync, &%{&1 | omitted: known})
      Sync.request(%{ref(30) | "host" => nil, "repository" => spelling})
      handled!(sync)
      handled!(sync)
      assert %{"snapshot" => %{"state" => "closed"}} = numbered(id, 30)

      written!(id, %{"s" => %{"title" => "Renamed"}})
      :ok = HalC2.Streams.flush_shell(id)
      _ = :sys.get_state(HalC2.Shell, :infinity)
      handled!(sync)
      handled!(sync)
      assert %{"snapshot" => %{"state" => "open"}} = numbered(id, 30)
    end
  end

  test "a left-out link's refusal mark goes once the host answers, its snapshot unchanged", %{
    dir: dir
  } do
    rules!(dir, [stack_rule(404)])
    id = many_finished!("t-left-out-refused")
    # As a read stores it, so the same answer later is no change.
    snapshot = Map.put(numbered(id, 1)["snapshot"], "isDraft", false)
    {:ok, _} = sync_link(id, 1, snapshot, nil)
    counted!({:error, {:forbidden, "Not yours."}})
    sync = start_supervised!({Sync, interval: nil})
    Sync.request(%{"repository" => "acme/widgets", "number" => 1})
    handled!(sync)
    handled!(sync)
    sweeps!(7, [id])
    assert %{"accessRefused" => _} = numbered(id, 1)

    counted!(snapshot)
    Sync.request(%{"repository" => "acme/widgets", "number" => 1})
    handled!(sync)
    handled!(sync)
    assert %{"snapshot" => %{"state" => "closed"}} = link = numbered(id, 1)
    refute Map.has_key?(link, "accessRefused")
  end

  # The sidebar row a read goes by follows its thread a moment later (250 ms): the second
  # answer is what the row still shows, and not what the first wrote.
  test "an answer asked for is written though the row does not show the one before yet", %{
    dir: dir
  } do
    rules!(dir, [stack_rule(404)])
    answered!()
    id = thread!("t-two-reads")
    {:ok, _} = link(id, 5, "manual")
    await_row(id, &match?([%{"number" => 5}], &1["pullRequests"]))
    sync = start_supervised!({Sync, interval: nil})
    answer_sweep({:ok, "open"})
    await_row(id, &match?([%{"snapshot" => %{"state" => "open"}}], &1["pullRequests"]))

    for state <- ["closed", "open"] do
      Sync.request(%{"repository" => "acme/widgets", "number" => 5})
      assert_receive {:reading, reader}, 30_000
      send(reader, {:answer, late_answer({:ok, state})})
      handled!(sync)
      assert [%{"snapshot" => %{"state" => ^state}}] = pull_requests(id)
    end
  end

  test "a host's reply to an action shows on the links that are older, without a read", %{
    dir: dir
  } do
    rules!(dir, [stack_rule(404)])
    [id, unread, stacked] = for id <- ~w(t-follow t-unread t-stacked), do: thread!(id)
    now = System.system_time(:millisecond)

    shown = fn updated ->
      %{
        "state" => "open",
        "title" => "PR",
        "headSha" => "h1",
        "mergeability" => "mergeable",
        "updatedAt" => updated,
        "syncedAt" => HalC2.Projection.JS.iso(now - 1_000)
      }
    end

    for number <- [5, 6], do: {:ok, _} = link(id, number, "manual")
    {:ok, _} = sync_link(id, 5, shown.("2026-01-01T10:00:00Z"), nil)
    {:ok, _} = sync_link(id, 6, shown.("2026-01-01T10:06:00Z"), nil)
    {:ok, _} = link(stacked, 7, "manual")
    stack = %{"kind" => "native", "id" => "9", "layers" => [%{"number" => 7}]}
    {:ok, _} = sync_link(stacked, 7, shown.("2026-01-01T10:00:00Z"), stack)

    for {thread, count} <- [{id, 2}, {stacked, 1}],
        do: await_row(thread, &(length(&1["pullRequests"] || []) == count))

    answered!()
    sync = start_supervised!({Sync, interval: nil})
    handled!(sync)

    reply = %{
      "state" => "closed",
      "isDraft" => false,
      "headSha" => "h1",
      "updatedAt" => "2026-01-01T10:05:00Z",
      "closedAt" => "2026-01-01T10:05:00Z",
      "autoMergeEnabled" => false
    }

    for number <- [5, 6], do: Sync.follow(ref(number), reply, now)
    handled!(sync)
    refute_received {:reading, _}

    assert %{"state" => "closed", "title" => "PR", "closedAt" => _, "mergeability" => "unknown"} =
             numbered(id, 5)["snapshot"]

    assert %{"state" => "open", "closedAt" => nil} =
             Map.put_new(numbered(id, 6)["snapshot"], "closedAt", nil)

    # The reply says nothing of the stack, and nothing is known of a link never read.
    Sync.follow(ref(7), reply, now)
    assert_receive {:reading, reader}, 30_000
    send(reader, {:answer, late_answer({:ok, "closed"})})
    assert %{"state" => "closed"} = numbered(stacked, 7)["snapshot"]
    handled!(sync)

    {:ok, _} = link(unread, 8, "manual")
    await_row(unread, &match?([%{"number" => 8}], &1["pullRequests"]))
    Sync.follow(ref(8), reply, now)
    assert_receive {:reading, reader}, 30_000
    send(reader, {:answer, late_answer({:ok, "closed"})})
    handled!(sync)
  end

  # As above: the row still shows what the first of the two reads replaced.
  test "an answer asked for keeps the mergeability the thread shows, not the row's", %{dir: dir} do
    rules!(dir, [stack_rule(404)])
    answered!()
    id = thread!("t-two-merges")
    {:ok, _} = link(id, 5, "manual")
    await_row(id, &match?([%{"number" => 5}], &1["pullRequests"]))
    sync = start_supervised!({Sync, interval: nil})
    says = &Map.merge(late_answer({:ok, "open"}), %{"headSha" => "h1", "mergeability" => &1})

    ask = fn answer ->
      Sync.request(ref(5))
      assert_receive {:reading, reader}, 30_000
      send(reader, {:answer, says.(answer)})
      handled!(sync)
      hd(pull_requests(id))["snapshot"]["mergeability"]
    end

    assert ask.("mergeable") == "mergeable"
    await_row(id, &match?([%{"snapshot" => %{}}], &1["pullRequests"]))
    assert ask.("conflicting") == "conflicting"
    assert ask.("unknown") == "conflicting"
  end

  # A sweep goes by the row, which can still show what the last write replaced
  # (hal-c2#3987): the title is news, the mergeability is not known just now.
  test "a sweep on a row behind its thread keeps the mergeability the thread shows", %{dir: dir} do
    rules!(dir, [stack_rule(404)])
    id = thread!("t-stale-merge")
    {:ok, _} = link(id, 5, "manual")
    await_row(id, &match?([%{"number" => 5}], &1["pullRequests"]))
    start_supervised!({Sync, interval: nil})
    read = Map.merge(late_answer({:ok, "open"}), %{"headSha" => "h1"})
    says = &counted!(Map.merge(read, &1))

    says.(%{"mergeability" => "mergeable", "activity" => %{"id" => "c1"}})
    sweeps!(1, [id])
    :ok = HalC2.Streams.flush_shell(id)
    _ = :sys.get_state(HalC2.Shell, :infinity)
    old = HalC2.Shell.row(node(), id)

    says.(%{"mergeability" => "conflicting", "activity" => %{"id" => "c2"}})
    sweeps!(1, [id])
    assert %{"mergeability" => "conflicting"} = numbered(id, 5)["snapshot"]

    stale_row!(id, old)
    says.(%{"mergeability" => "unknown", "title" => "Renamed"})
    :ok = Sync.sweep()

    assert %{
             "title" => "Renamed",
             "mergeability" => "conflicting",
             "activity" => %{"id" => "c2"}
           } = numbered(id, 5)["snapshot"]
  end

  # Upstream #18854: what one project's checkout cannot read says nothing of another's.
  test "a pull request is one read a project, however its links and a refresh write its repository",
       %{dir: dir} do
    rules!(dir, [stack_rule(404)])
    project!(dir, "p2")

    threads =
      for {spelling, n} <- Enum.with_index(@spellings), project <- ~w(p1 p2) do
        id = thread!("t-#{project}-#{n}", %{"projectId" => project})
        link = Map.put(digits_link(5, "manual"), "repository", spelling)
        written!(id, %{"s" => %{"pullRequests" => [link]}})
        await_row(id, &match?([%{"number" => 5}], &1["pullRequests"]))
        id
      end

    reader!(fn _ref -> late_answer({:ok, "open"}) end)
    sync = start_supervised!({Sync, interval: nil})

    assert asked(fn -> sweeps!(1, threads) end) == ["p1", "p2"]
    for id <- threads, do: assert(%{"state" => "open"} = numbered(id, 5)["snapshot"])

    for spelling <- @spellings, host <- ["github.com", nil] do
      # What `seen/1` compares with is the rows.
      for id <- threads, do: :ok = HalC2.Streams.flush_shell(id)
      _ = :sys.get_state(HalC2.Shell, :infinity)
      pull = %{ref(5) | "host" => host, "repository" => spelling}
      assert {pull, asked(fn -> told!(sync, :request, pull) end)} == {pull, ["p1", "p2"]}
      merged = Map.put(pull, "state", "merged")
      assert {merged, asked(fn -> told!(sync, :seen, merged) end)} == {merged, ["p1", "p2"]}
    end
  end

  test "a refresh or a read elsewhere finds a left-out link, however each writes its repository",
       %{dir: dir} do
    rules!(dir, [stack_rule(404)])
    id = many_finished!("t-left-out-spelled")

    for stored <- @spellings do
      links = for link <- pull_requests(id), do: Map.put(link, "repository", stored)
      written!(id, %{"s" => %{"pullRequests" => links}})
      row = await_row(id, &(hd(&1["pullRequests"])["repository"] == stored))
      assert row["pullRequestsOmitted"] == 1
      # Answers as the link shows it, so that it stays the one left out.
      reader!(fn _ref -> numbered(id, 1)["snapshot"] end)
      sync = start_supervised!({Sync, interval: nil})

      # With its host known, a refresh is asked for by the link's own key already.
      for spelling <- @spellings, host <- ["github.com", nil] do
        pull = %{ref(1) | "host" => host, "repository" => spelling}

        assert {stored, pull, asked(fn -> told!(sync, :request, pull) end)} ==
                 {stored, pull, ["p1"]}

        open = Map.put(pull, "state", "open")
        assert {stored, open, asked(fn -> told!(sync, :seen, open) end)} == {stored, open, ["p1"]}
      end

      :ok = stop_supervised(Sync)
    end
  end

  test "a pull request linked in two projects is read through each, and again only where it failed",
       %{dir: dir} do
    rules!(dir, [stack_rule(404)])
    project!(dir, "p2")

    for {id, project} <- [{"t-app", "p1"}, {"t-fork", "p2"}] do
      thread!(id, %{"projectId" => project})
      {:ok, _} = link(id, 5, "manual")
      await_row(id, &match?([%{"number" => 5}], &1["pullRequests"]))
    end

    closed = Map.put(late_answer({:ok, "closed"}), "closedAt", Entities.now())
    reader!(fn ref -> if ref["projectId"] == "p2", do: closed, else: {:error, :unreachable} end)
    start_supervised!({Sync, interval: nil})

    assert asked(fn -> sweeps!(1, ["t-app", "t-fork"]) end) == ["p1", "p2"]
    assert numbered("t-app", 5)["snapshot"] == nil
    assert %{"state" => "closed"} = numbered("t-fork", 5)["snapshot"]
    assert asked(fn -> sweeps!(1, ["t-app", "t-fork"]) end) == ["p1"]

    reader!(fn _ref -> closed end)
    assert asked(fn -> sweeps!(1, ["t-app", "t-fork"]) end) == ["p1"]
    assert %{"state" => "closed"} = numbered("t-app", 5)["snapshot"]
    assert asked(fn -> sweeps!(1, ["t-app", "t-fork"]) end) == []

    # Asked for by hand, it is read wherever it is linked.
    assert asked(fn -> request!(5) end) == ["p1", "p2"]
  end

  test "GitHub is asked through each project's own checkout, once for refs that name none", %{
    dir: dir,
    root: root
  } do
    fork = project!(dir, "p2")
    outage = %{"stderr" => "error connecting to api.github.com\n", "exit" => 1, "cwd" => root}
    summaries = Map.take(reopened_rule(), ~w(args stdin))
    rules!(dir, [Map.merge(summaries, outage), reopened_rule()])
    [app, other] = for project <- ~w(p1 p2), do: Map.put(ref(1), "projectId", project)

    assert %{^app => {:error, _}, ^other => %{"state" => "open"}} =
             HalC2.PullRequests.summaries([app, other])

    folders = fn ->
      dir |> graphql_calls("PullRequestSummaries") |> Enum.map(&Path.basename(&1["cwd"]))
    end

    assert Enum.sort(folders.()) == [Path.basename(root), Path.basename(fork)]

    rules!(dir, [reopened_rule()])
    before = length(folders.())
    gone = Map.put(ref(1), "projectId", "deleted")

    assert %{^gone => %{"state" => "open"}} = HalC2.PullRequests.summaries([ref(1), ref(2), gone])
    assert length(folders.()) == before + 1
  end

  test "github.com is read with no checkout there, a self-hosted server is not", %{
    dir: dir,
    root: root
  } do
    {_, 0} = System.cmd("git", ~w(remote remove origin), cd: root)
    rules!(dir, [reopened_rule(), stack_rule()])
    enterprise = %{ref(1) | "host" => "github.acme.test"}

    assert %{"state" => "open"} = HalC2.PullRequests.summaries([ref(1)])[ref(1)]
    assert {:ok, %{"layers" => [_ | _]}} = HalC2.PullRequests.stack(ref(1), false)

    # CodeRabbit on #4256: nor is a server on another port of that name github.com.
    ported = %{ref(1) | "host" => "github.com:8443"}
    asked = length(graphql_calls(dir, "PullRequestSummaries"))
    assert HalC2.PullRequests.summaries([ported]) == %{ported => {:error, :no_checkout}}
    assert length(graphql_calls(dir, "PullRequestSummaries")) == asked
    assert {:error, _} = HalC2.PullRequests.stack(ported, false)

    # Which account an action there would act as, nothing says.
    assert {:error, _} = HalC2.PullRequests.detail(ref(1))

    assert %{^enterprise => {:error, :no_checkout}} = HalC2.PullRequests.summaries([enterprise])
    assert length(graphql_calls(dir, "PullRequestSummaries")) == 1
  end

  # Upstream #17800, #36901.
  for {name, answer} <- [left_out: nil, not_found: {:error, :not_found}] do
    @tag answer: answer
    test "a pull request the host does not have (#{name}) is read every 15 minutes until it does",
         %{dir: dir, answer: answer} do
      rules!(dir, [stack_rule(404)])
      never_read = thread!("t-never-read")
      {:ok, _} = link(never_read, 5, "manual")
      shown = thread!("t-shown")
      {:ok, _} = link(shown, 6, "manual")
      {:ok, _} = sync_link(shown, 6, late_answer({:ok, "open"}), nil)
      threads = [never_read, shown]
      for id <- threads, do: :ok = HalC2.Streams.flush_shell(id)
      reader!(fn _ref -> answer end)
      start_supervised!({Sync, interval: nil})

      assert asked(fn -> sweeps!(1, threads) end) == ["p1", "p1"]
      before = Enum.map(threads, &pull_requests/1)
      assert asked(fn -> sweeps!(2, threads) end) == []
      later!(14 * 60_000)
      assert asked(fn -> sweeps!(1, threads) end) == []
      later!(60_000)
      assert asked(fn -> sweeps!(2, threads) end) == ["p1", "p1"]

      # A request is not held back, and has its answer.
      assert asked(fn -> request!(6) end) == ["p1"]
      assert asked(fn -> sweeps!(1, threads) end) == []
      assert Enum.map(threads, &pull_requests/1) == before

      reader!(fn _ref -> late_answer({:ok, "open"}) end)
      later!(15 * 60_000)
      assert asked(fn -> sweeps!(1, threads) end) == ["p1", "p1"]
      assert [%{"snapshot" => %{"state" => "open"}}] = pull_requests(never_read)
      assert asked(fn -> sweeps!(1, threads) end) == ["p1", "p1"]
    end
  end

  test "a read that crashes says nothing of whether the host has the pull request", %{dir: dir} do
    rules!(dir, [stack_rule(404)])
    id = thread!("t-crash")
    {:ok, _} = link(id, 5, "manual")
    # A link whose row comes after the sync started is read at once, sweep or not.
    :ok = HalC2.Streams.flush_shell(id)
    start_supervised!({Sync, interval: nil})

    for crash <- [fn -> raise "no" end, fn -> exit(:no) end] do
      reader!(fn _ref -> crash.() end)
      assert asked(fn -> sweeps!(2, [id]) end) == ["p1", "p1"]
    end
  end

  test "a late answer links no stack layers for a link removed or added back since" do
    for {id, change} <- [
          {"t-stack-removed", &unlink(&1, 5)},
          {"t-stack-relinked", &relink!(&1, 5)},
          {"t-stack-kept", fn _ -> :ok end}
        ] do
      thread!(id)
      {:ok, _} = link(id, 5, "manual")
      # Made earlier than the link that replaces it, as one with a read out is.
      [link] = pull_requests(id)
      read = %{link | "linkedAt" => "2026-01-01T00:00:00.000Z"}
      written!(id, %{"s" => %{"pullRequests" => [read]}})
      change.(id)
      before = current(id).seq

      {:ok, reply} =
        Orchestration.dispatch(%{
          "type" => "thread.pull-request.link",
          "threadId" => id,
          "host" => "github.com",
          "repository" => "acme/widgets",
          "number" => 6,
          "url" => "#{@url}6",
          "source" => "stack",
          "layerOf" => Map.take(read, ~w(host repository number url linkedAt))
        })

      kept? = id == "t-stack-kept"
      assert reply["linked"] == kept?
      assert current(id).seq > before == kept?
      assert Enum.any?(pull_requests(id), &(&1["number"] == 6)) == kept?
    end
  end

  # A read out for a thread that leaves this machine: what it left behind is not
  # written to, and neither is a link made elsewhere by the time the thread is back.
  test "a late answer changes nothing on a thread that moved meanwhile, there or back again",
       %{dir: dir} do
    rules!(dir, [stack_rule(404)])
    answered!()
    test_pid = self()
    id = thread!("t-moved")
    {:ok, _} = link(id, 5, "manual")
    await_row(id, &match?([%{"number" => 5}], &1["pullRequests"]))
    sync = start_supervised!({Sync, interval: nil})

    sweep = Task.async(fn -> Sync.sweep() end)
    assert_receive {:reading, reader}, 30_000
    written!(id, %{"s" => %{"movedTo" => %{"label" => "Laptop", "mc" => "mc@laptop"}}})
    left = current(id).seq
    send(reader, {:answer, late_answer({:ok, "merged"})})
    :ok = Task.await(sweep, :infinity)
    assert current(id).seq == left
    assert [%{"snapshot" => nil}] = pull_requests(id)

    # A thread that left is read where it went.
    await_row(id, & &1["movedTo"])
    waiting = Application.fetch_env!(:hal_c2, :pull_request_reader)

    Application.put_env(:hal_c2, :pull_request_reader, fn _refs ->
      send(test_pid, :read_here)
      %{}
    end)

    :ok = Sync.sweep()
    refute_received :read_here
    Application.put_env(:hal_c2, :pull_request_reader, waiting)

    written!(id, %{"u" => ["movedTo"]})
    assert_receive {:reading, reader}, 30_000
    [link] = pull_requests(id)
    elsewhere = %{link | "linkedAt" => "2030-01-01T00:00:00.000Z"}
    written!(id, %{"s" => %{"pullRequests" => [elsewhere]}})
    send(reader, {:answer, late_answer({:ok, "merged"})})

    assert_receive {:reading, reader}, 30_000
    assert pull_requests(id) == [elsewhere]
    send(reader, {:answer, late_answer({:ok, "open"})})
    handled!(sync)
    assert [%{"snapshot" => %{"state" => "open"}}] = pull_requests(id)
  end

  # What the wakes read off the snapshot: how long a GitHub head has gone without a
  # check (upstream #23863), timed from one read to the next and told at the deadline
  # itself (upstream #25437); and a read that could not see the comments keeps the
  # stored activity rather than writing it away (upstream #33452).
  test "a head without checks is timed across reads, and a read without comments keeps the stored activity",
       %{dir: dir} do
    id = thread!("t-no-checks")
    {:ok, _} = link(id, 5, "manual")
    rules!(dir, [stack_rule(404)])

    summary = %{
      "number" => 5,
      "title" => "PR 5",
      "url" => "#{@url}5",
      "state" => "open",
      "isDraft" => false,
      "headBranch" => "feature",
      "baseBranch" => "main",
      "updatedAt" => "2026-03-01T00:00:00Z",
      "headSha" => "h1",
      "checksState" => nil
    }

    activity = %{"at" => "2026-03-01T00:00:00Z", "author" => "ann", "kind" => "comment"}
    since = HalC2.Projection.JS.iso(System.system_time(:millisecond) - 16 * 60_000)

    {:ok, _} =
      sync_link(
        id,
        5,
        Map.merge(summary, %{
          "syncedAt" => Entities.now(),
          "activity" => activity,
          "activities" => [activity],
          "commentStamp" => "edited",
          "checksMissingSince" => since,
          "noChecks" => nil
        }),
        nil
      )

    # The sweep reads the links the sidebar rows hold.
    await_row(id, &match?([%{"snapshot" => %{"headSha" => "h1"}}], &1["pullRequests"]))
    {:ok, answers} = Agent.start_link(fn -> summary end)

    Application.put_env(:hal_c2, :pull_request_reader, fn refs ->
      Map.new(refs, &{&1, Agent.get(answers, fn summary -> summary end)})
    end)

    on_exit(fn -> Application.delete_env(:hal_c2, :pull_request_reader) end)
    start_supervised!({Sync, interval: nil})

    :ok = Sync.sweep()

    assert [
             %{
               "snapshot" => %{
                 "noChecks" => "h1",
                 "checksMissingSince" => ^since,
                 "activity" => ^activity,
                 "activities" => [^activity],
                 "commentStamp" => "edited"
               }
             }
           ] = pull_requests(id)

    # A new head waits afresh.
    Agent.update(answers, &Map.put(&1, "headSha", "h2"))
    :ok = Sync.sweep()

    assert [%{"snapshot" => %{"noChecks" => nil, "checksMissingSince" => fresh}}] =
             pull_requests(id)

    assert fresh > since

    # Once a check reports, none is missing.
    Agent.update(answers, &Map.put(&1, "checksState", "pending"))
    :ok = Sync.sweep()

    assert [%{"snapshot" => %{"noChecks" => nil, "checksMissingSince" => nil}}] =
             pull_requests(id)
  end

  # GitHub answers "unknown" while it works mergeability out again (upstream #22022).
  test "an unchanged pull request keeps its mergeability while GitHub works it out again",
       %{dir: dir} do
    id = thread!("t-mergeability")
    {:ok, _} = link(id, 5, "manual")
    rules!(dir, [stack_rule(404)])

    summary = %{
      "number" => 5,
      "title" => "PR 5",
      "url" => "#{@url}5",
      "state" => "open",
      "isDraft" => false,
      "headBranch" => "feature",
      "baseBranch" => "main",
      "updatedAt" => "2026-03-01T00:00:00Z",
      "headSha" => "h1",
      "checksState" => "passing",
      "mergeability" => "conflicting"
    }

    {:ok, answers} = Agent.start_link(fn -> summary end)

    Application.put_env(:hal_c2, :pull_request_reader, fn refs ->
      Map.new(refs, &{&1, Agent.get(answers, fn summary -> summary end)})
    end)

    on_exit(fn -> Application.delete_env(:hal_c2, :pull_request_reader) end)
    start_supervised!({Sync, interval: nil})

    says = fn changes ->
      Agent.update(answers, &Map.merge(&1, changes))
      :ok = Sync.sweep()
      [%{"snapshot" => snapshot}] = pull_requests(id)
      # The next sweep compares with what the sidebar row holds.
      seen = Map.take(snapshot, ~w(headSha updatedAt mergeability))

      await_row(id, fn row ->
        match?([%{"snapshot" => %{}}], row["pullRequests"]) and
          Map.take(hd(row["pullRequests"])["snapshot"], Map.keys(seen)) == seen
      end)

      snapshot["mergeability"]
    end

    # The sweep reads the links the sidebar rows hold.
    await_row(id, &match?([_], &1["pullRequests"]))
    assert says.(%{}) == "conflicting"
    before = HalC2.Streams.sequence(id)
    assert says.(%{"mergeability" => "unknown"}) == "conflicting"
    assert says.(%{"mergeability" => "conflicting"}) == "conflicting"
    assert HalC2.Streams.sequence(id) == before

    # What it says of another head, or once the pull request changed, is news.
    assert says.(%{"mergeability" => "unknown", "headSha" => "h2"}) == "unknown"
    assert says.(%{"mergeability" => "mergeable"}) == "mergeable"
    later = %{"mergeability" => "unknown", "updatedAt" => "2026-03-02T00:00:00Z"}
    assert says.(later) == "unknown"
  end

  test "a merged pull request settles its thread", %{dir: dir} do
    id = thread!("t-merged")
    {:ok, _} = link(id, 5, "manual")
    rules!(dir, [summary_rule("MERGED", Entities.now()), stack_rule(404)])
    start_supervised!({Sync, interval: nil})
    start_supervised!({Settlement, interval: nil})

    :ok = Sync.sweep()
    await_row(id, &match?([%{"snapshot" => %{"state" => "merged"}}], &1["pullRequests"]))
    :ok = Settlement.sweep()

    assert %{"settledOverride" => "settled", "settledAt" => settled_at, "createdAt" => settled_at} =
             thread(id)
  end

  # Upstream #26395: a close the agent was not told of yet holds its thread while the
  # wakes are on. Turned off, nobody will tell it, so the thread settles as the setting
  # changes, not at the next minute's sweep.
  test "turning the wakes off settles a thread held for a close it was not told of" do
    start_supervised!(HalC2.Settings)
    id = thread!("t-untold-close")
    {:ok, _} = link(id, 5, "created")
    {:ok, _} = sync_link(id, 5, %{"state" => "open", "title" => "PR 5"}, nil)
    await_row(id, &match?([%{"snapshot" => %{"state" => "open"}}], &1["pullRequests"]))
    # The wakes hear it open: the baseline the close is news against.
    assert :quiet = HalC2.PullRequests.Wakes.check(id)

    closed = %{"state" => "closed", "title" => "PR 5", "closedAt" => Entities.now()}
    {:ok, _} = sync_link(id, 5, closed, nil)
    await_row(id, &match?([%{"snapshot" => %{"state" => "closed"}}], &1["pullRequests"]))

    start_supervised!({Settlement, interval: nil})
    :ok = Settlement.sweep()
    assert thread(id)["settledOverride"] == nil

    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "pullRequestWakesEnabled", false), version)
    await_row(id, &(&1["settledOverride"] == "settled"))
  end

  # Found by `HalC2.PullRequestDiscoveryPropTest`: the branch's held answer, from before
  # the merge, showed the thread's own pull request open, and was taken for the branch
  # being used again until it expired.
  test "a thread settles from its merged pull request though its branch last showed it open",
       %{dir: dir, root: root} do
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, 1_000_000)
    Application.put_env(:hal_c2, :github_clock, fn -> :atomics.get(clock, 1) end)
    on_exit(fn -> Application.delete_env(:hal_c2, :github_clock) end)

    rules!(dir, [%{"repository" => "acme/widgets", "pulls" => [open_pull(5, "feature")]}])
    id = thread!("t-held-open", %{"branch" => "feature"})

    found = %{
      "projectId" => "p1",
      "repository" => "acme/widgets",
      "number" => 5,
      "url" => "#{@url}5"
    }

    expected = %{
      "workspaceRoot" => root,
      "branch" => "feature",
      "worktreePath" => nil,
      "linkedPullRequest" => nil,
      "branchPullRequest" => nil
    }

    {:ok, _} = sync_branch(id, expected, found)
    await_row(id, &(&1["branchPullRequest"] == found))

    start_supervised!(HalC2.PullRequests.Branches)
    {"project", project} = HalC2.Shell.row(node(), "p1")

    assert {:ok, %{"number" => 5, "state" => "open"}} =
             Discovery.branch_pull_request(project, Discovery.remote(root), root, "feature")

    # It merges; the branch's open answer is still held.
    merged = %{
      "number" => 5,
      "url" => "#{@url}5",
      "state" => "MERGED",
      "headRefName" => "feature"
    }

    rules!(dir, [
      %{"repository" => "acme/widgets", "pulls" => []},
      %{"args" => ["pr list", "--head feature"], "stdout" => [merged]},
      summary_rule("MERGED", "2030-01-01T00:00:00Z")
    ])

    start_supervised!({Settlement, interval: nil})
    :ok = Settlement.sweep()
    assert %{"settledOverride" => "settled"} = thread(id)
  end

  # A shell merge's re-check, of a thread whose newest change the sidebar has yet to show.
  test "a thread refused as it settles still has its branch read afresh at the next check",
       %{dir: dir, root: root} do
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, 1_000_000)
    Application.put_env(:hal_c2, :github_clock, fn -> :atomics.get(clock, 1) end)
    on_exit(fn -> Application.delete_env(:hal_c2, :github_clock) end)

    rules!(dir, [%{"repository" => "acme/widgets", "pulls" => [open_pull(5, "feature")]}])
    id = thread!("t-refused", %{"branch" => "feature"})
    start_supervised!(HalC2.PullRequests.Branches)
    {"project", project} = HalC2.Shell.row(node(), "p1")

    assert {:ok, %{"number" => 5, "state" => "open"}} =
             Discovery.branch_pull_request(project, Discovery.remote(root), root, "feature")

    merged = %{
      "number" => 5,
      "url" => "#{@url}5",
      "state" => "MERGED",
      "headRefName" => "feature",
      "mergedAt" => "2030-01-01T00:00:00Z"
    }

    rules!(dir, [
      %{"repository" => "acme/widgets", "pulls" => []},
      %{"args" => ["pr list", "--head feature"], "stdout" => [merged]}
    ])

    :atomics.put(clock, 1, 1_000_001)
    start_supervised!({Settlement, interval: nil})

    {:ok, _} = HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => %{"title" => "New"}}}])
    :ok = Settlement.recheck(id)
    # The re-check, then the check it had the service send itself.
    _ = :sys.get_state(Settlement)
    _ = :sys.get_state(Settlement)

    :ok = HalC2.Streams.flush_shell(id)
    :ok = GenServer.call(HalC2.Shell, :sync)
    _ = :sys.get_state(Settlement)
    _ = :sys.get_state(Settlement)
    assert %{"settledOverride" => "settled"} = thread(id)
  end

  test "an MC without automatic actions does not poll, and asks when they come back", %{
    dir: dir
  } do
    rules!(dir, [summary_rule("OPEN", nil), stack_rule()])
    id = thread!("t-nopoll")
    {:ok, _} = link(id, 5, "manual")
    await_row(id, &match?([_], &1["pullRequests"]))

    Application.put_env(:hal_c2, :auto_actions, false)
    on_exit(fn -> Application.delete_env(:hal_c2, :auto_actions) end)
    pid = start_supervised!({Sync, interval: 60_000})

    # The first tick (sent at start) and another: neither sweeps.
    _ = :sys.get_state(pid, 60_000)
    send(pid, :tick)
    _ = :sys.get_state(pid, 60_000)
    assert [%{"number" => 5}] = pull_requests(id)
    assert graphql_calls(dir, "PullRequestSummaries") == []

    Application.delete_env(:hal_c2, :auto_actions)
    send(pid, :tick)
    _ = :sys.get_state(pid, 60_000)
    assert [%{"snapshot" => %{"state" => "open"}} | _] = pull_requests(id)
  end

  # --- helpers ---------------------------------------------------------------------------

  defp thread!(id, fields \\ %{}) do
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

  # A thread with 21 long-closed links: its row leaves out the oldest, #1.
  defp many_finished!(id) do
    id = thread!(id)

    for n <- 1..21 do
      {:ok, _} = link(id, n, "manual")
      closed = %{"state" => "closed", "title" => "PR #{n}", "closedAt" => "2026-03-01T00:00:00Z"}
      {:ok, _} = sync_link(id, n, closed, nil)
    end

    row = await_row(id, &(&1["pullRequestsOmitted"] == 1))
    refute Enum.any?(row["pullRequests"], &(&1["number"] == 1))
    id
  end

  # Every link of the thread removed and handed over again in order, #`to` in the place
  # of #`from`, as a handover rolled back and made again does.
  defp left_out_replaced!(id, from, to) do
    before = pull_requests(id)
    for link <- before, do: {:ok, _} = unlink(id, link["number"])

    for link <- before do
      number = if link["number"] == from, do: to, else: link["number"]

      {:ok, %{"linked" => true}} =
        Orchestration.dispatch(
          link
          |> Map.take(~w(source snapshot stack))
          |> Map.merge(ref(number))
          |> Map.merge(%{
            "type" => "thread.pull-request.link",
            "threadId" => id,
            "url" => "#{@url}#{number}",
            "automatic" => true
          })
        )
    end
  end

  # The sidebar row as it was, as it is until the thread's writes since reach it.
  defp stale_row!(id, row) do
    :ok = HalC2.Streams.flush_shell(id)
    HalC2.Shell.put_row(id, row)
    _ = :sys.get_state(HalC2.Shell, :infinity)
    ^row = HalC2.Shell.row(node(), id)
  end

  defp link(id, number, source, url \\ nil),
    do:
      Orchestration.dispatch(%{
        "type" => "thread.pull-request.link",
        "threadId" => id,
        "host" => "github.com",
        "repository" => "acme/widgets",
        "number" => number,
        "url" => url || "#{@url}#{number}",
        "source" => source
      })

  defp unlink(id, number),
    do:
      Orchestration.dispatch(%{
        "type" => "thread.pull-request.unlink",
        "threadId" => id,
        "host" => "github.com",
        "repository" => "acme/widgets",
        "number" => number
      })

  defp ref(number),
    do: %{"host" => "github.com", "repository" => "acme/widgets", "number" => number}

  # A command on several of the thread's links at once.
  defp several(id, type, fields),
    do: Orchestration.dispatch(Map.merge(fields, %{"type" => type, "threadId" => id}))

  defp snapshots(id), do: for(link <- pull_requests(id), do: link["snapshot"])

  defp sync_link(id, number, snapshot, stack),
    do:
      Orchestration.dispatch(%{
        "type" => "thread.pull-request-link.sync",
        "threadId" => id,
        "host" => "github.com",
        "repository" => "acme/widgets",
        "number" => number,
        "snapshot" => snapshot,
        "stack" => stack
      })

  # Every read says it is out and waits for its answer.
  defp answered! do
    test_pid = self()

    Application.put_env(:hal_c2, :pull_request_reader, fn refs ->
      send(test_pid, {:reading, self()})

      receive do
        {:answer, answer} -> Map.new(refs, &{&1, answer})
      after
        60_000 -> %{}
      end
    end)

    on_exit(fn -> Application.delete_env(:hal_c2, :pull_request_reader) end)
  end

  # Sync has handled the answer and every message before it, and started no other read:
  # one would keep it from answering here.
  defp handled!(sync), do: _ = :sys.get_state(sync, :infinity)

  defp answer_sweep(answer) do
    sweep = Task.async(fn -> Sync.sweep() end)
    assert_receive {:reading, reader}, 30_000
    send(reader, {:answer, late_answer(answer)})
    :ok = Task.await(sweep, :infinity)
  end

  # Every read answers `answer` at once; returns the count of them.
  defp counted!(answer) do
    reads = :counters.new(1, [])

    Application.put_env(:hal_c2, :pull_request_reader, fn refs ->
      :counters.add(reads, 1, 1)
      Map.new(refs, &{&1, answer})
    end)

    on_exit(fn -> Application.delete_env(:hal_c2, :pull_request_reader) end)
    reads
  end

  # `k` sweeps in a row, each on the rows the one before left `threads`.
  defp sweeps!(k, threads) do
    for _ <- 1..k do
      for id <- threads, do: :ok = HalC2.Streams.flush_shell(id)
      _ = :sys.get_state(HalC2.Shell, :infinity)
      :ok = Sync.sweep()
    end
  end

  # Another project, a checkout of the same repository; returns its folder.
  defp project!(dir, id) do
    root = Path.join(dir, id)
    File.mkdir_p!(root)
    git = &System.cmd("git", &1, cd: root, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])
    {_, 0} = git.(~w(init -q -b main))
    {_, 0} = git.(~w(remote add origin https://github.com/acme/widgets.git))

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => id,
        "title" => id,
        "workspaceRoot" => root
      })

    await_row(id, & &1)
    root
  end

  # Every read answers `answer.(ref)` for each pull request, and tells `asked/1` of it.
  defp reader!(answer) do
    test_pid = self()

    Application.put_env(:hal_c2, :pull_request_reader, fn refs ->
      for ref <- refs, do: send(test_pid, {:asked, ref["projectId"]})
      Map.new(refs, &{&1, answer.(&1)})
    end)

    on_exit(fn -> Application.delete_env(:hal_c2, :pull_request_reader) end)
  end

  # The projects whose links' pull requests were asked about while `fun` ran, sorted.
  defp asked(fun) do
    fun.()
    Enum.sort(drain_asked([]))
  end

  defp drain_asked(projects) do
    receive do
      {:asked, project} -> drain_asked([project | projects])
    after
      0 -> projects
    end
  end

  # Asks for #`number` as a refresh does, and waits for its read.
  defp request!(number) do
    Sync.request(ref(number))
    handled!(Sync)
    handled!(Sync)
  end

  # Tells Sync of `pull` as a refresh or a read elsewhere does, and waits for its read.
  defp told!(sync, what, pull) do
    case what do
      :seen -> Sync.seen([pull])
      :told -> Sync.told(pull)
      :request -> Sync.request(pull)
    end

    handled!(sync)
    handled!(sync)
  end

  # `ms` pass for every read Sync has made.
  defp later!(ms) do
    :sys.replace_state(Sync, fn state ->
      %{state | last_synced: Map.new(state.last_synced, fn {key, at} -> {key, at - ms} end)}
    end)
  end

  defp numbered(id, number), do: Enum.find(pull_requests(id), &(&1["number"] == number))

  # Writes the thread's entity past the commands, as a move does: gone, or back as it
  # was elsewhere.
  defp written!(id, patch),
    do: {:ok, _} = HalC2.Streams.commit(id, :thread, [{"thread", id, patch}])

  # Removes the link and adds it back, and returns the thread as that left it.
  defp relink!(id, number) do
    {:ok, _} = unlink(id, number)
    {:ok, _} = link(id, number, "manual")
    current(id)
  end

  defp late_answer(:forbidden), do: {:error, {:forbidden, "Not yours."}}

  defp late_answer({:ok, state}),
    do: %{
      "title" => "PR 5",
      "state" => state,
      "isDraft" => false,
      "headBranch" => "feature",
      "baseBranch" => "main",
      "updatedAt" => "2026-03-01T00:00:00Z"
    }

  defp sync_branch(id, expected, found),
    do:
      Orchestration.dispatch(%{
        "type" => "thread.pull-request.sync",
        "threadId" => id,
        "projectId" => "p1",
        "expected" => expected,
        "branchPullRequest" => found
      })

  # Gives the thread a legacy `linkedPullRequest`: alone, as a payload older than
  # `pullRequests` stored it, or beside the `pullRequests` given.
  defp legacy!(id, linked, pull_requests \\ nil) do
    patch =
      if pull_requests,
        do: %{"s" => %{"linkedPullRequest" => linked, "pullRequests" => pull_requests}},
        else: %{"s" => %{"linkedPullRequest" => linked}, "u" => ["pullRequests"]}

    {:ok, _} = HalC2.Streams.commit(id, :thread, [{"thread", id, patch}])
  end

  defp legacy_update(id, linked),
    do:
      Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => id,
        "linkedPullRequest" => linked
      })

  defp digits_link(digits, source),
    do: %{
      "host" => "github.com",
      "repository" => "acme/widgets",
      "number" => digits,
      "url" => "#{@url}#{digits}",
      "source" => source,
      "linkedAt" => "2026-01-01T00:00:00.000Z"
    }

  # Appends `record` to the thread's stored links as is, as an older MC or import left it.
  defp append_stored!(id, record) do
    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [
        {"thread", id, %{"s" => %{"pullRequests" => thread(id)["pullRequests"] ++ [record]}}}
      ])
  end

  defp current(id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
  defp thread(id), do: StreamState.get(current(id), "thread")[id]
  defp pull_requests(id), do: Links.of(thread(id))

  # Waits on the sidebar until the stream's row satisfies `fun`.
  defp await_row(id, fun) do
    case HalC2.Shell.row(node(), id) do
      {_kind, row} -> if fun.(row), do: row, else: await_next_row(id, fun)
      nil -> await_next_row(id, fun)
    end
  end

  defp await_next_row(id, fun) do
    receive do
      {:hal_c2_shell, {:rows, _, rows}} ->
        case List.keyfind(rows, id, 0) do
          {^id, {_kind, row}} -> if fun.(row), do: row, else: await_next_row(id, fun)
          nil -> await_next_row(id, fun)
        end
    after
      30_000 -> flunk("#{id}'s row never changed as expected")
    end
  end

  defp rules!(dir, rules), do: File.write!(Path.join(dir, "rules.json"), JSON.encode!(rules))

  defp calls(dir, fragment) do
    case File.read(Path.join(dir, "gh.log")) do
      {:ok, log} ->
        log
        |> String.split("\n", trim: true)
        |> Enum.map(&JSON.decode!/1)
        |> Enum.filter(&String.contains?(Enum.join(&1["args"], " "), fragment))

      {:error, :enoent} ->
        []
    end
  end

  # A sweep with nothing remembered of the ones before.
  defp restart_discovery do
    :ok = stop_supervised(Discovery)
    start_supervised!({Discovery, interval: nil})
    :ok = Discovery.sweep()
  end

  defp graphql_calls(dir, operation),
    do: dir |> calls("graphql") |> Enum.filter(&String.contains?(&1["stdin"], operation))

  defp open_pull(number, branch),
    do: %{
      "number" => number,
      "url" => "#{@url}#{number}",
      "state" => "OPEN",
      "headRefName" => branch,
      "headRefOid" => "sha-#{number}"
    }

  # Every alias answers alike, so the order a batch asks in does not matter.
  defp summary_rule(state, merged_at) do
    pr = %{
      "title" => "PR",
      "url" => "#{@url}5",
      "state" => state,
      "isDraft" => false,
      "headRefName" => "feature",
      "baseRefName" => "main",
      "updatedAt" => "2026-03-01T00:00:00Z",
      "mergedAt" => merged_at,
      "author" => %{"login" => "someone"}
    }

    %{
      "args" => ["api graphql"],
      "stdin" => ["PullRequestSummaries"],
      "stdout" => %{"data" => %{"s0" => %{"pullRequest" => pr}, "s1" => %{"pullRequest" => pr}}}
    }
  end

  # #1, reopened.
  defp reopened_rule,
    do: %{
      "args" => ["api graphql"],
      "stdin" => ["PullRequestSummaries"],
      "summaries" => %{
        "acme/widgets#1" => %{
          "number" => 1,
          "title" => "PR 1",
          "url" => "#{@url}1",
          "state" => "OPEN",
          "isDraft" => false,
          "headRefName" => "feature",
          "baseRefName" => "main",
          "updatedAt" => "2026-03-02T00:00:00Z",
          "author" => %{"login" => "someone"}
        }
      }
    }

  defp stack_rule(404),
    do: %{"args" => ["stacks?pull_request="], "stderr" => "HTTP 404: Not Found", "exit" => 1}

  defp stack_rule(numbers) do
    %{
      "args" => ["stacks?pull_request="],
      "stdout" => [
        %{
          "id" => 42,
          "number" => 1,
          "html_url" => "https://github.com/acme/widgets/stacks/1",
          "base" => "main",
          "pull_requests" =>
            for(
              number <- numbers,
              do: %{
                "number" => number,
                "head" => %{"ref" => "feature-#{number}"},
                "state" => "open"
              }
            )
        }
      ]
    }
  end

  defp stack_rule, do: stack_rule([5, 6])
end
