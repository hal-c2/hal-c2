defmodule HalC2.Steps.Orchestration.RecoveryAndIdleSessions do
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Orchestration.IdleSessions
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  # Turns run on the fake Codex (`World.providers/1`). A turn "cut off" by a stop has
  # its provider process killed first, as provider processes die with the MC.
  # "No activity for N minutes" moves the thread's timestamps N minutes back.

  @continuation "Continue where you left off."
  @started ~w(starting running waiting completed)
  # A message the step waits on, as the MC answers it under a loaded test run.
  @receive_ms 5_000

  # --- turns cut off by a restart ------------------------------------------------------

  step "thread {string} had a running turn with a streaming answer and a running command",
       %{args: [thread]} = context do
    context = World.running_turn(context, thread)

    context
    |> World.codex_notify(thread, "item/started", item("agentMessage", "msg-a", %{"text" => ""}))
    |> World.codex_notify(thread, "item/agentMessage/delta", %{
      "itemId" => "msg-a",
      "delta" => "Half.\n\n"
    })
    |> World.codex_notify(
      thread,
      "item/started",
      item("commandExecution", "cmd-a", %{"command" => "sleep"})
    )

    World.await_state(context, thread, fn state ->
      match?(
        %{"streaming" => true, "text" => "Half.\n\n"},
        state.entities["message"]["message:codex:msg-a"]
      ) and
        state.entities["turn-item"]["turn-item:codex:cmd-a"]["status"] == "running"
    end)

    kill_provider(context, thread)
  end

  step ~r/^thread "(?<thread>[^"]+)" (?<when>had|has) a running turn with a running command$/,
       %{args: [thread, tense]} = context do
    context =
      context
      |> World.running_turn(thread)
      |> World.codex_notify(
        thread,
        "item/started",
        item("commandExecution", "cmd-a", %{"command" => "sleep"})
      )

    World.await_state(
      context,
      thread,
      &(&1.entities["turn-item"]["turn-item:codex:cmd-a"]["status"] == "running")
    )

    if tense == "had", do: kill_provider(context, thread), else: Map.put(context, :thread, thread)
  end

  # Stopped as the application stops: the runtimes first, then the service that settles
  # what they left (`Recovery.Shutdown`), while the streams are still up.
  step "the MC shuts down cleanly", context do
    ExUnit.Callbacks.start_supervised!(HalC2.Orchestration.Recovery.Shutdown)
    started = System.monotonic_time(:millisecond)
    context = Map.put(context, :mc, Mc.stop(context.mc))
    Map.merge(context, %{stopped_in: System.monotonic_time(:millisecond) - started, down: true})
  end

  # Each fake Codex ignores its closed stdin and SIGTERM ("will-not-exit",
  # `test/support/fake_codex.py`), so each stop takes its whole two-second escalation to
  # SIGKILL (`HalC2.Subprocess.stop/2`): ten one after another would take twenty.
  step "ten threads have provider sessions open", context do
    context = World.providers(context)
    File.write!(Path.join(World.project(context, "demo").root, "will-not-exit"), "")

    context =
      Enum.reduce(1..10, context, fn n, context ->
        context = idle_turn(context, "s#{n}")
        {_, runtime} = World.codex_runtime(context, "s#{n}")
        os_pid = HalC2.JsonRpc.Connection.os_pid(runtime.conn)
        Map.update(context, :session_pids, [os_pid], &[os_pid | &1])
      end)

    context
  end

  step "the sessions are released side by side, not one after another", context do
    assert context.stopped_in < 8_000,
           "ten sessions took #{context.stopped_in} ms to stop, as if one after another"

    context
  end

  # With no durable programs (tests run without them), nothing outlives the stop: the
  # next boot finds no program of these threads to adopt or to kill.
  step "none is left running for the next MC to resume beside it", context do
    for pid <- context.session_pids, do: assert(HalC2.Subprocess.Orphans.gone?(pid))
    context
  end

  # The fake Codex starts a helper in its process group that notes and ignores SIGTERM
  # ("helper-ignores-stop", `test/support/fake_codex.py`), ready before the session is.
  # The MC's stop is the one that takes every runtime down ("the MC shuts down",
  # reattach-after-restart), timed.
  step "a provider's helper process ignores the request to stop", context do
    context = World.providers(context)
    root = World.project(context, "demo").root
    File.write!(Path.join(root, "helper-ignores-stop"), "")
    context = idle_turn(context, "t1")
    helper = root |> Path.join("helper.pid") |> File.read!() |> String.to_integer()

    # A helper the MC left running goes with the scenario: by its pid, and only while
    # that pid is still this helper.
    ExUnit.Callbacks.on_exit(fn ->
      with {:ok, argv} <- File.read("/proc/#{helper}/cmdline"),
           true <- argv =~ "helper.term",
           do: System.cmd("kill", ["-KILL", "#{helper}"], stderr_to_stdout: true)
    end)

    Map.merge(context, %{helper: helper, helper_dir: root})
  end

  # The stop returns once the program's group is empty, so the helper died between the
  # SIGTERM it noted and then.
  step "the helper is killed a second after it was asked to stop", context do
    assert HalC2.Subprocess.Orphans.gone?(context.helper), "the helper outlived the MC"

    [asked | _] =
      context.helper_dir |> Path.join("helper.term") |> File.read!() |> String.split()

    killed_within = div(context.stopped_at - String.to_integer(asked), 1_000_000)
    assert killed_within in 1_000..3_000, "killed #{killed_within} ms after SIGTERM"
    context
  end

  step "the MC finishes shutting down", context do
    assert context.stopped_in < 10_000
    refute Process.alive?(context.runtime)
    context
  end

  # --- a process group whose id another program took (hal-c2/hal-c2#3305) -----------

  # Each program says its pid, then holds its group until its stdin closes.
  @holds "echo $$; while read l; do :; done"

  step "a program the MC ran has stopped", context do
    {sub, _} = start_holding()
    group = sub.group
    assert {:ok, _} = HalC2.Subprocess.stop(sub)
    assert HalC2.Subprocess.Orphans.gone?(group.id)
    Map.put(context, :stopped_group, group)
  end

  # The stopped program's handle on its group with the other program's id, as the stop
  # holds it once the id is the other group's. A pid comes round again only after every
  # other one has, so the other program starts ticks after the stopped one was last seen.
  step "another program now leads a process group with the id the stopped one's had",
       context do
    group = context.stopped_group
    past(group.seen)
    {other, pid} = start_holding()
    ExUnit.Callbacks.on_exit(fn -> HalC2.Subprocess.stop(other) end)
    Map.merge(context, %{other: pid, reused_group: %{group | id: pid}})
  end

  step "the MC ends what the stopped program left in its group", context do
    HalC2.Subprocess.end_group(context.reused_group)
    context
  end

  # "the other program is still running" is the reattach steps' (`context.other`).

  step "a message is queued behind it", context do
    World.queue_message(context, context.thread, "Next")
  end

  # Upstream #27192: the run the stop cut off says so once, beside its own items.
  step ~r/^the cancelled run of "(?<thread>[^"]+)" shows "(?<notice>[^"]+)" once$/,
       %{args: [thread, notice]} = context do
    context = settled(context)

    assert [%{"status" => "completed", "message" => message}] =
             notices(context, thread, context.running, notice)

    assert message =~ "Cancelled because the server "

    assert World.state(context, thread).entities["run"][context.running]["status"] ==
             "interrupted"

    context
  end

  step "a queued run that never started shows no notice", context do
    [queued] = context.queued
    assert notices(context, context.thread, queued, nil) == []
    context
  end

  # A clean stop settles the threads as it goes; the boot after it reads what it wrote.
  defp settled(context) do
    case Map.pop(context, :down) do
      {nil, context} -> context
      {_, context} -> %{context | mc: Mc.restart(context.mc), clients: %{}}
    end
  end

  defp notices(context, thread, run, title) do
    for item <- World.entities(context, thread, "turn-item"),
        item["type"] == "system_notice" and item["runId"] == run,
        title == nil or item["title"] == title,
        do: item
  end

  # The boot that follows finds nothing to settle, so what it reads the stop wrote.
  step "the run and the command are ended before the MC stops", context do
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    state = World.state(context, context.thread)
    assert %{"status" => "interrupted"} = state.entities["run"][context.running]

    assert %{"status" => "interrupted"} =
             state.entities["turn-item"]["turn-item:codex:cmd-a"]

    context
  end

  step ~r/^the command says it was cancelled because the server (?<how>restarted|shut down) before the provider work completed$/,
       %{args: [how]} = context do
    assert World.state(context, context.thread).entities["turn-item"]["turn-item:codex:cmd-a"][
             "statusDetail"
           ] == "Cancelled because the server #{how} before the provider work completed."

    context
  end

  step ~r/^thread "(?<thread>[^"]+)" (?:had a running turn|was mid-turn(?: on "codex")? when the MC stopped|was mid-turn on a provider conversation that can resume)$/,
       %{args: [thread]} = context do
    continued_turn(context, thread)
  end

  # Three runs before the next one, each but the first continuing the one before it after
  # a restart, the first the user's: the next turn of `thread` continues the last
  # (`context.continuing`). Quick ones are cut off a minute after they start; the others
  # after ten. With the MC down, a quick one's boot ends it ten minutes after it was
  # last seen working.
  step ~r/^"(?<thread>[^"]+)" has been continued after 3 restarts(?<how>, each after more than five minutes of work| in a row without a message from the user| in a row, each a minute's work before the MC was down ten minutes)$/,
       %{args: [thread, how]} = context do
    minutes = if how =~ "five minutes", do: 10, else: 1
    down = if how =~ "was down", do: 10, else: 0
    context |> World.providers() |> seed_chain(thread, [nil, nil, nil], minutes, down)
  end

  # Upstream #25603: each process loss counts however long the turn worked, and a clean
  # shutdown neither spends the budget nor starts it again. "t1" was cut off by three
  # process losses, "t2" by two and a shutdown, "t3" by three around a shutdown; each
  # worked ten minutes before every one.
  step "an unfinished turn has repeatedly caused server process losses across restarts even more than five minutes apart",
       context do
    context = context |> World.providers() |> continue_setting("demo", true)

    for {thread, cuts} <- [
          {"t1", ~w(restart restart restart)},
          {"t2", ~w(restart restart shutdown)},
          {"t3", ~w(restart restart shutdown restart)}
        ],
        reduce: context do
      context ->
        context = context |> seed_chain(thread, cuts, 10, 0) |> continued_turn(thread)

        Map.update(
          context,
          :cut_offs,
          %{thread => context.cut_off},
          &Map.put(&1, thread, context.cut_off)
        )
    end
  end

  step "the cumulative process-loss count reaches the recovery limit on the fourth recovery attempt",
       context do
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  step "automatic recovery is declined instead of restarting the turn indefinitely, while planned shutdowns do not spend the budget",
       context do
    continued =
      for {thread, cut_off} <- context.cut_offs, into: %{} do
        :ok = HalC2.Orchestration.Effects.drain(World.thread_id(context, thread))
        message = World.state(context, thread).entities["message"]
        {thread, Map.has_key?(message, "message:restart-continuation:#{cut_off}")}
      end

    assert continued == %{"t1" => false, "t2" => true, "t3" => false}
    context
  end

  # `cuts` runs before the next one, each but the first continuing the one before it
  # after a restart, the first the user's, each cut off as `cuts` says (nil: before the
  # MC marked what cut a run off): the next turn of `thread` continues the last
  # (`context.continuing`). Each worked `minutes` before the cut and stayed down `down`.
  defp seed_chain(context, thread, cuts, minutes, down) do
    context =
      if (context[:threads] || %{})[thread],
        do: context,
        else: World.named_thread(context, thread)

    count = length(cuts)
    ids = for n <- 1..count, do: "run:seeded-#{thread}-#{n}"

    for {{id, cut}, n} <- ids |> Enum.zip(cuts) |> Enum.with_index(1) do
      start = -(count + 1 - n) * (minutes + down + 1) * 60_000
      worked = World.iso_from_now(start + minutes * 60_000)
      ended = World.iso_from_now(start + (minutes + down) * 60_000)

      message =
        if n == 1,
          do: "msg-seeded-#{thread}",
          else: "message:restart-continuation:#{Enum.at(ids, n - 2)}"

      World.put_entity(context, thread, "run", id, %{
        "s" =>
          %{
            "id" => id,
            "threadId" => World.thread_id(context, thread),
            "ordinal" => n,
            "status" => "interrupted",
            "userMessageId" => message,
            "requestedAt" => World.iso_from_now(start),
            "startedAt" => World.iso_from_now(start),
            "completedAt" => ended,
            "updatedAt" => ended
          }
          |> Map.merge(if down > 0, do: %{"lastActivityAt" => worked}, else: %{})
          |> Map.merge(if cut, do: %{"cutOffBy" => cut}, else: %{})
      })
    end

    Map.put(context, :continuing, List.last(ids))
  end

  # A request of the cut-off run that the restart then closes: the provider that asked
  # is gone.
  step ~r/^the restart closed (?:an approval "(?<a>[^"]+)" was waiting on|a question "(?<q>[^"]+)" was asking the user|a request for a secret from "(?<s>[^"]+)")$/,
       %{args: args} = context do
    [thread] = Enum.reject(args, &(&1 in [nil, ""]))
    kind = if Enum.at(args, 0) in [nil, ""], do: "user_input", else: "command_execution"
    run = World.state(context, thread).entities["run"][context.cut_off]

    secret =
      if Enum.at(args, 2) in [nil, ""],
        do: %{},
        else: %{"secret" => %{"delivery" => "file", "label" => "Token", "reason" => "push"}}

    World.put_entity(context, thread, "runtime-request", "runtime-request:restart-closed", %{
      "s" =>
        Map.merge(secret, %{
          "id" => "runtime-request:restart-closed",
          "nodeId" => run["rootNodeId"],
          "kind" => kind,
          "status" => "pending",
          "responseCapability" => %{"type" => "live"},
          "createdAt" => World.iso_from_now(0),
          "resolvedAt" => nil
        })
    })
  end

  step "the provider's turn had already ended", context do
    run = World.state(context, context.thread).entities["run"][context.cut_off]
    attempt = World.state(context, context.thread).entities["run-attempt"][run["activeAttemptId"]]

    World.put_entity(context, context.thread, "provider-turn", attempt["providerTurnId"], %{
      "s" => %{"status" => "completed", "completedAt" => World.iso_from_now(0)}
    })
  end

  step "{string} waits for the user's next message", %{args: [thread]} = context do
    :ok = HalC2.Orchestration.Effects.drain(World.thread_id(context, thread))

    assert World.runs(context, thread)
           |> Enum.filter(&(&1["status"] in ~w(starting running waiting queued))) == []

    context
  end

  # The user's message starts the count again: a turn continuing it, cut off by a
  # restart, is continued.
  step "{string} may be continued after a later restart again", %{args: [thread]} = context do
    source = World.await_latest_run(context, thread, "completed")
    context = context |> Map.put(:continuing, source["id"]) |> continued_turn(thread)
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    :ok = HalC2.Orchestration.Effects.drain(World.thread_id(context, thread))
    message = "message:restart-continuation:#{context.cut_off}"

    assert %{"text" => @continuation <> _} =
             World.state(context, thread).entities["message"][message]

    context
  end

  # A deploy the cut turn started: the provider process dies with the MC mid-command.
  step "thread {string} was running a deploy when the MC restarted",
       %{args: [thread]} = context do
    context =
      context
      |> World.running_turn(thread)
      |> World.codex_notify(
        thread,
        "item/started",
        item("commandExecution", "cmd-deploy", %{"command" => "./deploy production"})
      )

    World.await_state(
      context,
      thread,
      &(&1.entities["turn-item"]["turn-item:codex:cmd-deploy"]["status"] == "running")
    )

    World.await_state(context, thread, fn state ->
      Enum.any?(
        Map.values(state.entities["provider-thread"] || %{}),
        &is_map(&1["nativeThreadRef"])
      )
    end)

    context |> kill_provider(thread) |> Map.put(:cut_off, context.running)
  end

  step "{string} is continued after the restart", %{args: [thread]} = context do
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    :ok = HalC2.Orchestration.Effects.drain(World.thread_id(context, thread))
    message = "message:restart-continuation:#{context.cut_off}"

    assert %{"text" => text, "createdBy" => "agent"} =
             World.state(context, thread).entities["message"][message]

    Map.put(context, :continuation_text, text)
  end

  step "the message starts with {string}", %{args: [start]} = context do
    assert String.starts_with?(context.continuation_text, start)
    context
  end

  step "it tells the agent its last turn was cut short and a command it started may have finished or still be running",
       context do
    text = context.continuation_text
    assert text =~ "Your last turn was cut short"
    assert text =~ "may have finished or may still be running"
    context
  end

  step "it tells the agent to confirm an action did not take effect before repeating it, and to say so when it cannot tell",
       context do
    text = context.continuation_text
    assert text =~ "Before you repeat one that changes state, confirm it did not take effect"
    assert text =~ "if you cannot tell, say so instead of repeating it"
    context
  end

  step "{string} receives {string} from the server", %{args: [thread, text]} = context do
    :ok = HalC2.Orchestration.Effects.drain(World.thread_id(context, thread))
    message = "message:restart-continuation:#{context.cut_off}"

    # The text is how the message starts: the MC adds what the agent should check.
    assert %{"text" => ^text <> _, "createdBy" => "agent"} =
             World.state(context, thread).entities["message"][message]

    context
  end

  # The provider's turn ended, and the MC stopped while it captured the run's checkpoint:
  # the capture's effect is still recorded as running.
  step "the provider turn of {string} had ended and its checkpoint was still to be captured when the MC stopped",
       %{args: [thread]} = context do
    context = World.running_turn(context, thread) |> kill_provider(thread)
    thread_id = World.thread_id(context, thread)
    run = World.state(context, thread).entities["run"][context.running]
    [session] = World.entities(context, thread, "provider-session")
    at = HalC2.Orchestration.Entities.now()
    id = "effect:checkpoint-#{System.unique_integer([:positive])}"

    HalC2.Store.put_meta(
      "effect:#{thread_id}:#{id}",
      JSON.encode!(%{
        "id" => id,
        "threadId" => thread_id,
        "type" => "checkpoint.capture",
        "lane" => "checkpoint",
        "status" => "running",
        "attempts" => 1,
        "delays" => [],
        "error" => nil,
        "args" => %{
          "cwd" => session["cwd"],
          "scopeId" => thread_id,
          "runOrdinal" => run["ordinal"],
          "runId" => run["id"],
          "rootNodeId" => run["rootNodeId"],
          "at" => at
        },
        "createdAt" => at,
        "updatedAt" => at
      })
    )

    context
  end

  step "the run is not ended as cut off", context do
    run = World.state(context, context.thread).entities["run"][context.running]
    refute run["status"] in ~w(interrupted failed), inspect(run)
    context
  end

  step "it completes once its checkpoint is captured", context do
    run =
      World.await_run(
        context,
        context.thread,
        &(&1["id"] == context.running and &1["status"] == "completed")
      )

    assert %{"checkpointId" => checkpoint} = run
    assert World.state(context, context.thread).entities["checkpoint"][checkpoint]
    World.await_row(World.thread_id(context, context.thread), &(&1["activeRunId"] == nil))
    context
  end

  step "{string} is now set to run on {string}", %{args: [thread, instance]} = context do
    model = if instance == "claudeAgent", do: "sonnet", else: "gpt-5.4"

    context =
      World.command(context, %{
        "type" => "thread.model-selection.set",
        "threadId" => World.thread_id(context, thread),
        "modelSelection" => %{"instanceId" => instance, "model" => model}
      })

    assert {:ok, _} = context.reply
    HalC2.Streams.flush_shell(World.thread_id(context, thread))
    context
  end

  # A first restart continues the cut-off turn; the MC stops again with the continuation
  # accepted but not yet sent to the provider, as it records a run in that moment.
  step "the continuation turn of {string} had not reached its provider when the MC stopped again",
       %{args: [thread]} = context do
    context = World.running_turn(context, thread) |> kill_provider(thread)
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}

    message =
      Enum.find(
        World.entities(context, thread, "message"),
        &String.starts_with?(&1["text"] || "", @continuation)
      ) ||
        flunk("the first restart did not continue #{thread}")

    run =
      World.await_run(
        context,
        thread,
        &(&1["id"] == message["runId"] and &1["status"] in ~w(running waiting completed))
      )

    if Registry.lookup(HalC2.Codex.Registry, World.thread_id(context, thread)) != [],
      do: kill_provider(context, thread)

    World.put_entity(context, thread, "run", run["id"], %{
      "s" => %{"status" => "starting", "startedAt" => nil, "completedAt" => nil}
    })

    World.put_entity(context, thread, "run-attempt", run["activeAttemptId"], %{
      "s" => %{"status" => "pending", "providerTurnId" => nil, "completedAt" => nil}
    })

    context
    |> Map.put(:continuation, run["id"])
    |> Map.put(:sent, length(continuations_sent(context)))
  end

  step "{string} is continued from that turn", %{args: [thread]} = context do
    run_id = context.continuation

    World.await_run(
      context,
      thread,
      &(&1["id"] == run_id and &1["status"] in ~w(running waiting completed))
    )

    assert length(continuations_sent(context)) == context.sent + 1

    assert [_] =
             Enum.filter(
               World.entities(context, thread, "message"),
               &String.starts_with?(&1["text"] || "", @continuation)
             )

    context
  end

  # A boot cut short after it asked runs its recovery again.
  step "the MC restarts and its recovery runs twice for {string}", %{args: [thread]} = context do
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    run = World.state(context, thread).entities["run"][context.cut_off]
    thread_id = World.thread_id(context, thread)
    :persistent_term.put({HalC2.Orchestration.Recovery, :continuable}, [{thread_id, run}])
    :ok = HalC2.Orchestration.Recovery.continue()
    context
  end

  # The text is how the message starts: the MC tells a continued agent what to check
  # before repeating the cut-off turn (upstream #27836).
  step "{string} receives one {string} message", %{args: [thread, text]} = context do
    assert [_] =
             Enum.filter(
               World.entities(context, thread, "message"),
               &String.starts_with?(&1["text"] || "", text)
             )

    context
  end

  step "thread {string} was idle and thread {string} was running when the MC stopped",
       %{args: [idle, running]} = context do
    context = idle_turn(context, idle)
    context = World.running_turn(context, running)
    kill_provider(context, running)
  end

  step "the run, its attempt, its provider turn and its nodes are interrupted", context do
    state = World.state(context, context.thread)
    run = state.entities["run"][context.running]
    assert %{"status" => "interrupted", "completedAt" => completed} = run
    assert is_binary(completed)

    # The continuation the restart starts has an attempt and nodes of its own.
    for {kind, field, id} <- [
          {"run-attempt", "runId", run["id"]},
          {"provider-turn", "runAttemptId", run["activeAttemptId"]},
          {"node", "runId", run["id"]}
        ] do
      entities =
        for entity <- HalC2.StreamState.list(state, kind), entity[field] == id, do: entity

      assert entities != [], "no #{kind}"
      assert Enum.all?(entities, &(&1["status"] == "interrupted")), inspect({kind, entities})
    end

    assert state.entities["run-attempt"][run["activeAttemptId"]]["status"] == "interrupted"
    context
  end

  step "the running command item is interrupted", context do
    assert %{"status" => "interrupted"} =
             World.state(context, context.thread).entities["turn-item"]["turn-item:codex:cmd-a"]

    context
  end

  step "the answer stops streaming", context do
    state = World.state(context, context.thread)

    assert %{"streaming" => false, "text" => "Half.\n\n"} =
             state.entities["message"]["message:codex:msg-a"]

    context
  end

  step "the provider thread of {string} is idle", %{args: [thread]} = context do
    assert [%{"status" => "idle"}] = World.entities(context, thread, "provider-thread")
    context
  end

  step "the MC restarts and a client connects", context do
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    client = Mc.sub(World.client(context), 900, %{"type" => "shell"})
    {frame, client} = Mc.await(client, &(&1["t"] == "shell"))

    context
    |> World.put_client(client)
    |> Map.put(:shell, frame)
  end

  step "the client never sees {string} as running", %{args: [thread]} = context do
    id = World.thread_id(context, thread)
    # The first rows the client gets already show the turn settled.
    assert [row] = for([_mc, ^id, "thread", row] <- context.shell["rows"], do: row)
    assert row["status"] == "interrupted"
    assert row["activeRunId"] == nil
    context
  end

  step "thread {string} started a turn and the MC was killed while its sidebar row still showed it idle",
       %{args: [thread]} = context do
    context = idle_turn(context, thread)
    hold_row(context, thread)
    context = World.running_turn(context, thread) |> kill_provider(thread)
    kill_streams()
    assert %{"status" => "completed", "activeRunId" => nil} = stored_row(context, thread)
    context
  end

  step "thread {string} was renamed to {string} and the MC was killed while its sidebar row still had the old title",
       %{args: [thread, title]} = context do
    context = World.named_thread(context, thread)
    %{"title" => old} = hold_row(context, thread)

    {reply, context} =
      World.dispatch(context, %{
        "type" => "thread.metadata.update",
        "threadId" => World.thread_id(context, thread),
        "title" => title
      })

    assert {:ok, _} = reply
    kill_streams()
    assert %{"title" => ^old} = stored_row(context, thread)
    assert old != title
    context
  end

  step "the turn of {string} is ended as interrupted", %{args: [thread]} = context do
    assert %{"status" => "interrupted", "completedAt" => completed} =
             World.state(context, thread).entities["run"][context.running]

    assert is_binary(completed)
    context
  end

  step "the first sidebar row the client gets for {string} is titled {string}",
       %{args: [thread, title]} = context do
    id = World.thread_id(context, thread)
    assert [row] = for([_mc, ^id, "thread", row] <- context.shell["rows"], do: row)
    assert row["title"] == title
    context
  end

  step "only {string} is settled", %{args: [thread]} = context do
    # The idle thread's stream was never opened at boot.
    for {title, _} <- context.threads, title != thread do
      assert Registry.lookup(HalC2.Streams.Registry, World.thread_id(context, title)) == []
    end

    assert %{"status" => "interrupted"} =
             World.state(context, thread).entities["run"][context.running]

    context
  end

  # --- questions a restart cut off ----------------------------------------------------

  # The program asking is the fake Codex, killed as it dies with the MC.
  step "its program was not reattached when the MC restarted", context do
    context = kill_provider(context, context.asking)
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  step "the agent of {string} asked {string} and its program was ended by a restart",
       %{args: [thread, question]} = context do
    context = idle_turn(context, thread)
    context = World.send_turn(context, thread, "ask: #{question}")

    World.await_state(
      context,
      thread,
      &Enum.any?(HalC2.StreamState.list(&1, "runtime-request"), fn r ->
        r["status"] == "pending"
      end)
    )

    asking = World.latest_run(context, thread)
    context = kill_provider(context, thread)
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    Map.merge(context, %{asking: thread, asked_run: asking})
  end

  step "the question of {string} is still waiting for the user", %{args: [thread]} = context do
    state = World.state(context, thread)

    assert [request] =
             for(
               %{"kind" => "user_input", "status" => "pending"} = r <-
                 HalC2.StreamState.list(state, "runtime-request"),
               do: r
             )

    assert request["responseCapability"] == %{"type" => "message"}

    assert [%{"status" => "waiting"}] =
             for(
               item <- HalC2.StreamState.list(state, "turn-item"),
               item["requestId"] == request["id"],
               do: item
             )

    context
  end

  step "{string} is still shown as waiting for input", %{args: [thread]} = context do
    row = World.row(context, thread)
    assert %{"kind" => "user_input"} = row["pendingRuntimeRequest"]
    assert row["activeRunId"] == nil
    context
  end

  step "a new run of {string} starts in the same provider conversation",
       %{args: [thread]} = context do
    assert {:ok, _} = context.reply, "the answer was refused: #{inspect(context.reply)}"
    asked = context.asked_run

    state =
      World.await_state(context, thread, fn state ->
        Enum.any?(
          HalC2.StreamState.list(state, "run"),
          &(&1["ordinal"] == asked["ordinal"] + 1 and
              &1["status"] in ~w(running waiting completed))
        )
      end)

    run =
      Enum.find(HalC2.StreamState.list(state, "run"), &(&1["ordinal"] == asked["ordinal"] + 1))

    attempt = HalC2.StreamState.get(state, "run-attempt")[run["activeAttemptId"]]
    asked_attempt = HalC2.StreamState.get(state, "run-attempt")[asked["activeAttemptId"]]
    assert attempt["providerThreadId"] == asked_attempt["providerThreadId"]

    # The new program resumed the conversation the ended one had.
    [provider_thread] = World.entities(context, thread, "provider-thread")
    native = provider_thread["nativeThreadRef"]["nativeId"]

    assert Enum.any?(World.codex_requests(context, "thread/resume"), &(&1["threadId"] == native)),
           "no thread/resume of #{inspect(provider_thread["nativeThreadRef"])}"

    Map.put(context, :answer_run, run)
  end

  step "the agent receives a message giving {string} with the answer {string}",
       %{args: [question, answer]} = context do
    message =
      World.state(context, context.asking).entities["message"]["async-answer:#{context.request}"]

    assert %{"text" => text, "runId" => run_id} = message
    assert run_id == context.answer_run["id"]
    assert text == question <> "\n" <> answer

    assert Enum.any?(
             World.codex_requests(context, "turn/start"),
             &match?(%{"input" => [%{"text" => ^text} | _]}, &1)
           )

    context
  end

  # --- a message whose run never started -----------------------------------------------

  # The fake Codex holds turn/start (FAKE_CODEX_HOLD_TURN_START) and the provider
  # process dies with the MC before it starts the turn. The dispatch blocks until Codex
  # starts it, so it is sent apart, as a second client would. A live MC records the run
  # failed when only its provider dies; the MC stopping records nothing, so what the
  # stream held before the provider died is put back.
  step "the user sent {string} in {string} and the MC stopped before its provider started the run",
       %{args: [text, thread]} = context do
    context = idle_turn(context, thread)
    Process.exit(context.runtime, :kill)
    assert_receive {:DOWN, _, :process, _, :killed}
    World.put_os_env("FAKE_CODEX_GATE", HalC2.Test.Mc.tmp_dir(context.mc, "gate"))
    World.put_os_env("FAKE_CODEX_HOLD_TURN_START", "1")
    starts = Enum.count(World.codex_methods(context), &(&1 == "turn/start"))
    command = World.message_command(context, thread, text)
    Task.start(fn -> HalC2.Orchestration.dispatch(command) end)

    # Its provider is asked to start it: Codex holds the turn unstarted.
    await_turn_start(context, starts + 1, System.monotonic_time(:millisecond) + 5_000)

    assert %{"status" => "starting", "startedAt" => nil} = run = run_for(context, thread, text)
    before = World.state(context, thread).entities
    context = kill_provider(context, thread)
    World.put_os_env("FAKE_CODEX_HOLD_TURN_START", nil)
    World.await_run(context, thread, &(&1["id"] == run["id"] and &1["status"] == "failed"))
    World.await_row(World.thread_id(context, thread), &(&1["activeRunId"] == nil))
    after_kill = World.state(context, thread).entities

    for {kind, id} <- [
          {"run", run["id"]},
          {"run-attempt", run["activeAttemptId"]},
          {"turn-item", "turn-item:user:#{run["userMessageId"]}"},
          {"thread", World.thread_id(context, thread)}
        ],
        was = before[kind][id],
        was != after_kill[kind][id] do
      cleared = Map.new(Map.keys(after_kill[kind][id] || %{}), &{&1, nil})
      World.put_entity(context, thread, kind, id, %{"s" => Map.merge(cleared, was)})
    end

    Map.put(context, :unsent, text)
  end

  step "{string} waits in the held queue as not yet sent, in the order it was sent",
       %{args: [text]} = context do
    run = run_for(context, context.thread, text)
    assert %{"status" => "queued", "queueHeld" => true, "queuePosition" => 0} = run
    state = World.state(context, context.thread)
    refute state.entities["turn-item"]["turn-item:user:#{run["userMessageId"]}"]
    assert World.row(context, context.thread)["activeRunId"] == nil

    # Held, so nothing starts it until the user resumes the queue.
    :ok = HalC2.Orchestration.start_next(World.thread_id(context, context.thread))
    assert %{"status" => "queued", "queueHeld" => true} = run_for(context, context.thread, text)
    context
  end

  step "the run for {string} starts and the agent answers it", %{args: [text]} = context do
    run = run_for(context, context.thread, text)

    World.await_run(
      context,
      context.thread,
      &(&1["id"] == run["id"] and &1["status"] == "completed")
    )

    state = World.state(context, context.thread)

    assert %{"status" => "completed"} =
             state.entities["turn-item"]["turn-item:user:#{run["userMessageId"]}"]

    assert Enum.any?(
             HalC2.StreamState.list(state, "message"),
             &(&1["role"] == "assistant" and &1["runId"] == run["id"])
           )

    context
  end

  # --- a stopped caller's delegated child ------------------------------------------------

  # Both turns wait on the fake Codex; the child's conversation can resume.
  step "thread {string} was mid-turn on a task that thread {string} delegated",
       %{args: [child, parent]} = context do
    context |> World.running_turn(parent) |> delegated_turn(child, parent)
  end

  # The Stop marks the task and its cancel never runs: the MC stops first, and the
  # child's provider process dies with it.
  step "the user stopped {string} just before the MC stopped", %{args: [parent]} = context do
    World.put_app_env(:delegation_hook, {__MODULE__, :die_before_cancel, [self()]})

    assert {:ok, _} =
             HalC2.Orchestration.dispatch(%{
               "type" => "run.interrupt",
               "commandId" => "cmd-stop-#{System.unique_integer([:positive])}",
               "threadId" => World.thread_id(context, parent),
               "stopDelegated" => true
             })

    task_id = context.task_id
    assert_receive {:stopping, ^task_id}, 5_000
    Application.delete_env(:hal_c2, :delegation_hook)

    context
    |> kill_provider(context.child)
    |> Map.merge(%{thread: context.child, cut_off: context.child_run["id"]})
  end

  step "the task is settled as cancelled", context do
    task =
      HalC2.StreamState.get(World.state(context, context.task_parent), "subagent")[
        context.task_id
      ]

    assert %{"status" => "cancelled"} = task
    context
  end

  # --- continuing after a restart ------------------------------------------------------

  step "project {string} continues threads after a server update", %{args: [project]} = context do
    continue_setting(context, project, true)
  end

  # --- a continuation that failed before its agent took it -------------------------------

  # "t1" works on a task of "parent", whose own turn is over. Its Codex conversation
  # cannot be resumed, for a reason Codex does not give, so its continuation is never
  # sent as a turn.
  step "the continuation of {string} failed before its provider accepted the prompt",
       %{args: [thread]} = context do
    context = context |> World.running_turn("parent") |> delegated_turn(thread, "parent")
    World.complete_codex_turn(context, "parent")
    World.await_latest_run(context, "parent", "completed")

    context
    |> kill_provider(thread)
    |> fail_continuation(fn _home -> World.put_env("FAKE_CODEX_RESUME_SILENT", "1") end)
  end

  step ~r/^the continuation of "(?<thread>[^"]+)" failed before its provider accepted the prompt, because (?<reason>.+)$/,
       %{args: [thread, reason]} = context do
    # With a code that rules nothing out, or JSON-RPC's invalid request.
    refuse = fn variable, text, code ->
      fn home ->
        World.put_env("FAKE_CODEX_REFUSE_CODE", "#{code}")
        World.put_env(variable, Path.join(home, "codex-refuse"))
        File.write!(Path.join(home, "codex-refuse"), text)
      end
    end

    {refusal, shown} =
      case reason do
        "the provider's usage limit was reached" ->
          {refuse.("FAKE_CODEX_REFUSE_START", "You've hit your usage limit.", -32_603),
           "You've hit your usage limit."}

        "the provider refused it for lack of permission" ->
          {refuse.(
             "FAKE_CODEX_REFUSE_OPEN",
             "invalid value for `sandbox_mode`: `DangerFullAccess` is not in the allowed set " <>
               "[ReadOnly] (set by /etc/codex/requirements.toml)",
             -32_603
           ), "Switch the thread to an access mode the policy allows."}

        "the provider found the request invalid" ->
          {refuse.("FAKE_CODEX_REFUSE_OPEN", "Invalid request: unknown variant `x`", -32_600),
           "Invalid request: unknown variant `x`"}

        "the user stopped " <> _ ->
          {fn _home -> World.put_env("FAKE_CODEX_RESUME_SILENT", "1") end,
           "The provider conversation could not be resumed."}
      end

    context = context |> continued_turn(thread) |> fail_continuation(refusal)

    context =
      if reason =~ "stopped" do
        assert context.first_try["failure"] =~ "HAL-C2 tries again in 1 minute."

        context
        |> World.command(%{
          "type" => "run.interrupt",
          "threadId" => World.thread_id(context, thread)
        })
        |> then(fn context ->
          assert {:ok, _} = context.reply
          Map.delete(context, :reply)
        end)
      else
        context
      end

    Map.put(context, :shown, shown)
  end

  # Each wait is swept a moment before it is over, when it is, and long after the last.
  step "a minute passes, and if that fails too another three minutes", context do
    ended = &HalC2.Projection.JS.epoch_ms(&1["completedAt"])

    {tries, last} =
      Enum.map_reduce([60_000, 180_000], context.first_try, fn wait, failed ->
        early = sweep_retries(context, ended.(failed) + wait - 1)
        task = task_told(context)
        sent = sweep_retries(context, ended.(failed) + wait)
        again = if sent, do: failed_run(context, context.thread, failed["ordinal"] + 1)
        {%{early: early, sent: sent, task: task, shown: failed["failure"]}, again || failed}
      end)

    late = sweep_retries(context, ended.(last) + 24 * 60 * 60 * 1_000)
    Map.merge(context, %{tries: tries, last_try: last, late: late})
  end

  step "{string} is continued again, at most twice", %{args: [thread]} = context do
    assert [%{early: false, sent: true}, %{early: false, sent: true}] = context.tries
    refute context.late

    # Each is the continuation again, word for word, and Codex was asked none of them.
    assert [_, _, _] = asked = continuations(context, thread)
    assert [@continuation <> _] = asked |> Enum.map(& &1["text"]) |> Enum.uniq()
    assert continuations_sent(context) == []

    assert Enum.map(context.tries, &(&1.shown |> String.split("HAL-C2 ") |> List.last())) ==
             ["tries again in 1 minute.", "tries again in 3 minutes."]

    refute context.last_try["failure"] =~ "tries again"
    context
  end

  step "a delegated task {string} works on stays open until the last try's outcome",
       %{args: [_thread]} = context do
    assert Enum.map(context.tries, & &1.task) == ["running", "running"]

    World.await_state(
      context,
      context.task_parent,
      &(HalC2.StreamState.get(&1, "subagent")[context.task_id]["status"] == "failed")
    )

    # Its caller is told once, of the end.
    World.await_state(context, context.task_parent, &(task_results(&1, context) != []))
    :ok = HalC2.Orchestration.Effects.drain(World.thread_id(context, context.task_parent))
    assert [_] = context |> World.state(context.task_parent) |> task_results(context)
    context
  end

  step "{string} is not continued again", %{args: [thread]} = context do
    ended = HalC2.Projection.JS.epoch_ms(context.first_try["completedAt"])
    for wait <- [60_000, 240_000, 86_400_000], do: refute(sweep_retries(context, ended + wait))
    assert [_] = continuations(context, thread)
    assert World.latest_run(context, thread)["id"] == context.first_try["id"]
    context
  end

  # In the sidebar and the timeline, with no word of another try.
  step "the failure shows in {string}", %{args: [thread]} = context do
    :ok = HalC2.Streams.flush_shell(World.thread_id(context, thread))
    row = World.row(context, thread)
    assert %{"status" => "failed", "lastError" => error} = row
    assert error =~ context.shown
    refute error =~ "tries again"

    assert [%{"failure" => %{"message" => ^error}}] =
             for(
               %{"type" => "error"} = item <- World.entities(context, thread, "turn-item"),
               item["runId"] == context.first_try["id"],
               do: item
             )

    context
  end

  step "the project does not continue threads after an update", context do
    continue_setting(context, "demo", false)
  end

  step "a newer message was sent to {string} after that run", %{args: [thread]} = context do
    World.queue_message(context, thread, "Newer")
  end

  step "the run was waiting on the user rather than running", context do
    World.put_entity(context, context.thread, "run", context.running, %{
      "s" => %{"status" => "waiting"}
    })
  end

  step "the provider conversation has no native thread to resume", context do
    [provider_thread] = World.entities(context, context.thread, "provider-thread")

    World.put_entity(context, context.thread, "provider-thread", provider_thread["id"], %{
      "s" => %{"nativeThreadRef" => nil}
    })
  end

  step "{string} receives {string} from the server on the same model",
       %{args: [thread, text]} = context do
    message =
      Enum.find(
        World.entities(context, thread, "message"),
        &String.starts_with?(&1["text"] || "", text)
      ) ||
        flunk("no #{inspect(text)} in #{thread}")

    assert %{"role" => "user", "createdBy" => "agent", "creationSource" => "server"} = message
    runs = World.state(context, thread).entities["run"]
    assert runs[message["runId"]]["modelSelection"] == runs[context.cut_off]["modelSelection"]
    Map.put(context, :continuation, message["runId"])
  end

  step "it starts immediately", context do
    run_id = context.continuation

    state =
      World.await_state(context, context.thread, fn state ->
        state.entities["run"][run_id]["status"] in @started
      end)

    assert state.entities["run"][run_id]["queuePosition"] == nil

    # "starting" is decided before the provider is asked; running is its answer.
    World.await_state(
      context,
      context.thread,
      &(&1.entities["run"][run_id]["status"] in ~w(running waiting completed))
    )

    assert Enum.any?(
             World.codex_requests(context, "turn/start"),
             &match?(%{"input" => [%{"text" => @continuation <> _} | _]}, &1)
           )

    context
  end

  step "no continuation message is sent to {string}", %{args: [thread]} = context do
    refute Enum.any?(
             World.entities(context, thread, "message"),
             &String.starts_with?(&1["text"] || "", @continuation)
           )

    # A turn that had ended was cut off by nothing; what went on in the background
    # was not ended either, so nothing asks the agent to start it again.
    if context[:cut_off] do
      assert World.state(context, thread).entities["run"][context.cut_off]["status"] ==
               "interrupted"
    else
      refute Enum.any?(
               World.entities(context, thread, "message"),
               &(&1["creationSource"] == "server" and &1["role"] == "user")
             )
    end

    context
  end

  # The stop reached Codex, which acknowledged it and went on; the MC died before the turn
  # ended, so only the stop's request item records that the user wanted it stopped.
  step ~r/^the user had asked to stop the running turn of "(?<thread>[^"]+)"(?<queue>, with a message queued behind it)?$/,
       %{args: [thread | queue]} = context do
    File.write!(Path.join(context.mc.home, "ignore-interrupt"), "")
    context = World.running_turn(context, thread)

    World.await_state(context, thread, fn state ->
      Enum.any?(
        Map.values(state.entities["provider-thread"] || %{}),
        &is_map(&1["nativeThreadRef"])
      )
    end)

    context =
      if List.first(queue) in [nil, ""],
        do: context,
        else: World.queue_message(context, thread, "Next")

    {reply, context} =
      World.dispatch(context, %{
        "type" => "run.interrupt",
        "commandId" => "command:stop-#{thread}",
        "threadId" => World.thread_id(context, thread)
      })

    assert {:ok, _} = reply
    stop = "turn-item:run:#{context.running}:signal:interrupt-request"
    World.await_state(context, thread, &(&1.entities["turn-item"][stop] != nil))
    assert World.state(context, thread).entities["run"][context.running]["status"] == "running"
    File.rm!(Path.join(context.mc.home, "ignore-interrupt"))
    context |> kill_provider(thread) |> Map.put(:cut_off, context.running)
  end

  # `continue/0` has run by the time the MC is back; whatever it enqueued has run after a drain.
  step "no continuation is asked of {string}", %{args: [thread]} = context do
    :ok = HalC2.Orchestration.Effects.drain(World.thread_id(context, thread))
    message = "message:restart-continuation:#{context.cut_off}"
    assert World.state(context, thread).entities["message"][message] == nil

    assert World.state(context, thread).entities["run"][context.cut_off]["status"] ==
             "interrupted"

    context
  end

  step "the message queued on {string} is held for the user", %{args: [thread]} = context do
    [queued] = context.queued
    run = World.state(context, thread).entities["run"][queued]
    assert %{"status" => "queued", "queueHeld" => true} = run
    assert World.runs(context, thread) |> Enum.filter(&(&1["status"] == "running")) == []
    context
  end

  # The restart asked to continue the cut-off turn, and its effect waits in the thread's
  # lane, recorded but not run.
  step "the continuation of {string} was recorded but not yet delivered",
       %{args: [thread]} = context do
    context = World.running_turn(context, thread)

    World.await_state(context, thread, fn state ->
      Enum.any?(
        Map.values(state.entities["provider-thread"] || %{}),
        &is_map(&1["nativeThreadRef"])
      )
    end)

    context = context |> kill_provider(thread) |> Map.put(:cut_off, context.running)
    id = World.thread_id(context, thread)
    World.put_app_env(:effects_hook, {__MODULE__, :hold_continuation, [self(), id]})
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    assert_receive {:continuation_held, ^id, lane}, 5_000
    Map.put(context, :held_continuation, lane)
  end

  step "{string} is archived before it is delivered", %{args: [thread]} = context do
    context =
      World.patch_thread(context, thread, %{"archivedAt" => World.iso_from_now(0)})

    Application.delete_env(:hal_c2, :effects_hook)
    send(context.held_continuation, :release_continuation)
    :ok = HalC2.Orchestration.Effects.drain(World.thread_id(context, thread))
    context
  end

  # The effect a restart enqueues to continue a thread waits in its lane until released.
  step "the continuation a restart asks of the subagent waits to be sent", context do
    child = World.thread_id(context, "subagent")
    World.put_app_env(:effects_hook, {__MODULE__, :hold_continuation, [self(), child]})
    context
  end

  # The checks that settle a quiet child's task: the boot's, after `continue/0`, and the
  # periodic one.
  step "the task is {string} however often it is checked while the continuation waits",
       %{args: [status]} = context do
    child = World.thread_id(context, "subagent")
    assert_receive {:continuation_held, ^child, lane}, 5_000

    assert HalC2.Orchestration.Delegation.reconcile(
             World.thread_id(context, context.task_parent),
             false
           ) == 0

    :ok = HalC2.Orchestration.Delegation.settle_if_quiet(child)

    task =
      HalC2.StreamState.get(World.state(context, context.task_parent), "subagent")[
        context.task_id
      ]

    assert task["status"] == status
    Map.put(context, :held_lane, lane)
  end

  step "the continuation is sent", context do
    Application.delete_env(:hal_c2, :effects_hook)
    send(context.held_lane, :release_continuation)
    context
  end

  # --- provider processes an MC that died left running ------------------------------------

  # A stand-in provider whose `sleep` is a command it left in the background; it holds
  # stdout too, so end of file means both are gone. The MC "dies" by its record naming
  # an MC that is gone, as one from a VM that was killed does; the program itself keeps
  # running, owned by this test.
  step "a provider process with a command in the background was running when the MC died",
       context do
    {:ok, sub} =
      HalC2.Subprocess.start(["sh", "-c", ~s(sleep 60 & while read l; do echo "$l"; done)])

    mc_died(sub)
    Map.put(context, :orphan, sub)
  end

  # An agent the killed MC started, with a command it runs in the background, and a
  # terminal the user started outside any MC running the same kind of command. Each
  # answers with the pid of its command; the user's is killed by that pid at the end.
  step "an MC was killed while its agents were still running", context do
    {:ok, sub} =
      HalC2.Subprocess.start([
        "sh",
        "-c",
        ~s(sleep 60 & echo $!; while read l; do echo "$l"; done)
      ])

    assert_receive {:subprocess_lines, reader, [line]} when reader == sub.reader, 5_000
    mc_died(sub)

    {pid, 0} =
      System.cmd("sh", ["-c", "setsid sleep 60 </dev/null >/dev/null 2>&1 & echo $!"])

    terminal = pid |> String.trim() |> String.to_integer()

    ExUnit.Callbacks.on_exit(fn ->
      unless HalC2.Subprocess.Orphans.gone?(terminal),
        do: System.cmd("kill", ["-9", "#{terminal}"])
    end)

    Map.merge(context, %{orphan: sub, left_command: String.to_integer(line), terminal: terminal})
  end

  step "a new MC on the same files launches its first agent", context do
    mc = Mc.restart(context.mc)
    assert {:ok, agent} = HalC2.Subprocess.start(["sh", "-c", "while read l; do echo $l; done"])
    %{context | mc: mc, clients: %{}} |> Map.put(:agent, agent)
  end

  step "the agents the killed MC left are stopped first", context do
    exit_ref = context.orphan.proc.exit_ref
    assert_receive {^exit_ref, {:ok, 137}}, 5_000
    assert HalC2.Subprocess.Orphans.gone?(context.left_command)
    # The new MC's agent runs.
    :ok = HalC2.Subprocess.write_line(context.agent, "up")
    reader = context.agent.reader
    assert_receive {:subprocess_lines, ^reader, ["up"]}, 5_000
    HalC2.Subprocess.stop(context.agent)
    context
  end

  step "terminals the user started are left alone", context do
    refute HalC2.Subprocess.Orphans.gone?(context.terminal)
    context
  end

  # The command leaves the provider's process group (hal-c2/hal-c2#387); the provider
  # answers with its pid.
  step "a provider process with a command in a session of its own was running when the MC died",
       context do
    {:ok, sub} =
      HalC2.Subprocess.start([
        "sh",
        "-c",
        ~s(setsid sleep 60 & echo $!; while read l; do echo "$l"; done)
      ])

    assert_receive {:subprocess_lines, reader, [line]} when reader == sub.reader, 5_000
    mc_died(sub)
    context |> Map.put(:orphan, sub) |> Map.put(:left_command, String.to_integer(line))
  end

  # The provider stops on the MC's death, as on a closed stdin, and answers with the
  # pid of the command it leaves running in its group.
  step "a provider process had exited leaving a command in its group when the MC died",
       context do
    {:ok, sub} =
      HalC2.Subprocess.start(["sh", "-c", ~s(sleep 60 & while read l; do echo $!; exit 0; done)])

    pid = HalC2.Subprocess.os_pid(sub)
    mc_died(sub)
    :ok = HalC2.Subprocess.write_line(sub, "stop")
    assert_receive {:subprocess_lines, reader, [line]} when reader == sub.reader, 5_000
    await_exit(pid)
    Map.put(context, :left_command, String.to_integer(line))
  end

  # Only this service restarts, into a file where the state dir goes (the dir set aside
  # beside it), so the rest of the MC keeps a state dir it read at its own start.
  step "the MC restarted unable to make the directory of its program records", context do
    :ok = ExUnit.Callbacks.stop_supervised(HalC2.Subprocess.Orphans)
    state = Path.dirname(HalC2.Subprocess.Orphans.dir())
    File.rename!(state, state <> ".aside")
    File.write!(state, "")
    ExUnit.Callbacks.start_supervised!(HalC2.Subprocess.Orphans)
    context
  end

  step "a program start is refused", context do
    assert {:error, {:untracked, :no_records_dir}} =
             HalC2.Subprocess.start(["sh", "-c", "exit 0"])

    context
  end

  step "the directory of program records can be made again", context do
    state = Path.dirname(HalC2.Subprocess.Orphans.dir())
    File.rm!(state)
    File.rename!(state <> ".aside", state)
    context
  end

  step "a program starts", context do
    assert {:ok, sub} = HalC2.Subprocess.start(["sh", "-c", "exit 0"])
    HalC2.Subprocess.stop(sub)
    context
  end

  defp mc_died(sub) do
    pid = HalC2.Subprocess.os_pid(sub)
    dir = HalC2.Subprocess.Orphans.dir()

    [path] =
      for name <- File.ls!(dir),
          path = Path.join(dir, name),
          match?(%{"pid" => ^pid}, JSON.decode!(File.read!(path))),
          do: path

    record = JSON.decode!(File.read!(path))
    gone = Map.put(record["mc"], "started", "an earlier boot")
    File.write!(path, JSON.encode!(%{record | "mc" => gone}))
  end

  # Nothing tells this test an outside process exited; the bound is how long a failure waits.
  defp await_exit(pid, tries \\ 500) do
    cond do
      HalC2.Subprocess.Orphans.gone?(pid) ->
        :ok

      tries == 0 ->
        flunk("#{pid} did not exit")

      true ->
        Process.sleep(10)
        await_exit(pid, tries - 1)
    end
  end

  step "the provider process and its background command have been killed", context do
    with %{orphan: sub} <- context do
      exit_ref = sub.proc.exit_ref
      # Killed by SIGKILL.
      assert_receive {^exit_ref, {:ok, 137}}, 5_000
    end

    with %{left_command: command} <- context,
         do: assert(HalC2.Subprocess.Orphans.gone?(command))

    context
  end

  # --- a runtime crashing mid-turn ---------------------------------------------------------

  # A call no runtime handles crashes it, as a bug in any of its callbacks would.
  step "the runtime running the turn of {string} crashes", %{args: [thread]} = context do
    pid = runtime(context, thread)
    ref = Process.monitor(pid)
    catch_exit(GenServer.call(pid, :crash))
    assert_receive {:DOWN, ^ref, :process, _, {:function_clause, _}}
    context
  end

  # --- the effects worker crashing as it starts a turn -------------------------------------

  step "a provider is working on a turn of {string}", %{args: [thread]} = context do
    context = World.running_turn(context, thread)
    Map.put(context, :kept_running, context.running)
  end

  step "a turn of {string} is starting, with a queued message {string}",
       %{args: [thread, text]} = context do
    id = World.thread_id(context, thread)
    World.put_app_env(:effects_hook, {__MODULE__, :hold_start, [self(), id]})

    # Each by a process of its own: the first waits for the start.
    for text <- ["Hello", text] do
      spawn(fn ->
        HalC2.Orchestration.dispatch(%{
          "type" => "message.dispatch",
          "commandId" => "command:#{text}",
          "threadId" => id,
          "messageId" => "message:#{text}",
          "text" => text,
          "attachments" => [],
          "dispatchMode" => %{"type" => "queue_after_active"}
        })
      end)

      World.await_state(context, thread, fn state ->
        state
        |> HalC2.StreamState.list("run")
        |> Enum.any?(&(&1["userMessageId"] == "message:#{text}"))
      end)
    end

    assert_receive {:start_held, ^id, run}, 5_000
    assert [%{"id" => ^run, "status" => "starting"}, _] = World.runs(context, thread)
    Map.merge(context, %{thread: thread, running: run})
  end

  step "the part of the MC that starts turns crashes and is started again", context do
    Application.delete_env(:hal_c2, :effects_hook)
    worker = Process.whereis(HalC2.Orchestration.Effects)
    ref = Process.monitor(worker)
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}
    context
  end

  step "the turn of {string} fails, saying to send the message again",
       %{args: [thread]} = context do
    run =
      World.await_run(
        context,
        thread,
        &(&1["id"] == context.running and &1["status"] == "failed")
      )

    assert run["failure"] =~
             "its start was lost before the provider got it. Send the message again."

    context
  end

  step "the provider is still working on the turn of {string}", %{args: [thread]} = context do
    assert [%{"id" => run, "status" => "running"}] = World.runs(context, thread)
    assert run == context.kept_running
    assert HalC2.Orchestration.TurnWatch.driven?(run)
    context
  end

  # As a thread's deletion stops it, but with its turn still running.
  step "the runtime running the turn of {string} stops without ending it",
       %{args: [thread]} = context do
    :ok = GenServer.stop(runtime(context, thread), :shutdown)
    assert World.state(context, thread).entities["run"][context.running]["status"] == "running"
    context
  end

  step "the user stops {string}", %{args: [thread]} = context do
    {reply, context} =
      World.dispatch(context, %{
        "type" => "run.interrupt",
        "commandId" => "command:stop-#{thread}",
        "threadId" => World.thread_id(context, thread),
        "stopDelegated" => true
      })

    assert {:ok, _} = reply
    context
  end

  # The stop a client sends naming the run it saw, as a restart does.
  step "a client stops run {int} of {string}", %{args: [ordinal, thread]} = context do
    %{"id" => run_id} = Enum.find(World.runs(context, thread), &(&1["ordinal"] == ordinal))

    {reply, context} =
      World.dispatch(context, %{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, thread),
        "runId" => run_id
      })

    Map.put(context, :reply, reply)
  end

  step "{string} ran its latest turn on Claude", %{args: [thread]} = context do
    claude = %{"modelSelection" => %{"instanceId" => "claudeAgent", "model" => "sonnet"}}
    context = World.dispatch_message(context, thread, "Hi", claude)
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_run(context, thread, &(&1["ordinal"] == 3 and &1["status"] == "completed"))
    context
  end

  step "{string} is running its latest turn on Claude", %{args: [thread]} = context do
    claude = %{"modelSelection" => %{"instanceId" => "claudeAgent", "model" => "sonnet"}}
    context = World.dispatch_message(context, thread, "wait for me", claude)
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_run(context, thread, &(&1["ordinal"] == 3 and &1["status"] == "running"))
    context
  end

  step "run {int} of {string} is interrupted", %{args: [ordinal, thread]} = context do
    World.await_run(
      context,
      thread,
      &(&1["ordinal"] == ordinal and &1["status"] == "interrupted")
    )

    context
  end

  step "the stop is refused", context do
    assert {:error, _, _} = context.reply
    # The server a refused stop named still runs (`preview/surfaces.feature`).
    if server = context[:server], do: assert(HalC2.Test.FakeServer.received(server) == [])
    context
  end

  step "the run of {string} is interrupted", %{args: [thread]} = context do
    World.await_run(
      context,
      thread,
      &(&1["id"] == context.running and &1["status"] == "interrupted")
    )

    context
  end

  step "the run of {string} fails saying the session ended unexpectedly",
       %{args: [thread]} = context do
    World.await_run(context, thread, &(&1["id"] == context.running and &1["status"] == "failed"))

    assert Enum.any?(
             World.entities(context, thread, "provider-session"),
             &(&1["lastError"] =~ "session ended unexpectedly")
           )

    context
  end

  # --- idle sessions ---------------------------------------------------------------------

  step ~r/^thread "(?<thread>[^"]+)" has a live provider process and no activity for (?<n>\d+) (?<unit>minutes|hours)$/,
       %{args: [thread, n, unit]} = context do
    minutes = String.to_integer(n) * if(unit == "hours", do: 60, else: 1)
    context |> idle_turn(thread) |> backdate(thread, minutes)
  end

  step "thread {string} has background tasks running and no activity for 1 hour",
       %{args: [thread]} = context do
    context = idle_turn(context, thread)
    [provider_thread] = World.entities(context, thread, "provider-thread")

    context
    |> World.put_entity(thread, "provider-thread", provider_thread["id"], %{
      "s" => %{
        "pendingBackgroundTasks" => [
          %{"taskId" => "task-1", "taskType" => "local_bash", "description" => "Watch the build"}
        ]
      }
    })
    |> backdate(thread, 60)
    |> tap(
      &World.await_row(World.thread_id(&1, thread), fn row ->
        row["runningBackgroundTasks"] != []
      end)
    )
  end

  # The fake Claude starts both on "in the background" (`test/support/fake_claude.py`);
  # what it reports after the turn is sent to the thread's runtime as if it came from
  # the CLI.
  step "thread {string} left a Claude subagent and a command running in the background",
       %{args: [thread]} = context do
    background_turn(context, thread)
  end

  step "thread {string} left a Claude workflow running in the background",
       %{args: [thread]} = context do
    context |> background_turn(thread, "start a workflow", 1) |> Map.put(:thread, thread)
  end

  # Its reports so far; the last one comes once the four hours have passed.
  step "the workflow reports progress at least once every hour", context do
    Map.put(context, :workflow_reports, true)
  end

  step "four hours have passed since the turn ended", context do
    context = context |> backdate(context.thread, 4 * 60) |> backdate_subagents(4 * 60)

    if context[:workflow_reports] do
      workflow_reports(context, "Reviewed 40 of 60 modules")
      # That was up to an hour ago.
      backdate_subagents(context, 59)
    else
      context
    end
  end

  step "the workflow has reported nothing for four hours", context do
    workflow_reports(context, "Reviewed 2 of 60 modules")
    context |> backdate(context.thread, 5 * 60) |> backdate_subagents(4 * 60)
  end

  step "{string} lists the workflow as background work", %{args: [thread]} = context do
    assert [%{"taskType" => "subagent", "description" => "Review every module"}] =
             World.row(context, thread)["runningBackgroundTasks"]

    context
  end

  step "thread {string} had a Claude subagent and a command running in the background when the MC stopped",
       %{args: [thread]} = context do
    context = background_turn(context, thread)
    # Killed outright, as the MC's stop leaves no time to end the work.
    Process.exit(context.runtime, :kill)
    assert_receive {:DOWN, _, :process, _, :killed}
    assert length(World.row(context, thread)["runningBackgroundTasks"]) == 2
    context
  end

  step "thread {string} finished a Claude turn", %{args: [thread]} = context do
    context = context |> World.providers() |> World.named_thread(thread)
    claude = %{"modelSelection" => %{"instanceId" => "claudeAgent", "model" => "sonnet"}}
    context = World.dispatch_message(context, thread, "Hi", claude)
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_run(context, thread, &(&1["status"] == "completed"))
    pid = runtime(context, thread)
    Process.monitor(pid)
    Map.put(context, :runtime, pid)
  end

  # The turn a task notification wakes Claude for, which the MC did not run.
  step "Claude launches a subagent in the background between turns", context do
    claude_says(context, context.thread, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-wake",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "agent-wake",
            "name" => "Agent",
            "input" => %{"description" => "Check the tests", "run_in_background" => true}
          }
        ]
      }
    })

    claude_says(context, context.thread, %{
      "type" => "system",
      "subtype" => "task_started",
      "task_id" => "task-wake",
      "tool_use_id" => "agent-wake",
      "description" => "Check the tests",
      "task_type" => "local_agent",
      "is_backgrounded" => true
    })

    # The launch was a turn of Claude's own; it ends with its result.
    claude_says(context, context.thread, %{"type" => "result", "subtype" => "success"})
    await_background(context)
  end

  # A subagent resumed through SendMessage, or one started before the MC recorded them.
  step "Claude reports progress on a subagent it resumed between turns", context do
    claude_says(context, context.thread, %{
      "type" => "system",
      "subtype" => "task_progress",
      "task_id" => "task-wake",
      "tool_use_id" => "agent-wake",
      "description" => "Check the tests",
      "summary" => "Running mix test"
    })

    await_background(context)
  end

  step "{string} lists the subagent {string} as background work",
       %{args: [thread, title]} = context do
    assert [%{"taskType" => "subagent", "description" => ^title}] =
             World.row(context, thread)["runningBackgroundTasks"]

    context
  end

  step "Claude reports that subagent completed", context do
    claude_says(
      context,
      context.thread,
      notification("task-wake", "agent-wake", "completed", "All green")
    )

    context
  end

  step "{string} has had no activity for {int} minutes", %{args: [thread, minutes]} = context do
    backdate(context, thread, minutes)
  end

  step "{string} lists the subagent and the command as background work",
       %{args: [thread]} = context do
    assert [
             %{
               "taskId" => "agent-2",
               "taskType" => "subagent",
               "description" => "Survey the repo"
             },
             %{
               "taskId" => "bash-2",
               "taskType" => "command_execution",
               "description" => "npm run build"
             }
           ] = Enum.sort_by(World.row(context, thread)["runningBackgroundTasks"], & &1["taskId"])

    context
  end

  step "{string} lists no background work", %{args: [thread]} = context do
    World.await_row(World.thread_id(context, thread), &(&1["runningBackgroundTasks"] == []))
    context
  end

  step ~r/^Claude reports the subagent completed with "(?<summary>[^"]+)" and the command stopped$/,
       %{args: [summary]} = context do
    claude_says(
      context,
      context.thread,
      notification("task-agent-2", "agent-2", "completed", summary)
    )

    claude_says(
      context,
      context.thread,
      notification("task-bash-2", "bash-2", "stopped", "Stopped")
    )

    World.await_row(
      World.thread_id(context, context.thread),
      &(&1["runningBackgroundTasks"] == [])
    )

    context
  end

  step "the subagent of {string} is completed with {string}",
       %{args: [thread, summary]} = context do
    assert [%{"status" => "completed", "result" => ^summary, "origin" => "provider_native"}] =
             World.entities(context, thread, "subagent")

    context
  end

  step "the user rewinds {string} to its first run", %{args: [thread]} = context do
    id = World.thread_id(context, thread)
    scope = HalC2.Checkpoint.scope_id(id)

    {reply, context} =
      World.dispatch(context, %{
        "type" => "checkpoint.rollback",
        "threadId" => id,
        "scopeId" => scope,
        "checkpointId" => HalC2.Checkpoint.checkpoint_id(scope, 1),
        "restoreFiles" => false
      })

    assert {:ok, _} = reply
    context
  end

  step "the subagent and the command of {string} are interrupted", %{args: [thread]} = context do
    ended_background(context, thread, "interrupted")
  end

  # Claude reports a task a stop ended as cancelled; a command has no such report.
  step ~r/^the subagent of "(?<thread>[^"]+)" is (?<status>cancelled|interrupted) and its command interrupted$/,
       %{args: [thread, status]} = context do
    ended_background(context, thread, status)
  end

  defp ended_background(context, thread, subagent) do
    World.await_state(context, thread, fn state ->
      items = Map.values(state.entities["turn-item"] || %{})

      Enum.map(Map.values(state.entities["subagent"] || %{}), & &1["status"]) == [subagent] and
        Enum.sort_by(
          for(
            item <- items,
            item["type"] in ["subagent", "command_execution"],
            item["nativeItemRef"]["nativeId"] in ["agent-2", "bash-2"],
            do: {item["type"], item["status"]}
          ),
          &elem(&1, 0)
        ) == [{"command_execution", "interrupted"}, {"subagent", subagent}]
    end)

    context
  end

  # The fake Codex leaves "npm run dev" (cmd-bg, process 4275) running on "in the
  # background" (`test/support/fake_codex.py`); its exit is sent to the thread's runtime
  # as if the app-server reported it.
  step "thread {string} left a Codex command running in the background",
       %{args: [thread]} = context do
    codex_command_left(context, thread)
  end

  @doc "The step above, for the auto-settle steps, which stop the command after a switch."
  def codex_command_left(context, thread) do
    context = idle_turn(context, thread)
    context = World.dispatch_message(context, thread, "Start the dev server in the background")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_run(context, thread, &(&1["ordinal"] == 2 and &1["status"] == "completed"))
    await_background(context)
  end

  # Upstream #29036. The fake Codex's "npm run dev" (cmd-bg) is still running when the
  # session goes, as it does when a worktree handoff releases it (`HalC2.ThreadMove`).
  step "a thread has an in-flight tool call when its provider session is released, such as during a worktree handoff",
       context do
    context = context |> World.providers() |> codex_command_left("t1")
    assert :ok = HalC2.Orchestration.release_session(World.thread_id(context, "t1"))
    context
  end

  step "the thread continues with a subsequent turn", context do
    context = World.dispatch_message(context, "t1", "Hi again")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_run(context, "t1", &(&1["ordinal"] == 3 and &1["status"] == "completed"))
    Map.delete(context, :reply)
  end

  step "the cut-off tool call is closed out cleanly", context do
    assert %{"status" => "interrupted", "completedAt" => completed} =
             World.state(context, "t1").entities["turn-item"]["turn-item:codex:cmd-bg"]

    assert is_binary(completed)
    context
  end

  # The notice reads the row's background tasks (`thread_notice.rs`).
  step "the thread does not stay stuck showing \"Waiting on background task\"", context do
    World.await_row(
      World.thread_id(context, "t1"),
      &((&1["pendingBackgroundTasks"] || []) == [] and
          (&1["runningBackgroundTasks"] || []) == [] and &1["status"] == "completed")
    )

    context
  end

  step "thread {string} has a Codex turn running a command in a terminal",
       %{args: [thread]} = context do
    context =
      context |> World.providers() |> World.named_thread(thread) |> Map.put(:thread, thread)

    context =
      World.dispatch_message(context, thread, "Start the dev server in the background and wait")

    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"

    World.await_state(context, thread, fn state ->
      Enum.any?(
        Map.values(state.entities["turn-item"] || %{}),
        &(&1["type"] == "command_execution")
      )
    end)

    context
  end

  step "{string} lists the command {string} as background work",
       %{args: [thread, command]} = context do
    # The row follows the stream a moment after the run's end.
    World.await_row(
      World.thread_id(context, thread),
      &match?(
        [%{"taskType" => "command_execution", "description" => ^command}],
        &1["runningBackgroundTasks"]
      )
    )

    context
  end

  step "Codex reports the command exited with {string}", %{args: [output]} = context do
    World.codex_notify(context, context.thread, "item/completed", %{
      "threadId" => "native-thread-1",
      "turnId" => "native-turn-2",
      "item" => %{
        "type" => "commandExecution",
        "id" => "cmd-bg",
        "command" => "npm run dev",
        "status" => "completed",
        "aggregatedOutput" => output,
        "exitCode" => 0
      }
    })

    World.await_row(
      World.thread_id(context, context.thread),
      &(&1["runningBackgroundTasks"] == [])
    )

    # The exit wakes the thread with a turn of its own; steps go on once it has run.
    World.await_run(
      context,
      context.thread,
      &(&1["ordinal"] == 3 and &1["status"] == "completed")
    )

    World.await_row(World.thread_id(context, context.thread), &(&1["activeRunId"] == nil))
    context
  end

  step "{string} runs a turn telling Codex the background command finished",
       %{args: [thread]} = context do
    text = "Background command completed (exit 0): npm run dev\n\nOutput tail:\nbye"
    state = World.state(context, thread)

    # One new run, started by the MC for the agent, whose message Codex was sent.
    assert [%{"ordinal" => 1}, %{"ordinal" => 2}, %{"ordinal" => 3} = run] =
             Enum.sort_by(HalC2.StreamState.list(state, "run"), & &1["ordinal"])

    assert %{"status" => "completed", "providerInstanceId" => "codex"} = run

    assert %{
             "role" => "user",
             "text" => ^text,
             "createdBy" => "agent",
             "creationSource" => "provider"
           } = state.entities["message"][run["userMessageId"]]

    assert %{"threadId" => "native-thread-1", "input" => [%{"text" => ^text} | _]} =
             List.last(World.codex_requests(context, "turn/start"))

    # The command it reports is the one run 2 left behind, ended with its output.
    assert %{"status" => "completed", "output" => "bye", "runId" => left_by} =
             state.entities["turn-item"]["turn-item:codex:cmd-bg"]

    assert left_by != run["id"]
    context
  end

  step ~r/^thread "(?<thread>[^"]+)" left the Codex command "(?<command>[^"]+)" running in the background$/,
       %{args: [thread, command]} = context do
    context = idle_turn(context, thread)
    context = World.dispatch_message(context, thread, "Start the dev server in the background")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_run(context, thread, &(&1["ordinal"] == 2 and &1["status"] == "completed"))
    context = await_background(context)

    assert [%{"description" => ^command}] = World.row(context, thread)["runningBackgroundTasks"]
    context
  end

  step ~r/^Codex reports the command ended (?<ending>with exit code \d+|without an exit code)$/,
       %{args: [ending]} = context do
    item =
      case Regex.run(~r/\d+/, ending) do
        [code] -> %{"exitCode" => String.to_integer(code), "status" => "completed"}
        nil -> %{"status" => "failed"}
      end

    background_ends(context, Map.merge(%{"command" => "npm run dev"}, item))
  end

  step "the command ends after writing 5,000 characters of output", context do
    output = Enum.map_join(0..4_999, &Integer.to_string(rem(&1, 10)))
    command = "npm run dev -- " <> String.duplicate("--watch src ", 20)

    context
    |> background_ends(%{
      "command" => command,
      "status" => "completed",
      "exitCode" => 0,
      "aggregatedOutput" => output <> "\n"
    })
    |> Map.merge(%{output: output, long_command: command})
  end

  step "Codex reports the command ended twice", context do
    item = %{"command" => "npm run dev", "status" => "completed", "exitCode" => 0}
    context = background_ends(context, item)
    codex_item_completed(context, "cmd-bg", item)
    wakes_sent(context)
  end

  step ~r/^the wake of "(?<thread>[^"]+)" is marked (?<outcome>\w+) and reads "(?<summary>[^"]+)"$/,
       %{args: [thread, outcome, summary]} = context do
    assert %{
             "createdBy" => "agent",
             "notification" => %{
               "source" => %{"kind" => "background_command"},
               "outcome" => ^outcome,
               "summary" => ^summary,
               "detail" => "npm run dev"
             }
           } = wake_message(context, thread)

    context
  end

  step "its turn tells Codex {string}", %{args: [text]} = context do
    assert wake_message(context, context.thread)["text"] == text
    assert codex_told(context) == text
    context
  end

  step ~r/^Codex is told the command ended, followed by "Output tail:" and the last 1,000 characters$/,
       context do
    assert [_header, tail] = String.split(codex_told(context), "\n\nOutput tail:\n")
    assert tail == "..." <> String.slice(context.output, -1_000, 1_000)
    context
  end

  step ~r/^a command line longer than 200 characters is cut there and ends with "\.\.\."$/,
       context do
    assert [header, _tail] = String.split(codex_told(context), "\n\nOutput tail:\n")

    assert header ==
             "Background command completed (exit 0): " <>
               String.slice(context.long_command, 0, 200) <> "..."

    context
  end

  step "{string} runs one turn for it", %{args: [thread]} = context do
    assert [1, 2, 3] = World.runs(context, thread) |> Enum.map(& &1["ordinal"]) |> Enum.sort()
    context
  end

  # The fake Codex keeps a turn saying "wait" open, its command still running, until
  # the step ends it as the situation has it.
  step ~r/^thread "(?<thread>[^"]+)" has a Codex command (?<situation>still running inside its own turn|left running by .+)$/,
       %{args: [thread, situation]} = context do
    context =
      context |> World.providers() |> World.named_thread(thread) |> Map.put(:thread, thread)

    context =
      World.dispatch_message(context, thread, "Start the dev server in the background and wait")

    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    run = World.await_latest_run(context, thread, "running")

    World.await_state(
      context,
      thread,
      &match?(
        %{"status" => "running"},
        (&1.entities["turn-item"] || %{})["turn-item:codex:cmd-bg"]
      )
    )

    main = %{"threadId" => "native-thread-1", "turnId" => "native-turn-1"}
    ending = Map.put(main, "id", "cmd-bg")

    {context, ending} =
      case situation do
        # Its turn stays open, so its run stays the thread's active one.
        "still running inside its own turn" ->
          {Map.put(context, :open_run, run["id"]), ending}

        "left running by a turn the user stopped" ->
          {reply, context} =
            World.dispatch(context, %{
              "type" => "run.interrupt",
              "threadId" => World.thread_id(context, thread)
            })

          assert {:ok, _} = reply

          World.await_run(
            context,
            thread,
            &(&1["id"] == run["id"] and &1["status"] == "interrupted")
          )

          {context, ending}

        "left running by a turn that failed" ->
          World.codex_notify(context, thread, "turn/completed", %{
            "threadId" => "native-thread-1",
            "turn" => %{
              "id" => "native-turn-1",
              "status" => "failed",
              "error" => %{"message" => "boom"}
            }
          })

          World.await_run(context, thread, &(&1["id"] == run["id"] and &1["status"] == "failed"))
          {context, ending}

        "left running by a subagent" ->
          child = %{"threadId" => "native-child-1", "turnId" => "native-child-turn-1"}

          World.codex_notify(context, thread, "item/started", %{
            "threadId" => "native-thread-1",
            "turnId" => "native-turn-1",
            "item" => %{
              "type" => "collabAgentToolCall",
              "id" => "collab-1",
              "tool" => "spawnAgent",
              "prompt" => "Start the tests",
              "senderThreadId" => "native-thread-1",
              "receiverThreadIds" => ["native-child-1"],
              "status" => "inProgress",
              "agentsStates" => %{}
            }
          })

          World.codex_notify(
            context,
            thread,
            "item/started",
            Map.put(child, "item", %{
              "type" => "commandExecution",
              "id" => "cmd-sub",
              "command" => "mix test --listen",
              "processId" => "4276",
              "status" => "inProgress"
            })
          )

          # The parent's own command ends inside its turn, which then completes.
          codex_item_completed(
            context,
            "cmd-bg",
            %{"command" => "npm run dev", "status" => "completed", "exitCode" => 0},
            "native-turn-1"
          )

          World.codex_notify(context, thread, "turn/completed", %{
            "threadId" => "native-thread-1",
            "turn" => %{"id" => "native-turn-1", "status" => "completed"}
          })

          World.await_run(
            context,
            thread,
            &(&1["id"] == run["id"] and &1["status"] == "completed")
          )

          {context, Map.put(child, "id", "cmd-sub")}
      end

    context
    |> Map.put(:ending, ending)
    |> Map.put(:runs_before, length(World.runs(context, thread)))
  end

  # A shell merge's own (`threads/settle.feature`), or the one the scenario left running.
  step "the command ends", context do
    if context[:shell_commands],
      do: HalC2.Steps.Threads.end_commands(context),
      else: end_command(context)
  end

  defp end_command(context) do
    {id, ending} = Map.pop(context.ending, "id")

    World.codex_notify(
      context,
      context.thread,
      "item/completed",
      Map.put(ending, "item", %{
        "type" => "commandExecution",
        "id" => id,
        "status" => "completed",
        "exitCode" => 0,
        "aggregatedOutput" => "done\n"
      })
    )

    wakes_sent(context)
  end

  step ~r/^no turn starts in "(?<thread>[^"]+)"(?: for it)?$/, %{args: [thread]} = context do
    runs = World.runs(context, thread)

    assert length(runs) == context.runs_before,
           "runs: #{inspect(Enum.map(runs, & &1["ordinal"]))}"

    assert agent_wakes(context, thread) == []

    context
  end

  step "the provider process of {string} does not exit when it is asked to",
       %{args: [thread]} = context do
    context = World.providers(context)
    File.write!(Path.join(World.project(context, "demo").root, "will-not-exit"), "")
    context = idle_turn(context, thread)
    {_, runtime} = World.codex_runtime(context, thread)
    Map.put(context, :os_pid, HalC2.JsonRpc.Connection.os_pid(runtime.conn))
  end

  step "the session of {string} is released", %{args: [thread]} = context do
    started = System.monotonic_time(:millisecond)
    assert :ok = HalC2.Orchestration.release_session(World.thread_id(context, thread))
    Map.put(context, :released_in, System.monotonic_time(:millisecond) - started)
  end

  step "the session is recorded as stopped after at most 30 seconds", context do
    assert context.released_in <= 30_000

    assert [%{"status" => "stopped"}] =
             World.entities(context, context.thread, "provider-session")

    # Stopped, and so is its process, which only a kill could end.
    await_exit(context.os_pid)
    File.rm!(Path.join(World.project(context, "demo").root, "will-not-exit"))
    context
  end

  step "the user stops {string} and Codex still lists the command's terminal after being asked to end it",
       %{args: [thread]} = context do
    cwd = World.thread(context, thread)["worktreePath"] || World.project(context, "demo").root
    File.write!(Path.join(cwd, "terminal-stays"), "")

    {reply, context} =
      World.dispatch(context, %{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, thread)
      })

    Map.put(context, :reply, reply)
  end

  step "the stop fails saying the background terminal remained active after termination",
       context do
    assert {:error, message, _} = context.reply
    assert message == "Codex background terminal 4275 remained active after termination."

    # The command goes on, listed as it was.
    assert [%{"description" => "npm run dev"}] =
             World.row(context, context.thread)["runningBackgroundTasks"]

    assert %{"status" => "running"} =
             World.state(context, context.thread).entities["turn-item"]["turn-item:codex:cmd-bg"]

    context
  end

  # --- waking a thread for finished background work --------------------------------------

  # Claude's subagent and command (`background_turn/2`) go on while the thread's latest
  # turn runs on Codex, which keeps a turn saying "wait" open until it is ended.
  step "thread {string} has a running turn and work left running in the background",
       %{args: [thread]} = context do
    context = context |> background_turn(thread) |> Map.put(:thread, thread)
    codex = %{"modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}}
    context = World.dispatch_message(context, thread, "wait for it", codex)
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    run = World.await_run(context, thread, &(&1["ordinal"] == 3 and &1["status"] == "running"))
    Map.put(context, :running, run["id"])
  end

  step "thread {string} left work running in the background", %{args: [thread]} = context do
    context |> background_turn(thread) |> Map.put(:thread, thread)
  end

  step ~r/^thread "(?<thread>[^"]+)" left work running in the background and was then (?<state>archived|deleted)$/,
       %{args: [thread, state]} = context do
    context = context |> background_turn(thread) |> Map.put(:thread, thread)
    type = if state == "archived", do: "thread.archive", else: "thread.delete"

    {reply, context} =
      World.dispatch(context, %{"type" => type, "threadId" => World.thread_id(context, thread)})

    assert {:ok, _} = reply
    Map.put(context, :runs_before, length(World.runs(context, thread)))
  end

  step "the provider reports the background work finished", context do
    background_finishes(context)
  end

  step "the work finishes", context do
    # A thread whose deletion stopped its provider has nothing left to report.
    if Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, context.thread)) != [],
      do: background_finishes(context)

    :ok = HalC2.Orchestration.Wake.drain()
    context
  end

  step "the work finishes and the wake cannot be delivered at first", context do
    tries = :ets.new(:wake_tries, [:public, :ordered_set])
    Application.put_env(:hal_c2, :wake_hook, {__MODULE__, :refuse_first_wake, [tries]})
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :wake_hook) end)
    context = background_finishes(context)
    :ok = HalC2.Orchestration.Wake.drain()
    Map.put(context, :wake_tries, tries)
  end

  @doc false
  # The wake hook: refuses the first try, and records when each came.
  def refuse_first_wake(tries, _command) do
    :ets.insert(tries, {System.unique_integer([:monotonic]), System.monotonic_time(:millisecond)})
    if :ets.info(tries, :size) == 1, do: {:error, "not yet"}, else: :ok
  end

  step "{string} gets one message from the agent reading {string}",
       %{args: [thread, text]} = context do
    wakes = agent_wakes(context, thread)
    assert [%{"text" => ^text, "runId" => run_id}] = wakes
    Map.put(context, :wake_run, run_id)
  end

  step "it runs after the running turn", context do
    thread = context.thread

    # Queued while the Codex turn runs; Codex ends it, and the wake's run follows.
    assert %{"status" => "queued"} =
             Enum.find(World.runs(context, thread), &(&1["id"] == context.wake_run))

    World.codex_notify(context, thread, "turn/completed", %{
      "threadId" => "native-thread-1",
      "turn" => %{"id" => "native-turn-1", "status" => "completed"}
    })

    wake =
      World.await_run(
        context,
        thread,
        &(&1["id"] == context.wake_run and &1["status"] == "completed")
      )

    running = Enum.find(World.runs(context, thread), &(&1["id"] == context.running))
    assert %{"status" => "completed", "completedAt" => ended} = running
    assert wake["startedAt"] >= ended
    assert wake["modelSelection"]["instanceId"] == "claudeAgent"
    context
  end

  step ~r/^the MC tries again, waiting 100 milliseconds at first and never more than 5 seconds between tries$/,
       context do
    assert [{_, first}, {_, second}] = :ets.tab2list(context.wake_tries)
    assert second - first >= 100

    assert Enum.map(0..8, &HalC2.Orchestration.Wake.retry_delay/1) ==
             [100, 200, 400, 800, 1_600, 3_200, 5_000, 5_000, 5_000]

    context
  end

  step "{string} is woken once", %{args: [thread]} = context do
    assert [%{"runId" => run_id}] = agent_wakes(context, thread)
    World.await_run(context, thread, &(&1["id"] == run_id and &1["status"] == "completed"))
    context
  end

  # --- continuing after a restart ended background work ---------------------------------

  # The turn completed with its dev server still running; the provider process then
  # dies with the MC, with no time to end the command itself.
  step(
    "thread {string} finished its turn and left a command running in the background",
    %{args: [thread]} = context,
    do: left_running(context, thread)
  )

  # --- what the timeline says of a continuation (upstream #17723) -------------------------

  step ~r/^(?<work>the agent's turn|only the agent's background work) was cut off when the MC stopped and continuing after restarts is on$/,
       %{args: [work]} = context do
    HalC2.Test.Mc.ensure(HalC2.Settings)
    {_, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(%{"continueThreadsAfterServerUpdate" => true}, version)

    if work == "the agent's turn" do
      context = World.running_turn(context, "t1")
      context |> kill_provider("t1") |> Map.put(:cut_off, context.running)
    else
      context = left_running(context, "t1")
      Map.put(context, :cut_off, context.settled_run["id"])
    end
  end

  step "the MC starts again and resumes the thread", context do
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    :ok = HalC2.Orchestration.Effects.drain(World.thread_id(context, context.thread))
    message = "message:restart-continuation:#{context.cut_off}"

    # Its item is in the timeline once its run has started.
    World.await_state(context, context.thread, fn state ->
      match?(%{"runId" => _}, HalC2.StreamState.fetch(state, "message", message)) and
        HalC2.StreamState.fetch(state, "turn-item", "turn-item:user:#{message}") != nil
    end)

    Map.put(context, :continuation, message)
  end

  step "the timeline says {string} instead of showing a message of the user's",
       %{args: [summary]} = context do
    items =
      HalC2.Projection.Timeline.local_items(World.state(context, context.thread))

    assert %{"type" => "notification", "summary" => ^summary} =
             notice = Enum.find(items, &(&1["id"] == "turn-item:user:#{context.continuation}"))

    refute Enum.any?(items, &(&1["messageId"] == context.continuation))
    Map.put(context, :notice, notice)
  end

  step "opening the notice shows the prompt the agent received", context do
    prompt = context.notice["detail"]

    World.await_state(context, context.thread, fn _state ->
      Enum.any?(
        World.codex_requests(context, "turn/start"),
        &match?(%{"input" => [%{"text" => ^prompt} | _]}, &1)
      )
    end)

    context
  end

  # The label is cut at the last character before an emoji made of several code points
  # and bytes, so a cut by bytes or UTF-16 units would split it.
  step "thread {string} left running a background command whose long label has an emoji where it is shortened",
       %{args: [thread]} = context do
    command = String.duplicate("a", 158) <> "🚀🚀 and the rest of the command"
    context = idle_turn(context, thread)

    context =
      World.dispatch_message(context, thread, "Start this in the background: #{command}")

    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_run(context, thread, &(&1["ordinal"] == 2 and &1["status"] == "completed"))
    context = await_background(context)
    Process.exit(context.runtime, :kill)
    assert_receive {:DOWN, _, :process, _, :killed}
    Map.put(context, :long_command, command)
  end

  step "thread {string} left running a short background command over several lines",
       %{args: [thread]} = context do
    command = "cat <<'EOF' > notes.txt\n  two  spaces\nEOF\nnpm run dev"
    context = idle_turn(context, thread)

    context =
      World.dispatch_message(context, thread, "Start this in the background: #{command}")

    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_run(context, thread, &(&1["ordinal"] == 2 and &1["status"] == "completed"))
    context = await_background(context)
    Process.exit(context.runtime, :kill)
    assert_receive {:DOWN, _, :process, _, :killed}
    Map.put(context, :short_command, command)
  end

  step "the continuation names the command exactly as it was run", context do
    :ok = HalC2.Orchestration.Effects.drain(World.thread_id(context, context.thread))

    assert [%{"text" => text}] =
             for(
               %{"creationSource" => "server", "role" => "user"} = message <-
                 World.entities(context, context.thread, "message"),
               do: message
             )

    assert text =~ "the background command `#{context.short_command}`."
    context
  end

  step "the continuation names the command by a shortened label that ends on a whole character",
       context do
    :ok = HalC2.Orchestration.Effects.drain(World.thread_id(context, context.thread))

    assert [%{"text" => text}] =
             for(
               %{"creationSource" => "server", "role" => "user"} = message <-
                 World.entities(context, context.thread, "message"),
               do: message
             )

    label = String.duplicate("a", 158) <> "🚀…"
    assert text =~ "the background command `#{label}`"
    refute text =~ context.long_command
    Map.put(context, :continuation_text, text)
  end

  step "Codex receives the continuation", context do
    text = context.continuation_text

    World.await_state(context, context.thread, fn state ->
      Enum.any?(
        HalC2.StreamState.list(state, "run"),
        &(&1["ordinal"] == 3 and &1["status"] in ~w(running waiting completed))
      )
    end)

    assert Enum.any?(
             World.codex_requests(context, "turn/start"),
             &match?(%{"input" => [%{"text" => ^text} | _]}, &1)
           )

    context
  end

  step "{string} receives one continuation turn", %{args: [thread]} = context do
    continuations =
      for %{"creationSource" => "server", "role" => "user"} = message <-
            World.entities(context, thread, "message"),
          do: message

    assert [%{"createdBy" => "agent", "runId" => run_id} = message] = continuations

    # A run of its own after the settled one, on the same model, sent to the provider.
    state =
      World.await_state(context, thread, &(&1.entities["run"][run_id]["status"] in @started))

    run = state.entities["run"][run_id]
    assert run["ordinal"] == context.settled_run["ordinal"] + 1
    assert run["modelSelection"] == context.settled_run["modelSelection"]

    assert World.state(context, thread).entities["run"][context.settled_run["id"]]["status"] ==
             "completed"

    Map.put(context, :continuation_message, message)
  end

  step "the continuation names the background command the restart ended", context do
    text = context.continuation_message["text"]
    assert text =~ "The server stopped, which ended the background command"
    assert text =~ "`npm run dev`"

    # The command itself was ended as interrupted, and Codex was sent the message.
    World.await_state(
      context,
      context.thread,
      &(&1.entities["run"][context.continuation_message["runId"]]["status"] in ~w(running waiting completed))
    )

    assert %{"status" => "interrupted"} =
             World.state(context, context.thread).entities["turn-item"]["turn-item:codex:cmd-bg"]

    assert Enum.any?(
             World.codex_requests(context, "turn/start"),
             &match?(%{"input" => [%{"text" => ^text} | _]}, &1)
           )

    context
  end

  # The fake Claude ends its turn with only that work running in the background; the
  # provider process then dies with the MC.
  step(
    ~r/^thread "(?<thread>[^"]+)" ended its turn to wait on (?<work>a monitor|a subagent|a background task)$/,
    %{args: [thread, work]} = context,
    do: wait_on(context, thread, work)
  )

  step "\"continue threads after restarts\" is on", context do
    HalC2.Test.Mc.ensure(HalC2.Settings)
    {_, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(%{"continueThreadsAfterServerUpdate" => true}, version)
    context
  end

  # Two subagents, of which one had ended: its agent is not told to wait for that one.
  step "a running Codex turn of {string} was waiting on a native subagent",
       %{args: [thread]} = context do
    context = World.running_turn(context, thread)

    call = %{
      "type" => "collabAgentToolCall",
      "id" => "collab-1",
      "tool" => "spawnAgent",
      "prompt" => "Survey the repo",
      "senderThreadId" => "native-thread-1",
      "receiverThreadIds" => ["native-child-1", "native-child-2"],
      "status" => "inProgress",
      "agentsStates" => %{}
    }

    for {method, item} <- [
          {"item/started", call},
          {"item/completed",
           %{
             call
             | "status" => "completed",
               "agentsStates" => %{
                 "native-child-1" => %{"status" => "running"},
                 "native-child-2" => %{"status" => "completed", "message" => "Done"}
               }
           }}
        ],
        do:
          World.codex_notify(context, thread, method, %{
            "threadId" => "native-thread-1",
            "turnId" => "native-turn-1",
            "item" => item
          })

    World.await_state(context, thread, fn state ->
      Enum.sort(for sub <- HalC2.StreamState.list(state, "subagent"), do: sub["status"]) ==
        ~w(completed running)
    end)

    Map.put(context, :thread, thread)
  end

  step "the MC restarts and the turn could not be kept", context do
    context = kill_provider(context, context.thread)
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  step "the continuation of {string} names the subagent by its own thread id",
       %{args: [thread]} = context do
    :ok = HalC2.Orchestration.Effects.drain(World.thread_id(context, thread))

    assert [%{"text" => @continuation <> _ = text}] =
             for(
               %{"creationSource" => "server", "role" => "user"} = message <-
                 World.entities(context, thread, "message"),
               do: message
             )

    assert text =~ ~s(the subagent "Survey the repo" \(id `native-child-1`\).)
    refute text =~ "native-child-2"

    World.await_state(context, thread, fn _state ->
      Enum.any?(
        World.codex_requests(context, "turn/start"),
        &match?(%{"input" => [%{"text" => ^text} | _]}, &1)
      )
    end)

    Map.put(context, :continuation_text, text)
  end

  step "says it will not report back on its own", context do
    assert context.continuation_text =~
             "None will report back on its own: resume each one you still need, and wait for it again."

    context
  end

  # Claude woke "thread" by itself as the MC stopped (`HalC2.Orchestration.Wake`): the
  # wake's run, after the turn that left a command in the background, had not reached
  # its provider yet.
  step "a wake of {string} was still starting when the MC stopped, after a settled run whose background work was lost",
       %{args: [thread]} = context do
    context = wait_on(context, thread, "a background task")
    settled = context.settled_run
    wake = "run:wake-#{thread}"
    message = "message:wake-#{thread}"
    at = HalC2.Orchestration.Entities.now()

    {:ok, _} =
      HalC2.Streams.commit(World.thread_id(context, thread), :thread, [
        {"message", message,
         %{
           "s" => %{
             "id" => message,
             "role" => "user",
             "text" => "Background task completed.",
             "providerWake" => true,
             "createdBy" => "agent",
             "runId" => wake,
             "createdAt" => at
           }
         }},
        {"run", wake,
         %{
           "s" =>
             Map.merge(Map.take(settled, ~w(modelSelection providerThreadId)), %{
               "id" => wake,
               "ordinal" => settled["ordinal"] + 1,
               "status" => "starting",
               "userMessageId" => message,
               "activeAttemptId" => "attempt:#{wake}",
               "requestedAt" => at,
               "startedAt" => nil,
               "completedAt" => nil
             })
         }},
        {"run-attempt", "attempt:#{wake}",
         %{"s" => %{"id" => "attempt:#{wake}", "runId" => wake, "status" => "pending"}}}
      ])

    Map.put(context, :wake, wake)
  end

  step "{string} is continued from the settled run that lost the work",
       %{args: [thread]} = context do
    id = "message:restart-continuation:#{context.settled_run["id"]}"
    state = World.await_state(context, thread, &HalC2.StreamState.fetch(&1, "message", id))
    run_id = HalC2.StreamState.fetch(state, "message", id)["runId"]

    state =
      World.await_state(context, thread, &(&1.entities["run"][run_id]["status"] in @started))

    assert state.entities["message"][id]["text"] =~ "ended the background command `npm run build`"

    # The wake replayed what the gone provider process had sent: it is cancelled, not
    # started again, and the run that lost the work is the one continued.
    assert %{"status" => "cancelled"} = state.entities["run"][context.wake]
    assert %{"status" => "cancelled"} = state.entities["run-attempt"]["attempt:#{context.wake}"]
    assert state.entities["run"][context.settled_run["id"]]["status"] == "completed"
    context
  end

  # A Claude child of "parent"'s task, whose only turn ends that way.
  step ~r/^a task delegated to "(?<thread>[^"]+)" ended its turn to wait on (?<work>a monitor|a subagent|a background task)$/,
       %{args: [thread, work]} = context do
    context |> delegated_wait(thread, work) |> leave_waiting()
  end

  # --- a yielded command the restart cancelled ----------------------------------------------

  # Codex runs "npm run dev" on after its turn, and would have told the turn's thread when
  # it ended: the command is the turn's own, not a subagent's.
  step "a Codex turn yielded a root background command with completion notification promised and its turn ended",
       context do
    context = context |> continue_setting("demo", true) |> idle_turn("t1")
    context = World.dispatch_message(context, "t1", "Start the dev server in the background")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    run = World.await_run(context, "t1", &(&1["ordinal"] == 2 and &1["status"] == "completed"))
    context = await_background(context)

    item = World.state(context, "t1").entities["turn-item"]["turn-item:codex:cmd-bg"]
    assert %{"status" => "running", "parentItemId" => nil} = item
    assert item["runId"] == run["id"]
    Map.put(context, :settled_run, run)
  end

  step "the MC restarts and cancels that orphaned command", context do
    Process.exit(context.runtime, :kill)
    assert_receive {:DOWN, _, :process, _, :killed}
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}

    assert %{
             "status" => "interrupted",
             "statusDetail" =>
               "Cancelled because the server restarted before the provider work completed."
           } = World.state(context, "t1").entities["turn-item"]["turn-item:codex:cmd-bg"]

    context
  end

  step "the caller thread is woken with the command's cancellation notice", context do
    :ok = HalC2.Orchestration.Effects.drain(World.thread_id(context, "t1"))
    assert [%{"text" => text, "runId" => run_id}] = continuations(context, "t1")

    assert text ==
             "The server stopped, which ended the background command `npm run dev`. " <>
               "Start it again if you still need it, then continue where you left off."

    # Codex itself was told, once, in a turn of the thread's own.
    World.await_run(context, "t1", &(&1["id"] == run_id and &1["status"] == "completed"))

    assert [_] =
             Enum.filter(
               World.codex_requests(context, "turn/start"),
               &match?(%{"input" => [%{"text" => ^text} | _]}, &1)
             )

    context
  end

  # --- a command of a subagent that ended ---------------------------------------------------

  # Claude runs the subagent's command on after the subagent's turn, and resumes the
  # subagent when it ends.
  step "a background Claude subagent of {string} started a background command and ended its turn",
       %{args: [thread]} = context do
    context =
      context |> World.providers() |> World.log_claude_prompts() |> World.named_thread(thread)

    claude = %{"modelSelection" => %{"instanceId" => "claudeAgent", "model" => "sonnet"}}

    context =
      for {text, n} <- [{"Hi", 1}, {waiting_on("a subagent"), 2}], reduce: context do
        context ->
          context = World.dispatch_message(context, thread, text, claude)
          assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
          World.await_run(context, thread, &(&1["ordinal"] == n and &1["status"] == "completed"))
          context
      end

    command = %{"command" => "npm run dev", "run_in_background" => true}
    claude_says(context, thread, claude_tool_use("agent-2", "sub-bash", "Bash", command))

    claude_says(context, thread, %{
      "type" => "system",
      "subtype" => "task_started",
      "task_id" => "task-sub-bash",
      "tool_use_id" => "sub-bash",
      "task_type" => "local_bash",
      "description" => "npm run dev"
    })

    claude_says(
      context,
      thread,
      notification("task-agent-2", "agent-2", "completed", "Waiting for the dev server")
    )

    World.await_state(context, thread, fn state ->
      match?([%{"status" => "completed"}], HalC2.StreamState.list(state, "subagent"))
    end)

    Map.put(context, :thread, thread)
  end

  step "{string} ended its turn waiting on the subagent", %{args: [thread]} = context do
    # Only the subagent's command runs on.
    World.await_row(
      World.thread_id(context, thread),
      &match?([%{"description" => "npm run dev"}], &1["runningBackgroundTasks"])
    )

    Map.put(context, :settled_run, World.latest_run(context, thread))
  end

  step "the MC restarts and the command could not be kept", context do
    context = leave_waiting(context)
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  step "{string} is continued with a note naming the subagent by its id",
       %{args: [thread]} = context do
    :ok = HalC2.Orchestration.Effects.drain(World.thread_id(context, thread))
    assert [%{"text" => text, "runId" => run_id}] = continuations(context, thread)
    [subagent] = World.entities(context, thread, "subagent")
    assert subagent["nativeTaskId"] == "task-agent-2"

    assert text =~
             ~s(waiting on: the subagent "#{subagent["title"]}" \(id `task-agent-2`\).)

    # The command is the subagent's to start again.
    refute text =~ "npm run dev"

    # Claude was told, once: the fake holds a turn whose prompt says "wait".
    # It answers the stop after it read the prompt.
    World.await_run(context, thread, &(&1["id"] == run_id and &1["status"] == "running"))
    stop = %{"type" => "run.interrupt", "threadId" => World.thread_id(context, thread)}
    {{:ok, _}, context} = World.dispatch(context, stop)
    World.await_run(context, thread, &(&1["id"] == run_id and &1["status"] == "interrupted"))
    assert [_] = Enum.filter(World.claude_prompts(context), &(&1 =~ text))
    Map.put(context, :continuation_text, text)
  end

  step "the note says the work will not report back on its own and should be resumed and awaited",
       context do
    assert context.continuation_text =~
             "None will report back on its own: resume each one you still need, and wait for it again"

    context
  end

  # --- a delegated child the restart wakes ------------------------------------------------

  # The caller's own turn is over, so nothing but the child's report wakes it again.
  step "a delegated child thread ended its turn waiting on a background command", context do
    context =
      context
      |> World.running_turn("parent")
      |> continue_setting("demo", true)
      |> delegated_wait("child", "a background task")

    World.complete_codex_turn(context, "parent")
    World.await_latest_run(context, "parent", "completed")
    assert %{"status" => "running"} = task_of(context)
    Map.put(context, :settled_run, World.latest_run(context, "child"))
  end

  step(
    "the MC restarts while that background work is lost with the stop",
    context,
    do: leave_waiting(context)
  )

  step "recovery finishes on boot", context do
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    :ok = HalC2.Orchestration.Effects.drain(World.thread_id(context, "child"))
    context
  end

  step "the child thread is woken so it can finish and report back to its parent", context do
    # Woken once, told what the restart ended and not that it finished.
    assert [%{"text" => text, "runId" => run_id}] = continuations(context, "child")

    assert text ==
             "The server stopped, which ended the background command `npm run build`. " <>
               "Start it again if you still need it, then continue where you left off."

    World.await_run(context, "child", &(&1["id"] == run_id and &1["status"] == "completed"))
    assert World.latest_run(context, "child")["id"] == run_id

    # The task ends as that run did, and the parent, idle until now, hears of it once.
    parent =
      World.await_state(context, "parent", fn state ->
        task_results(state, context) != [] and
          match?(
            %{"status" => "completed"},
            HalC2.Projection.Shell.latest_run(HalC2.StreamState.list(state, "run"))
          )
      end)

    assert %{"status" => "completed", "result" => result} =
             HalC2.StreamState.get(parent, "subagent")[context.task_id]

    :ok = HalC2.Orchestration.Effects.drain(World.thread_id(context, "parent"))
    assert [%{"text" => told}] = context |> World.state("parent") |> task_results(context)
    assert told =~ result
    context
  end

  step ~r/^the continuation names (?<work>a monitor|a subagent|a background task) the restart ended$/,
       %{args: [work]} = context do
    text = context.continuation_message["text"]

    named = %{
      "a monitor" => ~s(waiting on: the monitor "Watch the dev log".),
      "a subagent" => ~s(waiting on: the subagent "Survey the repo".),
      "a background task" => "ended the background command `npm run build`."
    }

    assert text =~ "The server stopped, which "
    assert text =~ named[work]
    context
  end

  step "the task delegated to {string} ends {string}, not {string}",
       %{args: [_thread, status, _]} = context do
    state =
      World.await_state(
        context,
        context.task_parent,
        &(HalC2.StreamState.get(&1, "subagent")[context.task_id]["status"] not in ~w(pending running))
      )

    assert %{"status" => ^status} = HalC2.StreamState.get(state, "subagent")[context.task_id]
    context
  end

  # A Claude thread "t1" whose last turn completed with a subagent left running, whose
  # provider process died without ending it, and whose session the idle release stopped.
  step "a completed thread has leftover background tool or subagent records", context do
    context =
      context |> World.providers() |> World.log_claude_prompts() |> World.named_thread("t1")

    claude = %{"modelSelection" => %{"instanceId" => "claudeAgent", "model" => "sonnet"}}

    context =
      for {text, n} <- [{"Hi", 1}, {waiting_on("a subagent"), 2}], reduce: context do
        context ->
          context = World.dispatch_message(context, "t1", text, claude)
          assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
          World.await_run(context, "t1", &(&1["ordinal"] == n and &1["status"] == "completed"))
          context
      end

    context = context |> Map.put(:thread, "t1") |> leave_waiting()
    :ok = HalC2.Orchestration.release_session(World.thread_id(context, "t1"))
    Map.put(context, :claude, claude)
  end

  # Of a thread linked to a pull request (`HalC2.Steps.Orchestration.PullRequestWakes`)
  # it is the news that might wake it, here what the restart cut short.
  step "the thread is not woken", context do
    if is_map_key(context, :prs),
      do: HalC2.Steps.Orchestration.PullRequestWakes.not_woken(context),
      else: not_continued(context)
  end

  defp not_continued(context) do
    id = World.thread_id(context, "t1")
    :ok = HalC2.Orchestration.Effects.drain(id)
    state = World.state(context, "t1")

    assert Enum.map(HalC2.StreamState.list(state, "run"), & &1["ordinal"]) |> Enum.sort() == [
             1,
             2
           ]

    refute Enum.any?(
             Map.keys(state.entities["message"] || %{}),
             &String.starts_with?(&1, "message:restart-continuation:")
           )

    last = Enum.find(HalC2.StreamState.list(state, "run"), &(&1["ordinal"] == 2))

    background =
      for item <- HalC2.StreamState.list(state, "turn-item"),
          item["runId"] == last["id"],
          item["type"] in ~w(command_execution dynamic_tool subagent),
          do: item

    assert background != []
    assert Enum.all?(background, &(&1["status"] == "interrupted"))
    context
  end

  step "its background cleanup note reaches the provider once, on the next manual turn",
       context do
    before = length(World.claude_prompts(context))

    for {text, n} <- [{"Next", 3}, {"Again", 4}] do
      context = World.dispatch_message(context, "t1", text, context.claude)
      assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
      World.await_run(context, "t1", &(&1["ordinal"] == n and &1["status"] == "completed"))
    end

    [first, second] = context |> World.claude_prompts() |> Enum.drop(before)
    assert first =~ "<server_restart>"

    assert first =~
             ~s(ended the background work it had left running: the subagent "Survey the repo".)

    refute second =~ "<server_restart>"

    thread = World.state(context, "t1").entities["thread"][World.thread_id(context, "t1")]
    refute Map.has_key?(thread, "restartNote")
    context
  end

  # --- native subagents ------------------------------------------------------------------

  # Claude's own subagent (its Agent tool), running in the background when the provider
  # process dies with the MC. Its work shows in a child thread of its own.
  step "a native provider subagent thread of {string} was running when the MC stopped",
       %{args: [thread]} = context do
    context = background_turn(context, thread)

    assert %{"status" => "running", "childThreadId" => child, "id" => id} =
             Enum.find(
               World.entities(context, thread, "subagent"),
               &(&1["origin"] == "provider_native")
             )

    World.await_row(child, &(&1["lineage"]["relationshipToParent"] == "subagent"))
    Process.exit(context.runtime, :kill)
    assert_receive {:DOWN, _, :process, _, :killed}

    context
    |> put_in([:threads, "subagent"], child)
    |> Map.merge(%{thread: thread, native_subagent: id})
  end

  # A Claude turn of "thread" kept running, in which Claude started a subagent of its own
  # (its Agent tool), whose tool call shows in the subagent's own thread.
  step(
    "thread {string} has a provider-native subagent running with its own thread",
    %{args: [thread]} = context,
    do: native_running(context, thread)
  )

  # The stop ended the turn, but its subagent's records still read as running, in the
  # parent and in the subagent's own thread, as an MC before stops settled them left
  # them.
  step "thread {string} was stopped while its native subagent's record still read as running",
       %{args: [thread]} = context do
    context = native_running(context, thread)
    id = context.native_subagent

    {reply, context} =
      World.dispatch(context, %{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, thread)
      })

    assert {:ok, _} = reply
    World.await_latest_run(context, thread, "interrupted")
    running = %{"s" => %{"status" => "running", "completedAt" => nil}}

    {:ok, _} =
      HalC2.Streams.commit(
        World.thread_id(context, thread),
        :thread,
        for(kind <- ~w(subagent node), do: {kind, id, running}) ++
          [{"turn-item", "turn-item:subagent:#{id}", running}]
      )

    child = World.thread_id(context, "subagent")

    {:ok, _} =
      HalC2.Streams.commit(
        child,
        :thread,
        for(
          item <- World.entities(context, "subagent", "turn-item"),
          item["type"] != "user_message",
          do: {"turn-item", item["id"], running}
        )
      )

    context
  end

  defp native_running(context, thread) do
    stops = Path.join(context.mc.home, "stops")
    World.put_env("FAKE_CLAUDE_STOP_TASKS", stops)

    context =
      context |> Map.put(:stops, stops) |> World.providers() |> World.named_thread(thread)

    claude = %{"modelSelection" => %{"instanceId" => "claudeAgent", "model" => "sonnet"}}
    context = World.dispatch_message(context, thread, "start and wait for it", claude)
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_latest_run(context, thread, "running")
    # Claude has a subagent only once it reads its prompt; asked to stop one before that,
    # the request waits behind the prompt and the stop goes unconfirmed.
    World.await_claude(context, thread, &World.prompt_started?/1)

    for message <- [
          claude_tool_use(nil, "agent-own", "Agent", %{"prompt" => "Survey the repo"}),
          %{
            "type" => "system",
            "subtype" => "task_started",
            "task_id" => "task-agent-own",
            "tool_use_id" => "agent-own",
            "task_type" => "local_agent",
            "prompt" => "Survey the repo"
          },
          claude_tool_use("agent-own", "bash-own", "Bash", %{"command" => "ls"})
        ],
        do: claude_says(context, thread, message)

    state =
      World.await_state(context, thread, fn state ->
        Enum.any?(
          HalC2.StreamState.list(state, "subagent"),
          &(&1["origin"] == "provider_native" and &1["status"] == "running")
        )
      end)

    %{"id" => id, "childThreadId" => child} =
      Enum.find(HalC2.StreamState.list(state, "subagent"), &(&1["origin"] == "provider_native"))

    context =
      context
      |> put_in([:threads, "subagent"], child)
      |> Map.merge(%{thread: thread, native_subagent: id})

    World.await_state(context, "subagent", fn state ->
      Enum.any?(HalC2.StreamState.list(state, "turn-item"), &(&1["status"] == "running"))
    end)

    context
  end

  step(
    "the subagent reads as stopped, not running, and its timer stops",
    context,
    do: stopped_subagent(context)
  )

  step(
    "the subagent's thread no longer shows a working turn",
    context,
    do: idle_subagent_thread(context)
  )

  # Claude says the task ended as it is asked to stop it; the turn it ran in goes on.
  step "the user stops only the subagent", context do
    thread = World.thread_id(context, context.thread)
    ends = %{"task-agent-own" => %{"tool_use_id" => "agent-own", "status" => "stopped"}}
    File.write!(context.stops <> ".ends", JSON.encode!(ends))
    %{"runId" => run} = HalC2.Streams.get(thread, "subagent", context.native_subagent)

    {reply, context} =
      World.dispatch(context, %{
        "type" => "subagent.stop",
        "threadId" => thread,
        "runId" => run,
        "subagentId" => context.native_subagent
      })

    assert {:ok, _} = reply
    assert HalC2.Streams.get(thread, "run", run)["status"] == "running"
    context
  end

  # Its provider died with the MC.
  step "the MC restarts after it stopped", context do
    [{runtime, _}] =
      Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, context.thread))

    ref = Process.monitor(runtime)
    Process.exit(runtime, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  step "the subagent, its tool calls and its own thread no longer read as running", context do
    id = context.native_subagent

    state =
      World.await_state(context, context.thread, fn state ->
        state.entities["subagent"][id]["status"] not in ~w(pending running)
      end)

    # Stopped by itself it reads as cancelled, with its turn as interrupted.
    for {kind, id} <- [
          {"subagent", id},
          {"node", id},
          {"turn-item", "turn-item:subagent:#{id}"}
        ] do
      assert %{"status" => status, "completedAt" => <<_::binary>>} = state.entities[kind][id]
      assert status in ~w(cancelled interrupted), "#{kind} is #{status}"
    end

    idle_subagent_thread(context)
  end

  step "the subagent and its thread read as stopped", context do
    context |> stopped_subagent() |> idle_subagent_thread()
  end

  # The stop ended the turn, but its subagent's records still read as running, in the
  # parent and in the subagent's own thread, as an MC before stops settled them left
  # them; then the MC stops.
  defp stopped_subagent(context) do
    id = context.native_subagent

    state =
      World.await_state(context, context.thread, fn state ->
        state.entities["subagent"][id]["status"] not in ~w(pending running)
      end)

    assert %{"status" => "interrupted", "completedAt" => at} = state.entities["subagent"][id]
    assert is_binary(at)
    assert %{"status" => "interrupted"} = state.entities["node"][id]

    assert %{"status" => "interrupted", "completedAt" => ^at} =
             state.entities["turn-item"]["turn-item:subagent:#{id}"]

    context
  end

  defp idle_subagent_thread(context) do
    child = World.thread_id(context, "subagent")
    active = ~w(preparing queued starting running waiting pending)
    row = World.await_row(child, &(&1["pendingBackgroundTasks"] in [nil, []]))
    refute row["status"] in active
    refute row["activityRunStatus"] in active
    state = World.state(context, "subagent")

    for kind <- ~w(run node turn-item), entity <- HalC2.StreamState.list(state, kind) do
      refute entity["status"] in active, "#{kind} #{entity["id"]} is #{entity["status"]}"
    end

    refute Enum.any?(HalC2.StreamState.list(state, "message"), &(&1["streaming"] == true))
    context
  end

  step "the subagent thread is settled or interrupted", context do
    state = World.state(context, context.thread)
    id = context.native_subagent
    child = World.thread_id(context, "subagent")

    assert %{"status" => "interrupted", "completedAt" => at, "childThreadId" => ^child} =
             state.entities["subagent"][id]

    assert is_binary(at)
    assert %{"status" => "interrupted"} = state.entities["node"][id]
    assert %{"status" => "interrupted"} = state.entities["turn-item"]["turn-item:subagent:#{id}"]
    context
  end

  step "it is not left running", context do
    child = World.thread_id(context, "subagent")
    active = ~w(preparing queued starting running waiting pending)

    # Neither the child thread nor its parent shows work in progress to a client.
    for id <- [child, World.thread_id(context, context.thread)] do
      row = World.await_row(id, &(&1["runningBackgroundTasks"] == []))
      assert row["activeRunId"] == nil
      refute row["status"] in active
      refute row["activityRunStatus"] in active
    end

    state = World.state(context, "subagent")

    for kind <- ~w(run node turn-item subagent), entity <- HalC2.StreamState.list(state, kind) do
      refute entity["status"] in active, "#{kind} #{entity["id"]} is #{entity["status"]}"
    end

    refute Enum.any?(HalC2.StreamState.list(state, "message"), &(&1["streaming"] == true))
    context
  end

  step "the Codex process of {string} exits", %{args: [thread]} = context do
    {_pid, state} = World.codex_runtime(context, thread)
    Process.exit(state.conn, :kill)
    context
  end

  step ~r/^the command of "(?<thread>[^"]+)" is (?<status>completed with "[^"]+"|interrupted|failed)$/,
       %{args: [thread, status]} = context do
    {status, output} =
      case Regex.run(~r/^completed with "(.+)"$/, status) do
        [_, output] -> {"completed", output}
        nil -> {status, nil}
      end

    World.await_state(context, thread, fn state ->
      Enum.any?(
        Map.values(state.entities["turn-item"] || %{}),
        &(&1["nativeItemRef"]["nativeId"] == "cmd-bg" and &1["status"] == status and
            (output == nil or &1["output"] == output))
      )
    end)

    context
  end

  step "Codex is asked to terminate the command's terminal", context do
    assert [%{"processId" => "4275"}] =
             World.codex_requests(context, "thread/backgroundTerminals/terminate")

    context
  end

  step "{string} has an active run", %{args: [thread]} = context do
    at = World.iso_from_now(-120 * 60_000)

    World.put_entity(context, thread, "run", "run-active", %{
      "s" => %{
        "id" => "run-active",
        "threadId" => World.thread_id(context, thread),
        "ordinal" => 2,
        "status" => "running",
        "requestedAt" => at,
        "startedAt" => at
      }
    })
    |> tap(
      &World.await_row(World.thread_id(&1, thread), fn row ->
        row["activeRunId"] == "run-active"
      end)
    )
  end

  step "{string} waits on an approval or question", %{args: [thread]} = context do
    World.put_entity(context, thread, "runtime-request", "request-1", %{
      "s" => %{
        "id" => "request-1",
        "threadId" => World.thread_id(context, thread),
        "kind" => "approval",
        "status" => "pending",
        "createdAt" => World.iso_from_now(-120 * 60_000)
      }
    })
    |> tap(
      &World.await_row(World.thread_id(&1, thread), fn row ->
        row["pendingRuntimeRequest"] != nil
      end)
    )
  end

  step "a provider process is live for a thread that was deleted", context do
    context
    |> idle_turn("t1")
    |> World.patch_thread("t1", %{"deletedAt" => World.iso_from_now(0)})
  end

  step "thread {string} became idle {int} minutes ago", %{args: [thread, minutes]} = context do
    context |> idle_turn(thread) |> backdate(thread, minutes)
  end

  step "the idle session of {string} was released", %{args: [thread]} = context do
    context = context |> idle_turn(thread) |> backdate(thread, 30)
    context = check(context)
    assert_released(context, thread)
  end

  step "the MC checks for idle sessions", context do
    check(context)
  end

  step "the provider process of {string} stops", %{args: [thread]} = context do
    assert_released(context, thread)
  end

  step "the provider process of {string} has been released", %{args: [thread]} = context do
    assert_released(context, thread)
    assert [%{"status" => "stopped"}] = World.entities(context, thread, "provider-session")
    context
  end

  step "that provider process stops", context do
    assert_released(context, context.thread)
  end

  step "its provider session is stopped", context do
    assert [%{"status" => "stopped"}] =
             World.entities(context, context.thread, "provider-session")

    context
  end

  step "the provider process of {string} keeps running", %{args: [thread]} = context do
    refute World.thread_id(context, thread) in context.released
    assert Process.alive?(context.runtime)
    assert runtime(context, thread) == context.runtime
    context
  end

  step "it is released once 4 hours pass without activity", context do
    context = context |> backdate(context.thread, 4 * 60) |> check()
    assert_released(context, context.thread)
  end

  # The idle check's release reaches the provider process just ahead of the message's
  # start: the process is held until both wait on it.
  step "the MC releases the session of {string} as the user sends {string} to {string}",
       %{args: [thread, text, thread]} = context do
    Mc.ensure(IdleSessions)
    pid = context.runtime
    test = self()
    :ok = :sys.suspend(pid)
    :erlang.trace(pid, true, [:receive])
    spawn(fn -> send(test, {:released, IdleSessions.check()}) end)
    assert_receive {:trace, ^pid, :receive, {:"$gen_call", _, :release}}, @receive_ms
    message = World.message_command(context, thread, text)
    spawn(fn -> send(test, {:sent, World.command(%{}, message).reply}) end)
    assert_receive {:trace, ^pid, :receive, {:"$gen_call", _, {:start_turn, _}}}, @receive_ms
    :erlang.trace(pid, false, [:receive])
    :ok = :sys.resume(pid)
    assert_receive {:released, released}, @receive_ms
    assert World.thread_id(context, thread) in released
    assert_receive {:DOWN, _, :process, ^pid, {:shutdown, :released}}, @receive_ms
    assert_receive {:sent, reply}, @receive_ms
    Map.merge(context, %{released: released, reply: reply})
  end

  step "the provider starts again and resumes its conversation", context do
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    assert %{"ordinal" => 2} = World.await_latest_run(context, context.thread, "completed")
    assert [%{"threadId" => "native-thread-1"}] = World.codex_requests(context, "thread/resume")
    assert [%{"status" => "ready"}] = World.entities(context, context.thread, "provider-session")
    context
  end

  # --- limit recovery ------------------------------------------------------------------
  # The fake Claude stops on a usage limit resetting at the epoch its message names; the
  # recovery sweep (`HalC2.Orchestration.LimitRecovery`) runs with the clock a step names.

  step ~r/^the latest run of "(?<thread>[^"]+)" failed on a usage limit that resets at (?<time>\d{1,2}:\d{2})$/,
       %{args: [thread, time]} = context do
    reset = next_clock(time)

    context =
      context
      |> World.agents()
      |> World.create_thread(thread, nil, %{
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-haiku-4-5"}
      })

    {{:ok, _}, context} =
      World.send_message(context, thread, "usage limit until #{div(reset, 1000)}")

    World.await_runs(context, thread, ["failed"])
    World.await_row(World.thread_id(context, thread), &(&1["lastErrorClass"] == "usage_limit"))
    Map.merge(context, %{thread: thread, limit_reset: reset})
  end

  step "{string} records a limit recovery with auto-resume for that run and reset",
       %{args: [thread]} = context do
    row = World.row(context, thread)

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.metadata.update",
        "threadId" => row["id"],
        "limitRecovery" => %{
          "runId" => row["latestRunId"],
          "resetAt" => row["usageLimitResetAt"],
          "autoResume" => true
        }
      })

    World.await_row(row["id"], &(&1["limitRecovery"]["autoResume"] == true))
    Map.put(context, :failed_run, row["latestRunId"])
  end

  step ~r/^(?<time>\d{1,2}:\d{2}) passes$/, %{args: [time]} = context do
    at = next_clock(time)
    assert at == context.limit_reset
    # Nothing is sent a moment before the reset.
    assert resumes(context, context.thread, at - 1) == []
    Map.put(context, :resumed, resumes(context, context.thread, at))
  end

  step "the engine continues {string} once, without a new message from the user",
       %{args: [thread]} = context do
    run_id = context.failed_run
    assert [%{"usageLimitContinuationOfRunId" => ^run_id}] = context.resumed

    state =
      World.await_thread(context, thread, fn state ->
        state |> HalC2.StreamState.list("run") |> length() == 2
      end)

    # The continuation is the server's, not a message the user typed.
    assert [_first, %{"text" => @continuation <> _}] =
             state
             |> HalC2.StreamState.list("message")
             |> Enum.filter(&(&1["role"] == "user"))
             |> Enum.sort_by(& &1["createdAt"])

    # A later sweep sends nothing more.
    assert resumes(context, thread, context.limit_reset + 60_000) == []
    context
  end

  step "the MC runs without automatic actions", context do
    Application.put_env(:hal_c2, :auto_actions, false)
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :auto_actions) end)
    context
  end

  step "nothing is sent to {string}", %{args: [thread]} = context do
    assert context.resumed == []

    runs =
      context |> World.thread_id(thread) |> HalC2.Streams.state() |> HalC2.StreamState.list("run")

    assert length(runs) == 1
    context
  end

  # --- helpers -----------------------------------------------------------------------

  defp start_holding do
    {:ok, sub} = HalC2.Subprocess.start(["sh", "-c", @holds], scope: false)
    reader = sub.reader
    assert_receive {:subprocess_lines, ^reader, [line]}, @receive_ms
    HalC2.Subprocess.ack(sub)
    {sub, line |> String.trim() |> String.to_integer()}
  end

  # Returns once the clock is past `stamp`'s tick (`HalC2.Subprocess.Orphans.stamp/0`).
  defp past(nil), do: :ok

  defp past(stamp) do
    unless HalC2.Subprocess.Orphans.older?(stamp, HalC2.Subprocess.Orphans.stamp()),
      do: past(stamp)
  end

  # The continuation messages a recovery sweep at `at` sends to the thread.
  defp resumes(context, thread, at) do
    id = World.thread_id(context, thread)

    for %{"type" => "message.dispatch", "threadId" => ^id} = command <-
          HalC2.Orchestration.LimitRecovery.sweep(at),
        do: command
  end

  # The next time the wall clock (UTC) shows `time`, at least a minute ahead.
  defp next_clock(time) do
    [hour, minute] = time |> String.split(":") |> Enum.map(&String.to_integer/1)

    today =
      Date.utc_today()
      |> DateTime.new!(Time.new!(hour, minute, 0))
      |> DateTime.to_unix(:millisecond)

    if today > System.system_time(:millisecond) + 60_000,
      do: today,
      else: today + 24 * 60 * 60 * 1_000
  end

  defp item(type, id, fields), do: %{"item" => Map.merge(%{"type" => type, "id" => id}, fields)}

  # Kills the thread's Codex process, as an MC stop does, so nothing settles the turn.
  defp runtime(context, thread) do
    id = World.thread_id(context, thread)

    [pid] =
      for registry <- [HalC2.Codex.Registry, HalC2.Claude.Registry, HalC2.Acp.Registry],
          {pid, _} <- Registry.lookup(registry, id),
          do: pid

    pid
  end

  # Thread `child` mid-turn on a task `parent` delegated to it.
  defp delegated_turn(context, child, parent) do
    assert {:ok, %{"taskId" => task_id}} =
             World.mcp_tool(context, parent, "delegate_task", %{"task" => "wait for it"}, "codex")

    state = World.await_state(context, parent, &HalC2.StreamState.get(&1, "subagent")[task_id])
    child_id = HalC2.StreamState.get(state, "subagent")[task_id]["childThreadId"]
    World.await_row(child_id, & &1)
    context = put_in(context, [:threads, child], child_id)
    run = World.await_latest_run(context, child, "running")

    World.await_state(context, child, fn state ->
      Enum.any?(
        Map.values(state.entities["provider-thread"] || %{}),
        &is_map(&1["nativeThreadRef"])
      )
    end)

    Map.merge(context, %{task_id: task_id, task_parent: parent, child: child, child_run: run})
  end

  # The MC restarts with the cut-off turn's provider made to refuse, as `refuse` sets it
  # up, and the thread's continuation has failed.
  defp fail_continuation(context, refuse) do
    refuse.(context.mc.home)
    before = World.latest_run(context, context.thread)["ordinal"]
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    :ok = HalC2.Orchestration.Effects.drain(World.thread_id(context, context.thread))
    Map.put(context, :first_try, failed_run(context, context.thread, before + 1))
  end

  defp failed_run(context, thread, ordinal) do
    find = fn state ->
      Enum.find(
        HalC2.StreamState.list(state, "run"),
        &(&1["ordinal"] == ordinal and &1["status"] == "failed")
      )
    end

    run = context |> World.await_state(thread, find) |> find.()
    :ok = HalC2.Streams.flush_shell(World.thread_id(context, thread))
    run
  end

  # Whether a sweep of the continuations to try again, at `at`, sends the thread's.
  defp sweep_retries(context, at) do
    id = World.thread_id(context, context.thread)
    id in HalC2.Orchestration.ContinuationRetry.sweep(at).sent
  end

  defp continuations(context, thread) do
    for %{"id" => "message:restart-continuation:" <> _} = message <-
          World.entities(context, thread, "message"),
        do: message
  end

  # What a caller that asks how its task goes is told.
  defp task_told(context) do
    assert {:ok, %{"status" => status}} =
             World.mcp_tool(context, context.task_parent, "task_status", %{
               "taskId" => context.task_id
             })

    status
  end

  defp task_results(state, context) do
    Enum.filter(
      HalC2.StreamState.list(state, "message"),
      &(context.task_id in (get_in(&1, ["delegatedCompletion", "taskIds"]) || []))
    )
  end

  # A turn of `thread` the MC stops in, on a provider conversation that can resume. With
  # `context.continuing`, the turn is a restart's continuation of that run.
  defp continued_turn(context, thread) do
    context =
      case context[:continuing] do
        nil ->
          World.running_turn(context, thread)

        source ->
          context =
            World.dispatch_message(context, thread, "wait for it", %{
              "messageId" => "message:restart-continuation:#{source}",
              "createdBy" => "agent",
              "creationSource" => "server"
            })

          assert {:ok, _} = context.reply
          run = World.await_latest_run(context, thread, "running")
          context |> Map.delete(:reply) |> Map.merge(%{thread: thread, running: run["id"]})
      end

    # The provider's conversation can resume: Codex named its native thread.
    World.await_state(context, thread, fn state ->
      Enum.any?(
        Map.values(state.entities["provider-thread"] || %{}),
        &is_map(&1["nativeThreadRef"])
      )
    end)

    context |> kill_provider(thread) |> Map.put(:cut_off, context.running)
  end

  @doc false
  # The delegation hook of "the user stopped ... just before the MC stopped": the cancel
  # of a Stop never runs, as when the MC stops first.
  def die_before_cancel(test, :stopping, task_id) do
    send(test, {:stopping, task_id})
    exit(:shutdown)
  end

  def die_before_cancel(_test, _stage, _id), do: :ok

  # The run `text` was sent in.
  defp run_for(context, thread, text) do
    message =
      Enum.find(World.entities(context, thread, "message"), &(&1["text"] == text)) ||
        flunk("no #{inspect(text)} in #{thread}")

    World.state(context, thread).entities["run"][message["runId"]]
  end

  # The fake Codex logs each request from its own OS process; there is no message to
  # wait on, so this reads its log until the `count`th turn/start is in.
  defp await_turn_start(context, count, deadline) do
    cond do
      Enum.count(World.codex_methods(context), &(&1 == "turn/start")) >= count ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("Codex was never asked to start the turn: #{inspect(World.codex_methods(context))}")

      true ->
        receive do
        after
          20 -> await_turn_start(context, count, deadline)
        end
    end
  end

  # Leaves the thread's sidebar row as it is now, its next write forever due, and returns
  # it: a kill then falls between a change and its row however long the change took.
  defp hold_row(context, thread) do
    id = World.thread_id(context, thread)
    :ok = HalC2.Streams.flush_shell(id)
    :sys.replace_state(HalC2.Streams.ensure(id), &%{&1 | shell_scheduled: make_ref()})
    stored_row(context, thread)
  end

  # Every stream as SIGKILL or a power cut leaves it: what it committed is in the log, and
  # the row it had still to write is not.
  defp kill_streams do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(HalC2.Streams.Supervisor) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, _, _}
    end
  end

  # The thread's sidebar row in the store, which is all of it the next boot has.
  defp stored_row(context, thread) do
    id = World.thread_id(context, thread)
    {^id, "thread", row} = List.keyfind(HalC2.Store.list_shell(HalC2.Store.path()), id, 0)
    row
  end

  # By the registry, not `World.codex_runtime/2`: a runtime waiting on a turn/start
  # Codex holds does not answer `:sys.get_state/1`.
  defp kill_provider(context, thread) do
    [{pid, _}] = Registry.lookup(HalC2.Codex.Registry, World.thread_id(context, thread))
    ref = Process.monitor(pid)
    :ok = DynamicSupervisor.terminate_child(HalC2.Codex.Supervisor, pid)
    assert_receive {:DOWN, ^ref, :process, _, _}
    Map.put(context, :thread, thread)
  end

  defp codex_item_completed(context, id, item, turn \\ "native-turn-2") do
    World.codex_notify(context, context.thread, "item/completed", %{
      "threadId" => "native-thread-1",
      "turnId" => turn,
      "item" => Map.merge(%{"type" => "commandExecution", "id" => id}, item)
    })
  end

  # The background command cmd-bg ends as `item` has it; the wake it starts has run.
  defp background_ends(context, item) do
    codex_item_completed(context, "cmd-bg", item)

    World.await_row(
      World.thread_id(context, context.thread),
      &(&1["runningBackgroundTasks"] == [])
    )

    World.await_run(
      context,
      context.thread,
      &(&1["ordinal"] == 3 and &1["status"] == "completed")
    )

    World.await_row(World.thread_id(context, context.thread), &(&1["activeRunId"] == nil))
    context
  end

  # Once the runtime has handled what it was sent, every wake it started is sent or
  # dropped, and a run one started has ended. A run the scenario left open
  # (`:open_run`) may stay active: waiting for it to end failed whenever the row had
  # already caught up with it (#1192).
  defp wakes_sent(context) do
    :sys.get_state(runtime(context, context.thread))
    :ok = HalC2.Orchestration.Wake.drain()

    World.await_row(
      World.thread_id(context, context.thread),
      &(&1["activeRunId"] in [nil, context[:open_run]])
    )

    context
  end

  defp wake_message(context, thread) do
    state = World.state(context, thread)
    run = Enum.find(HalC2.StreamState.list(state, "run"), &(&1["ordinal"] == 3))
    state.entities["message"][run["userMessageId"]]
  end

  defp codex_told(context) do
    %{"input" => [%{"text" => text} | _]} = List.last(World.codex_requests(context, "turn/start"))
    text
  end

  defp continuations_sent(context),
    do:
      Enum.filter(
        World.codex_requests(context, "turn/start"),
        &match?(%{"input" => [%{"text" => @continuation <> _} | _]}, &1)
      )

  # Claude's subagent and command end, and Claude answers by itself between turns.
  defp background_finishes(context) do
    for {task, tool, status} <- [
          {"task-agent-2", "agent-2", "completed"},
          {"task-bash-2", "bash-2", "stopped"}
        ],
        do: claude_says(context, context.thread, notification(task, tool, status, "Done"))

    claude_says(context, context.thread, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-wake",
        "content" => [%{"type" => "text", "text" => "Both are done."}]
      }
    })

    claude_says(context, context.thread, %{"type" => "result", "subtype" => "success"})
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, context.thread))
    :sys.get_state(pid)
    context
  end

  defp agent_wakes(context, thread) do
    # A wake is the agent's turn of the user's role; the provider's answers are the assistant's.
    for %{"role" => "user", "createdBy" => "agent", "creationSource" => "provider"} = message <-
          World.entities(context, thread, "message"),
        do: message
  end

  # A turn that completed, leaving its provider process live (`context.runtime`).
  defp idle_turn(context, thread) do
    context = World.providers(context)

    context =
      if (context[:threads] || %{})[thread],
        do: context,
        else: World.named_thread(context, thread)

    context = context |> Map.put(:thread, thread) |> World.dispatch_message(thread, "Hi")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_latest_run(context, thread, "completed")
    World.await_row(World.thread_id(context, thread), &(&1["activeRunId"] == nil))
    {pid, _} = World.codex_runtime(context, thread)
    Process.monitor(pid)
    Map.put(context, :runtime, pid)
  end

  # A Codex turn that completed with a command still running, whose provider process then
  # died with the MC.
  defp left_running(context, thread) do
    context = idle_turn(context, thread)
    context = World.dispatch_message(context, thread, "Start the dev server in the background")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    run = World.await_run(context, thread, &(&1["ordinal"] == 2 and &1["status"] == "completed"))
    context = await_background(context)
    Process.exit(context.runtime, :kill)
    assert_receive {:DOWN, _, :process, _, :killed}
    assert length(World.row(context, thread)["runningBackgroundTasks"]) == 1
    Map.put(context, :settled_run, run)
  end

  # Two turns on the fake Claude: "Hi", then one that leaves `count` tasks running in the
  # background: a subagent (agent-2) and a command (bash-2), unless `text` asks for others.
  defp background_turn(context, thread, text \\ "Work in the background", count \\ 2) do
    context = context |> World.providers() |> World.named_thread(thread)
    claude = %{"modelSelection" => %{"instanceId" => "claudeAgent", "model" => "sonnet"}}

    context =
      for {text, n} <- [{"Hi", 1}, {text, 2}], reduce: context do
        context ->
          context = World.dispatch_message(context, thread, text, claude)
          assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
          World.await_run(context, thread, &(&1["ordinal"] == n and &1["status"] == "completed"))
          context
      end

    World.await_row(
      World.thread_id(context, thread),
      &(length(&1["runningBackgroundTasks"] || []) == count)
    )

    pid = runtime(context, thread)
    Process.monitor(pid)
    Map.put(context, :runtime, pid)
  end

  defp waiting_on("a monitor"), do: "start a monitor"
  defp waiting_on(:marked_monitor), do: "start a monitor and hold the turn"
  defp waiting_on("a subagent"), do: "only the subagent in the background"
  defp waiting_on("a background task"), do: "only the command in the background"

  # The fake Claude ends "thread"'s second turn with only `work` running in the
  # background; the provider process then dies with the MC.
  defp wait_on(context, thread, work) do
    context = context |> World.providers() |> World.named_thread(thread)
    claude = %{"modelSelection" => %{"instanceId" => "claudeAgent", "model" => "sonnet"}}

    context =
      for {text, n} <- [{"Hi", 1}, {waiting_on(work), 2}], reduce: context do
        context ->
          context = World.dispatch_message(context, thread, text, claude)
          assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
          World.await_run(context, thread, &(&1["ordinal"] == n and &1["status"] == "completed"))
          context
      end

    run = World.await_run(context, thread, &(&1["ordinal"] == 2))

    context
    |> Map.put(:thread, thread)
    |> leave_waiting()
    |> Map.merge(%{settled_run: run, work: work})
  end

  # "parent" delegates a task to a Claude child, `thread`, whose only turn ends to wait
  # on `work`.
  defp delegated_wait(context, thread, work) do
    # The child marks its monitor (`hal_c2_background_wait`) before its turn ends: an
    # unmarked one does not hold the task (upstream #27468).
    task = waiting_on(if work == "a monitor", do: :marked_monitor, else: work)

    input = %{
      "task" => task,
      "mode" => "async",
      "target" => %{"providerInstanceId" => "claudeAgent"}
    }

    assert {:ok, %{"taskId" => task_id}} =
             World.mcp_tool(context, "parent", "delegate_task", input, "codex")

    state = World.await_state(context, "parent", &HalC2.StreamState.get(&1, "subagent")[task_id])
    child = HalC2.StreamState.get(state, "subagent")[task_id]["childThreadId"]
    context = put_in(context, [:threads, thread], child)

    if work == "a monitor" do
      # The mark lands while the child's turn is held, so it is ordered before the
      # turn's result; the gate file lets the turn end.
      # The turn is held, so the monitor's `task_started` is the only thing to wait
      # for: the runtime answers with the task ids it matched once it has seen it.
      mark_monitor(context, thread, child, "task-mon-1")

      gate = Path.join(context.mc.home, "gate")
      File.mkdir_p!(gate)
      File.write!(Path.join(gate, "monitor-awaited"), "")
    end

    World.await_run(context, thread, &(&1["status"] == "completed"))

    Map.merge(context, %{thread: thread, task_id: task_id, task_parent: "parent"})
  end

  defp task_of(context),
    do:
      HalC2.StreamState.get(World.state(context, context.task_parent), "subagent")[
        context.task_id
      ]

  # The monitor's launch acknowledgement ("Monitor started (task ...)") is the first
  # thing recorded after its `task_started`, in order: once the monitor's turn item
  # carries it, the runtime knows the task and is asked once.
  defp mark_monitor(context, thread, child, task_id) do
    World.await_state(context, thread, fn state ->
      Enum.any?(
        HalC2.StreamState.list(state, "turn-item"),
        &String.contains?(to_string(&1["output"]), task_id)
      )
    end)

    assert {:ok, [^task_id]} = HalC2.Claude.ThreadRuntime.await_background(child, [task_id], true)
  end

  # Kills the provider process of `context.thread` once its one background task shows.
  defp leave_waiting(context) do
    context = await_background(context)
    pid = runtime(context, context.thread)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}
    context
  end

  defp await_background(context) do
    World.await_row(
      World.thread_id(context, context.thread),
      &(length(&1["runningBackgroundTasks"] || []) == 1)
    )

    context
  end

  # A tool call of Claude's (`parent` nil) or of its subagent under the tool call `parent`.
  defp claude_tool_use(parent, id, name, input) do
    %{
      "type" => "assistant",
      "parent_tool_use_id" => parent,
      "message" => %{
        "id" => "m-#{id}",
        "content" => [%{"type" => "tool_use", "id" => id, "name" => name, "input" => input}]
      }
    }
  end

  defp claude_says(context, thread, message) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, thread))
    send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})
  end

  defp notification(task_id, tool_id, status, summary),
    do: %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => task_id,
      "tool_use_id" => tool_id,
      "status" => status,
      "output_file" => "/tmp/#{task_id}.output",
      "summary" => summary
    }

  # The workflow of "start a workflow" (`background_turn/4`) reports `summary`.
  defp workflow_reports(context, summary) do
    claude_says(context, context.thread, %{
      "type" => "system",
      "subtype" => "task_progress",
      "task_id" => "task-workflow-2",
      "tool_use_id" => "workflow-2",
      "description" => "Review every module",
      "summary" => summary
    })

    World.await_state(context, context.thread, fn state ->
      match?([%{"progress" => ^summary}], HalC2.StreamState.list(state, "subagent"))
    end)
  end

  # Moves what the thread's subagents last reported `minutes` into the past.
  defp backdate_subagents(context, minutes) do
    for %{"id" => id} <- World.entities(context, context.thread, "subagent"),
        reduce: context do
      context ->
        World.put_entity(context, context.thread, "subagent", id, %{
          "s" => %{"updatedAt" => World.iso_from_now(-minutes * 60_000)}
        })
    end
  end

  # Moves every activity timestamp of the thread `minutes` into the past.
  defp backdate(context, thread, minutes) do
    at = World.iso_from_now(-minutes * 60_000)
    id = World.thread_id(context, thread)
    state = World.state(context, thread)

    runs =
      for run <- HalC2.StreamState.list(state, "run"),
          fields =
            for(key <- ~w(requestedAt startedAt completedAt), run[key], into: %{}, do: {key, at}),
          do: {"run", run["id"], %{"s" => fields}}

    messages =
      for message <- HalC2.StreamState.list(state, "message"),
          do: {"message", message["id"], %{"s" => %{"createdAt" => at, "updatedAt" => at}}}

    {:ok, _} =
      HalC2.Streams.commit(
        id,
        :thread,
        [{"thread", id, %{"s" => %{"createdAt" => at}}}] ++ runs ++ messages
      )

    World.await_row(id, &(&1["createdAt"] == at))
    context
  end

  @registries [
    HalC2.Codex.Registry,
    HalC2.Claude.Registry,
    HalC2.Acp.Registry,
    HalC2.Pi.Registry,
    HalC2.Muse.Registry
  ]

  defp check(context) do
    Mc.ensure(IdleSessions)
    context = watch_runtime(context)
    Map.put(context, :released, IdleSessions.check())
  end

  # The runtime a restart reattached is not the one an earlier step watched.
  defp watch_runtime(%{thread: thread} = context) when is_binary(thread) do
    if is_pid(context[:runtime]) and Process.alive?(context.runtime) do
      context
    else
      id = World.thread_id(context, thread)

      case for(r <- @registries, Process.whereis(r), {pid, _} <- Registry.lookup(r, id), do: pid) do
        [pid] ->
          Process.monitor(pid)
          Map.put(context, :runtime, pid)

        _ ->
          context
      end
    end
  end

  defp watch_runtime(context), do: context

  defp assert_released(context, thread) do
    id = World.thread_id(context, thread)
    if released = context[:released], do: assert(id in released)
    pid = context.runtime
    assert_receive {:DOWN, _, :process, ^pid, _}

    for registry <- @registries, Process.whereis(registry) do
      Mc.settle_registry(registry)
      assert Registry.lookup(registry, id) == []
    end

    context
  end

  @doc false
  def hold_continuation(
        test,
        thread_id,
        :execute,
        %{"type" => "provider-runtime.continue", "threadId" => thread_id}
      ) do
    send(test, {:continuation_held, thread_id, self()})

    receive do
      :release_continuation -> :ok
    end
  end

  def hold_continuation(_test, _thread_id, _stage, _record), do: :ok

  def hold_start(
        test,
        thread_id,
        :execute,
        %{"type" => "provider-turn.start", "threadId" => thread_id} = record
      ) do
    send(test, {:start_held, thread_id, record["args"]["runId"]})

    receive do
      :start -> :ok
    end
  end

  def hold_start(_test, _thread_id, _stage, _record), do: :ok

  defp continue_setting(context, project, on?) do
    id = World.project(context, project).id

    context =
      World.update_settings(context, %{
        "projectSettingsOverrides" => %{id => %{"continueThreadsAfterServerUpdate" => on?}}
      })

    assert HalC2.Settings.for_project(id)["continueThreadsAfterServerUpdate"] == on?
    context
  end
end
