defmodule HalC2.Steps.Composer.QueueAndSteer do
  @moduledoc """
  Steps for `features/composer/queue-and-steer.feature`. "the user queues" and
  "the user resumes the queue" live with `features/timeline/runs-and-queue.feature`.

  The agents are the fakes in `test/support`: a turn whose text says "wait" runs
  until it is interrupted or steered, and a steer is answered "steered: <text>".
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc.World

  step "a thread whose agent is working on a turn", context do
    context
    |> World.create_project("shop")
    |> World.working_thread("Current thread")
    |> Map.put(:current, "Current thread")
  end

  step "{string} is queued behind the running turn", %{args: [text]} = context do
    title = World.current(context)
    assert [{^text, run}] = World.queued(context, title)
    assert run["queuePosition"] == 1
    assert [%{"status" => "running"} | _] = World.runs(context, title)
    context
  end

  # The running turn ends on its own; the thread is idle, and the queued message
  # starts. (A Stop would hold the queue instead.)
  step "it starts once the thread is idle", context do
    title = World.current(context)
    World.complete_codex_turn(context, title)
    World.await_runs(context, title, ["completed", "completed"])
    assert List.last(World.runs(context, title))["userMessageId"] == context.last_message_id
    context
  end

  # The Background's thread runs on Codex; another provider gets its own working thread.
  # A quoted name is a model (`HalC2.Steps.Composer.ModelAndMode`), and "it" one the user
  # picked (`HalC2.Steps.Providers.PiRest`).
  step ~r/^the thread runs on (?!it$)(?<provider>[^"\s]+)$/, %{args: [provider]} = context do
    if World.instance(provider) == "codex" do
      context
    else
      title = "#{provider} thread"
      context |> World.working_thread(title, provider) |> Map.put(:current, title)
    end
    |> then(&Map.put(&1, :working_run, running_run(&1)["id"]))
  end

  step "the user steers the running turn with {string}", %{args: [text]} = context do
    title = World.current(context)
    working = running_run(context)

    {{:ok, _}, context} =
      World.send_message(context, title, text, %{
        "deliveryIntent" => "steer",
        "dispatchMode" => %{"type" => "steer_active"}
      })

    Map.put(context, :working_run, working["id"])
  end

  step "the running turn receives {string}", %{args: [text]} = context do
    steered_into_working_run(context, text)
  end

  step "the running turn is interrupted and {string} runs next", %{args: [text]} = context do
    title = World.current(context)
    World.await_runs(context, title, ["interrupted", "completed"])
    [first | _] = World.runs(context, title)
    assert first["id"] == context.working_run
    assert %{"status" => "completed"} = World.run_for(context, title, text)
    context
  end

  # Notes the turn running now, for "the running turn keeps working".
  step "the provider rejects the steer", context do
    File.write!(Path.join(context.mc.home, "reject-steer"), "")
    Map.put(context, :working_run, running_run(context)["id"])
  end

  step "the user tries to steer the running turn with {string}", %{args: [text]} = context do
    {reply, context} =
      World.send_message(context, World.current(context), text, %{
        "deliveryIntent" => "steer",
        "dispatchMode" => %{"type" => "steer_active"}
      })

    Map.put(context, :reply, reply)
  end

  step "the user is told the provider did not take the message", context do
    assert {:error, message} = context.reply
    assert message =~ "did not take the message into its running turn"
    context
  end

  step "{string} is neither queued nor part of the running turn", %{args: [text]} = context do
    title = World.current(context)
    assert World.queued(context, title) == []
    refute StreamState.get(World.stream(context, title), "message")[context.last_message_id]
    refute text in World.started_turns(context)
    context
  end

  # The same turn as before, when the scenario noted which one was running.
  step "the running turn keeps working", context do
    run = running_run(context)
    if working = context[:working_run], do: assert(run["id"] == working)
    # A stop on its way leaves it running a moment longer (`HalC2.Steps.Composer.GoalCommand`).
    if ends = context[:turn_ends], do: ends.(context)
    context
  end

  step "{string} is queued", %{args: [text]} = context do
    {{:ok, _}, context} = World.send_message(context, World.current(context), text)
    context |> Map.put(:queued_text, text) |> Map.put(:queued_run, queued_run(context, text))
  end

  step "the user restarts the turn with {string}", %{args: [text]} = context do
    {{:ok, _}, context} =
      World.send_message(context, World.current(context), text, %{"deliveryIntent" => "restart"})

    context
  end

  step "{string} runs before {string}", %{args: [first, second]} = context do
    World.await_runs(context, World.current(context), ["interrupted", "completed", "completed"])
    started = World.started_turns(context)
    assert Enum.find_index(started, &(&1 == first)) < Enum.find_index(started, &(&1 == second))
    context
  end

  step("{string}, {string} and {string} are queued in that order", %{args: texts} = context,
    do: queue_all(context, texts)
  )

  step "the user moves {string} before {string}", %{args: [moved, before]} = context do
    queue_command(context, "queued-run.reorder", queued_run(context, moved), %{
      "beforeRunId" => queued_run(context, before)["id"]
    })
  end

  step "the queue order is {string}, {string}, {string}", %{args: texts} = context do
    assert queue_texts(context) == texts
    context
  end

  step "the user edits it to {string}", %{args: [text]} = context do
    queue_command(context, "queued-run.edit", context.queued_run, %{"text" => text})
  end

  step "the queued message reads {string}", %{args: [text]} = context do
    assert queue_texts(context) == [text]
    context
  end

  step "it keeps its place in the queue", context do
    assert [{_, run}] = World.queued(context, World.current(context))
    assert run["id"] == context.queued_run["id"]
    assert run["queuePosition"] == context.queued_run["queuePosition"]
    context
  end

  step("the user promotes it to a steer", context, do: promote(context))

  step "{string} is no longer waiting in the queue", %{args: [text]} = context do
    refute text in queue_texts(context)
    context
  end

  step "the user removes it from the queue", context do
    queue_command(context, "queued-run.cancel", context.queued_run, %{})
  end

  # Once the running turn ends, the thread has nothing left to run.
  step "{string} never runs", %{args: [text]} = context do
    title = World.current(context)
    assert queue_texts(context) == []
    interrupt(context)
    World.await_runs(context, title, ["interrupted", "cancelled"])
    refute text in World.started_turns(context)
    context
  end

  step "{string} was queued when the MC restarted", %{args: [text]} = context do
    {{:ok, _}, context} = World.send_message(context, World.current(context), text)
    context
  end

  step "the MC comes back", context do
    %{context | mc: HalC2.Test.Mc.restart(context.mc), clients: %{}}
  end

  # The MC recovers before it takes requests; nothing starts the queue after that.
  step "the queue is held and {string} does not start on its own", %{args: [text]} = context do
    title = World.current(context)
    assert [{^text, %{"queueHeld" => true}}] = World.queued(context, title)
    assert [%{"status" => "interrupted"}, %{"status" => "queued"}] = World.runs(context, title)
    refute text in World.started_turns(context)
    context
  end

  step "{string} starts", %{args: [text]} = context do
    World.await_runs(context, World.current(context), ["interrupted", "completed"])
    assert List.last(World.started_turns(context)) == text
    context
  end

  step "{string}, {string} and {string} are queued while a turn runs", %{args: texts} = context do
    # The fake keeps the turn working through steers, as a long turn does.
    File.write!(Path.join(context.mc.home, "keep-turn"), "")
    queue_all(context, texts)
  end

  # Send now while a turn runs steers the message into it (`queued-message.promote-to-steer`).
  step "the user sends {string} now and then sends {string} now", %{args: texts} = context do
    title = World.current(context)

    Enum.reduce(texts, context, fn text, context ->
      context = context |> Map.put(:queued_run, queued_run(context, text)) |> promote()

      World.await_thread(context, title, fn state ->
        state
        |> StreamState.list("message")
        |> Enum.any?(&(&1["role"] == "assistant" and &1["text"] =~ "steered: #{text}"))
      end)

      context
    end)
  end

  step "{string} and {string} are each shown once in the conversation and no longer in the queue",
       %{args: texts} = context do
    for text <- texts do
      assert shown(context, text) == 1
      refute text in queue_texts(context)
    end

    context
  end

  # Codex refuses the message, so the MC puts it back first in the queue and asks the turn to
  # stop. This Codex acknowledges the stop and works on, so the message stays queued.
  step "the user sent {string} now from the queue and it went back to the queue",
       %{args: [text]} = context do
    title = "Returned message"
    World.put_os_env("FAKE_CODEX_IGNORE_INTERRUPT", "1")
    World.put_app_env(:codex_interrupt_deadline_ms, 120_000)
    reject = Path.join(context.mc.home, "reject-steer")
    File.write!(reject, "")

    context =
      context
      |> World.create_thread(title, nil, %{
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
      })
      |> Map.put(:current, title)

    {{:ok, _}, context} = World.send_message(context, title, "wait for it")
    World.await_runs(context, title, ["running"])
    context = queue_all(context, ["another", text])
    context = context |> Map.put(:queued_run, queued_run(context, text)) |> promote()

    World.await_runs(context, title, ["running", "queued", "queued"])
    assert queue_texts(context) == [text, "another"]
    assert shown(context, text) == 0
    File.rm!(reject)
    context
  end

  step "the user sends {string} now again", %{args: [text]} = context do
    context = context |> Map.put(:queued_run, queued_run(context, text)) |> promote()
    steered_into_working_run(context, text)
  end

  step "{string} is shown once in the conversation and no longer in the queue",
       %{args: [text]} = context do
    assert shown(context, text) == 1
    refute text in queue_texts(context)
    context
  end

  step "{string} is still queued and not shown in the conversation", %{args: [text]} = context do
    assert text in queue_texts(context)
    assert shown(context, text) == 0
    context
  end

  # The MC restarts under the queue: the running turn is stopped and the queue held.
  step(
    "{string}, {string} and {string} are queued and held, and the turn is no longer running",
    %{args: texts} = context,
    do: held_queue(context, texts)
  )

  step(
    "{string} and {string} are queued and held, and the turn is no longer running",
    %{args: texts} = context,
    do: held_queue(context, texts)
  )

  # Send now starts the message on an idle thread, and promotes it to steer the turn
  # `World.running_turn/3` left running (`features/mc/orchestration/queue-and-steering.feature`).
  step "the user sends {string} now", %{args: [text]} = context do
    run = queued_run(context, text)

    if context[:running],
      do:
        queue_command(context, "queued-message.promote-to-steer", %{}, %{
          "queuedRunId" => run["id"],
          "targetRunId" => context.running
        })
        |> Map.put(:sent, text),
      else: queue_command(context, "queued-run.start", run, %{})
  end

  step "a turn starts with {string}", %{args: [text]} = context do
    title = World.current(context)

    World.await_thread(context, title, fn _ ->
      match?(%{"status" => "completed"}, World.run_for(context, title, text))
    end)

    assert List.last(World.started_turns(context)) == text
    context
  end

  # Another client's message starts at once on the idle thread.
  step "another turn starts before the MC handles the user's request", context do
    title = World.current(context)

    {{:ok, _}, context} =
      World.send_message(context, title, "wait for me", %{
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    World.await_thread(context, title, fn _ ->
      match?(%{"status" => "running"}, World.run_for(context, title, "wait for me"))
    end)

    context
  end

  step "the user's request to send {string} now arrives", %{args: [text]} = context do
    reply =
      HalC2.Orchestration.dispatch(%{
        "type" => "queued-run.start",
        "threadId" => World.thread_id(context, World.current(context)),
        "runId" => queued_run(context, text)["id"]
      })

    Map.put(context, :reply, reply)
  end

  step "{string} stays queued", %{args: [text]} = context do
    assert {:error, message} = context.reply
    assert message =~ "stays queued"
    assert text in queue_texts(context)
    context
  end

  step "no second turn is started", context do
    statuses = context |> World.runs(World.current(context)) |> Enum.map(& &1["status"])
    assert Enum.count(statuses, &(&1 == "running")) == 1
    assert List.last(World.started_turns(context)) == "wait for me"
    context
  end

  # Codex steers into the running turn on any of its models; another provider restarts it.
  step("a provider that steers live but cannot restart the turn", context, do: context)

  step "the user steers with one model or thinking level, then steers back to the running one",
       context do
    title = World.current(context)
    running = running_run(context)
    other = %{"instanceId" => "codex", "model" => "gpt-5.5", "options" => %{"effort" => "high"}}
    File.write!(Path.join(context.mc.home, "keep-turn"), "")

    context = steer(context, "use the other model", other)
    assert World.thread(context, title)["modelSelection"] == other

    # The fake's "say ..." steer ends the turn, so the next steer misses it.
    File.rm!(Path.join(context.mc.home, "keep-turn"))
    context = steer(context, "say done", running["modelSelection"])
    World.await_runs(context, title, ["completed"])

    Map.merge(context, %{working_run: running["id"], running_selection: running["modelSelection"]})
  end

  step "the saved next-turn selection is the newest choice", context do
    assert World.thread(context, World.current(context))["modelSelection"] ==
             context.running_selection

    context
  end

  step "a steer that misses the turn starts the follow-up on that choice", context do
    title = World.current(context)

    {{:ok, _}, context} =
      World.send_message(context, title, "one more thing", %{
        "deliveryIntent" => "steer",
        "dispatchMode" => %{"type" => "steer_active", "targetRunId" => context.working_run}
      })

    World.await_runs(context, title, ["completed", "completed"])
    follow_up = World.run_for(context, title, "one more thing")
    assert follow_up["modelSelection"] == context.running_selection
    assert List.last(World.started_turns(context)) == "one more thing"
    context
  end

  step "the user picked Claude and queued {string}", %{args: [text]} = context do
    claude = %{"instanceId" => "claudeAgent", "model" => "claude-haiku"}

    {{:ok, _}, context} =
      World.send_message(context, World.current(context), text, %{"modelSelection" => claude})

    context |> Map.put(:queued_run, queued_run(context, text)) |> Map.put(:claude, claude)
  end

  step "the user steers with the queued {string}", %{args: [text]} = context do
    context = promote(context)
    assert context.queued_run["userMessageId"]
    Map.put(context, :queued_text, text)
  end

  step "Claude answers {string}", %{args: [text]} = context do
    title = World.current(context)

    World.await_thread(context, title, fn _ ->
      match?(%{"status" => "completed"}, World.run_for(context, title, text))
    end)

    assert World.run_for(context, title, text)["modelSelection"]["instanceId"] == "claudeAgent"
    # Claude's first turn on the thread carries the Codex conversation before it.
    assert String.ends_with?(List.last(World.claude_prompts(context)), text)
    refute text in World.started_turns(context)
    context
  end

  step "the thread stays on Claude", context do
    thread = World.thread(context, World.current(context))
    assert thread["modelSelection"] == context.claude
    assert thread["providerInstanceId"] == "claudeAgent"
    context
  end

  # The fake Codex ends a "finishing" turn as a steer for it arrives and refuses the
  # steer (`unsteer/4`): the message goes back to the queue, behind the turn the queue
  # started meanwhile, which keeps working ("wait").
  step "a steer is waiting in the queue again", context do
    title = "Requeued steer"

    context =
      context
      |> World.create_thread(title, nil, %{
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
      })
      |> Map.put(:current, title)

    {{:ok, _}, context} = World.send_message(context, title, "finishing the work")
    World.await_runs(context, title, ["running"])
    {{:ok, _}, context} = World.send_message(context, title, "keep going and wait")

    {{:ok, _}, context} =
      World.send_message(context, title, "one more thing", %{
        "deliveryIntent" => "steer",
        "dispatchMode" => %{"type" => "steer_active"}
      })

    World.await_runs(context, title, ["completed", "running", "queued"])
    assert [{"one more thing", run}] = World.queued(context, title)
    assert run["userMessageId"] == context.last_message_id
    Map.put(context, :requeued, "one more thing")
  end

  step "the user opens the thread or forks its history", context do
    title = World.current(context)
    [finished | _] = World.runs(context, title)
    fork = "th-requeued-fork-#{System.unique_integer([:positive])}"

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.fork",
        "commandId" => "cmd-#{fork}",
        "createdBy" => "user",
        "creationSource" => "web",
        "sourceThreadId" => World.thread_id(context, title),
        "targetThreadId" => fork,
        "sourcePoint" => %{"type" => "run", "runId" => finished["id"]}
      })

    World.await_row(fork, & &1)
    Map.put(context, :fork, fork)
  end

  step "the conversation omits that message until it starts", context do
    title = World.current(context)
    text = context.requeued
    message_id = context.last_message_id
    assert shown(context, text) == 0

    # The fork's history ends at the finished turn: the message is neither in its
    # transcript nor among the messages its first run hands the provider.
    fork = HalC2.Streams.Server.state(HalC2.Streams.ensure(context.fork))
    resolve = fn id -> HalC2.Streams.Server.state(HalC2.Streams.ensure(id)) end
    items = HalC2.Projection.Timeline.visible_items(fork, resolve)
    refute Enum.any?(items, &(&1["type"] == "user_message" and &1["text"] == text))
    refute StreamState.get(fork, "message")[message_id]

    # Once the turn ahead of it ends, it starts, and is shown once.
    World.complete_codex_turn(context, title)
    World.await_runs(context, title, ["completed", "completed", "completed"])
    assert shown(context, text) == 1
    context
  end

  step "Claude is streaming a reply to a turn", context do
    title = "Streaming reply"

    context =
      context
      |> World.create_thread(title, nil, %{
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-opus-4-6"}
      })
      |> Map.put(:current, title)

    {{:ok, _}, context} = World.send_message(context, title, "stream halfway")
    World.await_thread(context, title, &(cut_reply(&1)["streaming"] == true))
    Map.put(context, :working_run, running_run(context)["id"])
  end

  step "the user steers the running turn and cuts off that streaming reply", context do
    {{:ok, _}, context} =
      World.send_message(context, World.current(context), "stop there", %{
        "deliveryIntent" => "steer",
        "dispatchMode" => %{"type" => "steer_active"}
      })

    steered_into_working_run(context, "stop there")
  end

  # The turn goes on to its own answer, which is whole.
  step "the cut-off Claude reply is marked as interrupted", context do
    title = World.current(context)
    World.await_runs(context, title, ["completed"])
    state = World.stream(context, title)
    assert %{"status" => "interrupted", "streaming" => false} = cut_reply(state)

    assert %{"status" => "completed"} =
             state
             |> StreamState.list("turn-item")
             |> Enum.find(&(&1["type"] == "assistant_message" and &1["text"] =~ "steered: "))

    context
  end

  # A finished turn shows "shared.png", and a fork of it holds a copy of its own.
  step "a queued message carries a unique attachment and another attachment also shown in thread history or a live fork",
       context do
    title = "Shared attachment"

    context =
      context
      |> World.create_thread(title, nil, %{
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
      })
      |> Map.put(:current, title)

    {shared, context} = upload(context, "shared.png")

    {{:ok, _}, context} =
      World.send_message(context, title, "look at this", %{"attachments" => [shared]})

    World.await_runs(context, title, ["completed"])
    [shared] = attachments(context, context.last_message_id)
    context = World.fork(context, title, 1, "Fork")
    assert {:ok, _} = context.reply

    {{:ok, _}, context} = World.send_message(context, title, "wait for it")
    World.await_runs(context, title, ["completed", "running"])
    {unique, context} = upload(context, "unique.png")

    {{:ok, _}, context} =
      World.send_message(context, title, "and these", %{"attachments" => [unique, shared]})

    [unique, ^shared] = attachments(context, context.last_message_id)
    assert File.exists?(HalC2.Attachments.path(unique))
    Map.merge(context, %{unique: HalC2.Attachments.path(unique), shared: shared})
  end

  step "the user saves an edit that removes both attachments from the queued message", context do
    context =
      queue_command(context, "queued-run.edit", queued_run(context, "and these"), %{
        "text" => "never mind these",
        "attachments" => []
      })

    assert attachments(context, context.last_message_id) == []
    context
  end

  step "the unique attachment file is scheduled for cleanup and removed", context do
    refute File.exists?(context.unique)
    context
  end

  step "the attachment still referenced by thread history or a live fork is kept", context do
    forked =
      for message <- StreamState.list(World.stream(context, "Fork"), "message"),
          attachment <- message["attachments"] || [],
          do: attachment

    assert [%{"name" => "shared.png"}] = forked

    for attachment <- [context.shared | forked],
        do: assert(File.read!(HalC2.Attachments.path(attachment)) == "shared.png")

    context
  end

  # The follow-up setting is the client's: with it on steer, a message sent during a turn
  # goes out as the desktop's composer sends it (`deliveryIntent` steer), and the MC
  # decides whether the running turn can take it.
  step "follow-ups steer", context do
    Map.put(context, :send_message, fn context, text ->
      {{:ok, _}, context} =
        World.send_message(context, World.current(context), text, %{
          "deliveryIntent" => "steer",
          "dispatchMode" => %{"type" => "start_immediately"}
        })

      context
    end)
  end

  # Claude compacts the conversation by itself in the middle of a turn: the turn's text
  # is no `/compact`, and the fake Claude reports a compaction (status compacting) and
  # stays at it, as it does when the context fills up.
  step "the running turn is compacting its context on its own", context do
    title = "Claude thread"

    context =
      World.create_thread(context, title, nil, %{
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "sonnet"}
      })

    {{:ok, _}, context} = World.send_message(context, title, "compact, then wait")

    World.await_thread(context, title, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(&1["type"] == "compaction" and &1["status"] == "running")
      )
    end)

    context = Map.put(context, :current, title)
    Map.put(context, :working_run, running_run(context)["id"])
  end

  # Claude answers a steer "steered: <text>" in the turn it cut short.
  step "{string} steers the running turn", %{args: [text]} = context do
    steered_into_working_run(context, text)
  end

  step "it is not queued as a turn of its own", context do
    title = World.current(context)
    assert World.queued(context, title) == []
    assert [%{"id" => id}] = World.runs(context, title)
    assert id == context.working_run
    context
  end

  # --- helpers ---------------------------------------------------------------------

  # The fake answers a steer "steered: <text>" in the turn it reached; the user's message
  # belongs to the run that was working when it was sent.
  defp steered_into_working_run(context, text) do
    title = World.current(context)

    state =
      World.await_thread(context, title, fn state ->
        state
        |> StreamState.list("message")
        |> Enum.any?(&(&1["role"] == "assistant" and &1["text"] =~ "steered: #{text}"))
      end)

    user =
      state
      |> StreamState.list("message")
      |> Enum.find(&(&1["role"] == "user" and &1["text"] == text))

    assert user["runId"] == context.working_run
    context
  end

  defp running_run(context) do
    run =
      context
      |> World.runs(World.current(context))
      |> Enum.find(&(&1["status"] == "running"))

    assert run, "no running turn"
    run
  end

  defp interrupt(context) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, World.current(context)),
        "runId" => running_run(context)["id"]
      })
  end

  defp queue_texts(context),
    do: context |> World.queued(World.current(context)) |> Enum.map(&elem(&1, 0))

  defp queued_run(context, text) do
    {_, run} = context |> World.queued(World.current(context)) |> List.keyfind!(text, 0)
    run
  end

  defp queue_all(context, texts) do
    Enum.reduce(texts, context, fn text, context ->
      {{:ok, _}, context} = World.send_message(context, World.current(context), text)
      context
    end)
  end

  defp held_queue(context, texts) do
    context = queue_all(context, texts)
    context = %{context | mc: HalC2.Test.Mc.restart(context.mc), clients: %{}}
    held = List.duplicate("queued", length(texts))
    World.await_runs(context, World.current(context), ["interrupted" | held])
    assert Enum.all?(World.queued(context, World.current(context)), &elem(&1, 1)["queueHeld"])
    context
  end

  defp promote(context) do
    working = running_run(context)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "queued-message.promote-to-steer",
        "threadId" => World.thread_id(context, World.current(context)),
        "queuedRunId" => context.queued_run["id"],
        "targetRunId" => working["id"]
      })

    Map.put(context, :working_run, working["id"])
  end

  defp steer(context, text, selection) do
    {{:ok, _}, context} =
      World.send_message(context, World.current(context), text, %{
        "deliveryIntent" => "steer",
        "dispatchMode" => %{"type" => "steer_active"},
        "modelSelection" => selection
      })

    context
  end

  # How many times the conversation a client shows holds the user's message `text`.
  defp shown(context, text) do
    resolve = fn id -> HalC2.Streams.Server.state(HalC2.Streams.ensure(id)) end

    context
    |> World.stream(World.current(context))
    |> HalC2.Projection.Timeline.visible_items(resolve)
    |> Enum.count(&(&1["type"] == "user_message" and &1["text"] == text))
  end

  defp cut_reply(state) do
    state
    |> StreamState.list("turn-item")
    |> Enum.find(&(&1["type"] == "assistant_message" and &1["text"] =~ "Half an answer"))
  end

  defp attachments(context, message_id) do
    state = World.stream(context, World.current(context))
    StreamState.get(state, "message")[message_id]["attachments"]
  end

  # An uploaded image whose bytes are its name.
  defp upload(context, name) do
    {%{"attachmentId" => id, "relativeUrl" => "/api/attachments/upload/" <> token}, context} =
      World.call!(context, "attachments.createUploadUrl", %{
        "type" => "image",
        "name" => name,
        "mimeType" => "image/png",
        "sizeBytes" => byte_size(name)
      })

    :ok = HalC2.Attachments.store(token, name)

    {%{
       "type" => "image",
       "id" => id,
       "name" => name,
       "mimeType" => "image/png",
       "sizeBytes" => byte_size(name)
     }, context}
  end

  defp queue_command(context, type, run, fields) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(
        Map.merge(
          %{
            "type" => type,
            "threadId" => World.thread_id(context, World.current(context)),
            "runId" => run["id"]
          },
          fields
        )
      )

    context
  end
end
