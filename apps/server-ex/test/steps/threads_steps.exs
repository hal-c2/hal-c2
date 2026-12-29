defmodule HalC2.Steps.Threads do
  import HalC2.Test.Shell, only: [sh: 1]
  @moduledoc "Steps for `features/threads/`."
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Orchestration.{LimitRecovery, Settlement}
  alias HalC2.Projection.JS
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.{Terminal, World}

  # --- settle.feature ------------------------------------------------------------------

  step "the auto-settle rule is {string}", %{args: [rule]} = context do
    [days] = Regex.run(~r/after (\d+) days? of inactivity/, rule, capture: :all_but_first)

    context
    |> settings()
    |> write_settings(%{"sidebarAutoSettleAfterDays" => String.to_integer(days)})
  end

  step "the environment settles threads after {int} days", %{args: [days]} = context do
    context |> settings() |> write_settings(%{"sidebarAutoSettleAfterDays" => days})
  end

  step "the project {string} settles threads after {int} day(s)",
       %{args: [title, days]} = context do
    id = World.project(context, title).id

    context
    |> settings()
    |> write_settings(%{
      "projectSettingsOverrides" => %{id => %{"sidebarAutoSettleAfterDays" => days}}
    })
  end

  step "{string} has had no activity for {int} day(s)", %{args: [thread, days]} = context do
    at = World.iso_from_now(-World.days(days) - 60_000)
    context = World.patch_thread(context, thread, %{"createdAt" => at})
    World.add_message(context, thread, "user", "Ship it", at)
  end

  step "{string} is linked to a pull request", %{args: [thread]} = context do
    link(context, thread, 5)
  end

  step "{string} is on a branch with an open pull request", %{args: [thread]} = context do
    World.patch_thread(context, thread, %{
      "branchPullRequest" => %{
        "projectId" => World.project(context, "shop").id,
        "host" => "github.com",
        "repository" => "acme/shop",
        "number" => 5,
        "url" => "https://github.com/acme/shop/pull/5",
        "snapshot" => %{"state" => "open", "title" => "PR 5", "syncedAt" => World.iso_from_now(0)}
      }
    })
  end

  # In settings/projects.feature the name is a project's, and it is an outcome.
  step "{string} is pinned", %{args: [name]} = context do
    if context[:projects_panel] do
      HalC2.Steps.Settings.Projects.pinned(context, name)
    else
      context = ensure_thread(context, name)
      World.patch_thread(context, name, %{"pinnedAt" => World.iso_from_now(-1000)})
    end
  end

  step "{string} stays active and pinned", %{args: [thread]} = context do
    row = World.row(context, thread)
    assert row["settledOverride"] in [nil, "active"]
    assert row["pinnedAt"] != nil
    context
  end

  step "{string} settled automatically after {int} days", %{args: [thread, days]} = context do
    settle_automatically(context, thread, days)
  end

  step "the user changes the rule to {string}", %{args: [rule]} = context do
    [days] = Regex.run(~r/after (\d+) days? of inactivity/, rule, capture: :all_but_first)
    write_settings(context, %{"sidebarAutoSettleAfterDays" => String.to_integer(days)})
  end

  step "{string} stays settled", %{args: [thread]} = context do
    :ok = Settlement.sweep()
    assert World.row(context, thread)["settledOverride"] == "settled"
    context
  end

  # A linked pull request merging is the relevant change here; the settlement
  # service sweeps that thread on its own, with no sweep asked for.
  step "an agent run ends, a pull request changes or the auto-settle settings change",
       context do
    thread = "Ship checkout"
    context = context |> settings() |> link(thread, 5)
    :ok = Settlement.sweep()
    assert World.row(context, thread)["settledOverride"] in [nil, "active"]
    sync(context, thread, 5, %{"state" => "merged", "mergedAt" => World.iso_from_now(0)})
  end

  step "the settle sweep runs without waiting for the next minute", context do
    World.await_row(
      World.thread_id(context, "Ship checkout"),
      &(&1["settledOverride"] == "settled")
    )

    context
  end

  step "the pull request is merged", context do
    sync(context, "Ship checkout", 5, %{"state" => "merged", "mergedAt" => World.iso_from_now(0)})
  end

  step "the user has not written since the pull request was closed", context do
    sync(context, "Ship checkout", 5, %{"state" => "closed", "closedAt" => World.iso_from_now(0)})
  end

  step "{string} was linked to a pull request that merged last week",
       %{args: [thread]} = context do
    context = link(context, thread, 5)

    # Linked while it was open, before it merged: a link made after is only a record.
    links =
      for link <- HalC2.Projection.PullRequests.of(World.thread(context, thread)),
          do: Map.put(link, "linkedAt", World.iso_from_now(-World.days(8)))

    context
    |> World.patch_thread(thread, %{"pullRequests" => links})
    |> sync(thread, 5, %{
      "state" => "merged",
      "mergedAt" => World.iso_from_now(-World.days(7))
    })
  end

  step "{string} settled automatically", %{args: [thread]} = context do
    settle_automatically(context, thread, 3)
  end

  step "the settle sweep decided to settle {string}", %{args: [thread]} = context do
    context =
      World.add_message(context, thread, "user", "Ship it", World.iso_from_now(-World.days(4)))

    row = World.row(context, thread)

    Map.put(context, :pending_settle, %{
      "type" => "thread.auto-settle",
      "commandId" => "server:auto-settle:#{row["id"]}:#{HalC2.Environment.uuid4()}",
      "threadId" => row["id"],
      "snapshotAt" => row["updatedAt"],
      "settledAt" => row["latestUserMessageAt"]
    })
  end

  step "the user writes in {string} before the settle is applied", %{args: [thread]} = context do
    context = World.add_message(context, thread, "user", "One more thing")
    assert {:error, _} = HalC2.Orchestration.dispatch(context.pending_settle)
    context
  end

  step "{string} has an agent run in progress", %{args: [thread]} = context do
    World.add_run(context, thread, "running")
  end

  step "{string} is waiting for an approval or an answer", %{args: [thread]} = context do
    id = "rr-#{System.unique_integer([:positive])}"
    at = World.iso_from_now(0)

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
  end

  step "{string} is still snoozed", %{args: [thread]} = context do
    World.patch_thread(context, thread, %{
      "snoozedAt" => World.iso_from_now(-1000),
      "snoozedUntil" => World.iso_from_now(World.days(1))
    })
  end

  step "{string} received a message from the user just now", %{args: [thread]} = context do
    World.add_message(context, thread, "user", "Also this")
  end

  step "the user sends a new message in {string}", %{args: [thread]} = context do
    World.add_message(context, thread, "user", "Also this")
  end

  step "the user un-settles {string}", %{args: [thread]} = context do
    if String.contains?(context[:file] || "", "pull-request-links") do
      # Discovery watches for this un-settle; its steps arrange that first.
      HalC2.Steps.Orchestration.PullRequestLinks.un_settle_trigger(context, thread)
    else
      {{:ok, _}, context} =
        World.dispatch(context, %{
          "type" => "thread.unsettle",
          "threadId" => World.thread_id(context, thread)
        })

      World.await_row(World.thread_id(context, thread), &(&1["settledOverride"] == "active"))
      context
    end
  end

  step "the settle sweep runs", context do
    context = settings(context)
    :ok = Settlement.sweep()
    context
  end

  step "{string} is settled automatically", %{args: [thread]} = context do
    context = settings(context)
    :ok = Settlement.sweep()
    id = World.thread_id(context, thread)
    World.await_row(id, &(&1["settledOverride"] == "settled"))
    context
  end

  step "{string} stays active", %{args: [thread]} = context do
    if Process.whereis(Settlement), do: drain_settlement(World.thread_id(context, thread))
    assert World.row(context, thread)["settledOverride"] in [nil, "active"]
    context
  end

  # The user asked for the turn a minute ago; in it the agent linked its pull request,
  # which wakes the thread for every kind of news, and the wakes heard its first
  # snapshot: open, checks pending. Settlement and the wakes run on their own from here.
  step "the agent in {string} is watching its pull request with checks pending",
       %{args: [thread]} = context do
    context = settings(context)
    Mc.ensure(HalC2.PullRequests.Wakes)
    run = "run-#{System.unique_integer([:positive])}"

    context =
      context
      |> World.add_message(thread, "user", "Open the PR", World.iso_from_now(-60_000))
      |> World.add_run(thread, "running", World.iso_from_now(-59_000), %{"id" => run})
      |> link(thread, 5)
      |> sync(thread, 5, %{"state" => "open", "checksState" => "pending"})

    assert :quiet = HalC2.PullRequests.Wakes.check(World.thread_id(context, thread))
    assert [%{"heard" => %{"state" => "open"}}] = pull_requests(context, thread)
    # `the agent's turn ends` ends this run as its provider would.
    Map.merge(context, %{thread: thread, recorded_turn: run})
  end

  step ~r/^the pull request (?<state>merged during the turn|was closed without merging|merged and the agent waits on CI after it)$/,
       %{args: [state]} = context do
    thread = "Ship checkout"
    now = World.iso_from_now(0)

    case state do
      "was closed without merging" ->
        sync(context, thread, 5, %{
          "state" => "closed",
          "closedAt" => now,
          "checksState" => "pending"
        })

      merged ->
        context =
          sync(context, thread, 5, %{
            "state" => "merged",
            "mergedAt" => now,
            "checksState" => "pending"
          })

        if merged =~ "waits on CI",
          do: wait_on_ci(context, thread),
          else: context
    end
  end

  step "{string} is settled right away", %{args: [thread]} = context do
    World.await_row(World.thread_id(context, thread), &(&1["settledOverride"] == "settled"))
    context
  end

  # The wakes tell the agent of the close before anything settles the thread: the
  # first commit that shows either must show the wake, and the thread active. Its turn
  # for the close ends before the scenario does.
  step "{string} stays active for the agent", %{args: [thread]} = context do
    id = World.thread_id(context, thread)

    woken? = fn state ->
      Enum.any?(
        HalC2.StreamState.list(state, "message"),
        &(get_in(&1, ["notification", "source", "kind"]) == "pull_request")
      )
    end

    settled? = &(HalC2.StreamState.get(&1, "thread")[id]["settledOverride"] == "settled")
    state = World.await_thread(context, thread, &(woken?.(&1) or settled?.(&1)))
    assert woken?.(state), "the thread settled without telling its agent of the close"
    refute settled?.(state)

    World.await_thread(context, thread, fn state ->
      not Enum.any?(
        HalC2.StreamState.list(state, "run"),
        &(&1["status"] in ~w(preparing starting running queued))
      )
    end)

    context
  end

  # What held the thread open until now is that wait alone: it ends as its provider would
  # end the command, and nothing asks for a sweep.
  step "the agent's wait on CI ends", context do
    drain_settlement(World.thread_id(context, "Ship checkout"))
    assert World.row(context, "Ship checkout")["settledOverride"] == nil

    World.put_entity(context, "Ship checkout", "turn-item", context.ci_wait, %{
      "s" => %{"status" => "completed", "completedAt" => World.iso_from_now(0)}
    })
  end

  # Its pull request merged during the turn, so only the subagent holds it open.
  step "a thread whose turn ended while a subagent still worked", context do
    thread = "Ship checkout"
    run = "run-#{System.unique_integer([:positive])}"
    item = "item-#{System.unique_integer([:positive])}"

    context =
      context
      |> settings()
      |> World.add_message(thread, "user", "Ship it", World.iso_from_now(-60_000))
      |> World.add_run(thread, "running", World.iso_from_now(-59_000), %{"id" => run})
      |> link(thread, 5)
      |> World.put_entity(thread, "turn-item", item, %{
        "s" => %{
          "id" => item,
          "threadId" => World.thread_id(context, thread),
          "runId" => run,
          "ordinal" => System.unique_integer([:positive, :monotonic]),
          "type" => "subagent",
          "status" => "running"
        }
      })
      |> sync(thread, 5, %{"state" => "merged", "mergedAt" => World.iso_from_now(0)})
      |> World.end_run(thread, run)

    drain_settlement(World.thread_id(context, thread))
    assert World.row(context, thread)["settledOverride"] == nil
    Map.put(context, :recorded_subagent, {thread, item})
  end

  @doc "Ends the subagent `a thread whose turn ended while a subagent still worked` recorded."
  def finish_recorded_subagent(%{recorded_subagent: {thread, item}} = context) do
    World.put_entity(context, thread, "turn-item", item, %{
      "s" => %{"status" => "completed", "completedAt" => World.iso_from_now(0)}
    })
  end

  step "the thread is checked for settling at once, without waiting for the next sweep",
       context do
    {thread, _item} = context.recorded_subagent
    World.await_row(World.thread_id(context, thread), &(&1["settledOverride"] == "settled"))
    context
  end

  step "{string} has been snoozed for {int} days with no activity",
       %{args: [thread, days]} = context do
    at = World.iso_from_now(-World.days(days))

    context
    |> World.patch_thread(thread, %{"createdAt" => at})
    |> World.add_message(thread, "user", "Ship it", at)
    |> World.patch_thread(thread, %{
      "snoozedAt" => at,
      "snoozedUntil" => World.iso_from_now(World.days(1))
    })
  end

  step ~r/^the user (?<how>wakes|pins) "(?<thread>Ship checkout)"$/,
       %{args: [how, thread]} = context do
    type = if how == "wakes", do: "thread.unsnooze", else: "thread.pin"
    organize(context, thread, type)
  end

  step "the snooze of {string} ends", %{args: [thread]} = context do
    World.patch_thread(context, thread, %{"snoozedUntil" => World.iso_from_now(-1_000)})
  end

  # The wake is moved into the past, as if the time had gone by. A pin alone keeps a
  # thread active, so one woken by its pin is unpinned first.
  step "it settles only after a further day with no activity", context do
    thread = "Ship checkout"

    context =
      if World.thread(context, thread)["pinnedAt"],
        do: organize(context, thread, "thread.unpin"),
        else: context

    field =
      if World.thread(context, thread)["snoozedUntil"],
        do: "snoozedUntil",
        else: "lastSnoozeWakeAt"

    woke = &World.patch_thread(context, thread, %{field => World.iso_from_now(-&1 * 3_600_000)})

    woke.(23)
    :ok = Settlement.sweep()
    drain_settlement(World.thread_id(context, thread))
    assert World.row(context, thread)["settledOverride"] == nil

    woke.(25)
    :ok = Settlement.sweep()
    drain_settlement(World.thread_id(context, thread))
    assert World.row(context, thread)["settledOverride"] == "settled"
    context
  end

  # The agent is in a turn, its thread linked to a pull request the host has open. Each
  # read of the host tells the test (`await_read/2`).
  step "the agent ran gh pr merge or close, or the glab equivalent", context do
    context
    |> on_github()
    |> merging(5, %{})
    |> Map.put(:shell_commands, ["gh pr close 5", "glab mr merge 5", "gh pr merge 5 --squash"])
  end

  step "the thread is linked to an open merge request", context do
    merging(context, 7, %{
      "host" => "gitlab.com",
      "url" => "https://gitlab.com/acme/shop/-/merge_requests/7"
    })
  end

  step "the thread is linked to an open pull request on Forgejo", context do
    merging(context, 7, %{
      "host" => "codeberg.org",
      "url" => "https://codeberg.org/acme/shop/pulls/7"
    })
  end

  step "the agent runs {string} and the command ends", %{args: [command]} = context do
    run_command(context, command)
  end

  @doc """
  Runs each of the shell commands `the agent ran gh pr merge or close, ...` names, the
  host having merged the pull request by the end of the last, whose read is left for the
  scenario to await.
  """
  def end_commands(%{shell_commands: commands} = context) do
    {last, others} = List.pop_at(commands, -1)

    for command <- others do
      run_command(context, command)
      await_read(context, command)
    end

    host_answers(%{"state" => "merged", "mergedAt" => World.iso_from_now(0)})
    run_command(context, last)
  end

  step ~r/^the (?:pull|merge) request is read fresh before the run ends$/, context do
    await_read(context, "the command")
    assert World.latest_run(context, "Ship checkout")["status"] == "running"
    context
  end

  step "the thread settles as soon as its turn ends", context do
    World.complete_codex_turn(context, "Ship checkout")

    World.await_row(
      World.thread_id(context, "Ship checkout"),
      &(&1["settledOverride"] == "settled")
    )

    context
  end

  # A sweep has just read the branch, so the MC holds that its pull request is open.
  step "the thread's branch has an open pull request that is not linked to it", context do
    Mc.ensure(HalC2.PullRequests.Branches)

    context =
      context
      |> settings()
      |> on_github()
      |> branch_pull("OPEN")
      |> World.patch_thread("Ship checkout", %{"branch" => "feature/tax"})

    :ok = Settlement.sweep()
    reads = length(World.cli_calls(context, ""))
    assert reads > 0
    :ok = Settlement.sweep()
    assert length(World.cli_calls(context, "")) == reads
    assert World.row(context, "Ship checkout")["settledOverride"] == nil
    context
  end

  step "the agent merges it with gh pr merge and the turn ends", context do
    context =
      context
      |> World.running_turn("Ship checkout")
      |> branch_pull("MERGED")
      |> run_command("gh pr merge --squash")

    World.complete_codex_turn(context, "Ship checkout")
    Map.put(context, :turn_ended, System.monotonic_time(:millisecond))
  end

  step "the branch's pull request is read fresh", context do
    World.await_row(
      World.thread_id(context, "Ship checkout"),
      &(&1["settledOverride"] == "settled")
    )

    assert World.cli_calls(context, "--head feature/tax") != []
    Map.put(context, :settled_after, System.monotonic_time(:millisecond) - context.turn_ended)
  end

  step "the thread settles within two seconds of its turn ending", context do
    assert context.settled_after < 2_000
    context
  end

  # One of each kind: a subagent the provider started itself, and a delegated task.
  step "its agent starts a subagent thread or delegates a task", context do
    context = context |> settings() |> World.running_turn("Cart totals")
    {_, runtime} = World.codex_runtime(context, "Cart totals")

    native = %{
      "threadId" => runtime.native_thread_id,
      "turnId" => runtime.turn.native_turn_id,
      "item" => %{
        "type" => "collabAgentToolCall",
        "id" => "collab-1",
        "tool" => "spawnAgent",
        "prompt" => "Check the totals",
        "senderThreadId" => runtime.native_thread_id,
        "receiverThreadIds" => ["native-child-1"],
        "status" => "inProgress",
        "agentsStates" => %{}
      }
    }

    World.codex_notify(context, "Cart totals", "item/started", native)

    {:ok, %{"childThreadId" => delegated}} =
      World.mcp_tool(context, "Cart totals", "delegate_task", %{
        "task" => "say Checked",
        "mode" => "async"
      })

    [%{"childThreadId" => started}] =
      World.await_value(context, "Cart totals", fn state ->
        case Enum.filter(
               HalC2.StreamState.list(state, "subagent"),
               &(&1["origin"] != "app_owned" and &1["childThreadId"] != nil)
             ) do
          [] -> nil
          found -> found
        end
      end)

    Map.merge(context, %{children: [started, delegated], native_subagent: native})
  end

  step "the new thread is not pinned", context do
    for id <- context.children, do: assert(World.await_row(id, & &1)["pinnedAt"] == nil)
    context
  end

  step "{string} stays pinned", %{args: [thread]} = context do
    assert World.row(context, thread)["pinnedAt"] != nil
    context
  end

  # The parent hears the delegated task's result in a turn of its own before the user
  # settles it. Until then its idle subagents stay as they are.
  step "the new thread settles once {string} settles and the new thread is idle",
       %{args: [thread]} = context do
    ended =
      Map.update!(
        context.native_subagent,
        "item",
        &Map.merge(&1, %{
          "status" => "completed",
          "agentsStates" => %{
            "native-child-1" => %{"status" => "completed", "message" => "They add up"}
          }
        })
      )

    World.codex_notify(context, thread, "item/completed", ended)
    World.complete_codex_turn(context, thread)

    # The result's text has the fake Codex hold the turn that reads it open.
    World.await_thread(context, thread, fn state ->
      match?(
        %{"ordinal" => 2, "status" => "running"},
        HalC2.Projection.Shell.latest_run(HalC2.StreamState.list(state, "run"))
      )
    end)

    World.complete_codex_turn(context, thread)

    World.await_thread(context, thread, fn state ->
      not Enum.any?(
        HalC2.StreamState.list(state, "run"),
        &(&1["status"] in ~w(preparing starting running queued))
      ) and
        Enum.all?(HalC2.StreamState.list(state, "subagent"), fn task ->
          task["status"] == "completed" and
            get_in(task, ["completionDelivery", "state"]) != "pending"
        end)
    end)

    # The provider's own subagent has no run in its thread; the delegated one's is over.
    idle? = &(&1["activityRunStatus"] == nil and &1["status"] in ~w(idle completed))
    for id <- context.children, do: World.await_row(id, idle?)
    :ok = Settlement.sweep()
    for id <- context.children, do: assert(World.await_row(id, idle?)["settledOverride"] == nil)

    context = organize(context, thread, "thread.settle")
    for id <- context.children, do: World.await_row(id, &(&1["settledOverride"] == "settled"))
    context
  end

  # The subagent's branch is one a sweep of an ordinary thread would look up.
  step "{string} has an idle subagent thread", %{args: [thread]} = context do
    World.github_remote(context, World.project(context, "shop").root, "acme/shop")
    context = context |> settings() |> World.fake_cli() |> ensure_thread(thread)

    context
    |> World.create_thread("Check totals")
    |> World.patch_thread("Check totals", %{
      "branch" => "feature/tax",
      "lineage" => %{
        "parentThreadId" => World.thread_id(context, thread),
        "relationshipToParent" => "subagent",
        "rootThreadId" => World.thread_id(context, thread)
      }
    })
    |> World.add_run("Check totals", "completed")
    |> tap(fn context ->
      :ok = Settlement.sweep()
      assert World.row(context, "Check totals")["settledOverride"] == nil
    end)
  end

  # On its own, after days without activity; nothing says so to its subagent's thread.
  step "{string} settles", %{args: [thread]} = context do
    at = World.iso_from_now(-World.days(4))

    context =
      context
      |> World.patch_thread(thread, %{"createdAt" => at})
      |> World.add_message(thread, "user", "Add them up", at)

    :ok = Settlement.sweep()
    World.await_row(World.thread_id(context, thread), &(&1["settledOverride"] == "settled"))
    context
  end

  step "{string} is settled by the user while settling on its own is off",
       %{args: [thread]} = context do
    context
    |> write_settings(%{
      "sidebarAutoSettleOnMerge" => false,
      "sidebarAutoSettleAfterDays" => nil
    })
    |> organize(thread, "thread.settle")
  end

  step "the subagent thread settles", context do
    World.await_row(
      World.thread_id(context, "Check totals"),
      &(&1["settledOverride"] == "settled")
    )

    context
  end

  step "no pull request is looked up for the subagent thread", context do
    assert World.cli_calls(context) == []
    context
  end

  # The host's answer changes between the link's last read and the settle.
  step "thread {string} is linked to pull request {int}, which merges as the thread is settled",
       %{args: [thread, number]} = context do
    host_answers(%{"state" => "open"})

    context =
      context |> settings() |> on_github() |> ensure_thread(thread) |> link(thread, number)

    Mc.ensure({HalC2.PullRequests.Sync, interval: nil})
    :ok = HalC2.PullRequests.Sync.sweep()
    assert [%{"snapshot" => %{"state" => "open"}}] = pull_requests(context, thread)
    host_answers(%{"state" => "merged", "mergedAt" => World.iso_from_now(0)})
    context
  end

  step "{string} shows pull request {int} as merged", %{args: [thread, number]} = context do
    row =
      World.await_row(World.thread_id(context, thread), fn row ->
        Enum.any?(
          row["pullRequests"] || [],
          &(&1["number"] == number and &1["snapshot"]["state"] == "merged")
        )
      end)

    assert row["settledOverride"] == "settled"
    context
  end

  # --- pinning-and-order.feature -----------------------------------------------------

  # Listed in display order: the newest thread tops the active list, so Alpha is newest.
  # A second device ("phone") follows the sidebar from the start.
  step "a connected environment with the active threads {string}, {string} and {string}",
       %{args: titles} = context do
    context = World.create_project(context, "shop")

    titles
    |> Enum.with_index(1)
    |> Enum.reduce(context, fn {title, age}, context ->
      context
      |> World.create_thread(title, "shop")
      |> World.patch_thread(title, %{"createdAt" => World.iso_from_now(-age * 1_000)})
    end)
    |> then(&World.put_client(&1, World.client(&1)))
    |> World.watch_shell("phone")
    |> Map.put(:listed, titles)
  end

  step "{string} and {string} are pinned in that order", %{args: titles} = context do
    pin_in_order(context, titles)
  end

  step "{string}, {string} and {string} are pinned in that order", %{args: titles} = context do
    pin_in_order(context, titles)
  end

  step "a client moves {string} above {string}", %{args: [moved, target]} = context do
    move(context, moved, fn order -> List.insert_at(order, index(order, target), moved) end)
  end

  step "a client moves {string} between {string} and {string}",
       %{args: [moved, first, second]} = context do
    move(context, moved, fn order ->
      assert index(order, second) == index(order, first) + 1
      List.insert_at(order, index(order, second), moved)
    end)
  end

  step "the pinned threads are listed as {string}, {string}", %{args: titles} = context do
    assert order(context, :pinned, rows(context)) == titles
    Map.put(context, :expected_order, {:pinned, titles})
  end

  step "the order survives a refresh", context do
    {section, titles} = context.expected_order
    fresh = World.fresh_shell(context)

    assert order(context, section, Map.new(context.threads, fn {t, id} -> {t, fresh[id]} end)) ==
             titles

    context
  end

  step "the active threads are listed with {string} before {string}",
       %{args: [first, second]} = context do
    order = order(context, :active, rows(context))
    assert index(order, first) + 1 == index(order, second)
    assert World.row(context, first)["activeOrderKey"] != nil
    Map.put(context, :expected_order, {:active, order})
  end

  # The phone saw each key the move wrote, and sorts to the same order with them.
  step "every connected device sees the same order", context do
    {section, titles} = context.expected_order
    ids = Map.new(context.threads, fn {title, id} -> {id, title} end)
    {pushed, context} = phone_rows(context, ids, context.writes, %{})

    seen =
      Map.new(context.threads, fn {title, id} ->
        {title, pushed[id] || World.row(context, title)}
      end)

    assert order(context, section, seen) == titles
    context
  end

  step "only {string} is changed", %{args: [moved]} = context do
    assert [{^moved, _key}] = context.writes

    for {title, entity} <- context.before_move,
        title != moved,
        do: assert(World.thread(context, title) == entity)

    assert World.thread(context, moved)["pinOrderKey"] !=
             context.before_move[moved]["pinOrderKey"]

    context
  end

  defp pin_in_order(context, titles) do
    titles
    |> Enum.zip(spread_keys(length(titles)))
    |> Enum.reduce(context, fn {title, key}, context ->
      id = World.thread_id(context, title)

      {{:ok, _}, context} =
        World.dispatch(context, %{"type" => "thread.pin", "threadId" => id, "orderKey" => key})

      World.await_row(id, &(&1["pinOrderKey"] == key))
      context
    end)
  end

  # Moves a thread the way a client's pinned reorder does: one key
  # between its new neighbours, or fresh keys for the section when a neighbour has none.
  defp move(context, moved, place) do
    section = if World.row(context, moved)["pinnedAt"], do: :pinned, else: :active

    {type, field} =
      if section == :pinned,
        do: {"thread.pin.reorder", "pinOrderKey"},
        else: {"thread.active.reorder", "activeOrderKey"}

    rows = rows(context)
    order = place.(List.delete(order(context, section, rows), moved))
    keys = Map.new(order, &{&1, rows[&1][field]})
    writes = plan(order, keys, moved)
    before = Map.new(context.threads, fn {title, _} -> {title, World.thread(context, title)} end)

    context =
      Enum.reduce(writes, context, fn {title, key}, context ->
        id = World.thread_id(context, title)

        {{:ok, _}, context} =
          World.dispatch(context, %{"type" => type, "threadId" => id, "orderKey" => key})

        World.await_row(id, &(&1[field] == key))
        context
      end)

    Map.merge(context, %{writes: writes, before_move: before})
  end

  defp phone_rows(context, _ids, [], seen), do: {seen, context}

  defp phone_rows(context, ids, writes, seen) do
    client = World.client(context, "phone")
    {frame, client} = Mc.await(client, &(&1["t"] == "shell.rows"))
    context = World.put_client(context, "phone", client)

    seen =
      for [id, "thread", row] <- frame["rows"], Map.has_key?(ids, id), into: seen, do: {id, row}

    left =
      Enum.reject(writes, fn {title, key} ->
        row = seen[World.thread_id(context, title)]
        row && key in [row["pinOrderKey"], row["activeOrderKey"]]
      end)

    phone_rows(context, ids, left, seen)
  end

  defp rows(context),
    do: Map.new(context.threads, fn {title, _} -> {title, World.row(context, title)} end)

  # The sidebar's order for a section of this scenario's threads.
  defp order(_context, :pinned, rows) do
    rows
    |> Enum.filter(fn {_, row} -> row["pinnedAt"] != nil and row["archivedAt"] == nil end)
    |> Enum.sort_by(fn {_, row} ->
      key = row["pinOrderKey"]
      {key == nil, key || "", -HalC2.Projection.JS.epoch_ms(row["createdAt"]), row["id"]}
    end)
    |> Enum.map(&elem(&1, 0))
  end

  defp order(_context, :active, rows) do
    rows
    |> Enum.filter(fn {_, row} -> row["pinnedAt"] == nil and row["archivedAt"] == nil end)
    |> Enum.sort_by(fn {_, row} ->
      key = row["activeOrderKey"]

      anchor =
        max(
          HalC2.Projection.JS.epoch_ms(row["createdAt"]),
          HalC2.Projection.JS.epoch_ms(row["unsettledAt"]) || 0
        )

      {key != nil, key || "", -anchor, row["id"]}
    end)
    |> Enum.map(&elem(&1, 0))
  end

  defp index(order, title),
    do: Enum.find_index(order, &(&1 == title)) || flunk("#{title} is not listed")

  defp plan(order, keys, moved) do
    at = index(order, moved)
    before = if at > 0, do: Enum.at(order, at - 1)
    after_ = Enum.at(order, at + 1)

    if (before == nil or keys[before] != nil) and (after_ == nil or keys[after_] != nil) do
      [{moved, midpoint(keys[before] || "", keys[after_] || "")}]
    else
      order
      |> Enum.zip(spread_keys(length(order)))
      |> Enum.reject(fn {title, key} -> keys[title] == key end)
    end
  end

  # `pinOrderMidpoint`: base-26 digit strings as fractions in (0, 1).
  defp midpoint(a, b) do
    n = if b == "", do: 0, else: shared_prefix(a, b, 0)

    if n > 0 do
      binary_part(b, 0, n) <> midpoint(tail(a, n), tail(b, n))
    else
      da = if a == "", do: 0, else: :binary.first(a) - ?a
      db = if b == "", do: 26, else: :binary.first(b) - ?a

      cond do
        db - da > 1 -> <<?a + round((da + db) / 2)>>
        byte_size(b) > 1 -> binary_part(b, 0, 1)
        true -> <<?a + da>> <> midpoint(tail(a, 1), "")
      end
    end
  end

  defp shared_prefix(a, b, n) do
    digit = if n < byte_size(a), do: :binary.at(a, n), else: ?a
    if n < byte_size(b) and digit == :binary.at(b, n), do: shared_prefix(a, b, n + 1), else: n
  end

  defp tail(s, n) when byte_size(s) <= n, do: ""
  defp tail(s, n), do: binary_part(s, n, byte_size(s) - n)

  # Keys for `count` threads, spread across the key space so later moves find room.
  defp spread_keys(count) do
    width = Stream.iterate(2, &(&1 + 1)) |> Enum.find(&(Integer.pow(26, &1) > (count + 1) * 2))
    step = Integer.pow(26, width) / (count + 1)

    for i <- 1..count do
      value = round(step * i)
      value = if rem(value, 26) == 0, do: value + 1, else: value
      digits = Integer.digits(value, 26)
      padded = List.duplicate(0, width - length(digits)) ++ digits
      for digit <- padded, into: "", do: <<?a + digit>>
    end
  end

  # --- snooze.feature --------------------------------------------------------------

  # `DEFAULT_SNOOZE_OPTIONS` in packages/contracts: what a document without the key offers.
  @default_snooze_options [
    %{"kind" => "after", "minutes" => 60},
    %{"kind" => "after", "minutes" => 180},
    %{"kind" => "at", "day" => "today", "time" => "18:00"},
    %{"kind" => "at", "day" => "tomorrow", "time" => "09:00"},
    %{"kind" => "at", "day" => "monday", "time" => "09:00"}
  ]

  step "the local time is Wednesday {int}:{int}", %{args: [hour, minute]} = context do
    today = Date.utc_today()
    ahead = Integer.mod(3 - Date.day_of_week(today), 7)
    date = Date.add(today, if(ahead == 0, do: 7, else: ahead))
    context = World.watch_shell(context, "phone")
    Map.put(context, :local_now, NaiveDateTime.new!(date, Time.new!(hour, minute, 0)))
  end

  # The options are written from one client and read from another ("phone"), as each
  # device's Settings and snooze menus do. Clients resolve them to wake times, soonest
  # first; the steps resolve them the same way from the scenario's local time.
  step ~r/^the user sets the snooze options to (?<options>.+)$/, %{args: [options]} = context do
    options =
      ~r/"([^"]+)"/
      |> Regex.scan(options, capture: :all_but_first)
      |> Enum.map(fn [text] -> snooze_option(text) end)

    context
    |> write_snooze_options(&Map.put(&1, "snoozeOptions", options))
    |> Map.put(:snooze_options_set, options)
  end

  step ~r/^the user opens the snooze choices for "[^"]+" on any device$/, context do
    {%{"settings" => settings}, context} =
      World.call!(context, "hal-c2.readSettings", %{}, "phone")

    Map.put(context, :snooze_choices, snooze_choices(context, settings))
  end

  step "the choices offered are exactly those three, soonest first", context do
    set = context.snooze_options_set
    assert length(set) == 3
    assert Enum.sort(context.snooze_choices) == Enum.sort(set)
    wakes = Enum.map(context.snooze_choices, &snooze_wake(context, &1))
    assert wakes == Enum.sort(wakes, DateTime)
    context
  end

  step "the user resets the snooze options", context do
    write_snooze_options(context, &Map.delete(&1, "snoozeOptions"))
  end

  step "the five default choices are offered again", context do
    {%{"settings" => settings}, context} =
      World.call!(context, "hal-c2.readSettings", %{}, "phone")

    refute Map.has_key?(settings, "snoozeOptions")
    choices = snooze_choices(context, settings)
    assert length(choices) == 5
    assert Enum.sort(choices) == Enum.sort(@default_snooze_options)
    context
  end

  step ~r/^the only snooze option is "(?<option>[^"]+)"$/, %{args: [option]} = context do
    write_snooze_options(context, &Map.put(&1, "snoozeOptions", [snooze_option(option)]))
  end

  # A client removing the last option writes the list without it; the MC refuses the write.
  step ~r/^the user removes the snooze option "(?<option>[^"]+)"$/, %{args: [option]} = context do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    rest = Enum.reject(settings["snoozeOptions"], &(&1 == snooze_option(option)))
    settings = Map.put(settings, "snoozeOptions", rest)

    {reply, context} =
      World.call(context, "hal-c2.writeSettings", %{"settings" => settings, "version" => version})

    Map.put(context, :snooze_options_reply, reply)
  end

  step "the user is told at least one snooze option must be kept", context do
    assert {:error, error, _} = context.snooze_options_reply
    assert inspect(error) =~ "At least one snooze option must be kept"
    context
  end

  step ~r/^"(?<option>[^"]+)" is still the only snooze option$/, %{args: [option]} = context do
    {%{"settings" => settings}, context} =
      World.call!(context, "hal-c2.readSettings")

    assert settings["snoozeOptions"] == [snooze_option(option)]
    context
  end

  step "{string} is snoozed until Wednesday {int}:{int}",
       %{args: [thread, hour, minute]} = context do
    until =
      World.local_time(context, "Wednesday #{hour}:#{String.pad_leading("#{minute}", 2, "0")}")

    assert World.row(context, thread)["snoozedUntil"] == until
    assert World.thread(context, thread)["snoozedAt"] != nil
    context
  end

  step "every connected client lists it as snoozed", context do
    until = context.snoozed_until

    {_, context} =
      World.await_shell_row(context, "phone", "Refactor cart", &(&1["snoozedUntil"] == until))

    assert World.fresh_shell(context)[World.thread_id(context, "Refactor cart")]["snoozedUntil"] ==
             until

    context
  end

  step "{string} is snoozed until tomorrow", %{args: [thread]} = context do
    until = World.local_time(context, "tomorrow")
    id = World.thread_id(context, thread)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.snooze",
        "threadId" => id,
        "snoozedUntil" => until
      })

    World.await_row(id, &(&1["snoozedUntil"] == until))
    context
  end

  # An automatic wake the thread has queued: the message the MC sent for the agent, and the
  # queued run that carries it.
  step ~r/^"(?<thread>[^"]+)" has (?<wake>a notification wake|the completion of a task it delegated) queued$/,
       %{args: [thread, wake]} = context do
    extra =
      if wake == "a notification wake",
        do: %{"notification" => %{"source" => "provider", "outcome" => "completed"}},
        else: %{"delegatedCompletion" => %{"taskId" => "task-1"}}

    message_id = "msg-wake-#{System.unique_integer([:positive])}"

    context
    |> World.add_message(
      thread,
      "user",
      "The task finished",
      nil,
      Map.put(extra, "id", message_id)
    )
    |> World.add_run(thread, "queued", nil, %{"userMessageId" => message_id, "startedAt" => nil})
    |> Map.put(:wake_message, message_id)
  end

  # The wake sends its message and the run it started, after the snooze, ends.
  step ~r/^(?<wake>a background task finishing|a monitor the agent set|a pull request watch|the completion of a task it delegated) sends "(?<thread>[^"]+)" a message and its run finishes$/,
       %{args: [wake, thread]} = context do
    extra =
      if wake == "the completion of a task it delegated",
        do: %{"delegatedCompletion" => %{"taskId" => "task-1"}},
        else: %{"notification" => %{"source" => "provider", "outcome" => "completed"}}

    message_id = "msg-wake-#{System.unique_integer([:positive])}"
    at = World.iso_from_now(1_000)

    context
    |> World.add_message(
      thread,
      "user",
      "The task finished",
      nil,
      Map.put(extra, "id", message_id)
    )
    |> World.add_run(thread, "completed", at, %{"userMessageId" => message_id})
  end

  step ~r/^"(?<thread>[^"]+)" stays snoozed until tomorrow$/, %{args: [thread]} = context do
    row = World.row(context, thread)
    assert row["snoozedUntil"] == World.local_time(context, "tomorrow")
    assert Settlement.blocker(row, System.os_time(:millisecond)) == "snoozed"
    context
  end

  step "the user snoozes {string} until tomorrow", %{args: [thread]} = context do
    until = World.local_time(context, "tomorrow")
    id = World.thread_id(context, thread)

    {reply, context} =
      World.dispatch(context, %{
        "type" => "thread.snooze",
        "threadId" => id,
        "snoozedUntil" => until
      })

    if match?({:ok, _}, reply), do: World.await_row(id, &(&1["snoozedUntil"] == until))
    Map.put(context, :reply, reply)
  end

  step "the wake stays queued", context do
    runs = World.runs(context, "Refactor cart")

    assert Enum.any?(
             runs,
             &(&1["userMessageId"] == context.wake_message and &1["status"] == "queued")
           )

    context
  end

  # A run that began after the snooze and finishes: its work ending is not news.
  step "a run that started after the snooze finishes", context do
    context
    |> World.add_run("Refactor cart", "completed", World.iso_from_now(1_000))
    |> then(fn context ->
      World.await_row(
        World.thread_id(context, "Refactor cart"),
        &(&1["latestRunCompletedAt"] != nil)
      )

      context
    end)
  end

  # The agent stops for the user: a pending approval or question on the thread.
  step ~r/^the agent asks (?<what>for an approval|the user a question)$/,
       %{args: [what]} = context do
    kind = if what == "for an approval", do: "command_execution_approval", else: "user_input"
    request(context, "Refactor cart", kind)
  end

  # A run that began after the snooze and failed: news for the user.
  step "a run that started after the snooze fails", context do
    context
    |> World.add_run("Refactor cart", "failed", World.iso_from_now(1_000))
    |> await_failed("Refactor cart")
  end

  # Back among the active threads: not settled, archived or still parked by its snooze,
  # as settlement and the MCP thread list both read it (`Settlement.snoozed?/2`).
  step ~r/^"(?<thread>[^"]+)" returns to the active threads$/, %{args: [thread]} = context do
    row = World.row(context, thread)
    assert row["settledOverride"] != "settled" and row["archivedAt"] == nil
    refute Settlement.snoozed?(row, System.os_time(:millisecond))
    assert Settlement.blocker(row, System.os_time(:millisecond)) != "snoozed"
    assert HalC2.Mcp.Tools.list_item(row)["snoozed"] == false
    context
  end

  # The MC marks no wake: a thread is woke when its snooze is still on record and
  # nothing parks it any more, the early wake leaving the snooze fields be.
  step "it is marked as woke", context do
    row = World.row(context, "Refactor cart")
    assert row["snoozedUntil"] != nil and row["snoozedAt"] != nil
    refute Settlement.snoozed?(row, System.os_time(:millisecond))
    context
  end

  # A run that began before the snooze ends after it: the earlier run's failure.
  step "a run that started before the snooze reports a failure", context do
    snoozed_at = World.thread(context, "Refactor cart")["snoozedAt"]
    before = DateTime.add(DateTime.from_iso8601(snoozed_at) |> elem(1), -60, :second)
    started = DateTime.to_iso8601(before)

    context
    |> World.add_run("Refactor cart", "failed", started, %{"completedAt" => World.iso_from_now(0)})
    |> await_failed("Refactor cart")
  end

  step ~r/^"(?<thread>[^"]+)" stays snoozed$/, %{args: [thread]} = context do
    row = World.row(context, thread)
    assert row["snoozedUntil"] != nil
    assert Settlement.blocker(row, System.os_time(:millisecond)) == "snoozed"
    context
  end

  # The MC marks no wake; a thread is woke when settlement finds it awake, so not woke is
  # the snooze left in force and settlement still seeing it parked.
  step "it is not marked as woke", context do
    row = World.row(context, "Refactor cart")
    assert row["snoozedUntil"] != nil and row["snoozedAt"] != nil
    assert Settlement.blocker(row, System.os_time(:millisecond)) == "snoozed"
    context
  end

  step "the MC syncs the state of its pull request", context do
    context =
      snooze_command(context, "thread.pull-request.link", pr_key(), %{"source" => "manual"})

    snooze_command(context, "thread.pull-request-link.sync", pr_key(), %{
      "snapshot" => %{"state" => "merged", "title" => "PR", "syncedAt" => World.iso_from_now(0)},
      "stack" => nil
    })
  end

  step "a pull request is linked to it", context do
    snooze_command(context, "thread.pull-request.link", pr_key(), %{"source" => "manual"})
  end

  step "the user renames it", context do
    snooze_command(context, "thread.metadata.update", %{"title" => "Refactor the cart"})
  end

  step "the user reorders the threads", context do
    snooze_command(context, "thread.active.reorder", %{"orderKey" => "a0"})
  end

  defp pr_key,
    do: %{
      "host" => "github.com",
      "repository" => "acme/app",
      "number" => 7,
      "url" => "https://github.com/acme/app/pull/7"
    }

  defp snooze_command(context, type, fields, more \\ %{}) do
    id = World.thread_id(context, "Refactor cart")

    context =
      World.command(
        context,
        Map.merge(%{"type" => type, "threadId" => id}, Map.merge(fields, more))
      )

    assert {:ok, _} = context.reply
    :ok = HalC2.Streams.flush_shell(id)
    context
  end

  defp await_failed(context, thread) do
    World.await_row(World.thread_id(context, thread), &(&1["status"] == "failed"))
    context
  end

  # The fake Codex asks a question and its turn waits for the answer.
  step "{string} is waiting for an answer to a question", %{args: [thread]} = context do
    waiting_for_question(context, thread)
  end

  step "{string} was snoozed while waiting for an answer to a question",
       %{args: [thread]} = context do
    context
    |> waiting_for_question(thread)
    |> snooze_until_tomorrow(thread)
    |> tap(&assert_parked(&1, thread))
  end

  # Parked by its snooze: the question it was snoozed over does not wake it.
  step "the question can still be answered from the thread", context do
    assert_parked(context, "Refactor cart")
    context = World.answer_questions(context, "Refactor cart", "Red")
    assert {:ok, _} = context.reply

    World.await_row(
      World.thread_id(context, "Refactor cart"),
      &(&1["pendingRuntimeRequest"] == nil)
    )

    context
  end

  # A question asked after the snooze, beside the one it was snoozed over.
  step "the agent asks a newer question", context do
    snoozed_at = JS.epoch_ms(World.thread(context, "Refactor cart")["snoozedAt"])
    id = "request-#{System.unique_integer([:positive])}"

    World.put_entity(context, "Refactor cart", "runtime-request", id, %{
      "s" => %{
        "id" => id,
        "threadId" => World.thread_id(context, "Refactor cart"),
        "status" => "pending",
        "kind" => "user_input",
        "createdAt" => JS.iso(snoozed_at + 1)
      }
    })
  end

  step "the user answers the question", context do
    context = World.answer_questions(context, "Refactor cart", "Red")
    assert {:ok, _} = context.reply
    context
  end

  step "the user wakes the thread", context do
    id = World.thread_id(context, "Refactor cart")
    {reply, context} = World.dispatch(context, %{"type" => "thread.unsnooze", "threadId" => id})
    assert {:ok, _} = reply
    context
  end

  step ~r/^"(?<thread>[^"]+)" is no longer snoozed$/, %{args: [thread]} = context do
    World.await_row(
      World.thread_id(context, thread),
      &(not Settlement.snoozed?(&1, System.os_time(:millisecond)))
    )

    context
  end

  # Snoozed, then woken by a run that began and failed after the snooze; the snooze
  # stays on record, as an early wake leaves it.
  step "{string} was snoozed until tomorrow 09:00 and woke early because its run failed",
       %{args: [thread]} = context do
    until = World.local_time(context, "tomorrow 09:00")
    id = World.thread_id(context, thread)

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.snooze",
        "threadId" => id,
        "snoozedUntil" => until
      })

    context
    |> World.patch_thread(thread, %{"snoozedAt" => World.iso_from_now(-120_000)})
    |> World.add_run(thread, "failed", World.iso_from_now(-60_000), %{
      "completedAt" => World.iso_from_now(-30_000)
    })
    |> await_failed(thread)
    |> tap(&refute(Settlement.snoozed?(World.row(&1, thread), now())))
  end

  # The row as the snooze left it: flushing the stream's debounced row is its receipt,
  # where an await could match a row the first snooze left in the mailbox.
  step "{string} is snoozed until tomorrow 09:00", %{args: [thread]} = context do
    assert {:ok, _} = context.reply
    :ok = HalC2.Streams.flush_shell(World.thread_id(context, thread))
    row = World.row(context, thread)
    assert Settlement.snoozed?(row, now())
    assert row["snoozedUntil"] == World.local_time(context, "tomorrow 09:00")
    context
  end

  step "it is no longer among the active threads", context do
    row = World.row(context, "Refactor cart")
    assert Settlement.snoozed?(row, now())
    assert HalC2.Mcp.Tools.list_item(row)["snoozed"] == true
    context
  end

  # Send now on a message queued behind the running turn steers it in; the fake Codex
  # answers the steer and ends its turn, and the queued run it came from is cancelled.
  step "the user steered a running turn with a queued message", context do
    # A thread of its own: the Background's has no provider for a turn to run on.
    title = "Steered cart"
    context = World.working_thread(context, title)
    {{:ok, _}, context} = World.send_message(context, title, "one more thing")
    assert [{"one more thing", queued}] = World.queued(context, title)
    [running] = Enum.filter(World.runs(context, title), &(&1["status"] == "running"))

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "queued-message.promote-to-steer",
        "threadId" => World.thread_id(context, title),
        "queuedRunId" => queued["id"],
        "targetRunId" => running["id"]
      })

    Map.put(context, :turn_thread, title)
  end

  # No two-minute wait for a run to take the steered message: the snooze is offered
  # (`Settlement.queued_turn_start?/2`, which the clients mirror) and accepted.
  step "the user can snooze the thread immediately", context do
    id = World.thread_id(context, context.turn_thread)
    row = World.await_row(id, &(&1["activeRunId"] == nil and &1["activityRunStatus"] == nil))
    refute Settlement.queued_turn_start?(row, now())

    {reply, context} =
      World.dispatch(context, %{
        "type" => "thread.snooze",
        "threadId" => id,
        "snoozedUntil" => World.local_time(context, "tomorrow")
      })

    assert {:ok, _} = reply
    context
  end

  defp waiting_for_question(context, thread) do
    context = context |> World.providers() |> World.dispatch_message(thread, "ask me something")
    assert {:ok, _} = context.reply

    World.await_row(
      World.thread_id(context, thread),
      &match?(%{"kind" => "user_input"}, &1["pendingRuntimeRequest"])
    )

    context
  end

  defp snooze_until_tomorrow(context, thread) do
    until = World.local_time(context, "tomorrow")
    id = World.thread_id(context, thread)

    {reply, context} =
      World.dispatch(context, %{
        "type" => "thread.snooze",
        "threadId" => id,
        "snoozedUntil" => until
      })

    assert {:ok, _} = reply
    World.await_row(id, &(&1["snoozedUntil"] == until))
    Map.put(context, :reply, reply)
  end

  defp assert_parked(context, thread) do
    row = World.await_row(World.thread_id(context, thread), &(&1["snoozedUntil"] != nil))
    assert Settlement.snoozed?(row, now()), "#{thread} is not parked by its snooze"
  end

  defp now, do: System.os_time(:millisecond)

  # --- unread-and-status.feature ---------------------------------------------------

  # The shell sits at its prompt after forking a subshell that waits, as a prompt theme's
  # helper does: a child in the shell's own process group (job control is off for it).
  step "{string} has one terminal waiting at an idle prompt", %{args: [thread]} = context do
    {context, fifo} = open_terminal(context, thread)
    {_, context} = Terminal.run(context, "default", "set +m; { (read _ < #{fifo}) & }")
    Map.put(context, :idle_thread, World.thread_id(context, thread))
  end

  # A command of the user's that is a copy of the shell: the shell run through itself.
  step "{string} has one terminal running a script through its own shell",
       %{args: [thread]} = context do
    {context, fifo} = open_terminal(context, thread)
    n = System.unique_integer([:positive])

    context =
      Terminal.write(context, "default", "sh -c 'echo started''_#{n}; read _ < #{fifo}'\n")

    {_, _, context} = Terminal.await_output(context, "default", "started_#{n}")
    Map.put(context, :idle_thread, World.thread_id(context, thread))
  end

  defp open_terminal(context, thread) do
    id = World.thread_id(context, thread)
    {_, context} = Terminal.open!(context, %{"threadId" => id, "terminalId" => "term-1"})
    {_, context} = Terminal.attach!(context, "default", Map.delete(context.terminal, "cwd"))
    fifo = Terminal.folder(context, "/prompt-helper")
    File.mkdir_p!(Path.dirname(fifo))
    {_, 0} = System.cmd("mkfifo", [fifo])
    {context, fifo}
  end

  step "{string} is not shown as busy", context do
    assert %{"hasRunningSubprocess" => false} = terminal_after_look(context)
    context
  end

  step "{string} is shown as busy", context do
    assert %{"hasRunningSubprocess" => true} = terminal_after_look(context)
    context
  end

  # The hub looks at the shell's children when asked; its answer is the receipt that it did.
  defp terminal_after_look(context) do
    :ok = HalC2.Terminal.Hub.refresh()
    # The terminal tells the hub of what it found after the hub told it.
    [{session, _}] = Registry.lookup(HalC2.Terminal.Registry, {context.idle_thread, "term-1"})
    _ = :sys.get_state(session)
    Enum.find(HalC2.Terminal.Hub.summaries(), &(&1["threadId"] == context.idle_thread))
  end

  # Read once before, then a turn finished after that visit.
  step "{string} finished work the user has not seen", %{args: [thread]} = context do
    context = visit(context, thread, World.iso_from_now(-60_000), "default")
    context = World.add_run(context, thread, "completed")
    assert unread?(World.row(context, thread))
    World.watch_shell(context, "phone")
  end

  step "the user opens {string} on the desktop", %{args: [thread]} = context do
    visit(context, thread, World.iso_from_now(0), "desktop")
  end

  step "{string} is read on the phone too", %{args: [thread]} = context do
    completed = context |> World.runs(thread) |> List.last() |> Map.fetch!("completedAt")

    {_, context} =
      World.await_shell_row(
        context,
        "phone",
        thread,
        &(&1["lastVisitedAt"] != nil and &1["lastVisitedAt"] >= completed)
      )

    context
  end

  step "{string} was visited at {int}:{int} on the desktop",
       %{args: [thread, hour, minute]} = context do
    visit(context, thread, clock(hour, minute), "desktop")
  end

  step "the phone reports a visit at {int}:{int}", %{args: [hour, minute]} = context do
    visit(context, "Build search", clock(hour, minute), "phone")
  end

  step "{string} stays read as of {int}:{int}", %{args: [thread, hour, minute]} = context do
    assert World.row(context, thread)["lastVisitedAt"] == clock(hour, minute)

    assert World.fresh_shell(context)[World.thread_id(context, thread)]["lastVisitedAt"] ==
             clock(hour, minute)

    context
  end

  # A turn finished, and the user has seen it since.
  step "{string} is read", %{args: [thread]} = context do
    context = World.add_run(context, thread, "completed", World.iso_from_now(-60_000))
    context = visit(context, thread, World.iso_from_now(0), "default")
    context |> World.watch_shell("desktop") |> World.watch_shell("phone")
  end

  step "{string} is unread on every device", %{args: [thread]} = context do
    Enum.reduce(["desktop", "phone"], context, fn device, context ->
      {_, context} = World.await_shell_row(context, device, thread, &unread?/1)
      context
    end)
  end

  # A thread nobody opened: its rows carry no read watermark yet.
  step "a thread was started in the background and the user has not opened it", context do
    assert World.row(context, "Build search")["lastVisitedAt"] == nil
    World.watch_shell(context, "phone")
  end

  step "its agent finishes", context do
    Map.put(context, :finished_run, World.finish_turn(context, "Build search", "Hello"))
  end

  step "the thread is unread", context do
    completed = context.finished_run["completedAt"]

    {_, context} =
      World.await_shell_row(
        context,
        "phone",
        "Build search",
        &(unread?(&1) and &1["latestRunCompletedAt"] == completed)
      )

    context
  end

  step "opening it marks it read", context do
    context = visit(context, "Build search", World.iso_from_now(0), "default")
    {_, context} = World.await_shell_row(context, "phone", "Build search", &(not unread?(&1)))
    context
  end

  # The import brings its runs as they were, with no visit of the user's.
  step "a thread was imported with its finished history and nobody has opened it", context do
    World.add_run(context, "Build search", "completed", World.iso_from_now(-60_000))
  end

  step "a client lists the environment's threads", context do
    Map.put(
      context,
      :listed,
      World.fresh_shell(context)[World.thread_id(context, "Build search")]
    )
  end

  step "the thread is not unread", context do
    assert context.listed["latestRunCompletedAt"] != nil
    refute unread?(context.listed)
    context
  end

  # Dismissing Woke records a visit at the wake time; the snooze that ran out stays on the
  # thread, which is what shows Woke until then.
  step "{string} was snoozed, woke, and the user dismissed Woke", %{args: [thread]} = context do
    woke = World.iso_from_now(-60_000)
    context = World.add_run(context, thread, "completed", World.iso_from_now(-600_000))

    World.patch_thread(context, thread, %{
      "snoozedAt" => World.iso_from_now(-300_000),
      "snoozedUntil" => woke
    })

    context = visit(context, thread, woke, "default")
    context |> World.watch_shell("desktop") |> World.watch_shell("phone")
  end

  step "the user marks {string} unread", %{args: [thread]} = context do
    id = World.thread_id(context, thread)

    {{:ok, _}, context} =
      World.dispatch(context, %{"type" => "thread.mark-unread", "threadId" => id}, "desktop")

    context
  end

  step "it does not show Woke again until it is snoozed and wakes once more", context do
    row = World.fresh_shell(context)[World.thread_id(context, "Build search")]
    assert row["snoozedUntil"] == nil and row["snoozedAt"] == nil
    assert unread?(row)
    context
  end

  # The read rule the clients apply to a row: its latest run ended after the last visit.
  defp unread?(row),
    do:
      is_binary(row["lastVisitedAt"]) and is_binary(row["latestRunCompletedAt"]) and
        row["lastVisitedAt"] < row["latestRunCompletedAt"]

  defp visit(context, thread, at, device) do
    id = World.thread_id(context, thread)

    {{:ok, _}, context} =
      World.dispatch(
        context,
        %{"type" => "thread.visit", "threadId" => id, "visitedAt" => at},
        device
      )

    World.await_row(id, &(&1["lastVisitedAt"] != nil and &1["lastVisitedAt"] >= at))
    context
  end

  # The run sits in a `delegate_task` call in wait mode beside its task's own item, as
  # `HalC2.Orchestration.Delegation` records them; the row's status words are the
  # desktop's (`HalC2.Push.Alerts`, mirroring `sidebar::status`).
  step "the agent of {string} is waiting on a task it delegated and doing nothing else",
       %{args: [thread]} = context do
    run = "run-#{System.unique_integer([:positive])}"

    context
    |> World.add_run(thread, "running", nil, %{"id" => run})
    |> put_item(thread, run, "turn-item:subagent:task-1", %{"type" => "subagent"})
    |> put_item(thread, run, "call-delegate", %{
      "type" => "dynamic_tool",
      "toolName" => "mcp__hal-c2__delegate_task",
      "input" => %{"mode" => "wait", "title" => "Review the index"}
    })
    |> Map.merge(%{status_thread: thread, status_run: run})
  end

  step "{string} has an agent working that asked a question it does not wait on",
       %{args: [thread]} = context do
    run = "run-#{System.unique_integer([:positive])}"
    context = World.add_run(context, thread, "running", nil, %{"id" => run})

    context
    |> put_item(thread, run, "call-search", %{"type" => "command_execution"})
    |> ask(thread, run, "request-async", "user_input")
    |> Map.merge(%{status_thread: thread, status_run: run})
  end

  step "the user looks at the thread list", context do
    :ok = HalC2.Streams.flush_shell(World.thread_id(context, context.status_thread))
    context
  end

  # Done is a finished turn the user has not seen, with no snooze left to show Woke for, on
  # every device. Any other word is the status the MC publishes for the row.
  step "the row for {string} reads {string}", %{args: [thread, word]} = context do
    if word == "Done" do
      Enum.reduce(["desktop", "phone"], context, fn device, context ->
        {_, context} =
          World.await_shell_row(
            context,
            device,
            thread,
            &(unread?(&1) and &1["snoozedUntil"] == nil)
          )

        context
      end)
    else
      assert sidebar_status(context, thread) == status_of(word)
      context
    end
  end

  step "it reads {string} again once the task ends and the turn carries on",
       %{args: [word]} = context do
    %{status_thread: thread, status_run: run} = context

    context =
      context
      |> put_item(thread, run, "call-delegate", %{"status" => "completed"})
      |> put_item(thread, run, "call-build", %{"type" => "command_execution"})

    assert sidebar_status(context, thread) == status_of(word)
    # The turn waits on the task once more for what follows.
    context
    |> put_item(thread, run, "call-build", %{"status" => "completed"})
    |> put_item(thread, run, "call-wait", %{
      "type" => "dynamic_tool",
      "toolName" => "hal-c2.hal_c2_thread_wait",
      "input" => %{"threadIds" => ["child"]}
    })
  end

  step "an approval or a question still wins over Waiting", context do
    %{status_thread: thread, status_run: run} = context
    assert sidebar_status(context, thread) == "waiting"
    context = ask(context, thread, run, "request-approval", "approval")
    assert sidebar_status(context, thread) == "approval"

    context =
      context
      |> World.put_entity(thread, "runtime-request", "request-approval", %{
        "s" => %{"status" => "resolved", "resolvedAt" => World.iso_from_now(0)}
      })
      |> ask(thread, run, "request-question", "user_input")

    assert sidebar_status(context, thread) == "input"
    context
  end

  step "{string} is shown as waiting for an answer", %{args: [thread]} = context do
    assert %{"kind" => "user_input"} = World.row(context, thread)["pendingRuntimeRequest"]
    assert sidebar_status(context, thread) == "input"
    context
  end

  # The Working section lists the rows whose status is working or waiting.
  step "it is not in the Working section", context do
    refute sidebar_status(context, context.status_thread) in ~w(working waiting)
    context
  end

  defp put_item(context, thread, run, id, fields) do
    item = Map.merge(%{"id" => id, "runId" => run, "status" => "running"}, fields)
    World.put_entity(context, thread, "turn-item", id, %{"s" => item})
  end

  defp ask(context, thread, run, id, kind) do
    World.put_entity(context, thread, "runtime-request", id, %{
      "s" => %{
        "id" => id,
        "nodeId" => "node:#{id}",
        "runId" => run,
        "kind" => kind,
        "status" => "pending",
        # A question the agent does not wait on is answered by a message.
        "responseCapability" => if(kind == "user_input", do: %{"type" => "message"}),
        "createdAt" => World.iso_from_now(0),
        "resolvedAt" => nil
      }
    })
  end

  defp sidebar_status(context, thread),
    do: HalC2.Push.Alerts.thread("env", World.row(context, thread), "shop").status

  # The row's word as the status the MC publishes: "Waiting" is "waiting". Any word maps the
  # same way, so a status the MC does not publish fails the assertion rather than this match.
  defp status_of(word), do: String.downcase(word)

  # --- a released session's background work (#3504) -----------------------------------

  @released "Survey"

  # The fake Claude's "in the background" turn ends with a background subagent and a
  # background command still running in the session; the subagent holds the thread
  # Waiting.
  step "a Claude thread ended its turn with background work running in its session",
       context do
    # Each session's work is its own, as Claude Code's tool ids are.
    World.put_os_env("FAKE_CLAUDE_PROCESS_IDS", "1")

    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@released, "claudeAgent", "survey in the background")

    World.await_runs(context, @released, ["completed"])
    id = World.thread_id(context, @released)
    row = World.await_row(id, &(length(&1["runningBackgroundTasks"] || []) == 2))
    assert [_subagent] = row["pendingBackgroundTasks"]
    Map.put(context, :thread, @released)
  end

  # A thread a previous server's import brought in: its source's Claude session listed
  # a background subagent and a background command on its provider thread
  # (`pendingBackgroundTasks`), work no runtime here owns. The subagent holds the
  # thread Waiting.
  step "a previous server's Claude thread ended its turn with background work running in its session",
       context do
    World.put_os_env("FAKE_CLAUDE_PROCESS_IDS", "1")
    context = World.fake_providers(context)
    id = "v2-#{String.downcase(@released)}"
    at = "2026-09-01T10:00:00.000Z"

    thread =
      v2_thread(id, @released)
      |> Map.delete("projectId")
      |> Map.merge(%{
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "sonnet"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    roster = [
      %{"taskId" => "src-agent-1", "taskType" => "local_agent", "description" => "Survey"},
      %{"taskId" => "src-bash-1", "taskType" => "local_bash", "description" => "npm run dev"}
    ]

    events = [
      {"thread", id, "thread.created", at, thread},
      {"thread", id, "provider-thread.updated", at,
       %{
         "id" => "pt-v2",
         "appThreadId" => id,
         "providerInstanceId" => "claudeAgent",
         "driver" => "claudeAgent",
         "status" => "idle",
         "nativeThreadRef" => %{"driver" => "claudeAgent", "nativeId" => "src-session"},
         "lastRunOrdinal" => 1,
         "pendingBackgroundTasks" => roster
       }},
      {"thread", id, "run.updated", at,
       %{
         "id" => "run-v2",
         "threadId" => id,
         "ordinal" => 1,
         "status" => "completed",
         "providerInstanceId" => "claudeAgent",
         "providerThreadId" => "pt-v2"
       }}
    ]

    {log, _} = v2_log(context, events, [@released]).v2_log
    assert {:ok, %{streams: 1}} = HalC2.Import.V2.run(log, HalC2.Store)
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    context = context |> put_in([:threads, @released], id) |> Map.put(:thread, @released)

    row = World.await_row(id, &(length(&1["runningBackgroundTasks"] || []) == 2))
    assert [%{"taskId" => "src-agent-1"}] = row["pendingBackgroundTasks"]
    context
  end

  step "the thread is archived", context do
    id = World.thread_id(context, context.thread)
    {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => id})
    context
  end

  # The runtime goes without its terminate/2, as a killed one does, so nothing it ran
  # ended its work; then the user settles or archives the thread.
  step "the thread is settled after its process died", context do
    id = kill_claude_runtime(context)
    {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => id})
    World.await_row(id, &(&1["settledOverride"] == "settled"))
    context
  end

  step "the thread is archived after its process died", context do
    id = kill_claude_runtime(context)
    {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => id})
    context
  end

  defp kill_claude_runtime(context) do
    id = World.thread_id(context, context.thread)
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, id)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}, 5_000
    id
  end

  # A session idle past its pin (work left running keeps it for `session_max_pin_ms`).
  step "the thread is released after its session idled", context do
    World.put_app_env(:session_idle_ms, 0)
    World.put_app_env(:session_max_pin_ms, 0)
    assert World.thread_id(context, context.thread) in HalC2.Orchestration.IdleSessions.check()
    context
  end

  step "the background work the session took with it is no longer listed", context do
    id = World.thread_id(context, context.thread)
    row = World.await_row(id, &((&1["runningBackgroundTasks"] || []) == []))
    assert row["pendingBackgroundTasks"] == []

    # Its items read as ended in the thread, not as still running.
    state = World.stream(context, context.thread)

    for item <- HalC2.StreamState.list(state, "turn-item"),
        item["type"] in ["subagent", "command_execution"],
        do: refute(item["status"] in ["pending", "running", "waiting"], inspect(item))

    context
  end

  step "the thread does not read Waiting or offer Stop", context do
    {_kind, row} = HalC2.Shell.row(node(), World.thread_id(context, context.thread))
    assert row["activityRunStatus"] == nil
    assert row["pendingBackgroundTasks"] == []
    assert row["runningBackgroundTasks"] == []
    context
  end

  # The thread's next turn runs in a new session, which leaves work of its own running. An
  # archived thread is brought back first: in the archive that session stops with its turn
  # (threads.feature "The turn running in an archived thread finishes and its session then
  # stops").
  step "work a replacement session reported in the meantime stays listed", context do
    id = World.thread_id(context, context.thread)

    if World.await_row(id, & &1)["archivedAt"] do
      {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "thread.unarchive", "threadId" => id})
      World.await_row(id, &(&1["archivedAt"] == nil))
    end

    context = World.post_message(context, context.thread, "survey in the background again")
    World.await_runs(context, context.thread, ["completed", "completed"])
    row = World.await_row(id, &(length(&1["runningBackgroundTasks"] || []) == 2))
    assert [_subagent] = row["pendingBackgroundTasks"]

    # What is listed is the new session's; the released session's stays ended.
    state = World.stream(context, context.thread)
    [first, second] = state |> HalC2.StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

    by_run =
      state
      |> HalC2.StreamState.list("turn-item")
      |> Enum.filter(&(&1["type"] in ["subagent", "command_execution"]))
      |> Enum.group_by(& &1["runId"], & &1["status"])

    assert Enum.sort(by_run[second["id"]]) == ["running", "running"]
    refute Enum.any?(by_run[first["id"]] || [], &(&1 in ["pending", "running", "waiting"]))
    context
  end

  # Today at a wall-clock time, as the ISO text a client sends.
  defp clock(hour, minute),
    do:
      Date.utc_today()
      |> NaiveDateTime.new!(Time.new!(hour, minute, 0))
      |> DateTime.from_naive!("Etc/UTC")
      |> Map.put(:microsecond, {0, 3})
      |> DateTime.to_iso8601()

  # --- archive-delete.feature ------------------------------------------------------

  # Its record says it failed, while the runtime and the credential its agent got live on.
  step "thread {string} has a provider session that failed but still holds a running provider",
       %{args: [thread]} = context do
    context =
      context
      |> World.providers()
      |> World.named_thread(thread)
      |> World.dispatch_message(thread, "Hi")

    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_latest_run(context, thread, "completed")
    id = World.thread_id(context, thread)
    World.await_row(id, &(&1["activeRunId"] == nil))
    {runtime, _} = World.codex_runtime(context, thread)
    credential = HalC2.Mcp.server(id, "codex").authorization
    refute lists_threads(credential)["isError"]
    [%{"id" => session}] = World.entities(context, thread, "provider-session")
    failed = %{"status" => "error", "lastError" => "The provider failed."}
    context = World.put_entity(context, thread, "provider-session", session, %{"s" => failed})
    assert Process.alive?(runtime)
    Map.put(context, :failed_session, %{runtime: runtime, credential: credential})
  end

  step "the project of {string} is removed and its threads are deleted",
       %{args: [thread]} = context do
    {reply, context} =
      World.call(context, "projects.mutate", %{
        "type" => "project.delete",
        "projectId" => World.project(context).id,
        "commandId" => "remove-project",
        "force" => true
      })

    assert {:ok, _} = reply
    World.await_row(World.thread_id(context, thread), &(&1["deletedAt"] != nil))
    context
  end

  step "the session of {string} is let go and its MCP credentials no longer work",
       %{args: [thread]} = context do
    %{runtime: runtime, credential: credential} = context.failed_session

    assert [%{"status" => "stopped", "lastError" => "The provider failed."}] =
             World.entities(context, thread, "provider-session")

    refute Process.alive?(runtime)
    assert Registry.lookup(HalC2.Codex.Registry, World.thread_id(context, thread)) == []
    assert %{"isError" => true, "content" => [%{"text" => refusal}]} = lists_threads(credential)
    assert refusal =~ "thread_not_found"
    context
  end

  # What an agent holding `credential` gets when it lists threads.
  defp lists_threads(credential) do
    request = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => "hal_c2_thread_list", "arguments" => %{}}
    }

    assert {200, %{"result" => result}} = HalC2.Mcp.handle(credential, JSON.encode!(request))
    result
  end

  # Queued behind a turn the user stopped: a running thread is not archived
  # (thread-organization.feature).
  step "{string} has a queued turn", %{args: [thread]} = context do
    context = World.held_queue(context, thread, ["Queued follow-up"])
    [run] = context.queued
    Map.merge(context, %{queued_run: run, queued_thread: thread})
  end

  step "the queued turn is cancelled", context do
    {title, run} = {context.queued_thread, context.queued_run}

    World.await_thread(
      context,
      title,
      &(HalC2.StreamState.get(&1, "run")[run]["status"] == "cancelled")
    )

    context
  end

  # The archive cancelled the run and its preparation; the setup's end as cancelled is
  # the receipt that its clean-up is done.
  step "the turn and its preparation are cancelled", context do
    id = World.thread_id(context, context.thread)
    run_id = context.preparing_run

    state =
      World.await_thread(
        context,
        context.thread,
        &(HalC2.StreamState.get(&1, "run")[run_id]["status"] == "cancelled")
      )

    item = HalC2.StreamState.get(state, "turn-item")["turn-item:workspace-preparation:#{run_id}"]
    assert item["status"] == "cancelled"

    case HalC2.WorktreeSetup.subscribe(id, self()) do
      %{"phase" => "cancelled"} -> :ok
      _ -> await_setup_phase(id, &(&1["phase"] == "cancelled"))
    end

    assert HalC2.StreamState.list(state, "provider-turn") == []
    refute "turn/start" in World.codex_methods(context)
    context
  end

  step "unarchiving {string} does not start them again", %{args: [thread]} = context do
    id = World.thread_id(context, thread)

    {{:ok, _}, context} =
      World.dispatch(context, %{"type" => "thread.unarchive", "threadId" => id})

    World.await_row(id, &(&1["archivedAt"] == nil))
    run_id = context.preparing_run
    # Nothing can start it: the setup's release and a retry are both refused.
    assert {:error, _} = HalC2.Orchestration.release_prepared(id, run_id)
    assert {:ok, %{"retried" => false}} = HalC2.WorktreeSetup.retry(%{"threadId" => id})
    state = World.state(context, thread)
    assert HalC2.StreamState.get(state, "run")[run_id]["status"] == "cancelled"
    assert HalC2.StreamState.list(state, "provider-turn") == []
    refute "turn/start" in World.codex_methods(context)
    context
  end

  defp await_setup_phase(thread_id, fun) do
    receive do
      {:hal_c2_worktree_setup, ^thread_id, snapshot} ->
        if fun.(snapshot), do: snapshot, else: await_setup_phase(thread_id, fun)
    after
      10_000 -> flunk("the worktree setup never got there")
    end
  end

  # The archive the user has open on the "desktop" socket: the archived list as fetched,
  # with "Older spike" in it. The socket then watches the shell, whose pushes mark a
  # thread archived or deleted: on that signal a client fetches the list again
  # (Upstream #36909). Another device acts on the "phone" socket.
  step "the user is viewing archived threads", context do
    context = World.create_thread(context, "Older spike", "shop")
    id = World.thread_id(context, "Older spike")
    {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => id})
    World.await_row(id, &(&1["archivedAt"] != nil))

    {result, context} =
      World.call!(context, "orchestration.getArchivedShellSnapshot", %{}, "desktop")

    assert Enum.any?(result["threads"], &(&1["id"] == id))
    World.watch_shell(context, "desktop")
  end

  step "another device archives a thread", context do
    id = World.thread_id(context, "Old spike")
    command = %{"type" => "thread.archive", "threadId" => id}
    {{:ok, _}, context} = World.dispatch(context, command, "phone")
    Map.put(context, :elsewhere, "Old spike")
  end

  step "another device deletes one of those threads", context do
    id = World.thread_id(context, "Older spike")
    command = %{"type" => "thread.delete", "threadId" => id}
    {{:ok, _}, context} = World.dispatch(context, command, "phone")
    Map.put(context, :elsewhere, "Older spike")
  end

  step "the thread appears in the open archive without reopening it", context do
    {listed, context} = open_archive(context, &(&1["archivedAt"] != nil))
    assert World.thread_id(context, context.elsewhere) in listed
    context
  end

  step "it disappears from the open archive", context do
    {listed, context} = open_archive(context, &(&1["deletedAt"] != nil))
    refute World.thread_id(context, context.elsewhere) in listed
    assert World.thread_id(context, "Old spike") not in listed
    context
  end

  # The open archive's socket hears the change, then fetches the list again.
  defp open_archive(context, signal) do
    {_row, context} = World.await_shell_row(context, "desktop", context.elsewhere, signal)

    {result, context} =
      World.call!(context, "orchestration.getArchivedShellSnapshot", %{}, "desktop")

    {Enum.map(result["threads"], & &1["id"]), context}
  end

  step "{string} and {string} are archived", %{args: titles} = context do
    Enum.reduce(titles, context, fn title, context ->
      context =
        if context.threads[title], do: context, else: World.create_thread(context, title, "shop")

      id = World.thread_id(context, title)
      {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => id})
      World.await_row(id, &(&1["archivedAt"] != nil))
      context
    end)
    |> Map.put(:archived, titles)
  end

  # The client saw the archived list before "Old spike" was archived.
  step "{string} was archived after the client last looked", %{args: [thread]} = context do
    {result, context} = World.call!(context, "orchestration.getArchivedShellSnapshot")
    id = World.thread_id(context, thread)
    refute Enum.any?(result["threads"], &(&1["id"] == id))
    {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => id})
    World.await_row(id, &(&1["archivedAt"] != nil))
    context
  end

  step "a client asks for the archived threads", context do
    {result, context} = World.call!(context, "orchestration.getArchivedShellSnapshot")
    Map.put(context, :archived_list, result)
  end

  step "both threads are returned with their project", context do
    %{"threads" => threads, "projects" => projects} = context.archived_list
    ids = Enum.map(context.archived, &World.thread_id(context, &1))
    project = World.project(context, "shop").id
    assert Enum.sort(Enum.map(threads, & &1["id"])) == Enum.sort(ids)
    assert Enum.all?(threads, &(&1["projectId"] == project))
    assert Enum.any?(projects, &(&1["id"] == project))
    context
  end

  step "{string} is in the answer", %{args: [thread]} = context do
    id = World.thread_id(context, thread)
    assert Enum.any?(context.archived_list["threads"], &(&1["id"] == id))
    context
  end

  # Clients drop deleted rows (`packages/client-runtime/src/v3/shellShape.ts`); a fresh
  # client gets it marked deleted.
  step "no client lists {string}", %{args: [thread]} = context do
    assert World.fresh_shell(context)[World.thread_id(context, thread)]["deletedAt"] != nil
    context
  end

  # The MC keeps the stream; what a client reads from it is the thread marked
  # deleted, which it treats as `thread.deleted`.
  step "its history can no longer be read", context do
    id = World.thread_id(context, "Old spike")

    client =
      context.mc
      |> Mc.connect()
      |> Mc.sub(1, %{"type" => "stream", "mc" => Atom.to_string(node()), "stream" => id})

    rows = snapshot_rows(client, [])
    assert [thread] = for(["thread", ^id, row] <- rows, do: row)
    assert thread["deletedAt"] != nil
    context
  end

  defp snapshot_rows(client, rows) do
    {frame, client} = Mc.await(client, &(&1["t"] == "snapshot"))
    rows = rows ++ frame["rows"]
    if frame["done"], do: rows, else: snapshot_rows(client, rows)
  end

  step "the agent session is stopped", context do
    id = World.thread_id(context, "Old spike")
    state = World.stream(context, "Old spike")

    assert Enum.all?(
             HalC2.StreamState.list(state, "provider-session"),
             &(&1["status"] == "stopped")
           )

    refute Enum.any?(
             HalC2.StreamState.list(state, "run"),
             &(&1["status"] in ~w(queued preparing starting running waiting))
           )

    # Deleting stops the runtime without a release, so its entry outlives it briefly.
    Mc.settle_registry(HalC2.Codex.Registry)
    assert Registry.lookup(HalC2.Codex.Registry, id) == []
    context
  end

  # --- search.feature --------------------------------------------------------------

  # Each thread starts with the user asking for what its title says.
  step "a connected environment with the threads {string} and {string} in the project {string}",
       %{args: [first, second, project]} = context do
    context = World.create_project(context, project)

    Enum.reduce([first, second], context, fn title, context ->
      context
      |> World.create_thread(title, project)
      |> World.add_message(title, "user", title)
    end)
  end

  step "the agent in {string} said {string}", %{args: [thread, text]} = context do
    World.add_message(context, thread, "assistant", text)
  end

  step "a client searches threads for {string}", %{args: [query]} = context do
    search(context, query)
  end

  step "{string} is returned with the matching words in a short excerpt",
       %{args: [thread]} = context do
    [match] = matches(context, thread)
    assert match["snippet"] =~ context.query
    assert String.length(match["snippet"]) <= 240
    assert match["source"] == "assistant"
    context
  end

  step "the user and the agent both wrote {string} in {string}",
       %{args: [text, thread]} = context do
    context
    |> World.add_message(
      thread,
      "user",
      "Can we add a #{text} to the token endpoint?",
      World.iso_from_now(-2_000)
    )
    |> World.add_message(thread, "assistant", "Added a #{text} of ten requests a minute.")
  end

  step "{string} is returned once", %{args: [thread]} = context do
    assert [_] = matches(context, thread)
    Map.put(context, :match_thread, thread)
  end

  step "its excerpt comes from the user's message", context do
    [match] = matches(context, context.match_thread)
    assert match["source"] == "user"
    assert match["snippet"] == "Can we add a #{context.query} to the token endpoint?"
    context
  end

  step "the agent is still writing {string} in {string}", %{args: [text, thread]} = context do
    id = "msg-streaming-#{System.unique_integer([:positive])}"

    context
    |> World.add_message(thread, "assistant", "Looking into the #{text} now", nil, %{
      "id" => id,
      "streaming" => true
    })
    |> Map.put(:streaming_message, {thread, id})
  end

  step "{string} is not returned until the message is finished", %{args: [thread]} = context do
    assert matches(context, thread) == []
    {^thread, id} = context.streaming_message

    context =
      World.put_entity(context, thread, "message", id, %{
        "s" => %{"streaming" => false, "updatedAt" => World.iso_from_now(0)}
      })

    context = search(context, context.query)
    assert [_] = matches(context, thread)
    context
  end

  # The index is emptied behind the MC's back, as a log from before it existed.
  step "the environment has threads written before it kept a search index", context do
    context =
      context
      |> World.create_project("shop")
      |> World.create_thread("Old work", "shop")
      |> World.add_message("Old work", "user", "migrate the invoices table")

    # Waits out the store's queued writes (the index is written asynchronously).
    path = HalC2.Store.path()
    {:ok, db} = Exqlite.Sqlite3.open(path)

    :ok =
      Exqlite.Sqlite3.execute(
        db,
        "DELETE FROM messages; UPDATE streams SET searched = NULL"
      )

    :ok = Exqlite.Sqlite3.close(db)

    context = search(context, "invoices table")
    assert context.matches == []
    context
  end

  step "the environment starts", context do
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  step "the old threads are indexed once and can be searched", context do
    context = search(context, "invoices table")
    assert [_] = matches(context, "Old work")
    assert HalC2.Store.unread_threads(HalC2.Store.path()) == []
    context
  end

  step "{int} threads mention {string}", %{args: [count, text]} = context do
    Enum.reduce(1..count, context, fn n, context ->
      title = "Thread #{n}"

      context
      |> World.create_thread(title)
      |> World.add_message(title, "user", "please #{text} module #{n}")
    end)
  end

  step "{int} threads are returned", %{args: [count]} = context do
    assert length(context.matches) == count
    assert context.matches |> Enum.map(& &1["threadId"]) |> Enum.uniq() |> length() == count
    context
  end

  # --- titles.feature --------------------------------------------------------------

  step "a new thread titled {string}", %{args: [title]} = context do
    refute Map.has_key?(context.threads, title)
    Map.put(context, :draft, title)
  end

  step "the thread gets a generated title describing the login loop", context do
    title = settled_title(context)["title"]
    assert title =~ ~r/login/i and title =~ ~r/loop/i
    context
  end

  step "the title generator fails twice and then succeeds", context do
    World.title_generator(context, ["fail", "fail", "Fix the login redirect loop"])
  end

  step "the title generator answers {string}", %{args: [answer]} = context do
    World.title_generator(context, [answer])
  end

  step "the title generator answers a title longer than 120 characters with an emoji where it is cut",
       context do
    long = String.duplicate("a", 117) <> "🚀" <> String.duplicate("b", 30)
    World.title_generator(context, [long])
  end

  step "the thread's title is cut before the emoji and ends in {string}",
       %{args: [suffix]} = context do
    title = settled_title(context)["title"]
    assert title == String.duplicate("a", 117) <> suffix
    refute title =~ "🚀"
    context
  end

  step "the user sends the first message of a new thread", context do
    context = if context[:title_generator], do: context, else: World.title_generator(context)

    {{:ok, _}, context} =
      World.launch_thread(context, "shop", "The login page loops after OAuth callback", %{
        "title" => "Login loops after OAuth",
        "generateTitle" => true
      })

    Map.put(context, :current, "Login loops after OAuth")
  end

  step "the thread gets the generated title", context do
    assert settled_title(context)["title"] == "Fix the login redirect loop"
    context
  end

  # Two failed attempts are retried quietly: the thread is titled and not left
  # marked as titling, and its first turn still ran.
  step "no error is shown to the user", context do
    if context[:manifest_file] do
      HalC2.Steps.Providers.ModelsManifest.no_error(context)
    else
      assert length(World.title_calls(context)) == 3
      assert settled_title(context)["titleRegeneration"] == nil
      World.await_runs(context, World.current(context), ["completed"])
      context
    end
  end

  step "the thread keeps its previous title", context do
    assert settled_title(context)["title"] == "Login loops after OAuth"
    assert length(World.title_calls(context)) == 1
    context
  end

  step "{string} has a conversation about rate limiting", %{args: [thread]} = context do
    context
    |> World.add_message(
      thread,
      "user",
      "How should we rate limit the login endpoint?",
      World.iso_from_now(-2_000)
    )
    |> World.add_message(thread, "assistant", "A token bucket per IP rate limits logins well.")
    |> Map.put(:current, thread)
  end

  # The thread's worktree is gone, as storage cleanup left it: the folder is
  # removed and the thread still names it.
  step "its worktree was removed by storage cleanup", context do
    thread = World.current(context)
    id = World.thread_id(context, thread)
    dir = Path.join([context.mc.home, "worktrees", id])
    File.mkdir_p!(dir)

    context =
      World.put_entity(context, thread, "thread", id, %{"s" => %{"worktreePath" => dir}})

    World.await_row(id, &(&1["worktreePath"] == dir))
    File.rm_rf!(dir)
    context
  end

  step "the user asks for a new title", context do
    context = if context[:title_generator], do: context, else: World.title_generator(context)
    id = World.thread_id(context, World.current(context))

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.metadata.update",
        "threadId" => id,
        "regenerateTitle" => true
      })

    context
  end

  step "the thread gets a title describing rate limiting", context do
    assert settled_title(context)["title"] =~ ~r/rate limit/i
    context
  end

  step "the thread keeps the title {string}", %{args: [title]} = context do
    assert settled_title(context)["title"] == title
    context
  end

  step "the thread is no longer marked as regenerating", context do
    assert settled_title(context)["titleRegeneration"] == nil

    World.await_row(
      World.thread_id(context, World.current(context)),
      &(&1["titleRegeneration"] == nil)
    )

    context
  end

  step "the thread has no messages", context do
    assert HalC2.StreamState.get(World.stream(context, World.current(context)), "message") == %{}
    context
  end

  # With nothing to title from, the generator is not asked.
  step "the thread keeps its title", context do
    assert settled_title(context)["title"] == World.current(context)
    assert World.title_calls(context) == []
    context
  end

  step "the agent renames its thread to {string}", %{args: [title]} = context do
    Mc.ensure(HalC2.Mcp)

    %{authorization: auth} =
      HalC2.Mcp.server(World.thread_id(context, World.current(context)), "codex")

    {200, %{"result" => result}} =
      HalC2.Mcp.handle(
        auth,
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{
            "name" => "hal_c2_thread_update",
            "arguments" => %{"action" => "rename", "title" => title}
          }
        })
      )

    assert result["isError"] != true, inspect(result)
    context
  end

  step "the thread is listed as {string}", %{args: [title]} = context do
    World.await_row(World.thread_id(context, World.current(context)), &(&1["title"] == title))

    assert World.fresh_shell(context)[World.thread_id(context, World.current(context))]["title"] ==
             title

    context
  end

  step "the thread's worktree changed after the client last saw it", context do
    title = World.current(context)
    seen = World.row(context, title)["worktreePath"]
    moved = Mc.tmp_dir(context.mc, "moved-worktree")

    context
    |> World.patch_thread(title, %{"worktreePath" => moved})
    |> Map.put(:seen_worktree, seen)
  end

  step "a client updates the thread expecting the old worktree", context do
    {reply, context} =
      World.dispatch(context, %{
        "type" => "thread.metadata.update",
        "threadId" => World.thread_id(context, World.current(context)),
        "title" => "Fix login for real",
        "expectedWorktreePath" => context.seen_worktree
      })

    Map.put(context, :reply, reply)
  end

  step "the update is rejected with {string}", %{args: [message]} = context do
    assert {:error, error, _} = context.reply
    assert error =~ message
    assert World.thread(context, World.current(context))["title"] == World.current(context)
    context
  end

  # --- creating.feature ------------------------------------------------------------

  step ~r/^a client launches a thread in "(?<project>[^"]+)" with the (?<strategy>project root|existing worktree|new worktree) workspace$/,
       %{args: [project, strategy]} = context do
    root = World.project(context, project).root

    {strategy, context} =
      case strategy do
        "project root" ->
          {%{"type" => "root"}, context}

        "existing worktree" ->
          path = Path.join(Mc.tmp_dir(context.mc, "worktrees"), "cart")
          World.git!(root, ["worktree", "add", "-q", "-b", "feature/cart", path])

          {%{"type" => "existing_worktree", "worktreePath" => path, "branch" => "feature/cart"},
           Map.put(context, :chosen_worktree, path)}

        "new worktree" ->
          {%{"type" => "worktree", "baseRef" => "main"}, World.thread_worktrees(context)}
      end

    launch(context, project, strategy)
  end

  step "the thread is created with the project root as its workspace", context do
    thread = launched_thread(context)
    assert thread["worktreePath"] == nil
    assert agent_cwd(context) == World.project(context).root
    context
  end

  step "the thread is created with the chosen existing worktree as its workspace", context do
    thread = launched_thread(context)
    assert thread["worktreePath"] == context.chosen_worktree
    assert thread["branch"] == "feature/cart"
    assert agent_cwd(context) == context.chosen_worktree
    context
  end

  step "the thread is created with a worktree prepared from the base branch before run",
       context do
    thread = launched_thread(context)
    path = thread["worktreePath"]
    assert path != nil and File.dir?(path)
    root = World.project(context).root
    assert World.git!(path, ~w(rev-parse HEAD)) == World.git!(root, ~w(rev-parse main))
    assert agent_cwd(context) == path
    context
  end

  step "the first message is sent to the agent", context do
    World.await_runs(context, "Launched", ["completed"])
    assert context.launch_text in World.started_turns(context)
    context
  end

  step "a client launches a thread in {string} with a new worktree from {string}",
       %{args: [project, base]} = context do
    context = World.thread_worktrees(context)
    launch(context, project, %{"type" => "worktree", "baseRef" => base})
  end

  # Read from what the thread's stream committed, in order, as a client sees it.
  step "the thread shows that its workspace is being prepared", context do
    history =
      history(
        context,
        &Enum.any?(&1, fn {kind, _, patch} -> kind == "run" and patch["status"] == "running" end)
      )

    assert [{"run", _, %{"status" => "preparing"}} | _] =
             Enum.filter(history, &(elem(&1, 0) == "run"))

    Map.put(context, :history, history)
  end

  step "the agent starts only after the worktree is ready", context do
    history = context.history

    ready =
      Enum.find_index(history, fn {kind, _, patch} ->
        kind == "thread" and is_binary(patch["worktreePath"])
      end)

    started =
      Enum.find_index(history, fn {kind, _, patch} ->
        kind == "run" and patch["status"] in ["starting", "running"]
      end)

    assert ready != nil and started != nil and ready < started
    World.await_runs(context, "Launched", ["completed"])
    assert agent_cwd(context) == launched_thread(context)["worktreePath"]
    context
  end

  step "a client launches a thread with title generation requested", context do
    context = World.title_generator(context)

    launch(context, "shop", %{"type" => "root"}, %{
      "generateTitle" => true,
      "initialMessage" => %{
        "text" => "Checkout totals ignore the discount code",
        "attachments" => []
      }
    })
  end

  step "the thread title is generated from the first message", context do
    context = Map.put(context, :current, "Launched")
    assert settled_title(context)["title"] == "Checkout totals ignore the discount code"
    context
  end

  step "the thread {string} exists", %{args: [id]} = context do
    World.create_thread(context, id, "shop", %{"threadId" => id})
  end

  step "a client creates another thread with the id {string}", %{args: [id]} = context do
    {reply, context} =
      World.dispatch(context, %{
        "type" => "thread.create",
        "threadId" => id,
        "projectId" => World.project(context, "shop").id,
        "title" => "Another",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
      })

    Map.put(context, :reply, reply)
  end

  step "the command is rejected with {string}", %{args: [message]} = context do
    assert {:error, ^message, _} = context.reply
    assert World.thread(context, "t-1")["title"] == "t-1"
    context
  end

  step "an empty draft thread exists for {string}", %{args: [project]} = context do
    context = World.create_thread(context, "Draft", project)
    Map.put(context, :threads_before, project_threads(context, project))
  end

  step "a client launches a thread in {string} and asks to reuse the existing thread",
       %{args: [project]} = context do
    launch(context, project, %{"type" => "root"}, %{
      "title" => "Draft",
      "threadId" => World.thread_id(context, "Draft"),
      "reuseExistingThread" => true
    })
  end

  step "the first message is sent in the existing thread", context do
    state = World.await_runs(context, "Draft", ["completed"])

    assert [%{"text" => text}] =
             HalC2.StreamState.list(state, "message") |> Enum.filter(&(&1["role"] == "user"))

    assert text == context.launch_text
    assert text in World.started_turns(context)
    context
  end

  step "no second thread is created", context do
    assert project_threads(context, "shop") == context.threads_before
    context
  end

  # --- pull-request-links.feature --------------------------------------------------

  # "shop" is a GitHub checkout (acme/shop); `gh` is the fake in test/support.
  step "a connected environment with the thread {string} on the branch {string}",
       %{args: [thread, branch]} = context do
    context = World.create_project(context, "shop")

    World.git!(
      World.project(context, "shop").root,
      ~w(remote add origin https://github.com/acme/shop.git)
    )

    context
    |> gh([])
    |> World.create_thread(thread, "shop", %{"branch" => branch})
    |> then(&World.put_client(&1, World.client(&1)))
  end

  # As a client does it: the pull request's worktree first, naming the thread it is
  # about to launch there. GitHub has the pull request's commit and its branch.
  step "the user checks out pull request 42 to start a thread", context do
    project = World.project(context, "shop")
    World.git!(project.root, ~w(remote remove origin))
    World.github_remote(context, project.root, "acme/shop")
    World.git!(project.root, ~w(push -q origin HEAD:refs/heads/feature/tax))
    World.git!(project.root, ~w(push -q origin HEAD:refs/pull/42/head))

    pull = %{
      "number" => 42,
      "title" => "Tax",
      "url" => "https://github.com/acme/shop/pull/42",
      "baseRefName" => "main",
      "headRefName" => "feature/tax",
      "headRefOid" => project.root |> World.git!(~w(rev-parse HEAD)) |> String.trim(),
      "state" => "OPEN",
      "isCrossRepository" => false
    }

    context = gh(context, [%{"args" => ["pr view 42"], "stdout" => pull} | context.gh])
    id = "th-pull-request-#{System.unique_integer([:positive])}"

    {checkout, context} =
      World.call!(context, "git.preparePullRequestThread", %{
        "cwd" => project.root,
        "reference" => "42",
        "mode" => "worktree",
        "threadId" => id
      })

    {_launched, context} =
      World.call!(context, "orchestration.launchThread", %{
        "commandId" => "cmd-#{id}",
        "threadId" => id,
        "projectId" => project.id,
        "title" => "#42 Tax",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "workspaceStrategy" => %{
          "type" => "existing_worktree",
          "branch" => checkout["branch"],
          "worktreePath" => checkout["worktreePath"]
        }
      })

    Map.update(context, :threads, %{"#42 Tax" => id}, &Map.put(&1, "#42 Tax", id))
  end

  step "the user sends the thread's first message", context do
    {reply, context} = World.send_message(context, "#42 Tax", "Look over this pull request")
    assert {:ok, _} = reply
    context
  end

  step "pull request 42 is linked to the new thread", context do
    thread = World.thread(context, "#42 Tax")

    assert [%{"number" => 42, "repository" => "acme/shop", "source" => "manual"}] =
             HalC2.Projection.PullRequests.visible(HalC2.Projection.PullRequests.of(thread))

    context
  end

  step "a pull request is opened for {string}", %{args: [branch]} = context do
    open_pull_request(context, branch, 7)
  end

  step "the project's remote is on Codeberg", context do
    {base, _log} =
      HalC2.Test.FakeHttp.start(%{
        "/api/v1/user" => {200, %{"login" => "octocat"}},
        "/api/v1/repos/team/shop/pulls" => fn _ -> {200, forgejo_pulls(context)} end
      })

    World.put_os_env("HAL_C2_FORGEJO_API_BASE_URL", base)

    context
    |> forgejo_remote("https://codeberg.org/team/shop.git")
    |> forgejo_logins(%{"codeberg.org" => %{"type" => "Application", "token" => "fj-token"}})
    |> World.cli_rules([%{"cmd" => "fj", "args" => ["whoami"], "stdout" => "octocat\n"}])
  end

  # fj keeps no login for a server under a path (`HalC2.SourceControl.Forgejo`); tea does.
  step "the project's remote is on a Forgejo served from a port and path", context do
    server = "http://code.example:3000/forgejo"

    context
    |> forgejo_remote("#{server}/team/shop.git")
    |> forgejo_logins(%{})
    |> World.cli_rules([
      %{
        "cmd" => "tea",
        "args" => ["login list"],
        "stdout" => [
          %{"name" => "code", "url" => server, "user" => "octocat", "default" => "true"}
        ]
      }
    ])
  end

  # The repository's list as Forgejo documents it (`GET /repos/{owner}/{repo}/pulls`,
  # https://codeberg.org/api/swagger#/repository/repoListPullRequests), beside a fork's
  # pull request from a branch of the same name. A server gives its `html_url` without
  # `/files`; the scenario's address has it.
  step "a pull request is opened for {string} at {string}", %{args: [branch, url]} = context do
    [_, repository, number] = Regex.run(~r{^https?://[^/]+/(.+)/pulls/(\d+)}, url)
    number = String.to_integer(number)

    pull = fn number, url, from ->
      %{
        "number" => number,
        "title" => "Cart totals",
        "html_url" => url,
        "state" => "open",
        "merged" => false,
        "merged_at" => nil,
        "closed_at" => nil,
        "updated_at" => "2030-01-01T09:00:00Z",
        "head" => %{"ref" => branch, "sha" => "abc123", "repo" => %{"full_name" => from}},
        "base" => %{"ref" => "main", "repo" => %{"full_name" => "team/shop"}}
      }
    end

    pulls = [
      pull.(number + 1, String.replace(url, "#{number}", "#{number + 1}"), "someone/shop"),
      pull.(number, url, "team/shop")
    ]

    File.write!(forgejo_pulls_file(context), JSON.encode!(pulls))

    context
    |> World.cli_rules([
      %{
        "cmd" => "tea",
        "args" => ["api", "http://code.example:3000/forgejo/api/v1/repos/team/shop/pulls?"],
        "stderr" => "HTTP/1.1 200 OK\nX-Total-Count: 2\n",
        "stdout" => pulls
      }
    ])
    |> Map.merge(%{branch_pr: number, branch_pr_at: {repository, url}})
  end

  # With every client gone, so the MC finds it on its own.
  step "the environment looks for pull requests", context do
    for {_, client} <- context[:clients] || %{}, do: Mint.HTTP.close(client.conn)
    context |> Map.put(:clients, %{}) |> discover()
  end

  step "{string} is linked to that pull request", %{args: [thread]} = context do
    number = context.branch_pr
    {repository, url} = context[:branch_pr_at] || {"acme/shop", pr_url(number)}
    row = World.await_row(World.thread_id(context, thread), &(&1["branchPullRequest"] != nil))

    assert %{"number" => ^number, "repository" => ^repository, "url" => ^url} =
             row["branchPullRequest"]

    context
  end

  step "no client needs to be open for this to happen", context do
    assert context.clients == %{}

    assert World.thread(context, World.current(context))["branchPullRequest"]["number"] ==
             context.branch_pr

    context
  end

  # Discovery is up and has had its first look, so the next one is the minute's.
  step "no client of the environment is in the foreground", context do
    Mc.ensure(HalC2.BackgroundPolicy)
    in_front(false)
    Mc.ensure(HalC2.PullRequests.Branches)
    Mc.ensure({HalC2.PullRequests.Discovery, interval: 60_000})
    context |> looked() |> forget_answers()
  end

  step "the environment does not look for branch pull requests", context do
    context = looked(context)
    assert gh_calls(context) == context.gh_before
    context
  end

  step "a turn that ends on {string} still looks for its pull request",
       %{args: [thread]} = context do
    turn_ends_with_pull_request(context, thread)
  end

  step "the every-minute look resumes once a client is in the foreground", context do
    context = context |> looked() |> forget_answers()
    in_front(true)
    send(HalC2.PullRequests.Discovery, :tick)
    context = looked(context)
    assert length(gh_calls(context)) > length(context.gh_before)
    context
  end

  step "{string} has three subagent threads, each on a branch of its own",
       %{args: [thread]} = context do
    parent = World.thread_id(context, thread)

    lineage = %{
      "parentThreadId" => parent,
      "relationshipToParent" => "subagent",
      "rootThreadId" => parent
    }

    # No pull request is open, and no branch had one.
    none = [
      %{"args" => ["pr list"], "stdout" => []},
      %{"repository" => "acme/shop", "stdin" => ["PullRequestListOpen"], "pulls" => []}
    ]

    context = gh(context, none ++ context.gh)

    for title <- ~w(tax shipping discounts), reduce: context do
      context ->
        context
        |> World.create_thread(title, "shop", %{"branch" => "feature/#{title}"})
        |> World.patch_thread(title, %{"lineage" => lineage})
    end
  end

  step "the environment looks for branch pull requests at startup or each minute", context do
    Mc.ensure(HalC2.PullRequests.Branches)
    Mc.ensure({HalC2.PullRequests.Discovery, interval: 60_000})
    context = context |> looked() |> forget_answers()
    send(HalC2.PullRequests.Discovery, :tick)
    looked(context)
  end

  # A branch with no open pull request is asked about on its own, by name.
  step "it asks the host only about {string}", %{args: [thread]} = context do
    asked = for %{"args" => ["pr", "list" | args]} <- gh_calls(context), do: List.last(args)
    assert Enum.uniq(asked) == [World.thread(context, thread)["branch"]]
    context
  end

  step "a subagent thread whose turn ends still looks for its own pull request", context do
    turn_ends_with_pull_request(context, "tax")
  end

  # Nothing sweeps here: the turn's end is what asks.
  defp turn_ends_with_pull_request(context, thread) do
    assert World.thread(context, thread)["branchPullRequest"] == nil

    context =
      context
      |> open_pull_request(World.thread(context, thread)["branch"], 7)
      |> World.add_run(thread, "completed")

    row = World.await_row(World.thread_id(context, thread), &(&1["branchPullRequest"] != nil))
    assert %{"number" => 7, "repository" => "acme/shop"} = row["branchPullRequest"]
    context
  end

  # Whether a client is in front, as `server.reportClientActivity` tells the MC.
  defp in_front(front?) do
    HalC2.BackgroundPolicy.report_client_activity("session", self(), %{
      "clientId" => "client-1",
      "clientKind" => "desktop",
      "visible" => front?,
      "focused" => front?,
      "ttlMs" => 120_000,
      "scopes" => []
    })

    # Leases are cast; a call behind it sees the lease in place.
    assert HalC2.BackgroundPolicy.snapshot()["shouldRunOpportunisticWork"] == front?
  end

  # What discovery was sent so far is done.
  defp looked(context) do
    _ = :sys.get_state(HalC2.PullRequests.Discovery, :infinity)
    context
  end

  # The answers held are forgotten, so the next look asks the host.
  defp forget_answers(context) do
    HalC2.PullRequests.Branches.forget()
    Map.put(context, :gh_before, gh_calls(context))
  end

  defp gh_calls(context) do
    case File.read(Path.join(context.mc.home, "gh.log")) do
      {:ok, log} -> log |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      {:error, :enoent} -> []
    end
  end

  # `git switch -c <branch> --track <base>`: git records the upstream as remote "." and
  # merge `refs/heads/<base>`. The base is published (it has a remote-tracking ref); the
  # branch is not.
  step "{string} was created to track the local branch {string}",
       %{args: [branch, base]} = context do
    root = World.project(context, "shop").root
    World.git!(root, ["branch", base])
    World.git!(root, ["update-ref", "refs/remotes/origin/#{base}", base])
    World.git!(root, ["switch", "-q", "-c", branch, "--track", base])
    assert World.git!(root, ["config", "--get", "branch.#{branch}.remote"]) == "."
    # The branch itself has no pull request on the host.
    gh(context, [%{"args" => ["pr list", "--head #{branch}"], "stdout" => []} | context.gh])
  end

  step "{string} has an open pull request into {string}",
       %{args: [branch, base]} = context do
    pull = %{
      "number" => 9,
      "url" => pr_url(9),
      "state" => "OPEN",
      "headRefName" => branch,
      "baseRefName" => base
    }

    rules = [
      %{"args" => ["pr list", "--head #{branch}"], "stdout" => [pull]},
      %{"repository" => "acme/shop", "stdin" => ["PullRequestListOpen"], "pulls" => [pull]}
    ]

    gh(context, rules ++ context.gh)
  end

  step "{string} is not linked to the pull request of {string}",
       %{args: [thread, _branch]} = context do
    thread = World.thread(context, thread)
    assert thread["branchPullRequest"] == nil
    refute 9 in pull_request_numbers(thread)
    context
  end

  # The open pull requests the MC holds are forgotten, as a minute's wait would.
  step "once a pull request is opened for {string}, {string} is linked to that one",
       %{args: [branch, thread]} = context do
    context = open_pull_request(context, branch, 7)
    HalC2.PullRequests.Branches.forget()
    discover(context)
    row = World.await_row(World.thread_id(context, thread), &(&1["branchPullRequest"] != nil))
    assert %{"number" => 7, "repository" => "acme/shop"} = row["branchPullRequest"]
    context
  end

  step "the environment finds a pull request for {string}", %{args: [branch]} = context do
    context |> open_pull_request(branch, 7) |> discover()
  end

  step "{string} is not linked to it", %{args: [thread]} = context do
    thread = World.thread(context, thread)
    assert thread["branchPullRequest"] == nil
    assert pull_request_numbers(thread) == []
    context
  end

  step "{string} is linked to the pull request for {string}",
       %{args: [thread, branch]} = context do
    context = context |> open_pull_request(branch, 7) |> discover()
    World.await_row(World.thread_id(context, thread), &(&1["branchPullRequest"] != nil))
    context
  end

  step "the user links {string} to pull request {int}", %{args: [thread, number]} = context do
    manual_link(context, thread, number)
  end

  step "{string} is linked to pull request {int} and the branch pull request",
       %{args: [thread, number]} = context do
    assert pull_request_numbers(World.thread(context, thread)) == [context.branch_pr, number]
    context
  end

  # On the first of two MCs, each with a client that follows its sidebar.
  step "{string} is linked to pull request {int}, a draft",
       %{args: [thread, number]} = context do
    {mc, peer} = Mc.cluster(context.mc)
    peer_mc = %{port: :erpc.call(peer.name, HalC2.Web, :port, [])}
    token = :erpc.call(peer.name, HalC2.Web, :token, [])
    context = Map.merge(context, %{mc: mc, peer: peer, clients: %{}})

    host_answers(%{
      "state" => "open",
      "isDraft" => true,
      "updatedAt" => "2030-01-01T00:00:00Z"
    })

    context = gh(context, [%{"args" => ["stacks?pull_request="], "stdout" => []}])
    context = link(context, thread, number)
    Mc.ensure({HalC2.PullRequests.Sync, interval: nil})
    :ok = HalC2.PullRequests.Sync.sweep()

    sidebars =
      for {name, client} <- [
            this: Mc.connect(mc),
            other: Mc.connect(peer_mc, "token=#{token}")
          ],
          do: {name, sidebar(client)}

    context = Map.merge(context, %{sidebars: Map.new(sidebars), drafted: {thread, number}})

    Enum.reduce([:this, :other], context, fn name, context ->
      {snapshot, context} = sidebar_link(context, name, thread, number, & &1["isDraft"])
      assert snapshot["state"] == "open"
      context
    end)
  end

  # Nothing else about it changes, not even when it was last updated.
  step "pull request {int} is marked ready for review", context do
    host_answers(%{
      "state" => "open",
      "isDraft" => false,
      "updatedAt" => "2030-01-01T00:00:00Z"
    })

    :ok = HalC2.PullRequests.Sync.sweep()
    context
  end

  step "the sidebar shows pull request {int} as open rather than draft",
       %{args: [number]} = context do
    assert {_thread, ^number} = context.drafted
    shown_ready(context, :this)
  end

  step "so does a client connected to another machine of the cluster", context do
    shown_ready(context, :other)
  end

  defp shown_ready(context, name) do
    {thread, number} = context.drafted
    {snapshot, context} = sidebar_link(context, name, thread, number, &(&1["isDraft"] == false))

    assert %{"state" => "open", "title" => "PR " <> _} = snapshot
    context
  end

  # A client with the sidebar's rows so far, by MC and id.
  defp sidebar(client) do
    client = Mc.sub(client, 93, %{"type" => "shell"})
    {snapshot, client} = Mc.await(client, &(&1["t"] == "shell" and &1["id"] == 93))
    {client, for([mc, id, _kind, row] <- snapshot["rows"], into: %{}, do: {{mc, id}, row})}
  end

  # What the sidebar client `name` was last sent of `thread`'s link to pull request
  # `number`, once that satisfies `fun`.
  defp sidebar_link(context, name, thread, number, fun) do
    {client, rows} = context.sidebars[name]
    row = rows[{Atom.to_string(node()), World.thread_id(context, thread)}]
    link = Enum.find((row && row["pullRequests"]) || [], &(&1["number"] == number))

    if link && link["snapshot"] && fun.(link["snapshot"]) do
      {link["snapshot"], context}
    else
      {frame, client} = Mc.await(client, &(&1["t"] == "shell.rows"))
      new = for [id, _kind, row] <- frame["rows"], into: %{}, do: {{frame["mc"], id}, row}
      context = put_in(context.sidebars[name], {client, Map.merge(rows, new)})
      sidebar_link(context, name, thread, number, fun)
    end
  end

  # A setup, unless a step just linked it: then it is what the scenario expects.
  step "{string} is linked to pull request {int}", %{args: [thread, number]} = context do
    if context[:agent_link] == number do
      assert number in pull_request_numbers(World.thread(context, thread))
      context
    else
      manual_link(context, thread, number)
    end
  end

  step "the user links {string} to pull request {int} again",
       %{args: [thread, number]} = context do
    before =
      HalC2.Streams.Server.state(HalC2.Streams.ensure(World.thread_id(context, thread))).seq

    context = manual_link(context, thread, number)
    Map.put(context, :seq_before, before)
  end

  step "{string} has one link to pull request {int}", %{args: [thread, number]} = context do
    assert pull_request_numbers(World.thread(context, thread)) == [number]

    assert HalC2.Streams.Server.state(HalC2.Streams.ensure(World.thread_id(context, thread))).seq ==
             context.seq_before

    context
  end

  step "the user unlinks pull request {int} from {string}", %{args: [number, thread]} = context do
    unlink(context, thread, number)
  end

  step "{string} is no longer linked to pull request {int}",
       %{args: [thread, number]} = context do
    refute number in pull_request_numbers(World.thread(context, thread))
    context
  end

  step "{string} is linked to a stack of pull requests", %{args: [thread]} = context do
    stack(context, thread)
  end

  step "the user unlinks one layer of the stack", context do
    unlink(context, World.current(context), 6)
  end

  step "the environment refreshes the stack", context do
    HalC2.PullRequests.Sync.request(%{"repository" => "acme/shop", "number" => 5})
    :ok = HalC2.PullRequests.Sync.sweep()
    context
  end

  step "that layer is not linked again", context do
    thread = World.thread(context, World.current(context))
    assert pull_request_numbers(thread) == [5]

    assert %{"source" => "stack-dismissed"} =
             Enum.find(HalC2.Projection.PullRequests.of(thread), &(&1["number"] == 6))

    context
  end

  step "the user unlinked a layer of the stack from {string}", %{args: [thread]} = context do
    context |> stack(thread) |> unlink(thread, 6)
  end

  step "the user links that layer again", context do
    manual_link(context, World.current(context), 6)
  end

  step "{string} is linked to that layer", %{args: [thread]} = context do
    thread = World.thread(context, thread)
    assert pull_request_numbers(thread) == [5, 6]

    assert %{"source" => "manual"} =
             Enum.find(HalC2.Projection.PullRequests.of(thread), &(&1["number"] == 6))

    context
  end

  step "the agent in {string} opened pull request {int}", %{args: [thread, number]} = context do
    refute number in pull_request_numbers(World.thread(context, thread))
    Map.put(context, :current, thread)
  end

  step "the agent links pull request {int} to its thread", %{args: [number]} = context do
    Mc.ensure(HalC2.Mcp)

    %{authorization: auth} =
      HalC2.Mcp.server(World.thread_id(context, World.current(context)), "codex")

    {200, %{"result" => result}} =
      HalC2.Mcp.handle(
        auth,
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{
            "name" => "link_pull_request",
            "arguments" => %{"url" => "https://github.com/acme/shop/pull/#{number}"}
          }
        })
      )

    assert result["isError"] != true, inspect(result)
    Map.put(context, :agent_link, number)
  end

  # The fake Codex reports the command, finished, with what it printed. `number` is a pull
  # request the agent just opened: 43, or 3 in GitLab.
  step ~r/^the agent in "(?<thread>[^"]+)" runs "?(?<command>(?:gh pr|glab mr) (?:create|new))"? and it prints the new pull request's address(?: on its own line)?$/,
       %{args: [thread, command]} = context do
    agent_runs(context, thread, command, created_output(command))
  end

  step "{string} is linked to that pull request as one the thread created",
       %{args: [thread]} = context do
    linked_as_created(context, World.thread_id(context, thread))
  end

  step ~r/^the agent in "(?<thread>[^"]+)" runs gh pr list --json url$/,
       %{args: [thread]} = context do
    agent_runs(context, thread, "gh pr list --json url --jq '.[].url'", pr_url(120) <> "\n")
  end

  # The new pull request's own address went elsewhere, so 120's is the only one printed.
  step ~r/^the agent in "(?<thread>[^"]+)" runs gh pr view 120 && gh pr create, printing the address of 120$/,
       %{args: [thread]} = context do
    command = "gh pr view 120 --json url --jq .url && gh pr create --fill > created.txt"
    agent_runs(context, thread, command, pr_url(120) <> "\n")
  end

  step ~r/^the agent in "(?<thread>[^"]+)" runs echo "gh pr create" with a pull request address in its output$/,
       %{args: [thread]} = context do
    command = ~s(echo "gh pr create" && cat address.txt)
    agent_runs(context, thread, command, "gh pr create\n#{pr_url(120)}\n")
  end

  # The command is there with its output, so it was read, and links are made as it ends.
  step "no pull request is linked to {string}", %{args: [thread]} = context do
    items = HalC2.StreamState.list(World.state(context, thread), "turn-item")
    assert Enum.any?(items, &(&1["input"] == context.command and &1["output"] =~ pr_url(120)))
    assert pull_request_numbers(World.thread(context, thread)) == []
    context
  end

  step "{string} delegated a task to a subagent", %{args: [thread]} = context do
    context = context |> settings() |> World.running_turn(thread)

    {:ok, %{"childThreadId" => child}} =
      World.mcp_tool(context, thread, "delegate_task", %{
        "task" => "wait for it",
        "mode" => "async"
      })

    context = put_in(context, [:threads, "the subagent"], child)
    World.await_latest_run(context, "the subagent", "running")
    context
  end

  step "the subagent runs gh pr create and it prints the new pull request's address", context do
    output = created_output("gh pr create")
    id = "cmd-#{System.unique_integer([:positive])}"
    item = %{"type" => "commandExecution", "id" => id, "command" => "gh pr create --fill"}
    World.codex_notify(context, "the subagent", "item/started", %{"item" => item})

    World.codex_notify(context, "the subagent", "item/completed", %{
      "item" =>
        Map.merge(item, %{"status" => "completed", "exitCode" => 0, "aggregatedOutput" => output})
    })

    Map.put(context, :created_url, pr_url(43))
  end

  step "the subagent's thread is linked to that pull request", context do
    context = linked_as_created(context, World.thread_id(context, "the subagent"))
    assert pull_request_numbers(World.thread(context, "Cart totals")) == []
    context
  end

  step "an agent runs {string} from the shell in a GitLab project",
       %{args: [command]} = context do
    Map.put(context, :gitlab_command, command)
  end

  step "the command succeeds and prints the new merge request URL", context do
    command = context.gitlab_command
    agent_runs(context, World.current(context), command, created_output(command))
  end

  step "HAL-C2 links the merge request to the thread just as it does for {string}",
       %{args: [create]} = context do
    link = created_link(context, World.thread_id(context, World.current(context)))
    context = World.create_thread(context, "Ship checkout")
    context = agent_runs(context, "Ship checkout", create, created_output(create))
    same = ~w(host repository number url source)

    assert Map.take(created_link(context, World.thread_id(context, "Ship checkout")), same) ==
             Map.take(link, same)

    context
  end

  step "{string} is settled and linked to pull request {int}",
       %{args: [thread, number]} = context do
    context = manual_link(context, thread, number)
    id = World.thread_id(context, thread)

    {{:ok, _}, context} = World.dispatch(context, %{"type" => "thread.settle", "threadId" => id})
    World.await_row(id, &(&1["settledOverride"] == "settled"))
    context
  end

  step "a new pull request is opened for {string}", %{args: [branch]} = context do
    context |> open_pull_request(branch, 44) |> discover()
  end

  step "{string} stays linked to pull request {int}", %{args: [thread, number]} = context do
    assert number in pull_request_numbers(World.thread(context, thread))
    context
  end

  # --- limited-threads.feature -----------------------------------------------------
  # Times are the next such wall-clock time (UTC), so a reset is always ahead of the
  # stop; the recovery sweep (`HalC2.Orchestration.LimitRecovery`) is run with the clock
  # the step names.

  step "a connected environment with the thread {string} on Claude", %{args: [title]} = context do
    # Files the fake Claude looks for once its turns are under way (see fake_claude.py).
    flags = Path.join(System.tmp_dir!(), "limit-flags-#{System.unique_integer([:positive])}")
    World.put_env("FAKE_CLAUDE_STOP_LIMIT_FILE", flags <> ".stop")
    World.put_env("FAKE_CLAUDE_REJECT_RESUME_FILE", flags <> ".reject")

    context
    |> Map.put(:limit_flags, flags)
    |> World.agents()
    |> World.create_project("shop")
    |> World.create_thread(title, nil, %{
      "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-haiku-4-5"}
    })
    |> then(&World.put_client(&1, World.client(&1)))
    |> Map.put(:current, title)
  end

  step ~r/^Claude stops "(?<thread>[^"]+)" on a usage limit that resets at (?<time>\d{1,2}:\d{2})$/,
       %{args: [thread, time]} = context do
    limit_stop(context, thread, time)
  end

  step ~r/^"(?<thread>[^"]+)" stopped on a usage limit that resets at (?<time>\d{1,2}:\d{2})$/,
       %{args: [thread, time]} = context do
    limit_stop(context, thread, time)
  end

  step "{string} is marked as limited", %{args: [thread]} = context do
    row = World.row(context, thread)
    assert row["status"] == "failed"
    assert row["lastErrorClass"] == "usage_limit"
    context
  end

  step ~r/^its reset time is (?<time>\d{1,2}:\d{2})$/, %{args: [time]} = context do
    reset = World.row(context, World.current(context))["usageLimitResetAt"]
    assert JS.epoch_ms(reset) == context.limit_reset
    assert reset |> NaiveDateTime.from_iso8601!() |> Calendar.strftime("%H:%M") == pad(time)
    context
  end

  step "the user chooses to resume at the reset", context do
    choose_recovery(context, World.current(context), %{"autoResume" => true})
  end

  step "the user cancels the scheduled resume", context do
    context = choose_recovery(context, World.current(context), %{"autoResume" => false})
    refute World.row(context, World.current(context))["limitRecovery"]["autoResume"]
    context
  end

  # Given: stopped and chosen by the user. Then: the recovery sweep armed it on its own.
  step ~r/^"(?<thread>[^"]+)" (?:is|was) scheduled to resume at (?<time>\d{1,2}:\d{2})$/,
       %{args: [thread, time]} = context do
    context =
      if context[:limit_reset],
        do: Map.put(context, :armed, LimitRecovery.sweep()),
        else:
          context
          |> limit_stop(thread, time)
          |> choose_recovery(thread, %{"autoResume" => true})

    id = World.thread_id(context, thread)

    row =
      World.await_row(id, &(&1["limitRecovery"] != nil and &1["limitRecovery"]["autoResume"]))

    assert JS.epoch_ms(row["limitRecovery"]["resetAt"]) == next_clock(time)
    assert row["limitRecovery"]["runId"] == row["latestRunId"]
    context
  end

  step ~r/^"(?<thread>[^"]+)" continues on its own at (?<time>\d{1,2}:\d{2})$/,
       %{args: [thread, time]} = context do
    at = next_clock(time)
    assert resumes(context, thread, at - 1) == []
    continues(context, thread, at)
  end

  step ~r/^it continues on its own at (?<time>\d{1,2}:\d{2})$/, %{args: [time]} = context do
    continues(context, World.current(context), next_clock(time))
  end

  step "the continuation message is shown as sent by HAL-C2", context do
    [_said, continuation] = user_messages(context)
    [run, _resumed] = runs(context)

    # What clients tell it by: the server wrote it for the user, for the run the limit ended.
    assert %{
             "text" => "Continue where you left off.",
             "createdBy" => "user",
             "creationSource" => "server",
             "usageLimitContinuationOfRunId" => limited
           } = continuation

    assert limited == run["id"]
    context
  end

  step "messages the user sent before keep their sender", context do
    [said, _continuation] = user_messages(context)
    assert %{"createdBy" => "user", "creationSource" => source} = said
    assert source != "server"
    refute said["usageLimitContinuationOfRunId"]
    context
  end

  step ~r/^"(?<thread>[^"]+)" does not continue on its own at (?<time>\d{1,2}:\d{2})$/,
       %{args: [thread, time]} = context do
    assert resumes(context, thread, next_clock(time)) == []
    refute continued?(context, thread)
    context
  end

  step ~r/^Claude stops "(?<thread>[^"]+)" at (?<now>\d{1,2}:\d{2}) on a usage limit that reset at (?<time>\d{1,2}:\d{2})$/,
       %{args: [thread, _now, _time]} = context do
    # The window reported has already reset five minutes before the stop.
    reset = System.system_time(:millisecond) - 300_000

    {{:ok, _}, context} =
      World.send_message(context, thread, "usage limit until #{div(reset, 1000)}")

    World.await_runs(context, thread, ["failed"])
    World.await_row(World.thread_id(context, thread), &(&1["lastErrorClass"] == "usage_limit"))

    Map.merge(context, %{limit_reset: reset, limit_time: "00:00", current: thread, thread: thread})
  end

  step ~r/^"(?<thread>[^"]+)" does not continue at (?<time>\d{1,2}:\d{2})$/,
       %{args: [thread, time]} = context do
    assert resumes(context, thread, next_clock(time)) == []
    refute continued?(context, thread)
    context
  end

  step ~r/^the user (?<action>sends a new message|archives "[^"]+"|settles "[^"]+") before (?<time>\d{1,2}:\d{2})$/,
       %{args: [action, _time]} = context do
    thread = World.current(context)
    id = World.thread_id(context, thread)

    case action do
      "sends" <> _ ->
        {{:ok, _}, context} = World.send_message(context, thread, "Let's try something else")
        World.await_runs(context, thread, ["failed", "completed"])
        context

      "archives" <> _ ->
        {{:ok, _}, context} =
          World.dispatch(context, %{"type" => "thread.archive", "threadId" => id})

        World.await_row(id, &(&1["archivedAt"] != nil))
        context

      "settles" <> _ ->
        {{:ok, _}, context} =
          World.dispatch(context, %{"type" => "thread.settle", "threadId" => id})

        World.await_row(id, &(&1["settledOverride"] == "settled"))
        context
    end
  end

  step "{string} does not continue on its own", %{args: [thread]} = context do
    assert resumes(context, thread, context.limit_reset + 60_000) == []
    refute continued?(context, thread)
    context
  end

  step ~r/^the environment was stopped from (?<from>\d{1,2}:\d{2}) until (?<until>\d{1,2}:\d{2})$/,
       %{args: [from, until]} = context do
    # Nothing was due before it stopped.
    assert resumes(context, World.current(context), clock_at(context, from)) == []
    Map.put(context, :clock, clock_at(context, until))
  end

  step "the environment starts again", context do
    Map.put(context, :mc, Mc.restart(context.mc))
  end

  # The sweep a started MC runs finds the resume that became due while it was down.
  step "{string} continues", %{args: [thread]} = context do
    continues(context, thread, context.clock)
  end

  step "the user turned on auto-resume for limited threads", context do
    Mc.ensure(HalC2.Settings)
    write_settings(context, %{"autoResumeLimitedThreads" => true})
    assert HalC2.Settings.settings()["autoResumeLimitedThreads"] == true
    context
  end

  # The message is queued while a turn works; stopping that turn starts the limited
  # message, and the limit holds the queue behind it. The stop lets the queue run, as
  # the MC's own stops do: a user's Stop would hold the limited message too.
  step ~r/^"(?<thread>[^"]+)" stopped on a usage limit that resets at (?<time>\d{1,2}:\d{2}) with "(?<text>[^"]+)" queued behind it$/,
       %{args: [thread, time, text]} = context do
    reset = next_clock(time)
    id = World.thread_id(context, thread)
    {{:ok, _}, context} = World.send_message(context, thread, "wait for it")

    World.await_thread(
      context,
      thread,
      &Enum.any?(HalC2.StreamState.list(&1, "run"), fn run -> run["status"] == "running" end)
    )

    {{:ok, _}, context} =
      World.send_message(context, thread, "usage limit until #{div(reset, 1000)}")

    {{:ok, _}, context} = World.send_message(context, thread, text)

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "run.interrupt",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => id,
        "holdQueue" => false
      })

    World.await_runs(context, thread, ["interrupted", "failed", "queued"])
    assert [{^text, %{"queueHeld" => true}}] = World.queued(context, thread)
    World.await_row(id, &(&1["lastErrorClass"] == "usage_limit"))
    Map.merge(context, %{limit_reset: reset, limit_time: time, current: thread, held: text})
  end

  # As above, the stop lets the queue run, and the limit holds what was queued behind it.
  step "a usage limit with no reset time holds a queued follow-up", context do
    thread = World.current(context)
    id = World.thread_id(context, thread)
    {{:ok, _}, context} = World.send_message(context, thread, "wait for it")

    World.await_thread(
      context,
      thread,
      &Enum.any?(HalC2.StreamState.list(&1, "run"), fn run -> run["status"] == "running" end)
    )

    {{:ok, _}, context} = World.send_message(context, thread, "usage limit until unknown")
    {{:ok, _}, context} = World.send_message(context, thread, "and then this")

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "run.interrupt",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => id,
        "holdQueue" => false
      })

    World.await_runs(context, thread, ["interrupted", "failed", "queued"])
    assert [{"and then this", %{"queueHeld" => true}}] = World.queued(context, thread)
    row = World.await_row(id, &(&1["lastErrorClass"] == "usage_limit"))
    assert row["usageLimitResetAt"] == nil
    context
  end

  step "the user snoozes the thread for an hour", context do
    id = World.thread_id(context, World.current(context))

    until =
      DateTime.utc_now()
      |> DateTime.add(1, :hour)
      |> DateTime.truncate(:millisecond)
      |> DateTime.to_iso8601()

    {reply, context} =
      World.dispatch(context, %{
        "type" => "thread.snooze",
        "threadId" => id,
        "snoozedUntil" => until
      })

    Map.merge(context, %{reply: reply, snoozed_for: until})
  end

  step "the thread is snoozed with the follow-up still queued", context do
    thread = World.current(context)
    assert {:ok, _} = context.reply
    id = World.thread_id(context, thread)
    row = World.await_row(id, &(&1["snoozedUntil"] == context.snoozed_for))
    assert Settlement.snoozed?(row, System.os_time(:millisecond))
    # No reset to wait for: the sweep leaves the follow-up to the user.
    assert LimitRecovery.sweep() == []
    assert [{"and then this", %{"queueHeld" => true}}] = World.queued(context, thread)
    context
  end

  step "the user chooses to snooze {string} until the reset", %{args: [thread]} = context do
    row = World.row(context, thread)

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.metadata.update",
        "threadId" => row["id"],
        "limitRecovery" => %{
          "runId" => row["latestRunId"],
          "resetAt" => row["usageLimitResetAt"],
          "snooze" => true
        }
      })

    context
  end

  step ~r/^"(?<thread>[^"]+)" is snoozed until the reset at (?<time>\d{1,2}:\d{2})$/,
       %{args: [thread, time]} = context do
    row = World.await_row(World.thread_id(context, thread), &(&1["snoozedUntil"] != nil))
    assert JS.epoch_ms(row["snoozedUntil"]) == next_clock(time)
    assert row["limitRecovery"]["snooze"] == true
    context
  end

  step ~r/^at (?<time>\d{1,2}:\d{2}) "(?<thread>[^"]+)" starts "(?<text>[^"]+)" without writing a message of its own$/,
       %{args: [time, thread, text]} = context do
    at = next_clock(time)
    assert recoveries(context, thread, at - 1) == []
    assert [%{"type" => "queue.resume"}] = recoveries(context, thread, at)
    World.await_runs(context, thread, ["interrupted", "failed", "completed"])
    [_, _, run] = World.runs(context, thread)
    assert World.stream(context, thread).entities["message"][run["userMessageId"]]["text"] == text
    refute continued?(context, thread)
    # A second sweep does nothing more.
    assert recoveries(context, thread, at) == []
    context
  end

  step ~r/^"(?<text>[^"]+)" stays queued until the user resumes the queue$/,
       %{args: [text]} = context do
    thread = World.current(context)
    assert recoveries(context, thread, context.limit_reset + 60_000) == []
    assert [{^text, %{"queueHeld" => true}}] = World.queued(context, thread)
    refute continued?(context, thread)
    context
  end

  # What the recovery sweep at `time` decides on for the thread, before it sends it.
  step ~r/^the sweep at (?<time>\d{1,2}:\d{2}) decides to resume "(?<thread>[^"]+)"$/,
       %{args: [time, thread]} = context do
    decided = LimitRecovery.decide(World.thread_id(context, thread), next_clock(time))
    assert %{"usageLimitContinuationOfRunId" => run_id} = decided
    assert run_id == World.row(context, thread)["latestRunId"]
    Map.put(context, :decided, decided)
  end

  step "the sweep sends the resume it decided on", context do
    Map.put(context, :reply, HalC2.Orchestration.dispatch(context.decided))
  end

  # --- limited-threads.feature: stops, rejections and refusals -----------------------

  step "the provider rejects the automatic resume", context do
    File.write!(context.limit_flags <> ".reject", "1")
    thread = World.current(context)
    at = context.limit_reset + 60_000
    assert [%{"type" => "message.dispatch"}] = resumes(context, thread, at)
    World.await_runs(context, thread, ["failed", "failed"])
    context
  end

  step ~r/^"(?<thread>[^"]+)" still records (?<time>\d{1,2}:\d{2}) as its reset time$/,
       %{args: [thread, time]} = context do
    # The sidebar row follows the stream: it is read once it shows the rejected run.
    id = World.thread_id(context, thread)
    runs = HalC2.StreamState.list(HalC2.Streams.Server.state(HalC2.Streams.ensure(id)), "run")
    last = Enum.max_by(runs, & &1["ordinal"])["id"]

    row =
      World.await_row(
        id,
        &(&1["latestRunId"] == last and &1["lastErrorClass"] == "usage_limit")
      )

    assert JS.epoch_ms(row["usageLimitResetAt"]) == next_clock(time)
    context
  end

  step ~r/^Claude stopped "(?<thread>[^"]+)" on a usage limit that resets at (?<time>\d{1,2}:\d{2})$/,
       %{args: [thread, time]} = context do
    context = limit_stop(context, thread, time)
    # The sweep arms the resume the setting asks for.
    assert [%{"type" => "thread.metadata.update"}] =
             recoveries(context, thread, System.system_time(:millisecond))

    row =
      World.await_row(
        World.thread_id(context, thread),
        &(&1["limitRecovery"]["autoResume"] == true)
      )

    Map.put(context, :snoozed_before, row["snoozedUntil"])
  end

  step ~r/^"(?<thread>[^"]+)" does not continue on its own at (?<time>\d{1,2}:\d{2}), nor after a restart$/,
       %{args: [thread, time]} = context do
    at = next_clock(time)
    assert resumes(context, thread, at) == []
    context = Map.put(context, :mc, Mc.restart(context.mc))
    assert resumes(context, thread, at) == []
    refute continued?(context, thread)
    context
  end

  step ~r/^"(?<thread>[^"]+)" is snoozed until (?<time>\d{1,2}:\d{2})$/,
       %{args: [thread, time]} = context do
    row = World.await_row(World.thread_id(context, thread), &(&1["snoozedUntil"] != nil))
    assert JS.epoch_ms(row["snoozedUntil"]) == next_clock(time)
    context
  end

  step "it does not continue on its own", context do
    assert resumes(context, World.current(context), System.system_time(:millisecond)) == []
    refute continued?(context, World.current(context))
    context
  end

  step "the thread no longer shows a scheduled resume", context do
    World.await_row(
      World.thread_id(context, World.current(context)),
      &(&1["limitRecovery"]["autoResume"] == false)
    )

    context
  end

  step "a snooze the thread had is kept", context do
    assert World.row(context, World.current(context))["snoozedUntil"] == context.snoozed_before
    context
  end

  step "Claude is running {string}", %{args: [thread]} = context do
    {{:ok, _}, context} = World.send_message(context, thread, "wait for it")

    World.await_thread(
      context,
      thread,
      &Enum.any?(HalC2.StreamState.list(&1, "run"), fn run -> run["status"] == "running" end)
    )

    Map.put(context, :current, thread)
  end

  step ~r/^(?<who>the user|the parent agent cancelling its task) stops "(?<thread>[^"]+)" and Claude reports a usage limit that resets at (?<time>\d{1,2}:\d{2}) as the run ends$/,
       %{args: [who, thread, time]} = context do
    reset = next_clock(time)
    File.write!(context.limit_flags <> ".stop", Integer.to_string(div(reset, 1000)))
    id = World.thread_id(context, thread)

    if who == "the user" do
      {{:ok, _}, context} =
        World.dispatch(context, %{
          "type" => "run.interrupt",
          "commandId" => "cmd-#{System.unique_integer([:positive])}",
          "threadId" => id
        })

      finish_stop(context, thread, reset, time)
    else
      assert {:ok, _} = HalC2.Mcp.Tools.interrupt(id, %{}, "parent-agent")
      finish_stop(context, thread, reset, time)
    end
  end

  defp finish_stop(context, thread, reset, time) do
    id = World.thread_id(context, thread)
    World.await_row(id, &(&1["lastErrorClass"] == "usage_limit"))
    Map.merge(context, %{limit_reset: reset, limit_time: time, current: thread, thread: thread})
  end

  step ~r/^the user stops "(?<thread>[^"]+)" (?<where>mid-reply|during a tool) after Claude reported a usage limit that resets at (?<time>\d{1,2}:\d{2})$/,
       %{args: [thread, where, time]} = context do
    reason = if where == "mid-reply", do: "aborted_streaming", else: "aborted_tools"
    File.write!(context.limit_flags <> ".stop", "#{div(next_clock(time), 1000)} #{reason}")

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "run.interrupt",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, thread)
      })

    World.await_runs(context, thread, ["interrupted"])
    Map.put(context, :current, thread)
  end

  step "the run is shown as stopped, not failed", context do
    thread = World.current(context)
    assert [%{"status" => "interrupted"}] = World.runs(context, thread)
    row = World.row(context, thread)
    refute row["lastErrorClass"]
    refute row["lastError"]
    context
  end

  step "the user can still choose to resume it at the reset", context do
    thread = World.current(context)
    context = choose_recovery(context, thread, %{"autoResume" => true})

    assert [%{"usageLimitContinuationOfRunId" => _}] =
             resumes(context, thread, context.limit_reset)

    context
  end

  step ~r/^the user stopped "(?<thread>[^"]+)" after it stopped on a usage limit that resets at (?<time>\d{1,2}:\d{2})$/,
       %{args: [thread, time]} = context do
    context
    |> limit_stop(thread, time)
    |> then(
      &World.dispatch(&1, %{"type" => "run.interrupt", "threadId" => World.thread_id(&1, thread)})
    )
    |> elem(1)
  end

  step "Claude stopped {string} on a usage limit that reset four days ago",
       %{args: [thread]} = context do
    reset = System.system_time(:millisecond) - 4 * 86_400_000
    id = World.thread_id(context, thread)

    {{:ok, _}, context} =
      World.send_message(context, thread, "usage limit until #{div(reset, 1000)}")

    World.await_runs(context, thread, ["failed"])
    World.await_row(id, &(&1["lastErrorClass"] == "usage_limit"))
    Map.merge(context, %{limit_reset: reset, limit_time: "00:00", current: thread})
  end

  step "no resume was ever scheduled for it", context do
    refute World.row(context, World.current(context))["limitRecovery"]
    context
  end

  step "{string} is not scheduled to resume", %{args: [thread]} = context do
    id = World.thread_id(context, thread)
    LimitRecovery.sweep()
    row = World.row(context, thread)
    refute row["limitRecovery"] && row["limitRecovery"]["autoResume"]
    assert id
    context
  end

  step "a limit stop whose reset passed an hour ago is still scheduled to resume", context do
    row = World.row(context, World.current(context))
    now = System.system_time(:millisecond)

    thread =
      Map.merge(row, %{
        "usageLimitResetAt" =>
          DateTime.to_iso8601(DateTime.from_unix!(now - 3_600_000, :millisecond)),
        "latestRunCompletedAt" =>
          DateTime.to_iso8601(DateTime.from_unix!(now - 7_200_000, :millisecond)),
        "limitRecovery" => nil
      })

    assert %{"type" => "thread.metadata.update", "limitRecovery" => %{"autoResume" => true}} =
             LimitRecovery.command(thread, true, now)

    context
  end

  step "a newer turn has run on {string} since", %{args: [thread]} = context do
    id = World.thread_id(context, thread)
    stale = World.row(context, thread)
    {{:ok, _}, context} = World.send_message(context, thread, "Let's try something else")
    World.await_runs(context, thread, ["failed", "completed"])
    World.await_row(id, &(&1["status"] != "failed"))
    Map.put(context, :stale_row, stale)
  end

  step "the user settled {string}", %{args: [thread]} = context do
    id = World.thread_id(context, thread)
    {{:ok, _}, context} = World.dispatch(context, %{"type" => "thread.settle", "threadId" => id})
    World.await_row(id, &(&1["settledOverride"] == "settled"))
    context
  end

  step "a usage-limited thread has auto-resume armed", context do
    context
    |> limit_stop("Port tests", "14:00")
    |> choose_recovery("Port tests", %{"autoResume" => true})
  end

  step "the pending auto-resume is disarmed so un-settling later does not unexpectedly start a run",
       context do
    assert {:ok, _} = context.settle_reply
    id = World.thread_id(context, context.thread)
    World.await_row(id, &(&1["settledOverride"] == "settled"))
    refute World.row(context, context.thread)["limitRecovery"]["autoResume"]

    {{:ok, _}, context} =
      World.dispatch(context, %{"type" => "thread.unsettle", "threadId" => id})

    World.await_row(id, &(&1["settledOverride"] != "settled"))
    assert recoveries(context, context.thread, context.limit_reset + 1_000) == []
    context
  end

  step "any recovery request against the settled thread fails with a clear message saying a settled thread cannot configure recovery",
       context do
    id = World.thread_id(context, context.thread)
    {{:ok, _}, context} = World.dispatch(context, %{"type" => "thread.settle", "threadId" => id})
    World.await_row(id, &(&1["settledOverride"] == "settled"))

    for choice <- [%{"autoResume" => true}, %{"snooze" => true}, %{"autoResume" => false}],
        reduce: context do
      context ->
        context = choose_recovery(context, context.thread, choice)
        assert {:error, message, _} = context.reply
        assert message =~ "A settled thread cannot configure recovery"
        context
    end
  end

  step "the choice names a reset time other than {word}", context do
    Map.put(context, :other_reset, true)
  end

  step ~r/^the choice is refused with "(?<message>[^"]+)"$/, %{args: [message]} = context do
    assert {:error, ^message, _} = context.reply
    context
  end

  # --- limited-threads.feature: the automatic resume ---------------------------------

  step ~r/^"(?<thread>[^"]+)" receives the user message "(?<text>[^"]+)" written by the server$/,
       %{args: [_thread, text]} = context do
    assert [%{"text" => ^text, "creationSource" => "server", "createdBy" => "user"}] =
             context.resumed

    context
  end

  step "its turn starts at once", context do
    thread = World.current(context)

    World.await_thread(context, thread, fn state ->
      length(HalC2.StreamState.list(state, "run")) == 2
    end)

    context
  end

  step ~r/^the user snoozed "(?<thread>[^"]+)" until (?<time>\d{1,2}:\d{2})$/,
       %{args: [thread, time]} = context do
    id = World.thread_id(context, thread)
    until = DateTime.to_iso8601(DateTime.from_unix!(clock_at(context, time), :millisecond))

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.snooze",
        "threadId" => id,
        "snoozedUntil" => until
      })

    World.await_row(id, &(&1["snoozedUntil"] != nil))
    Map.put(context, :snooze_end, clock_at(context, time))
  end

  step "{string} does not continue", %{args: [thread]} = context do
    assert context.resumed == []
    refute continued?(context, thread)
    context
  end

  step ~r/^it continues on its own once the snooze ends at (?<time>\d{1,2}:\d{2})$/,
       %{args: [time]} = context do
    continues(context, World.current(context), clock_at(context, time))
  end

  step ~r/^the user switched "(?<thread>[^"]+)" to another agent before (?<time>\d{1,2}:\d{2})$/,
       %{args: [thread, _time]} = context do
    id = World.thread_id(context, thread)

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "provider.switch",
        "threadId" => id,
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
      })

    World.await_row(id, &(&1["modelSelection"]["instanceId"] == "codex"))
    context
  end

  step ~r/^"(?<thread>[^"]+)" (?:started waiting|is waiting) on an approval(?: before (?<time>\d{1,2}:\d{2}))?$/,
       %{args: [thread | _]} = context do
    request(context, thread, "command_execution_approval")
  end

  # A pending runtime request of `kind` on `thread`, once its sidebar row shows it.
  defp request(context, thread, kind) do
    id = "request-#{System.unique_integer([:positive])}"

    context =
      World.put_entity(context, thread, "runtime-request", id, %{
        "s" => %{
          "id" => id,
          "threadId" => World.thread_id(context, thread),
          "status" => "pending",
          "kind" => kind,
          "createdAt" => World.iso_from_now(0)
        }
      })

    World.await_row(World.thread_id(context, thread), &(&1["pendingRuntimeRequest"] != nil))
    context
  end

  step ~r/^the user deleted "(?<thread>[^"]+)" before (?<time>\d{1,2}:\d{2})$/,
       %{args: [thread, _time]} = context do
    id = World.thread_id(context, thread)
    {{:ok, _}, context} = World.dispatch(context, %{"type" => "thread.delete", "threadId" => id})
    context
  end

  step "{string} was snoozed until its limit resets at {word}",
       %{args: [thread, time]} = context do
    context = limit_stop(context, thread, time)
    context = choose_recovery(context, thread, %{"snooze" => true, "autoResume" => false})
    assert World.row(context, thread)["snoozedUntil"] != nil
    context
  end

  step "the user woke {string}", %{args: [thread]} = context do
    id = World.thread_id(context, thread)

    {{:ok, _}, context} =
      World.dispatch(context, %{"type" => "thread.unsnooze", "threadId" => id})

    World.await_row(id, &(&1["snoozedUntil"] == nil))
    context
  end

  step ~r/^the user then snoozed "(?<thread>[^"]+)" until (?<time>\d{1,2}:\d{2})$/,
       %{args: [thread, time]} = context do
    id = World.thread_id(context, thread)
    until = DateTime.to_iso8601(DateTime.from_unix!(clock_at(context, time), :millisecond))

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.snooze",
        "threadId" => id,
        "snoozedUntil" => until
      })

    World.await_row(id, &(JS.epoch_ms(&1["snoozedUntil"]) == clock_at(context, time)))
    Map.put(context, :hand_snooze, clock_at(context, time))
  end

  step "the user turns off snoozing until the reset for {string}", %{args: [thread]} = context do
    choose_recovery(context, thread, %{"snooze" => false, "autoResume" => false})
  end

  step ~r/^"(?<thread>[^"]+)" stays snoozed until (?<time>\d{1,2}:\d{2})$/,
       %{args: [thread, _time]} = context do
    assert JS.epoch_ms(World.row(context, thread)["snoozedUntil"]) == context.hand_snooze
    context
  end

  step "the user also snoozes {string} until the reset without naming the resume option",
       %{args: [thread]} = context do
    row = World.row(context, thread)

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.metadata.update",
        "threadId" => row["id"],
        "limitRecovery" => %{
          "runId" => row["latestRunId"],
          "resetAt" => row["usageLimitResetAt"],
          "snooze" => true
        }
      })

    context
  end

  step "it is still scheduled to resume at {word}", %{args: [time]} = context do
    row = World.row(context, World.current(context))
    assert row["limitRecovery"]["autoResume"] == true
    assert JS.epoch_ms(row["limitRecovery"]["resetAt"]) == next_clock(time)
    context
  end

  # --- limited-threads.feature: delegated subagents ------------------------------------

  # The agent in the thread delegates a task while its turn runs; the subagent stops on the
  # limit, and the caller's turn is stopped so it can be put away, letting the task's
  # result it queued run.
  step ~r/^the subagent of a delegated task stopped on a usage limit that resets at (?<time>\d{1,2}:\d{2})(?: and is set to resume at the reset)?$/,
       %{args: [time]} = context do
    caller = World.current(context)
    caller_id = World.thread_id(context, caller)
    reset = next_clock(time)
    {{:ok, _}, context} = World.send_message(context, caller, "wait for it")
    World.await_runs(context, caller, ["running"])

    assert {:ok, %{"taskId" => task}} =
             World.mcp_tool(
               context,
               caller,
               "delegate_task",
               %{"task" => "usage limit until #{div(reset, 1000)}", "mode" => "async"},
               "claudeAgent"
             )

    state = World.await_state(context, caller, &HalC2.StreamState.get(&1, "subagent")[task])
    child = HalC2.StreamState.get(state, "subagent")[task]["childThreadId"]
    World.await_row(child, &(&1["lastErrorClass"] == "usage_limit"))

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "run.interrupt",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => caller_id,
        "holdQueue" => false
      })

    World.await_thread(context, caller, fn state ->
      Enum.all?(
        HalC2.StreamState.list(state, "run"),
        &(&1["status"] in ~w(completed failed interrupted cancelled))
      )
    end)

    World.await_row(caller_id, &(&1["activeRunId"] == nil))

    context
    |> put_in([:threads, "subagent"], child)
    |> Map.merge(%{limit_reset: reset, limit_time: time, caller: caller, task_id: task})
  end

  # The caller's own turn completes while its subagent waits, so the result has a turn to
  # start; auto-resume is on before the subagent stops, and a sweep arms it.
  step "the subagent of a delegated task stopped on a usage limit and is set to resume at the reset",
       context do
    Mc.ensure(HalC2.Settings)
    write_settings(context, %{"autoResumeLimitedThreads" => true})
    caller = World.current(context)
    reset = (div(System.system_time(:millisecond), 1000) + 7200) * 1000
    {{:ok, _}, context} = World.send_message(context, caller, "hold the turn")
    World.await_runs(context, caller, ["running"])

    assert {:ok, %{"taskId" => task}} =
             World.mcp_tool(
               context,
               caller,
               "delegate_task",
               %{"task" => "usage limit until #{div(reset, 1000)}", "mode" => "async"},
               "claudeAgent"
             )

    state = World.await_state(context, caller, &HalC2.StreamState.get(&1, "subagent")[task])
    child = HalC2.StreamState.get(state, "subagent")[task]["childThreadId"]
    World.await_row(child, &(&1["lastErrorClass"] == "usage_limit"))
    World.open_gate(context, "turn-released")

    World.await_thread(context, caller, fn state ->
      Enum.any?(HalC2.StreamState.list(state, "run"), &(&1["status"] == "completed"))
    end)

    LimitRecovery.sweep()
    World.await_row(child, &(&1["limitRecovery"]["autoResume"] == true))

    context
    |> put_in([:threads, "subagent"], child)
    |> Map.merge(%{limit_reset: reset, caller: caller, task_id: task})
  end

  # The app-server's answer to a rate-limits read; the turn that stops says nothing of it.
  step "Codex gives the reset of a usage limit only when asked", context do
    reset = div(System.system_time(:second), 60) * 60 + 7200
    path = Path.join(context.mc.home, "limits.json")
    primary = %{"usedPercent" => 100, "windowDurationMins" => 300, "resetsAt" => reset}
    File.write!(path, JSON.encode!(%{"limitId" => "codex", "primary" => primary}))
    World.put_env("FAKE_CODEX_LIMITS_FILE", path)
    Map.put(context, :limit_reset, reset * 1000)
  end

  step "a delegated Codex task stops on that limit", context do
    Mc.ensure(HalC2.Settings)
    write_settings(context, %{"autoResumeLimitedThreads" => true})
    caller = World.current(context)
    {{:ok, _}, context} = World.send_message(context, caller, "hold the turn")
    World.await_runs(context, caller, ["running"])

    assert {:ok, %{"taskId" => task}} =
             World.mcp_tool(
               context,
               caller,
               "delegate_task",
               %{
                 "task" => "unreported limit",
                 "mode" => "async",
                 "target" => %{"providerInstanceId" => "codex"}
               },
               "claudeAgent"
             )

    state = World.await_state(context, caller, &HalC2.StreamState.get(&1, "subagent")[task])
    child = HalC2.StreamState.get(state, "subagent")[task]["childThreadId"]
    context = put_in(context, [:threads, "subagent"], child)
    World.await_runs(context, "subagent", ["failed"])
    World.open_gate(context, "turn-released")

    World.await_thread(context, caller, fn state ->
      Enum.any?(HalC2.StreamState.list(state, "run"), &(&1["status"] == "completed"))
    end)

    Map.merge(context, %{caller: caller, task_id: task})
  end

  # The caller is told as the child's run ends, so its stream is waited on until the task
  # is either told or armed to resume.
  step "the task waits for the reset and its caller is told nothing", context do
    %{caller: caller, task_id: task_id, limit_reset: reset} = context

    told = fn ->
      for %{"delegatedCompletion" => %{}} = message <-
            HalC2.StreamState.list(World.stream(context, caller), "message"),
          do: message["text"]
    end

    World.await_thread(context, "subagent", fn state ->
      told.() != [] or
        Enum.any?(HalC2.StreamState.list(state, "thread"), &(&1["limitRecovery"] != nil))
    end)

    assert told.() == []

    assert {:ok, %{"status" => "running", "workState" => "waiting_for_usage_limit"} = status} =
             World.mcp_tool(context, caller, "task_status", %{"taskId" => task_id}, "claudeAgent")

    assert JS.epoch_ms(status["resumesAt"]) == reset
    assert length(HalC2.StreamState.list(World.stream(context, caller), "run")) == 1

    # The sweep reads the child's sidebar row.
    World.await_row(
      World.thread_id(context, "subagent"),
      &(&1["limitRecovery"]["autoResume"] == true)
    )

    context
  end

  step "it continues on its own at the reset and finishes", context do
    assert resumes(context, "subagent", context.limit_reset - 1) == []
    context = continues(context, "subagent", context.limit_reset)
    World.await_runs(context, "subagent", ["failed", "completed"])
    context
  end

  # The one result the caller hears, in a turn of its own, is the resumed run's answer:
  # not the limit that paused it.
  step "the task's result is delivered to the thread that delegated it", context do
    %{task_id: task_id, caller: caller} = context
    id = "message:delegate-result:#{task_id}"

    [_, resumed] =
      context
      |> World.stream("subagent")
      |> HalC2.StreamState.list("run")
      |> Enum.sort_by(& &1["ordinal"])

    [answer | _] =
      for message <- HalC2.StreamState.list(World.stream(context, "subagent"), "message"),
          message["role"] == "assistant" and message["runId"] == resumed["id"],
          do: message["text"]

    state =
      World.await_state(context, caller, fn state ->
        message = HalC2.StreamState.get(state, "message")[id]
        run = message && HalC2.StreamState.get(state, "run")[message["runId"]]
        run["status"] == "completed"
      end)

    assert %{"status" => "completed", "completionDelivery" => %{"state" => delivery}} =
             HalC2.StreamState.get(state, "subagent")[task_id]

    assert delivery in ~w(delivered acknowledged)

    assert [%{"id" => ^id, "text" => text}] =
             for(
               message <- HalC2.StreamState.list(state, "message"),
               message["delegatedCompletion"] != nil,
               do: message
             )

    assert text =~ answer
    refute text =~ "Usage limit reached"
    assert length(HalC2.StreamState.list(state, "run")) == 2
    context
  end

  step "the user turned on snoozing for limited threads", context do
    Mc.ensure(HalC2.Settings)
    write_settings(context, %{"snoozeLimitedThreads" => true})
    assert HalC2.Settings.settings()["snoozeLimitedThreads"] == true
    context
  end

  step "the user turns on auto-resume and snoozing for limited threads", context do
    Mc.ensure(HalC2.Settings)
    on = %{"autoResumeLimitedThreads" => true, "snoozeLimitedThreads" => true}
    write_settings(context, on)
    assert Map.take(HalC2.Settings.settings(), Map.keys(on)) == on
    context
  end

  step ~r/^the thread that delegated it is (?<state>archived|deleted|settled)$/,
       %{args: [put_away]} = context do
    id = World.thread_id(context, context.caller)
    type = %{"archived" => "thread.archive", "deleted" => "thread.delete"}[put_away]
    type = type || "thread.settle"
    {{:ok, _}, context} = World.dispatch(context, %{"type" => type, "threadId" => id})

    World.await_row(
      id,
      &(&1["archivedAt"] != nil or &1["deletedAt"] != nil or &1["settledOverride"] == "settled")
    )

    context
  end

  step ~r/^the subagent is not armed to continue at (?<time>\d{1,2}:\d{2})$/,
       %{args: [time]} = context do
    at = next_clock(time)

    for now <- [System.system_time(:millisecond), at - 1, at, at + 60_000],
        do: assert(recoveries(context, "subagent", now) == [])

    row = World.row(context, "subagent")
    assert row["lastErrorClass"] == "usage_limit"
    refute row["limitRecovery"]
    refute row["snoozedUntil"]
    refute continued?(context, "subagent")
    context
  end

  step ~r/^the user unarchives the thread that delegated it before (?<time>\d{1,2}:\d{2})$/,
       %{args: [_time]} = context do
    id = World.thread_id(context, context.caller)
    # Nothing arms the subagent while its caller is archived.
    assert recoveries(context, "subagent", System.system_time(:millisecond)) == []

    {{:ok, _}, context} =
      World.dispatch(context, %{"type" => "thread.unarchive", "threadId" => id})

    World.await_row(id, &(&1["archivedAt"] == nil))
    context
  end

  step ~r/^the subagent continues on its own at (?<time>\d{1,2}:\d{2})$/,
       %{args: [time]} = context do
    at = next_clock(time)
    # The sweep arms it now, and its reset is not here yet.
    assert [%{"type" => "thread.metadata.update"}] =
             recoveries(context, "subagent", System.system_time(:millisecond))

    World.await_row(
      World.thread_id(context, "subagent"),
      &(&1["limitRecovery"]["autoResume"] == true)
    )

    assert resumes(context, "subagent", at - 1) == []
    continues(context, "subagent", at)
  end

  # --- limited-threads.feature: a resume cut off by a restart ------------------------

  # The sweep arms the stopped thread, sends its resume at the reset, and the agent
  # answers it.
  step ~r/^"(?<thread>[^"]+)" sent its automatic resume at (?<time>\d{1,2}:\d{2})$/,
       %{args: [thread, time]} = context do
    context = limit_stop(context, thread, time)
    id = World.thread_id(context, thread)
    at = next_clock(time)
    assert [%{"type" => "thread.metadata.update"}] = recoveries(context, thread, at - 60_000)
    World.await_row(id, &(&1["limitRecovery"]["autoResume"] == true))
    assert [%{"usageLimitContinuationOfRunId" => limited}] = resumes(context, thread, at)

    state =
      World.await_thread(context, thread, fn state ->
        case state |> HalC2.StreamState.list("run") |> Enum.sort_by(& &1["ordinal"]) do
          [%{"id" => ^limited}, %{"status" => "completed"}] -> true
          _ -> false
        end
      end)

    [_, resume] = state |> HalC2.StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])
    Map.merge(context, %{clock: at, resume_run: resume})
  end

  # The MC stops with the resume sent but not started, as it records the run in that
  # moment: the agent never saw it.
  step "the MC restarts before the agent starts that resume", context do
    thread = context.thread
    run = context.resume_run
    assert continuations(context, thread) == 1

    World.put_entity(context, thread, "run", run["id"], %{
      "s" => %{"status" => "starting", "startedAt" => nil, "completedAt" => nil}
    })

    World.put_entity(context, thread, "run-attempt", run["activeAttemptId"], %{
      "s" => %{"status" => "pending", "providerTurnId" => nil, "completedAt" => nil}
    })

    Map.merge(context, %{mc: Mc.restart(context.mc), clients: %{}})
  end

  step ~r/^"(?<thread>[^"]+)" continues on its own$/, %{args: [thread]} = context do
    id = context.resume_run["id"]

    state =
      World.await_thread(context, thread, fn state ->
        HalC2.StreamState.get(state, "run")[id]["status"] in ~w(completed failed interrupted cancelled)
      end)

    assert %{"status" => "completed", "startedAt" => started} =
             HalC2.StreamState.get(state, "run")[id]

    assert started

    # It went out again as the run it was; the sweep sends no other.
    assert resumes(context, thread, context.clock) == []
    assert length(World.entities(context, thread, "run")) == 2
    context
  end

  step "its timeline shows one continuation message", context do
    assert continuations(context, context.thread) == 1
    context
  end

  # The MC starts again after the agent answered the resume: nothing goes out again.
  step "a resume the agent had already started is not sent again", context do
    thread = context.thread
    context = Map.merge(context, %{mc: Mc.restart(context.mc), clients: %{}})
    runs = World.entities(context, thread, "run")
    assert length(runs) == 2
    assert Enum.all?(runs, &(&1["status"] in ~w(failed completed)))
    assert resumes(context, thread, context.clock) == []
    assert continuations(context, thread) == 1
    context
  end

  defp continuations(context, thread) do
    context
    |> World.stream(thread)
    |> HalC2.StreamState.list("message")
    |> Enum.count(&(&1["role"] == "user" and &1["text"] == "Continue where you left off."))
  end

  # Every command a sweep at `at` dispatches for the thread.
  defp recoveries(context, thread, at) do
    id = World.thread_id(context, thread)
    for %{"threadId" => ^id} = command <- LimitRecovery.sweep(at), do: command
  end

  # The fake Claude stops on a limit resetting at the epoch its message names.
  defp limit_stop(context, thread, time) do
    reset = next_clock(time)

    {{:ok, _}, context} =
      World.send_message(context, thread, "usage limit until #{div(reset, 1000)}")

    World.await_runs(context, thread, ["failed"])
    World.await_row(World.thread_id(context, thread), &(&1["lastErrorClass"] == "usage_limit"))
    Map.merge(context, %{limit_reset: reset, limit_time: time, current: thread, thread: thread})
  end

  # The choice names the stop as the thread shows it, or the one a newer turn has since
  # replaced, or a reset time that is not the stop's.
  defp choose_recovery(context, thread, choice) do
    row = context[:stale_row] || World.row(context, thread)

    reset =
      if context[:other_reset],
        do: shifted(row["usageLimitResetAt"]),
        else: row["usageLimitResetAt"]

    {reply, context} =
      World.dispatch(context, %{
        "type" => "thread.metadata.update",
        "threadId" => row["id"],
        "limitRecovery" => Map.merge(%{"runId" => row["latestRunId"], "resetAt" => reset}, choice)
      })

    if match?({:ok, _}, reply),
      do: World.await_row(row["id"], &(&1["limitRecovery"]["autoResume"] == choice["autoResume"]))

    Map.put(context, :reply, reply)
  end

  defp shifted(iso),
    do: DateTime.to_iso8601(DateTime.from_unix!(JS.epoch_ms(iso) + 3_600_000, :millisecond))

  # The continuation messages a sweep at `at` sends to the thread.
  defp resumes(context, thread, at) do
    id = World.thread_id(context, thread)

    for %{"type" => "message.dispatch", "threadId" => ^id} = command <- LimitRecovery.sweep(at),
        do: command
  end

  defp continues(context, thread, at) do
    assert [%{"usageLimitContinuationOfRunId" => run_id}] = resumes(context, thread, at)

    World.await_thread(context, thread, fn state ->
      runs = state |> HalC2.StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])
      length(runs) == 2 and hd(runs)["id"] == run_id
    end)

    assert continued?(context, thread)
    # A second sweep sends nothing more.
    assert resumes(context, thread, at) == []
    context
  end

  defp user_messages(context) do
    context
    |> World.stream(World.current(context))
    |> HalC2.StreamState.list("message")
    |> Enum.filter(&(&1["role"] == "user"))
    |> Enum.sort_by(& &1["createdAt"])
  end

  defp runs(context) do
    context
    |> World.stream(World.current(context))
    |> HalC2.StreamState.list("run")
    |> Enum.sort_by(& &1["ordinal"])
  end

  defp continued?(context, thread) do
    context
    |> World.stream(thread)
    |> HalC2.StreamState.list("message")
    |> Enum.any?(&(&1["role"] == "user" and &1["text"] == "Continue where you left off."))
  end

  # The next time the wall clock (UTC) shows `time`, at least a minute ahead.
  defp next_clock(time) do
    [hour, minute] = time |> String.split(":") |> Enum.map(&String.to_integer/1)
    now = System.system_time(:millisecond)

    today =
      Date.utc_today()
      |> DateTime.new!(Time.new!(hour, minute, 0))
      |> DateTime.to_unix(:millisecond)

    if today > now + 60_000, do: today, else: today + 24 * 60 * 60 * 1_000
  end

  # `time` on the day of the scenario's reset.
  defp clock_at(context, time) do
    minutes = fn t ->
      [hour, minute] = t |> String.split(":") |> Enum.map(&String.to_integer/1)
      hour * 60 + minute
    end

    context.limit_reset + (minutes.(time) - minutes.(context.limit_time)) * 60_000
  end

  defp pad(time), do: String.pad_leading(time, 5, "0")

  # --- fork-and-lineage.feature ------------------------------------------------------
  # The fake agents answer "where are we" with the native thread the turn ran on and
  # whether handed-off history (and merged work) came ahead of the message.

  step "a connected environment with the thread {string} whose last agent run finished",
       %{args: [title]} = context do
    context
    |> World.agents()
    |> World.create_project("shop")
    |> World.create_thread(title)
    |> then(&World.put_client(&1, World.client(&1)))
    |> World.finished_turns(title, ["hello"])
    |> Map.put(:current, title)
  end

  step "a client forks {string}", %{args: [source]} = context do
    client_fork(context, source, %{})
  end

  step ~r/^a client forks "(?<source>[^"]+)" at its (?<nth>first|second|third) run with the title "(?<title>[^"]+)"$/,
       %{args: [source, nth, title]} = context do
    run = Enum.at(finished_runs(context, source), ordinal(nth))
    client_fork(context, source, %{"title" => title, "sourcePoint" => run_point(run)})
  end

  step "a client forks {string} at the running run", %{args: [source]} = context do
    run = context |> World.runs(source) |> Enum.find(&(&1["status"] == "running"))
    assert run, "no running run in #{source}"
    client_fork(context, source, %{"sourcePoint" => run_point(run)})
  end

  step "a new thread {string} exists", %{args: [title]} = context do
    assert {:ok, _} = context.reply
    row = World.await_row(context.fork_id, & &1)
    assert row["title"] == title
    context |> put_in([:threads, title], context.fork_id) |> Map.put(:current, title)
  end

  step "it holds the history of {string} up to its last finished run",
       %{args: [source]} = context do
    assert conversation(context, World.current(context)) == conversation(context, source)
    context
  end

  step "{string} has three finished runs", %{args: [title]} = context do
    done = length(finished_runs(context, title))
    context = World.finished_turns(context, title, Enum.map(done..2//1, &"step #{&1 + 1}"))
    assert length(finished_runs(context, title)) == 3
    context
  end

  step ~r/^the thread "(?<title>[^"]+)" holds the history through the (?<nth>first|second|third) run only$/,
       %{args: [title, nth]} = context do
    assert {:ok, _} = context.reply
    context = put_in(context, [:threads, title], context.fork_id)
    [source] = Map.keys(context.threads) -- [title]
    through = Enum.take(finished_runs(context, source), ordinal(nth) + 1)
    assert World.thread(context, title)["title"] == title
    assert conversation(context, title) == conversation(context, source, through)
    context
  end

  step "the agent is still working in {string}", %{args: [title]} = context do
    World.working_thread(context, title)
  end

  step "the fork is rejected because only finished runs can be used", context do
    assert {:error, message, _} = context.reply
    assert message =~ "only finished runs can be used"
    target = HalC2.Streams.Server.state(HalC2.Streams.ensure(context.fork_id))
    assert HalC2.StreamState.list(target, "thread") == []
    context
  end

  step "the thread {string} has no finished runs", %{args: [title]} = context do
    context = World.create_thread(context, title)
    assert finished_runs(context, title) == []
    context
  end

  step "the fork is rejected with {string}", %{args: [message]} = context do
    assert {:error, ^message, _} = context.reply
    context
  end

  step "no agent session is started for the fork", context do
    assert {:ok, _} = context.reply
    context = put_in(context, [:threads, "fork"], context.fork_id)
    state = World.await_thread(context, "fork", &(HalC2.StreamState.list(&1, "thread") != []))
    assert HalC2.StreamState.list(state, "provider-session") == []
    assert Registry.lookup(HalC2.Codex.Registry, context.fork_id) == []
    assert Enum.all?(HalC2.StreamState.list(state, "run"), &(&1["status"] == "completed"))
    context
  end

  step "the fork's context is carried over when its first message is sent", context do
    context = put_in(context, [:threads, "fork"], context.fork_id)
    {reply, state} = ask_where(context, "fork", "Codex")
    assert reply =~ ~r/^on forked-native-thread-1-at-native-turn-1 history False/

    assert [%{"status" => "consumed", "resolution" => %{"strategy" => "native_fork"}}] =
             HalC2.StreamState.list(state, "context-transfer")

    context
  end

  step "{string} ran on Codex", %{args: [title]} = context do
    assert context |> finished_runs(title) |> Enum.map(& &1["providerInstanceId"]) |> Enum.uniq() ==
             ["codex"]

    context
  end

  step ~r/^the user sends the first message in a fork of "(?<source>[^"]+)" on (?<agent>Codex|Claude)$/,
       %{args: [source, agent]} = context do
    context = World.fork_thread(context, source, "#{source} fork")
    {reply, state} = ask_where(context, "#{source} fork", agent)
    Map.merge(context, %{where: reply, fork_state: state, current: "#{source} fork"})
  end

  step "the agent continues from its own copy of the conversation", context do
    assert context.where =~ ~r/^on forked-native-thread-1-at-native-turn-1 history False/

    assert [%{"resolution" => %{"strategy" => "native_fork"}}] =
             HalC2.StreamState.list(context.fork_state, "context-transfer")

    context
  end

  step "Claude receives a transcript of the history ahead of the message", context do
    if World.fakes_feature?(context) do
      title = World.current_thread(context)

      sent =
        for entry <- World.provider_log(context, "claude"),
            content = get_in(entry, ["in", "message", "content"]),
            content != nil,
            # A message with attachments comes as content blocks.
            do:
              if(is_binary(content),
                do: content,
                else: Enum.map_join(content, &(&1["text"] || ""))
              )

      text =
        Enum.find(sent, &String.ends_with?(&1, "where are we")) ||
          flunk("Claude got #{inspect(sent)}")

      assert [_, rest] = String.split(text, "<conversation_history>", parts: 2)
      assert rest =~ "User: hello"
      assert Enum.any?(World.replies(context, title), &(&1 =~ "history True"))
      context
    else
      assert context.where =~ "history True"

      assert [%{"strategy" => "full_thread_summary", "summaryText" => summary}] =
               HalC2.StreamState.list(context.fork_state, "context-handoff")

      assert summary =~ "User: hello"
      assert summary =~ "Assistant: Hello from codex"
      context
    end
  end

  step "{string} has more history than fits in a handoff", %{args: [title]} = context do
    World.finished_turns(context, title, [
      "oldest " <> String.duplicate("x", 70_000),
      "newest work"
    ])
  end

  step "the user sends the first message in a fork on another agent", context do
    source = World.current(context)
    context = World.fork_thread(context, source, "#{source} fork")
    {reply, state} = ask_where(context, "#{source} fork", "Claude")
    Map.merge(context, %{where: reply, fork_state: state})
  end

  step "the first request and the newest work are kept whole", context do
    assert context.where =~ "history True"

    assert [%{"summaryText" => summary}] =
             HalC2.StreamState.list(context.fork_state, "context-handoff")

    assert "[This history is condensed to fit." <> _ = summary
    assert String.length(summary) <= 60_000
    assert summary =~ ~r/^## Run 1[^\n]*\n\nUser: hello\n/m

    assert summary =~
             ~r/User: newest work\n\n(Command: [^\n]+\n[^\n]+\n[^\n]+\n\n)?Assistant: [^\n]+\z/

    Map.put(context, :kept, summary)
  end

  step "the request that does not fit is cut in its middle where it says so", context do
    assert [request] =
             for(
               block <- String.split(context.kept, "\n\n"),
               block =~ ~r/\AUser: oldest /,
               do: block
             )

    assert_kept_or_cut(request, "User: oldest " <> String.duplicate("x", 70_000))
    assert request =~ "characters cut here"
    context
  end

  step "the first message of {string} has the file {string} attached",
       %{args: [title, name]} = context do
    [message | _] = messages(context, title)

    id =
      "#{HalC2.Attachments.thread_segment(World.thread_id(context, title))}-#{HalC2.Environment.uuid4()}"

    File.mkdir_p!(HalC2.Attachments.dir())
    File.write!(Path.join(HalC2.Attachments.dir(), id <> Path.extname(name)), "the notes")

    file = %{
      "type" => "file",
      "id" => id,
      "name" => name,
      "mimeType" => "text/plain",
      "sizeBytes" => 9
    }

    # As a send writes it: on the message, and on the turn item the timeline shows.
    item = "turn-item:user:#{message["id"]}"

    assert World.stream(context, title)
           |> HalC2.StreamState.get("turn-item")
           |> Map.has_key?(item)

    context
    |> World.put_entity(title, "message", message["id"], %{"s" => %{"attachments" => [file]}})
    |> World.put_entity(title, "turn-item", item, %{"s" => %{"attachments" => [file]}})
    |> Map.put(:attached, file)
  end

  # The timeline reads a message's files from its turn item.
  step "{string} still opens from the timeline of {string}", %{args: [name, fork]} = context do
    assert [file] =
             for(
               %{"type" => "user_message"} = item <-
                 HalC2.StreamState.list(World.stream(context, fork), "turn-item"),
               file <- item["attachments"] || [],
               do: file
             )

    assert file["name"] == name

    assert String.starts_with?(
             file["id"],
             HalC2.Attachments.thread_segment(World.thread_id(context, fork)) <> "-"
           )

    assert File.read!(HalC2.Attachments.path(file)) == "the notes"
    context
  end

  # A full disk: neither a link nor a copy can be made.
  step "the disk takes no more files", context do
    dir = HalC2.Attachments.dir()
    File.chmod!(dir, 0o555)
    ExUnit.Callbacks.on_exit(fn -> File.chmod(dir, 0o755) end)
    context
  end

  step "the fork is rejected because the files its messages carry could not be copied",
       context do
    assert {:error, "The fork could not copy the files its messages carry: " <> _, _} =
             context.reply

    target = HalC2.Streams.Server.state(HalC2.Streams.ensure(context.fork_id))
    assert HalC2.StreamState.list(target, "thread") == []
    context
  end

  step "no copy of {string} is left behind", context do
    File.chmod!(HalC2.Attachments.dir(), 0o755)
    prefix = HalC2.Attachments.thread_segment(context.fork_id) <> "-"
    assert Enum.filter(File.ls!(HalC2.Attachments.dir()), &String.starts_with?(&1, prefix)) == []
    assert HalC2.Attachments.path(context.attached)
    context
  end

  step "{string} in {string} still holds what was attached", %{args: [name, fork]} = context do
    assert [file] =
             for(
               message <- messages(context, fork),
               file <- message["attachments"] || [],
               do: file
             )

    assert file["name"] == name
    assert File.read!(HalC2.Attachments.path(file)) == "the notes"
    context
  end

  step "{string} still holds its history", %{args: [fork]} = context do
    assert World.thread(context, fork)["deletedAt"] == nil
    assert [%{"text" => "hello"} | _] = messages(context, fork)
    assert Enum.map(finished_runs(context, fork), & &1["status"]) == ["completed"]
    context
  end

  step ~r/^"(?<fork>[^"]+)" is a fork of "(?<source>[^"]+)" with a finished run$/,
       %{args: [fork, source]} = context do
    context |> World.fork_thread(source, fork) |> World.finished_turns(fork, ["write fork.txt"])
  end

  step ~r/^a client merges "(?<fork>[^"]+)" back into "(?<source>[^"]+)"$/,
       %{args: [fork, source]} = context do
    merge_back(context, fork, source)
  end

  step "the next message in {string} carries a summary of the work done in {string}",
       %{args: [source, fork]} = context do
    assert {:ok, _} = context.reply
    {reply, state} = ask_where(context, source, "Codex")
    assert reply =~ "merged True"

    assert [%{"strategy" => "fork_delta_summary", "summaryText" => summary}] =
             HalC2.StreamState.list(state, "context-handoff")

    assert summary =~ "User: write fork.txt"
    refute summary =~ "User: hello"

    assert World.thread(context, fork)["lineage"]["parentThreadId"] ==
             World.thread_id(context, source)

    context
  end

  step ~r/^the merge is rejected because "(?<other>[^"]+)" is not a fork of "(?<source>[^"]+)"$/,
       %{args: [other, source]} = context do
    assert {:error, message, _} = context.reply

    assert message ==
             "Thread #{World.thread_id(context, other)} is not a fork of #{World.thread_id(context, source)}."

    assert World.stream(context, source) |> HalC2.StreamState.list("context-transfer") == []
    context
  end

  step ~r/^"(?<fork>[^"]+)" was merged back into "(?<source>[^"]+)" but no message has been sent since$/,
       %{args: [fork, source]} = context do
    context =
      context
      |> World.fork_thread(source, fork)
      |> World.finished_turns(fork, ["write fork.txt"])
      |> merge_back(fork, source)

    assert {:ok, _} = context.reply
    Map.put(context, :merged_into, source)
  end

  step ~r/^"(?<fork>[^"]+)" is merged back again after more work$/, %{args: [fork]} = context do
    context =
      context
      |> World.finished_turns(fork, ["write more.txt"])
      |> merge_back(fork, context.merged_into)

    assert {:ok, _} = context.reply
    context
  end

  step "only the newer merge is carried with the next message", context do
    {reply, state} = ask_where(context, context.merged_into, "Codex")
    assert reply =~ "merged True"

    assert ["consumed", "superseded"] =
             state
             |> HalC2.StreamState.list("context-transfer")
             |> Enum.map(& &1["status"])
             |> Enum.sort()

    assert [%{"summaryText" => summary}] = HalC2.StreamState.list(state, "context-handoff")
    assert summary =~ "User: write more.txt"
    context
  end

  step ~r/^the user switches "(?<title>[^"]+)" (?:back )?to (?<agent>Codex|Claude) and sends a message$/,
       %{args: [title, agent]} = context do
    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "provider.switch",
        "threadId" => World.thread_id(context, title),
        "modelSelection" => model(agent)
      })

    {reply, state} = ask_where(context, title, nil)
    Map.merge(context, %{where: reply, current: title, switched_state: state})
  end

  step "Claude receives the conversation so far ahead of the message", context do
    assert context.where =~ ~r/^resumed at None fork False history True/

    assert List.last(finished_runs(context, World.current(context)))["providerInstanceId"] ==
             "claudeAgent"

    context
  end

  step "{string} ran on Codex and then on Claude", %{args: [title]} = context do
    context = World.finished_turns(context, title, [])

    {{:ok, _}, context} =
      World.send_message(context, title, "claude work", %{"modelSelection" => model("Claude")})

    World.await_runs(context, title, ["completed", "completed"])

    assert context |> finished_runs(title) |> Enum.map(& &1["providerInstanceId"]) ==
             ["codex", "claudeAgent"]

    context
  end

  step "Codex resumes its own conversation", context do
    [first | _] = World.codex_requests(context, "turn/start")
    assert context.where =~ ~r/^on #{first["threadId"]} history True/
    context
  end

  step "receives only what happened while Claude was working", context do
    input = List.last(World.codex_requests(context, "turn/start"))["input"]
    text = Enum.map_join(input, "\n", &(&1["text"] || ""))
    assert text =~ "User: claude work"
    assert text =~ "Assistant: Hello from claude"
    refute text =~ "User: hello"
    context
  end

  defp client_fork(context, source, fields) do
    id = "th-fork-#{System.unique_integer([:positive])}"

    {reply, context} =
      World.dispatch(
        context,
        Map.merge(
          %{
            "type" => "thread.fork",
            "sourceThreadId" => World.thread_id(context, source),
            "targetThreadId" => id
          },
          fields
        )
      )

    Map.merge(context, %{reply: reply, fork_id: id})
  end

  defp merge_back(context, fork, source) do
    {reply, context} =
      World.dispatch(context, %{
        "type" => "thread.merge_back",
        "createdBy" => "user",
        "sourceThreadId" => World.thread_id(context, fork),
        "targetThreadId" => World.thread_id(context, source)
      })

    Map.put(context, :reply, reply)
  end

  # Sends "where are we" (on `agent`, or the thread's own) and returns the agent's
  # answer with the thread's state once it finished.
  defp ask_where(context, title, agent) do
    extra = if agent, do: %{"modelSelection" => model(agent)}, else: %{}
    done = length(World.runs(context, title))
    {{:ok, _}, context} = World.send_message(context, title, "where are we", extra)

    state =
      World.await_thread(context, title, fn state ->
        runs = HalC2.StreamState.list(state, "run")
        length(runs) == done + 1 and Enum.all?(runs, &(&1["status"] == "completed"))
      end)

    reply =
      state
      |> HalC2.StreamState.list("message")
      |> Enum.filter(&(&1["role"] == "assistant"))
      |> Enum.max_by(& &1["createdAt"])

    {reply["text"], state}
  end

  defp model("Codex"), do: %{"instanceId" => "codex", "model" => "gpt-5.4"}
  defp model("Claude"), do: %{"instanceId" => "claudeAgent", "model" => "claude-haiku-4-5"}

  defp finished_runs(context, title),
    do: context |> World.runs(title) |> Enum.filter(&(&1["status"] == "completed"))

  defp run_point(run), do: %{"type" => "run", "runId" => run["id"]}

  defp ordinal("first"), do: 0
  defp ordinal("second"), do: 1
  defp ordinal("third"), do: 2

  defp messages(context, title) do
    context
    |> World.stream(title)
    |> HalC2.StreamState.list("message")
    |> Enum.sort_by(&{&1["createdAt"], &1["role"] != "user"})
  end

  # The conversation as `{role, text}` in order, for the given runs of the thread (all by default).
  defp conversation(context, title, runs \\ nil) do
    ids = runs && MapSet.new(runs, & &1["id"])

    for message <- messages(context, title),
        ids == nil or MapSet.member?(ids, message["runId"]),
        do: {message["role"], message["text"]}
  end

  # --- worktree-setup.feature -----------------------------------------------------------
  # The launch waits until the scenario's Givens have shaped the project and the
  # workspace strategy (`context.setup`); the first step that needs the setup
  # running launches it. Snapshots the test process receives are kept in order in
  # `context.snapshots`.

  step "the project {string} has a setup script", %{args: [title]} = context do
    context
    |> World.create_project(title)
    |> Map.put(:setup_script, %{
      "id" => "setup",
      "name" => "Setup",
      "command" => "echo installing packages && echo linking",
      "icon" => "configure",
      "runOnWorktreeCreate" => true,
      "async" => false
    })
  end

  step "the user started the thread {string} in a new worktree from {string}",
       %{args: [title, base]} = context do
    id = "th-#{World.slug(title)}-#{System.unique_integer([:positive])}"

    context
    |> World.thread_worktrees()
    |> World.agents()
    |> World.title_generator()
    |> put_in([:threads, title], id)
    |> Map.merge(%{
      current: title,
      setup: %{"type" => "worktree", "baseRef" => base},
      snapshots: []
    })
  end

  step "the environment prepares the worktree", context do
    context |> prepare() |> await_setup(&(&1["phase"] != "running")) |> elem(1)
  end

  step "it fetches {string} when asked, checks out the worktree and runs the setup script",
       %{args: [base]} = context do
    {final, context} = await_setup(context, &(&1["phase"] != "running"))
    assert %{"phase" => "done", "baseRef" => ^base, "worktreePath" => path} = final

    assert statuses(final) == %{
             "fetch" => "skipped",
             "checkout" => "done",
             "setup-script" => "done",
             "agent" => "done"
           }

    root = World.project(context).root
    assert World.git!(path, ~w(rev-parse HEAD)) == World.git!(root, ["rev-parse", base])
    context
  end

  step "the agent starts only after those steps finish", context do
    first = Enum.find(context.snapshots, &(statuses(&1)["agent"] != "pending"))

    assert Map.drop(statuses(first), ["agent"])
           |> Map.values()
           |> Enum.all?(&(&1 in ~w(done skipped)))

    World.await_runs(context, World.current(context), ["completed"])

    assert List.last(World.codex_requests(context, "thread/start"))["cwd"] ==
             first["worktreePath"]

    context
  end

  step "the worktree is checked out", context do
    {snapshot, context} =
      context |> prepare() |> await_setup(&(statuses(&1)["checkout"] == "done"))

    Map.merge(context, %{checked_out: snapshot, worktree_path: snapshot["worktreePath"]})
  end

  step "it is on a temporary branch", context do
    assert context.checked_out["branch"] =~ ~r"^hal-c2/[0-9a-f]{8}$"
    context
  end

  step "the branch is renamed from the first message in the background", context do
    temporary = context.checked_out["branch"]

    state =
      World.await_thread(context, World.current(context), fn state ->
        branch = HalC2.StreamState.list(state, "thread") |> hd() |> Map.get("branch")
        branch not in [nil, temporary]
      end)

    branch = hd(HalC2.StreamState.list(state, "thread"))["branch"]
    assert World.git!(context.worktree_path, ~w(branch --show-current)) == branch
    assert [prompt] = branch_prompts(context)
    assert prompt =~ context.setup_text
    context
  end

  step "a client is watching the setup of {string}", %{args: [title]} = context do
    shape = %{
      "type" => "worktreeSetup",
      "mc" => Atom.to_string(node()),
      "threadId" => World.thread_id(context, title)
    }

    client = context |> World.client() |> Mc.sub(7, shape)
    {%{"event" => nil}, client} = Mc.await(client, &(&1["t"] == "worktreeSetup"))
    World.put_client(context, client)
  end

  step "the setup moves from checkout to the setup script", context do
    context |> prepare() |> await_setup(&(statuses(&1)["setup-script"] != "pending")) |> elem(1)
  end

  step "the client sees the new step and the last lines of its output", context do
    event = &(&1["t"] == "worktreeSetup" and &1["event"] != nil)
    stage = &Enum.find(&1["event"]["stages"], fn stage -> stage["id"] == "setup-script" end)
    client = World.client(context)

    {_moved, client} =
      Mc.await(
        client,
        &(event.(&1) and statuses(&1["event"])["checkout"] == "done" and
            stage.(&1)["status"] == "running"),
        10_000
      )

    {_output, client} =
      Mc.await(client, &(event.(&1) and "linking" in stage.(&1)["tail"]), 10_000)

    World.put_client(context, client)
  end

  step "the setup script is still running", context do
    {snapshot, context} =
      context
      |> put_in([:setup_script, "command"], "echo installing packages && sleep 60")
      |> prepare()
      |> await_setup(&(statuses(&1)["setup-script"] == "running"))

    Map.put(context, :worktree_path, snapshot["worktreePath"])
  end

  step "the thread's first run is cancelled", context do
    assert {:ok, %{"cancelled" => true}} = context.reply
    World.await_runs(context, World.current(context), ["cancelled"])
    assert World.setup_result(context, World.current(context))["phase"] == "cancelled"
    context
  end

  step "the agent has started working in {string}", %{args: [title]} = context do
    {snapshot, context} = context |> prepare() |> await_setup(&(&1["phase"] == "done"))
    assert statuses(snapshot)["agent"] == "done"
    World.await_runs(context, title, ["completed"])
    Map.put(context, :worktree_path, snapshot["worktreePath"])
  end

  step "the user tries to cancel the setup", context do
    {reply, context} =
      World.call(context, "worktreeSetup.cancel", %{
        "threadId" => World.thread_id(context, World.current(context))
      })

    assert File.dir?(context.worktree_path)
    Map.put(context, :reply, reply)
  end

  step "the worktree for {string} was prepared", %{args: [title]} = context do
    {snapshot, context} = context |> prepare() |> await_setup(&(&1["phase"] == "done"))
    World.await_runs(context, title, ["completed"])
    Map.put(context, :worktree_path, snapshot["worktreePath"])
  end

  # Setup progress is held by `HalC2.WorktreeSetup`, which the MC starts afresh.
  step "the environment restarts", context do
    ExUnit.Callbacks.stop_supervised(HalC2.WorktreeSetup)
    %{context | mc: Mc.restart(context.mc), clients: %{}} |> World.thread_worktrees()
  end

  step "{string} shows no setup progress", %{args: [title]} = context do
    shape = %{
      "type" => "worktreeSetup",
      "mc" => Atom.to_string(node()),
      "threadId" => World.thread_id(context, title)
    }

    client = context |> World.client() |> Mc.sub(8, shape)
    {frame, client} = Mc.await(client, &(&1["t"] == "worktreeSetup"))
    assert frame["event"] == nil
    assert World.thread(context, title)["worktreePath"] == context.worktree_path
    World.put_client(context, client)
  end

  step "the user did not ask to start from origin", context do
    root = World.project(context).root
    origin = Mc.tmp_dir(context.mc, "origin")
    World.git!(origin, ~w(init -q --bare -b main))
    World.git!(root, ["remote", "add", "origin", origin])
    World.git!(root, ~w(push -q origin main))
    put_in(context, [:setup, "startFromOrigin"], false)
  end

  step "the project has no \"origin\" remote", context do
    assert World.git!(World.project(context).root, ~w(remote)) == ""
    put_in(context, [:setup, "startFromOrigin"], true)
  end

  step "the project has no script to run on new worktrees", context do
    Map.put(context, :setup_script, nil)
  end

  step ~r/^the (?<step>fetch|setup script) step is shown as skipped$/,
       %{args: [step]} = context do
    {final, context} = await_setup(context, &(&1["phase"] != "running"))
    assert statuses(final)[stage_id(step)] == "skipped"
    Map.put(context, :skipped, stage_id(step))
  end

  step "the remaining steps still run", context do
    {final, context} = await_setup(context, &(&1["phase"] != "running"))
    assert final["phase"] == "done"
    ran = ["checkout", "agent" | if(context.skipped == "fetch", do: ["setup-script"], else: [])]
    assert Map.take(statuses(final), ran) |> Map.values() |> Enum.all?(&(&1 == "done"))
    # A ceiling for a whole fake turn on a busy machine, not a wait.
    World.await_runs(context, World.current(context), ["completed"], 30_000)
    context
  end

  step "the user asked to start from origin", context do
    put_in(context, [:setup, "startFromOrigin"], true)
  end

  step "\"origin\" has no branch {string}", %{args: [branch]} = context do
    root = World.project(context).root
    origin = Mc.tmp_dir(context.mc, "origin")
    World.git!(origin, ~w(init -q --bare -b main))
    World.git!(root, ["remote", "add", "origin", origin])
    World.git!(root, ~w(push -q origin main:elsewhere))
    assert World.git!(root, ["ls-remote", "--heads", "origin", branch]) == ""
    context
  end

  # Also the source-control scenarios', which follow their setup with `World.await_setup/3`.
  step "the worktree starts from the local {string}", %{args: [branch]} = context do
    settled = &(&1["phase"] != "running")

    {final, context} =
      if Map.has_key?(context, :snapshots),
        do: await_setup(context, settled),
        else: World.await_setup(context, settled)

    assert %{"phase" => "done", "worktreePath" => path} = final
    assert statuses(final)["fetch"] == "done"
    root = World.project(context).root
    assert World.git!(path, ~w(rev-parse HEAD)) == World.git!(root, ["rev-parse", branch])
    context
  end

  step "the user named the branch {string} for the new worktree", %{args: [branch]} = context do
    put_in(context, [:setup, "branch"], branch)
  end

  step "it is on {string}", %{args: [branch]} = context do
    assert context.checked_out["branch"] == branch
    assert World.git!(context.worktree_path, ~w(branch --show-current)) == branch
    context
  end

  step "the branch is not renamed later", context do
    {final, context} = await_setup(context, &(&1["phase"] != "running"))
    World.await_runs(context, World.current(context), ["completed"])
    assert World.git!(context.worktree_path, ~w(branch --show-current)) == final["branch"]
    assert World.thread(context, World.current(context))["branch"] == final["branch"]
    assert branch_prompts(context) == []
    context
  end

  # The Background's script waits for a line once it has printed, so its terminal is
  # still there to open (a script that went well closes it).
  step "the setup script starts", context do
    context =
      if context[:startup_question],
        do: context,
        else:
          put_in(
            context,
            [:setup_script, "command"],
            "echo installing packages && echo linking && read go"
          )

    {snapshot, context} = context |> prepare() |> await_setup(&(&1["setupScript"] != nil))
    Map.merge(context, %{started: snapshot, worktree_path: snapshot["worktreePath"]})
  end

  step "it runs in the worktree in a terminal named {string} on {string}",
       %{args: [terminal, title]} = context do
    assert context.started["threadId"] == World.thread_id(context, title)
    assert %{"terminalId" => ^terminal, "name" => "Setup"} = context.started["setupScript"]
    Map.put(context, :setup_terminal, terminal)
  end

  step "the user can open that terminal to follow it", context do
    shape = %{
      "type" => "terminal",
      "mc" => Atom.to_string(node()),
      "input" => %{
        "threadId" => World.thread_id(context, World.current(context)),
        "terminalId" => context.setup_terminal
      }
    }

    client = context |> World.client() |> Mc.sub(9, shape)

    {%{"event" => %{"snapshot" => snapshot}}, client} =
      Mc.await(client, &(&1["t"] == "terminal" and &1["event"]["type"] == "snapshot"))

    assert snapshot["cwd"] == context.worktree_path

    client =
      if snapshot["history"] =~ "linking" do
        client
      else
        {_, client} =
          Mc.await(
            client,
            &(&1["t"] == "terminal" and &1["event"]["type"] == "output" and
                &1["event"]["data"] =~ "linking"),
            10_000
          )

        client
      end

    id = World.thread_id(context, World.current(context))
    write = %{"threadId" => id, "terminalId" => context.setup_terminal, "data" => "\n"}
    assert {:ok, _} = HalC2.Terminal.write(write)
    World.put_client(context, client)
  end

  step "the setup script records {string} and {string}", %{args: [first, second]} = context do
    put_in(context, [:setup_script, "command"], ~s(echo "$#{first} $#{second}" > seen.txt))
  end

  step "the setup script saw the project folder and the new worktree", context do
    {final, context} = await_setup(context, &(&1["phase"] != "running"))
    path = final["worktreePath"]
    root = World.project(context).root
    assert File.read!(Path.join(path, "seen.txt")) == "#{root} #{path}\n"
    context
  end

  step "the setup script must finish before the agent starts", context do
    put_in(context, [:setup_script, "async"], false)
  end

  step "the setup script exits with 1", context do
    context
    |> put_in([:setup_script, "command"], "echo installing packages && (exit 1)")
    |> prepare()
    |> await_setup(&(&1["phase"] != "running"))
    |> elem(1)
  end

  step "the setup script runs alongside the agent", context do
    put_in(context, [:setup_script, "async"], true)
  end

  # The script is awaited only once the agent is released, so its failure lands after.
  step "the setup script exits with 1 after the agent started", context do
    {final, context} =
      context
      |> put_in([:setup_script, "command"], "echo installing packages && (exit 1)")
      |> prepare()
      |> await_setup(&(&1["phase"] != "running"))

    agent = Enum.find_index(context.snapshots, &(statuses(&1)["agent"] == "done"))
    failed = Enum.find_index(context.snapshots, &(statuses(&1)["setup-script"] == "failed"))
    assert agent != nil and failed != nil and agent < failed
    Map.put(context, :final, final)
  end

  step "the setup script step is shown as failed with {string}", %{args: [detail]} = context do
    stage = Enum.find(context.final["stages"], &(&1["id"] == "setup-script"))
    assert %{"status" => "failed", "detail" => ^detail} = stage
    context
  end

  step "the agent keeps working in {string}", %{args: [title]} = context do
    assert %{"phase" => "done", "error" => nil} = context.final
    World.await_runs(context, title, ["completed"])
    assert World.codex_requests(context, "turn/start") != []
    context
  end

  # Git keeps its record of each worktree in a folder there. A project outside git would be
  # refused before its setup (`HalC2.WorktreeSetup.check_launch/2`).
  step "the worktree cannot be created", context do
    path = Path.join(World.project(context).root, ".git/worktrees")
    refute File.exists?(path)
    File.write!(path, "")
    context
  end

  # With no terminal service the script has nowhere to run.
  step "the setup script cannot be started", context do
    :ok = ExUnit.Callbacks.stop_supervised(HalC2.Terminal.Supervisor)
    context
  end

  step "the agent cannot be started", context do
    Application.put_env(:hal_c2, :codex_command, ["sh", "-c", "exit 1"])
    context
  end

  step "the thread's first run fails", context do
    World.await_runs(context, World.current(context), ["failed"])
    context
  end

  # Launches the thread in a new worktree once, with the script the Givens chose,
  # watching its setup from the test process.
  # --- a shell startup that asks something -----------------------------------------

  # `sh -i` reads `$ENV` as it starts: this one asks its question and waits for a line.
  step "the user's shell startup asks {string}", %{args: [question]} = context do
    path = Path.join(Mc.tmp_dir(context.mc, "startup"), "env.sh")

    File.write!(path, """
    printf '%s ' '#{question}'
    read answer
    echo "startup read: $answer"
    """)

    World.put_env("SHELL", "/bin/sh")
    World.put_env("ENV", path)

    context
    |> put_in([:setup_script, "command"], "echo ran > setup-ran.txt")
    |> Map.put(:startup_question, question)
  end

  step "the setup command is not typed while that question is open", context do
    {snapshot, context} =
      await_setup(
        context,
        &(script_tail(&1) |> Enum.any?(fn l -> l =~ context.startup_question end))
      )

    assert snapshot["phase"] == "running"
    assert statuses(snapshot)["setup-script"] == "running"
    assert statuses(snapshot)["agent"] == "pending"
    refute File.exists?(Path.join(context.worktree_path, "setup-ran.txt"))
    Map.put(context, :asking, snapshot)
  end

  step "the setup output shows the question, and the user can open the setup terminal to answer it",
       context do
    assert List.last(script_tail(context.asking)) =~ context.startup_question
    id = World.thread_id(context, World.current(context))
    assert [_] = Registry.lookup(HalC2.Terminal.Registry, {id, "setup"})
    context
  end

  step "the user answers the startup question", context do
    id = World.thread_id(context, World.current(context))

    assert {:ok, _} =
             HalC2.Terminal.write(%{"threadId" => id, "terminalId" => "setup", "data" => "n\n"})

    context
  end

  step "the setup script runs and its completion is reported", context do
    {snapshot, context} = await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["phase"] == "done"
    stage = Enum.find(snapshot["stages"], &(&1["id"] == "setup-script"))
    assert %{"status" => "done", "detail" => "exited with 0"} = stage
    # The startup read the user's answer, not the setup command.
    assert File.read!(Path.join(snapshot["worktreePath"], "setup-ran.txt")) == "ran\n"
    refute Enum.any?(stage["tail"] || [], &(&1 =~ context.startup_question))
    World.await_runs(context, World.current(context), ["completed"], 30_000)
    context
  end

  # The script waits for a line, so its shell is caught running before it ends.
  step "the setup script ran in the terminal {string} and exited with 0",
       %{args: [terminal]} = context do
    {snapshot, context} =
      context
      |> put_in([:setup_script, "command"], "read go && echo went")
      |> prepare()
      |> await_setup(&(&1["setupScript"] != nil))

    id = World.thread_id(context, World.current(context))
    assert snapshot["setupScript"]["terminalId"] == terminal
    [{shell, _}] = Registry.lookup(HalC2.Terminal.Registry, {id, terminal})
    write = %{"threadId" => id, "terminalId" => terminal, "data" => "\n"}
    assert {:ok, _} = HalC2.Terminal.write(write)

    {snapshot, context} = await_setup(context, &(statuses(&1)["setup-script"] in ~w(done failed)))
    assert statuses(snapshot)["setup-script"] == "done"
    Map.put(context, :setup_shell, shell)
  end

  # The script's stage is done only once its shell is gone.
  step "the {string} terminal is closed", context do
    refute Process.alive?(context.setup_shell)
    context
  end

  step "the setup shell exits before it is ready for a command", context do
    path = Path.join(Mc.tmp_dir(context.mc, "startup"), "env.sh")
    File.write!(path, "echo 'startup gave up'\nexit 3\n")
    World.put_env("SHELL", "/bin/sh")
    World.put_env("ENV", path)
    put_in(context, [:setup_script, "command"], "echo ran > setup-ran.txt")
  end

  step "the setup script was about to start", context do
    {snapshot, context} = context |> prepare() |> await_setup(&(&1["phase"] != "running"))
    Map.put(context, :ended, snapshot)
  end

  step "nothing is typed and the setup reports no exit code", context do
    stage = Enum.find(context.ended["stages"], &(&1["id"] == "setup-script"))
    assert %{"status" => "failed", "detail" => "exited with no exit code"} = stage
    # What the startup said before it exited stays, as the reason.
    assert stage["tail"] == ["startup gave up"]
    refute File.exists?(Path.join(context.ended["worktreePath"], "setup-ran.txt"))
    context
  end

  # --- the first turn and what is sent while the setup runs ---------------------------

  step "a new worktree thread whose setup script runs alongside the agent", context do
    put_in(context, [:setup_script, "async"], true)
  end

  step "the agent starts its first turn", context do
    {snapshot, context} = context |> prepare() |> await_setup(&(&1["phase"] != "running"))
    assert snapshot["phase"] == "done"
    Map.put(context, :final, snapshot)
  end

  step "the thread stays on its worktree and branch", context do
    title = World.current(context)
    path = context.final["worktreePath"]
    World.await_runs(context, title, ["completed"], 30_000)
    thread = World.thread(context, title)
    assert thread["worktreePath"] == path and File.dir?(path)
    assert thread["branch"] == World.git!(path, ~w(branch --show-current))
    assert List.last(World.codex_requests(context, "thread/start"))["cwd"] == path
    context
  end

  step "the first turn completes", context do
    World.await_runs(context, World.current(context), ["completed"], 30_000)
    assert [_] = World.codex_requests(context, "turn/start")
    context
  end

  # The setup script waits for a line, so the setup is caught before the agent starts.
  step "a new worktree thread is still checking out its worktree or running a setup script it must wait for",
       context do
    {snapshot, context} =
      context
      |> put_in([:setup_script, "command"], "read go && echo set up")
      |> prepare()
      |> await_setup(&(statuses(&1)["setup-script"] == "running"))

    Map.put(context, :worktree_path, snapshot["worktreePath"])
  end

  step("the user sends a follow-up", context, do: send_follow_up(context))
  step("the follow-up is queued", context, do: queued_follow_up(context))

  step "it starts by itself after the first turn finishes", context do
    id = World.thread_id(context, World.current(context))
    write = %{"threadId" => id, "terminalId" => "setup", "data" => "\n"}
    assert {:ok, _} = HalC2.Terminal.write(write)
    follows_first_turn(context)
  end

  # The fetch the setup starts with waits on a fifo that `origin`'s upload-pack reads
  # first, so the follow-up is queued before the worktree is made.
  step("a follow-up is queued behind a worktree thread's setup", context,
    do: context |> gated_setup() |> send_follow_up() |> queued_follow_up()
  )

  defp gated_setup(context) do
    root = World.project(context).root
    dir = Mc.tmp_dir(context.mc, "origin")
    origin = Path.join(dir, "origin.git")
    World.git!(dir, ["init", "-q", "--bare", "-b", "main", origin])
    World.git!(root, ["remote", "add", "origin", origin])
    World.git!(root, ~w(push -q origin main))
    [gate, reached] = for name <- ~w(gate reached), do: Path.join(dir, name)
    {_, 0} = System.cmd("mkfifo", [gate, reached])
    pack = Path.join(dir, "upload-pack.sh")

    File.write!(pack, """
    #!/bin/sh
    echo reached > #{sh(reached)}
    read _ < #{sh(gate)}
    exec git-upload-pack "$@"
    """)

    File.chmod!(pack, 0o755)
    World.git!(root, ["config", "remote.origin.uploadpack", pack])

    {_snapshot, context} =
      context
      |> put_in([:setup, "startFromOrigin"], true)
      |> prepare()
      |> await_setup(&(statuses(&1)["fetch"] == "running"))

    # The fetch is at the gate, so whoever opens it is not left waiting for a reader.
    HalC2.Test.Fifo.read!(reached)
    Map.put(context, :gate, gate)
  end

  step(
    ~r/^the setup (?<ends>is cancelled|fails) before the worktree exists$/,
    %{args: [ends]} = context,
    do: end_setup(context, ends)
  )

  defp end_setup(context, ends) do
    root = World.project(context).root
    gate = context.gate

    case ends do
      "is cancelled" ->
        id = World.thread_id(context, World.current(context))
        {reply, context} = World.call(context, "worktreeSetup.cancel", %{"threadId" => id})
        assert {:ok, %{"cancelled" => true}} = reply
        # The fetch may be gone with the setup; its gate is opened apart for one that is not.
        spawn_link(fn -> File.write!(gate, "go\n") end)
        Map.put(context, :ended, "cancelled")

      "fails" ->
        File.rename!(Path.join(root, ".git"), Path.join(root, ".git-away"))
        File.write!(gate, "go\n")
        {snapshot, context} = await_setup(context, &(&1["phase"] != "running"))
        assert %{"phase" => "failed", "worktreePath" => nil} = snapshot
        File.rename!(Path.join(root, ".git-away"), Path.join(root, ".git"))
        World.git!(root, ~w(config --unset remote.origin.uploadpack))
        Map.put(context, :ended, "failed")
    end
  end

  step "the follow-up is held instead of running in the project's own checkout", context do
    ended = context.ended

    assert [%{"status" => ^ended}, %{"status" => "queued", "queueHeld" => true}] =
             World.runs(context, World.current(context))

    assert World.codex_requests(context, "turn/start") == []
    assert World.codex_requests(context, "thread/start") == []
    context
  end

  step "the user retries the setup", context do
    id = World.thread_id(context, World.current(context))
    context = %{context | snapshots: []}
    {reply, context} = World.call(context, "worktreeSetup.retry", %{"threadId" => id})
    assert {:ok, %{"retried" => true}} = reply
    {snapshot, context} = await_setup(context, &(&1["phase"] != "running"))
    assert snapshot["phase"] == "done"
    Map.put(context, :worktree_path, snapshot["worktreePath"])
  end

  step("the follow-up goes after the first turn, in the new worktree", context,
    do: follows_first_turn(context)
  )

  defp send_follow_up(context) do
    title = World.current(context)
    context = World.command(context, World.message_command(context, title, "Also show the tax"))
    assert {:ok, _} = context.reply
    context
  end

  defp queued_follow_up(context) do
    assert [%{"status" => "preparing"}, %{"status" => "queued"}] =
             World.runs(context, World.current(context))

    assert World.codex_requests(context, "turn/start") == []
    context
  end

  # Both turns ran, the follow-up second, in the worktree.
  defp follows_first_turn(context) do
    World.await_runs(context, World.current(context), ["completed", "completed"], 30_000)
    assert [first, second] = World.codex_requests(context, "turn/start")
    refute inspect(first) =~ "Also show the tax"
    assert inspect(second) =~ "Also show the tax"
    path = context.worktree_path
    assert Enum.all?(World.codex_requests(context, "thread/start"), &(&1["cwd"] == path))
    context
  end

  # --- a message sent after the setup ended without a worktree -----------------------

  # One thread whose setup failed, and one whose setup the user stopped.
  step "a new worktree thread's setup was stopped or failed before the worktree was ready",
       context do
    context = context |> gated_setup() |> end_setup("fails")

    {_, context} =
      context
      |> another_setup("Cart rounding")
      |> put_in([:setup_script, "command"], "test -e .ready || sleep 60")
      |> prepare()
      |> await_setup(&(statuses(&1)["setup-script"] == "running"))

    id = World.thread_id(context, "Cart rounding")
    {reply, context} = World.call(context, "worktreeSetup.cancel", %{"threadId" => id})
    assert {:ok, %{"cancelled" => true}} = reply
    Map.put(context, :without_worktree, %{"Cart totals" => 2, "Cart rounding" => 1})
  end

  defp another_setup(context, title) do
    context
    |> put_in([:threads, title], "th-#{World.slug(title)}-#{System.unique_integer([:positive])}")
    |> put_in([:setup, "startFromOrigin"], false)
    |> Map.merge(%{current: title, snapshots: [], launched: false})
  end

  # --- a worktree folder that lost its checkout --------------------------------------

  # What a removal cut short leaves: no `.git`, one of the branch's files gone, and what
  # the user has there.
  step "a worktree thread's folder on disk lost its {string} checkout metadata",
       %{args: [".git"]} = context do
    context = context |> World.providers() |> World.worktree_thread("Cart taxes")
    context = context |> Map.put(:lost_checkout, context.worktree) |> lose_checkout()
    File.rm!(Path.join(context.lost_checkout.path, "README.md"))
    context
  end

  step "the user sends a turn in that thread", context do
    World.finish_turn(context, "Cart taxes", "write tax.txt", 15_000)
    context
  end

  step "the MC recreates the missing worktree checkout before running the turn", context do
    %{path: path, branch: branch} = context.lost_checkout
    assert [%{"status" => "completed"}] = World.runs(context, "Cart taxes")
    # The folder is a checkout's top, not a folder inside another one.
    assert World.git!(path, ~w(rev-parse --show-prefix)) == ""
    assert World.git!(path, ~w(symbolic-ref --short HEAD)) == branch
    assert [%{"cwd" => ^path}] = World.codex_requests(context, "thread/start")
    # The turn found the branch's files there, and the user's own as they were.
    assert File.exists?(Path.join(path, "README.md"))
    assert File.read!(Path.join(path, "mine.txt")) == "unsaved\n"

    ref =
      HalC2.Checkpoint.ref(HalC2.Checkpoint.scope_id(World.thread_id(context, "Cart taxes")), 0)

    assert World.git!(path, ["ls-tree", "--name-only", ref]) =~ "README.md"
    context
  end

  # With the cleanup rules at their widest: the thread idle past them, and merged.
  step "archiving a thread whose path is a non-git leftover folder does not delete that folder",
       context do
    context =
      context
      |> World.update_settings(%{
        "storageCleanup" => %{"worktreeAfterDays" => 1, "worktreeKeepWhen" => "tracked-changes"}
      })
      |> World.worktree_thread("Cart leftovers")
      |> World.patch_thread("Cart leftovers", %{"createdAt" => World.iso_from_now(-World.days(9))})

    context = context |> Map.put(:lost_checkout, context.worktree) |> lose_checkout()
    path = context.lost_checkout.path
    before = path |> File.ls!() |> Enum.sort()
    id = World.thread_id(context, "Cart leftovers")
    {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => id})
    World.await_row(id, &(&1["archivedAt"] != nil))

    context = World.start_storage_cleanup(context)
    :ok = HalC2.StorageCleanup.sweep()

    assert %{"outcome" => "kept"} =
             Enum.find(HalC2.StorageCleanup.report(), &(&1["path"] == path))

    assert path |> File.ls!() |> Enum.sort() == before
    assert File.read!(Path.join(path, "mine.txt")) == "unsaved\n"
    context
  end

  defp lose_checkout(%{lost_checkout: %{path: path}} = context) do
    File.write!(Path.join(path, "mine.txt"), "unsaved\n")
    File.rm!(Path.join(path, ".git"))
    context
  end

  step "the user sends a fresh message in that thread", context do
    for {title, _} <- context.without_worktree, reduce: context do
      context ->
        context = World.command(context, World.message_command(context, title, "Show the tax"))
        assert {:ok, _} = context.reply
        context
    end
  end

  step "the turn does not run in the project's main checkout", context do
    for {title, _} <- context.without_worktree do
      :ok = HalC2.Orchestration.start_next(World.thread_id(context, title))
      assert %{"status" => "queued", "queueHeld" => true} = List.last(World.runs(context, title))
    end

    assert World.codex_requests(context, "thread/start") == []
    assert World.codex_requests(context, "turn/start") == []
    context
  end

  # Also across a restart of the MC, which keeps no setup. A failed setup's own message
  # runs with the retry, the fresh one after it; a stopped setup's stays stopped.
  step "the thread stays waiting until the user retries worktree setup", context do
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    # Lets the setup script end, in a worktree from "main" or from origin's.
    root = World.project(context).root
    File.write!(Path.join(root, ".ready"), "")
    World.git!(root, ~w(add .ready))
    World.git!(root, ~w(commit -q -m ready))
    World.git!(root, ~w(push -q origin main))

    for {title, turns} <- context.without_worktree, reduce: context do
      context ->
        id = World.thread_id(context, title)

        assert %{"status" => "queued", "queueHeld" => true} =
                 List.last(World.runs(context, title))

        before = World.codex_requests(context, "turn/start")

        assert %{"phase" => "failed", "error" => "This thread has no worktree yet" <> _} =
                 HalC2.WorktreeSetup.subscribe(id, self())

        {reply, context} = World.call(context, "worktreeSetup.retry", %{"threadId" => id})
        assert {:ok, %{"retried" => true}} = reply

        {%{"phase" => "done", "worktreePath" => path}, _} =
          await_setup(%{context | current: title, snapshots: []}, &(&1["phase"] == "done"))

        ran = List.duplicate("completed", turns)
        stopped = List.duplicate("cancelled", 2 - turns)
        World.await_runs(context, title, stopped ++ ran, 30_000)
        turns_run = Enum.drop(World.codex_requests(context, "turn/start"), length(before))
        assert length(turns_run) == turns
        assert inspect(List.last(turns_run)) =~ "Show the tax"
        assert List.last(World.codex_requests(context, "thread/start"))["cwd"] == path
        context
    end
  end

  # --- cancelling while the branch is being named ------------------------------------

  # The writer model never answers, so the rename is still asking for a name while the
  # setup script runs; `HalC2.WorktreeSetup` holds the rename's process.
  step "the temporary branch is still being renamed from the first message", context do
    World.put_env("FAKE_TEXT_HANG", "1")

    {snapshot, context} =
      context
      |> put_in([:setup_script, "command"], "echo installing packages && sleep 60")
      |> prepare()
      |> await_setup(&(statuses(&1)["setup-script"] == "running"))

    id = World.thread_id(context, World.current(context))
    naming = :sys.get_state(HalC2.WorktreeSetup).setups[id].naming
    assert is_pid(naming) and Process.alive?(naming)

    Map.merge(context, %{
      worktree_path: snapshot["worktreePath"],
      temporary: snapshot["branch"],
      naming: {naming, Process.monitor(naming)}
    })
  end

  step "the rename is stopped before the worktree is removed", context do
    assert {:ok, %{"cancelled" => true}} = context.reply
    {naming, ref} = context.naming
    # The cancel answers once the worktree is gone, and stops the rename before that.
    assert_received {:DOWN, ^ref, :process, ^naming, _}
    refute File.exists?(context.worktree_path)
    context
  end

  step "the thread is left with no worktree and no renamed branch", context do
    World.await_runs(context, World.current(context), ["cancelled"])
    thread = World.thread(context, World.current(context))
    assert thread["worktreePath"] == nil
    assert thread["branch"] == nil
    root = World.project(context).root
    assert World.git!(root, ["branch", "--format=%(refname:short)"]) == "main"
    context
  end

  # --- the agent waits for the branch's name -----------------------------------------

  # The writer holds its answer until the setup script is done, so only the wait for the
  # name can keep the agent from starting before it.
  step "the user starts a new worktree thread whose generated branch name is {string}",
       %{args: [branch]} = context do
    [started, hold] = for name <- ~w(naming held), do: Path.join(context.mc.home, name)
    for pipe <- [started, hold], do: {_, 0} = System.cmd("mkfifo", [pipe])
    World.put_env("FAKE_TEXT_ANSWER", JSON.encode!(%{"branch" => branch}))
    World.put_env("FAKE_TEXT_STARTED", started)
    World.put_env("FAKE_TEXT_HOLD", hold)
    context = prepare(context)
    HalC2.Test.Fifo.read!(started)
    Map.put(context, :naming_hold, hold)
  end

  step "workspace preparation runs", context do
    {%{"branch" => temporary}, context} =
      await_setup(context, &(statuses(&1)["setup-script"] == "done"))

    assert HalC2.WorktreeSetup.temporary?(temporary)
    {_, 0} = System.cmd("sh", ["-c", "echo go > \"$0\"", context.naming_hold])
    {%{"phase" => "done"} = final, context} = await_setup(context, &(&1["phase"] != "running"))
    Map.put(context, :worktree_path, final["worktreePath"])
  end

  step "the branch rename completes before the agent's first turn starts on {string}",
       %{args: [branch]} = context do
    title = World.current(context)
    World.await_runs(context, title, ["completed"])
    assert World.git!(context.worktree_path, ~w(branch --show-current)) == branch
    assert [%{"cwd" => cwd}] = World.codex_requests(context, "thread/start")
    assert cwd == context.worktree_path

    # In the order the thread's stream took them: its new branch, then its run let go.
    log =
      HalC2.Store.reduce_stream(
        HalC2.Store.path(),
        World.thread_id(context, title),
        0,
        [],
        fn event, acc -> [{event.kind, event.patch} | acc] end
      )
      |> Enum.reverse()

    renamed = Enum.find_index(log, &match?({"thread", %{"s" => %{"branch" => ^branch}}}, &1))

    let_go =
      Enum.find_index(log, fn {kind, patch} ->
        kind == "run" and patch["s"]["status"] not in [nil, "preparing"]
      end)

    assert is_integer(renamed) and is_integer(let_go)
    assert renamed < let_go, "the run was let go before the branch had its name"
    context
  end

  # --- a setup that ends before the agent starts -------------------------------------

  # Git has made the branch and the worktree, and is in the checkout's hook, which passes
  # or fails as the test says. The branch is the thread's own name for it.
  step "the setup created a new branch for {string}", %{args: [title]} = context do
    root = World.project(context).root
    # A branch of the user's, at the commit the setup starts from.
    World.git!(root, ~w(branch feature/tax))
    [started, hold] = for name <- ~w(hook-started hook-hold), do: Path.join(context.mc.home, name)
    for pipe <- [started, hold], do: {_, 0} = System.cmd("mkfifo", [pipe])
    hook = Path.join(root, ".git/hooks/post-checkout")
    File.mkdir_p!(Path.dirname(hook))

    File.write!(hook, """
    #!/bin/sh
    pwd > #{sh(started)}
    read _ < #{sh(hold)}
    exit 1
    """)

    File.chmod!(hook, 0o755)
    context = context |> put_in([:setup, "branch"], "cart-totals") |> prepare()
    path = started |> HalC2.Test.Fifo.read!() |> String.trim()
    assert World.current(context) == title
    assert World.git!(root, ~w(branch --list cart-totals)) =~ "cart-totals"
    Map.merge(context, %{worktree_path: path, hook: hook, hook_hold: hold})
  end

  step "the setup is {word} before the agent starts", %{args: [ended]} = context do
    if ended == "cancelled" do
      id = World.thread_id(context, World.current(context))
      {reply, _} = World.call(context, "worktreeSetup.cancel", %{"threadId" => id})
      assert {:ok, %{"cancelled" => true}} = reply
    else
      File.write!(context.hook_hold, "go\n")
    end

    {%{"phase" => ^ended}, context} = await_setup(context, &(&1["phase"] != "running"))
    context
  end

  step "the worktree and the branch it created are both removed", context do
    root = World.project(context).root
    refute File.exists?(context.worktree_path)

    assert World.git!(root, ~w(worktree list --porcelain))
           |> String.split("worktree ")
           |> length() == 2

    assert World.git!(root, ~w(branch --list cart-totals)) == ""
    assert World.codex_requests(context, "thread/start") == []
    context
  end

  # Another setup, for a branch of the user's that points where the setup starts.
  step "a branch the user already had is never deleted", context do
    File.rm!(context.hook)
    root = World.project(context).root
    at = World.git!(root, ~w(rev-parse feature/tax))

    {snapshot, context} =
      context
      |> another_setup("Cart taxes")
      |> put_in([:setup, "branch"], "feature/tax")
      |> prepare()
      |> await_setup(&(&1["phase"] != "running"))

    assert %{"phase" => "failed", "error" => error} = snapshot
    assert error =~ "a branch named 'feature/tax' already exists"
    assert World.git!(root, ~w(rev-parse feature/tax)) == at
    context
  end

  # --- a base branch that is not there -----------------------------------------------

  step "the user starts a new worktree thread from the missing branch {string}",
       %{args: [base]} = context do
    context |> put_in([:setup, "baseRef"], base) |> prepare()
  end

  step "the launch error says the base branch {string} was not found",
       %{args: [base]} = context do
    {%{"phase" => "failed", "error" => error}, context} =
      await_setup(context, &(&1["phase"] != "running"))

    assert error == "Could not create the worktree: the base branch \"#{base}\" was not found."
    [run] = World.runs(context, World.current(context))
    assert run["status"] == "failed"
    context
  end

  defp prepare(%{launched: true} = context), do: context

  defp prepare(context) do
    project = World.project(context)
    title = World.current(context)
    id = World.thread_id(context, title)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => project.id,
        "scripts" => List.wrap(context.setup_script)
      })

    World.await_row(project.id, &(&1["scripts"] == List.wrap(context.setup_script)))
    nil = HalC2.WorktreeSetup.subscribe(id, self())
    text = "Add totals to the cart"

    {{:ok, _}, context} =
      World.launch_thread(context, nil, text, %{
        "threadId" => id,
        "title" => title,
        "workspaceStrategy" => context.setup
      })

    Map.merge(context, %{launched: true, setup_text: text})
  end

  # The first snapshot, in arrival order, for which `done` holds.
  defp await_setup(context, done) do
    case Enum.find(context.snapshots, done) do
      nil ->
        id = World.thread_id(context, World.current(context))

        receive do
          {:hal_c2_worktree_setup, ^id, snapshot} ->
            await_setup(%{context | snapshots: context.snapshots ++ [snapshot]}, done)
        after
          15_000 -> flunk("the setup never got there: #{inspect(List.last(context.snapshots))}")
        end

      snapshot ->
        {snapshot, context}
    end
  end

  defp statuses(snapshot), do: Map.new(snapshot["stages"], &{&1["id"], &1["status"]})

  defp script_tail(snapshot),
    do: Enum.find(snapshot["stages"], &(&1["id"] == "setup-script"))["tail"] || []

  defp stage_id("fetch"), do: "fetch"
  defp stage_id("setup script"), do: "setup-script"

  defp branch_prompts(context) do
    case File.read(Path.join(context.mc.home, "text-calls.log")) do
      {:ok, log} ->
        for line <- String.split(log, "\n", trim: true),
            %{"prompt" => prompt} = JSON.decode!(line),
            prompt =~ "git branch names",
            do: prompt

      {:error, _} ->
        []
    end
  end

  # --- migration-and-handoffs.feature ---------------------------------------------

  step "the previous server's event log holds the threads {string} and {string}",
       %{args: [a, b]} = context do
    events =
      [
        {"project", "v2-project", "project.created", "2026-09-01T10:00:00.000Z",
         %{
           "projectId" => "v2-project",
           "title" => "legacy shop",
           "workspaceRoot" => "/tmp/legacy-shop"
         }}
      ] ++
        Enum.flat_map([a, b], fn title ->
          id = "v2-#{String.downcase(title)}"
          thread = v2_thread(id, title)

          [
            {"thread", id, "thread.created", "2026-09-01T10:00:00.000Z", thread},
            {"thread", id, "message.sent", "2026-09-01T11:00:00.000Z",
             %{
               "id" => "#{id}-m1",
               "threadId" => id,
               "role" => "user",
               "text" => "#{title} question",
               "createdAt" => "2026-09-01T11:00:00.000Z"
             }},
            {"thread", id, "message.sent", "2026-09-01T11:00:01.000Z",
             %{
               "id" => "#{id}-m2",
               "threadId" => id,
               "role" => "assistant",
               "text" => "#{title} answer",
               "createdAt" => "2026-09-01T11:00:01.000Z"
             }}
          ]
        end)

    v2_log(context, events, [a, b])
  end

  step "the previous server recorded visits to {string}", %{args: [title]} = context do
    id = "v2-#{String.downcase(title)}"
    thread = v2_thread(id, title)

    v2_log(
      context,
      [
        {"thread", id, "thread.created", "2026-09-01T10:00:00.000Z", thread},
        {"thread", id, "message.sent", "2026-09-01T11:00:00.000Z",
         %{
           "id" => "#{id}-m1",
           "threadId" => id,
           "role" => "assistant",
           "text" => "done",
           "createdAt" => "2026-09-01T11:00:00.000Z"
         }},
        {"thread", id, "thread.visited", "2026-09-01T12:00:00.000Z",
         Map.put(thread, "lastVisitedAt", "2026-09-01T12:00:00.000Z")}
      ],
      [title]
    )
  end

  step "the MC imports that log", context do
    {log, titles} = context.v2_log
    assert {:ok, %{streams: streams}} = HalC2.Import.V2.run(log, HalC2.Store)
    assert streams > 0
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    Enum.reduce(titles, context, &put_in(&2, [:threads, &1], "v2-#{String.downcase(&1)}"))
  end

  step "{string} and {string} are listed with their messages, titles and projects",
       %{args: titles} = context do
    for title <- titles do
      assert %{"title" => ^title, "projectId" => "v2-project"} = World.row(context, title)

      assert context
             |> World.stream(title)
             |> HalC2.StreamState.list("message")
             |> Enum.map(& &1["text"])
             |> Enum.sort() ==
               ["#{title} answer", "#{title} question"]
    end

    assert {_kind, %{"title" => "legacy shop"}} = HalC2.Shell.row(node(), "v2-project")
    context
  end

  step "the previous server's log is left unchanged", context do
    {log, _} = context.v2_log
    assert :crypto.hash(:sha256, File.read!(log)) == context.v2_log_hash
    context
  end

  # What the records that cannot be read hold in these scenarios: nothing may repeat it.
  @t3_private "my-secret"

  step "a T3 Code install on this machine holds the threads {string} and {string}",
       %{args: [a, b]} = context do
    home = Path.join(context.mc.home, "t3")
    dir = Path.join(home, "dev")
    root = Path.join(context.mc.home, "legacy-shop")
    File.mkdir_p!(Path.join(dir, "attachments"))
    File.mkdir_p!(Path.join([dir, "logs", "terminals"]))
    File.mkdir_p!(root)
    World.put_env("T3CODE_HOME", home)

    [a_id, b_id] = for title <- [a, b], do: "t3-#{String.downcase(title)}"
    sub = a_id <> "-sub"
    at = "2026-09-01T10:00:00.000Z"

    message = fn id, n, role, text, attachments ->
      {"thread", id, "message.sent", "2026-09-01T11:00:0#{n}.000Z",
       %{
         "id" => "#{id}-m#{n}",
         "threadId" => id,
         "role" => role,
         "text" => text,
         "attachments" => attachments,
         "createdAt" => "2026-09-01T11:00:0#{n}.000Z"
       }}
    end

    thread = fn id, title ->
      {"thread", id, "thread.created", at, Map.put(v2_thread(id, title), "worktreePath", root)}
    end

    image = %{"type" => "image", "id" => "#{a_id}-img", "name" => "cart.png"}

    events = [
      thread.(a_id, a),
      message.(a_id, 1, "user", "#{a} question", [image]),
      message.(a_id, 2, "assistant", "#{a} answer", []),
      {"thread", a_id, "provider-thread.updated", at,
       %{
         "id" => "pt-t3",
         "appThreadId" => a_id,
         "driver" => "codex",
         "status" => "idle",
         "nativeThreadRef" => %{"driver" => "codex", "nativeId" => "thr-t3"}
       }},
      # The turn T3 Code was still running.
      {"thread", a_id, "run.updated", at,
       %{"id" => "run-t3", "threadId" => a_id, "ordinal" => 1, "status" => "running"}},
      thread.(sub, "Look into the cart"),
      message.(sub, 1, "assistant", "The cart rounds twice.", []),
      thread.(b_id, b),
      message.(b_id, 1, "user", "#{b} question", [])
    ]

    File.write!(Path.join([dir, "attachments", "#{a_id}-img.png"]), <<0x89, "PNG t3">>)

    File.write!(
      Path.join([
        dir,
        "logs",
        "terminals",
        "terminal_#{Base.url_encode64(a_id, padding: false)}.log"
      ]),
      "$ make\nbuilt\n"
    )

    context = v2_log(context, events, [a, b], 2, Path.join(dir, "state.sqlite"))
    {log, _} = context.v2_log
    {:ok, db} = Exqlite.Sqlite3.open(log)

    :ok =
      Exqlite.Sqlite3.execute(db, """
      CREATE TABLE projection_projects (
        project_id TEXT, title TEXT, workspace_root TEXT, scripts_json TEXT, deleted_at TEXT);
      CREATE TABLE orchestration_v2_projection_threads (
        thread_id TEXT, project_id TEXT, title TEXT, updated_at TEXT, payload_json TEXT);
      INSERT INTO projection_projects VALUES ('v2-project', 'legacy shop', '#{root}', '[]', NULL);
      INSERT INTO orchestration_v2_projection_threads VALUES
        ('#{a_id}', 'v2-project', '#{a}', '2026-09-01T11:00:02.000Z', '{}'),
        ('#{b_id}', 'v2-project', '#{b}', '2026-09-02T11:00:01.000Z', '{}'),
        ('t3-settled', 'v2-project', 'Done long ago', '2026-09-04T11:00:01.000Z',
         '{"settledOverride":"settled","settledAt":"2026-09-04T12:00:00.000Z"}'),
        ('#{sub}', 'v2-project', 'Look into the cart', '2026-09-03T11:00:01.000Z',
         '{"lineage":{"parentThreadId":"#{a_id}","relationshipToParent":"subagent"}}');
      """)

    :ok = Exqlite.Sqlite3.close(db)

    Map.merge(context, %{
      t3: %{dir: dir, root: root, ids: %{a => a_id, b => b_id}, sub: sub},
      v2_log_hash: :crypto.hash(:sha256, File.read!(log))
    })
  end

  step "the user asks which threads that install holds", context do
    assert {:ok, %{"sources" => sources}} =
             HalC2.Cluster.Command.request(:get, "/api/previous-installs")

    assert [%{"path" => path, "label" => "T3 Code (development)"}] =
             Enum.filter(sources, &(&1["path"] == context.t3.dir))

    {:ok, %{"threads" => offered}} =
      HalC2.Cluster.Command.request(:post, "/api/previous-installs/threads", %{"source" => path})

    Map.put(context, :offered, offered)
  end

  step "{string} and {string} are offered with their project, newest first",
       %{args: titles} = context do
    assert for(
             t <- context.offered,
             not t["settled"],
             do: {t["title"], t["project"], t["imported"]}
           ) ==
             for(title <- titles, do: {title, "legacy shop", false})

    context
  end

  step "a thread that was settled there is offered after them, as settled", context do
    assert %{"title" => "Done long ago", "settled" => true} = List.last(context.offered)
    context
  end

  step "the thread {string}'s subagent ran in is counted with it, not offered on its own",
       %{args: [title]} = context do
    assert for(t <- context.offered, not t["settled"], do: {t["title"], t["subagents"]})
           |> Enum.sort() ==
             Enum.sort(for {t, _} <- context.t3.ids, do: {t, if(t == title, do: 1, else: 0)})

    context
  end

  step "the user imports/imported {string} from that install", %{args: [title]} = context do
    id = context.t3.ids[title]

    test = self()
    input = %{"source" => context.t3.dir, "threadIds" => [id]}

    answer =
      HalC2.Cluster.Command.stream(
        "/api/previous-installs/import",
        input,
        30_000,
        &send(test, {:import_progress, &1})
      )

    context |> Map.put(:t3_answer, answer) |> put_in([:threads, title], id)
  end

  step "the user was shown how far the import was until it was done", context do
    assert_received {:import_progress, %{"stage" => "events", "done" => total, "total" => total}}
                    when total > 0

    # "Alpha" and the thread its subagent ran in.
    assert_received {:import_progress, %{"stage" => "files", "done" => 2, "total" => 2}}
    context
  end

  step "{string} is listed in a new project at the folder it worked in",
       %{args: [title]} = context do
    id = context.t3.ids[title]
    assert {:ok, %{"imported" => [^id], "failed" => []}} = context.t3_answer
    assert %{"title" => ^title, "projectId" => "v2-project"} = World.row(context, title)

    assert %{"title" => "legacy shop", "workspaceRoot" => root} =
             World.await_row("v2-project", & &1)

    assert root == context.t3.root
    context
  end

  step "{string} is listed in {string}", %{args: [title, project]} = context do
    id = context.t3.ids[title]
    assert {:ok, %{"imported" => [^id], "failed" => []}} = context.t3_answer
    here = World.project(context, project)
    assert %{"projectId" => project_id} = World.row(context, title)
    assert project_id == here.id
    assert World.thread(context, title)["worktreePath"] == here.root
    assert HalC2.Shell.row(node(), "v2-project") == nil
    context
  end

  step(
    "{string} has its messages, its subagent's thread, its attachment and its terminal scrollback",
    %{args: [title]} = context,
    do: t3_whole(context, title)
  )

  defp t3_whole(context, title) do
    id = context.t3.ids[title]

    texts =
      for m <- HalC2.StreamState.list(World.stream(context, title), "message"), do: m["text"]

    assert Enum.sort(texts) == ["#{title} answer", "#{title} question"]

    assert {_kind, %{"title" => "Look into the cart"}} = HalC2.Shell.row(node(), context.t3.sub)
    assert File.read!(HalC2.Attachments.path(%{"id" => "#{id}-img"})) == <<0x89, "PNG t3">>
    assert HalC2.Terminal.saved_scrollback(id) == [{"term-1", "$ make\nbuilt\n"}]
    context
  end

  step "{string} keeps its tie to the agent's session, with the turn it was running ended",
       %{args: [title]} = context do
    state = World.stream(context, title)

    assert [%{"nativeThreadRef" => %{"nativeId" => "thr-t3"}}] =
             HalC2.StreamState.list(state, "provider-thread")

    assert [%{"status" => "interrupted"}] = HalC2.StreamState.list(state, "run")
    context
  end

  step "{string} is not imported", %{args: [title]} = context do
    assert HalC2.Shell.row(node(), context.t3.ids[title]) == nil
    context
  end

  step "the install is left unchanged", context do
    {log, _} = context.v2_log
    assert :crypto.hash(:sha256, File.read!(log)) == context.v2_log_hash
    context
  end

  step "the user is told {string} is already here", %{args: [title]} = context do
    id = context.t3.ids[title]

    assert {:ok, %{"imported" => [], "failed" => [%{"id" => ^id, "message" => message}]}} =
             context.t3_answer

    assert message == "It is already here."
    context
  end

  step "that install offers {string} as imported", %{args: [title]} = context do
    assert title in for(t <- t3_offered(context), t["imported"], do: t["title"])
    context
  end

  step "that install does not offer {string} as imported", %{args: [title]} = context do
    offered = t3_offered(context)
    refute title in for(t <- offered, t["imported"], do: t["title"])
    assert title in for(t <- offered, do: t["title"])
    context
  end

  # A directory where the attachment was, which cannot be copied as a file even by
  # root (a mode of 0 would not stop root reading it).
  step "the attachment of {string} cannot be read", %{args: [title]} = context do
    path = t3_attachment(context, title)
    File.rename!(path, t3_kept(context, path))
    File.mkdir!(path)
    context
  end

  step "the attachment of {string} can be read again", %{args: [title]} = context do
    path = t3_attachment(context, title)
    File.rmdir!(path)
    File.rename!(t3_kept(context, path), path)
    context
  end

  # As a newer MC would leave it: same mark, a stage this one has no name for.
  step "the partway mark of {string} is one this MC does not know",
       %{args: [title]} = context do
    key = "import.thread." <> context.t3.ids[title]
    %{} = marks = HalC2.Store.metas(HalC2.Store.path(), "import.thread.")
    [_stage, project] = String.split(marks[key], ":", parts: 2)
    :ok = HalC2.Store.put_meta(key, "future:" <> project)
    context
  end

  step "the user is told {string} was partly imported in a way this MC does not know",
       %{args: [title]} = context do
    assert t3_failure(context, title) =~ "in a way this MC does not know"
    context
  end

  step "the partway mark of {string} is left in place", %{args: [title]} = context do
    key = "import.thread." <> context.t3.ids[title]
    marks = HalC2.Store.metas(HalC2.Store.path(), "import.thread.")
    assert String.starts_with?(marks[key], "future:")
    context
  end

  step "the user is told {string} could not be imported", %{args: [title]} = context do
    id = context.t3.ids[title]

    assert {:ok, %{"imported" => [], "failed" => [%{"id" => ^id, "message" => message}]}} =
             context.t3_answer

    assert message =~ "It could not be read"
    context
  end

  step "{string} holds {int} more messages in that install, the last of which cannot be read",
       %{args: [title, n]} = context do
    id = context.t3.ids[title]
    {log, _} = context.v2_log
    {:ok, db} = Exqlite.Sqlite3.open(log)

    {:ok, stmt} =
      Exqlite.Sqlite3.prepare(db, """
      INSERT INTO orchestration_events (aggregate_kind, stream_id, event_type, payload_json,
        occurred_at, application_event_version)
      VALUES ('thread', ?1, 'message.sent', ?2, ?3, 2)
      """)

    # One transaction: thousands of commits, each synced to disk, outlast the test on a
    # busy disk.
    :ok = Exqlite.Sqlite3.execute(db, "BEGIN")

    for k <- 1..n do
      payload = JSON.encode!(t3_more_message(id, k))
      :ok = Exqlite.Sqlite3.bind(stmt, [id, payload, "2026-09-01T12:00:00.000Z"])
      :done = Exqlite.Sqlite3.step(db, stmt)
    end

    :ok = Exqlite.Sqlite3.execute(db, "COMMIT")
    :ok = Exqlite.Sqlite3.release(db, stmt)
    :ok = Exqlite.Sqlite3.close(db)
    World.break_log(log, id)
    Map.put(context, :t3_more, n)
  end

  step "the last message of {string} in that install can be read again",
       %{args: [_title]} = context do
    {log, _} = context.v2_log
    World.mend_log(log)
    context
  end

  # The thread's stream as the stopped import left it, written to by something else.
  step "{string} is renamed here", %{args: [title]} = context do
    id = context.t3.ids[title]
    patch = HalC2.Patch.diff(%{}, %{"title" => "Renamed here"})
    {:ok, _} = HalC2.Store.append([{:thread, id, [{"thread", id, patch}]}])
    context
  end

  # Counted through the stream's cold rows too: a long thread keeps only its latest
  # runs' messages in memory.
  step "{string} has all {int} of its messages", %{args: [title, n]} = context do
    ids =
      context
      |> World.thread_id(title)
      |> HalC2.Streams.read(fn state ->
        state |> HalC2.StreamState.all("message") |> Enum.map(& &1["id"])
      end)

    assert length(ids) == n
    assert length(Enum.uniq(ids)) == n
    context
  end

  step "the user is told {string} changed here and cannot be continued",
       %{args: [title]} = context do
    id = context.t3.ids[title]

    assert {:ok, %{"imported" => [], "failed" => [%{"id" => ^id, "message" => message}]}} =
             context.t3_answer

    assert message =~ "changed here after its import stopped"
    context
  end

  step "the more messages of {string} are gone from that install",
       %{args: [title]} = context do
    {log, _} = context.v2_log
    World.mend_log(log)

    t3_change(context, """
    DELETE FROM orchestration_events
    WHERE stream_id = '#{context.t3.ids[title]}' AND occurred_at = '2026-09-01T12:00:00.000Z'
    """)
  end

  step "{string} holds a message and its agent session in that install whose times cannot be read",
       %{args: [title]} = context do
    t3_change(context, """
    UPDATE orchestration_events SET occurred_at = 'not a time'
    WHERE stream_id = '#{context.t3.ids[title]}'
      AND json_extract(payload_json, '$.id') IN ('#{context.t3.ids[title]}-m2', 'pt-t3')
    """)
  end

  # From before an earlier install moved the thread to version 2, with the details that
  # move left out.
  step "{string} holds a snooze and a pin from before it was migrated, the snooze unreadable",
       %{args: [title]} = context do
    id = context.t3.ids[title]
    pin = JSON.encode!(%{"threadId" => id, "pinnedAt" => "2026-09-01T09:00:00.000Z"})

    t3_change(context, """
    INSERT INTO orchestration_events (sequence, aggregate_kind, stream_id, event_type,
      payload_json, occurred_at, application_event_version)
    VALUES
      (-2, 'thread', '#{id}', 'thread.created', '{"threadId":"#{id}","title":"Old"}',
        '2026-09-01T09:00:00.000Z', 1),
      (-1, 'thread', '#{id}', 'thread.snoozed', '{"snoozedUntil":"#{@t3_private}',
        '2026-09-01T09:00:00.000Z', 1),
      (0, 'thread', '#{id}', 'thread.pinned', '#{pin}', '2026-09-01T09:00:00.000Z', 1);
    """)
  end

  step "{string} holds {int} records in that install that cannot be read, and its subagent's thread {int}",
       %{args: [title, own, subagents]} = context do
    rows =
      for {id, count} <- [{context.t3.ids[title], own}, {context.t3.sub, subagents}],
          n <- 1..count do
        ~s|('thread', '#{id}', 'message.sent', '{"text":"#{@t3_private} #{n}', | <>
          "'2026-09-01T11:00:09.000Z', 2)"
      end

    t3_change(context, """
    INSERT INTO orchestration_events (aggregate_kind, stream_id, event_type, payload_json,
      occurred_at, application_event_version)
    VALUES #{Enum.join(rows, ", ")};
    """)
  end

  step "the user is told {string} kept those two records without their times",
       %{args: [title]} = context do
    assert ["Alpha: kept 2 records whose time could not be read." | records] =
             t3_told(context, title)

    assert [
             "  event 3 (message.sent): its time cannot be read",
             "  event 4 (provider-thread.updated): its time cannot be read"
           ] = records

    context
  end

  step "the user is told once that the snooze of {string} was left out",
       %{args: [title]} = context do
    assert [
             "Alpha: left out 1 record that could not be read.",
             "  event -1 (thread.snoozed): its payload is not JSON (" <> _
           ] = t3_told(context, title)

    context
  end

  step "{string} is pinned as it was before", %{args: [title]} = context do
    assert World.thread(context, title)["pinnedAt"] == "2026-09-01T09:00:00.000Z"
    context
  end

  # Counted whole and cut at twenty, over the thread and its subagent's.
  step "the user is told {string} lacks {int} records, the first {int} of them named",
       %{args: [title, count, named]} = context do
    assert [heading | lines] = t3_told(context, title)
    assert heading == "#{title}: left out #{count} records that could not be read."
    {records, [more]} = Enum.split(lines, named)
    assert length(records) == named
    assert more == "  and #{count - named} more"

    for {line, n} <- Enum.with_index(records, 10),
        do: assert(line =~ ~r/^  event #{n} \(message\.sent\): its payload is not JSON \(/)

    context
  end

  step "the user is told {string} lacks {int} records, {int} of them its subagent's",
       %{args: [title, count, subagents]} = context do
    assert [heading | records] = t3_told(context, title)
    assert heading == "#{title}: left out #{count} records that could not be read."
    assert length(records) == count
    {own, sub} = Enum.split(records, count - subagents)
    assert Enum.all?(own, &String.starts_with?(&1, "  event "))
    assert Enum.all?(sub, &String.starts_with?(&1, "  Look into the cart, event "))
    context
  end

  step "nothing those records held is shown", context do
    refute inspect(context.t3_answer, limit: :infinity, printable_limit: :infinity) =~ @t3_private
    context
  end

  step "the project {string} was imported into is deleted here", %{args: [_title]} = context do
    {:ok, _} = HalC2.Projects.mutate(%{"type" => "project.delete", "projectId" => "v2-project"})
    HalC2.Streams.flush_shell("v2-project")
    context
  end

  step "the user is told {string} cannot be continued, as its install now holds less",
       %{args: [title]} = context do
    assert t3_failure(context, title) =~ "holds more here than its install now has"
    context
  end

  step "the user is told {string} cannot be continued, as its project is gone",
       %{args: [title]} = context do
    assert t3_failure(context, title) =~ "into a project that is no longer here"
    context
  end

  # The import runs in a process of its own, held at its first progress until the
  # scenario lets it go.
  step "an import of {string} from that install is under way", %{args: [title]} = context do
    test = self()
    input = %{"source" => context.t3.dir, "threadIds" => [context.t3.ids[title]]}

    task =
      Task.async(fn ->
        HalC2.Import.PreviousInstall.import_threads(input, fn _progress ->
          if Process.put(:held, true) == nil do
            send(test, {:import_held, self()})
            receive do: (:go -> :ok)
          end

          :ok
        end)
      end)

    assert_receive {:import_held, _}, 30_000
    context |> Map.put(:t3_first_import, task) |> put_in([:threads, title], context.t3.ids[title])
  end

  step "the user is told {string} is being imported already", %{args: [title]} = context do
    assert t3_failure(context, title) == "It is being imported already."
    context
  end

  # The import lock is on the family's root, so asking by a subagent thread's id
  # finds its parent's import under way rather than running over the same family.
  step "the user imports the thread {string}'s subagent ran in from that install",
       %{args: [_title]} = context do
    test = self()
    input = %{"source" => context.t3.dir, "threadIds" => [context.t3.sub]}

    answer =
      HalC2.Cluster.Command.stream(
        "/api/previous-installs/import",
        input,
        30_000,
        &send(test, {:import_progress, &1})
      )

    Map.put(context, :t3_answer, answer)
  end

  step "the user is told that thread is being imported already", context do
    sub = context.t3.sub

    assert {:ok,
            %{
              "imported" => [],
              "failed" => [%{"id" => ^sub, "message" => "It is being imported already."}]
            }} = context.t3_answer

    context
  end

  step "once the first import is done, {string} has its messages, its subagent's thread, its attachment and its terminal scrollback",
       %{args: [title]} = context do
    task = context.t3_first_import
    send(task.pid, :go)
    id = context.t3.ids[title]
    assert {:ok, %{"imported" => [^id], "failed" => []}} = Task.await(task, 30_000)

    t3_whole(context, title)
  end

  # Changes the install's log, as damage or an earlier version would have left it.
  defp t3_change(context, sql) do
    {log, _} = context.v2_log
    {:ok, db} = Exqlite.Sqlite3.open(log)
    :ok = Exqlite.Sqlite3.execute(db, sql)
    :ok = Exqlite.Sqlite3.close(db)
    context
  end

  # What the picker prints of the records of `title` that could not be read.
  defp t3_told(context, title) do
    id = context.t3.ids[title]
    assert {:ok, %{"imported" => [^id], "failed" => []} = answer} = context.t3_answer
    HalC2.Import.Picker.unreadable(%{"id" => id, "title" => title}, answer)
  end

  defp t3_failure(context, title) do
    id = context.t3.ids[title]

    assert {:ok, %{"imported" => [], "failed" => [%{"id" => ^id, "message" => message}]}} =
             context.t3_answer

    message
  end

  defp t3_more_message(id, k) do
    %{
      "id" => "#{id}-more#{k}",
      "threadId" => id,
      "role" => "user",
      "text" => "more #{k}",
      "attachments" => [],
      "createdAt" => "2026-09-01T12:00:00.000Z"
    }
  end

  defp t3_offered(context) do
    {:ok, %{"threads" => offered}} =
      HalC2.Cluster.Command.request(:post, "/api/previous-installs/threads", %{
        "source" => context.t3.dir
      })

    offered
  end

  defp t3_attachment(context, title),
    do: Path.join([context.t3.dir, "attachments", "#{context.t3.ids[title]}-img.png"])

  # Where an attachment is kept while it cannot be read: outside the install's attachments.
  defp t3_kept(context, path), do: Path.join(context.t3.dir, Path.basename(path) <> ".kept")

  step "the project {string} is at the folder that install worked in",
       %{args: [title]} = context do
    World.create_project(context, title, %{"workspaceRoot" => context.t3.root})
  end

  step "{string} keeps its read state without showing new activity", %{args: [title]} = context do
    row = World.row(context, title)
    assert row["lastVisitedAt"] == "2026-09-01T12:00:00.000Z"
    # The last activity is the message at 11:00, not the visit at 12:00.
    {:ok, updated, _} = DateTime.from_iso8601(row["updatedAt"])
    assert DateTime.compare(updated, ~U[2026-09-01 11:00:00Z]) == :eq
    context
  end

  # A thread the first version (HAL-C2 before the MC, its version 1 orchestrator) logged,
  # with a user and an agent message and whatever `detail` names; the MC's import folds
  # it (`HalC2.Import.V1Thread`).
  step ~r/^the first version's thread "(?<title>[^"]+)" had (?<detail>.+)$/,
       %{args: [title, detail]} = context do
    id = "v1-" <> (title |> String.downcase() |> String.replace(" ", "-"))
    {created, extra} = v1_detail(detail, id)

    events =
      [
        {"project", "v1-project", "project.created", "2026-08-01T09:00:00.000Z",
         %{"projectId" => "v1-project", "title" => "legacy shop", "workspaceRoot" => "/tmp/shop"}},
        {"thread", id, "thread.created", "2026-08-01T10:00:00.000Z",
         Map.merge(
           %{
             "threadId" => id,
             "projectId" => "v1-project",
             "title" => title,
             "createdAt" => "2026-08-01T10:00:00.000Z",
             "updatedAt" => "2026-08-01T10:00:00.000Z"
           },
           created
         )},
        v1_message(id, 1, "user", "Fix the cart", v1_attachments(detail)),
        v1_message(id, 2, "assistant", "Fixed the cart total", [])
      ] ++ Enum.map(extra, fn {type, at, payload} -> {"thread", id, type, at, payload} end)

    context
    |> v2_log(events, [title], 1)
    |> Map.merge(%{v1_thread: id, v1_detail: detail})
  end

  step "the thread is migrated", context do
    {log, [title]} = context.v2_log
    streams = context[:v2_log_streams] || 2
    assert {:ok, %{streams: ^streams}} = HalC2.Import.V2.run(log, HalC2.Store)
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}

    Map.update(
      context,
      :threads,
      %{title => context.v1_thread},
      &Map.put(&1, title, context.v1_thread)
    )
  end

  step ~r/^"(?<title>[^"]+)" still has (?<detail>its title and project|its agent and model|its permission and interaction modes|its branch and worktree|its archive, settle, snooze and pin state|its linked pull request|its user and agent messages with timestamps|its supported attachments)$/,
       %{args: [title, detail]} = context do
    assert detail == context.v1_detail
    thread = World.thread(context, title)
    assert thread["historyOrigin"] == "v1_import"
    v1_kept(detail, context, title, thread)
    context
  end

  # Only the conversation comes over: the thread, its messages and their turn items.
  step ~r/^"(?<title>[^"]+)" does not have (?<detail>a live agent session|checkpoints and diffs|tool activity|pending approvals|plans)$/,
       %{args: [title, detail]} = context do
    assert detail == context.v1_detail
    state = World.stream(context, title)
    assert state.entities |> Map.keys() |> Enum.sort() == ["message", "thread", "turn-item"]

    assert state |> HalC2.StreamState.list("turn-item") |> Enum.map(& &1["type"]) |> Enum.sort() ==
             ["assistant_message", "user_message"]

    assert World.thread(context, title)["activeProviderThreadId"] == nil
    context
  end

  defp v1_message(id, n, role, text, attachments) do
    at = "2026-08-01T10:0#{n}:00.000Z"

    {"thread", id, "thread.message-sent", at,
     %{
       "threadId" => id,
       "messageId" => "#{id}-m#{n}",
       "role" => role,
       "text" => text,
       "attachments" => attachments,
       "turnId" => "#{id}-turn-1",
       "streaming" => false,
       "createdAt" => at,
       "updatedAt" => at
     }}
  end

  defp v1_attachments("its supported attachments"),
    do: [%{"type" => "image", "id" => "img-1", "name" => "cart.png", "mimeType" => "image/png"}]

  defp v1_attachments(_detail), do: []

  @v1_pull_request %{
    "projectId" => "v1-project",
    "repository" => "acme/shop",
    "url" => "https://github.com/acme/shop/pull/7",
    "number" => 7
  }

  # `{fields of thread.created, [{type, occurred_at, payload}]}` for each detail.
  defp v1_detail("its agent and model", _id),
    do:
      {%{"modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-opus-4-6"}}, []}

  defp v1_detail("its permission and interaction modes", id),
    do:
      {%{},
       [
         {"thread.runtime-mode-set", "2026-08-01T11:00:00.000Z",
          %{
            "threadId" => id,
            "runtimeMode" => "approval-required",
            "updatedAt" => "2026-08-01T11:00:00.000Z"
          }},
         {"thread.interaction-mode-set", "2026-08-01T11:01:00.000Z",
          %{
            "threadId" => id,
            "interactionMode" => "plan",
            "updatedAt" => "2026-08-01T11:01:00.000Z"
          }}
       ]}

  defp v1_detail("its branch and worktree", id),
    do:
      {%{},
       [
         {"thread.meta-updated", "2026-08-01T11:00:00.000Z",
          %{
            "threadId" => id,
            "branch" => "feature/cart",
            "worktreePath" => "/tmp/shop-cart",
            "updatedAt" => "2026-08-01T11:00:00.000Z"
          }}
       ]}

  defp v1_detail("its archive, settle, snooze and pin state", id) do
    at = "2026-08-01T11:00:00.000Z"

    {%{},
     [
       {"thread.settled", at, %{"threadId" => id, "settledAt" => at, "updatedAt" => at}},
       {"thread.snoozed", at,
        %{
          "threadId" => id,
          "snoozedUntil" => "2026-08-02T09:00:00.000Z",
          "snoozedAt" => at,
          "updatedAt" => at
        }},
       {"thread.pinned", at,
        %{"threadId" => id, "pinnedAt" => at, "pinOrderKey" => "a0", "updatedAt" => at}},
       {"thread.archived", at, %{"threadId" => id, "archivedAt" => at, "updatedAt" => at}}
     ]}
  end

  defp v1_detail("its linked pull request", id),
    do:
      {%{},
       [
         {"thread.meta-updated", "2026-08-01T11:00:00.000Z",
          %{
            "threadId" => id,
            "linkedPullRequest" => @v1_pull_request,
            "updatedAt" => "2026-08-01T11:00:00.000Z"
          }}
       ]}

  defp v1_detail("a live agent session", id),
    do:
      {%{},
       [
         {"thread.session-set", "2026-08-01T10:03:00.000Z",
          %{
            "threadId" => id,
            "session" => %{
              "threadId" => id,
              "status" => "running",
              "providerName" => "codex",
              "activeTurnId" => "#{id}-turn-1",
              "updatedAt" => "2026-08-01T10:03:00.000Z"
            }
          }}
       ]}

  defp v1_detail("checkpoints and diffs", id),
    do:
      {%{},
       [
         {"thread.turn-diff-completed", "2026-08-01T10:03:00.000Z",
          %{
            "threadId" => id,
            "turnId" => "#{id}-turn-1",
            "checkpointTurnCount" => 1,
            "checkpointRef" => "refs/hal-c2/checkpoints/#{id}/turn/1",
            "status" => "ready",
            "files" => [
              %{"path" => "cart.ts", "kind" => "modified", "additions" => 2, "deletions" => 1}
            ],
            "completedAt" => "2026-08-01T10:03:00.000Z"
          }}
       ]}

  defp v1_detail("tool activity", id), do: {%{}, [v1_activity(id, "tool.completed", "Ran tests")]}

  defp v1_detail("pending approvals", id),
    do:
      {%{},
       [
         v1_activity(id, "approval.requested", "Run npm install?"),
         {"thread.approval-response-requested", "2026-08-01T10:04:00.000Z",
          %{"threadId" => id, "requestId" => "approval-1", "decision" => "accept"}}
       ]}

  defp v1_detail("plans", id),
    do:
      {%{},
       [
         {"thread.proposed-plan-upserted", "2026-08-01T10:03:00.000Z",
          %{
            "threadId" => id,
            "proposedPlan" => %{
              "id" => "plan-1",
              "turnId" => "#{id}-turn-1",
              "planMarkdown" => "1. Fix the cart",
              "createdAt" => "2026-08-01T10:03:00.000Z",
              "updatedAt" => "2026-08-01T10:03:00.000Z"
            }
          }}
       ]}

  # Details every first-version thread has: its title, project and messages.
  defp v1_detail(_detail, _id), do: {%{}, []}

  defp v1_activity(id, kind, summary),
    do:
      {"thread.activity-appended", "2026-08-01T10:03:00.000Z",
       %{
         "threadId" => id,
         "activity" => %{
           "id" => "activity-#{kind}",
           "tone" => "tool",
           "kind" => kind,
           "summary" => summary,
           "payload" => %{},
           "turnId" => "#{id}-turn-1",
           "createdAt" => "2026-08-01T10:03:00.000Z"
         }
       }}

  defp v1_kept("its title and project", context, title, thread) do
    assert %{"title" => ^title, "projectId" => "v1-project"} = thread
    assert %{"title" => ^title, "projectId" => "v1-project"} = World.row(context, title)
    assert {_kind, %{"title" => "legacy shop"}} = HalC2.Shell.row(node(), "v1-project")
  end

  defp v1_kept("its agent and model", _context, _title, thread) do
    assert thread["modelSelection"] == %{
             "instanceId" => "claudeAgent",
             "model" => "claude-opus-4-6"
           }

    assert thread["providerInstanceId"] == "claudeAgent"
  end

  defp v1_kept("its permission and interaction modes", _context, _title, thread),
    do: assert(%{"runtimeMode" => "approval-required", "interactionMode" => "plan"} = thread)

  defp v1_kept("its branch and worktree", _context, _title, thread),
    do: assert(%{"branch" => "feature/cart", "worktreePath" => "/tmp/shop-cart"} = thread)

  defp v1_kept("its archive, settle, snooze and pin state", _context, _title, thread) do
    at = "2026-08-01T11:00:00.000Z"

    assert %{
             "archivedAt" => ^at,
             "settledOverride" => "settled",
             "settledAt" => ^at,
             "snoozedUntil" => "2026-08-02T09:00:00.000Z",
             "pinnedAt" => ^at,
             "pinOrderKey" => "a0"
           } = thread
  end

  defp v1_kept("its linked pull request", _context, _title, thread) do
    assert thread["linkedPullRequest"] == @v1_pull_request
    assert [%{"number" => 7, "source" => "manual"}] = HalC2.Projection.PullRequests.of(thread)
  end

  defp v1_kept("its user and agent messages with timestamps", context, title, _thread) do
    assert context
           |> World.stream(title)
           |> HalC2.StreamState.list("message")
           |> Enum.sort_by(& &1["createdAt"])
           |> Enum.map(&{&1["role"], &1["text"], &1["createdAt"]}) == [
             {"user", "Fix the cart", "2026-08-01T10:01:00.000Z"},
             {"assistant", "Fixed the cart total", "2026-08-01T10:02:00.000Z"}
           ]
  end

  defp v1_kept("its supported attachments", context, title, _thread) do
    messages = context |> World.stream(title) |> HalC2.StreamState.list("message")

    assert [%{"attachments" => [%{"name" => "cart.png"}]}] =
             Enum.filter(messages, &(&1["role"] == "user"))
  end

  step "the thread {string} has a short conversation on Codex", %{args: [title]} = context do
    context
    |> handoff_thread(title)
    |> World.finished_turns(title, ["sum the cart totals", "now add the discount"])
  end

  step "Claude receives the whole conversation ahead of the message", context do
    prompt = List.last(World.claude_prompts(context))
    assert prompt =~ ~r/^<conversation_history>\n/
    refute prompt =~ "[This history is condensed"

    for line <- ["User: sum the cart totals", "User: now add the discount", "Assistant: "],
        do: assert(prompt =~ line)

    assert prompt =~ ~r{</conversation_history>\n\nwhere are we$}
    context
  end

  step "the thread {string} has attachments and tool activity", %{args: [title]} = context do
    context = handoff_thread(context, title)
    png = <<137, 80, 78, 71, 13, 10, 26, 10>>

    {:ok, %{"attachmentId" => id, "relativeUrl" => "/api/attachments/upload/" <> token}} =
      HalC2.Attachments.create_upload_url(%{
        "name" => "a.png",
        "mimeType" => "image/png",
        "sizeBytes" => byte_size(png)
      })

    :ok = HalC2.Attachments.store(token, png)

    image = %{
      "type" => "image",
      "id" => id,
      "name" => "a.png",
      "mimeType" => "image/png",
      "sizeBytes" => byte_size(png)
    }

    {{:ok, _}, context} =
      World.send_message(context, title, "check this screenshot", %{"attachments" => [image]})

    # The fake Codex runs `ls` (output "a.txt") in every turn.
    state =
      World.await_thread(context, title, fn state ->
        Enum.any?(HalC2.StreamState.list(state, "run"), &(&1["status"] == "completed")) and
          Enum.any?(HalC2.StreamState.list(state, "turn-item"), &(&1["input"] == "ls"))
      end)

    assert [%{"attachments" => [_]}] =
             state |> HalC2.StreamState.list("message") |> Enum.filter(&(&1["role"] == "user"))

    context
  end

  step "the user switches {string} to another agent", %{args: [title]} = context do
    switch_and_ask(context, title)
  end

  step "the user switches {string} to another agent and sends a message",
       %{args: [title]} = context do
    switch_and_ask(context, title)
  end

  step "the new agent receives each command with its exit code and output", context do
    assert handed_history(context) =~
             ~r/\A## Run 1 \(codex\)\n\nUser: check this screenshot\n\nCommand: ls\nExit code: 0\na\.txt\n\nAssistant: [^\n]+\z/

    context
  end

  step "the new agent receives only what was said and the commands that ran", context do
    history = handed_history(context)
    assert history =~ "User: check this screenshot"

    for block <- String.split(history, "\n\n"),
        do:
          assert(
            String.starts_with?(block, ["## Run ", "User: ", "Assistant: ", "Command: "]),
            "neither a message nor a command: #{block}"
          )

    refute history =~ "a.png"
    context
  end

  step "the thread {string} has a conversation longer than the handoff budget",
       %{args: [title]} = context do
    texts = for n <- 1..3, do: "part #{n} " <> String.duplicate("cart ", 5_000)

    context
    |> handoff_thread(title)
    |> World.finished_turns(title, ["the original request"] ++ texts ++ ["the newest request"])
  end

  # The three parts alone are over the budget, so each is cut in its middle; every
  # request is still there, and the newest turn is whole.
  step "Claude receives every request, the long ones cut in their middle, and the newest turn whole",
       context do
    history = handed_history(context)
    assert "[This history is condensed to fit." <> _ = history
    assert String.length(history) <= 60_000
    assert history =~ ~r/^User: the original request$/m

    for n <- 1..3 do
      assert [request] =
               for(
                 block <- String.split(history, "\n\n"),
                 block =~ ~r/\AUser: part #{n} /,
                 do: block
               )

      assert_kept_or_cut(request, long_part(n))
      assert request =~ "characters cut here"
    end

    assert history =~
             ~r/User: the newest request\n\nCommand: ls\nExit code: 0\na\.txt\n\nAssistant: [^\n]+\z/

    context
  end

  step "the new message is never shortened", context do
    assert String.ends_with?(
             List.last(World.claude_prompts(context)),
             "</conversation_history>\n\nwhere are we"
           )

    context
  end

  step "the thread {string} has more than 60,000 characters of history",
       %{args: [title]} = context do
    texts = for n <- 1..3, do: "part #{n} " <> String.duplicate("cart ", 5_000)

    context
    |> handoff_thread(title)
    |> World.finished_turns(title, texts ++ ["the newest request"])
  end

  step "the agent receives at most 60,000 characters of history", context do
    history = handed_history(context)
    assert "[This history is condensed to fit." <> _ = history
    assert String.length(history) in 50_000..60_000

    assert history =~
             ~r/User: the newest request\n\nCommand: ls\n[^\n]+\n[^\n]+\n\nAssistant: [^\n]+\z/

    Map.put(context, :kept, history)
  end

  # Every part is there, each its own start and end around a mark saying how much of
  # its middle was cut.
  step "every request it receives is whole or says where it is cut", context do
    requests = for "User: part " <> _ = block <- String.split(context.kept, "\n\n"), do: block
    assert length(requests) == 3

    for {request, n} <- Enum.with_index(requests, 1),
        do: assert_kept_or_cut(request, long_part(n))

    context
  end

  step "parts of the conversation were cut to fit the handoff", context do
    texts = for n <- 1..3, do: "part #{n} " <> String.duplicate("cart ", 5_000)

    context =
      context
      |> handoff_thread("Alpha")
      |> World.finished_turns("Alpha", texts ++ ["the newest request"])
      |> switch_and_ask("Alpha")

    # The three parts alone are over the budget, so each is cut in its middle.
    assert [part] =
             for(
               block <- String.split(handed_history(context), "\n\n"),
               block =~ ~r/\AUser: part 2 /,
               do: block
             )

    assert part =~ "characters cut here"
    Map.put(context, :left_out, Enum.at(texts, 1))
  end

  # Claude, now the thread's agent, pages to the thread's second request with the MC's tool.
  step "the agent needs the whole of a cut part", context do
    read =
      World.mcp_tool(
        context,
        "Alpha",
        "hal_c2_thread_read",
        %{
          "threadId" => World.thread_id(context, "Alpha"),
          "afterPosition" => 1,
          "limit" => 1,
          "maxCharsPerItem" => String.length(context.left_out)
        },
        "claudeAgent"
      )

    Map.put(context, :read, read)
  end

  step "the agent can read it through the thread-reading tool", context do
    assert {:ok, %{"items" => [item], "hasMore" => true}} = context.read
    assert %{"type" => "user_message", "truncated" => false} = item
    assert item["text"] == context.left_out
    context
  end

  defp v2_thread(id, title),
    do: %{
      "id" => id,
      "projectId" => "v2-project",
      "title" => title,
      "createdAt" => "2026-09-01T10:00:00.000Z",
      "updatedAt" => "2026-09-01T10:00:00.000Z"
    }

  # Writes an event log from HAL-C2 before the MC (its `orchestration_events` table) of
  # `{aggregate, stream, type, occurred_at, payload}` events.
  defp v2_log(context, events, titles, version \\ 2, path \\ nil) do
    path = path || Path.join(context.mc.home, "previous-state.sqlite")
    {:ok, db} = Exqlite.Sqlite3.open(path)

    :ok =
      Exqlite.Sqlite3.execute(db, """
      CREATE TABLE orchestration_events (
        sequence INTEGER PRIMARY KEY AUTOINCREMENT, aggregate_kind TEXT, stream_id TEXT,
        event_type TEXT, payload_json TEXT, occurred_at TEXT, application_event_version INTEGER)
      """)

    {:ok, stmt} =
      Exqlite.Sqlite3.prepare(
        db,
        "INSERT INTO orchestration_events (aggregate_kind, stream_id, event_type, payload_json, occurred_at, application_event_version) VALUES (?1, ?2, ?3, ?4, ?5, ?6)"
      )

    for {agg, stream, type, at, payload} <- events do
      :ok =
        Exqlite.Sqlite3.bind(stmt, [
          agg,
          stream,
          type,
          JSON.encode!(payload),
          at,
          if(agg == "project", do: nil, else: version)
        ])

      :done = Exqlite.Sqlite3.step(db, stmt)
    end

    :ok = Exqlite.Sqlite3.release(db, stmt)
    :ok = Exqlite.Sqlite3.close(db)

    Map.merge(context, %{
      v2_log: {path, titles},
      v2_log_hash: :crypto.hash(:sha256, File.read!(path))
    })
  end

  defp handoff_thread(context, title) do
    context = World.agents(context)

    context =
      if context[:projects] in [nil, %{}],
        do: World.create_project(context, "shop"),
        else: context

    context |> World.create_thread(title) |> Map.put(:current, title)
  end

  # Switches `title` to Claude and asks it "where are we".
  defp switch_and_ask(context, title) do
    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "provider.switch",
        "threadId" => World.thread_id(context, title),
        "modelSelection" => model("Claude")
      })

    {reply, state} = ask_where(context, title, nil)
    assert reply =~ "history True"
    Map.merge(context, %{where: reply, current: title, switched_state: state})
  end

  # The history block of the prompt the last Claude turn was sent.
  # `block` is `whole`, or its start and end around a mark counting what was cut between.
  defp assert_kept_or_cut(block, whole) do
    case Regex.run(~r/\A(.*)\n\[\.\.\. (\d+) characters cut here \.\.\.\]\n(.*)\z/s, block) do
      nil ->
        assert block == whole

      [_, start, cut, ending] ->
        assert String.starts_with?(whole, start) and String.ends_with?(whole, ending)

        assert String.length(start) + String.to_integer(cut) + String.length(ending) ==
                 String.length(whole)
    end
  end

  defp long_part(n), do: String.trim("User: part #{n} " <> String.duplicate("cart ", 5_000))

  defp handed_history(context) do
    prompt = List.last(World.claude_prompts(context))

    assert [_, history] =
             Regex.run(
               ~r/\A<conversation_history>\nThis conversation started in another agent session\. Continue from it\.[^\n]*\n\n(.*)\n<\/conversation_history>\n\nwhere are we\z/s,
               prompt
             )

    history
  end

  # Answers `gh` with `rules` (see test/support/fake_gh.py).
  defp gh(context, rules) do
    home = context.mc.home
    File.write!(Path.join(home, "gh-rules.json"), JSON.encode!(rules))

    unless context[:gh] do
      previous = Application.get_env(:hal_c2, :gh_command)
      Application.put_env(:hal_c2, :gh_command, Path.expand("../support/fake_gh.py", __DIR__))
      System.put_env("FAKE_GH_RULES", Path.join(home, "gh-rules.json"))
      System.put_env("FAKE_GH_LOG", Path.join(home, "gh.log"))

      ExUnit.Callbacks.on_exit(fn ->
        if previous,
          do: Application.put_env(:hal_c2, :gh_command, previous),
          else: Application.delete_env(:hal_c2, :gh_command)

        System.delete_env("FAKE_GH_RULES")
        System.delete_env("FAKE_GH_LOG")
      end)
    end

    Map.put(context, :gh, rules)
  end

  # The branch's pull request, both as `gh pr list --head` gives it and in the
  # repository's open pull requests a discovery sweep reads.
  defp open_pull_request(context, branch, number) do
    pull = %{"number" => number, "url" => pr_url(number), "state" => "OPEN"}

    rules = [
      %{"args" => ["pr list", "--head #{branch}"], "stdout" => [pull]},
      %{
        "repository" => "acme/shop",
        "stdin" => ["PullRequestListOpen"],
        "pulls" => [Map.put(pull, "headRefName", branch)]
      }
    ]

    context |> gh(rules ++ context.gh) |> Map.put(:branch_pr, number)
  end

  defp forgejo_remote(context, url) do
    World.git!(World.project(context, "shop").root, ["remote", "set-url", "origin", url])
    context
  end

  # The servers `fj` is signed in to, with a fake `tea` beside it: neither reads this machine's.
  defp forgejo_logins(context, hosts) do
    keys = Path.join(context.mc.home, "fj-keys.json")
    File.write!(keys, JSON.encode!(%{"hosts" => hosts, "aliases" => %{}}))
    World.put_app_env(:fj_keys_paths, [keys])
    World.fake_cli(context, ["fj", "tea"])
  end

  defp forgejo_pulls_file(context), do: Path.join(context.mc.home, "forgejo-pulls.json")

  defp forgejo_pulls(context),
    do: context |> forgejo_pulls_file() |> File.read!() |> JSON.decode!()

  defp discover(context) do
    HalC2.Test.Mc.ensure(HalC2.PullRequests.Branches)
    Mc.ensure({HalC2.PullRequests.Discovery, interval: nil})
    :ok = HalC2.PullRequests.Discovery.sweep()
    context
  end

  defp pr_url(number), do: "https://github.com/acme/shop/pull/#{number}"

  defp created_output("glab " <> _),
    do: "!3 Add cart totals (feature/cart)\n #{created_url("glab")}\n"

  defp created_output(command),
    do:
      "\nCreating pull request for feature/cart into main in acme/shop\n\n#{created_url(command)}\n"

  defp created_url("glab" <> _), do: "https://gitlab.com/acme/shop/-/merge_requests/3"
  defp created_url(_command), do: pr_url(43)

  # A turn of the thread's agent in which it runs `command`, which prints `output`.
  defp agent_runs(context, thread, command, output) do
    run = JSON.encode!(%{"command" => command, "output" => output})

    context
    |> World.run_turn(thread, "run command #{run}")
    |> Map.merge(%{command: command, created_url: created_url(command)})
  end

  # The thread's link to the pull request its agent created, once it is there.
  defp created_link(context, thread_id) do
    World.await_stream(thread_id, fn state ->
      HalC2.StreamState.get(state, "thread")[thread_id]
      |> HalC2.Projection.PullRequests.of()
      |> Enum.find(&(&1["url"] == context.created_url))
    end)
  end

  defp linked_as_created(context, thread_id) do
    assert created_link(context, thread_id)["source"] == "created"
    context
  end

  defp manual_link(context, thread, number) do
    id = World.thread_id(context, thread)

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.pull-request.link",
        "threadId" => id,
        "host" => "github.com",
        "repository" => "acme/shop",
        "number" => number,
        "url" => pr_url(number),
        "source" => "manual"
      })

    Map.put(context, :current, thread)
  end

  defp unlink(context, thread, number) do
    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.pull-request.unlink",
        "threadId" => World.thread_id(context, thread),
        "host" => "github.com",
        "repository" => "acme/shop",
        "number" => number
      })

    context
  end

  defp pull_request_numbers(thread),
    do:
      thread
      |> HalC2.Projection.PullRequests.of()
      |> HalC2.Projection.PullRequests.visible()
      |> Enum.map(& &1["number"])

  # Links pull request 5, whose native stack also holds 6, and lets the sync bring 6.
  defp stack(context, thread) do
    pr = %{
      "title" => "PR",
      "url" => pr_url(5),
      "state" => "OPEN",
      "isDraft" => false,
      "headRefName" => "feature/cart",
      "baseRefName" => "main",
      "updatedAt" => "2026-03-01T00:00:00Z",
      "mergedAt" => nil,
      "author" => %{"login" => "someone"}
    }

    context =
      gh(context, [
        %{
          "args" => ["api graphql"],
          "stdin" => ["PullRequestSummaries"],
          "stdout" => %{
            "data" => %{"s0" => %{"pullRequest" => pr}, "s1" => %{"pullRequest" => pr}}
          }
        },
        %{
          "args" => ["stacks?pull_request="],
          "stdout" => [
            %{
              "id" => 42,
              "number" => 1,
              "html_url" => "https://github.com/acme/shop/stacks/1",
              "base" => "main",
              "pull_requests" => [
                %{"number" => 5, "head" => %{"ref" => "feature/cart"}, "state" => "open"},
                %{"number" => 6, "head" => %{"ref" => "feature/cart-2"}, "state" => "open"}
              ]
            }
          ]
        }
      ])

    Mc.ensure({HalC2.PullRequests.Sync, interval: nil})
    context = manual_link(context, thread, 5)
    # The sync reads links from the sidebar rows.
    World.await_row(World.thread_id(context, thread), &match?([_], &1["pullRequests"]))
    :ok = HalC2.PullRequests.Sync.sweep()
    assert pull_request_numbers(World.thread(context, thread)) == [5, 6]
    context
  end

  defp search(context, query) do
    {%{"matches" => matches}, context} =
      World.call!(context, "orchestration.searchThreads", %{"query" => query})

    Map.merge(context, %{query: query, matches: matches})
  end

  defp matches(context, thread) do
    id = World.thread_id(context, thread)
    Enum.filter(context.matches, &(&1["threadId"] == id))
  end

  # The current thread once no title is being generated for it. Read from its
  # stream: the sidebar row trails a commit, so it could still show the old state.
  defp settled_title(context) do
    title = World.current(context)
    id = World.thread_id(context, title)

    context
    |> World.await_thread(
      title,
      &(HalC2.StreamState.get(&1, "thread")[id]["titleRegeneration"] == nil),
      10_000
    )
    |> HalC2.StreamState.get("thread")
    |> Map.fetch!(id)
  end

  # Launches the thread "Launched", remembering its first message.
  defp launch(context, project, strategy, fields \\ %{}) do
    text = "List the files in the checkout"

    {{:ok, _}, context} =
      World.launch_thread(
        context,
        project,
        text,
        Map.merge(%{"title" => "Launched", "workspaceStrategy" => strategy}, fields)
      )

    Map.put(context, :launch_text, text)
  end

  defp launched_thread(context) do
    World.await_runs(context, "Launched", ["completed"])
    World.thread(context, "Launched")
  end

  # The directory the fake Codex was started in for the launched thread.
  defp agent_cwd(context) do
    context |> World.codex_requests("thread/start") |> List.last() |> Map.fetch!("cwd")
  end

  # The launched thread's committed changes as `{kind, entity, set fields}`, in
  # order, until `done` holds for them (the launch subscribed the test process).
  defp history(context, done, seen \\ []) do
    id = World.thread_id(context, "Launched")

    if seen != [] and done.(seen) do
      seen
    else
      receive do
        {:hal_c2_stream, ^id, {:events, events}} ->
          changes = for event <- events, do: {event.kind, event.entity, event.patch["s"] || %{}}
          history(context, done, seen ++ changes)
      after
        10_000 -> flunk("the launched thread never got that far: #{inspect(seen)}")
      end
    end
  end

  defp project_threads(context, project) do
    project_id = World.project(context, project).id

    for {id, row} <- World.fresh_shell(context),
        row["projectId"] == project_id,
        into: MapSet.new(),
        do: id
  end

  defp settle_automatically(context, thread, days) do
    at = World.iso_from_now(-World.days(days + 1))

    context =
      context
      |> settings()
      |> write_settings(%{"sidebarAutoSettleAfterDays" => days})
      |> World.patch_thread(thread, %{"createdAt" => at})
      |> World.add_message(thread, "user", "Ship it", at)

    :ok = Settlement.sweep()
    World.await_row(World.thread_id(context, thread), &(&1["settledOverride"] == "settled"))
    context
  end

  defp ensure_thread(context, thread) do
    if context.threads[thread], do: context, else: World.create_thread(context, thread)
  end

  defp organize(context, thread, type) do
    {{:ok, _}, context} =
      World.dispatch(context, %{"type" => type, "threadId" => World.thread_id(context, thread)})

    :ok = HalC2.Streams.flush_shell(World.thread_id(context, thread))
    :ok = GenServer.call(HalC2.Shell, :sync)
    context
  end

  # "Ship checkout" in a turn of its agent's, linked to pull request `number`, which the
  # sync has read as open.
  defp merging(context, number, link) do
    host_answers(%{"state" => "open"})

    context =
      context
      |> settings()
      |> World.running_turn("Ship checkout")
      |> link("Ship checkout", number, link)

    Mc.ensure({HalC2.PullRequests.Sync, interval: nil})
    :ok = HalC2.PullRequests.Sync.sweep()
    context = Map.put(context, :reading, number)
    await_read(context, "the link")
    drain_reads()
    context
  end

  # The project "shop" on GitHub, where none of its pull requests is in a stack.
  defp on_github(context) do
    World.github_remote(context, World.project(context, "shop").root, "acme/shop")
    World.cli_rules(context, [%{"args" => ["stacks?pull_request="], "stdout" => []}])
  end

  # What every pull request host answers from now on; each read tells the test.
  defp host_answers(answer) do
    test = self()

    World.put_app_env(:pull_request_reader, fn refs ->
      send(test, {:pull_requests_read, Enum.map(refs, & &1["number"])})
      Map.new(refs, &{&1, Map.put(answer, "title", "PR #{&1["number"]}")})
    end)
  end

  defp await_read(%{reading: number}, after_what) do
    assert_receive {:pull_requests_read, [^number]},
                   5_000,
                   "pull request #{number} was not read after #{after_what}"
  end

  defp drain_reads do
    receive do
      {:pull_requests_read, _} -> drain_reads()
    after
      0 -> :ok
    end
  end

  # The agent runs `command` in its turn, as its provider reports it.
  defp run_command(context, command) do
    id = "cmd-#{System.unique_integer([:positive])}"
    item = %{"type" => "commandExecution", "id" => id, "command" => command}
    World.codex_notify(context, "Ship checkout", "item/started", %{"item" => item})

    World.codex_notify(context, "Ship checkout", "item/completed", %{
      "item" => Map.merge(item, %{"status" => "completed", "exitCode" => 0})
    })
  end

  # The branch's latest pull request, and the repository's only open one while open.
  defp branch_pull(context, state) do
    at = if state == "MERGED", do: World.iso_from_now(0)

    entry = %{
      "number" => 5,
      "url" => "https://github.com/acme/shop/pull/5",
      "state" => state,
      "headRefName" => "feature/tax",
      "mergedAt" => at,
      "closedAt" => at
    }

    World.cli_rules(context, [
      %{"args" => ["pr list", "--head feature/tax"], "stdout" => [entry]},
      %{
        "repository" => "acme/shop",
        "stdin" => ["PullRequestListOpen"],
        "pulls" => if(state == "OPEN", do: [entry], else: [])
      }
    ])
  end

  defp pull_requests(context, thread),
    do: HalC2.Projection.PullRequests.of(World.thread(context, thread))

  # The agent watches CI on the base branch after the merge, and marked the watch as
  # work it waits on (`hal_c2_background_wait`), so it outlives the turn.
  defp wait_on_ci(context, thread) do
    id = "item-#{System.unique_integer([:positive])}"

    context
    |> World.put_entity(thread, "turn-item", id, %{
      "s" => %{
        "id" => id,
        "threadId" => World.thread_id(context, thread),
        "runId" => context.recorded_turn,
        "ordinal" => System.unique_integer([:positive, :monotonic]),
        "type" => "command_execution",
        "status" => "running",
        "input" => "gh run watch --exit-status",
        "awaited" => true
      }
    })
    |> Map.put(:ci_wait, id)
  end

  # Until Settlement has acted on every row the shell has sent it, and the row shows
  # what it did: the rows reach it before the first call, which a row change answers
  # with a `:run` to itself that the second waits behind.
  defp drain_settlement(id) do
    :ok = GenServer.call(HalC2.Shell, :sync)
    _ = :sys.get_state(Settlement)
    _ = :sys.get_state(Settlement)
    :ok = HalC2.Streams.flush_shell(id)
    :ok = GenServer.call(HalC2.Shell, :sync)
  end

  # The settlement service reads settings and sweeps only when asked.
  defp settings(context) do
    Mc.ensure(HalC2.Settings)
    Mc.ensure({Settlement, interval: nil})
    context
  end

  defp write_snooze_options(context, fun) do
    Mc.ensure(HalC2.Settings)

    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    {_, context} =
      World.call!(context, "hal-c2.writeSettings", %{
        "settings" => fun.(settings),
        "version" => version
      })

    context
  end

  # "In 2 hours" or "Tomorrow at 21:00", as the clients write an option.
  defp snooze_option(text) do
    case Regex.run(~r/^In (\d+) (minute|hour|day)s?$/, text, capture: :all_but_first) do
      [count, unit] ->
        per = %{"minute" => 1, "hour" => 60, "day" => 24 * 60}[unit]
        %{"kind" => "after", "minutes" => String.to_integer(count) * per}

      nil ->
        [day, time] = Regex.run(~r/^(\w+) at (\d\d:\d\d)$/, text, capture: :all_but_first)
        %{"kind" => "at", "day" => String.downcase(day), "time" => time}
    end
  end

  # The options a client offers from `settings`, soonest first; a time today already
  # past is not offered.
  defp snooze_choices(context, settings) do
    now = DateTime.from_naive!(context.local_now, "Etc/UTC")

    (settings["snoozeOptions"] || @default_snooze_options)
    |> Enum.map(&{&1, snooze_wake(context, &1)})
    |> Enum.filter(fn {_, wake} -> DateTime.after?(wake, now) end)
    |> Enum.sort_by(&elem(&1, 1), DateTime)
    |> Enum.map(&elem(&1, 0))
  end

  defp snooze_wake(context, %{"kind" => "after", "minutes" => minutes}),
    do: context.local_now |> DateTime.from_naive!("Etc/UTC") |> DateTime.add(minutes, :minute)

  defp snooze_wake(context, %{"kind" => "at", "day" => day, "time" => time}) do
    # A weekday is its next one after today, as the clients count it.
    phrase = if day in ["today", "tomorrow"], do: "#{day} #{time}", else: "next #{day} #{time}"
    {:ok, wake, _} = DateTime.from_iso8601(World.local_time(context, phrase))
    wake
  end

  defp write_settings(context, patch) do
    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(deep_merge(settings, patch), version)
    context
  end

  defp deep_merge(a, b),
    do:
      Map.merge(a, b, fn _, x, y -> if is_map(x) and is_map(y), do: deep_merge(x, y), else: y end)

  defp link(context, thread, number, fields \\ %{}) do
    id = World.thread_id(context, thread)

    {:ok, _} =
      HalC2.Orchestration.dispatch(
        Map.merge(
          %{
            "type" => "thread.pull-request.link",
            "threadId" => id,
            "host" => "github.com",
            "repository" => "acme/shop",
            "number" => number,
            "url" => "https://github.com/acme/shop/pull/#{number}",
            "source" => "manual"
          },
          fields
        )
      )

    World.await_row(id, &(&1["pullRequests"] != nil and &1["pullRequests"] != []))
    context
  end

  defp sync(context, thread, number, snapshot) do
    id = World.thread_id(context, thread)

    snapshot =
      Map.merge(%{"title" => "PR #{number}", "syncedAt" => World.iso_from_now(0)}, snapshot)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.pull-request-link.sync",
        "threadId" => id,
        "host" => "github.com",
        "repository" => "acme/shop",
        "number" => number,
        "snapshot" => snapshot,
        "stack" => nil
      })

    World.await_row(id, fn row ->
      Enum.any?(row["pullRequests"] || [], &(&1["snapshot"]["state"] == snapshot["state"]))
    end)

    context
  end

  # --- order by the user's last message (upstream #33873) ------------------------------

  # The time the sidebar row gives that order, of messages the user wrote.
  defp by_last_user_message(context) do
    for title <- ["Older", "Newer"] do
      id = World.thread_id(context, title)
      {title, World.await_row(id, & &1["latestUserAuthoredMessageAt"])}
    end
    |> Enum.sort_by(fn {_, row} -> row["latestUserAuthoredMessageAt"] end, :desc)
    |> Enum.map(&elem(&1, 0))
  end

  step "threads are ordered by the user's last message", context do
    context =
      context
      |> World.create_thread("Older", "shop")
      |> World.create_thread("Newer", "shop")
      |> World.add_message("Older", "user", "tax rounding", World.iso_from_now(-7_200_000))
      |> World.add_message("Newer", "user", "cart totals", World.iso_from_now(-3_600_000))

    assert by_last_user_message(context) == ["Newer", "Older"]
    Map.put(context, :order, by_last_user_message(context))
  end

  step "an agent posts a wake in an older thread under the user role", context do
    context =
      World.add_message(context, "Older", "user", "the delegated task finished", nil, %{
        "createdBy" => "agent",
        "providerWake" => true
      })

    at = World.iso_from_now(-60_000)

    # The row has taken the wake in: it is the thread's latest message under the user role.
    World.await_row(World.thread_id(context, "Older"), &(&1["latestUserMessageAt"] > at))
    context
  end

  step "the older thread keeps its place", context do
    assert by_last_user_message(context) == context.order
    context
  end

  # What the row gives the clients to order by when the user never wrote: no time of its
  # own, so the thread's creation stands.
  step "the user has never written in a thread that received agent notices", context do
    context =
      context
      |> World.create_thread("Written before", "shop")
      |> World.create_thread("Only notices", "shop")
      |> World.create_thread("Written after", "shop")
      |> World.add_message("Written before", "user", "tax", World.iso_from_now(-3_600_000))
      |> World.add_message("Written after", "user", "cart", World.iso_from_now(3_600_000))

    noticed = World.iso_from_now(7_200_000)

    context =
      World.add_message(context, "Only notices", "user", "the task finished", noticed, %{
        "createdBy" => "agent",
        "providerWake" => true
      })

    # The row has taken the notice in, under the user role.
    World.await_row(World.thread_id(context, "Only notices"), & &1["latestUserMessageAt"])
    context
  end

  step "the user orders threads by last user message", context do
    rows =
      for title <- ["Written before", "Only notices", "Written after"] do
        wrote? = title != "Only notices"

        World.await_row(World.thread_id(context, title), fn row ->
          not wrote? or row["latestUserAuthoredMessageAt"]
        end)
      end

    order =
      Enum.sort_by(
        rows,
        &DateTime.to_unix(
          time(&1["latestUserAuthoredMessageAt"] || &1["createdAt"]),
          :microsecond
        ),
        :desc
      )

    Map.merge(context, %{rows: rows, order: Enum.map(order, & &1["title"])})
  end

  step "that thread sorts by when it was created", context do
    row = Enum.find(context.rows, &(&1["title"] == "Only notices"))
    assert row["latestUserAuthoredMessageAt"] == nil
    assert row["createdAt"]
    assert context.order == ["Written after", "Only notices", "Written before"]
    context
  end

  defp time(iso) do
    {:ok, time, _} = DateTime.from_iso8601(iso)
    time
  end
end
