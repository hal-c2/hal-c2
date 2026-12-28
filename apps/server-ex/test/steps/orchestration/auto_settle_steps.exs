defmodule HalC2.Steps.Orchestration.AutoSettle do
  @moduledoc """
  Steps for `features/mc/orchestration/auto-settle.feature`. The settlement
  service starts, without its timer, only once a step sweeps (or changes the
  settings), so the Given steps build a thread without a change-driven sweep
  settling it halfway through.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Orchestration.Settlement
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @hour 60 * 60 * 1_000

  step "auto-settle after {int} days and auto-settle on merge are on",
       %{args: [days]} = context do
    Mc.ensure(HalC2.Settings)

    write_settings(context, %{
      "sidebarAutoSettleAfterDays" => days,
      "sidebarAutoSettleOnMerge" => true
    })
  end

  step "auto-settle on merge is off", context do
    write_settings(context, %{"sidebarAutoSettleOnMerge" => false})
  end

  step "project {string} sets auto-settle after {int} day(s)", %{args: [title, days]} = context do
    id = World.project(context, title).id

    write_settings(context, %{
      "projectSettingsOverrides" => %{id => %{"sidebarAutoSettleAfterDays" => days}}
    })
  end

  step "the user changes auto-settle to {int} day(s)", %{args: [days]} = context do
    Mc.ensure({Settlement, interval: nil})
    write_settings(context, %{"sidebarAutoSettleAfterDays" => days})
  end

  step "thread {string} finished its last turn {int} days ago",
       %{args: [thread, days]} = context do
    finished(context, thread, -World.days(days) - 60_000)
  end

  step "thread {string} links a pull request that merged after the user last worked in it",
       %{args: [thread]} = context do
    context |> worked(thread, -@hour) |> link(thread) |> sync(thread, "merged", 0)
  end

  step "thread {string} links a pull request that closed after the user last worked in it",
       %{args: [thread]} = context do
    context |> worked(thread, -@hour) |> link(thread) |> sync(thread, "closed", 0)
  end

  step "thread {string} links a pull request that merged an hour ago",
       %{args: [thread]} = context do
    context
    |> ensure_thread(thread)
    |> World.patch_thread(thread, %{"createdAt" => World.iso_from_now(-2 * @hour)})
    |> link(thread)
    |> sync(thread, "merged", -@hour)
  end

  step "thread {string} links a pull request that merged yesterday",
       %{args: [thread]} = context do
    context
    |> ensure_thread(thread)
    |> World.patch_thread(thread, %{"createdAt" => World.iso_from_now(-World.days(2))})
    |> link(thread)
    |> sync(thread, "merged", -World.days(1))
  end

  step "the user sent a message in {string} today", %{args: [thread]} = context do
    World.add_message(context, thread, "user", "One more change", World.iso_from_now(-@hour))
  end

  step "thread {string} links an open pull request", %{args: [thread]} = context do
    context |> ensure_thread(thread) |> link(thread) |> sync(thread, "open", 0)
  end

  # Idle long enough to settle, so only the unsynced link holds it back.
  step "thread {string} links a pull request whose state is not known yet",
       %{args: [thread]} = context do
    context |> finished(thread, -World.days(10)) |> link(thread)
  end

  # Shared with threads, thread-organization and pull-request-links. As a Given it
  # archives the thread, creating it (named as its id) when the scenario has none;
  # otherwise it asserts.
  step "thread {string} is archived", %{args: [thread]} = context do
    if World.given?(context) do
      context =
        context
        |> Map.put(:thread, thread)
        |> Map.update(:threads, %{thread => thread}, &Map.put_new(&1, thread, thread))

      context =
        if World.thread(context, thread), do: context, else: World.named_thread(context, thread)

      update(context, thread, "thread.archive", &(&1["archivedAt"] != nil))
    else
      assert World.thread(context, thread)["archivedAt"] != nil
      context
    end
  end

  step "thread {string} was settled or unsettled by the user", %{args: [thread]} = context do
    update(context, thread, "thread.unsettle", &(&1["settledOverride"] == "active"))
  end

  step "thread {string} is pinned", %{args: [thread]} = context do
    update(context, thread, "thread.pin", &(&1["pinnedAt"] != nil))
  end

  step "thread {string} waits on an approval or a question", %{args: [thread]} = context do
    id = "rr-#{System.unique_integer([:positive])}"
    at = World.iso_from_now(0)

    context =
      World.put_entity(context, thread, "runtime-request", id, %{
        "s" => %{
          "id" => id,
          "threadId" => World.thread_id(context, thread),
          "kind" => "approval",
          "status" => "pending",
          "createdAt" => at,
          "updatedAt" => at
        }
      })

    World.await_row(World.thread_id(context, thread), &(&1["pendingRuntimeRequest"] != nil))
    context
  end

  step "thread {string} has a running turn", %{args: [thread]} = context do
    context = World.add_run(context, thread, "running")
    World.await_row(World.thread_id(context, thread), &(&1["activityRunStatus"] == "running"))
    context
  end

  step "thread {string} has background tasks still running", %{args: [thread]} = context do
    [run | _] = World.state(context, thread) |> HalC2.StreamState.list("run")
    id = "item-#{System.unique_integer([:positive])}"

    context =
      World.put_entity(context, thread, "turn-item", id, %{
        "s" => %{
          "id" => id,
          "threadId" => World.thread_id(context, thread),
          "runId" => run["id"],
          "type" => "command_execution",
          "status" => "running",
          "input" => "mix test",
          # Only work the agent waits on holds a thread (`HalC2.Projection.BackgroundWork`).
          "awaited" => true
        }
      })

    World.await_row(World.thread_id(context, thread), &(&1["pendingBackgroundTasks"] != []))
    context
  end

  step "thread {string} received a message less than two minutes ago",
       %{args: [thread]} = context do
    World.add_message(context, thread, "user", "Also this", World.iso_from_now(-30_000))
  end

  step "thread {string} is snoozed and has not woken since", %{args: [thread]} = context do
    World.patch_thread(context, thread, %{
      "snoozedAt" => World.iso_from_now(-@hour),
      "snoozedUntil" => World.iso_from_now(World.days(1))
    })
  end

  step "thread {string} was snoozed and a turn completed after the snooze",
       %{args: [thread]} = context do
    run_after_snooze(context, thread, "completed")
  end

  step "thread {string} was snoozed and a run failed after the snooze",
       %{args: [thread]} = context do
    run_after_snooze(context, thread, "failed")
  end

  step "its linked pull request merged after that", context do
    context |> link("t1") |> sync("t1", "merged", 0)
  end

  step "thread {string} was made {int} days ago and has no message or run",
       %{args: [thread, days]} = context do
    context
    |> ensure_thread(thread)
    |> World.patch_thread(thread, %{"createdAt" => World.iso_from_now(-World.days(days) - 60_000)})
  end

  step "its settled time is when it was made", context do
    row = World.row(context, "t1")
    assert row["settledAt"] != nil

    assert HalC2.Projection.JS.epoch_ms(row["settledAt"]) ==
             HalC2.Projection.JS.epoch_ms(row["createdAt"])

    context
  end

  step "thread {string} was snoozed and a run was interrupted after the snooze",
       %{args: [thread]} = context do
    run_after_snooze(context, thread, "interrupted")
  end

  step "thread {string} is still snoozed and not settled", %{args: [thread]} = context do
    row = World.row(context, thread)
    assert row["settledOverride"] != "settled"
    assert row["snoozedUntil"] != nil
    context
  end

  step "the MC sweeps for threads to settle", context do
    Mc.ensure({Settlement, interval: nil})
    :ok = Settlement.sweep()
    Map.put(context, :settle_swept, true)
  end

  step "its settled time is its last user activity", context do
    row = World.row(context, "t1")
    assert row["settledAt"] != nil

    assert HalC2.Projection.JS.epoch_ms(row["settledAt"]) ==
             HalC2.Projection.JS.epoch_ms(row["latestUserMessageAt"])

    context
  end

  step "thread {string} is not settled", %{args: [thread]} = context do
    assert World.thread(context, thread)["settledOverride"] != "settled"
    assert World.row(context, thread)["settledOverride"] != "settled"
    context
  end

  step "thread {string} is settled without waiting for the next periodic sweep",
       %{args: [thread]} = context do
    World.await_row(World.thread_id(context, thread), &(&1["settledOverride"] == "settled"))
    context
  end

  # The timer is the only thing that changes here: the service sweeps on its own
  # schedule, and "a minute passes" is the tick that schedule delivers. Backdating
  # the message changes no field the service watches, so no sweep starts by itself.
  step "thread {string} becomes eligible to settle", %{args: [thread]} = context do
    pid = Mc.ensure({Settlement, interval: 60_000})
    context = ensure_thread(context, thread)
    :ok = Settlement.sweep()
    at = World.iso_from_now(-World.days(4))

    context =
      context
      |> World.patch_thread(thread, %{"createdAt" => at})
      |> World.add_message(thread, "user", "Ship it", at)

    _ = :sys.get_state(pid)
    assert World.thread(context, thread)["settledOverride"] == nil
    Map.put(context, :settlement, pid)
  end

  step "a minute passes", context do
    if context[:settlement] do
      id = World.thread_id(context, "t1")
      send(context.settlement, :tick)
      World.await_row(id, &(&1["settledOverride"] == "settled"))
      Map.put(context, :settle_swept, true)
    else
      # The pull-request-links file shares this wording for discovery's tick.
      HalC2.Steps.Orchestration.PullRequestLinks.minute_passes(context)
    end
  end

  step "the MC decided to settle {string} from a snapshot", %{args: [thread]} = context do
    context = finished(context, thread, -World.days(4))
    Map.put(context, :auto_settle, auto_settle(context, thread))
  end

  step "thread {string} was updated after that snapshot", %{args: [thread]} = context do
    snapshot = HalC2.Projection.JS.epoch_ms(context.auto_settle["snapshotAt"])
    context = World.patch_thread(context, thread, %{"title" => "Renamed"})
    assert HalC2.Projection.JS.epoch_ms(World.row(context, thread)["updatedAt"]) > snapshot
    context
  end

  step "the auto-settle command runs", context do
    Map.put(context, :auto_settle_result, HalC2.Orchestration.dispatch(context.auto_settle))
  end

  step "the user unsettled {string}", %{args: [thread]} = context do
    context
    |> ensure_thread(thread)
    |> update(thread, "thread.unsettle", &(&1["settledOverride"] == "active"))
  end

  step "an auto-settle command for {string} runs", %{args: [thread]} = context do
    result = HalC2.Orchestration.dispatch(auto_settle(context, thread))
    Map.put(context, :auto_settle_result, result)
  end

  # An automatic settlement refused, or else the command the step before sent
  # (`context.reply`).
  step "the command is refused", context do
    case context do
      %{auto_settle_result: result} ->
        assert {:error, message} = result
        assert message =~ "changed before automatic settlement"

      %{reply: reply} ->
        assert elem(reply, 0) == :error, "expected a refusal, got #{inspect(reply)}"
    end

    context
  end

  step "thread {string} stays active by override", %{args: [thread]} = context do
    assert World.thread(context, thread)["settledOverride"] == "active"
    context
  end

  step "thread {string} was auto-settled", %{args: [thread]} = context do
    context = finished(context, thread, -World.days(4))
    Mc.ensure({Settlement, interval: nil})
    :ok = Settlement.sweep()
    World.await_row(World.thread_id(context, thread), &(&1["settledOverride"] == "settled"))
    context
  end

  # --- the per-thread switch ---------------------------------------------------------------

  step "thread {string} has auto-settle disabled", %{args: [thread]} = context do
    context
    |> ensure_thread(thread)
    |> set_auto_settle(thread, false, &(&1["autoSettleDisabledAt"] != nil))
  end

  step "the user settles {string} and then un-settles it", %{args: [thread]} = context do
    context
    |> update(thread, "thread.settle", &(&1["settledOverride"] == "settled"))
    |> update(thread, "thread.unsettle", &(&1["settledOverride"] == "active"))
  end

  step "{string} still has auto-settle disabled", %{args: [thread]} = context do
    assert World.thread(context, thread)["autoSettleDisabledAt"] != nil
    assert World.row(context, thread)["autoSettleDisabledAt"] != nil
    context
  end

  # --- several linked pull requests --------------------------------------------------------

  step "thread {string} links a pull request that merged an hour ago and another that is still open",
       %{args: [thread]} = context do
    context
    |> worked(thread, -2 * @hour)
    |> link(thread, 5)
    |> sync(thread, "merged", -@hour, 5)
    |> link(thread, 6)
    |> sync(thread, "open", 0, 6)
  end

  # Merged an hour after the thread began, an hour before the user's last message.
  step "thread {string} links a pull request that merged before the user's last message",
       %{args: [thread]} = context do
    context
    |> worked(thread, -@hour)
    |> link(thread, 5)
    |> sync(thread, "merged", -2 * @hour, 5)
  end

  step "thread {string} links another pull request that merged after it",
       %{args: [thread]} = context do
    context |> link(thread, 6) |> sync(thread, "merged", 0, 6)
  end

  # --- the branch's pull request -----------------------------------------------------------

  step "thread {string} is on a branch whose pull request merged after the user last worked in it",
       %{args: [thread]} = context do
    branch = "feature/#{thread}"

    context
    |> github()
    |> worked(thread, -@hour)
    |> World.patch_thread(thread, %{"branch" => branch})
    |> branch_answer(branch, 9, "MERGED", World.iso_from_now(0))
  end

  step "thread {string} links no pull request", %{args: [thread]} = context do
    row = World.row(context, thread)
    assert row["pullRequests"] in [nil, []]
    assert row["linkedPullRequest"] == nil
    assert row["branchPullRequest"] == nil
    context
  end

  step "the worktree of {string} has been removed", %{args: [thread]} = context do
    gone = Path.join(HalC2.Test.Mc.tmp_dir(context.mc, "gone-worktree"), "t1")
    refute File.exists?(gone)
    World.patch_thread(context, thread, %{"worktreePath" => gone})
  end

  step "the pull request is looked up from the folder of {string}",
       %{args: [project]} = context do
    calls =
      for call <- World.cli_calls(context),
          Enum.join(call["args"], " ") =~ "pr list" or call["stdin"] =~ "PullRequestListOpen",
          do: call

    assert [_ | _] = calls
    root = World.project(context, project).root
    # By inode, not by string: under a symlinked TMPDIR one side is resolved.
    assert Enum.all?(calls, &same_folder?(&1["cwd"], root)),
           "looked up from #{inspect(Enum.map(calls, & &1["cwd"]))}"

    context
  end

  # Discovery recorded #5 on the thread's branch; the host's summary read says it merged.
  step "the pull request of {string} merged after the user last worked in it",
       %{args: [thread]} = context do
    context
    |> github()
    |> worked(thread, -@hour)
    |> recorded_branch_pull_request(thread, "feature/#{thread}", 5)
    |> World.cli_rules(%{
      "args" => ["api graphql"],
      "stdin" => ["PullRequestSummaries"],
      "summaries" => %{"acme/app#5" => summary_node(5, "MERGED", World.iso_from_now(0))}
    })
  end

  step "the branch of {string} now has a new open pull request in the repository of {string}",
       %{args: [thread, _project]} = context do
    branch_answer(context, "feature/#{thread}", 9, "OPEN", nil)
  end

  # --- many idle branches ------------------------------------------------------------------

  step "a workspace has many idle branches without an associated pull request that are all due for discovery",
       context do
    context =
      context |> github() |> World.cli_rules(%{"args" => ["pr list"], "stdout" => []})

    names = for n <- 1..45, do: "idle-#{n}"

    context =
      for name <- names, reduce: context do
        context ->
          context
          |> worked(name, -2 * @hour)
          |> World.patch_thread(name, %{"branch" => "feature/#{name}"})
      end

    Map.put(context, :idle_branches, MapSet.new(names, &"feature/#{&1}"))
  end

  step "an auto-settle sweep tick runs", context do
    Mc.ensure({HalC2.PullRequests.Branches, []})
    Mc.ensure({Settlement, interval: nil})
    :ok = Settlement.sweep()
    Map.put(context, :first_tick, asked_branches(context))
  end

  step "the sweep rechecks only a bounded batch of those idle branches per tick and leaves the rest for later ticks",
       context do
    all = context.idle_branches
    assert length(context.first_tick) == 20
    assert MapSet.subset?(MapSet.new(context.first_tick), all)

    :ok = Settlement.sweep()
    second = asked_branches(context) -- context.first_tick
    assert length(second) == 20

    # The answers of the first two ticks are still held, so what is new is the last five.
    :ok = Settlement.sweep()
    asked = asked_branches(context)
    assert length(asked) == 45
    assert MapSet.new(asked) == all
    context
  end

  # --- a merge the MC learns of ------------------------------------------------------------

  step "thread {string} belongs to pull request {int} and thread {string} to pull request {int}, both open",
       %{args: [first, first_number, second, second_number]} = context do
    context =
      for {thread, number} <- [{first, first_number}, {second, second_number}],
          reduce: context do
        context ->
          context
          |> worked(thread, -@hour)
          |> link(thread, number)
          |> sync(thread, "open", 0, number)
      end

    Map.put(context, :pull_request_threads, %{first_number => first, second_number => second})
  end

  step "the MC learns pull request {int} merged", %{args: [number]} = context do
    Mc.ensure({Settlement, interval: nil})
    sync(context, context.pull_request_threads[number], "merged", 0, number)
  end

  # --- lookups that fail -------------------------------------------------------------------

  step "the source control host cannot be reached", context do
    context
    |> github()
    |> recorded_branch_pull_request("t1", "feature/t1", 5)
    |> unreachable()
  end

  step "the pull request of {string} cannot be looked up", %{args: [thread]} = context do
    context
    |> github()
    |> worked(thread, -@hour)
    |> recorded_branch_pull_request(thread, "feature/#{thread}", 5)
    |> unreachable()
  end

  # --- what settling reads -----------------------------------------------------------------

  step "auto-settle after days and auto-settle on merge are both off for the environment",
       context do
    write_settings(context, %{
      "sidebarAutoSettleAfterDays" => nil,
      "sidebarAutoSettleOnMerge" => false
    })
  end

  step "the user sent a message in {string} a minute ago and its turn failed to start",
       %{args: [thread]} = context do
    at = World.iso_from_now(-60_000)

    context =
      context
      |> ensure_thread(thread)
      |> World.patch_thread(thread, %{"createdAt" => World.iso_from_now(-@hour)})
      |> World.add_message(thread, "user", "Ship it", at)
      |> World.add_run(thread, "failed", at, %{"startedAt" => nil})

    World.await_row(World.thread_id(context, thread), &(&1["status"] == "failed"))
    context
  end

  step "the linked pull request of {string} merged after that message",
       %{args: [thread]} = context do
    context |> link(thread) |> sync(thread, "merged", 0)
  end

  # --- what settling measures against -----------------------------------------------------

  # Between turns of work the user asked for: they wrote two hours ago and its turn ended.
  step "thread {string} is working", %{args: [thread]} = context do
    finished(context, thread, -2 * @hour)
  end

  # Linked now, by hand or by the agent, after it merged.
  step "a pull request that merged an hour ago is linked to {string}",
       %{args: [thread]} = context do
    context |> link_now(thread) |> sync(thread, "merged", -@hour)
  end

  step "the MC settles threads after {int} days of inactivity", %{args: [days]} = context do
    write_settings(context, %{"sidebarAutoSettleAfterDays" => days})
  end

  step "\"Keep threads with a PR\" is {word}", %{args: [keep]} = context do
    write_settings(context, %{"sidebarAutoSettleKeepPullRequests" => keep == "on"})
  end

  # The user wrote two hours ago, the pull request merged an hour ago, and half an hour ago
  # a background command ending woke the agent for a turn of its own.
  step "a thread's pull request merged and later an agent notification started a turn",
       context do
    context
    |> merged_then_woken("t1")
    |> Map.put(:thread, "t1")
  end

  step "settle on merge is evaluated", context do
    Mc.ensure({Settlement, interval: nil})
    :ok = Settlement.sweep()
    context
  end

  step "it compares against the last message the user wrote, so the thread settles", context do
    assert World.thread(context, "t1")["settledOverride"] == "settled"
    row = World.await_row(World.thread_id(context, "t1"), &(&1["settledOverride"] == "settled"))

    assert HalC2.Projection.JS.epoch_ms(row["latestUserAuthoredMessageAt"]) <
             HalC2.Projection.JS.epoch_ms(row["latestRunRequestedAt"])

    context
  end

  # The same thread, but the user wrote again after the merge.
  step "a message the user writes after the merge keeps it active", context do
    # The merge syncs last: syncing it may settle the thread at once, so the user's later
    # message has to be there already.
    context =
      merged_then_woken(context, "t2", fn context ->
        context
        |> World.add_message("t2", "user", "One more change", World.iso_from_now(-20 * 60_000))
        |> World.add_run("t2", "completed", World.iso_from_now(-20 * 60_000))
      end)

    :ok = Settlement.sweep()
    assert World.row(context, "t2")["settledOverride"] != "settled"
    assert World.thread(context, "t2")["settledOverride"] != "settled"
    context
  end

  # --- background work a provider switch left ---------------------------------------------

  # Codex left "npm run dev" running in the background (`test/support/fake_codex.py`); the
  # thread then moved to Claude, whose turn ended.
  step "a thread moved from one provider to another left a dev server running", context do
    context =
      HalC2.Steps.Orchestration.RecoveryAndIdleSessions.codex_command_left(context, "t1")

    claude = %{"modelSelection" => %{"instanceId" => "claudeAgent", "model" => "sonnet"}}
    context = World.dispatch_message(context, "t1", "Hi", claude)
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_run(context, "t1", &(&1["ordinal"] == 3 and &1["status"] == "completed"))

    row =
      World.await_row(
        World.thread_id(context, "t1"),
        &(&1["activeRunId"] == nil and
            match?([%{"taskType" => "command_execution"}], &1["runningBackgroundTasks"]))
      )

    Map.put(context, :left_running, row)
  end

  # The stop the "Running:" banner sends: no run named, between turns.
  step "the user stops the running command", context do
    {reply, context} =
      World.dispatch(context, %{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, "t1")
      })

    assert {:ok, _} = reply
    context
  end

  step "every provider session of the thread holding background work is interrupted",
       context do
    World.await_state(context, "t1", fn state ->
      Enum.any?(
        Map.values(state.entities["turn-item"] || %{}),
        &(&1["nativeItemRef"]["nativeId"] == "cmd-bg" and &1["status"] == "interrupted")
      )
    end)

    assert [%{"processId" => "4275"}] =
             World.codex_requests(context, "thread/backgroundTerminals/terminate")

    context
  end

  step "a command left running no longer keeps the thread from settling, though subagents and the monitors the agent waits on do",
       context do
    row = context.left_running
    assert row["pendingBackgroundTasks"] == []
    assert Settlement.blocker(row, System.system_time(:millisecond)) == nil

    held = fn task ->
      HalC2.Projection.BackgroundWork.holding([Map.put(task, "taskId", "x")]) != []
    end

    assert held.(%{"taskType" => "subagent"})
    assert held.(%{"taskType" => "monitor", "awaited" => true})
    refute held.(%{"taskType" => "monitor"})
    refute held.(%{"taskType" => "command_execution"})
    context
  end

  # --- Bitbucket -----------------------------------------------------------------------

  step "a thread linked to a Bitbucket pull request", context do
    bitbucket_thread(context, -@hour)
  end

  # Quiet past the inactivity rule's days, so only the link can hold it back.
  step "a thread linked to a Bitbucket pull request, quiet for {int} days",
       %{args: [days]} = context do
    bitbucket_thread(context, -World.days(days) - 60_000)
  end

  step "Bitbucket reports the pull request {word}", %{args: [outcome]} = context do
    put_bitbucket_pull(outcome, World.iso_from_now(0))
    host_sweep(context)
  end

  step "Bitbucket reports the pull request merged but gives no merge time yet", context do
    put_bitbucket_pull("merged", nil)
    host_sweep(context)
  end

  # Settling judges a pull request by when it merged or closed (`Settlement.settled_at/4`):
  # that is Bitbucket's `closed_on`, not its later `updated_on`.
  step "the thread settles, judged by the time Bitbucket recorded the pull request closing",
       context do
    row = World.await_row(World.thread_id(context, "t1"), &(&1["settledOverride"] == "settled"))
    [%{"snapshot" => snapshot}] = row["pullRequests"]
    at = snapshot["mergedAt"] || snapshot["closedAt"]
    recorded = get_in(Application.get_env(:hal_c2, :fake_bitbucket_pulls), [{"acme/demo", "5"}])

    assert at != nil
    assert HalC2.Projection.JS.epoch_ms(at) == HalC2.Projection.JS.epoch_ms(recorded["closed_on"])
    context
  end

  # A GitHub link, as the thread's own work, that closed after the Bitbucket merge.
  step "another pull request of the thread closes after the user last worked in it",
       context do
    context = context |> link("t1", 6) |> sync("t1", "closed", 0, 6)
    :ok = Settlement.sweep()
    context
  end

  step "the thread stays active", context do
    links = World.row(context, "t1")["pullRequests"]
    %{"snapshot" => snapshot} = Enum.find(links, &(&1["host"] == "bitbucket.org"))
    assert %{"state" => "merged", "mergedAt" => nil} = snapshot
    assert World.thread(context, "t1")["settledOverride"] != "settled"
    assert World.row(context, "t1")["settledOverride"] != "settled"
    context
  end

  # The link is read again once its 15 minutes between reads have passed.
  step "it settles once Bitbucket gives the merge time", context do
    put_bitbucket_pull("merged", World.iso_from_now(0))

    :sys.replace_state(HalC2.PullRequests.Sync, fn state ->
      %{state | last_synced: Map.new(state.last_synced, fn {key, at} -> {key, at - @hour} end)}
    end)

    :ok = HalC2.PullRequests.Sync.sweep()
    id = World.thread_id(context, "t1")

    World.await_row(
      id,
      &match?([%{"snapshot" => %{"mergedAt" => at}}] when at != nil, &1["pullRequests"])
    )

    :ok = Settlement.sweep()
    World.await_row(id, &(&1["settledOverride"] == "settled"))
    context
  end

  # --- Azure DevOps ----------------------------------------------------------------------

  @azure "https://dev.azure.com/acme/shop/_git/shop"

  step "a thread linked to an Azure DevOps pull request whose checks cannot be read", context do
    context = World.create_project(context, "shop")
    root = World.project(context, "shop").root
    World.git!(root, ["remote", "add", "origin", @azure])

    context
    |> World.fake_cli(["az"])
    |> World.cli_rules(%{
      "cmd" => "az",
      "args" => ["repos pr policy list", "--id 5"],
      "stderr" => "ERROR: TF400813: The user is not authorized to access this resource.\n",
      "exit" => 1
    })
    |> worked("t1", -@hour)
    |> link_on_host("t1", "dev.azure.com", "acme/shop/_git/shop", @azure <> "/pullrequest/5")
  end

  step "Azure DevOps reports the pull request {word}", %{args: [outcome]} = context do
    closed_on = World.iso_from_now(0)

    context
    |> World.cli_rules(%{
      "cmd" => "az",
      "args" => ["repos pr show", "--id 5"],
      "stdout" => %{
        "pullRequestId" => 5,
        "title" => "PR 5",
        "status" => %{"merged" => "completed", "closed" => "abandoned"}[outcome],
        "sourceRefName" => "refs/heads/feature/t1",
        "targetRefName" => "refs/heads/main",
        "creationDate" => World.iso_from_now(-@hour),
        "closedDate" => closed_on,
        "repository" => %{
          "id" => "shop-guid",
          "name" => "shop",
          "webUrl" => @azure,
          "project" => %{"id" => "project-guid", "name" => "shop"}
        }
      }
    })
    |> Map.merge(%{azure_outcome: outcome, azure_closed_on: closed_on})
    |> host_sweep()
  end

  step "the thread settles, judged by the time Azure DevOps recorded the pull request closing",
       context do
    row = World.await_row(World.thread_id(context, "t1"), &(&1["settledOverride"] == "settled"))
    [%{"snapshot" => snapshot}] = row["pullRequests"]
    assert snapshot["state"] == context.azure_outcome
    # The checks were asked for, and Azure did not give them.
    assert World.cli_calls(context, "repos pr policy list") != []
    assert snapshot["checksState"] == nil

    at = snapshot[if(context.azure_outcome == "merged", do: "mergedAt", else: "closedAt")]

    assert HalC2.Projection.JS.epoch_ms(at) ==
             HalC2.Projection.JS.epoch_ms(context.azure_closed_on)

    context
  end

  # --- helpers ---------------------------------------------------------------------------

  # Linked as the thread's own work, before Bitbucket has been read: that holds the thread.
  defp bitbucket_thread(context, worked_ms) do
    HalC2.Steps.SourceControl.Shared.fake_bitbucket(context)

    context =
      context
      |> worked("t1", worked_ms)
      |> link_on_host(
        "t1",
        "bitbucket.org",
        "acme/demo",
        "https://bitbucket.org/acme/demo/pull-requests/5"
      )

    Map.put(context, :thread, "t1")
  end

  # Bitbucket's own shape: a merge or decline is timed by `closed_on` (nil: not yet), and
  # `updated_on` is later, as a comment after the merge leaves it.
  defp put_bitbucket_pull(outcome, closed_on) do
    pull = %{
      "id" => 5,
      "title" => "PR 5",
      "state" => String.upcase(outcome),
      "draft" => false,
      "closed_on" => closed_on,
      "updated_on" => World.iso_from_now(60_000),
      "links" => %{"html" => %{"href" => "https://bitbucket.org/acme/demo/pull-requests/5"}},
      "source" => %{"branch" => %{"name" => "feature/t1"}, "commit" => %{"hash" => "abc123"}},
      "destination" => %{"branch" => %{"name" => "main"}}
    }

    HalC2.Steps.SourceControl.FakeBitbucket.put_pull_request("acme/demo", 5, pull)
  end

  # The MC reads the host for the link, then decides whether the thread settles.
  defp host_sweep(context) do
    Mc.ensure({Settlement, interval: nil})
    Mc.ensure({HalC2.PullRequests.Sync, interval: nil})
    :ok = HalC2.PullRequests.Sync.sweep()
    id = World.thread_id(context, "t1")

    World.await_row(id, fn row ->
      Enum.any?(row["pullRequests"] || [], &(&1["snapshot"] != nil))
    end)

    :ok = Settlement.sweep()
    context
  end

  # Links pull request 5 of `repository` on `host`, as if since the thread was made.
  defp link_on_host(context, thread, host, repository, url) do
    id = World.thread_id(context, thread)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.pull-request.link",
        "threadId" => id,
        "host" => host,
        "repository" => repository,
        "number" => 5,
        "url" => url,
        "source" => "manual"
      })

    World.await_row(id, &(&1["pullRequests"] != []))
    began = World.thread(context, thread)["createdAt"]

    links =
      for link <- HalC2.Projection.PullRequests.of(World.thread(context, thread)),
          do: Map.put(link, "linkedAt", began)

    World.patch_thread(context, thread, %{"pullRequests" => links})
  end

  defp same_folder?(a, b) do
    case {File.stat(a), File.stat(b)} do
      {{:ok, x}, {:ok, y}} -> {x.major_device, x.inode} == {y.major_device, y.inode}
      _ -> false
    end
  end

  defp set_auto_settle(context, thread, enabled, done) do
    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.auto-settle.set",
        "threadId" => World.thread_id(context, thread),
        "enabled" => enabled
      })

    World.await_row(World.thread_id(context, thread), done)
    context
  end

  # The demo project as a GitHub checkout of "acme/app" with no open pull requests, with
  # branch lookups held fresh.
  # The branch of each look-up of one branch's pull request so far.
  defp asked_branches(context) do
    for %{"args" => args} <- World.cli_calls(context, "pr list"),
        ["--head", branch | _] <- [Enum.drop_while(args, &(&1 != "--head"))],
        do: branch
  end

  defp github(context) do
    if context[:gh_remote] do
      context
    else
      World.github_remote(context, World.project(context, "demo").root, "acme/app")

      context
      |> World.cli_rules([
        %{"args" => ["stacks?pull_request="], "stdout" => []},
        %{"repository" => "acme/app", "stdin" => ["PullRequestListOpen"], "pulls" => []}
      ])
      |> Map.put(:gh_remote, true)
    end
  end

  # The branch's latest pull request, and the repository's only open one when open.
  defp branch_answer(context, branch, number, state, at) do
    entry = %{
      "number" => number,
      "url" => "https://github.com/acme/app/pull/#{number}",
      "state" => state,
      "headRefName" => branch,
      "mergedAt" => if(state == "MERGED", do: at),
      "closedAt" => if(state in ~w(MERGED CLOSED), do: at)
    }

    World.cli_rules(context, [
      %{"args" => ["pr list", "--head #{branch}"], "stdout" => [entry]},
      %{
        "repository" => "acme/app",
        "stdin" => ["PullRequestListOpen"],
        "pulls" => if(state == "OPEN", do: [entry], else: [])
      }
    ])
  end

  defp recorded_branch_pull_request(context, thread, branch, number) do
    context =
      World.patch_thread(context, thread, %{
        "branch" => branch,
        "branchPullRequest" => %{
          "projectId" => World.project(context, "demo").id,
          "repository" => "acme/app",
          "number" => number,
          "url" => "https://github.com/acme/app/pull/#{number}"
        }
      })

    World.await_row(World.thread_id(context, thread), &(&1["branchPullRequest"] != nil))
    context
  end

  defp summary_node(number, state, at) do
    %{
      "number" => number,
      "title" => "PR #{number}",
      "url" => "https://github.com/acme/app/pull/#{number}",
      "state" => state,
      "isDraft" => false,
      "mergeable" => "UNKNOWN",
      "headRefName" => "feature/t1",
      "baseRefName" => "main",
      "updatedAt" => at,
      "mergedAt" => if(state == "MERGED", do: at),
      "closedAt" => if(state in ~w(MERGED CLOSED), do: at),
      "author" => %{"login" => "octocat"},
      "commits" => %{"nodes" => []},
      "comments" => %{"nodes" => []},
      "reviews" => %{"nodes" => []}
    }
  end

  # Every `gh` call fails, as it does when the host cannot be reached.
  defp unreachable(context) do
    World.cli_rules(context, %{
      "args" => [""],
      "stderr" => "error connecting to api.github.com\n",
      "exit" => 1
    })
  end

  # A thread snoozed an hour ago until tomorrow, whose run ended half an hour ago as `status`.
  defp run_after_snooze(context, thread, status) do
    context
    |> ensure_thread(thread)
    |> World.patch_thread(thread, %{
      "createdAt" => World.iso_from_now(-2 * @hour),
      "snoozedAt" => World.iso_from_now(-@hour),
      "snoozedUntil" => World.iso_from_now(World.days(1))
    })
    |> World.add_run(thread, status, World.iso_from_now(-div(@hour, 2)))
  end

  # The user wrote two hours ago, the linked pull request merged an hour ago, and half an
  # hour ago an agent notification (a background command ending) started a turn that ended.
  # `later` adds whatever else the thread did, before the merge syncs.
  defp merged_then_woken(context, thread, later \\ & &1) do
    at = World.iso_from_now(-div(@hour, 2))

    context
    |> worked(thread, -2 * @hour)
    |> link(thread)
    |> World.add_message(thread, "user", "Background command completed (exit 0)", at, %{
      "createdBy" => "agent",
      "creationSource" => "provider",
      "notification" => %{
        "source" => %{"kind" => "background_command"},
        "outcome" => "completed",
        "summary" => "Background command finished",
        "detail" => "npm run dev"
      }
    })
    |> World.add_run(thread, "completed", at)
    |> later.()
    |> sync(thread, "merged", -@hour)
  end

  defp ensure_thread(context, thread) do
    if context.threads[thread], do: context, else: World.create_thread(context, thread, "demo")
  end

  # Backdates the thread and gives it a user message and a finished run `ago_ms` ago.
  defp finished(context, thread, ago_ms) do
    at = World.iso_from_now(ago_ms)

    context
    |> ensure_thread(thread)
    |> World.patch_thread(thread, %{"createdAt" => at})
    |> World.add_message(thread, "user", "Ship it", at)
    |> World.add_run(thread, "completed", at)
  end

  defp worked(context, thread, ago_ms) do
    context
    |> ensure_thread(thread)
    |> World.patch_thread(thread, %{"createdAt" => World.iso_from_now(ago_ms - @hour)})
    |> World.add_message(thread, "user", "Ship it", World.iso_from_now(ago_ms))
  end

  defp update(context, thread, type, done) do
    {{:ok, _}, context} =
      World.dispatch(context, %{"type" => type, "threadId" => World.thread_id(context, thread)})

    World.await_row(World.thread_id(context, thread), done)
    context
  end

  defp auto_settle(context, thread) do
    row = World.row(context, thread)

    %{
      "type" => "thread.auto-settle",
      "commandId" => "server:auto-settle:#{row["id"]}:#{HalC2.Environment.uuid4()}",
      "threadId" => row["id"],
      "snapshotAt" => row["updatedAt"],
      "settledAt" => row["latestUserMessageAt"] || row["createdAt"]
    }
  end

  defp write_settings(context, patch) do
    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(deep_merge(settings, patch), version)
    context
  end

  defp deep_merge(a, b),
    do:
      Map.merge(a, b, fn _, x, y -> if is_map(x) and is_map(y), do: deep_merge(x, y), else: y end)

  # Links pull request `number` as it was when the thread's work began, so a merge synced
  # afterwards with an earlier time is still the thread's own work shipping, not a record.
  defp link(context, thread, number \\ 5) do
    context = link_now(context, thread, number)
    began = World.thread(context, thread)["createdAt"]

    links =
      for link <- HalC2.Projection.PullRequests.of(World.thread(context, thread)) do
        if link["number"] == number, do: Map.put(link, "linkedAt", began), else: link
      end

    World.patch_thread(context, thread, %{"pullRequests" => links})
  end

  # Links pull request `number` now, as the user or the agent does.
  defp link_now(context, thread, number \\ 5) do
    id = World.thread_id(context, thread)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.pull-request.link",
        "threadId" => id,
        "host" => "github.com",
        "repository" => "acme/demo",
        "number" => number,
        "url" => "https://github.com/acme/demo/pull/#{number}",
        "source" => "manual"
      })

    World.await_row(id, fn row ->
      Enum.any?(row["pullRequests"] || [], &(&1["number"] == number))
    end)

    context
  end

  defp sync(context, thread, state, ago_ms, number \\ 5) do
    id = World.thread_id(context, thread)
    at = World.iso_from_now(ago_ms)

    snapshot =
      %{"state" => state, "title" => "PR #{number}", "syncedAt" => World.iso_from_now(0)}
      |> Map.merge(
        case state do
          "merged" -> %{"mergedAt" => at}
          "closed" -> %{"closedAt" => at}
          "open" -> %{}
        end
      )

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.pull-request-link.sync",
        "threadId" => id,
        "host" => "github.com",
        "repository" => "acme/demo",
        "number" => number,
        "snapshot" => snapshot,
        "stack" => nil
      })

    World.await_row(id, fn row ->
      Enum.any?(
        row["pullRequests"] || [],
        &(&1["number"] == number and &1["snapshot"]["state"] == state)
      )
    end)

    context
  end

  # --- a self-settle and a queued message sent into the turn (upstream #36896) -------
  # The message was queued before the agent asked: one the user queues after drops the
  # settle (`HalC2.Orchestration.requested_settle/5`).
  step "the agent asked to settle the thread after this turn", context do
    title = "Self-settling"
    context = World.working_thread(context, title)
    {{:ok, _}, context} = World.send_message(context, title, "one more thing")
    assert [{"one more thing", queued}] = World.queued(context, title)

    assert {:ok, %{"settlesWhenTurnEnds" => true}} =
             World.mcp_tool(context, title, "hal_c2_thread_organize", %{"action" => "settle"})

    context |> Map.put(:thread, title) |> Map.put(:queued_run, queued)
  end

  # Send now steers the queued message into the running turn, whose provider answers it
  # and ends the turn.
  step "the user sends a queued message into that turn and the turn ends", context do
    title = context.thread
    [running] = Enum.filter(World.runs(context, title), &(&1["status"] == "running"))

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "queued-message.promote-to-steer",
        "threadId" => World.thread_id(context, title),
        "queuedRunId" => context.queued_run["id"],
        "targetRunId" => running["id"]
      })

    World.await_runs(context, title, ["completed", "cancelled"])
    context
  end

  # The settle is written with the end of the turn (`requested_settle/5`).
  step "the thread settles", context do
    thread = World.thread(context, context.thread)
    assert thread["settledOverride"] == "settled"
    assert thread["settleRequest"] == nil
    context
  end

  # --- held automatic messages (upstream #24891) ---------------------------------------
  # What another agent's thread and a scheduled task queued behind a turn the user then
  # stopped, which holds the queue; `human` adds a message the user typed beside them.
  step "an idle thread has held automatic messages from another agent or a scheduled task",
       context do
    context = held_queue(context, "Held for agents", false)
    Map.put(context, :thread, "Held for agents")
  end

  step "the user settles the thread", context do
    Map.put(context, :settle_reply, settle(context, context.thread))
  end

  step "settling is allowed", context do
    assert {:ok, _} = context.settle_reply
    assert World.thread(context, context.thread)["settledOverride"] == "settled"
    # The held automatic messages go with the settle, as a delegated result's does.
    assert World.queued(context, context.thread) == []
    context
  end

  step "if the thread has a queued human message, settling remains blocked", context do
    context = held_queue(context, "Held for the user", true)
    before = World.queued(context, "Held for the user")

    assert {:error, message} = settle(context, "Held for the user")
    assert message =~ "has a queued message"
    assert World.thread(context, "Held for the user")["settledOverride"] == nil
    # A refused settle leaves the whole queue as it was.
    assert World.queued(context, "Held for the user") == before
    context
  end

  defp held_queue(context, title, human?) do
    context = World.working_thread(context, title)

    {{:ok, _}, context} =
      World.send_message(context, title, "from the reviewer", %{
        "senderThreadId" => "thread-of-another-agent",
        "createdBy" => "agent",
        "creationSource" => "mcp"
      })

    {{:ok, _}, context} =
      World.send_message(context, title, "nightly check", %{"scheduledTaskId" => "nightly"})

    {{:ok, _}, context} =
      if human?,
        do: World.send_message(context, title, "and fix the tests"),
        else: {{:ok, nil}, context}

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "run.interrupt",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, title)
      })

    queued = if human?, do: ~w(queued queued queued), else: ~w(queued queued)
    World.await_runs(context, title, ["interrupted" | queued])
    queued = World.queued(context, title)
    assert Enum.all?(queued, &elem(&1, 1)["queueHeld"])
    context
  end

  defp settle(context, title) do
    HalC2.Orchestration.dispatch(%{
      "type" => "thread.settle",
      "threadId" => World.thread_id(context, title)
    })
  end
end
