defmodule HalC2.Steps.Orchestration.ThreadOrganization do
  @moduledoc "Steps for `features/mc/orchestration/thread-organization.feature`."
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Orchestration.Settlement
  alias HalC2.Test.Mc.World

  defp organize(context, thread, type, fields \\ %{}) do
    context
    |> Map.put(:thread, thread)
    |> World.command(
      Map.merge(
        %{"type" => type, "threadId" => (context[:threads] || %{})[thread] || thread},
        fields
      )
    )
  end

  defp ok!(context) do
    assert {:ok, _} = context.reply, "command failed: #{inspect(context.reply)}"
    Map.delete(context, :reply)
  end

  # The stamp is the time of the snooze: between its sending and its reply.
  defp assert_stamped_by_snooze(context, thread) do
    stamped = World.thread(context, thread)["snoozedAt"]
    assert is_binary(stamped), "snoozedAt not set"
    {:ok, at, _} = DateTime.from_iso8601(stamped)
    {sent, replied} = context.snooze_window

    assert DateTime.compare(at, sent) != :lt and DateTime.compare(at, replied) != :gt,
           "snoozedAt #{stamped} is not between #{sent} and #{replied}"
  end

  defp at_nine(date), do: "#{date}T09:00:00.000Z"

  # "tomorrow 09:00", "next Monday 09:00" (UTC), or "a past time".
  defp wake_time("tomorrow 09:00"), do: at_nine(Date.add(Date.utc_today(), 1))

  defp wake_time("next Monday 09:00") do
    today = Date.utc_today()
    at_nine(Date.add(today, 8 - Date.day_of_week(today)))
  end

  defp wake_time("a past time"), do: World.iso_from_now(-60 * 60 * 1_000)

  defp last_thread_patch(context, thread) do
    context
    |> World.events(thread)
    |> Enum.filter(&(&1.kind == "thread" and &1.entity == World.thread_id(context, thread)))
    |> List.last()
    |> Map.fetch!(:patch)
  end

  step "a client settles {string}", %{args: [thread]} = context do
    organize(context, thread, "thread.settle")
  end

  # Codex's async question: an agent message carrying questions the turn does not wait
  # on. The turn then ends, so only the question is left on the thread.
  step "thread {string} waits only for an answer to a question the provider does not block on",
       %{args: [thread]} = context do
    context = context |> World.providers() |> World.running_turn(thread)
    {_pid, runtime} = World.codex_runtime(context, thread)
    item = "msg-async-#{System.unique_integer([:positive])}"
    request = "runtime-request:codex:async:" <> item

    context =
      World.codex_notify(context, thread, "item/completed", %{
        "threadId" => runtime.native_thread_id,
        "turnId" => runtime.turn.native_turn_id,
        "item" => %{
          "type" => "agentMessage",
          "id" => item,
          "delivery" => "async",
          "text" => "",
          "questions" => [%{"title" => "Which color?", "options" => ["Red", "Blue"]}]
        }
      })

    World.await_state(context, thread, fn state ->
      get_in(state.entities, ["runtime-request", request, "status"]) == "pending"
    end)

    context = World.complete_codex_turn(context, thread)

    World.await_state(context, thread, fn state ->
      state.entities["run"][context.running]["status"] == "completed"
    end)

    Map.merge(context, %{child_request: request, question_thread: thread, thread: thread})
  end

  step "thread {string} is settled by override", %{args: [thread]} = context do
    assert {:ok, _} = context.reply
    assert World.thread(context, thread)["settledOverride"] == "settled"
    context
  end

  step "thread {string} records when it was settled", %{args: [thread]} = context do
    assert is_binary(World.thread(context, thread)["settledAt"])
    context
  end

  step "thread {string} is active by override", %{args: [thread]} = context do
    assert {:ok, _} = context.reply
    assert World.thread(context, thread)["settledOverride"] == "active"
    context
  end

  step "thread {string} has no settled time", %{args: [thread]} = context do
    assert World.thread(context, thread)["settledAt"] == nil
    context
  end

  step "thread {string} records when it was unsettled", %{args: [thread]} = context do
    assert is_binary(World.thread(context, thread)["unsettledAt"])
    context
  end

  # What each organization event sets on the thread.
  @recorded %{
    "settled" => %{"settledOverride" => "settled"},
    "unsettled" => %{"settledOverride" => "active", "settledAt" => nil},
    "snoozed" => %{},
    "unsnoozed" => %{"snoozedUntil" => nil, "snoozedAt" => nil},
    "pinned" => %{},
    "unpinned" => %{"pinnedAt" => nil, "pinOrderKey" => nil},
    "active-reordered" => %{}
  }
  @stamped %{
    "settled" => ["settledAt"],
    "unsettled" => ["unsettledAt"],
    "snoozed" => ["snoozedUntil", "snoozedAt"],
    "pinned" => ["pinnedAt", "pinOrderKey"],
    "active-reordered" => ["activeOrderKey"]
  }

  step ~r/^a thread-(?<event>settled|unsettled|snoozed|unsnoozed|pinned|unpinned|active-reordered) event is recorded$/,
       %{args: [event]} = context do
    assert {:ok, _} = context.reply
    patch = last_thread_patch(context, context.thread)
    set = patch["s"] || %{}
    assert Map.take(set, Map.keys(@recorded[event])) == @recorded[event]

    for key <- @stamped[event] || [],
        do: assert(is_binary(set[key] || patch["a"][key]), "#{key} not set")

    context
  end

  step ~r/^thread "(?<thread>[^"]+)" is snoozed until (?<until>tomorrow 09:00|next Monday 09:00)$/,
       %{args: [thread, until]} = context do
    if World.given?(context) do
      organize(context, thread, "thread.snooze", %{"snoozedUntil" => wake_time(until)}) |> ok!()
    else
      assert {:ok, _} = context.reply
      assert World.thread(context, thread)["snoozedUntil"] == wake_time(until)
      context
    end
  end

  # The stamps are backdated first, so a stamp set anew is told from one kept even
  # when both commands fall in the same millisecond.
  step "a client settles {string} again", %{args: [thread]} = context do
    context =
      World.patch_thread(context, thread, %{"settledAt" => World.iso_from_now(-3_600_000)})

    context
    |> Map.put(:stamp_before, World.thread(context, thread)["settledAt"])
    |> organize(thread, "thread.settle")
  end

  step "no error is reported", context do
    assert {:ok, _} = context.reply
    context
  end

  step "thread {string} keeps its original settled time", %{args: [thread]} = context do
    assert World.thread(context, thread)["settledAt"] == context.stamp_before
    context
  end

  step ~r/^a client snoozes "(?<thread>[^"]+)" until tomorrow 09:00 again$/,
       %{args: [thread]} = context do
    context =
      World.patch_thread(context, thread, %{"snoozedAt" => World.iso_from_now(-3_600_000)})

    # The thread's own wake time, which is the same one even across midnight.
    command = %{
      "type" => "thread.snooze",
      "commandId" => "cmd-snooze-#{System.unique_integer([:positive])}",
      "threadId" => World.thread_id(context, thread),
      "snoozedUntil" => World.thread(context, thread)["snoozedUntil"]
    }

    sent = DateTime.utc_now() |> DateTime.truncate(:millisecond)
    reply = HalC2.Orchestration.dispatch_once(command) |> World.normalize_reply()

    Map.merge(context, %{
      thread: thread,
      snooze_command: command,
      snooze_window: {sent, DateTime.utc_now()},
      reply: reply
    })
  end

  step "thread {string} gets a new snoozed-at time", %{args: [thread]} = context do
    assert {:ok, _} = context.reply
    assert_stamped_by_snooze(context, thread)
    context
  end

  step "a retry of that same snooze command is applied once", context do
    thread = context.thread
    assert_stamped_by_snooze(context, thread)
    old = World.iso_from_now(-7_200_000)
    context = World.patch_thread(context, thread, %{"snoozedAt" => old})

    assert {:ok, _} = HalC2.Orchestration.dispatch_once(context.snooze_command)
    assert World.thread(context, thread)["snoozedAt"] == old

    # Also when the MC stopped after committing the snooze and before recording its
    # outcome: the receipt the commit carried is all there is.
    :ok =
      HalC2.Store.put_meta(
        "command-receipt:" <> context.snooze_command["commandId"],
        JSON.encode!(%{"decided" => 1, "threadId" => World.thread_id(context, thread)})
      )

    assert {:ok, _} = HalC2.Orchestration.dispatch_once(context.snooze_command)
    assert World.thread(context, thread)["snoozedAt"] == old
    context
  end

  step "thread {string} records when it was snoozed", %{args: [thread]} = context do
    assert is_binary(World.thread(context, thread)["snoozedAt"])
    context
  end

  step "thread {string} has no snooze time and no snoozed-at time", %{args: [thread]} = context do
    assert {:ok, _} = context.reply
    assert %{"snoozedUntil" => nil, "snoozedAt" => nil} = World.thread(context, thread)
    context
  end

  step "a client pins {string} with order key {string}", %{args: [thread, key]} = context do
    organize(context, thread, "thread.pin", %{"orderKey" => key})
  end

  step "thread {string} is pinned with order key {string}", %{args: [thread, key]} = context do
    if World.given?(context) do
      context = organize(context, thread, "thread.pin", %{"orderKey" => key}) |> ok!()
      Map.put(context, :pinned_at, World.thread(context, thread)["pinnedAt"])
    else
      assert {:ok, _} = context.reply
      assert %{"pinOrderKey" => ^key, "pinnedAt" => pinned} = World.thread(context, thread)
      assert is_binary(pinned)
      context
    end
  end

  step "a client unpins {string}", %{args: [thread]} = context do
    organize(context, thread, "thread.unpin")
  end

  step "thread {string} is not pinned and has no pinned order key", %{args: [thread]} = context do
    assert {:ok, _} = context.reply
    assert %{"pinnedAt" => nil, "pinOrderKey" => nil} = World.thread(context, thread)
    context
  end

  step "a client moves pinned thread {string} to order key {string}",
       %{args: [thread, key]} = context do
    organize(context, thread, "thread.pin.reorder", %{"orderKey" => key})
  end

  step "the time it was pinned is unchanged", context do
    assert World.thread(context, context.thread)["pinnedAt"] == context.pinned_at
    context
  end

  step "a client moves active thread {string} to order key {string}",
       %{args: [thread, key]} = context do
    organize(context, thread, "thread.active.reorder", %{"orderKey" => key})
  end

  step "thread {string} has active order key {string}", %{args: [thread, key]} = context do
    assert {:ok, _} = context.reply
    assert World.thread(context, thread)["activeOrderKey"] == key
    context
  end

  step "thread {string} is neither settled nor snoozed", %{args: [thread]} = context do
    organized = World.thread(context, thread)
    refute organized["settledOverride"] == "settled"
    assert [nil, nil, nil] == Enum.map(~w(settledAt snoozedUntil snoozedAt), &organized[&1])
    context
  end

  step "the user sends a message to {string}", %{args: [thread]} = context do
    context |> World.providers() |> World.dispatch_message(thread, "carry on") |> ok!()
  end

  step "thread {string} has a delegated task result queued", %{args: [thread]} = context do
    message = "msg-delegated-result"

    context
    |> World.add_message(thread, "user", "<delegated_task_result/>", nil, %{
      "id" => message,
      "createdBy" => "system",
      "delegatedCompletion" => %{"taskIds" => ["task-1"], "acceptedAt" => nil}
    })
    |> World.add_run(thread, "queued", nil, %{"userMessageId" => message, "queuePosition" => 1})
    |> Map.put(:delegated_result, message)
  end

  step "the queued delegated task result is cancelled", context do
    assert [%{"status" => "cancelled", "queuePosition" => nil}] =
             context
             |> World.entities(context.thread, "run")
             |> Enum.filter(&(&1["userMessageId"] == context.delegated_result))

    context
  end

  # --- states a thread cannot rest in -----------------------------------------------

  step "thread {string} waits for an approval", %{args: [thread]} = context do
    waiting(context, thread, "approve the command")
  end

  step "thread {string} waits for an answer to a question", %{args: [thread]} = context do
    waiting(context, thread, "ask me something")
  end

  step "thread {string} has a queued run that has not started", %{args: [thread]} = context do
    context |> World.running_turn(thread) |> World.queue_message(thread, "after that")
  end

  step "thread {string} holds a message the user queued, paused by a Stop",
       %{args: [thread]} = context do
    World.held_queue(context, thread, ["after that"])
  end

  step "thread {string} is idle", %{args: [thread]} = context do
    assert World.entities(context, thread, "run") == []
    context
  end

  defp waiting(context, thread, text) do
    context = context |> World.providers() |> World.dispatch_message(thread, text) |> ok!()

    World.await_state(context, thread, fn state ->
      Enum.any?(HalC2.StreamState.list(state, "runtime-request"), &(&1["status"] == "pending"))
    end)

    context
  end

  step "the command fails and {string} is not snoozed", %{args: [thread]} = context do
    assert {:error, _, _} = context.reply
    assert World.thread(context, thread)["snoozedUntil"] == context.snooze_before["snoozedUntil"]
    context
  end

  step "the command fails because the agent is still working", context do
    assert {:error, error, _} = context.reply
    assert error =~ "running"
    context
  end

  step "a client sends {string} for thread {string}", %{args: [type, thread]} = context do
    World.command(context, %{
      "type" => type,
      "threadId" => thread,
      "orderKey" => "a0",
      "snoozedUntil" => wake_time("tomorrow 09:00")
    })
  end

  step "thread {string} is pinned and snoozed", %{args: [thread]} = context do
    context
    |> organize(thread, "thread.pin", %{"orderKey" => "a0"})
    |> ok!()
    |> organize(thread, "thread.snooze", %{"snoozedUntil" => wake_time("tomorrow 09:00")})
    |> ok!()
    |> then(&Map.put(&1, {:organized, thread}, World.thread(&1, thread)))
  end

  step "thread {string} is unsettled and snoozed", %{args: [thread]} = context do
    context
    |> organize(thread, "thread.unsettle")
    |> ok!()
    |> organize(thread, "thread.snooze", %{"snoozedUntil" => wake_time("tomorrow 09:00")})
    |> ok!()
    |> then(&Map.put(&1, {:organized, thread}, World.thread(&1, thread)))
  end

  step "thread {string} is still pinned and snoozed", %{args: [thread]} = context do
    organized = still_organized(context, thread)
    assert %{"pinOrderKey" => "a0"} = organized
    assert organized["pinnedAt"] != nil
    assert organized["snoozedUntil"] == wake_time("tomorrow 09:00")
    context
  end

  step "thread {string} is still unsettled and snoozed", %{args: [thread]} = context do
    organized = still_organized(context, thread)
    assert %{"settledOverride" => "active"} = organized
    assert organized["unsettledAt"] != nil
    assert organized["snoozedUntil"] == wake_time("tomorrow 09:00")
    context
  end

  defp still_organized(context, thread) do
    organized =
      Map.take(
        World.thread(context, thread),
        ~w(pinnedAt pinOrderKey snoozedUntil snoozedAt settledOverride settledAt unsettledAt)
      )

    assert organized == Map.take(context[{:organized, thread}], Map.keys(organized))
    organized
  end

  # --- automatic settling and what brings a settled thread back --------------------

  # The sweep's command (`HalC2.Orchestration.Settlement`), from a snapshot of the stream.
  defp auto_settle_command(context, thread) do
    state = World.state(context, thread)

    %{
      "type" => "thread.auto-settle",
      "commandId" => "server:auto-settle:#{System.unique_integer([:positive])}",
      "threadId" => World.thread_id(context, thread),
      "snapshotAt" => HalC2.Projection.JS.iso(state.updated_at),
      "settledAt" => World.iso_from_now(0)
    }
  end

  step "the MC settles {string} automatically", %{args: [thread]} = context do
    command = auto_settle_command(context, thread)

    Map.merge(context, %{
      thread: thread,
      reply: World.normalize_reply(HalC2.Orchestration.dispatch(command))
    })
  end

  step "the MC automatically settles {string}", %{args: [thread]} = context do
    context = World.command(context, auto_settle_command(context, thread))
    assert {:ok, _} = context.reply
    context
  end

  # --- a subagent of a pinned thread kept from settling (Upstream #26035) -----------

  step "thread {string} is pinned and kept from settling automatically",
       %{args: [thread]} = context do
    context
    |> organize(thread, "thread.pin", %{"orderKey" => "a0"})
    |> ok!()
    |> organize(thread, "thread.auto-settle.set", %{"enabled" => false})
    |> ok!()
  end

  # A delegated task whose answer ends its turn at once, started by the parent's agent
  # during its own turn (`delegate_task` needs an active run).
  step "{string} starts a subagent", %{args: [thread]} = context do
    context = World.running_turn(context, thread)

    {:ok, %{"taskId" => task, "childThreadId" => child}} =
      World.mcp_tool(context, thread, "delegate_task", %{
        "task" => "say Checked",
        "mode" => "async"
      })

    context
    |> put_in([:threads, "subagent"], child)
    |> Map.merge(%{subagent_task: task, subagent_parent: thread})
  end

  step "the subagent's thread is not pinned", context do
    row = World.await_row(World.thread_id(context, "subagent"), & &1)
    assert row["pinnedAt"] == nil
    assert row["pinOrderKey"] == nil
    context
  end

  # The sweep settles a thread `Settlement.blocker/2` finds nothing against once it has
  # been quiet long enough; the engine then takes the MC's settle.
  step "it settles automatically once it completes", context do
    World.await_state(context, context.subagent_parent, fn state ->
      HalC2.StreamState.get(state, "subagent")[context.subagent_task]["status"] == "completed"
    end)

    row =
      World.await_row(
        World.thread_id(context, "subagent"),
        &(&1["activityRunStatus"] == nil and &1["latestRunId"] != nil)
      )

    assert row["autoSettleDisabledAt"] == nil
    assert Settlement.blocker(row, System.system_time(:millisecond)) == nil

    context = World.command(context, auto_settle_command(context, "subagent"))
    assert {:ok, _} = context.reply
    World.await_row(row["id"], &(&1["settledOverride"] == "settled"))
    context
  end

  step "{string} stays pinned and kept from settling automatically",
       %{args: [thread]} = context do
    row = World.row(context, thread)
    assert row["pinnedAt"] != nil
    assert row["autoSettleDisabledAt"] != nil
    assert Settlement.blocker(row, System.system_time(:millisecond)) != nil
    context
  end

  # Done four days ago, so nothing but the race holds the settle back.
  step "the MC decided to settle {string} automatically", %{args: [thread]} = context do
    at = World.iso_from_now(-World.days(4))

    context =
      context
      |> World.patch_thread(thread, %{"createdAt" => at})
      |> World.add_message(thread, "user", "Ship it", at)
      |> World.add_run(thread, "completed", at)

    Map.put(context, :auto_settle, auto_settle_command(context, thread))
  end

  step "a client unsettles {string} before the MC's settle is applied",
       %{args: [thread]} = context do
    organize(context, thread, "thread.unsettle") |> ok!()
  end

  step "the MC's automatic settle is applied", context do
    Map.put(
      context,
      :reply,
      World.normalize_reply(HalC2.Orchestration.dispatch(context.auto_settle))
    )
  end

  # A settled thread whose agent works on (a turn the user did not start, such as a
  # delegated task's result waking it) and then asks the user something.
  step ~r/^the provider raises (?<need>an approval request|a question for the user) on "(?<thread>[^"]+)"$/,
       %{args: [need, thread]} = context do
    context = World.running_turn(context, thread)

    context =
      World.patch_thread(context, thread, %{
        "settledOverride" => "settled",
        "settledAt" => World.iso_from_now(0),
        "unsettledAt" => nil
      })

    {pid, runtime} = World.codex_runtime(context, thread)
    id = 900_000 + System.unique_integer([:positive])

    request =
      case need do
        "an approval request" ->
          {:request, id, "item/commandExecution/requestApproval",
           %{"itemId" => "approval-#{id}", "command" => "rm -rf build"}}

        "a question for the user" ->
          {:request, id, "item/tool/requestUserInput",
           %{
             "itemId" => "question-#{id}",
             "questions" => [
               %{
                 "id" => "color",
                 "question" => "Which color?",
                 "options" => [%{"label" => "Red"}]
               }
             ]
           }}
      end

    send(pid, {:json_rpc, runtime.conn, request})

    World.await_state(context, thread, fn state ->
      Enum.any?(HalC2.StreamState.list(state, "runtime-request"), &(&1["status"] == "pending"))
    end)

    context
  end

  # A request with no question in it (Codex keeps no `allowCustomAnswer`): dismissed at once.
  step "the provider raises a question nobody could answer on {string}",
       %{args: [thread]} = context do
    context = World.running_turn(context, thread)

    context =
      World.patch_thread(context, thread, %{
        "settledOverride" => "settled",
        "settledAt" => World.iso_from_now(0),
        "unsettledAt" => nil
      })

    {pid, runtime} = World.codex_runtime(context, thread)
    id = 900_000 + System.unique_integer([:positive])

    send(
      pid,
      {:json_rpc, runtime.conn,
       {:request, id, "item/tool/requestUserInput",
        %{"itemId" => "question-#{id}", "questions" => []}}}
    )

    World.await_state(context, thread, fn state ->
      requests = HalC2.StreamState.list(state, "runtime-request")
      requests != [] and Enum.all?(requests, &(&1["status"] != "pending"))
    end)

    context
  end

  step "thread {string} is still settled", %{args: [thread]} = context do
    assert %{"settledOverride" => "settled", "unsettledAt" => nil} = World.thread(context, thread)
    context
  end

  step "the request is pending on {string}", %{args: [thread]} = context do
    assert Enum.any?(
             World.entities(context, thread, "runtime-request"),
             &(&1["status"] == "pending")
           )

    context
  end

  # As a message brings a settled thread back: no override is left, so it can settle
  # again once the user is done with it.
  step "thread {string} is no longer settled", %{args: [thread]} = context do
    organized = World.thread(context, thread)
    assert %{"settledOverride" => nil, "settledAt" => nil} = organized
    assert is_binary(organized["unsettledAt"])
    context
  end

  # --- the user's newest message waiting for its turn --------------------------------

  @offsets %{
    "30 seconds ago" => -30_000,
    "30 seconds from now" => 30_000,
    "5 minutes ago" => -300_000,
    "5 minutes from now" => 300_000
  }

  step ~r/^the user's newest message on "(?<thread>[^"]+)" is stamped (?<stamped>.+) and no turn has picked it up$/,
       %{args: [thread, stamped]} = context do
    World.add_message(context, thread, "user", "Ship it", World.iso_from_now(@offsets[stamped]))
  end

  step "the user's newest message on {string} arrived 30 seconds ago",
       %{args: [thread]} = context do
    World.add_message(context, thread, "user", "Ship it", World.iso_from_now(-30_000))
    |> Map.put(:thread, thread)
  end

  step "a turn requested after that message has ended", context do
    World.add_run(context, context.thread, "completed", World.iso_from_now(-20_000))
  end

  # The MC records a provider session that failed on the run it was taking.
  step "the provider session of {string} is in an error state", %{args: [thread]} = context do
    World.add_run(context, thread, "failed", World.iso_from_now(-90_000))
  end

  # The ids `HalC2.AgentSessions` gives an imported message and its turn item.
  step "the newest message on {string} was imported from an agent session a minute ago",
       %{args: [thread]} = context do
    id = World.thread_id(context, thread)
    at = World.iso_from_now(-60_000)

    context
    |> World.add_message(thread, "user", "Ship it", at, %{
      "id" => "#{id}:000001",
      "creationSource" => "server"
    })
    |> World.put_entity(thread, "turn-item", "agent-session-import:turn-item:#{id}:000001", %{
      "s" => %{
        "id" => "agent-session-import:turn-item:#{id}:000001",
        "threadId" => id,
        "type" => "user_message",
        "messageId" => "#{id}:000001",
        "status" => "completed",
        "updatedAt" => at
      }
    })
  end
end
