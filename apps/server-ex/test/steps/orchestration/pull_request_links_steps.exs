defmodule HalC2.Steps.Orchestration.PullRequestLinks do
  @moduledoc "Steps for features/mc/orchestration/pull-request-links.feature."
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Projection.PullRequests
  alias HalC2.Test.Mc.World

  # --- arranging --------------------------------------------------------------------

  step "thread {string} exists in {string} on branch {string}",
       %{args: [thread, project, branch]} = context do
    World.named_thread(context, thread, project, %{"branch" => branch})
  end

  step ~r/^pull request "(?<pr>[^"]+)" (?:is|was) linked to "(?<thread>[^"]+)"(?: by the user)?$/,
       %{args: [pr, thread]} = context do
    context |> link(thread, pr, "manual") |> ok!()
  end

  step "pull request {string} is linked to {string} as a layer of a native stack",
       %{args: [pr, thread]} = context do
    stack_layer(context, thread, pr)
  end

  step "pull request {string} was unlinked from the stack of {string}",
       %{args: [pr, thread]} = context do
    context
    |> stack_layer(thread, pr)
    |> command(thread, "thread.pull-request.unlink", key(pr))
    |> ok!()
  end

  step ~r/^pull request "(?<pr>[^"]+)" was linked to "(?<thread>[^"]+)" as one the thread created(?<unlinked> and then unlinked)?$/,
       %{args: [pr, thread | unlinked]} = context do
    context = context |> link(thread, pr, "created") |> ok!()

    if List.first(unlinked) in [nil, ""],
      do: context,
      else: context |> command(thread, "thread.pull-request.unlink", key(pr)) |> ok!()
  end

  step ~r/^pull request "(?<pr>[^"]+)" is (?:the thread's legacy linked pull request|linked to "(?<thread>[^"]+)" through metadata)$/,
       %{args: args} = context do
    [pr | rest] = args
    thread = List.first(rest) || context.thread

    context
    |> command(thread, "thread.metadata.update", %{"linkedPullRequest" => legacy(context, pr)})
    |> ok!()
  end

  step "the MC discovered pull request {string} for the branch of {string}",
       %{args: [pr, thread]} = context do
    context |> discover(thread, pr) |> ok!()
  end

  step "{string} has no visible linked pull requests", %{args: [thread]} = context do
    assert PullRequests.visible(links(context, thread)) == []
    assert World.thread(context, thread)["branchPullRequest"] != nil
    context
  end

  step "the MC started discovering the pull request for {string}",
       %{args: [thread]} = context do
    Map.put(context, :expected, expected(context, thread))
  end

  step "the thread's branch changed before discovery finished", context do
    context |> command(context.thread, "thread.metadata.update", %{"branch" => "other"}) |> ok!()
  end

  step "the thread's worktree changed before discovery finished", context do
    worktree = HalC2.Test.Mc.tmp_dir(context.mc, "worktree")

    context
    |> command(context.thread, "thread.metadata.update", %{"worktreePath" => worktree})
    |> ok!()
  end

  step "the project's workspace root changed before discovery finished", context do
    project = World.project(context)
    root = HalC2.Test.Mc.tmp_dir(context.mc, "moved")

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => project.id,
        "workspaceRoot" => root
      })

    World.await_row(project.id, &(&1["workspaceRoot"] == root))
    context
  end

  step "the thread's linked pull request changed before discovery finished", context do
    context
    |> command(context.thread, "thread.metadata.update", %{
      "linkedPullRequest" => legacy(context, "acme/app#20")
    })
    |> ok!()
  end

  # --- acting -----------------------------------------------------------------------

  step "a client links pull request {int} of {string} on {string} to {string}",
       %{args: [number, repository, host, thread]} = context do
    link(context, thread, "#{repository}##{number}", "manual", host)
  end

  step "a client links pull request {string} to {string} again",
       %{args: [pr, thread]} = context do
    link(context, thread, pr, "manual")
  end

  step ~r/^(?<who>the user|an agent) links pull request "(?<pr>[^"]+)" to "(?<thread>[^"]+)"$/,
       %{args: [who, pr, thread]} = context do
    context
    |> link(thread, pr, if(who == "the user", do: "manual", else: "agent"))
    |> ok!()
  end

  step "a client unlinks pull request {string} from {string}", %{args: [pr, thread]} = context do
    command(context, thread, "thread.pull-request.unlink", key(pr))
  end

  step "a client updates the metadata of {string} with linked pull request {string}",
       %{args: [thread, pr]} = context do
    context
    |> command(thread, "thread.metadata.update", %{"linkedPullRequest" => legacy(context, pr)})
    |> ok!()
  end

  step "the MC syncs the host state of {string} as merged", %{args: [pr]} = context do
    snapshot = %{"state" => "merged", "title" => "PR", "syncedAt" => World.iso_from_now(0)}

    context
    |> command(context.thread, "thread.pull-request-link.sync", sync(pr, snapshot))
    |> ok!()
  end

  step "the MC syncs the host state of {string} for {string}",
       %{args: [pr, thread]} = context do
    snapshot = %{"state" => "open", "title" => "PR", "syncedAt" => World.iso_from_now(0)}
    command(context, thread, "thread.pull-request-link.sync", sync(pr, snapshot))
  end

  step "the MC discovers pull request {string} for the branch of {string}",
       %{args: [pr, thread]} = context do
    context |> discover(thread, pr) |> ok!()
  end

  step "the discovery result is applied", context do
    discover(context, context.thread, "acme/app#7", context.expected)
  end

  step "the MC applies a discovered pull request for {string}", %{args: [thread]} = context do
    discover(context, thread, "acme/app#7")
  end

  # --- refreshing host state ----------------------------------------------------------

  # The threads with an active pull request are the ones whose links the MC asks the
  # host about when it refreshes (`HalC2.PullRequests.Sync`). The project is a GitHub
  # checkout and `gh` is a fake that says every pull request it is asked about is open,
  # so a thread counts as active exactly when `gh` is asked about its pull request.
  # Beside the settled thread, "still-open" links an open pull request and stays active.
  step "{string} links pull request {string} and settled after it merged",
       %{args: [thread, pr]} = context do
    merged = %{
      "state" => "merged",
      "title" => "PR",
      "mergedAt" => World.iso_from_now(-60_000),
      "syncedAt" => World.iso_from_now(0)
    }

    World.github_remote(context, World.project(context, "demo").root, "acme/app")

    context =
      context
      |> World.cli_rules([
        %{"args" => ["stacks?pull_request="], "stdout" => []},
        %{
          "args" => ["api graphql"],
          "stdin" => ["PullRequestSummaries"],
          "stdout" => %{"data" => Map.new(0..3, &{"s#{&1}", %{"pullRequest" => open_summary()}})}
        }
      ])
      |> link(thread, pr, "manual")
      |> ok!()
      |> command(thread, "thread.pull-request-link.sync", sync(pr, merged))
      |> ok!()
      |> command(thread, "thread.settle", %{})
      |> ok!()

    World.await_row(World.thread_id(context, thread), fn row ->
      row["settledOverride"] == "settled" and
        match?([%{"snapshot" => %{"state" => "merged"}}], row["pullRequests"])
    end)

    # The sync starts knowing the settled thread; the open one is linked under its eyes
    # and read at once.
    HalC2.Test.Mc.ensure({HalC2.PullRequests.Sync, interval: nil})

    context =
      context
      |> World.create_thread("still-open", "demo", %{"branch" => "feature/y"})
      |> link("still-open", "acme/app#13", "manual")
      |> ok!()

    World.await_row(World.thread_id(context, "still-open"), fn row ->
      match?([%{"snapshot" => %{"state" => "open"}}], row["pullRequests"])
    end)

    Map.put(context, :thread, thread)
  end

  step "the MC refreshes pull request state", context do
    before = length(summary_reads(context))
    :ok = HalC2.PullRequests.Sync.sweep()
    Map.put(context, :refresh_reads, Enum.drop(summary_reads(context), before))
  end

  step "{string} is not listed among the threads with an active pull request",
       %{args: [thread]} = context do
    [%{"number" => settled}] = links(context, thread)
    [%{"number" => open}] = links(context, "still-open")

    # The refresh asked the host about the open pull request, and not about this one,
    # neither now nor at any time since it settled.
    assert [_ | _] = context.refresh_reads
    assert Enum.any?(context.refresh_reads, &(&1 =~ "pullRequest(number: #{open})"))
    refute Enum.any?(summary_reads(context), &(&1 =~ "pullRequest(number: #{settled})"))

    assert %{"settledOverride" => "settled"} = World.thread(context, thread)
    assert [%{"snapshot" => %{"state" => "merged"}}] = links(context, thread)
    context
  end

  # --- outcomes ---------------------------------------------------------------------

  step ~r/^thread "(?<thread>[^"]+)" (?:lists pull request|lists|shows) "(?<pr>[^"]+)"(?: again)?$/,
       %{args: [thread, pr]} = context do
    assert pr in visible(context, thread)
    context
  end

  step "thread {string} lists pull request {string} once", %{args: [thread, pr]} = context do
    assert Enum.count(links(context, thread), &(PullRequests.key(&1) == full_key(pr))) == 1
    context
  end

  step "thread {string} lists pull requests {string} and {string}",
       %{args: [thread, a, b]} = context do
    assert visible(context, thread) == [a, b]
    context
  end

  step ~r/^thread "(?<thread>[^"]+)" (?:no longer lists|does not show) "(?<pr>[^"]+)"$/,
       %{args: [thread, pr]} = context do
    refute pr in visible(context, thread)
    context
  end

  step "the thread's activity time moves to the link time", context do
    assert {:ok, _} = context.reply
    [link] = links(context, context.thread)
    assert World.thread(context, context.thread)["updatedAt"] == link["linkedAt"]
    assert link["linkedAt"] > context.before_updated
    context
  end

  step "no event is recorded", context do
    assert {:ok, _} = context.reply
    assert World.state(context, context.thread).seq == context.before_seq
    context
  end

  step "a later stack sync does not link {string} again", %{args: [pr]} = context do
    # The sync names the layer again and offers it back as a stack link.
    context = stack_sync(context, context.thread, pr)
    context |> link(context.thread, pr, "stack") |> ok!()
    refute pr in visible(context, context.thread)

    assert Enum.find(links(context, context.thread), &(PullRequests.key(&1) == full_key(pr)))[
             "source"
           ] ==
             "stack-dismissed"

    context
  end

  # What the turn writer and discovery do when they find a pull request the thread made.
  step "the MC finding {string} for {string} again does not link it",
       %{args: [pr, thread]} = context do
    seq = World.state(context, thread).seq
    :ok = HalC2.PullRequests.Opened.link(World.thread_id(context, thread), [url(pr)])
    assert World.state(context, thread).seq == seq

    # The same link sent on a read from before the unlink.
    context
    |> link(thread, pr, "created", "github.com", %{"automatic" => true})
    |> ok!()

    assert World.state(context, thread).seq == seq
    refute pr in visible(context, thread)
    context
  end

  step "thread {string} has no legacy linked pull request", %{args: [thread]} = context do
    assert {:ok, _} = context.reply
    assert World.thread(context, thread)["linkedPullRequest"] == nil
    context
  end

  step "the link shows state merged", context do
    assert [%{"snapshot" => %{"state" => "merged"}}] = links(context, context.thread)
    context
  end

  step "the thread's activity time is unchanged", context do
    assert World.thread(context, context.thread)["updatedAt"] == context.before_updated
    context
  end

  step ~r/^thread "(?<thread>[^"]+)" (?:still )?records "(?<pr>[^"]+)" as its branch pull request$/,
       %{args: [thread, pr]} = context do
    {repository, number} = parse(pr)

    World.await_row(
      World.thread_id(context, thread),
      &match?(%{"repository" => ^repository, "number" => ^number}, &1["branchPullRequest"]),
      5_000
    )

    assert %{"repository" => ^repository, "number" => ^number} =
             World.thread(context, thread)["branchPullRequest"]

    # A branch set to fail was asked, so the others were found past its failure.
    if failing = context[:failing_branch],
      do: assert(World.cli_calls(context, "--head #{failing}") != [])

    context
  end

  step ~r/^thread "(?<thread>[^"]+)" records no branch pull request(?: from that look-up)?$/,
       %{args: [thread]} = context do
    assert World.thread(context, thread)["branchPullRequest"] == nil
    context
  end

  # --- branch discovery (`HalC2.PullRequests.Discovery`) -----------------------------
  #
  # The project is a GitHub checkout of "acme/app" and `gh` is a fake. A look-up is a
  # read of the repository's open pull requests or a `pr list --head <branch>` call in
  # the fake's log, and a sweep is
  # `Discovery.sweep/0` (the service started without its timer), after the sidebar
  # rows the service reads have been flushed.

  step "{string} is created", %{args: [thread]} = context do
    context = discoverable(context)
    watched = "#{thread}-created"

    context
    |> World.named_thread(watched, "demo", %{"branch" => "feature/x"})
    |> Map.merge(%{watched: watched, thread: thread})
    |> flush()
  end

  # `"{thread}" is settled|unarchived` is the MCP thread-tools outcome step,
  # which delegates here for this file: "unarchived" is the discovery trigger
  # (archived first, discovery watching, then unarchived) and "settled"
  # arranges the thread the sync cadence then observes.
  def arrange_state(context, thread, "unarchived") do
    context = context |> command(thread, "thread.archive", %{}) |> ok!()
    World.await_row(World.thread_id(context, thread), &(&1["archivedAt"] != nil))

    context
    |> discoverable()
    |> command(thread, "thread.unarchive", %{})
    |> ok!()
    |> flush()
  end

  def arrange_state(context, thread, "settled") do
    context = context |> command(thread, "thread.settle", %{}) |> ok!()
    World.await_row(World.thread_id(context, thread), &(&1["settledOverride"] == "settled"))
    context
  end

  step "the branch or worktree of {string} is changed", %{args: [thread]} = context do
    context
    |> discoverable()
    |> command(thread, "thread.metadata.update", %{"branch" => "feature/y"})
    |> ok!()
    |> flush()
  end

  # "the user un-settles {string}" is the shared threads step, which
  # delegates here for this file: the thread is settled and discovery is
  # watching before the un-settle lands.
  def un_settle_trigger(context, thread) do
    context = context |> command(thread, "thread.settle", %{}) |> ok!()
    World.await_row(World.thread_id(context, thread), &(&1["settledOverride"] == "settled"))

    context
    |> discoverable()
    |> command(thread, "thread.unsettle", %{})
    |> ok!()
    |> flush()
  end

  step "a turn of {string} ends", %{args: [thread]} = context do
    context |> discoverable() |> World.add_run(thread, "completed")
  end

  # A checkpoint is captured in the same commit that ends its run
  # (`HalC2.Orchestration.TurnWriter`), so a completed run carrying one is
  # what a capture looks like to the row discovery watches.
  step "a checkpoint of {string} is captured", %{args: [thread]} = context do
    at = World.iso_from_now(0)

    context
    |> discoverable()
    |> World.add_run(thread, "completed", nil, %{"checkpointId" => "cp-1"})
    |> World.put_entity(thread, "checkpoint", "cp-1", %{
      "s" => %{
        "id" => "cp-1",
        "threadId" => World.thread_id(context, thread),
        "status" => "ready",
        "createdAt" => at,
        "updatedAt" => at
      }
    })
  end

  # What "a minute passes" means here (the step itself lives in the auto-settle
  # steps and delegates for this file): discovery starts and its minute tick lands.
  def minute_passes(context) do
    # The rows are in first, so no row the service has not seen asks for a
    # look-up of its own: what follows is the timer's alone. The threads features have
    # their own fake host (`context.gh`).
    context = if context[:gh], do: flush(context), else: context |> github_checkout() |> flush()
    HalC2.Test.Mc.ensure(HalC2.PullRequests.Branches)
    pid = HalC2.Test.Mc.ensure({HalC2.PullRequests.Discovery, interval: 60_000})
    context = Map.put(context, :branch_before, branch_calls(context, nil))
    send(pid, :tick)
    context
  end

  step "the MC does not look for the pull request of the branch of {string}",
       %{args: [thread]} = context do
    branch = World.thread(context, thread)["branch"]
    # The tick (and the first sweep the service sends itself at start) is handled.
    _ = :sys.get_state(HalC2.PullRequests.Discovery)

    assert branch_calls(context, branch) == (context[:branch_before] || 0),
           "gh was asked about #{branch}: #{inspect(World.cli_calls(context))}"

    assert World.row(context, thread)["branchPullRequest"] == nil
    context
  end

  step "the MC looks for the pull request of the branch of {string}",
       %{args: [thread]} = context do
    watched = context[:watched] || thread
    branch = World.thread(context, watched)["branch"]

    World.await_row(
      World.thread_id(context, watched),
      &(&1["branchPullRequest"] != nil),
      5_000
    )

    assert branch_calls(context, branch) > (context[:branch_before] || 0),
           "gh was never asked about #{branch}: #{inspect(World.cli_calls(context))}"

    context
  end

  step "thread {string} exists in {string} on branch {string} in the same worktree as {string}",
       %{args: [thread, project, branch, other]} = context do
    context
    |> github_checkout()
    |> World.named_thread(thread, project, %{
      "branch" => branch,
      "worktreePath" => World.thread(context, other)["worktreePath"]
    })
    |> Map.put(:thread, other)
  end

  step "thread {string} exists in {string} on branch {string} in a worktree of its own",
       %{args: [thread, project, branch]} = context do
    worktree = HalC2.Test.Mc.tmp_dir(context.mc, "worktree-#{thread}")

    context
    |> github_checkout()
    |> World.named_thread(thread, project, %{"branch" => branch, "worktreePath" => worktree})
  end

  step "{string} has the open pull request {string}", %{args: [branch, pr]} = context do
    branch_answer(context, branch, pr_entry(pr, "OPEN"))
  end

  step "the open pull requests of {string} are read once", %{args: [repository]} = context do
    [owner, name] = String.split(repository, "/")

    reads =
      for %{"stdin" => stdin} <- World.cli_calls(context),
          is_binary(stdin) and stdin =~ "PullRequestListOpen",
          %{"variables" => %{"owner" => ^owner, "name" => ^name}} <- [JSON.decode!(stdin)],
          do: stdin

    assert length(reads) == 1
    context
  end

  step "neither {string} nor {string} is asked about on its own", %{args: branches} = context do
    for branch <- branches,
        do: assert(World.cli_calls(context, "--head #{branch}") == [])

    context
  end

  step "{string} records {string} and {string} records {string} as their branch pull requests",
       %{args: [a, pr_a, b, pr_b]} = context do
    for {thread, pr} <- [{a, pr_a}, {b, pr_b}] do
      {_repository, number} = parse(pr)
      assert %{"number" => ^number} = World.thread(context, thread)["branchPullRequest"]
    end

    context
  end

  step "thread {string} is settled and records no branch pull request",
       %{args: [thread]} = context do
    context = context |> command(thread, "thread.settle", %{}) |> ok!()
    World.await_row(World.thread_id(context, thread), &(&1["settledOverride"] == "settled"))
    assert World.thread(context, thread)["branchPullRequest"] == nil
    context
  end

  step "pull request {string} exists for {string}", %{args: [pr, branch]} = context do
    context =
      context
      |> github_checkout()
      |> branch_answer(branch, pr_entry(pr, "OPEN"))

    # Discovery belongs to this MC's boot set, with its timer (and so its
    # start-up backfill), as in `HalC2.Application`; "the MC starts" (the
    # shared restart step) starts it again.
    HalC2.Test.Mc.ensure(HalC2.PullRequests.Branches)
    HalC2.Test.Mc.ensure({HalC2.PullRequests.Discovery, interval: 60_000})
    context
  end

  step "the MC starts and five look-ups for {string} have failed",
       %{args: [_thread]} = context do
    # No rule answers, so every look-up fails.
    context = if context[:cli], do: context, else: World.fake_cli(context)
    context = github_remote_only(context)
    HalC2.Test.Mc.ensure(HalC2.PullRequests.Branches)
    pid = HalC2.Test.Mc.ensure({HalC2.PullRequests.Discovery, interval: 60_000})
    for _ <- 1..4, do: :ok = HalC2.PullRequests.Discovery.sweep()
    Map.put(context, :discovery, pid)
  end

  step "the MC no longer looks for the branch pull request of {string} on its periodic sweep",
       %{args: [thread]} = context do
    refute Map.has_key?(
             :sys.get_state(context.discovery).backfill,
             World.thread_id(context, thread)
           )

    before = branch_calls(context, nil)
    :ok = HalC2.PullRequests.Discovery.sweep()
    assert branch_calls(context, nil) == before
    assert World.thread(context, thread)["branchPullRequest"] == nil
    context
  end

  step "the branch {string} has a pull request in a repository that is not the one of {string}",
       %{args: [branch, _project]} = context do
    context
    |> github_checkout()
    |> branch_answer(branch, pr_entry("acme/other#7", "OPEN"))
  end

  step "the folder of {string} has no remote the MC recognises",
       %{args: [project]} = context do
    root = World.project(context, project).root
    World.git!(root, ["remote", "add", "origin", "https://git.example.com/acme/app.git"])
    if context[:cli], do: context, else: World.fake_cli(context)
  end

  # A remote with no host at all: a bare repository beside the project, by its path.
  # The thread links a pull request, and discovery and the sync service run with their
  # timers, as at boot.
  step "the project's \"origin\" is a local folder path with no hosting provider", context do
    context = if context[:cli], do: context, else: World.fake_cli(context)
    root = World.project(context, "demo").root
    bare = HalC2.Test.Mc.tmp_dir(context.mc, "plain-remote.git")
    World.git!(bare, ["init", "-q", "--bare", "-b", "main", bare])
    World.git!(root, ["remote", "add", "origin", bare])
    World.git!(root, ["push", "-q", "-u", "origin", World.git!(root, ~w(branch --show-current))])
    context = context |> link("t1", "acme/app#12", "manual") |> ok!()
    HalC2.Test.Mc.ensure(HalC2.PullRequests.Branches)
    HalC2.Test.Mc.ensure({HalC2.PullRequests.Discovery, interval: 60_000})
    HalC2.Test.Mc.ensure({HalC2.PullRequests.Sync, interval: 60_000})
    context
  end

  step "the MC starts and the project's threads load with their pull request rows", context do
    assert "acme/app#12" in visible(context, "t1")
    root = World.project(context, "demo").root
    assert HalC2.Vcs.branch_pull_request(root, "feature/x") == nil
    :ok = HalC2.PullRequests.Discovery.sweep()
    :ok = HalC2.PullRequests.Sync.sweep()
    assert "acme/app#12" in visible(context, "t1")
    context
  end

  # Discovery has already looked at the project once, remote-less, before the turn.
  step "the thread's project had no remote when the turn started", context do
    context = if context[:cli], do: context, else: World.fake_cli(context)
    HalC2.Test.Mc.ensure(HalC2.PullRequests.Branches)
    HalC2.Test.Mc.ensure({HalC2.PullRequests.Discovery, interval: nil})
    flush(context)
    :ok = HalC2.PullRequests.Discovery.sweep()
    assert World.thread(context, "t1")["branchPullRequest"] == nil
    context
  end

  # The turn ends as its run completes, which asks discovery for the thread fresh.
  step "the turn adds the remote {string} and opens a pull request for its branch",
       %{args: ["origin"]} = context do
    context =
      context
      |> github_checkout()
      |> branch_answer("feature/x", pr_entry("acme/app#12", "OPEN"))

    at = World.iso_from_now(0)

    World.put_entity(context, "t1", "run", "run-remote", %{
      "s" => %{
        "id" => "run-remote",
        "threadId" => World.thread_id(context, "t1"),
        "ordinal" => 1,
        "status" => "completed",
        "requestedAt" => at,
        "startedAt" => at,
        "completedAt" => at,
        "updatedAt" => at
      }
    })
  end

  step "the pull request is linked to the thread when the turn ends", context do
    World.await_row(
      World.thread_id(context, "t1"),
      &(get_in(&1, ["branchPullRequest", "number"]) == 12)
    )

    context
  end

  step "the host is not asked about {string}", %{args: [thing]} = context do
    assert asked_about(context, thing) == (context[:asked_before] || 0),
           "the host was asked about #{thing}"

    context
  end

  step "thread {string} is in a worktree that has been removed",
       %{args: [thread]} = context do
    worktree = HalC2.Test.Mc.tmp_dir(context.mc, "gone-worktree")

    context =
      context
      |> github_checkout()
      |> command(thread, "thread.metadata.update", %{"worktreePath" => worktree})
      |> ok!()

    File.rm_rf!(worktree)
    context
  end

  # The branch shows no pull request, so it is asked about alone, where its checkout is.
  step "thread {string} is in a worktree folder that still exists but no longer has a .git",
       %{args: [thread]} = context do
    worktree = HalC2.Test.Mc.tmp_dir(context.mc, "gitless-worktree")
    File.mkdir_p!(worktree)

    context
    |> github_checkout()
    |> Map.update(:open_pulls, %{}, &Map.delete(&1, "feature/x"))
    |> branch_answer("feature/x", [])
    |> command(thread, "thread.metadata.update", %{"worktreePath" => worktree})
    |> ok!()
    |> Map.put(:gitless_worktree, worktree)
  end

  step "the auto-settle sweep reads the pull request of {string} from the folder of {string} too",
       %{args: [_thread, project]} = context do
    root = World.project(context, project).root
    HalC2.Test.Mc.ensure(HalC2.Settings)
    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "sidebarAutoSettleOnMerge", true), version)
    HalC2.Test.Mc.ensure({HalC2.Orchestration.Settlement, interval: nil})
    # Forgotten, so the sweep asks the branch again rather than reusing discovery's answer.
    HalC2.PullRequests.Branches.forget(root)
    HalC2.PullRequests.Branches.forget(context.gitless_worktree)
    before = length(World.cli_calls(context))
    flush(context)
    :ok = HalC2.Orchestration.Settlement.sweep()

    calls =
      for call <- Enum.drop(World.cli_calls(context), before),
          "feature/x" in call["args"],
          do: call["cwd"]

    assert [_ | _] = calls
    assert Enum.all?(calls, &same_folder?(&1, root)), "looked up from #{inspect(calls)}"
    context
  end

  step "the pull request of {string} is looked up from the folder of {string}",
       %{args: [branch, project]} = context do
    calls =
      for call <- World.cli_calls(context),
          branch in call["args"] or call["stdin"] =~ "PullRequestListOpen",
          do: call

    assert [_ | _] = calls
    root = World.project(context, project).root

    assert Enum.all?(calls, &same_folder?(&1["cwd"], root)),
           "looked up from #{inspect(Enum.map(calls, &{&1["cwd"], &1["args"]}))}"

    context
  end

  step "thread {string} has no worktree of its own and records {string} as its branch pull request",
       %{args: [thread, pr]} = context do
    context
    |> github_checkout()
    |> discover(thread, pr)
    |> ok!()
  end

  step "thread {string} has no worktree of its own and records the merged {string} of {string} as its branch pull request",
       %{args: [thread, pr, branch]} = context do
    context = context |> github_checkout() |> serve_state(pr, "MERGED")
    node = Map.put(context.pr_nodes[pr], "headRefName", branch)

    context
    |> Map.update!(:pr_nodes, &Map.put(&1, pr, node))
    |> serve(%{})
    |> discover(thread, pr)
    |> ok!()
  end

  step "the user linked {string} to {string}", %{args: [pr, thread]} = context do
    context |> serve_state(pr, "OPEN") |> link(thread, pr, "manual") |> ok!()
  end

  step "the folder of {string} moves to {string} and the MC finds no branch pull request for {string}",
       %{args: [thread, branch, branch]} = context do
    context =
      context
      |> branch_answer(branch, [])
      |> command(thread, "thread.metadata.update", %{"branch" => branch})
      |> ok!()

    HalC2.Test.Mc.ensure(HalC2.PullRequests.Branches)
    HalC2.Test.Mc.ensure({HalC2.PullRequests.Discovery, interval: nil})
    flush(context)
    :ok = HalC2.PullRequests.Discovery.sweep()
    flush(context)
  end

  step "{string} is still linked to {string}", %{args: [pr, thread]} = context do
    assert pr in visible(context, thread)
    context
  end

  step("{string} is merged", %{args: [pr]} = context, do: serve_state(context, pr, "MERGED"))
  step("{string} is closed", %{args: [pr]} = context, do: serve_state(context, pr, "CLOSED"))
  step("{string} is open", %{args: [pr]} = context, do: serve_state(context, pr, "OPEN"))

  # A summary read that fails, or one GitHub answers without the pull request.
  step ~r/^GitHub (?<answer>cannot be asked|knows nothing) about "(?<pr>[^"]+)"$/,
       %{args: [answer, pr]} = context do
    case answer do
      "cannot be asked" ->
        serve(context, %{"stderr" => "error connecting to api.github.com\n", "exit" => 1})

      "knows nothing" ->
        context |> Map.update!(:pr_nodes, &Map.delete(&1, pr)) |> serve(%{})
    end
  end

  step "thread {string} is in its own worktree and records the merged {string} as its branch pull request",
       %{args: [thread, pr]} = context do
    worktree = HalC2.Test.Mc.tmp_dir(context.mc, "own-worktree")

    context
    |> github_checkout()
    |> serve_state(pr, "MERGED")
    |> command(thread, "thread.metadata.update", %{"worktreePath" => worktree})
    |> ok!()
    |> discover(thread, pr)
    |> ok!()
  end

  step ~r/^thread "(?<thread>[^"]+)" has only the legacy single link, to the (?<state>merged|open) "(?<pr>[^"]+)"$/,
       %{args: [thread, state, pr]} = context do
    # An older payload: `linkedPullRequest` set, `pullRequests` explicitly empty.
    context
    |> github_checkout()
    |> serve_state(pr, if(state == "merged", do: "MERGED", else: "OPEN"))
    |> World.patch_thread(thread, %{
      "linkedPullRequest" => legacy(context, pr),
      "pullRequests" => []
    })
  end

  step "a new pull request {string} is open for {string}", %{args: [pr, branch]} = context do
    branch_answer(context, branch, pr_entry(pr, "OPEN"))
  end

  step ~r/^the linked pull request of "(?<thread>[^"]+)" is (?:still )?"(?<pr>[^"]+)"$/,
       %{args: [thread, pr]} = context do
    {_repository, number} = parse(pr)
    assert World.thread(context, thread)["linkedPullRequest"]["number"] == number
    context
  end

  step "thread {string} exists in {string} on branch {string} with pull request {string}",
       %{args: [thread, project, branch, pr]} = context do
    context
    |> github_checkout()
    |> branch_answer(branch, pr_entry(pr, "OPEN"))
    |> World.named_thread(thread, project, %{"branch" => branch})
    |> Map.put(:thread, "t1")
  end

  # The branch shows no open pull request, so it is asked about alone, and that fails.
  step "the look-up for {string} fails", %{args: [branch]} = context do
    context
    |> Map.update(:open_pulls, %{}, &Map.delete(&1, branch))
    |> serve_open()
    |> World.cli_rules(%{
      "args" => ["pr list", "--head #{branch}"],
      "stderr" => "error connecting to api.github.com\n",
      "exit" => 1
    })
    |> Map.put(:failing_branch, branch)
  end

  step "the MC looks for branch pull requests", context do
    HalC2.Test.Mc.ensure(HalC2.PullRequests.Branches)
    HalC2.Test.Mc.ensure({HalC2.PullRequests.Discovery, interval: nil})
    context = Map.put(context, :asked_before, asked_about(context, "feature/x"))
    flush(context)
    :ok = HalC2.PullRequests.Discovery.sweep()
    context
  end

  step "the MC looks for branch pull requests and finds none for {string}",
       %{args: [branch]} = context do
    context = branch_answer(context, branch, [])
    HalC2.Test.Mc.ensure(HalC2.PullRequests.Branches)
    HalC2.Test.Mc.ensure({HalC2.PullRequests.Discovery, interval: nil})
    flush(context)
    :ok = HalC2.PullRequests.Discovery.sweep()
    context
  end

  step "the host is asked about {string} once", %{args: [thing]} = context do
    assert asked_about(context, thing) == (context[:asked_before] || 0) + 1
    context
  end

  step "both {string} and {string} record the pull request it answered",
       %{args: [a, b]} = context do
    for thread <- [a, b] do
      assert %{"number" => 7} = World.thread(context, thread)["branchPullRequest"]
    end

    context
  end

  # A look-up that found #7 and has not recorded it: the answer is in discovery's
  # cache (a sweep found it) and the thread records none (cleared since), so the
  # next sweep must confirm the cached answer with the host before writing it,
  # and its write carries what it was decided from (`expected`).
  step "the MC found {string} for the branch of {string}", %{args: [pr, thread]} = context do
    context =
      context
      |> github_checkout()
      |> branch_answer("feature/x", pr_entry(pr, "OPEN"))

    HalC2.Test.Mc.ensure(HalC2.PullRequests.Branches)

    HalC2.Test.Mc.ensure({HalC2.PullRequests.Discovery, interval: nil})
    flush(context)
    :ok = HalC2.PullRequests.Discovery.sweep()
    assert World.thread(context, thread)["branchPullRequest"] != nil

    context
    |> command(thread, "thread.pull-request.sync", %{
      "projectId" => World.thread(context, thread)["projectId"],
      "expected" => expected(context, thread),
      "branchPullRequest" => nil
    })
    |> ok!()
    |> flush()
    |> Map.put(:found_pr, pr)
  end

  step "the branch came to show another pull request before the result was recorded",
       context do
    branch_answer(context, "feature/x", pr_entry("acme/app#9", "OPEN"))
  end

  step "{string} changed state before the result was recorded", %{args: [pr]} = context do
    branch_answer(context, "feature/x", pr_entry(pr, "CLOSED"))
  end

  step "the folder of {string} was changed before the result was recorded",
       %{args: [project]} = context do
    context = in_flight_lookup(context)
    moved = HalC2.Test.Mc.tmp_dir(context.mc, "moved-folder")

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => World.project(context, project).id,
        "workspaceRoot" => moved
      })

    World.await_row(World.project(context, project).id, &(&1["workspaceRoot"] == moved))
    context
  end

  step "project {string} was deleted before the result was recorded",
       %{args: [project]} = context do
    context = in_flight_lookup(context)
    id = World.project(context, project).id

    {:ok, _} =
      HalC2.Projects.mutate(%{"type" => "project.delete", "projectId" => id, "force" => true})

    await_until(fn ->
      case HalC2.Shell.row(node(), id) do
        nil -> true
        {_kind, row} -> row["deletedAt"] != nil
      end
    end)

    context
  end

  step "the look-up finishes", context do
    case context[:lookup_task] do
      nil ->
        flush(context)
        :ok = HalC2.PullRequests.Discovery.sweep()

      task ->
        :ok = Task.await(task, 15_000)
    end

    Map.delete(context, :lookup_task)
  end

  # Starts a sweep whose confirming host read is still answering (the fake
  # sleeps), so the scenario can change what the look-up was decided from
  # before its write lands.
  defp in_flight_lookup(context) do
    context =
      context
      |> branch_answer("feature/x", pr_entry(context.found_pr, "OPEN"))
      |> serve_open(%{"sleep" => 2})

    before = branch_calls(context, "feature/x")
    task = Task.async(fn -> HalC2.PullRequests.Discovery.sweep() end)
    await_cli(context, &(branch_calls(&1, "feature/x") > before))
    Map.put(context, :lookup_task, task)
  end

  # --- host sync (`HalC2.PullRequests.Sync`) -------------------------------------------
  #
  # The fake's batched summary read answers from `context.pr_nodes` (see
  # `serve/1` below), so "asked about #12" is a `PullRequestSummaries` call
  # naming it. Cadence time is the sweep's own last-read clock; a step that
  # runs a sweep "N minutes after the last read" moves that clock back
  # instead of waiting.

  step "pull request {string} is linked to {string} and to {string}",
       %{args: [pr, a, b]} = context do
    # Both links already carry a snapshot, so the sweep — not the
    # read-at-once for a newly linked pull request — is what reads them.
    snapshot = %{"state" => "open", "title" => "PR", "syncedAt" => World.iso_from_now(0)}

    context
    |> github_checkout()
    |> serve_state(pr, "CLOSED")
    |> World.named_thread(b, "demo", %{"branch" => "feature/y"})
    |> link(a, pr, "manual")
    |> ok!()
    |> command(a, "thread.pull-request-link.sync", sync(pr, snapshot))
    |> ok!()
    |> link(b, pr, "manual")
    |> ok!()
    |> command(b, "thread.pull-request-link.sync", sync(pr, snapshot))
    |> ok!()
    |> Map.put(:thread, a)
    |> Map.put(:answered, "closed")
    |> Map.put(:sync_pr, pr)
  end

  step "both {string} and {string} show the state it answered",
       %{args: [a, b]} = context do
    for thread <- [a, b] do
      assert [%{"snapshot" => %{"state" => state}}] = links(context, thread)
      assert state == context.answered
    end

    context
  end

  step "a client links pull request {string} to {string}", %{args: [pr, thread]} = context do
    context =
      context
      |> github_checkout()
      |> serve_state(pr, "OPEN")

    HalC2.Test.Mc.ensure({HalC2.PullRequests.Sync, interval: nil})
    flush(context)

    context
    |> link(thread, pr, "manual")
    |> ok!()
  end

  step "the MC reads {string} from the host and records its state on {string}",
       %{args: [_pr, thread]} = context do
    World.await_row(
      World.thread_id(context, thread),
      &match?([%{"snapshot" => %{"state" => "open"}}], &1["pullRequests"]),
      5_000
    )

    context
  end

  step ~r/^pull request "(?<pr>[^"]+)" is linked to "(?<thread>[^"]+)" and its last read said (?<state>open|closed)$/,
       %{args: [pr, thread, state]} = context do
    read_link(context, pr, thread, state, nil)
  end

  step ~r/^pull request "(?<pr>[^"]+)" is linked to (?:the active thread )?"(?<thread>[^"]+)" and its last read said closed (?<when>8 days ago|an hour ago|without saying when)$/,
       %{args: [pr, thread, closed]} = context do
    ago =
      case closed do
        "8 days ago" -> 8 * 24 * 3_600_000
        "an hour ago" -> 3_600_000
        "without saying when" -> nil
      end

    read_link(context, pr, thread, "closed", ago)
  end

  step ~r/^pull request "(?<pr>[^"]+)" is linked to "(?<thread>[^"]+)" and it has never been read$/,
       %{args: [pr, thread]} = context do
    # The sync service is down while the link appears, so nothing reads it at once and
    # it stays unsynced for the sweep. A service started later begins from the
    # links that exist then.
    _ = ExUnit.Callbacks.stop_supervised(HalC2.PullRequests.Sync)

    context =
      context
      |> github_checkout()
      |> serve_state(pr, "OPEN")
      |> link(thread, pr, "manual")
      |> ok!()

    flush(context)
    HalC2.Test.Mc.ensure({HalC2.PullRequests.Sync, interval: nil})
    Map.put(context, :sync_pr, pr)
  end

  step "pull request {string} is linked to the settled thread {string}",
       %{args: [pr, thread]} = context do
    context = read_link(context, pr, thread, "open", nil)
    id = World.thread_id(context, thread)
    {{:ok, _}, _} = World.dispatch(context, %{"type" => "thread.settle", "threadId" => id})
    World.await_row(id, &(&1["settledOverride"] == "settled"))
    flush(context)
    context
  end

  step "the MC is waiting for the host to answer about {string}, linked to {string}",
       %{args: [pr, thread]} = context do
    test = self()

    # Every read says it is out and answers with the state it is then given.
    Application.put_env(:hal_c2, :pull_request_reader, fn refs ->
      send(test, {:reading, self()})

      receive do
        {:answer, state} -> Map.new(refs, &{&1, pr_answer(&1, state)})
      after
        60_000 -> %{}
      end
    end)

    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :pull_request_reader) end)
    HalC2.Test.Mc.ensure({HalC2.PullRequests.Sync, interval: nil})
    flush(context)
    context = context |> github_checkout() |> link(thread, pr, "manual") |> ok!()
    assert_receive {:reading, reader}, 30_000
    Map.put(context, :reader, reader)
  end

  step "{string} is unlinked from {string} and linked again before the host answers",
       %{args: [pr, thread]} = context do
    [first] = Enum.filter(links(context, thread), &(PullRequests.key(&1) == full_key(pr)))

    context =
      context
      |> command(thread, "thread.pull-request.unlink", key(pr))
      |> ok!()
      |> link(thread, pr, "manual")
      |> ok!()

    [second] = Enum.filter(links(context, thread), &(PullRequests.key(&1) == full_key(pr)))
    assert second["linkedAt"] > first["linkedAt"]
    context
  end

  step "the host's answer arrives and says merged", context do
    # Asked while the service waits for the answer, so it replies once it has dealt with it
    # and before it reads for the new link, which then waits for an answer in turn. What
    # `:sys.get_state/1` sends: calling it would only ask after the answer.
    asked = make_ref()
    send(HalC2.PullRequests.Sync, {:system, {self(), asked}, :get_state})
    send(context.reader, {:answer, "merged"})
    assert_receive {^asked, _state}, 30_000
    context
  end

  step "the new link of {string} to {string} shows no state and {string} is not settled",
       %{args: [thread, pr, thread]} = context do
    # The settling first: a merge written to the new link settles the thread.
    row = settlement_sweep(context, thread)
    assert row["settledOverride"] != "settled" and row["settledAt"] == nil
    [link] = Enum.filter(links(context, thread), &(PullRequests.key(&1) == full_key(pr)))
    assert link["snapshot"] == nil
    refute Map.has_key?(link, "accessRefused")
    context
  end

  step "the MC's read of {string} for the new link says merged, which the link then shows and {string} is settled",
       %{args: [pr, thread]} = context do
    assert_receive {:reading, reader}, 30_000
    send(reader, {:answer, "merged"})
    _ = :sys.get_state(HalC2.PullRequests.Sync, :infinity)

    [link] = Enum.filter(links(context, thread), &(PullRequests.key(&1) == full_key(pr)))
    assert %{"state" => "merged", "mergedAt" => "2" <> _} = link["snapshot"]
    assert %{"settledOverride" => "settled"} = settlement_sweep(context, thread)
    context
  end

  # `thread` once the MC has settled what it settles by itself (a merged pull request's
  # thread is, unless the user turned that off), on rows that are up to date.
  defp settlement_sweep(context, thread) do
    HalC2.Test.Mc.ensure(HalC2.Settings)
    HalC2.Test.Mc.ensure({HalC2.Orchestration.Settlement, interval: nil})
    flush(context)
    :ok = HalC2.Orchestration.Settlement.sweep()
    flush(context)
    World.thread(context, thread)
  end

  # What a read of a pull request answers; one merged was merged just now.
  defp pr_answer(%{"number" => number}, state),
    do: %{
      "mergedAt" => if(state == "merged", do: World.iso_from_now(0)),
      "title" => "PR #{number}",
      "state" => state,
      "isDraft" => false,
      "headBranch" => "feature/x",
      "baseBranch" => "main",
      "updatedAt" => World.iso_from_now(0)
    }

  step "the MC reads {string} from the host", %{args: [pr]} = context do
    before = context[:asked_before] || 0
    await_cli(context, &(summary_calls(&1, pr) > before))
    context
  end

  # A link whose last read, a real sweep, said `state`; `closed_ago` is how long
  # ago a closed one closed in ms, or nil when the read did not say.
  defp read_link(context, pr, thread, state, closed_ago) do
    snapshot =
      %{"state" => state, "title" => "PR", "syncedAt" => World.iso_from_now(0)}
      |> then(fn snapshot ->
        if closed_ago,
          do: Map.put(snapshot, "closedAt", World.iso_from_now(-closed_ago)),
          else: snapshot
      end)

    context =
      context
      |> github_checkout()
      |> serve_state(pr, String.upcase(state))
      |> link(thread, pr, "manual")
      |> ok!()
      |> command(thread, "thread.pull-request-link.sync", sync(pr, snapshot))
      |> ok!()

    HalC2.Test.Mc.ensure({HalC2.PullRequests.Sync, interval: nil})
    flush(context)
    # The last read: a real sweep, which starts the cadence clock.
    :ok = HalC2.PullRequests.Sync.sweep()
    context |> Map.put(:sync_pr, pr) |> Map.put(:asked_before, summary_calls(context, pr))
  end

  step "pull request {string} is linked to an active thread and its last read said it is missing",
       %{args: [pr]} = context do
    gone_link(context, pr, nil)
  end

  step "the host reported a linked pull request as unavailable", context do
    gone_link(context, "acme/app#12", %{"unresolved" => true})
  end

  # A link last read as open, and then not found: the host answers for `pr` with `answer`,
  # nil for a pull request it does not have.
  defp gone_link(context, pr, answer) do
    context = read_link(context, pr, context.thread, "open", nil)
    context = context |> Map.update!(:pr_nodes, &Map.put(&1, pr, answer)) |> serve(%{})
    :ok = HalC2.PullRequests.Sync.sweep()
    assert summary_calls(context, pr) == context.asked_before + 1
    Map.put(context, :asked_before, summary_calls(context, pr))
  end

  step "another routine sync runs within 15 minutes", context do
    # A minute after the read, as the timer does, and shortly before the 15 are over.
    asked = context.asked_before

    context
    |> sync_sweep(60_000)
    |> sync_sweep(14 * 60_000)
    |> Map.put(:asked_before, asked)
  end

  step "the MC skips that pull request", context do
    assert summary_calls(context, context.sync_pr) == context.asked_before
    # Still watched: the next slow read asks for it.
    context = sync_sweep(context, 15 * 60_000)
    assert summary_calls(context, context.sync_pr) == context.asked_before + 1
    context
  end

  step "a read a client asks for reaches the host at once", context do
    before = summary_calls(context, context.sync_pr)
    context = refresh(context, context.sync_pr)
    # No sweep runs: the service has no timer here, so only the request reads it.
    await_cli(context, &(summary_calls(&1, context.sync_pr) > before))
    context
  end

  # Two checkouts of the pull request's repository, each a project with a thread that
  # links it, both last read as open.
  step "pull request {string} is linked to {string} in project {string} and to {string} in project {string}",
       %{args: [pr, t1, p1, t2, p2]} = context do
    {repository, _number} = parse(pr)

    context =
      for {thread, project} <- [{t1, p1}, {t2, p2}], reduce: context do
        context ->
          context = World.create_project(context, project)
          root = World.project(context, project).root
          World.git!(root, ["remote", "add", "origin", "git@github.com:#{repository}.git"])
          World.create_thread(context, thread, project)
      end

    context =
      context
      |> Map.put(:gh_remote, true)
      |> github_checkout()
      |> serve_state(pr, "OPEN")
      |> link(t1, pr, "manual")
      |> ok!()
      |> link(t2, pr, "manual")
      |> ok!()

    HalC2.Test.Mc.ensure({HalC2.PullRequests.Sync, interval: nil})
    flush(context)
    :ok = HalC2.PullRequests.Sync.sweep()
    # The links' rows had it read them too, which may come after the sweep asked for here.
    :sys.get_state(HalC2.PullRequests.Sync)
    for thread <- [t1, t2], do: assert(link_state(context, thread, pr) == "open")
    Map.put(context, :sync_pr, pr)
  end

  step "{string} changed state on the host", %{args: [pr]} = context do
    serve_state(context, pr, "CLOSED")
  end

  step "the host cannot be reached through the checkout of {string}",
       %{args: [project]} = context do
    World.cli_rules(context, %{
      "args" => ["api graphql"],
      "stdin" => ["PullRequestSummaries"],
      "cwd" => World.project(context, project).root,
      "stderr" => "error connecting to api.github.com\n",
      "exit" => 1,
      "outage" => true
    })
  end

  step "thread {string} shows the new state of {string}",
       %{args: [thread, pr]} = context do
    assert link_state(context, thread, pr) == "closed"
    context
  end

  step "{string} is read again through {string} on the next sweep",
       %{args: [pr, project]} = context do
    root = World.project(context, project).root
    id = World.project(context, project).id
    rows = for {name, _} <- context.threads, do: {name, World.thread(context, name)}
    [thread] = for {name, %{"projectId" => ^id}} <- rows, do: name
    # Its read failed, so its thread still shows what the one before said.
    assert link_state(context, thread, pr) == "open"

    rules = context.cli.rules |> File.read!() |> JSON.decode!() |> Enum.reject(& &1["outage"])
    File.write!(context.cli.rules, JSON.encode!(rules))
    before = length(summary_folders(context, pr))
    context = sync_sweep(context, 60_000)

    # Only through it: the other project's read was answered a minute ago.
    assert [folder] = context |> summary_folders(pr) |> Enum.drop(before)
    assert same_folder?(folder, root)
    assert link_state(context, thread, pr) == "closed"
    context
  end

  defp link_state(context, thread, pr) do
    [link] = Enum.filter(links(context, thread), &(PullRequests.key(&1) == full_key(pr)))
    link["snapshot"]["state"]
  end

  # The checkouts `pr` was asked for from, oldest first.
  defp summary_folders(context, pr) do
    {_repository, number} = parse(pr)

    for call <- World.cli_calls(context, "graphql"),
        call["stdin"] =~ "PullRequestSummaries",
        call["stdin"] =~ "pullRequest(number: #{number})",
        do: call["cwd"]
  end

  step "{string} is active", %{args: [thread]} = context do
    assert World.thread(context, thread)["settledOverride"] != "settled"
    assert World.thread(context, thread)["settledAt"] == nil
    context
  end

  step "{string} was reopened on the host", %{args: [pr]} = context do
    serve_state(context, pr, "OPEN")
  end

  step "thread {string} shows {string} as open", %{args: [thread, pr]} = context do
    {_, number} = parse(pr)
    link = Enum.find(links(context, thread), &(&1["number"] == number))
    assert link["snapshot"]["state"] == "open"
    context
  end

  # The host merged `pr` just now, after anything the user said in the thread.
  defp merged_now(context, pr) do
    context = serve_state(context, pr, "MERGED")
    node = Map.put(context.pr_nodes[pr], "mergedAt", World.iso_from_now(0))
    context |> Map.update!(:pr_nodes, &Map.put(&1, pr, node)) |> serve(%{})
  end

  step "a client opening the pull request's details sees {string} merged",
       %{args: [pr]} = context do
    {repository, number} = parse(pr)
    merged_at = World.iso_from_now(0)

    context =
      context
      |> merged_now(pr)
      |> Map.merge(%{
        pr_number: number,
        pr_repository: repository,
        permission: "WRITE",
        pr_fields: %{"state" => "MERGED", "mergedAt" => merged_at}
      })
      |> HalC2.Steps.SourceControl.Shared.answer_pr()

    project = World.project(context, "demo")

    {reply, _} =
      World.call(context, "pullRequests.detail", %{
        "projectId" => project.id,
        "repository" => repository,
        "number" => number
      })

    assert {:ok, %{"state" => "merged"}} = reply
    context
  end

  step "a branch status look-up sees {string} merged", %{args: [pr]} = context do
    {_repository, number} = parse(pr)
    context = context |> merged_now(pr) |> branch_answer("feature/x", pr_entry(pr, "MERGED"))
    HalC2.Test.Mc.ensure(HalC2.PullRequests.Branches)
    root = World.project(context, "demo").root
    HalC2.PullRequests.Branches.forget(root)

    assert %{"number" => ^number, "state" => "merged"} =
             HalC2.Vcs.branch_pull_request(root, "feature/x")

    context
  end

  # The sync service runs without its timer (`read_link/5`), so only a read that asks
  # for this link syncs it.
  step "{string} shows {string} as merged without waiting for the sweep",
       %{args: [thread, pr]} = context do
    {_, number} = parse(pr)
    id = World.thread_id(context, thread)

    World.await_row(id, fn row ->
      Enum.any?(
        PullRequests.visible(row["pullRequests"] || []),
        &(&1["number"] == number and (&1["snapshot"] || %{})["state"] == "merged")
      )
    end)

    context
  end

  step "{string} settles if merge settling is on", %{args: [thread]} = context do
    HalC2.Test.Mc.ensure(HalC2.Settings)
    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "sidebarAutoSettleOnMerge", true), version)
    HalC2.Test.Mc.ensure({HalC2.Orchestration.Settlement, interval: nil})
    flush(context)
    :ok = HalC2.Orchestration.Settlement.sweep()
    World.await_row(World.thread_id(context, thread), &(&1["settledAt"] != nil))
    context
  end

  step "{string} shows {string} as merged", %{args: [thread, pr]} = context do
    read_link(context, pr, thread, "merged", nil)
  end

  step "a read that started before the merge answers that {string} is open",
       %{args: [pr]} = context do
    context = serve_state(context, pr, "OPEN")
    before = summary_calls(context, pr)
    HalC2.PullRequests.Sync.request(key(pr))
    await_cli(context, &(summary_calls(&1, pr) > before))
    # The read is logged as it starts; the sync service is done with it once it
    # answers anything after.
    _ = :sys.get_state(HalC2.PullRequests.Sync)
    flush(context)
  end

  step "{string} still shows {string} as merged", %{args: [thread, pr]} = context do
    {_, number} = parse(pr)
    link = Enum.find(links(context, thread), &(&1["number"] == number))
    assert link["snapshot"]["state"] == "merged"
    context
  end

  step "pull request {string} is linked only to the archived thread {string}",
       %{args: [pr, thread]} = context do
    context
    |> github_checkout()
    |> serve_state(pr, "OPEN")
    |> link(thread, pr, "manual")
    |> ok!()
    |> command(thread, "thread.archive", %{})
    |> ok!()
    |> tap(fn context ->
      World.await_row(World.thread_id(context, thread), &(&1["archivedAt"] != nil))
    end)
  end

  step "pull request {string} is linked to {string} with the state {string}",
       %{args: [pr, thread, state]} = context do
    snapshot = %{"state" => state, "title" => "PR", "syncedAt" => World.iso_from_now(0)}

    context
    |> github_checkout()
    |> link(thread, pr, "manual")
    |> ok!()
    |> command(thread, "thread.pull-request-link.sync", sync(pr, snapshot))
    |> ok!()
    |> Map.put(:sync_pr, pr)
  end

  step "the sweep goes on to the other linked pull requests", context do
    # The host answers again (a working summaries rule replaces the failing
    # one) and the same sweep service reads the link it could not read before.
    context = serve_state(context, context.sync_pr, "OPEN")
    :ok = HalC2.PullRequests.Sync.sweep()
    assert summary_calls(context, context.sync_pr) > context.summary_before
    context
  end

  step "pull request {string} changed state on the host", %{args: [pr]} = context do
    snapshot = %{"state" => "open", "title" => "PR", "syncedAt" => World.iso_from_now(0)}

    context
    |> github_checkout()
    |> serve_state(pr, "CLOSED")
    |> link(context.thread, pr, "manual")
    |> ok!()
    |> command(context.thread, "thread.pull-request-link.sync", sync(pr, snapshot))
    |> ok!()
    |> Map.put(:sync_pr, pr)
  end

  step "the host answers the state of {string} but fails to report its stack",
       %{args: [_pr]} = context do
    World.cli_rules(context, %{
      "args" => ["stacks?pull_request="],
      "stderr" => "error connecting to api.github.com\n",
      "exit" => 1
    })
  end

  step "thread {string} has not recorded the new state", %{args: [thread]} = context do
    assert [%{"snapshot" => %{"state" => "open"}}] = links(context, thread)
    context
  end

  step "the host recovers and the sync sweep runs again", context do
    {_repository, number} = parse(context.sync_pr)

    context =
      World.cli_rules(context, %{
        "args" => ["stacks?pull_request="],
        "stdout" => [
          %{
            "id" => 42,
            "number" => 1,
            "html_url" => "https://github.com/acme/app/stacks/1",
            "base" => "main",
            "pull_requests" => [
              %{"number" => number, "head" => %{"ref" => "feature/x"}, "state" => "closed"},
              %{"number" => number + 1, "head" => %{"ref" => "feature/y"}, "state" => "open"}
            ]
          }
        ]
      })

    flush(context)
    :ok = HalC2.PullRequests.Sync.sweep()
    context
  end

  step "thread {string} shows the new state and the layers of the stack",
       %{args: [thread]} = context do
    {_repository, number} = parse(context.sync_pr)
    by_number = Map.new(links(context, thread), &{&1["number"], &1})

    assert by_number[number]["snapshot"]["state"] == "closed"

    assert Enum.map(by_number[number]["stack"]["layers"], & &1["number"]) == [
             number,
             number + 1
           ]

    assert by_number[number + 1]["source"] == "stack"
    context
  end

  step "the MC is reading {string} from the host", %{args: [pr]} = context do
    snapshot = %{"state" => "closed", "title" => "PR", "syncedAt" => World.iso_from_now(0)}
    thread = context.thread

    context =
      context
      |> github_checkout()
      |> serve_state(pr, "CLOSED", %{"sleep" => 3})
      |> link(thread, pr, "manual")
      |> ok!()
      |> command(thread, "thread.pull-request-link.sync", sync(pr, snapshot))
      |> ok!()

    context = Map.put(context, :summary_before, summary_calls(context, pr))

    HalC2.Test.Mc.ensure({HalC2.PullRequests.Sync, interval: nil})
    flush(context)
    task = Task.async(fn -> HalC2.PullRequests.Sync.sweep() end)
    await_cli(context, &(summary_calls(&1, pr) > context.summary_before))
    Map.merge(context, %{read_task: task, sync_pr: pr})
  end

  step "a branch status look-up sees {string} open", %{args: [pr]} = context do
    {_repository, number} = parse(pr)
    context = branch_answer(context, "feature/x", pr_entry(pr, "OPEN"))
    HalC2.Test.Mc.ensure(HalC2.PullRequests.Branches)
    root = World.project(context, "demo").root
    HalC2.PullRequests.Branches.forget(root)
    assert %{"number" => ^number} = HalC2.Vcs.branch_pull_request(root, "feature/x")
    context
  end

  step "the user closes or merges {string} from HAL-C2", %{args: [pr]} = context do
    {repository, number} = parse(pr)

    context =
      context
      |> serve_state(pr, "OPEN")
      |> World.cli_rules([
        %{
          "args" => ["api graphql"],
          "stdin" => ["viewerPermission"],
          "stdout" => %{
            "data" => %{
              "repository" => %{
                "mergeCommitAllowed" => true,
                "squashMergeAllowed" => true,
                "rebaseMergeAllowed" => true,
                "autoMergeAllowed" => false,
                "viewerPermission" => "WRITE",
                "pullRequest" => %{
                  "mergeStateStatus" => "CLEAN",
                  "isCrossRepository" => false,
                  "state" => "OPEN",
                  "maintainerCanModify" => false,
                  "viewerCanUpdate" => true,
                  "viewerDidAuthor" => true
                }
              }
            }
          }
        },
        %{"args" => ["pr close"], "stdout" => ""}
      ])

    {{:ok, _}, context} =
      World.call(context, "pullRequests.runAction", %{
        "projectId" => World.project(context, "demo").id,
        "repository" => repository,
        "number" => number,
        "action" => "close"
      })

    context
  end

  step("a client asks to refresh {string}", %{args: [pr]} = context, do: refresh(context, pr))

  defp refresh(context, pr) do
    {repository, number} = parse(pr)

    {:ok, _} =
      HalC2.PullRequests.invalidate(%{
        "reference" => %{
          "projectId" => World.project(context, "demo").id,
          "repository" => repository,
          "number" => number
        }
      })

    context
  end

  step "the read in flight finishes", context do
    :ok = Task.await(context.read_task, 15_000)
    Map.delete(context, :read_task)
  end

  step "the next sweep reads {string} again, even if its last read was a minute ago",
       %{args: [pr]} = context do
    # The refresh queued during the read starts a sweep of its own, although
    # the link's closed snapshot would not be due for another quarter hour.
    await_cli(context, &(summary_calls(&1, pr) >= context.summary_before + 2))
    :ok = HalC2.PullRequests.Sync.sweep()
    context
  end

  # "the sync sweep runs" is the shared source-control step, which
  # delegates here for this file.
  def sync_sweep_now(context), do: sync_sweep(context, 0)

  step("the sync sweep runs again", context, do: sync_sweep(context, 0))

  step("the sync sweep runs a minute after the last read", context,
    do: sync_sweep(context, 60_000)
  )

  step("the sync sweep runs 15 minutes after the last read", context,
    do: sync_sweep(context, 15 * 60_000)
  )

  # The sweep the timer starts on its own, as the boot set's service runs it
  # (`interval` set), rather than one asked for with `sweep/0`.
  step "the sync timer fires a minute after the last read", context do
    flush(context)
    pid = HalC2.Test.Mc.ensure({HalC2.PullRequests.Sync, interval: nil})
    now = System.system_time(:millisecond)

    :sys.replace_state(pid, fn state ->
      %{
        state
        | interval: 60_000,
          last_synced: Map.new(state.last_synced, fn {key, _at} -> {key, now - 60_000} end)
      }
    end)

    context = Map.put(context, :asked_before, asked_about(context, context.sync_pr))
    send(pid, :tick)
    _ = :sys.get_state(pid)
    context
  end

  step "the host is asked about {string}", %{args: [thing]} = context do
    assert asked_about(context, thing) > (context[:asked_before] || 0)
    context
  end

  # Runs one sweep, with the sweep's last-read clock moved back `age` ms so
  # cadence rows need not wait. Remembers how often the host had been asked
  # about the scenario's pull request and the thread's log position, for the
  # "asked" and "no event is recorded" steps.
  defp sync_sweep(context, age) do
    HalC2.Test.Mc.ensure({HalC2.PullRequests.Sync, interval: nil})

    if age > 0 do
      now = System.system_time(:millisecond)

      :sys.replace_state(HalC2.PullRequests.Sync, fn state ->
        %{
          state
          | last_synced: Map.new(state.last_synced, fn {key, _at} -> {key, now - age} end)
        }
      end)
    end

    context =
      context
      |> Map.put(:asked_before, context[:sync_pr] && asked_about(context, context.sync_pr))
      |> Map.put(:summary_before, context[:sync_pr] && summary_calls(context, context.sync_pr))
      |> Map.put(:before_seq, context[:thread] && World.state(context, context.thread).seq)
      |> Map.put(:reply, {:ok, nil})

    flush(context)
    :ok = HalC2.PullRequests.Sync.sweep()
    context
  end

  # --- finished pull requests and git ------------------------------------------------
  #
  # One thread's pull request is merged and another's closed, each thread in a worktree
  # of its own with a commit. The repository has an open pull request too (#7), which a
  # worktree's commit is compared with. The Background's thread has no pull request yet, so
  # the MC does look for one: it is settled, which leaves only the git of these threads to
  # log.

  @finished [{"Merged work", "acme/app#12", "MERGED"}, {"Closed work", "acme/app#14", "CLOSED"}]

  step "a thread has a saved linked pull request that is already merged or closed", context do
    context =
      for {thread, pr, state} <- @finished, reduce: github_checkout(context) do
        context ->
          context = World.worktree_thread(context, thread, "demo")
          %{path: worktree, branch: branch} = context.worktree
          World.git!(worktree, ["commit", "-q", "--allow-empty", "-m", thread])

          context
          |> branch_answer(branch, pr_entry(pr, state))
          |> serve_state(pr, state)
          |> link(thread, pr, "manual")
          |> ok!()
      end

    id = World.thread_id(context, "t1")
    {{:ok, _}, _} = World.dispatch(context, %{"type" => "thread.settle", "threadId" => id})
    World.await_row(id, &(&1["settledOverride"] == "settled"))

    log = Path.join(HalC2.Test.Mc.tmp_dir(context.mc, "counted-git"), "git.log")
    script = Path.join(Path.dirname(log), "git")

    File.write!(script, """
    #!/bin/sh
    printf '%s\\n' "$*" >> #{sh(log)}
    exec #{sh(System.find_executable("git"))} "$@"
    """)

    File.chmod!(script, 0o755)
    World.put_app_env(:git_command, script)
    Map.put(context, :git_log, log)
  end

  step "automatic merge settlement is disabled", context do
    HalC2.Test.Mc.ensure(HalC2.Settings)
    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(Map.put(settings, "sidebarAutoSettleOnMerge", false), version)

    context
  end

  # The first round reads what the threads show; two more follow, a minute apart.
  step "periodic background pull request sync runs", context do
    clock = :atomics.new(1, signed: true)
    :atomics.put(clock, 1, System.system_time(:millisecond))
    World.put_app_env(:github_clock, fn -> :atomics.get(clock, 1) end)

    HalC2.Test.Mc.ensure(HalC2.PullRequests.Branches)
    HalC2.Test.Mc.ensure({HalC2.PullRequests.Discovery, interval: nil})
    HalC2.Test.Mc.ensure({HalC2.Orchestration.Settlement, interval: nil})

    context = context |> sync_sweep(0) |> flush()
    :ok = HalC2.PullRequests.Discovery.sweep()
    :ok = HalC2.Orchestration.Settlement.sweep()
    assert File.read!(context.git_log) =~ "reflog show"
    File.write!(context.git_log, "")
    asked = for {_, pr, _} <- @finished, do: summary_calls(context, pr)

    for _ <- 1..2 do
      :atomics.add(clock, 1, 61_000)
      context |> sync_sweep(61_000) |> flush()
      :ok = HalC2.PullRequests.Discovery.sweep()
      :ok = HalC2.Orchestration.Settlement.sweep()
    end

    Map.put(context, :finished_asked, asked)
  end

  step "the MC reuses the cached terminal pull request state without repeatedly inspecting git state",
       context do
    for {thread, pr, state} <- @finished do
      {_repository, number} = parse(pr)
      state = String.downcase(state)
      row = World.row(context, thread)

      assert [%{"number" => ^number, "snapshot" => %{"state" => ^state}}] = row["pullRequests"]
      assert %{"number" => ^number} = row["branchPullRequest"]
      assert row["settledAt"] == nil
    end

    assert for({_, pr, _} <- @finished, do: summary_calls(context, pr)) == context.finished_asked
    assert File.read!(context.git_log) == ""
    context
  end

  # --- which threads are linked (`pullRequests.linkedThreads`) ------------------------

  step "pull request {string} on {string} is linked to thread {string}",
       %{args: [pr, host, thread]} = context do
    context |> link(thread, pr, "manual", host) |> ok!()
  end

  step "pull request {string} on {string} is linked to the archived thread {string}",
       %{args: [pr, host, thread]} = context do
    context
    |> World.named_thread(thread, "demo", %{"branch" => "feature/y"})
    |> link(thread, pr, "manual", host)
    |> ok!()
    |> command(thread, "thread.archive", %{})
    |> ok!()
    |> Map.put(:thread, "t1")
    |> tap(fn context ->
      World.await_row(World.thread_id(context, thread), &(&1["archivedAt"] != nil))
    end)
  end

  step "thread {string} was deleted and still carries a link to {string}",
       %{args: [thread, pr]} = context do
    context
    |> World.named_thread(thread, "demo", %{"branch" => "feature/z"})
    |> link(thread, pr, "manual")
    |> ok!()
    |> command(thread, "thread.delete", %{})
    |> ok!()
    |> Map.put(:thread, "t1")
    |> tap(fn context ->
      World.await_row(World.thread_id(context, thread), &(&1["deletedAt"] != nil))
    end)
  end

  step "{string} and {string} are both linked to pull request {string}",
       %{args: [a, b, pr]} = context do
    context
    |> World.named_thread(b, "demo", %{"branch" => "feature/y"})
    |> link(a, pr, "manual")
    |> ok!()
    |> link(b, pr, "manual")
    |> ok!()
    |> Map.put(:thread, a)
  end

  step "{string} was updated more recently than {string}", %{args: [newer, older]} = context do
    before = World.row(context, older)["updatedAt"]

    context =
      context
      |> command(newer, "thread.metadata.update", %{"title" => "Renamed #{newer}"})
      |> ok!()

    World.await_row(World.thread_id(context, newer), &(&1["updatedAt"] > before))
    context
  end

  step "thread {string} is linked to a pull request numbered {int} in {string} on {string}",
       %{args: [thread, number, repository, host]} = context do
    route = if String.contains?(host, "forge"), do: "pulls", else: "pull"

    context
    |> World.named_thread(thread, "demo", %{"branch" => "feature/z"})
    |> command(thread, "thread.pull-request.link", %{
      "host" => host,
      "repository" => repository,
      "number" => number,
      "url" => "https://#{host}/#{repository}/#{route}/#{number}",
      "source" => "manual"
    })
    |> ok!()
    |> Map.put(:thread, "t1")
  end

  step "pull request {string} is a layer of the stack of {string}",
       %{args: [pr, thread]} = context do
    context |> stack_layer(thread, pr) |> Map.put(:dismissed_pr, pr)
  end

  step "the user dismissed it from {string}", %{args: [thread]} = context do
    context
    |> command(thread, "thread.pull-request.unlink", key(context.dismissed_pr))
    |> ok!()
  end

  step "thread {string} carries only the legacy single link to {string}",
       %{args: [thread, pr]} = context do
    # No `pullRequests` on the thread at all: the shell synthesizes the one
    # legacy link, which is what the listing must find.
    World.patch_thread(context, thread, %{"linkedPullRequest" => legacy(context, pr)})
  end

  step "the MC cannot read its thread records", context do
    World.patch_thread(context, context.thread, %{"pullRequests" => "unreadable"})
  end

  step "a client asks which threads are linked to {string} on {string}",
       %{args: [pr, host]} = context do
    ask_linked(context, pr, host)
  end

  step "a client asks which threads are linked to {string}", %{args: [pr]} = context do
    ask_linked(context, pr, "github.com")
  end

  step "a client asks which threads are linked to pull request {int} of {string} on {string}",
       %{args: [number, repository, host]} = context do
    ask_linked(context, "#{repository}##{number}", host)
  end

  # "{string} is listed" / "is not listed", "{string} and {string} are listed" and
  # "{string} comes before {string}" are shared steps over `context.listing`, which `ask_linked/3`
  # fills with the threads' scenario names, in the order returned.

  defp ask_linked(context, pr, host) do
    {repository, number} = parse(pr)
    flush(context)

    {reply, context} =
      World.call(context, "pullRequests.linkedThreads", %{
        "projectId" => World.project(context, "demo").id,
        "host" => host,
        "repository" => repository,
        "number" => number
      })

    names = Map.new(context[:threads] || %{}, fn {name, id} -> {id, name} end)

    listing =
      case reply do
        {:ok, %{"threads" => threads}} -> Enum.map(threads, &(names[&1["id"]] || &1["title"]))
        _ -> []
      end

    Map.merge(context, %{reply: reply, listing: listing})
  end

  # --- a reference tied to a checkout (`HalC2.PullRequests.sync_key/1`) ----------------

  step "the project's checkout is on GitHub", context do
    checkout_from(context, "git@github.com:acme/app.git")
  end

  step "the project's checkout is on Azure DevOps", context do
    checkout_from(context, "https://dev.azure.com/org/project/_git/web")
  end

  step "the project's checkout is the Azure DevOps repository {string} of {string}",
       %{args: [repository, org_project]} = context do
    checkout_from(context, "https://dev.azure.com/#{org_project}/_git/#{repository}")
  end

  step "the project's checkout was cloned from {string}", %{args: [remote]} = context do
    checkout_from(context, remote)
  end

  step "a client names pull request {int} of {string} without a host",
       %{args: [number, repository]} = context do
    name_pr(context, repository, number, nil)
  end

  step "a client names pull request {int} of {string} on {string}",
       %{args: [number, repository, host]} = context do
    name_pr(context, repository, number, host)
  end

  step "a client names pull request {int} of {string}",
       %{args: [number, repository]} = context do
    name_pr(context, repository, number, nil)
  end

  step "the pull request is identified as number {int} of {string} on {string}",
       %{args: [number, repository, host]} = context do
    assert context.identified ==
             %{"host" => host, "repository" => repository, "number" => number}

    context
  end

  # As a client does with a pasted address: the URL's host, the path's repository
  # and number, and the URL itself, which keeps the server's port.
  step "a client links {string}", %{args: [url]} = context do
    uri = URI.parse(url)
    [_, repository, number] = Regex.run(~r{^/(.+)/pullrequest/(\d+)$}, uri.path)

    context
    |> command("t1", "thread.pull-request.link", %{
      "host" => uri.host,
      "repository" => String.downcase(repository),
      "number" => String.to_integer(number),
      "url" => url,
      "source" => "manual"
    })
    |> ok!()
  end

  step "pull request {int} of {string} on {string} is linked to the thread",
       %{args: [number, repository, host]} = context do
    assert [link] = links(context, "t1")
    linked = PullRequests.normalize(link)
    assert %{"host" => ^host, "number" => ^number} = linked
    assert String.ends_with?(linked["repository"], "/_git/" <> repository)
    Map.put(context, :linked, linked)
  end

  step "naming pull request {int} of {string} links that same pull request",
       %{args: [number, repository]} = context do
    context = name_pr(context, repository, number, nil)
    assert context.identified == context.linked
    context
  end

  step "the pull request is not identified", context do
    assert context.identified == nil
    context
  end

  defp checkout_from(context, remote) do
    root = World.project(context, "demo").root
    System.cmd("git", ["remote", "remove", "origin"], cd: root, stderr_to_stdout: true)
    World.git!(root, ["remote", "add", "origin", remote])
    context
  end

  defp name_pr(context, repository, number, host) do
    ref =
      %{
        "projectId" => World.project(context, "demo").id,
        "repository" => repository,
        "number" => number
      }
      |> then(&if host, do: Map.put(&1, "host", host), else: &1)

    Map.put(context, :identified, HalC2.PullRequests.sync_key(ref))
  end

  # --- helpers ----------------------------------------------------------------------

  defp parse(pr) do
    [repository, number] = String.split(pr, "#")
    {repository, String.to_integer(number)}
  end

  defp key(pr, host \\ "github.com") do
    {repository, number} = parse(pr)
    %{"host" => host, "repository" => repository, "number" => number}
  end

  defp url(pr, host \\ "github.com") do
    {repository, number} = parse(pr)
    "https://#{host}/#{repository}/pull/#{number}"
  end

  defp full_key(pr), do: PullRequests.key(key(pr))

  defp legacy(context, pr) do
    {repository, number} = parse(pr)

    %{
      "projectId" => World.project(context).id,
      "repository" => repository,
      "number" => number,
      "url" => url(pr)
    }
  end

  defp links(context, thread), do: PullRequests.of(World.thread(context, thread))

  # What GitHub says of an open pull request, as `gh api graphql` answers.
  defp open_summary do
    %{
      "title" => "PR",
      "url" => "https://github.com/acme/app/pull/13",
      "state" => "OPEN",
      "isDraft" => false,
      "headRefName" => "feature/y",
      "baseRefName" => "main",
      "reviewDecision" => "REVIEW_REQUIRED",
      "updatedAt" => "2026-09-02T00:00:00Z",
      "mergedAt" => nil,
      "author" => %{"login" => "octocat"}
    }
  end

  # The queries the MC sent `gh` for pull request summaries, oldest first.
  defp summary_reads(context) do
    for call <- World.cli_calls(context, "graphql"),
        call["stdin"] =~ "PullRequestSummaries",
        do: call["stdin"]
  end

  defp visible(context, thread) do
    for link <- PullRequests.visible(links(context, thread)),
        do: "#{link["repository"]}##{link["number"]}"
  end

  # Dispatches to the engine, remembering the log position and activity time before.
  defp command(context, thread, type, fields) do
    context = Map.put(context, :thread, thread)

    context
    |> Map.put(:before_seq, World.state(context, thread).seq)
    |> Map.put(:before_updated, World.thread(context, thread)["updatedAt"])
    |> World.command(
      Map.merge(%{"type" => type, "threadId" => World.thread_id(context, thread)}, fields)
    )
  end

  defp link(context, thread, pr, source, host \\ "github.com", fields \\ %{}) do
    command(
      context,
      thread,
      "thread.pull-request.link",
      key(pr, host)
      |> Map.merge(%{"url" => url(pr, host), "source" => source})
      |> Map.merge(fields)
    )
  end

  defp ok!(context) do
    assert {:ok, _} = context.reply, "command failed: #{inspect(context.reply)}"
    context
  end

  defp sync(pr, snapshot, stack \\ nil),
    do: Map.merge(key(pr), %{"snapshot" => snapshot, "stack" => stack})

  # The base pull request #12 heads a native stack whose other layer is `pr`.
  defp stack_sync(context, thread, pr) do
    {_, number} = parse(pr)

    stack = %{
      "kind" => "native",
      "id" => "s1",
      "layers" => [%{"number" => 12}, %{"number" => number}]
    }

    snapshot = %{"state" => "open", "title" => "PR", "syncedAt" => World.iso_from_now(0)}

    context
    |> command(thread, "thread.pull-request-link.sync", sync("acme/app#12", snapshot, stack))
    |> ok!()
  end

  defp stack_layer(context, thread, pr) do
    context
    |> link(thread, "acme/app#12", "manual")
    |> ok!()
    |> stack_sync(thread, pr)
    |> link(thread, pr, "stack")
    |> ok!()
  end

  # What `HalC2.PullRequests.Discovery` decides from: the thread and its project as seen.
  defp expected(context, thread) do
    row = World.thread(context, thread)
    {"project", project} = HalC2.Shell.row(node(), row["projectId"])

    %{
      "workspaceRoot" => project["workspaceRoot"],
      "branch" => row["branch"],
      "worktreePath" => row["worktreePath"],
      "linkedPullRequest" => row["linkedPullRequest"],
      "branchPullRequest" => row["branchPullRequest"]
    }
  end

  defp discover(context, thread, pr, expected \\ nil) do
    {repository, number} = parse(pr)
    project_id = World.thread(context, thread)["projectId"]

    command(context, thread, "thread.pull-request.sync", %{
      "projectId" => project_id,
      "expected" => expected || expected(context, thread),
      "branchPullRequest" => %{
        "projectId" => project_id,
        "repository" => repository,
        "number" => number,
        "url" => url(pr)
      }
    })
  end

  # --- what a branch already has ------------------------------------------------------

  step ~r/^pull request "(?<pr>[^"]+)" of branch "(?<branch>[^"]+)" was (?<state>merged|closed) before the thread was created$/,
       %{args: [pr, branch, state]} = context do
    finished = if state == "merged", do: "mergedAt", else: "closedAt"

    entry =
      pr |> pr_entry(String.upcase(state)) |> Map.put(finished, World.iso_from_now(-3_600_000))

    context |> github_checkout() |> branch_answer(branch, entry) |> Map.put(:finished_pr, entry)
  end

  step "a thread is created on {string} from the branch", %{args: [branch]} = context do
    new_thread_on(context, branch, %{})
  end

  # As a client does it: the pull request's worktree first, then the thread in it. The
  # host still has the pull request's commit, and its branch.
  step "a thread is created on {string} by checking out {string}",
       %{args: [branch, pr]} = context do
    root = World.project(context, "demo").root
    {_repository, number} = parse(pr)
    World.git!(root, ["push", "-q", "origin", "HEAD:refs/heads/#{branch}"])
    World.git!(root, ["push", "-q", "origin", "HEAD:refs/pull/#{number}/head"])

    pull =
      Map.merge(context.finished_pr, %{
        "title" => "Release",
        "baseRefName" => "main",
        "headRefName" => branch,
        "headRefOid" => root |> World.git!(~w(rev-parse HEAD)) |> String.trim(),
        "isCrossRepository" => false
      })

    context = World.cli_rules(context, %{"args" => ["pr view #{number}"], "stdout" => pull})

    {{:ok, checkout}, context} =
      World.call(context, "git.preparePullRequestThread", %{
        "cwd" => root,
        "reference" => "#{number}",
        "mode" => "worktree"
      })

    assert checkout["branch"] == branch
    new_thread_on(context, branch, %{"worktreePath" => checkout["worktreePath"]})
  end

  step ~r/^pull request "(?<pr>[^"]+)" (?<linked>is|is not) linked to the thread$/,
       %{args: [pr, linked]} = context do
    thread = World.thread(context, context.thread)
    {repository, number} = parse(pr)

    assert branch_calls(context, thread["branch"]) > context.branch_before,
           "the host was never asked about #{thread["branch"]}"

    if linked == "is" do
      assert %{"number" => ^number, "repository" => ^repository} = thread["branchPullRequest"]
    else
      assert thread["branchPullRequest"] == nil
      assert PullRequests.visible(links(context, context.thread)) == []
    end

    context
  end

  # Cut by the MC, which records the base; the base is published, the branch is not.
  step "{string} was cut from {string} and tracks {string}",
       %{args: [branch, base, upstream]} = context do
    context = github_checkout(context)
    root = World.project(context, "demo").root
    World.git!(root, ["branch", base])
    World.git!(root, ["push", "-q", "origin", base])

    {{:ok, %{"worktree" => %{"path" => path}}}, context} =
      World.call(context, "vcs.createWorktree", %{
        "cwd" => root,
        "refName" => base,
        "newRefName" => branch
      })

    World.git!(root, ["branch", "-q", "--set-upstream-to", upstream, branch])

    context
    |> branch_answer(branch, [])
    |> World.create_thread(branch, "demo", %{"branch" => branch, "worktreePath" => path})
  end

  # Merged after the thread was made, so its time does not rule it out.
  step "{string} has a merged pull request into {string}",
       %{args: [branch, base]} = context do
    pull = pr_entry("acme/app#9", "MERGED")

    branch_answer(
      context,
      branch,
      Map.merge(pull, %{"headRefName" => branch, "baseRefName" => base})
    )
  end

  # The fork's main is offered to acme/app as #12, and the branch is only here.
  step "a feature branch tracks the fork's main branch which has an open pull request", context do
    context = context |> github_checkout() |> branch_answer("feature/x", [])
    root = World.project(context, "demo").root
    bare = Path.join(System.get_env("HAL_C2_FAKE_REMOTES"), "contributor/app.git")
    World.git!(root, ["init", "-q", "--bare", "-b", "main", bare])
    World.git!(root, ~w(remote add contributor git@github.com:contributor/app.git))
    World.git!(root, ~w(push -q contributor HEAD:main))
    World.git!(root, ~w(fetch -q contributor))
    World.git!(root, ~w(checkout -q -b feature/x --track contributor/main))

    context
    |> branch_answer(
      "main",
      Map.merge(pr_entry("acme/app#12", "OPEN"), %{
        "title" => "Everything on the fork",
        "headRefName" => "main",
        "baseRefName" => "main",
        "isCrossRepository" => true,
        "headRepositoryOwner" => %{"login" => "contributor"},
        "headRepository" => %{"name" => "app"}
      })
    )
    |> discoverable()
  end

  # What a client asks for as the thread is opened: the visit, and its checkout's status.
  step "the user views the feature branch", context do
    context = visit(context, "t1")
    :ok = HalC2.PullRequests.Discovery.sweep()

    {status, context} =
      World.call!(context, "vcs.refreshStatus", %{
        "cwd" => World.project(context, "demo").root
      })

    Map.put(context, :viewed, status)
  end

  step "the thread does not claim the main branch's pull request", context do
    assert context.viewed["refName"] == "feature/x"
    assert context.viewed["pr"] == nil
    assert World.thread(context, "t1")["branchPullRequest"] == nil
    assert PullRequests.visible(links(context, "t1")) == []
    context
  end

  step "a thread switched branches and the MC is looking up the new branch's pull request",
       context do
    context =
      context
      |> discoverable()
      |> branch_answer("feature/y", pr_entry("acme/app#21", "OPEN"))
      |> serve_open(%{"sleep" => 2})

    HalC2.PullRequests.Branches.forget()
    before = branch_calls(context, nil)

    context =
      context |> command("t1", "thread.metadata.update", %{"branch" => "feature/y"}) |> ok!()

    await_cli(context, &(branch_calls(&1, nil) > before))
    context
  end

  step "the user visits the thread before the lookup returns", context do
    context = visit(context, "t1")
    assert World.thread(context, "t1")["branchPullRequest"] == nil
    context
  end

  # Nothing here asks for a look: the one the switch began is all there is.
  step "the new branch's open pull request appears without waiting for a periodic refresh",
       context do
    row = World.await_row("t1", &(&1["branchPullRequest"] != nil))
    assert %{"number" => 21, "repository" => "acme/app"} = row["branchPullRequest"]
    assert row["lastVisitedAt"] == context.visited
    context
  end

  defp visit(context, thread) do
    visited = World.iso_from_now(0)

    context
    |> command(thread, "thread.visit", %{"visitedAt" => visited})
    |> ok!()
    |> Map.put(:visited, visited)
  end

  # A new thread on `branch`, once discovery has looked for its pull request.
  defp new_thread_on(context, branch, fields) do
    context =
      context
      |> discoverable()
      |> World.named_thread("fresh", "demo", Map.put(fields, "branch", branch))
      |> flush()

    :ok = HalC2.PullRequests.Discovery.sweep()
    context
  end

  # --- the fake GitHub host -----------------------------------------------------------

  # The demo project as a GitHub checkout of "acme/app", `gh` a fake whose
  # branch look-ups answer #7, whose repository's open pull request is #7 of
  # "feature/x" and whose
  # stack reads answer none, until a step answers more specifically (later rules win
  # in `cli_rules/2`).
  defp github_checkout(context) do
    context = github_remote_only(context)

    if context[:gh_rules] do
      context
    else
      context
      |> World.cli_rules([
        %{"args" => ["stacks?pull_request="], "stdout" => []},
        %{"args" => ["pr list"], "stdout" => [pr_entry("acme/app#7", "OPEN")]}
      ])
      |> Map.merge(%{gh_rules: true, open_pulls: %{"feature/x" => open_pull("acme/app#7")}})
      |> serve_open()
    end
  end

  defp github_remote_only(context) do
    if context[:gh_remote] do
      context
    else
      World.github_remote(context, World.project(context, "demo").root, "acme/app")
      Map.put(context, :gh_remote, true)
    end
  end

  # Discovery running without its timer, with the branch look-ups so far counted.
  defp discoverable(context) do
    context = github_checkout(context)
    HalC2.Test.Mc.ensure(HalC2.PullRequests.Branches)
    HalC2.Test.Mc.ensure({HalC2.PullRequests.Discovery, interval: nil})
    context |> flush() |> Map.put(:branch_before, branch_calls(context, nil))
  end

  # The branch's answer, alone and in its repository's open pull requests.
  defp branch_answer(context, branch, entries) do
    entries = List.wrap(entries)

    open =
      for %{"state" => "OPEN", "url" => url} = entry <- entries,
          url =~ "/acme/app/pull/",
          do: Map.merge(entry, %{"headRefName" => branch, "headRefOid" => "sha-#{branch}"})

    context
    |> World.cli_rules(%{"args" => ["pr list", "--head #{branch}"], "stdout" => entries})
    |> Map.update(:open_pulls, %{branch => open}, &Map.put(&1, branch, open))
    |> serve_open()
  end

  defp open_pull(pr) do
    pr
    |> pr_entry("OPEN")
    |> Map.merge(%{"headRefName" => "feature/x", "headRefOid" => "sha-feature/x"})
    |> List.wrap()
  end

  # The fake's read of acme/app's open pull requests, from `context.open_pulls`.
  defp serve_open(context, rule_extra \\ %{}) do
    rule =
      Map.merge(
        %{
          "repository" => "acme/app",
          "stdin" => ["PullRequestListOpen"],
          "pulls" => context |> Map.get(:open_pulls, %{}) |> Map.values() |> Enum.concat(),
          "pr-open" => true
        },
        rule_extra
      )

    existing =
      context.cli.rules |> File.read!() |> JSON.decode!() |> Enum.reject(& &1["pr-open"])

    File.write!(context.cli.rules, JSON.encode!([rule | existing]))
    context
  end

  defp pr_entry(pr, state) do
    {repository, number} = parse(pr)

    %{
      "number" => number,
      "url" => "https://github.com/#{repository}/pull/#{number}",
      "state" => state,
      "mergedAt" => if(state == "MERGED", do: World.iso_from_now(0)),
      "closedAt" => if(state == "CLOSED", do: World.iso_from_now(0))
    }
  end

  # The host's word on a pull request, in the fake's batched summary read.
  defp serve_state(context, pr, state, rule_extra \\ %{}) do
    {_repository, number} = parse(pr)

    node = %{
      "number" => number,
      "title" => "PR",
      "url" => url(pr),
      "state" => state,
      "isDraft" => false,
      "mergeable" => "MERGEABLE",
      "headRefName" => "feature/x",
      "baseRefName" => "main",
      "updatedAt" => "2026-09-01T00:00:00Z",
      "mergedAt" => if(state == "MERGED", do: "2026-09-01T00:00:00Z"),
      "closedAt" => if(state == "CLOSED", do: World.iso_from_now(-3_600_000)),
      "author" => %{"login" => "octocat"},
      "commits" => %{"nodes" => []},
      "comments" => %{"nodes" => []},
      "reviews" => %{"nodes" => []}
    }

    context
    |> Map.update(:pr_nodes, %{pr => node}, &Map.put(&1, pr, node))
    |> serve(rule_extra)
  end

  defp serve(context, rule_extra) do
    rule =
      Map.merge(
        %{
          "args" => ["api graphql"],
          "stdin" => ["PullRequestSummaries"],
          "summaries" => context.pr_nodes,
          "viewer" => "monalisa",
          "pr-links" => true
        },
        rule_extra
      )

    existing =
      context.cli.rules |> File.read!() |> JSON.decode!() |> Enum.reject(& &1["pr-links"])

    File.write!(context.cli.rules, JSON.encode!([rule | existing]))
    context
  end

  # Look-ups of `branch` (any branch for nil): of the branch alone, or of the open pull
  # requests of its repository.
  defp branch_calls(context, branch) do
    if context[:cli] do
      Enum.count(
        World.cli_calls(context),
        &((&1["stdin"] || "") =~ "PullRequestListOpen" or
            (Enum.join(&1["args"], " ") =~ "pr list" and (branch == nil or branch in &1["args"])))
      )
    else
      0
    end
  end

  defp summary_calls(context, pr) do
    {_repository, number} = parse(pr)
    Enum.count(summary_reads(context), &(&1 =~ "pullRequest(number: #{number})"))
  end

  # How often the host has been asked about a branch ("feature/x") or a pull
  # request ("acme/app#12") so far.
  defp asked_about(context, thing) do
    if String.contains?(thing, "#"),
      do: summary_calls(context, thing),
      else: branch_calls(context, thing)
  end

  # The sidebar rows the sync and discovery services read, up to date
  # (a stream puts its row after a debounce; flushing it is the receipt).
  defp flush(context) do
    for {_title, id} <- context[:threads] || %{}, do: :ok = HalC2.Streams.flush_shell(id)
    :ok = GenServer.call(HalC2.Shell, :sync)
    context
  end

  # The fake `gh` logs the folder it ran in with symlinks resolved (a scratch dir may be
  # reached through one), so folders compare as the same directory, not as strings.
  defp same_folder?(a, b) do
    case {File.stat(a), File.stat(b)} do
      {{:ok, x}, {:ok, y}} -> {x.major_device, x.inode} == {y.major_device, y.inode}
      _ -> false
    end
  end

  # The fake `gh` writes its log from another OS process; there is no
  # message to wait on (`HalC2.Test.Mc.World.await_provider_log/4` waits the
  # same way).
  defp await_cli(context, fun), do: await_until(fn -> fun.(context) end)

  defp await_until(fun, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    await_loop(fun, deadline)
  end

  defp await_loop(fun, deadline) do
    if fun.() do
      :ok
    else
      if System.monotonic_time(:millisecond) > deadline,
        do: flunk("what the step waits for never happened")

      receive do
      after
        20 -> await_loop(fun, deadline)
      end
    end
  end
end
