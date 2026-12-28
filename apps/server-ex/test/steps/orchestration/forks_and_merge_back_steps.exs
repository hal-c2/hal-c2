defmodule HalC2.Steps.Orchestration.ForksAndMergeBack do
  @moduledoc """
  Steps for `features/mc/orchestration/forks-and-merge-back.feature`: real turns on
  the fake provider CLIs (`test/support/fake_codex.py`, `fake_claude.py`,
  `fake_acp.py`), forks and merge-backs dispatched as a client does. What each fake
  was sent is read back with `World.provider_prompts/2`.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc.World

  @models %{
    "codex" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
    "claudeAgent" => %{"instanceId" => "claudeAgent", "model" => "haiku"},
    "grok" => %{"instanceId" => "grok", "model" => "grok-build"},
    "opencode" => %{"instanceId" => "opencode", "model" => "openai/gpt-4.1"},
    "pi" => %{"instanceId" => "pi", "model" => "fake/one"}
  }

  # One character of three code points: a woman, a joiner and a laptop.
  @emoji "👩‍💻"

  # --- setup ---------------------------------------------------------------------

  step "thread {string} titled {string} has completed runs {int} and {int} on {string}",
       %{args: [thread, title, _first, last, driver]} = context do
    context
    |> World.create_thread(thread, nil, %{"title" => title, "modelSelection" => @models[driver]})
    |> complete_through(thread, last)
  end

  # The features of the MCP tools name a thread by its exact id ("mcp:4f1c").
  step "thread {string} exists", %{args: [thread]} = context do
    if String.ends_with?(context.feature_file, [
         "/mcp-thread-tools.feature",
         "/mcp-queue-project-and-pull-request-tools.feature"
       ]),
       do: World.named_thread(context, thread, "demo"),
       else: World.create_thread(context, thread)
  end

  # Also threads/fork-and-lineage.feature, whose threads fork through `World.fork_thread/3`
  # (the source's latest finished run).
  step "{string} is a fork of {string}", %{args: [fork, source]} = context do
    if String.contains?(context.feature_file, "/mc/orchestration/") do
      fork!(context, source, fork, :latest)
    else
      context = World.fork_thread(context, source, fork)

      assert World.thread(context, fork)["lineage"]["parentThreadId"] ==
               World.thread_id(context, source)

      context
    end
  end

  step "{string} is a fork of {string} at run {int}", %{args: [fork, source, n]} = context do
    fork!(context, source, fork, {:run, n})
  end

  step "{string} is a fork of {string} at run {int} on {string}",
       %{args: [fork, source, n, driver]} = context do
    context =
      context
      |> on_native_provider(source, driver)
      |> fork!(source, fork, {:run, n})

    World.patch_thread(context, fork, %{"modelSelection" => @models[driver]})
  end

  # A fork "on" a provider that forks natively is a fork of that provider's own
  # conversation, so the source's runs are that provider's. The Background runs
  # "t1" on Codex; where a scenario forks it on Claude, "t1" is run again on
  # Claude (a new thread under the same name) before the fork is taken.
  defp on_native_provider(context, source, driver) when driver in ~w(codex claudeAgent) do
    current = get_in(World.thread(context, source), ["modelSelection", "instanceId"])

    if current == driver do
      context
    else
      title = World.thread(context, source)["title"]
      runs = length(World.runs(context, source))

      context
      |> World.create_thread(source, nil, %{
        "title" => title,
        "modelSelection" => @models[driver]
      })
      |> complete_through(source, runs)
    end
  end

  defp on_native_provider(context, _source, _driver), do: context

  # The source's provider conversation loses run `n`'s turn: the MC's record of
  # that turn in the provider thread is gone, as when the provider has dropped
  # it from its own history.
  step "run {int}'s turn is not in the provider's conversation for {string}",
       %{args: [n, thread]} = context do
    turn = provider_turn(World.state(context, thread), run(World.state(context, thread), n))
    assert turn, "run #{n} of #{thread} has no provider turn to lose"

    context
    |> World.put_entity(thread, "provider-turn", turn["id"], %{"d" => true})
    |> snapshot_source(thread)
  end

  step "the provider recorded no message position for run {int}'s turn",
       %{args: [n]} = context do
    no_turn_reference(context, "t1", n)
  end

  # Legacy Codex history is what `thread/rollback` trims; the paginated step
  # below takes the fork back to the fake's default paginated history.
  step "the MC holds no Codex turn reference for run {int}", %{args: [n]} = context do
    context |> no_turn_reference("t1", n) |> codex_legacy(true)
  end

  step "Codex keeps the forked conversation as paginated history", context do
    codex_legacy(context, false)
  end

  step "Codex keeps the forked conversation as paginated history it cannot cut before a turn",
       context do
    context |> codex_legacy(false) |> codex_env("FAKE_CODEX_NO_REVERT", "1")
  end

  defp no_turn_reference(context, thread, n) do
    turn = provider_turn(World.state(context, thread), run(World.state(context, thread), n))
    assert turn, "run #{n} of #{thread} has no provider turn"
    assert get_in(turn, ["nativeTurnRef", "nativeId"]), "run #{n}'s turn has no reference"

    context
    |> World.put_entity(thread, "provider-turn", turn["id"], %{
      "s" => %{"nativeTurnRef" => nil}
    })
    |> snapshot_source(thread)
  end

  defp codex_legacy(context, legacy?),
    do: codex_env(context, "FAKE_CODEX_LEGACY", legacy? && "1")

  defp codex_env(context, var, value) do
    case Application.get_env(:hal_c2, :codex_command) do
      ["env" | rest] ->
        rest = Enum.reject(rest, &String.starts_with?(&1, "#{var}="))
        rest = if value, do: ["#{var}=#{value}" | rest], else: rest
        Application.put_env(:hal_c2, :codex_command, ["env" | rest])

      other ->
        flunk("the fake Codex command is not env-wrapped: #{inspect(other)}")
    end

    context
  end

  # What the provider's conversation for `thread` is, so a later step can say
  # the fork left it as it was.
  defp snapshot_source(context, thread) do
    Map.merge(context, %{source_thread: thread, source_snapshot: conversation(context, thread)})
  end

  defp conversation(context, thread) do
    state = World.state(context, thread)

    %{
      turns:
        state
        |> StreamState.list("provider-turn")
        |> Enum.map(
          &{&1["id"], &1["ordinal"], &1["status"], get_in(&1, ["nativeTurnRef", "nativeId"])}
        )
        |> Enum.sort(),
      threads:
        state
        |> StreamState.list("provider-thread")
        |> Enum.map(&{&1["id"], get_in(&1, ["nativeThreadRef", "nativeId"])})
        |> Enum.sort(),
      runs:
        state
        |> StreamState.list("run")
        |> Enum.map(&{&1["ordinal"], &1["status"]})
        |> Enum.sort()
    }
  end

  step "{string} is a fork of {string} at run {int} and has completed run {int}",
       %{args: [fork, source, n, last]} = context do
    context
    |> fork!(source, fork, {:run, n})
    |> complete_through(fork, last)
  end

  step "{string} is a fork of {string} with a running run {int}",
       %{args: [fork, source, n]} = context do
    context = fork!(context, source, fork, {:run, n - 1})
    World.send_turn(context, fork, "wait for it")
    World.await_state(context, fork, &(run(&1, n)["status"] == "running"))
    context
  end

  step "{string} is a fork of {string} whose latest run is waiting",
       %{args: [fork, source]} = context do
    context = fork!(context, source, fork, :latest)
    World.send_turn(context, fork, "ask me")

    World.await_state(context, fork, fn state ->
      Enum.any?(StreamState.list(state, "runtime-request"), &(&1["status"] == "pending"))
    end)

    context
  end

  step "{string} is pinned, settled, snoozed, archived and visited",
       %{args: [thread]} = context do
    at = World.iso_from_now(0)

    World.patch_thread(context, thread, %{
      "pinnedAt" => at,
      "settledOverride" => "settled",
      "settledAt" => at,
      "snoozedAt" => at,
      "snoozedUntil" => World.iso_from_now(World.days(1)),
      "archivedAt" => at,
      "lastVisitedAt" => at
    })
  end

  step "{string} has a queued message after run {int}", %{args: [thread, n]} = context do
    World.send_turn(context, thread, "wait for it")
    World.await_state(context, thread, &(run(&1, n + 1)["status"] == "running"))

    World.send_turn(context, thread, "Later", %{
      "dispatchMode" => %{"type" => "queue_after_active"}
    })

    World.await_state(context, thread, &(run(&1, n + 2)["status"] == "queued"))
    context
  end

  step "{string} has no completed run", %{args: [thread]} = context do
    id = World.thread_id(context, thread)
    scope = HalC2.Checkpoint.scope_id(id)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "checkpoint.rollback",
        "commandId" => "cmd-rewind-#{System.unique_integer([:positive])}",
        "threadId" => id,
        "scopeId" => scope,
        "checkpointId" => HalC2.Checkpoint.checkpoint_id(scope, 0),
        "restoreFiles" => false
      })

    refute Enum.any?(World.runs(context, thread), &(&1["status"] == "completed"))
    context
  end

  # A real turn when it is the thread's next run; otherwise, as projections.feature
  # sets up a thread with no runs, the runs are recorded (`World.numbered_run/5`).
  step "run {int} of {string} is running", %{args: [n, thread]} = context do
    if length(World.runs(context, thread)) == n - 1 do
      World.send_turn(context, thread, "wait for it")
      World.await_state(context, thread, &(run(&1, n)["status"] == "running"))
      context
    else
      context |> Map.put(:thread, thread) |> World.numbered_run(thread, n, "running")
    end
  end

  step "no checkpoint {string} exists", %{args: [id]} = context do
    refute StreamState.get(World.state(context, "t1"), "checkpoint")[id]
    context
  end

  # threads/fork-and-lineage.feature gives the unrelated thread a finished turn of its own.
  step "{string} was not forked from {string}", %{args: [thread, source]} = context do
    if String.contains?(context.feature_file, "/mc/orchestration/") do
      World.create_thread(context, thread)
    else
      context = World.finished_turns(World.create_thread(context, thread), thread, ["other"])

      refute World.thread(context, thread)["lineage"]["parentThreadId"] ==
               World.thread_id(context, source)

      context
    end
  end

  step "thread {string} does not exist", %{args: [thread]} = context do
    refute (context[:threads] || %{})[thread]
    context
  end

  step "{string} was removed from this MC", %{args: [thread]} = context do
    context = fork!(context, thread, "f1", :latest)
    id = World.thread_id(context, thread)
    {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => id})
    assert World.thread(context, thread)["deletedAt"]
    context
  end

  step "{string} was merged back into {string}", %{args: [fork, parent]} = context do
    merged(context, fork, parent)
  end

  step "{string} was merged back into {string} and {string} has not run since",
       %{args: [fork, parent, _parent]} = context do
    context = merged(context, fork, parent)
    assert [%{"status" => "completed"}, %{"status" => "completed"}] = World.runs(context, parent)
    context
  end

  step "{string} and {string} were each merged back into {string}",
       %{args: [first, second, parent]} = context do
    context |> merged(first, parent) |> merged(second, parent)
  end

  step "{string} was merged back into {string} once already", %{args: [fork, parent]} = context do
    context = merged(context, fork, parent)
    # Codex says how full its conversation is, so the next run goes on in it: a new one is
    # handed the thread's history, and what was merged into it.
    context = finish(context, parent, "Continue, and report usage 1000")
    assert [%{"status" => "consumed"}] = merge_backs(context, parent)
    context
  end

  # A parent that is busy, each way a run can stand between being asked for and settled.
  # Preparing and starting last only moments in a real turn, so those runs are recorded.
  step "{string} has a run being prepared", %{args: [thread]} = context do
    busy_run(context, thread, "preparing")
  end

  step "{string} has a run starting", %{args: [thread]} = context do
    busy_run(context, thread, "starting")
  end

  step "{string} has a run running", %{args: [thread]} = context do
    World.send_turn(context, thread, "wait for it")
    World.await_state(context, thread, &(run(&1, 3)["status"] == "running"))
    context
  end

  step "{string} has a run waiting on the user", %{args: [thread]} = context do
    asking(context, thread)
  end

  # Queued with nothing running: the queue is held and the run it waited behind stopped.
  step "{string} has a queued message", %{args: [thread]} = context do
    World.send_turn(context, thread, "wait for it")
    World.await_state(context, thread, &(run(&1, 3)["status"] == "running"))

    World.send_turn(context, thread, "Later", %{
      "dispatchMode" => %{"type" => "queue_after_active"}
    })

    queued = World.await_state(context, thread, &(run(&1, 4)["status"] == "queued"))
    id = World.thread_id(context, thread)

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [
        {"run", run(queued, 4)["id"], %{"s" => %{"queueHeld" => true}}}
      ])

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => id,
        "runId" => run(queued, 3)["id"]
      })

    World.await_state(context, thread, &(run(&1, 3)["status"] == "interrupted"))

    assert [%{"status" => "queued"}] =
             Enum.filter(World.runs(context, thread), &(&1["ordinal"] > 3))

    context
  end

  step "merging {string} back into the busy {string} was refused",
       %{args: [fork, parent]} = context do
    context =
      context
      |> fork!(parent, fork, {:run, 2})
      |> complete_through(fork, 3)
      |> asking(parent)
      |> merge_back(fork, parent, :latest)

    assert {:error, message, _} = context.reply
    assert message =~ "must be idle"
    context
  end

  step "the title of {string} is still being generated", %{args: [thread]} = context do
    at = World.iso_from_now(0)

    World.patch_thread(context, thread, %{
      "titleRegeneration" => %{"requestId" => "cmd-source-title", "startedAt" => at}
    })
  end

  step "a thread is linked to a pull request it watches", context do
    id = World.thread_id(context, "t1")

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.pull-request.link",
        "threadId" => id,
        "host" => "github.com",
        "repository" => "acme/shop",
        "number" => 5,
        "url" => "https://github.com/acme/shop/pull/5",
        "source" => "manual"
      })

    assert [link] = pull_requests(context, "t1")
    assert HalC2.PullRequests.Wakes.subscribed(link) == HalC2.PullRequests.Wakes.events()
    context
  end

  step "{string} is running when {string} first runs", %{args: [source, _fork]} = context do
    n = length(World.runs(context, source)) + 1
    World.send_turn(context, source, "wait for it")
    World.await_state(context, source, &(run(&1, n)["status"] == "running"))
    context
  end

  # --- actions -------------------------------------------------------------------

  step "the user forks {string} at run {int} as {string}", %{args: [source, n, fork]} = context do
    fork(context, source, fork, {:run, n})
  end

  step "the user forks {string} as {string}", %{args: [source, fork]} = context do
    fork(context, source, fork, :latest)
  end

  step "the user forks {string} as {string} titled {string}",
       %{args: [source, fork, title]} = context do
    fork(context, source, fork, :latest, %{"title" => title})
  end

  step "the user forks {string} at its latest stable point as {string}",
       %{args: [source, fork]} = context do
    fork(context, source, fork, :latest)
  end

  step "the user forks {string} at the checkpoint of run {int} as {string}",
       %{args: [source, n, fork]} = context do
    checkpoint = run(World.state(context, source), n)["checkpointId"]
    assert checkpoint
    fork(context, source, fork, {:checkpoint, checkpoint})
  end

  step "the user forks {string} at checkpoint {string} as {string}",
       %{args: [source, checkpoint, fork]} = context do
    fork(context, source, fork, {:checkpoint, checkpoint})
  end

  step "the user forks thread {string} as {string}", %{args: [source, fork]} = context do
    fork(context, source, fork, :latest)
  end

  step "the user sends {string} to {string} on {string}",
       %{args: [text, thread, driver]} = context do
    context
    |> World.send_turn(thread, text, %{"modelSelection" => @models[driver]})
    |> Map.merge(%{run_title: thread, prompt_driver: driver})
  end

  step "the user merges {string} back into {string}", %{args: [fork, parent]} = context do
    merge_back(context, fork, parent, :latest)
  end

  step "the user merges {string} back into {string} again", %{args: [fork, parent]} = context do
    merge_back(context, fork, parent, :latest)
  end

  step "the user merges {string} back into {string} at run {int}",
       %{args: [fork, parent, n]} = context do
    merge_back(context, fork, parent, {:run, n})
  end

  step "the user merges {string} back into {string} at that run",
       %{args: [fork, parent]} = context do
    n = context |> World.runs(fork) |> List.last() |> Map.fetch!("ordinal")
    merge_back(context, fork, parent, {:run, n})
  end

  step "the user merges {string} back again after more work", %{args: [fork]} = context do
    context
    |> complete_through(fork, length(World.runs(context, fork)) + 1)
    |> merge_back(fork, "t1", :latest)
  end

  step "the user queues a message in {string}", %{args: [thread]} = context do
    World.send_turn(context, thread, "write later.txt", %{
      "dispatchMode" => %{"type" => "queue_after_active"}
    })

    Map.put(context, :queued_in, thread)
  end

  step "{string} finishes and its queue is empty", %{args: [thread]} = context do
    {:ok, _} = World.answer_questions(context, thread, %{"answers" => ["Red"]}).reply
    finished(context, thread)
    refute Enum.any?(World.runs(context, thread), &(&1["status"] == "queued"))
    context
  end

  # --- outcomes: forking ---------------------------------------------------------

  step "thread {string} exists titled {string}", %{args: [thread, title]} = context do
    assert {:ok, _} = context.reply
    assert World.thread(context, thread)["title"] == title
    context
  end

  step "{string} has a copy of run {int} with its messages, items, plans and checkpoint",
       %{args: [fork, n]} = context do
    source = World.state(context, "t1")
    copy = World.state(context, fork)
    run = run(source, n)
    assert run(copy, n)["id"] == run["id"]

    for kind <- ~w(message turn-item plan checkpoint) do
      of_run = fn state ->
        state |> StreamState.list(kind) |> Enum.filter(&(&1["runId"] == run["id"]))
      end

      ids = &(&1 |> of_run.() |> Enum.map(fn entity -> entity["id"] end) |> Enum.sort())
      if kind != "plan", do: assert(of_run.(source) != [], "run #{n} has no #{kind}")
      assert ids.(copy) == ids.(source), "the fork's #{kind}s of run #{n} differ"
    end

    assert Enum.all?(
             StreamState.list(copy, "message"),
             &(&1["threadId"] == World.thread_id(context, fork))
           )

    context
  end

  step "{string} does not have run {int}", %{args: [fork, n]} = context do
    refute run(World.state(context, fork), n)
    context
  end

  step "{string} is not marked as regenerating its title", %{args: [fork]} = context do
    assert {:ok, _} = context.reply
    assert World.thread(context, fork)["titleRegeneration"] == nil
    assert World.thread(context, "t1")["titleRegeneration"]["requestId"] == "cmd-source-title"
    context
  end

  step "the user can regenerate the title of {string}", %{args: [fork]} = context do
    context = World.text_writers(context, [:codex], %{"title" => "Fork's own title"})
    id = World.thread_id(context, fork)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "commandId" => "cmd-fork-title",
        "threadId" => id,
        "regenerateTitle" => true
      })

    World.await_state(context, fork, fn state ->
      thread = StreamState.get(state, "thread")[id]
      thread["title"] == "Fork's own title" and thread["titleRegeneration"] == nil
    end)

    # The source's own request still stands, untouched by the fork's.
    assert World.thread(context, "t1")["titleRegeneration"]["requestId"] == "cmd-source-title"
    assert World.thread(context, "t1")["title"] == "Parser"
    context
  end

  step "the fork is linked to the pull request", context do
    assert {:ok, _} = context.reply

    assert [%{"repository" => "acme/shop", "number" => 5}] =
             pull_requests(context, context.run_title)

    context
  end

  step "the fork does not watch it", context do
    assert [link] = pull_requests(context, context.run_title)
    assert HalC2.PullRequests.Wakes.subscribed(link) == []
    # The source still does.
    assert [source] = pull_requests(context, "t1")
    assert HalC2.PullRequests.Wakes.subscribed(source) == HalC2.PullRequests.Wakes.events()
    context
  end

  step "{string} names {string} as its parent with relationship fork",
       %{args: [fork, parent]} = context do
    assert {:ok, _} = context.reply

    assert %{"parentThreadId" => parent_id, "relationshipToParent" => "fork"} =
             World.thread(context, fork)["lineage"]

    assert parent_id == World.thread_id(context, parent)
    context
  end

  step "{string} names {string} as its root thread", %{args: [fork, root]} = context do
    assert World.thread(context, fork)["lineage"]["rootThreadId"] ==
             World.thread_id(context, root)

    context
  end

  step "{string} records it forked from run {int} of {string}",
       %{args: [fork, n, source]} = context do
    assert %{"type" => "run", "threadId" => source_id, "runId" => run_id} =
             World.thread(context, fork)["forkedFrom"]

    assert source_id == World.thread_id(context, source)
    assert run_id == run(World.state(context, source), n)["id"]
    context
  end

  step "{string} names {string} as its parent and {string} as its root thread",
       %{args: [fork, parent, root]} = context do
    assert {:ok, _} = context.reply
    lineage = World.thread(context, fork)["lineage"]
    assert lineage["parentThreadId"] == World.thread_id(context, parent)
    assert lineage["rootThreadId"] == World.thread_id(context, root)
    context
  end

  step "{string} is not pinned, settled, snoozed, archived or visited",
       %{args: [fork]} = context do
    assert {:ok, _} = context.reply
    thread = World.thread(context, fork)

    for field <-
          ~w(pinnedAt settledOverride settledAt snoozedAt snoozedUntil archivedAt lastVisitedAt),
        do: assert(thread[field] == nil, "#{field} is #{inspect(thread[field])}")

    assert World.thread(context, "t1")["pinnedAt"]
    context
  end

  # The run really ran; it is then put back where a run stands between its provider's
  # last word and the engine settling it (checkpoint capture): "waiting", not completed.
  step "the provider finished run {int} of {string} but the MC has not settled it yet",
       %{args: [n, thread]} = context do
    context = complete_through(context, thread, n)
    %{"id" => run_id, "rootNodeId" => root} = run(World.state(context, thread), n)
    unsettled = %{"s" => %{"status" => "waiting", "completedAt" => nil}}

    context
    |> World.put_entity(thread, "node", root, unsettled)
    |> World.put_entity(thread, "run", run_id, unsettled)
  end

  step "{string} has no queued message", %{args: [fork]} = context do
    assert {:ok, _} = context.reply
    assert %{"status" => "waiting"} = run(World.state(context, "t1"), 3)
    # The copied run is finished history in the fork, so nothing waits behind it...
    assert Enum.map(World.runs(context, fork), & &1["status"]) ==
             ~w(completed completed completed)

    # ...and the fork's first message starts at once instead of queueing.
    context = World.send_turn(context, fork, "write #{fork}-first.txt")
    statuses = Enum.map(World.runs(context, fork), & &1["status"])
    refute "queued" in statuses
    assert %{"ordinal" => 4} = World.await_latest_run(context, fork, "completed", 10_000)
    context
  end

  step "the fork has no queued message", context do
    assert {:ok, _} = context.reply
    refute Enum.any?(World.runs(context, "f1"), &(&1["status"] == "queued"))
    assert Enum.any?(World.runs(context, "t1"), &(&1["status"] == "queued"))
    context
  end

  step "{string} forked from run {int}", %{args: [fork, n]} = context do
    assert {:ok, _} = context.reply
    run_id = World.thread(context, fork)["forkedFrom"]["runId"]
    assert run_id == run(World.state(context, "t1"), n)["id"]
    context
  end

  step "{string} still shows the copied history and its diffs", %{args: [fork]} = context do
    assert {:ok, _} = context.reply
    assert World.thread(context, "t1")["deletedAt"]
    state = World.state(context, fork)
    assert [1, 2] = state |> StreamState.list("run") |> Enum.map(& &1["ordinal"]) |> Enum.sort()
    assert StreamState.list(state, "message") != []

    {reply, context} =
      World.call(context, "orchestration.getTurnDiff", %{
        "threadId" => World.thread_id(context, fork),
        "fromTurnCount" => 0,
        "toTurnCount" => 2
      })

    assert {:ok, %{"diff" => diff}} = reply
    assert diff =~ "run-1.txt"
    assert diff =~ "run-2.txt"
    context
  end

  # --- the files a fork shows (upstream #34879) --------------------------------------

  # Run 3 of "t1" shows every kind of file a thread can: a message's image, HTML page
  # and screen recording (uploads the message claims), an MCP app's document and the
  # images its tool call returned (stored as the MC stores them), and a file attached
  # to an answer. `context.source_files` is the bytes of each, as "t1" shows them.
  step "a thread has attachments, inline HTML pages, MCP App outputs, recordings or answer files",
       context do
    uploads = [
      upload("image", "shot.png", "image/png", "png!"),
      upload("file", "report.html", "text/html", "<h1>report</h1>"),
      upload("file", "demo.webm", "video/webm", "webm!")
    ]

    context = World.send_turn(context, "t1", "look at these", %{"attachments" => uploads})
    run = run(finished(context, "t1"), 3)
    thread_id = World.thread_id(context, "t1")

    app =
      HalC2.McpApps.snapshot(thread_id, "charts", "plot", "ui://charts/plot", [
        %{"mimeType" => "text/html;profile=mcp-app", "text" => "<p>chart</p>"}
      ])

    plot = %{"type" => "image", "data" => Base.encode64("plot!"), "mimeType" => "image/png"}
    tool = HalC2.Orchestration.ToolImages.store(%{"output" => [plot]}, [plot], thread_id)

    {:ok, [answer]} =
      HalC2.Attachments.claim(thread_id, [upload("file", "notes.txt", "text/plain", "answer!")])

    item = %{"threadId" => thread_id, "runId" => run["id"], "status" => "completed"}

    context =
      context
      |> World.put_entity("t1", "turn-item", "app-item", %{
        "s" =>
          Map.merge(item, %{"id" => "app-item", "type" => "dynamic_tool", "mcpApp" => app})
          |> Map.merge(tool)
      })
      |> World.put_entity("t1", "turn-item", "answer-item", %{
        "s" =>
          Map.merge(item, %{
            "id" => "answer-item",
            "type" => "user_input_request",
            "questionAnswer" => %{
              "answers" => %{"q1" => "attached"},
              "attachmentsByQuestionId" => %{"q1" => [answer]}
            }
          })
      })

    shown = shown(context, "t1")

    # The MC stores an app's document with its policy ahead of the app's own HTML.
    bytes = Enum.map(Map.values(shown), &String.replace(&1, ~r/^<!doctype html><meta [^>]*>/, ""))

    assert Enum.sort(bytes) ==
             Enum.sort(~w(png! <h1>report</h1> webm! <p>chart</p> plot! answer!))

    Map.put(context, :source_files, shown)
  end

  # "f1" forks "t1" after run 3, and "f2" forks "f1": both live, both showing the files.
  step "a live run fork of that thread references those artifacts", context do
    context = context |> fork!("t1", "f1", :latest) |> fork!("f1", "f2", :latest)
    for fork <- ~w(f1 f2), do: shows_the_files(context, fork)
    context
  end

  step "the user deletes the source thread", context do
    delete_thread(context, "t1")
  end

  step "the referenced files remain intact so the live fork can still render them", context do
    assert World.thread(context, "t1")["deletedAt"]
    assert owned_files(context, "t1") == []
    for fork <- ~w(f1 f2), do: shows_the_files(context, fork)
    context
  end

  step "once the last live fork referencing them is also deleted, the files are cleaned up",
       context do
    context = delete_thread(context, "f1")
    assert owned_files(context, "f1") == []
    shows_the_files(context, "f2")

    context = delete_thread(context, "f2")
    for thread <- ~w(t1 f1 f2), do: assert(owned_files(context, thread) == [])
    context
  end

  # The bytes of each file `thread` shows, by its id: what its messages carry and what
  # its turn items reference (`HalC2.ThreadArchive.item_attachment_refs/1`). A file
  # that is not on the MC has no bytes.
  defp shown(context, thread) do
    state = World.state(context, thread)

    refs =
      for(
        m <- StreamState.list(state, "message"),
        %{"id" => _} = a <- m["attachments"] || [],
        do: a
      ) ++
        Enum.flat_map(
          StreamState.list(state, "turn-item"),
          &HalC2.ThreadArchive.item_attachment_refs/1
        )

    for %{"id" => id} <- refs, into: %{} do
      path = HalC2.Attachments.path(%{"id" => id})
      {id, path && File.read!(path)}
    end
  end

  # `fork` shows each of the source's files from a copy of its own.
  defp shows_the_files(context, fork) do
    shown = shown(context, fork)
    own = HalC2.Attachments.thread_segment(World.thread_id(context, fork)) <> "-"

    assert Enum.sort(Map.values(shown)) == Enum.sort(Map.values(context.source_files))
    for id <- Map.keys(shown), do: assert(String.starts_with?(id, own))
  end

  # The files in the attachments folder named for `thread`.
  defp owned_files(context, thread) do
    own = HalC2.Attachments.thread_segment(World.thread_id(context, thread)) <> "-"

    case File.ls(HalC2.Attachments.dir()) do
      {:ok, names} -> Enum.filter(names, &String.starts_with?(&1, own))
      {:error, :enoent} -> []
    end
  end

  # A client deletes `thread`; the clean-up the delete records has run once this returns.
  defp delete_thread(context, thread) do
    id = World.thread_id(context, thread)
    {reply, context} = World.dispatch(context, %{"type" => "thread.delete", "threadId" => id})
    assert {:ok, _} = reply
    World.await_row(id, &(&1["deletedAt"] != nil))
    :ok = HalC2.Orchestration.Effects.drain(id)
    context
  end

  # An upload a message (or an answer) can claim.
  defp upload(type, name, mime, bytes) do
    {:ok, %{"attachmentId" => id, "relativeUrl" => "/api/attachments/upload/" <> token}} =
      HalC2.Attachments.create_upload_url(%{
        "type" => type,
        "name" => name,
        "mimeType" => mime,
        "sizeBytes" => byte_size(bytes)
      })

    :ok = HalC2.Attachments.store(token, bytes)

    %{
      "type" => type,
      "id" => id,
      "name" => name,
      "mimeType" => mime,
      "sizeBytes" => byte_size(bytes)
    }
  end

  step "the provider forks its own thread at the turn of run {int}", %{args: [n]} = context do
    fork = context.run_title
    finished(context, fork)
    source = World.state(context, "t1")
    run = run(source, n)
    turn = provider_turn(source, run)

    native =
      StreamState.get(source, "provider-thread")[turn["providerThreadId"]]["nativeThreadRef"]

    assert "thread/fork" in World.codex_methods(context)

    expected = "forked-#{native["nativeId"]}-at-#{turn["nativeTurnRef"]["nativeId"]}"

    assert Enum.any?(
             StreamState.list(World.state(context, fork), "provider-thread"),
             &(get_in(&1, ["nativeThreadRef", "nativeId"]) == expected)
           )

    context
  end

  step "the fork transfer is consumed as a native fork", context do
    assert %{"status" => "consumed", "resolution" => %{"strategy" => "native_fork"}} =
             transfer(context, context.run_title, "fork")

    context
  end

  step "the provider receives a transcript of the copied history before the message",
       context do
    thread = context.run_title
    finished(context, thread)
    prompt = last_prompt(context, thread)

    assert prompt =~ "<conversation_history>", "the provider got #{inspect(prompt)}"
    [history, message] = String.split(prompt, "</conversation_history>", parts: 2)
    assert history =~ "User: write run-1.txt"
    assert history =~ "User: write run-2.txt"
    # An ACP session's first prompt wraps the request after HAL-C2's instructions.
    message = message |> String.trim() |> String.trim_trailing("</user_request>") |> String.trim()
    assert message == last_user_text(context, thread)
    context
  end

  # --- forks of an imported thread ---------------------------------------------------

  @imported [{"user", "Fix the cart"}, {"assistant", "Fixed the cart total"}]

  step "{string} was imported with an earlier conversation and has completed run 1 on {string}",
       %{args: [thread, driver]} = context do
    context = World.create_thread(context, thread, nil, %{"modelSelection" => @models[driver]})

    messages =
      for {{role, text}, n} <- Enum.with_index(@imported, 1) do
        %{
          "messageId" => "#{thread}-imported-#{n}",
          "role" => role,
          "text" => text,
          "createdAt" => "2026-09-20T10:0#{n}:00.000Z"
        }
      end

    {reply, context} =
      World.dispatch(context, %{
        "type" => "thread.history.import",
        "threadId" => id(context, thread),
        "messages" => messages
      })

    assert {:ok, _} = reply

    assert %{"status" => "completed", "providerInstanceId" => ^driver} =
             World.finish_turn(context, thread, "write run-1.txt")

    context
  end

  step "{string} shows the imported conversation ahead of the copied run",
       %{args: [fork]} = context do
    state = finished(context, fork)
    copied = run(state, 1)["id"]
    imported = for {role, text} <- @imported, do: {nil, role, text}

    messages =
      for message <- state |> StreamState.list("message") |> Enum.sort_by(& &1["createdAt"]),
          do: {message["runId"], message["role"], message["text"]}

    assert Enum.take(messages, 3) == imported ++ [{copied, "user", "write run-1.txt"}]
    assert Enum.count(messages, &(elem(&1, 0) == nil)) == length(@imported)

    # And what a client draws them from, in its order.
    shown =
      for %{"type" => type} = item <-
            state |> HalC2.Projection.Timeline.local_items() |> Enum.sort_by(& &1["ordinal"]),
          type in ~w(user_message assistant_message),
          do: {item["runId"], String.replace_suffix(type, "_message", ""), item["text"]}

    assert Enum.take(shown, 3) == Enum.take(messages, 3)
    assert Enum.count(shown, &(elem(&1, 0) == nil)) == length(@imported)
    context
  end

  step "the provider receives the imported conversation once, ahead of the copied run and the message",
       context do
    prompt = last_prompt(context, context.run_title)
    message = last_user_text(context, context.run_title)
    said = Enum.map(@imported, &elem(&1, 1)) ++ ["User: write run-1.txt", message]

    assert for(text <- said, do: length(String.split(prompt, text)) - 1) == [1, 1, 1, 1],
           "the provider got #{inspect(prompt)}"

    places = for text <- said, do: prompt |> :binary.match(text) |> elem(0)
    assert places == Enum.sort(places)
    assert String.ends_with?(String.trim(prompt), message)
    context
  end

  # --- a fork's first turn that did not start ------------------------------------------

  step ~r/^the user sent "(?<message>[^"]+)" to "(?<fork>[^"]+)", and Codex forked its thread and then (?<ending>refused the turn|exited)$/,
       %{args: [message, fork, ending]} = context do
    assert %{"status" => "failed", "startedAt" => nil} =
             World.finish_turn(context, fork, message)

    assert [_] = World.codex_requests(context, "thread/fork")
    assert %{"input" => input} = context |> World.codex_requests("turn/start") |> List.last()
    assert Enum.any?(input, &(&1["text"] == message))
    said = failed_run_message(context, fork)

    if ending == "refused the turn",
      do: assert(said =~ "turn refused"),
      else: assert(said =~ "stopped while starting")

    Map.put(context, :asked, length(World.codex_requests(context, "turn/start")))
  end

  step "Codex refused to fork its thread for the first message to {string}",
       %{args: [fork]} = context do
    refusal = Path.join(context.mc.home, "cannot-fork")
    File.write!(refusal, "cannot fork")
    context = codex_env(context, "FAKE_CODEX_REFUSE_FORK", refusal)
    assert %{"status" => "failed"} = World.finish_turn(context, fork, "Try it")
    assert [_] = World.codex_requests(context, "thread/fork")
    File.rm!(refusal)
    context
  end

  step "Codex runs the message in the conversation it forked", context do
    finished(context, context.run_title)

    assert [%{"threadId" => source, "lastTurnId" => turn}] =
             World.codex_requests(context, "thread/fork")

    forked = "forked-#{source}-at-#{turn}"
    assert [%{"threadId" => ^forked}] = asked(context)
    context
  end

  step "Codex is told of {string} once and of nothing {string} said",
       %{args: [message, source]} = context do
    assert [%{"input" => input}] = asked(context)
    prompt = Enum.map_join(input, "\n", &(&1["text"] || ""))
    assert length(String.split(prompt, message)) == 2, "Codex got #{inspect(prompt)}"
    assert String.ends_with?(prompt, last_user_text(context, context.run_title))

    for %{"text" => said} <- context |> World.state(source) |> StreamState.list("message"),
        do: refute(prompt =~ said)

    context
  end

  # What Codex was asked to run since the turn it did not start.
  defp asked(context),
    do: context |> World.codex_requests("turn/start") |> Enum.drop(context.asked)

  # --- forks of a cleared conversation --------------------------------------------------

  step "{string} ran {string}, native {string} and {string} on the Claude account {string}",
       %{args: [thread, before, command, later, account]} = context do
    World.merge_settings(%{
      "providerInstances" => %{
        account => %{
          "driver" => "claudeAgent",
          "enabled" => true,
          "config" => %{"homePath" => HalC2.Test.Mc.tmp_dir(context.mc, account)}
        }
      }
    })

    context =
      World.create_thread(context, thread, nil, %{
        "modelSelection" => %{"instanceId" => account, "model" => "haiku"}
      })

    for text <- [before, command, later] do
      assert %{"status" => "completed", "providerInstanceId" => ^account} =
               World.finish_turn(context, thread, text)
    end

    context
  end

  step "the Claude account {string} was removed from the settings",
       %{args: [account]} = context do
    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        Map.update!(settings, "providerInstances", &Map.delete(&1, account)),
        version
      )

    refute HalC2.Settings.known_instance?(account, "claudeAgent")
    context
  end

  step "the provider receives {string} and nothing from before the /clear",
       %{args: [text]} = context do
    finished(context, context.run_title)
    prompt = last_prompt(context, context.run_title)
    message = last_user_text(context, context.run_title)

    assert [_, history, ^message] =
             Regex.run(
               ~r{\A.*?<conversation_history>(.*)</conversation_history>\s*(.*)\z}s,
               prompt
             )

    assert [_, _] = String.split(history, "User: #{text}")
    for gone <- ["repeat before the clear", "/clear"], do: refute(history =~ gone)
    context
  end

  # Consumed as context, with no native fork asked of the provider.
  step "the fork transfer is consumed as portable context", context do
    assert %{"status" => "consumed", "resolution" => %{"strategy" => "portable_context"}} =
             transfer(context, context.run_title, "fork")

    refute "thread/fork" in World.codex_methods(context)
    context
  end

  step "the fork transfer is consumed as portable context with a full thread summary handoff",
       context do
    thread = context.run_title

    assert %{
             "status" => "consumed",
             "resolution" => %{"strategy" => "portable_context", "contextHandoffId" => handoff}
           } = transfer(context, thread, "fork")

    assert %{"strategy" => "full_thread_summary", "summaryText" => text} =
             StreamState.get(World.state(context, thread), "context-handoff")[handoff]

    assert text =~ "write run-2.txt"
    context
  end

  step "the run fails saying the thread cannot be forked from that turn", context do
    message = failed_run_message(context, context.run_title)
    assert message =~ "Cannot fork", "the failed run says #{inspect(message)}"
    assert message =~ "from that turn"
    assert %{"status" => "failed"} = transfer(context, context.run_title, "fork")
    context
  end

  step "the provider's conversation for {string} is unchanged", %{args: [thread]} = context do
    assert conversation(context, thread) == context.source_snapshot
    context
  end

  step "Codex forks the whole conversation and drops the turns after run {int} from the fork",
       %{args: [n]} = context do
    fork = context.run_title
    finished(context, fork)

    # The fork was taken whole (no turn to cut after), then trimmed by the
    # number of finished turns after run `n`.
    assert [fork_params | _] = Enum.reverse(World.codex_requests(context, "thread/fork"))
    refute Map.has_key?(fork_params, "lastTurnId")

    after_fork =
      context
      |> World.state(context.source_thread)
      |> StreamState.list("provider-turn")
      |> Enum.count(&(&1["ordinal"] > n and &1["status"] == "completed"))

    assert after_fork > 0
    assert [rollback] = World.codex_requests(context, "thread/rollback")
    assert rollback["numTurns"] == after_fork
    assert String.starts_with?(rollback["threadId"], "forked-")

    assert Enum.any?(
             StreamState.list(World.state(context, fork), "provider-thread"),
             &(get_in(&1, ["nativeThreadRef", "nativeId"]) ==
                 "native-thread-1-dropped-#{after_fork}")
           )

    assert %{"status" => "consumed", "resolution" => %{"strategy" => "native_fork"}} =
             transfer(context, fork, "fork")

    context
  end

  step "the conversation of {string} keeps every turn", %{args: [thread]} = context do
    assert conversation(context, thread) == context.source_snapshot
    context
  end

  step "Codex cuts the forked conversation before the turn after run {int}",
       %{args: [n]} = context do
    fork = context.run_title
    finished(context, fork)
    source = World.state(context, context.source_thread)
    before = provider_turn(source, run(source, n + 1))["nativeTurnRef"]["nativeId"]

    assert [revert] = World.codex_requests(context, "thread/revert")
    assert revert["beforeTurnId"] == before
    assert String.starts_with?(revert["threadId"], "forked-")
    assert World.codex_requests(context, "thread/rollback") == []

    assert Enum.any?(
             StreamState.list(World.state(context, fork), "provider-thread"),
             &(get_in(&1, ["nativeThreadRef", "nativeId"]) ==
                 "native-thread-1-before-#{before}")
           )

    assert %{"status" => "consumed", "resolution" => %{"strategy" => "native_fork"}} =
             transfer(context, fork, "fork")

    context
  end

  step "the run fails saying the fork point cannot be honoured on paginated history", context do
    message = failed_run_message(context, context.run_title)
    assert message =~ "Cannot fork Codex", "the failed run says #{inspect(message)}"
    assert message =~ "paginated history"
    # Why the cut could not be made, not only that the fallback was rejected.
    assert message =~ "thread/revert failed"
    assert "thread/rollback" in World.codex_methods(context)
    context
  end

  # Waits for the thread's newest run to fail and joins what its failed run
  # says (its error items' failures).
  defp failed_run_message(context, thread) do
    World.await_latest_run(context, thread, "failed", 10_000)
    state = World.state(context, thread)
    last = state |> StreamState.list("run") |> Enum.max_by(& &1["ordinal"])
    assert last["status"] == "failed"

    items =
      state
      |> StreamState.list("turn-item")
      |> Enum.filter(&(&1["runId"] == last["id"]))
      |> Enum.flat_map(fn item ->
        [get_in(item, ["failure", "message"]), item["output"], item["title"]]
      end)

    # A turn that failed to start says why on its provider session.
    sessions = state |> StreamState.list("provider-session") |> Enum.map(& &1["lastError"])

    (items ++ sessions) |> Enum.filter(&is_binary/1) |> Enum.join("\n")
  end

  # --- a native fork after an undo -------------------------------------------------

  # "t1" is run again on `driver` (a new thread under the same name), its run 2 undone
  # once it finished, then run 3 taken. OpenCode keeps its sessions where every fake
  # OpenCode sees them, as OpenCode does: a fork's process copies the source's session.
  step "{string} ran runs 1 and 2 on {string}, the user undid run 2 and then ran run 3",
       %{args: [thread, driver]} = context do
    context = on_provider(context, driver)
    title = World.thread(context, thread)["title"]

    context =
      context
      |> World.create_thread(thread, nil, %{"title" => title, "modelSelection" => @models[driver]})
      |> complete_through(thread, 2)
      |> World.rollback(thread, 1, %{"restoreFiles" => false})

    assert {:ok, _} = context.reply
    World.await_state(context, thread, &(run(&1, 2)["status"] == "rolled_back"), 10_000)
    complete_through(context, thread, 3)
  end

  defp on_provider(context, "opencode") do
    World.put_env("FAKE_ACP_SESSIONS", opencode_sessions(context))
    context
  end

  defp on_provider(context, "pi") do
    installed = HalC2.Test.FakeAcp.install_pi(context, %{}, enabled: true)
    Map.put(context, :fakes, installed.fakes)
  end

  defp on_provider(context, _driver), do: context

  defp opencode_sessions(context), do: Path.join(context.mc.home, "opencode-sessions")

  # What the provider's conversation for the fork held when "Try again" reached it:
  # the cut each provider was asked for, or the session the fork's provider kept.
  step "the provider's conversation for {string} holds run 1 and not runs 2 or 3",
       %{args: [fork]} = context do
    state = finished(context, fork)
    source = World.state(context, "t1")
    run_1 = provider_turn(source, run(source, 1))["nativeTurnRef"]["nativeId"]

    case context.prompt_driver do
      "codex" ->
        # Codex copies its thread through run 1's turn and has nothing to cut after it.
        assert %{"lastTurnId" => ^run_1} = List.last(World.codex_requests(context, "thread/fork"))

        refute Enum.any?(
                 World.codex_requests(context, "thread/revert"),
                 &String.starts_with?(&1["threadId"], "forked-")
               )

      "claudeAgent" ->
        argv = List.last(World.claude_starts(context))
        assert "--fork-session" in argv
        assert "--resume-session-at=#{run_1}" in argv

      "opencode" ->
        [session] =
          for thread <- StreamState.list(state, "provider-thread"),
              id = get_in(thread, ["nativeThreadRef", "nativeId"]),
              do: id

        asked =
          for message <- opencode_sessions(context) |> Path.join("#{session}.json") |> read_json(),
              message["info"]["role"] == "user",
              do: hd(message["parts"])["text"]

        assert asked == ["write run-1.txt", "Try again"]

      "pi" ->
        # The fake Pi's reply names the conversation it answered after.
        assert List.last(World.replies(context, fork)) =~ ~r/after \[write run-1\.txt\]$/
    end

    assert %{"status" => "consumed", "resolution" => %{"strategy" => "native_fork"}} =
             transfer(context, fork, "fork")

    context
  end

  defp read_json(path), do: path |> File.read!() |> JSON.decode!()

  # --- outcomes: merging back ----------------------------------------------------

  step "{string} has a pending merge-back transfer from {string}",
       %{args: [parent, fork]} = context do
    assert {:ok, _} = context.reply
    fork_id = World.thread_id(context, fork)

    assert [%{"status" => "pending"}] =
             merge_backs(context, parent) |> Enum.filter(&(&1["sourceThreadId"] == fork_id))

    context
  end

  step "the transfer's base is the fork point", context do
    [merge] = merge_backs(context, "t1")
    fork = transfer(context, "f1", "fork")
    assert merge["basePoint"] == fork["sourcePoint"]
    assert merge["basePoint"]["runId"] == run(World.state(context, "t1"), 2)["id"]
    context
  end

  step "the provider receives the work of {string} since the fork point, introduced as coming from the fork by its title",
       %{args: [fork]} = context do
    finished(context, "t1")
    prompt = last_prompt(context, "t1")
    title = World.thread(context, fork)["title"]
    assert prompt =~ "From the fork \"#{title}\":"
    assert prompt =~ "User: write #{fork}-work-1.txt"
    refute prompt =~ "write run-1.txt"
    refute prompt =~ "write run-2.txt"
    context
  end

  # The MC cuts a message only when a handoff is over its budget, so the fork has several
  # long ones, no two alike, all joined emoji from the 237th character on: wherever the MC
  # cuts one, it is at an emoji.
  step "a message of its fork {string} since run {int} is longer than 240 characters with an emoji at its 237th character",
       %{args: [fork, n]} = context do
    context = context |> complete_through("t1", n) |> fork!("t1", fork, {:run, n})

    for letter <- ~w(x y z) do
      text = String.duplicate(letter, 236) <> String.duplicate(@emoji, 23_000)
      assert %{"status" => "completed"} = World.finish_turn(context, fork, text)
    end

    context
  end

  step "the user merges {string} back into {string} and sends {string} to it",
       %{args: [fork, parent, text]} = context do
    context = merge_back(context, fork, parent, :latest)
    assert {:ok, _} = context.reply
    context = World.send_turn(context, parent, text)

    Map.put(context, :start_run, fn context ->
      state = finished(context, parent)
      assert last_user_text(context, parent) == text
      assert [%{"status" => "consumed"}] = merge_backs(context, parent)
      assert length(StreamState.list(state, "run")) == 3
      context
    end)
  end

  step "the provider receives that message cut before the emoji, not through it", context do
    finished(context, "t1")
    prompt = last_prompt(context, "t1")
    assert String.valid?(prompt)

    # Each side of each cut is whole emoji.
    cut = "\n\\[\\.\\.\\. \\d+ characters cut here \\.\\.\\.\\]\n"
    messages = Regex.scan(~r/^User: ([xyz])\1{235}.*#{cut}.*$/mu, prompt)
    assert messages != []

    for [message, letter] <- messages do
      assert [start, rest] = Regex.split(~r/#{cut}/, String.trim_leading(message, "User: "))
      assert String.replace(start, @emoji, "") == String.duplicate(letter, 236)
      assert String.replace(rest, @emoji, "") == ""
    end

    context
  end

  step "the merge-back transfer is consumed with a fork delta summary handoff", context do
    assert [
             %{
               "status" => "consumed",
               "resolution" => %{"strategy" => "portable_context", "contextHandoffId" => handoff}
             }
           ] = merge_backs(context, "t1")

    assert %{"strategy" => "fork_delta_summary"} =
             StreamState.get(World.state(context, "t1"), "context-handoff")[handoff]

    context
  end

  step "the user rewound {string} past the work it was merged back for",
       %{args: [fork]} = context do
    last = length(World.runs(context, fork))
    context = World.rollback(context, fork, last - 1, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply
    World.await_state(context, fork, &(run(&1, last)["status"] == "rolled_back"), 10_000)
    context
  end

  step "{string} says that {string} was not merged back", %{args: [thread, fork]} = context do
    title = World.thread(context, fork)["title"]

    assert [%{"title" => "Fork not merged back", "level" => "error"} = notice] =
             context
             |> World.state(thread)
             |> StreamState.list("turn-item")
             |> Enum.filter(&(&1["type"] == "system_notice"))

    assert notice["runId"] == World.latest_run(context, thread)["id"]
    assert notice["message"] =~ ~s(The fork "#{title}" was rewound past the work waiting)
    context
  end

  step "no merge-back waits for the next message of {string}", %{args: [thread]} = context do
    assert [%{"status" => "failed"}] = merge_backs(context, thread)
    assert HalC2.Orchestration.Handoff.merges_waiting(World.state(context, thread)) == []
    context
  end

  step "the earlier merge-back transfer is superseded by the new one", context do
    assert {:ok, _} = context.reply
    [earlier, later] = merge_backs(context, "t1")
    assert earlier["status"] == "superseded"
    assert later["status"] == "pending"
    assert earlier["error"] == "Superseded by merge-back transfer #{later["id"]}."
    context
  end

  step "only the new merge reaches the parent's next run", context do
    context = finish(context, "t1", "Continue")
    [earlier, later] = merge_backs(context, "t1")
    assert earlier["status"] == "superseded"
    assert later["status"] == "consumed"
    prompt = last_prompt(context, "t1")
    assert length(String.split(prompt, "From the fork")) == 2
    context
  end

  step "the provider receives the work of both forks", context do
    finished(context, "t1")
    prompt = last_prompt(context, "t1")
    assert prompt =~ "User: write f1-work-1.txt"
    assert prompt =~ "User: write f2-work-1.txt"
    assert Enum.all?(merge_backs(context, "t1"), &(&1["status"] == "consumed"))
    context
  end

  step "the command fails saying {string} must be idle with an empty queue",
       %{args: [parent]} = context do
    assert {:error, message, _} = context.reply

    assert message ==
             "Thread #{World.thread_id(context, parent)} must be idle with an empty queue before a fork is merged back into it."

    context
  end

  step "nothing is handed to {string}", %{args: [parent]} = context do
    assert merge_backs(context, parent) == []
    context
  end

  step "the command fails saying {string} already has pending context from another fork",
       %{args: [parent]} = context do
    assert {:error, message, _} = context.reply

    assert message ==
             "Thread #{World.thread_id(context, parent)} already has pending context from another fork."

    context
  end

  step "only the merge from {string} reaches the parent's next run", %{args: [fork]} = context do
    fork_id = World.thread_id(context, fork)
    assert [%{"sourceThreadId" => ^fork_id}] = merge_backs(context, "t1")
    context = finish(context, "t1", "Continue")
    assert [%{"status" => "consumed", "sourceThreadId" => ^fork_id}] = merge_backs(context, "t1")
    prompt = last_prompt(context, "t1")
    assert prompt =~ "User: write #{fork}-work-1.txt"
    other = if fork == "f1", do: "f2", else: "f1"
    refute prompt =~ "write #{other}-work-1.txt"
    assert length(String.split(prompt, "From the fork")) == 2
    context
  end

  step "the message is queued", context do
    thread = context.queued_in

    assert [%{"status" => "queued"}] =
             Enum.filter(World.runs(context, thread), &(&1["ordinal"] > 3))

    context
  end

  step "the fork's work is queued for {string}'s next run", %{args: [parent]} = context do
    assert {:ok, _} = context.reply
    fork_id = World.thread_id(context, "f1")

    assert [%{"status" => "pending", "sourceThreadId" => ^fork_id}] =
             merge_backs(context, parent)

    context = finish(context, parent, "Continue")
    assert [%{"status" => "consumed"}] = merge_backs(context, parent)
    assert last_prompt(context, parent) =~ "User: write f1-work-1.txt"
    context
  end

  step "the command fails saying only finished runs can be used", context do
    assert {:error, message, _} = context.reply
    assert message =~ "only finished runs can be used."
    assert merge_backs(context, "t1") == []
    context
  end

  step "the handoff carries only the fork's work since the last merge the parent consumed",
       context do
    context = finish(context, "t1", "Continue again")
    [first, second] = merge_backs(context, "t1")
    assert second["basePoint"] == first["sourcePoint"]
    assert second["status"] == "consumed"
    prompt = last_prompt(context, "t1")
    assert prompt =~ "User: write f1-work-2.txt"
    refute prompt =~ "write f1-work-1.txt"
    context
  end

  # --- a source the fork outlives --------------------------------------------------

  @gone "no rollout found for thread id native-thread-1"
  @busy %{"code" => -32_603, "message" => "internal error"}

  # One fork per provider whose sessions the fakes keep. Codex fails at the first request
  # to fork for a reason of its own, and says the thread is gone at the next; Claude ends
  # once as it starts, and then finds no transcript of the session.
  step "a thread was forked natively from a source thread whose native provider session no longer exists",
       context do
    context =
      context
      |> claude_sessions()
      |> ran_on("c1", "claudeAgent", 2)
      |> ran_on("c2", "claudeAgent", 1)
      |> fork!("t1", "f1", {:run, 2})
      |> fork!("c1", "g1", {:run, 2})

    # Each is to copy its source's session at the turn it was forked at.
    for fork <- ~w(f1 g1) do
      assert %{"status" => "pending", "sourcePoint" => %{"providerTurnRef" => %{"nativeId" => _}}} =
               transfer(context, fork, "fork")
    end

    refusal = Path.join(context.mc.home, "cannot-fork")
    File.write!(refusal, JSON.encode!([@busy, %{"code" => -32_600, "message" => @gone}]))
    fails = Path.join(context.mc.home, "claude-fails-once")
    File.write!(fails, "API Error: 529 Overloaded")
    File.rm!(claude_transcript(context, "c1"))

    context
    |> codex_env("FAKE_CODEX_REFUSE_FORK", refusal)
    |> claude_env("FAKE_CLAUDE_RESUME_FAILS_FILE", fails)
  end

  step "the user sends a message in the fork", context do
    context
    |> Map.put(:codex_opened, length(World.codex_requests(context, "thread/start")))
    |> finish("f1", "Take over")
    |> finish("g1", "Take over")
  end

  step "after transient retries are exhausted, the turn starts in a fresh native session seeded with the fork context instead of failing every send",
       context do
    assert [_failed, _gone] = World.codex_requests(context, "thread/fork")

    assert length(World.codex_requests(context, "thread/start")) == context.codex_opened + 1

    # The start that failed for a reason of its own, one that found no session (which the
    # fake does not log), and the new session.
    refute File.exists?(Path.join(context.mc.home, "claude-fails-once"))
    fresh = List.last(World.claude_starts(context))
    refute "--resume" in fresh or "--fork-session" in fresh

    for {fork, driver} <- [{"f1", "codex"}, {"g1", "claudeAgent"}] do
      prompt = List.last(World.provider_prompts(context, driver))
      assert [history, message] = String.split(prompt, "</conversation_history>", parts: 2)
      for n <- 1..2, do: assert(history =~ "User: write run-#{n}.txt")
      assert String.trim(message) == "Take over"

      assert %{
               "status" => "consumed",
               "resolution" => %{
                 "strategy" => "portable_context",
                 "contextHandoffId" => handoff
               }
             } = transfer(context, fork, "fork")

      assert %{"strategy" => "full_thread_summary"} =
               StreamState.get(World.state(context, fork), "context-handoff")[handoff]
    end

    # The next message goes on in that session, without the history again.
    for {fork, driver} <- [{"f1", "codex"}, {"g1", "claudeAgent"}] do
      finish(context, fork, "And now")
      assert List.last(World.provider_prompts(context, driver)) == "And now"
    end

    assert length(World.codex_requests(context, "thread/start")) == context.codex_opened + 1
    context
  end

  step "a fork whose source session is healthy still forks natively", context do
    context = context |> fork!("t1", "f2", {:run, 2}) |> fork!("c2", "g2", {:run, 1})
    asked = length(World.codex_requests(context, "thread/fork"))

    for {fork, driver} <- [{"f2", "codex"}, {"g2", "claudeAgent"}] do
      finish(context, fork, "Take over")
      assert List.last(World.provider_prompts(context, driver)) == "Take over"

      assert %{"status" => "consumed", "resolution" => %{"strategy" => "native_fork"}} =
               transfer(context, fork, "fork")
    end

    assert length(World.codex_requests(context, "thread/fork")) == asked + 1
    assert "--fork-session" in List.last(World.claude_starts(context))
    context
  end

  step "a Claude thread ran in the project's old folder", context do
    context = context |> claude_sessions() |> ran_on("c1", "claudeAgent", 2)
    root = World.project(context, "demo").root
    assert claude_transcript(context, "c1") =~ HalC2.PortableSessions.claude_folder(root)
    context
  end

  step "the project's folder was changed since", context do
    project = World.project(context, "demo")
    moved = HalC2.Test.Mc.tmp_dir(context.mc, "demo-moved")
    File.cp_r!(project.root, moved)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => project.id,
        "workspaceRoot" => moved
      })

    World.await_row(project.id, &(&1["workspaceRoot"] == moved))
    Map.put(context, :moved_to, moved)
  end

  step "the user forks the thread at one of its replies", context do
    fork!(context, "c1", "g1", {:run, 1})
  end

  step "the fork's first turn runs in the project's current folder", context do
    context = finish(context, "g1", "where are we")
    folder = HalC2.PortableSessions.claude_folder(context.moved_to)
    # Claude keeps the fork's session under the folder it ran the turn in.
    assert context |> claude_transcript("g1") |> Path.dirname() |> Path.basename() == folder
    context
  end

  step "it continues from the conversation up to that reply", context do
    source = World.state(context, "c1")
    reply = provider_turn(source, run(source, 1))["nativeTurnRef"]["nativeId"]
    said = List.last(World.replies(context, "g1"))
    assert said =~ "resumed at #{reply} fork True history False"
    assert said =~ "write run-1.txt"

    assert %{"status" => "consumed", "resolution" => %{"strategy" => "native_fork"}} =
             transfer(context, "g1", "fork")

    context
  end

  step "a thread ran two turns, rolled back the second turn with Edit from here, and ran a replacement turn",
       context do
    context =
      context
      |> fork!("t1", "before", {:run, 2})
      |> World.rollback("t1", 1, %{"restoreFiles" => false})

    assert {:ok, _} = context.reply
    World.await_state(context, "t1", &(run(&1, 2)["status"] == "rolled_back"), 10_000)
    complete_through(context, "t1", 3)
  end

  step "the user forks the thread after the rewind", context do
    fork!(context, "t1", "f1", :latest)
  end

  # What the fork shows, and what an agent that reads its conversation is given: Claude
  # takes over a Codex thread here, so it is handed the transcript.
  step "the fork contains only the kept turns and omits the rolled-back turn", context do
    assert shown_turns(context, "f1") == [1, 3]
    assert handed_turns(context, "f1") == [1, 3]
    context
  end

  step "a fork created before the rewind still keeps the turns that existed when it was forked",
       context do
    assert shown_turns(context, "before") == [1, 2]
    assert handed_turns(context, "before") == [1, 2]
    context
  end

  # The runs of the source (by the file each was asked to write) that `thread` shows.
  defp shown_turns(context, thread) do
    items = visible_items(context, thread)

    turns_in(
      Enum.map_join(items, "\n", &inspect(&1, limit: :infinity, printable_limit: :infinity))
    )
  end

  defp handed_turns(context, thread) do
    World.patch_thread(context, thread, %{"modelSelection" => @models["claudeAgent"]})
    finish(context, thread, "Take over")
    prompt = List.last(World.provider_prompts(context, "claudeAgent"))
    assert [history, _message] = String.split(prompt, "</conversation_history>", parts: 2)
    turns_in(history)
  end

  defp turns_in(text), do: Enum.filter(1..3, &(text =~ "write run-#{&1}.txt"))

  step "a fork and its nested fork retain the source conversation", context do
    context = context |> fork!("t1", "f1", :latest) |> fork!("f1", "f2", :latest)
    counts = for fork <- ~w(f1 f2), into: %{}, do: {fork, row_counts(context, fork)}
    for fork <- ~w(f1 f2), do: assert(shown_turns(context, fork) == [1, 2])
    Map.put(context, :counts, counts)
  end

  step "the user deletes the source and lists threads", context do
    context = delete_thread(context, "t1")
    # Each fork's row is computed again, from a source that is deleted now.
    for fork <- ~w(f1 f2), do: HalC2.Projection.rebuild(World.thread_id(context, fork))
    Map.put(context, :listed, World.fresh_shell(context))
  end

  step "each fork's item count still matches its visible history", context do
    assert World.thread(context, "t1")["deletedAt"]

    for fork <- ~w(f1 f2) do
      row = context.listed[World.thread_id(context, fork)]
      assert row["visibleItemCount"] == length(visible_items(context, fork))
      assert {row["itemCount"], row["visibleItemCount"]} == context.counts[fork]
      # The fork's own copies, and the marker of where it was forked.
      assert row["visibleItemCount"] == row["itemCount"] + 1
      assert row["itemCount"] > 0
    end

    context
  end

  # What a client shows of `thread`, a fork's inherited history included.
  defp visible_items(context, thread) do
    resolve = fn id -> HalC2.Streams.Server.state(HalC2.Streams.ensure(id)) end
    HalC2.Projection.Timeline.visible_items(World.state(context, thread), resolve)
  end

  defp row_counts(context, thread) do
    id = World.thread_id(context, thread)
    :ok = HalC2.Streams.flush_shell(id)
    row = context |> World.fresh_shell() |> Map.fetch!(id)
    {row["itemCount"], row["visibleItemCount"]}
  end

  # The fake Claude keeps its transcripts, in a Claude home of the scenario's own.
  defp claude_sessions(context) do
    World.put_os_env("CLAUDE_CONFIG_DIR", HalC2.Test.Mc.tmp_dir(context.mc, "claude-home"))
    claude_env(context, "FAKE_SESSIONS", "1")
  end

  defp claude_env(context, var, value) do
    ["env" | rest] = Application.get_env(:hal_c2, :claude_command)
    Application.put_env(:hal_c2, :claude_command, ["env", "#{var}=#{value}" | rest])
    context
  end

  defp claude_transcript(context, thread) do
    [id] =
      for provider <- StreamState.list(World.state(context, thread), "provider-thread"),
          id = get_in(provider, ["nativeThreadRef", "nativeId"]),
          do: id

    "CLAUDE_CONFIG_DIR"
    |> System.fetch_env!()
    |> Path.join("projects/*/#{id}.jsonl")
    |> Path.wildcard()
    |> List.first()
  end

  # A new thread with `runs` runs on `driver`, which write `run-<n>.txt`.
  defp ran_on(context, thread, driver, runs) do
    context = World.create_thread(context, thread, nil, %{"modelSelection" => @models[driver]})

    Enum.reduce(1..runs, context, fn n, context ->
      assert %{"status" => "completed"} =
               World.finish_turn(context, thread, "write run-#{n}.txt")

      context
    end)
  end

  # --- helpers -------------------------------------------------------------------

  defp run(state, ordinal),
    do: state |> StreamState.list("run") |> Enum.find(&(&1["ordinal"] == ordinal))

  # Completes runs until `thread` has `n`: the fork's own write `<fork>-work-<k>.txt`,
  # the source's `run-<ordinal>.txt`.
  defp complete_through(context, thread, n) do
    done = length(World.runs(context, thread))

    Enum.reduce((done + 1)..n//1, context, fn ordinal, context ->
      name =
        if thread == "t1", do: "run-#{ordinal}.txt", else: "#{thread}-work-#{ordinal - 2}.txt"

      assert %{"status" => "completed"} = World.finish_turn(context, thread, "write #{name}")
      context
    end)
  end

  defp pull_requests(context, thread),
    do:
      HalC2.Projection.PullRequests.visible(
        HalC2.Projection.PullRequests.of(World.thread(context, thread))
      )

  # The thread a fork step names by itself: this feature's own source thread.
  def fork_the_thread(context), do: fork(context, "t1", "f1", :latest)

  # A run of `thread` recorded with `status`, numbered after its last.
  defp busy_run(context, thread, status) do
    ordinal = length(World.runs(context, thread)) + 1
    id = "run-busy-#{System.unique_integer([:positive])}"

    World.put_entity(context, thread, "run", id, %{
      "s" => %{
        "id" => id,
        "threadId" => World.thread_id(context, thread),
        "ordinal" => ordinal,
        "providerInstanceId" => "codex",
        "status" => status,
        "queuePosition" => nil
      }
    })
  end

  # Starts a run that asks the user a question and waits for the answer.
  defp asking(context, thread) do
    World.send_turn(context, thread, "ask me")

    World.await_state(context, thread, fn state ->
      Enum.any?(StreamState.list(state, "runtime-request"), &(&1["status"] == "pending"))
    end)

    context
  end

  defp point(_state, :latest), do: %{"type" => "latest_stable"}

  defp point(state, {:run, n}),
    do: %{"type" => "run", "runId" => run(state, n)["id"] || "run-#{n}"}

  defp point(_state, {:checkpoint, id}), do: %{"type" => "checkpoint", "checkpointId" => id}

  # A thread's id by name, or the name itself for one the scenario never made.
  defp id(context, name), do: (context[:threads] || %{})[name] || name

  defp fork(context, source, target, at, extra \\ %{}) do
    source_id = id(context, source)

    target_id =
      (context[:threads] || %{})[target] || "th-#{target}-#{System.unique_integer([:positive])}"

    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(source_id))

    {reply, context} =
      World.dispatch(
        context,
        Map.merge(
          %{
            "type" => "thread.fork",
            "createdBy" => "user",
            "creationSource" => "web",
            "sourceThreadId" => source_id,
            "targetThreadId" => target_id,
            "sourcePoint" => point(state, at)
          },
          extra
        )
      )

    context = context |> Map.put(:reply, reply) |> Map.put(:run_title, target)

    case reply do
      {:ok, _} -> put_in(context, [:threads, target], target_id)
      _ -> context
    end
  end

  defp fork!(context, source, target, at) do
    context = fork(context, source, target, at)
    assert {:ok, _} = context.reply
    context
  end

  defp merge_back(context, fork, parent, at) do
    fork_id = id(context, fork)
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(fork_id))

    {reply, context} =
      World.dispatch(context, %{
        "type" => "thread.merge_back",
        "createdBy" => "user",
        "sourceThreadId" => fork_id,
        "targetThreadId" => id(context, parent),
        "sourcePoint" => point(state, at)
      })

    Map.put(context, :reply, reply)
  end

  # `fork` forked from `parent` at run 2, did a run of its own and was merged back.
  defp merged(context, fork, parent) do
    context =
      if (context[:threads] || %{})[fork],
        do: context,
        else: fork!(context, parent, fork, {:run, 2})

    context = complete_through(context, fork, length(World.runs(context, fork)) + 1)
    context = merge_back(context, fork, parent, :latest)
    assert {:ok, _} = context.reply
    context
  end

  defp merge_backs(context, parent) do
    context
    |> World.state(parent)
    |> StreamState.list("context-transfer")
    |> Enum.filter(&(&1["type"] == "merge_back"))
    |> Enum.sort_by(& &1["createdAt"])
  end

  defp transfer(context, thread, type) do
    context
    |> World.state(thread)
    |> StreamState.list("context-transfer")
    |> Enum.find(&(&1["type"] == type))
  end

  defp provider_turn(state, run) do
    attempts =
      for attempt <- StreamState.list(state, "run-attempt"),
          attempt["runId"] == run["id"],
          do: attempt["id"]

    state |> StreamState.list("provider-turn") |> Enum.find(&(&1["runAttemptId"] in attempts))
  end

  defp finish(context, thread, text) do
    context = World.send_turn(context, thread, text)
    finished(context, thread)
    context
  end

  # Waits until none of the thread's runs is still going; the last one completed.
  defp finished(context, thread) do
    state =
      World.await_state(
        context,
        thread,
        fn state ->
          runs = StreamState.list(state, "run")

          runs != [] and
            Enum.all?(runs, &(&1["status"] not in ~w(queued preparing starting running)))
        end,
        10_000
      )

    last = state |> StreamState.list("run") |> Enum.max_by(& &1["ordinal"])
    assert last["status"] == "completed"
    state
  end

  defp last_user_text(context, thread) do
    state = World.state(context, thread)
    last = state |> StreamState.list("run") |> Enum.max_by(& &1["ordinal"])
    StreamState.get(state, "message")[last["userMessageId"]]["text"]
  end

  # The last message the thread's provider CLI was sent.
  defp last_prompt(context, thread) do
    driver = World.thread(context, thread)["modelSelection"]["instanceId"]
    driver = if context[:run_title] == thread, do: context[:prompt_driver] || driver, else: driver

    case World.provider_prompts(context, driver) do
      [] -> flunk("#{driver} was sent nothing")
      prompts -> List.last(prompts)
    end
  end
end
