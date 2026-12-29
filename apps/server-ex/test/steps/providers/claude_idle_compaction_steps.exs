defmodule HalC2.Steps.Providers.ClaudeIdleCompaction do
  @moduledoc """
  Steps for the idle compaction scenarios in `features/providers/claude.feature`
  (`HalC2.Claude.IdleCompaction`). The sweep runs on the scenario's clock: a step
  calls `IdleCompaction.sweep/1` with the moment it stands for, counted from when
  the fake Claude's prompt cache expires ("cache 1h" in a message, `fake_claude.py`).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Claude.IdleCompaction
  alias HalC2.StreamState
  alias HalC2.Test.Mc.World

  import HalC2.Projection.JS, only: [epoch_ms: 1]

  @thread "Claude work"
  @lead 120_000

  @modes %{
    "Before the cache expires" => "beforeCacheExpires",
    "When you return" => "onReturn",
    "Never" => "off"
  }

  # Read back after "the MC reads its settings", it is what the client was shown;
  # otherwise it is the user's choice.
  step "idle Claude threads are set to compact {string}", %{args: [label]} = context do
    mode = Map.fetch!(@modes, label)

    case context[:read_settings] do
      nil ->
        World.update_settings(context, %{"idleCompaction" => mode})

      settings ->
        assert settings["idleCompaction"] == mode
        assert settings["compactIdleThreads"] == (mode == "beforeCacheExpires")
        context
    end
  end

  # --- the core: compacted before the cache expires, unless used again ---------------

  step "a Claude thread finished a turn and Claude reported its prompt cache lasts an hour",
       context do
    cached_turn(context)
  end

  step "the thread has been idle for 58 minutes", context do
    sweep(context, context.expires - @lead)
  end

  step "the thread is compacted with a message sent by HAL-C2", context do
    compacted(context)
    [message] = compact_messages(context)
    assert %{"createdBy" => "system", "creationSource" => "server"} = message
    context
  end

  step "the user's next message only reprocesses the summary", context do
    # The compaction's own usage is the summary's size, which the next request reads.
    assert %{"usedTokens" => used} = latest_usage(context)
    assert used < 2_000
    context
  end

  step "a Claude thread is waiting to be compacted before its prompt cache expires", context do
    context = cached_turn(context)
    due = context.expires - 60_000
    id = World.thread_id(context, @thread)
    command = IdleCompaction.command(HalC2.Streams.state(id), id, due)
    assert %{"text" => "/compact"} = command
    Map.merge(context, %{due: due, stale: command})
  end

  step "the user sends a message first", context do
    World.finish_turn(context, @thread, "thanks")
    context
  end

  step "the thread is not compacted", context do
    context = sweep(context, context.due)
    assert context.swept == []

    # A compaction worked out before the thread was used is refused when it arrives.
    if context[:stale], do: assert({:error, _} = HalC2.Orchestration.dispatch(context.stale))

    assert compact_messages(context) == []
    refute "/compact" in prompts(context)
    context
  end

  # --- a compaction the MC started is told of nowhere (upstream #25122) ----------------

  step "idle Claude threads are compacted before their prompt cache expires", context do
    World.put_env("FAKE_CLAUDE_HOLD_COMPACT", "1")
    World.update_settings(context, %{"idleCompaction" => "beforeCacheExpires"})
  end

  step "the user's last message in {string} was {string}", %{args: [thread, text]} = context do
    rested(context, thread, "#{text}, cache 1h")
  end

  step "the user has read {string}", %{args: [thread]} = context do
    context = context |> rested(thread) |> World.watch_shell("desktop")
    id = World.thread_id(context, thread)
    visit = %{"type" => "thread.visit", "threadId" => id, "visitedAt" => World.iso_from_now(0)}
    {{:ok, _}, context} = World.dispatch(context, visit)
    World.await_row(id, &(&1["lastVisitedAt"] >= &1["latestRunCompletedAt"]))
    World.watch_shell(context, "phone")
  end

  # Under way, then over: what a client that connects sees is read at each.
  step "the MC compacts the idle thread {string}", %{args: [thread]} = context do
    context = context |> rested(thread) |> compacting(thread)
    context = Map.put(context, :shown_working, shown(context, thread))
    context |> compact_ends(thread, :compacted) |> Map.put(:shown_after, shown(context, thread))
  end

  step "the MC compacted the idle thread {string}", %{args: [thread]} = context do
    context |> compacting(thread) |> compact_ends(thread, :compacted)
  end

  step "the MC's compaction of the idle thread {string} fails", %{args: [thread]} = context do
    context |> rested(thread) |> compacting(thread) |> compact_ends(thread, :failed)
  end

  step "{string} does not show as Working in the sidebar and does not move",
       %{args: [_thread]} = context do
    before = context.at_rest

    # What a row's pill, its place and its age are read from.
    keys =
      ~w(status activeRunId activityRunStatus activityRunStartedAt latestRunId latestRunRequestedAt
         latestRunStartedAt latestRunCompletedAt latestUserMessageAt latestUserAuthoredMessageAt
         pendingBackgroundTasks settledOverride unsettledAt lastVisitedAt lastError)

    for row <- [context.shown_working, context.shown_after] do
      assert Map.take(row, keys) == Map.take(before, keys)
      assert row["status"] == "completed" and row["activityRunStatus"] == nil
      refute Map.has_key?(row, "quietActivity")
    end

    # The MC itself knows better: a sweep or a restart must not take the thread for idle.
    assert %{"activityRunStatus" => "running"} = context.kept_working
    context
  end

  step "no notification says {string} is done", %{args: [_thread]} = context do
    assert alerts([context.at_rest, context.kept_working, context.kept_after]) == []
    context
  end

  step ~r/^the timeline of "(?<thread>[^"]+)" shows "(?<title>[^"]+)" with the token counts$/,
       %{args: [thread, title]} = context do
    assert [
             %{
               "status" => "completed",
               "title" => ^title,
               "beforeTokenCount" => 140_000,
               "afterTokenCount" => 1192
             }
           ] = compactions(context, thread)

    context
  end

  step "{string} shows the failure in the sidebar and the timeline",
       %{args: [thread]} = context do
    [_, %{"id" => run, "status" => "failed"}] = World.runs(context, thread)
    row = shown(context, thread)
    assert %{"status" => "failed", "latestRunId" => ^run, "lastError" => error} = row
    assert error =~ "Prompt is too long"
    assert [%{"kind" => "failed"}] = alerts([context.at_rest, row])
    assert [%{"status" => "failed"}] = compactions(context, thread)

    assert Enum.any?(
             World.entities(context, thread, "turn-item"),
             &(&1["type"] == "error" and &1["runId"] == run)
           )

    context
  end

  step "the latest message of {string} is still {string}", %{args: [thread, text]} = context do
    [message] =
      for m <- World.entities(context, thread, "message"),
          m["role"] == "user" and m["text"] =~ text,
          do: m

    row = shown(context, thread)
    assert row["latestUserMessageAt"] == message["updatedAt"]
    assert row["latestUserAuthoredMessageAt"] == message["createdAt"]
    context
  end

  # It settles three days after its last activity, which is still the user's turn, an hour
  # before the compaction.
  step "{string} settles on its own as if the compaction had not run",
       %{args: [thread]} = context do
    row = context.shown_after
    ended = epoch_ms(context.at_rest["latestRunCompletedAt"])
    three_days = 3 * 24 * 3_600_000
    rules = %{on_merge: true, after_days: 3, keep: false, wakes: false, gates: %{}}
    settles = &(HalC2.Orchestration.Settlement.settled_at(row, nil, &1, rules) != nil)

    refute settles.(ended + three_days - 60_000)
    assert settles.(ended + three_days + 60_000)

    # Nor is the "/compact" a message still waiting for its run, which holds a settle back.
    id = World.thread_id(context, thread)

    assert {:ok, _} =
             HalC2.Orchestration.dispatch(%{
               "type" => "thread.settle",
               "commandId" => "settle:#{id}",
               "threadId" => id
             })

    context
  end

  # --- compacted before the user's next message --------------------------------------

  # At rest since a turn that left that much history; the MC's sweep ran just before the
  # cache expired, as it does for a thread set to it.
  step ~r/^a Claude thread with (?<tokens>[\d,]+) tokens of history (?:that )?has been idle for (?<n>\d+) (?<unit>hours|minutes)$/,
       %{args: [tokens, n, unit]} = context do
    context =
      context |> cached_turn() |> holds(tokens |> String.replace(",", "") |> String.to_integer())

    ms = String.to_integer(n) * if(unit == "hours", do: 3_600_000, else: 60_000)
    context = if unit == "hours", do: sweep(context, context.expires - 60_000), else: context
    if context[:swept] not in [nil, []], do: compacted(context)
    context |> idle_since(@thread, ms) |> returns()
  end

  step "the composer offers {string} on a long idle Claude thread", %{args: [chip]} = context do
    context |> long_idle() |> offers(chip) |> stays_at_it()
  end

  step "the composer offers {string} for the next send", %{args: [chip]} = context do
    context |> offers(chip) |> stays_at_it()
  end

  # What a client sends for the chip as it stands: `compactFirst`, or nothing of it.
  step "the user switches it to {string} and sends {string}",
       %{args: ["Keep " <> _, text]} = context do
    context |> Map.put(:keeps, true) |> sends(text)
  end

  step "the conversation is compacted first", context do
    # Claude is at it, and the message waits for it.
    assert [_, %{"status" => compacting}, %{"status" => "queued"}] = await_compacting(context)
    assert compacting in ~w(starting running)
    context
  end

  step "{string} is sent once compaction finishes", %{args: [text]} = context do
    refute text in prompts(context)
    context = compact_ends(context, @thread, :compacted, ["completed", "completed", "completed"])
    assert ["/compact", ^text] = context |> prompts() |> Enum.take(-2)
    context
  end

  step "{string} is sent with the full history and nothing is compacted",
       %{args: [text]} = context do
    World.await_runs(context, @thread, ["completed", "completed"])
    sent_alone(context, text)
  end

  # The MC keeps no such choice: the thread rests again, and is offered as before.
  step "the choice is cleared once that turn starts", context do
    World.finish_turn(context, @thread, "Go on, cache 1h")
    context = context |> holds(140_000) |> idle_since(@thread, 2 * 3_600_000) |> returns()
    context |> Map.delete(:keeps) |> offers("Compact 140k")
  end

  step "a long idle Claude thread that would compact before its next Claude send", context do
    context |> long_idle() |> offers("Compact 140k")
  end

  step "the user switches the thread's model to Codex", context do
    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.model-selection.set",
        "commandId" => "to-codex",
        "threadId" => World.thread_id(context, @thread),
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.5"}
      })

    returns(context)
  end

  step "the compact chip disappears from the composer", context do
    refute offered?(context)
    context
  end

  # The message still says to compact first, as one sent before the client heard of it does.
  step "the thread hands off to Codex immediately without compacting Claude first", context do
    World.await_runs(context, @thread, ["completed", "completed"])
    assert [_, %{"providerInstanceId" => "codex"}] = World.runs(context, @thread)
    assert compact_messages(context) == []
    refute "/compact" in prompts(context)
    context
  end

  step "the composer offers no compact chip", context do
    refute offered?(context)
    context
  end

  step "the next message is sent as it is", context do
    context = sends(context, "Carry on")
    World.await_runs(context, @thread, ["completed", "completed"])
    sent_alone(context, "Carry on")
  end

  step "the thread is compacted once, with those instructions", context do
    World.await_runs(context, @thread, ["completed", "completed"])
    sent = "/compact keep the API notes"
    assert [^sent] = for("/compact" <> _ = prompt <- prompts(context), do: prompt)
    assert compact_messages(context) == []
    context
  end

  step "the conversation is compacted first and then {string} is sent",
       %{args: [text]} = context do
    await_compacting(context)
    context = compact_ends(context, @thread, :compacted, ["completed", "completed", "completed"])
    assert ["/compact", ^text] = context |> prompts() |> Enum.take(-2)
    context
  end

  # The message is there for what else a client reads it for; it says it is the MC's.
  step "the timeline shows no {string} message", %{args: [text]} = context do
    await_compacting(context)
    [%{"id" => id} = message] = compact_messages(context)
    assert %{"text" => ^text, "createdBy" => "system", "idleCompaction" => "onReturn"} = message
    item = Enum.find(World.entities(context, @thread, "turn-item"), &(&1["messageId"] == id))
    assert item["idleCompaction"] == "onReturn"
    context
  end

  step "the working row reads {string} while {string} waits", %{args: [reads, text]} = context do
    assert [%{"status" => "running", "title" => ^reads}] = compactions(context, @thread)
    assert [{^text, run}] = waiting(context)
    refute run["queueHeld"]
    context
  end

  step "once it ends the divider reads {string} with the token counts before and after",
       %{args: [reads]} = context do
    context = compact_ends(context, @thread, :compacted, ["completed", "completed", "completed"])
    assert [%{"status" => "completed", "title" => ^reads} = item] = compactions(context, @thread)
    assert %{"beforeTokenCount" => 140_000, "afterTokenCount" => 1192} = item
    context
  end

  step "a long idle Claude thread was not compacted before its prompt cache expired", context do
    context = context |> cached_turn() |> idle_since(@thread, 2 * 3_600_000)
    context = sweep(context, System.system_time(:millisecond))
    assert context.swept == []
    context
  end

  step "the user returns to the thread", context do
    returns(context)
  end

  step "the composer offers to compact on the next send", context do
    context = context |> offers("Compact 140k") |> sends("Carry on")

    # Taken up, the conversation is compacted first and the message follows.
    World.await_runs(context, @thread, ["completed", "completed", "completed"])
    assert ["/compact", "Carry on"] = context |> prompts() |> Enum.take(-2)
    context
  end

  step "the thread was already compacted before its prompt cache expired", context do
    assert [%{"idleCompaction" => "beforeCacheExpires"}] = compact_messages(context)
    refute Map.has_key?(context.returned, "compactOffer")
    context
  end

  step "the composer offers no compact chip and nothing is compacted", context do
    refute offered?(context)

    # Nor for a client that has yet to hear of the choice.
    context = sends(context, "Carry on")
    World.await_runs(context, @thread, ["completed", "completed"])
    sent_alone(context, "Carry on")
  end

  # --- edge cases --------------------------------------------------------------------

  step "a Claude thread's latest run completed after a delegated task finished", context do
    context =
      context |> World.providers() |> World.launch_on(@thread, "claudeAgent", "hello")

    World.await_runs(context, @thread, ["completed"])
    [%{"id" => earlier}] = World.runs(context, @thread)
    World.finish_turn(context, @thread, "carry on, cache 1h")
    Map.merge(context, %{earlier: earlier, expires: expires(context)})
  end

  step "the earlier run reports that it completed a moment later", context do
    later = HalC2.Projection.JS.iso(System.system_time(:millisecond))

    World.put_entity(context, @thread, "run", context.earlier, %{"s" => %{"completedAt" => later}})
  end

  step "the thread is compacted before its prompt cache expires", context do
    context |> sweep(context.expires - 60_000) |> compacted()
  end

  step ~r/^the user queued a follow-up while Claude was working and it was (?<change>removed from the queue|turned into a steer)$/,
       %{args: [change]} = context do
    context = context |> World.providers() |> World.launch_on(@thread, "claudeAgent", "wait")
    World.await_runs(context, @thread, ["running"])
    # Claude names its session as it takes the prompt. A turn that ended before then would
    # leave no session to compact, and the next message would open a new one.
    World.await_state(context, @thread, fn state ->
      Enum.any?(
        StreamState.list(state, "provider-thread"),
        &get_in(&1, ["nativeThreadRef", "nativeId"])
      )
    end)

    {{:ok, _}, context} =
      World.send_message(context, @thread, "a follow-up, cache 1h", %{
        "modelSelection" => World.thread(context, @thread)["modelSelection"]
      })

    World.await_runs(context, @thread, ["running", "queued"])
    [%{"id" => running}, %{"id" => queued}] = World.runs(context, @thread)
    id = World.thread_id(context, @thread)

    command =
      if change == "turned into a steer",
        do: %{
          "type" => "queued-message.promote-to-steer",
          "queuedRunId" => queued,
          "targetRunId" => running
        },
        else: %{"type" => "queued-run.cancel", "runId" => queued}

    assert {:ok, _} =
             HalC2.Orchestration.dispatch(
               Map.merge(command, %{"threadId" => id, "commandId" => "follow-up:#{queued}"})
             )

    World.await_runs(context, @thread, ["running", "cancelled"])
    Map.put(context, :change, change)
  end

  step "Claude's run completes and the thread stays idle", context do
    # A steer is a message the fake Claude answers with a cached turn; with the follow-up
    # removed, Claude finishes the waiting turn the same way.
    if context.change == "removed from the queue" do
      claude_says(context, %{
        "type" => "stream_event",
        "event" => %{"type" => "message_start", "message" => %{"id" => "m-done"}}
      })

      claude_says(context, %{
        "type" => "assistant",
        "message" => %{
          "id" => "m-done",
          "role" => "assistant",
          "content" => [%{"type" => "text", "text" => "Done"}],
          "usage" => %{
            "input_tokens" => 10,
            "cache_read_input_tokens" => 139_000,
            "cache_creation_input_tokens" => 940,
            "output_tokens" => 50,
            "cache_creation" => %{"ephemeral_1h_input_tokens" => 940}
          }
        }
      })

      claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    end

    World.await_runs(context, @thread, ["completed", "cancelled"])
    Map.put(context, :expires, expires(context))
  end

  step "Claude asks whether to compact before resuming a long idle conversation", context do
    context = resumed(context, @thread, "claudeAgent")
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  step "Claude is told to continue", context do
    assert "resume continue" in World.replies(context, @thread)
    context
  end

  step "the user is not asked", context do
    refute_asked(context, @thread)
    context
  end

  step "the Claude instance {string} is set to compact idle threads {string}",
       %{args: [name, label]} = context do
    instance(context, name, Map.fetch!(@modes, label))
  end

  step "the Claude instance {string} uses the default", %{args: [name]} = context do
    instance(context, name, "default")
  end

  step "long idle threads on each instance are resumed", context do
    Enum.reduce(context.instances, World.providers(context), fn {name, instance}, context ->
      resumed(context, name, instance)
    end)
  end

  step "the {string} thread is not offered compaction", %{args: [name]} = context do
    World.await_runs(context, name, ["completed", "completed"])
    assert "resume continue" in World.replies(context, name)
    refute_asked(context, name)
    context
  end

  step "the {string} thread is offered compaction on the next send", %{args: [name]} = context do
    assert %{"kind" => "user_input"} = World.await_request(context, name)
    context
  end

  step "a Claude thread's delegated task finishes just before its cache expires", context do
    context = cached_turn(context)
    [%{"id" => run_id}] = World.runs(context, @thread)
    context = Map.put(context, :run_id, run_id)
    due = context.expires - 60_000

    # The task ended; its result is still to reach the thread.
    World.put_entity(context, @thread, "subagent", "task-1", %{
      "s" => %{
        "id" => "task-1",
        "origin" => "app_owned",
        "title" => "Survey the repo",
        "status" => "completed",
        "result" => "Two folders.",
        "runId" => context.run_id,
        "completionDelivery" => %{"state" => "pending"}
      }
    })

    context = sweep(context, due)
    assert context.swept == []
    Map.put(context, :due, due)
  end

  # The MC delivers the pending result as it does once a run ends: a wake turn.
  step "the task's result starts a turn on the thread", context do
    :ok = HalC2.Orchestration.Delegation.flush_pending(World.thread_id(context, @thread))

    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  # --- the setting -------------------------------------------------------------------

  step ~r/^the settings saved compacting idle threads as (?<saved>on|off)$/,
       %{args: [saved]} = context do
    HalC2.Test.Mc.ensure(HalC2.Settings)
    {settings, version} = HalC2.Settings.get()

    settings =
      settings |> Map.delete("idleCompaction") |> Map.put("compactIdleThreads", saved == "on")

    {:ok, _} = HalC2.Settings.put(settings, version)
    context
  end

  step "the MC reads its settings", context do
    {%{"settings" => settings}, context} = World.call!(context, "hal-c2.readSettings")
    Map.put(context, :read_settings, settings)
  end

  # It reads the document and writes it back whole, without the choice it does not know.
  step ~r/^a client that knows only the on\/off switch connects$/, context do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    Map.put(context, :old_client, {Map.delete(settings, "idleCompaction"), version})
  end

  step ~r/^it connects and shows the switch (?<shown>on|off)$/, %{args: [shown]} = context do
    {settings, _} = context.old_client
    assert settings["compactIdleThreads"] == (shown == "on")
    context
  end

  # A switch shown off is turned on first; only then can it be turned off.
  step "turning the switch off from that client sets {string}", %{args: [label]} = context do
    {settings, _} = context.old_client
    context = if settings["compactIdleThreads"], do: context, else: old_write(context, true)
    context = old_write(context, false)

    assert HalC2.Settings.settings()["idleCompaction"] == Map.fetch!(@modes, label)
    {%{"settings" => read}, context} = World.call!(context, "hal-c2.readSettings")
    assert read["compactIdleThreads"] == false
    context
  end

  # --- helpers -----------------------------------------------------------------------

  # Two hours at rest after a turn of 140,000 tokens.
  defp long_idle(context) do
    context |> cached_turn() |> idle_since(@thread, 2 * 3_600_000) |> returns()
  end

  # The thread as a client sees it on the user's return, and what their messages go with:
  # `compactFirst` unless they switched that off, whatever has changed since.
  defp returns(context) do
    context
    |> Map.put(:returned, shown(context, @thread))
    |> Map.put(:send_message, &sends/2)
  end

  defp sends(context, text) do
    fields = if context[:keeps], do: %{}, else: %{"compactFirst" => true}
    World.post_message(context, @thread, text, fields)
  end

  # The chip's text is the row's offer, now that it stands.
  defp offers(context, "Compact 140k") do
    assert %{"tokens" => 140_000, "from" => from} = context.returned["compactOffer"]
    assert epoch_ms(from) <= System.system_time(:millisecond)
    assert offered?(context)
    context
  end

  # Claude stays at the compaction the message brings, until the scenario ends it.
  defp stays_at_it(context) do
    File.write!(System.fetch_env!("FAKE_CLAUDE_COMPACT_FILE"), "hold")
    context
  end

  defp holds(context, tokens) do
    [%{"id" => id, "tokenUsage" => usage} | _] =
      context
      |> World.entities(@thread, "provider-turn")
      |> Enum.sort_by(&(&1["ordinal"] || 0), :desc)

    usage = Map.put(usage, "usedTokens", tokens)
    World.put_entity(context, @thread, "provider-turn", id, %{"s" => %{"tokenUsage" => usage}})
  end

  defp await_compacting(context) do
    World.await_state(context, @thread, fn _ ->
      match?([%{"status" => "running"}], compactions(context, @thread))
    end)

    World.runs(context, @thread)
  end

  defp waiting(context), do: World.queued(context, @thread)

  defp sent_alone(context, text) do
    assert text == List.last(prompts(context))
    refute "/compact" in prompts(context)
    assert compact_messages(context) == []
    context
  end

  # `thread` rests an hour after a turn of 140,000 tokens, its cache about to expire.
  defp rested(context, thread, text \\ "hello cache 1h") do
    if context[:at_rest] do
      context
    else
      context = context |> World.providers() |> World.launch_on(thread, "claudeAgent", text)
      World.await_runs(context, thread, ["completed"])
      context = idle_since(context, thread, 58 * 60_000 + 30_000)
      Map.put(context, :at_rest, shown(context, thread))
    end
  end

  # As if `thread` had done nothing for `ms`: its turn, and the cache it wrote, are older.
  defp idle_since(context, thread, ms) do
    context = World.backdate_thread(context, thread, ms)

    for %{"id" => id, "tokenUsage" => %{"promptCacheExpiresAt" => at} = usage} <-
          World.entities(context, thread, "provider-turn") do
      at = HalC2.Projection.JS.iso(epoch_ms(at) - ms)
      usage = Map.put(usage, "promptCacheExpiresAt", at)
      World.put_entity(context, thread, "provider-turn", id, %{"s" => %{"tokenUsage" => usage}})
    end

    context
  end

  # The MC sends its "/compact", and Claude is at it.
  defp compacting(context, thread) do
    :ok = HalC2.Streams.flush_shell(World.thread_id(context, thread))
    assert [%{"idleCompactionOfRunId" => _}] = IdleCompaction.sweep()

    World.await_state(context, thread, fn _ ->
      match?([%{"status" => "running"}], compactions(context, thread))
    end)

    Map.put(context, :kept_working, kept(context, thread))
  end

  defp compact_ends(context, thread, how, statuses \\ nil) do
    ending =
      case how do
        :compacted ->
          %{
            "type" => "system",
            "subtype" => "compact_boundary",
            "uuid" => "compacted-1",
            "compact_metadata" => %{
              "trigger" => "manual",
              "pre_tokens" => 140_000,
              "post_tokens" => 1192
            }
          }

        :failed ->
          %{
            "type" => "system",
            "subtype" => "status",
            "status" => nil,
            "compact_result" => "failed",
            "compact_error" => "Prompt is too long"
          }
      end

    result = %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "num_turns" => 0,
      "result" => "",
      "local_command" => "compact"
    }

    for message <- [ending, result], do: claude_says(context, thread, message)
    ended = if how == :failed, do: "failed", else: "completed"
    World.await_runs(context, thread, statuses || ["completed", ended])
    Map.put(context, :kept_after, kept(context, thread))
  end

  # The thread's row as the MC keeps it, and as a client that connects now is sent it.
  defp kept(context, thread) do
    :ok = HalC2.Streams.flush_shell(World.thread_id(context, thread))
    :ok = HalC2.Shell.sync()
    World.row(context, thread)
  end

  defp shown(context, thread) do
    kept(context, thread)
    World.fresh_shell(context)[World.thread_id(context, thread)]
  end

  # The alerts a phone gets as the thread's row goes through `rows`.
  defp alerts(rows) do
    alias HalC2.Push.Alerts
    [first | later] = for row <- rows, do: Alerts.thread("here", row, "shop")

    {_, due} =
      Enum.reduce(later, {Alerts.baseline(%{}, [first]), []}, fn thread, {seen, due} ->
        {seen, more} = Alerts.observe(seen, [thread], 0)
        {seen, due ++ more}
      end)

    for alert <- due, do: Map.new(alert, fn {key, value} -> {to_string(key), value} end)
  end

  defp compactions(context, thread),
    do: Enum.filter(World.entities(context, thread, "turn-item"), &(&1["type"] == "compaction"))

  # What a client shows the chip by: the row's offer, and the instance's choice.
  defp offered?(context) do
    offer = context.returned["compactOffer"]
    instance = context.returned["modelSelection"]["instanceId"]

    offer != nil and offer["providerInstanceId"] == instance and
      epoch_ms(offer["from"]) <= System.system_time(:millisecond) and
      World.provider(context, instance)["idleCompaction"] in ~w(onReturn beforeCacheExpires)
  end

  defp cached_turn(context) do
    how = Path.join(HalC2.Test.Mc.tmp_dir(context.mc, "compact"), "how")
    World.put_env("FAKE_CLAUDE_COMPACT_FILE", how)

    context =
      context |> World.providers() |> World.launch_on(@thread, "claudeAgent", "hello cache 1h")

    World.await_runs(context, @thread, ["completed"])
    Map.put(context, :expires, expires(context))
  end

  # When the latest usage says the prompt cache expires, an hour after its request.
  defp expires(context) do
    usage = latest_usage(context)
    assert usage["promptCacheTtlMs"] == 3_600_000
    epoch_ms(usage["promptCacheExpiresAt"])
  end

  # The usage last reported: of the latest run that reported any, its latest provider turn's.
  defp latest_usage(context) do
    stream = World.stream(context, @thread)

    runs =
      for {run, i} <- Enum.with_index(World.runs(context, @thread)), into: %{}, do: {run["id"], i}

    attempts =
      for a <- StreamState.list(stream, "run-attempt"), into: %{}, do: {a["id"], runs[a["runId"]]}

    stream
    |> StreamState.list("provider-turn")
    |> Enum.filter(&is_map(&1["tokenUsage"]))
    |> Enum.max_by(&{attempts[&1["runAttemptId"]] || -1, &1["ordinal"] || 0})
    |> Map.fetch!("tokenUsage")
  end

  defp sweep(context, now) do
    :ok = HalC2.Streams.flush_shell(World.thread_id(context, @thread))
    Map.put(context, :swept, IdleCompaction.sweep(now))
  end

  defp compacted(context) do
    assert [%{"messageId" => id, "text" => "/compact", "createdBy" => "system"}] = context.swept
    runs = World.runs(context, @thread)
    # The compaction's run ends like any turn, the run included if it is not listed yet.
    pending = if Enum.any?(runs, &(&1["userMessageId"] == id)), do: [], else: ["completed"]
    World.await_runs(context, @thread, Enum.map(runs, &done(&1["status"])) ++ pending)
    assert "/compact" in prompts(context)
    assert [_] = compact_messages(context)
    context
  end

  defp done(status) when status in ~w(preparing queued starting running), do: "completed"
  defp done(status), do: status

  defp compact_messages(context) do
    for m <- context |> World.stream(@thread) |> StreamState.list("message"),
        m["role"] == "user" and m["text"] == "/compact",
        do: m
  end

  defp prompts(context) do
    for prompt <- World.provider_prompts(context, "claudeAgent"),
        do: if(is_map(prompt), do: prompt["text"], else: prompt) |> to_string() |> String.trim()
  end

  # A thread on `instance` finished a turn, its Claude process went away, and the next
  # message resumes a conversation the fake Claude finds long and old enough to ask about.
  defp resumed(context, title, instance) do
    context = context |> World.providers() |> World.launch_on(title, instance, "hello")
    World.await_runs(context, title, ["completed"])
    :ok = HalC2.Orchestration.release_session(World.thread_id(context, title))
    World.send_turn(context, title, "long session")
  end

  defp refute_asked(context, title) do
    stream = World.stream(context, title)
    assert StreamState.list(stream, "runtime-request") == []
    refute Enum.any?(StreamState.list(stream, "turn-item"), &(&1["type"] == "user_input_request"))
  end

  defp instance(context, name, mode) do
    id = "claude-" <> String.downcase(name)

    context =
      World.update_settings(context, %{
        "providerInstances" => %{
          id => %{
            "driver" => "claudeAgent",
            "enabled" => true,
            "displayName" => "Claude (#{name})",
            "config" => %{"idleCompaction" => mode}
          }
        }
      })

    Map.update(context, :instances, [{name, id}], &(&1 ++ [{name, id}]))
  end

  defp old_write(context, switch) do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    settings = settings |> Map.delete("idleCompaction") |> Map.put("compactIdleThreads", switch)

    {%{"version" => _}, context} =
      World.call!(context, "hal-c2.writeSettings", %{"settings" => settings, "version" => version})

    Map.put(context, :old_client, {settings, version})
  end

  defp claude_says(context, thread \\ @thread, message) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, thread))
    send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})
  end
end
