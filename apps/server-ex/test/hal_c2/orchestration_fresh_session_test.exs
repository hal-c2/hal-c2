defmodule HalC2.OrchestrationFreshSessionTest do
  # A message sent as a fresh session (`freshSession`), beside the scenarios of
  # features/threads/fresh-sessions.feature: what the queue's own commands do to one, what
  # comes after it, and one that never reached the agent.
  use ExUnit.Case, async: false

  alias HalC2.Orchestration.Handoff
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Build"
  @fresh %{"freshSession" => true}
  @queued %{"dispatchMode" => %{"type" => "queue_after_active"}}
  @ended ~w(completed failed interrupted cancelled rolled_back)

  setup %{tmp_dir: dir} do
    claude = Path.join(dir, "claude")
    File.mkdir_p!(claude)

    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()

    World.put_os_env("CLAUDE_CONFIG_DIR", claude)
    World.put_os_env("FAKE_SESSIONS", "1")
    World.put_os_env("FAKE_CLAUDE_PROCESS_IDS", "1")
    World.put_os_env("FAKE_CODEX_INPUT_LOG", Path.join(context.mc.home, "codex-inputs.jsonl"))
    context = World.log_claude_prompts(context)

    context = World.launch_on(context, @thread, "claudeAgent", "repeat one")
    World.await_latest_run(context, @thread, "completed")
    {:ok, context: context}
  end

  describe "in the queue" do
    setup %{context: context} do
      context = World.dispatch_message(context, @thread, "hold the turn")
      assert {:ok, _} = context.reply
      World.await_latest_run(context, @thread, "running")
      {:ok, context: context}
    end

    # What was queued before it runs in the new conversation, so behind it; two of them
    # start in the order they were sent.
    test "it goes ahead of what waits, behind the fresh sessions there", %{context: context} do
      for {text, fields} <- [
            {"repeat a", %{}},
            {"repeat first", @fresh},
            {"repeat b", %{}},
            {"repeat second", @fresh},
            {"repeat c", %{}}
          ],
          do: queue(context, text, fields)

      assert queued(context) == [
               "repeat first",
               "repeat second",
               "repeat a",
               "repeat b",
               "repeat c"
             ]

      release(context)
      [one, held, first, second | rest] = conversations(context)
      assert one == held
      assert length(Enum.uniq([one, first, second])) == 3
      assert rest == [second, second, second]
      assert handed(context) == []
    end

    test "deleted, no fresh session starts", %{context: context} do
      queue(context, "repeat a")
      queue(context, "repeat fresh", @fresh)
      command(context, "queued-run.cancel", "repeat fresh")

      release(context)
      assert [one, one, one] = conversations(context)
      assert List.last(World.claude_prompts(context)) == "repeat a"
    end

    test "edited, it is still one", %{context: context} do
      queue(context, "repeat fresh", @fresh)
      command(context, "queued-run.edit", "repeat fresh", %{"text" => "repeat edited"})

      release(context)
      assert [one, one, new] = conversations(context)
      assert new != one
      assert List.last(World.claude_prompts(context)) == "repeat edited"
    end

    test "moved back, what is ahead of it runs in the old conversation", %{context: context} do
      for text <- ["repeat a", "repeat b"], do: queue(context, text)
      queue(context, "repeat fresh", @fresh)

      command(context, "queued-run.reorder", "repeat fresh", %{
        "beforeRunId" => run(context, "repeat b")["id"]
      })

      assert queued(context) == ["repeat a", "repeat fresh", "repeat b"]

      release(context)
      assert [one, one, one, new, new] = conversations(context)
      assert new != one
    end

    # A fresh session cannot be steered in, so the turn stops for it, as for `/compact`.
    test "sent now, the running turn stops and it runs next", %{context: context} do
      active = run(context, "hold the turn")["id"]
      queue(context, "repeat a")
      queue(context, "repeat b")
      queue(context, "repeat fresh", @fresh)

      command(context, "queued-run.reorder", "repeat fresh", %{"beforeRunId" => nil})
      assert queued(context) == ["repeat a", "repeat b", "repeat fresh"]

      # Claude answers the stop only once released, so the send goes on with it held.
      HalC2.Test.Env.put_app(:runtime_stop_budget_ms, 50)

      assert {:ok, _} =
               dispatch(context, "queued-message.promote-to-steer", %{
                 "queuedRunId" => run(context, "repeat fresh")["id"],
                 "targetRunId" => active
               })

      release(context)
      assert run(context, "hold the turn")["status"] == "interrupted"

      assert Enum.drop(World.claude_prompts(context), 2) == [
               "repeat fresh",
               "repeat a",
               "repeat b"
             ]

      assert [one, one, a, b, new] = conversations(context)
      assert [a, b] == [new, new]
      assert new != one
    end

    test "it is never steered into the running turn", %{context: context} do
      for steer <- [
            %{"deliveryIntent" => "steer"},
            %{"dispatchMode" => %{"type" => "steer_active"}}
          ] do
        assert {:error, "A fresh session starts with a turn of its own." <> _, _} =
                 say(context, "start over", Map.merge(@fresh, steer)).reply
      end

      release(context)
      assert World.claude_prompts(context) == ["repeat one", "hold the turn"]
      assert [_, _] = runs(state(context))
    end
  end

  # Queued, nobody is there to be told: the queue waits, as it does for work on an
  # instance the thread leaves, until the user resumes it.
  test "one queued waits for the background work of the conversation it would end",
       %{context: context} do
    say(context, "only the command in the background, and hold the turn")
    World.await_latest_run(context, @thread, "running")
    queue(context, "repeat fresh", @fresh)
    queue(context, "repeat a")
    open_gate(context)

    World.await_state(context, @thread, fn state ->
      match?([_, _, %{"status" => "queued", "queueHeld" => true} | _], runs(state))
    end)

    assert queued(context) == ["repeat fresh", "repeat a"]
    finish_background_work(context)
    assert {:ok, _} = dispatch(context, "queue.resume")
    settled(context)
    assert [one, new, new] = conversations(context)
    assert new != one
  end

  # One that was refused changed nothing, so it has its fresh session still to start.
  test "one refused for background work is fresh when it is resumed", %{context: context} do
    say(context, "only the command in the background")
    settled(context)
    say(context, "repeat fresh", @fresh)
    settled(context)

    assert %{"status" => "failed"} = refused = run(context, "repeat fresh")
    refute refused["freshSession"]
    finish_background_work(context)

    assert %{reply: {:ok, _}} =
             say(context, "", %{"manualContinuationOfRunId" => refused["id"]})

    settled(context)
    assert %{"status" => "completed", "freshSession" => true} = List.last(runs(state(context)))
    assert [one, new] = conversations(context)
    assert new != one
    assert handed(context) == []
  end

  # Claude was never asked, so what it was to answer goes with the next message, and
  # nothing from before it does.
  test "one Claude could not be started for leaves the thread at it", %{context: context} do
    [old] = conversations(context)
    claude = Application.get_env(:hal_c2, :claude_command)
    on_exit(fn -> Application.put_env(:hal_c2, :claude_command, claude) end)
    Application.put_env(:hal_c2, :claude_command, [Path.join(context.mc.home, "no-claude")])

    say(context, "repeat fresh", @fresh)
    settled(context)
    assert %{"status" => "failed", "freshSession" => true} = run(context, "repeat fresh")
    assert [%{"lastRunOrdinal" => 0}] = World.entities(context, @thread, "provider-thread")

    Application.put_env(:hal_c2, :claude_command, claude)
    say(context, "repeat next")
    settled(context)
    assert List.last(conversations(context)) not in [nil, old]
    assert [prompt] = handed(context)
    assert prompt =~ "User: repeat fresh"
    refute prompt =~ "repeat one"
  end

  # The child was delegated before the fresh session; its result is only a message.
  test "a delegated task's result is all the new conversation gets of it", %{context: context} do
    say(context, "repeat fresh", @fresh)
    settled(context)

    say(context, "repeat the result", %{
      "createdBy" => "system",
      "creationSource" => "server",
      "dispatchMode" => %{"type" => "queue_after_active"},
      "delegatedCompletion" => %{
        "parentRunId" => run(context, "repeat one")["id"],
        "taskIds" => ["task-1"],
        "acceptedAt" => nil
      }
    })

    settled(context)
    assert [one, new, new] = conversations(context)
    assert new != one
    assert handed(context) == []
  end

  test "a fork made after it takes only what came since", %{context: context} do
    say(context, "repeat fresh", @fresh)
    settled(context)

    for {instance, model} <- [{"claudeAgent", "claude-haiku-4-5"}, {"codex", "gpt-5.4"}] do
      selection = %{"instanceId" => instance, "model" => model}
      context = World.fork_thread(context, @thread, instance, %{"modelSelection" => selection})
      World.dispatch_message(context, instance, "go on", %{"modelSelection" => selection})
      World.await_latest_run(context, instance, "completed")
    end

    # Claude goes on in a copy of its session; Codex is handed the turns since.
    assert List.last(World.claude_prompts(context)) == "go on"
    assert [prompt] = codex_prompts(context)
    assert prompt =~ "User: repeat fresh"
    refute prompt =~ "repeat one"
  end

  test "it stays the thread's start after a rewind to a later turn, not to an earlier one",
       %{context: context} do
    say(context, "repeat fresh", @fresh)
    settled(context)
    for text <- ["repeat three", "repeat four"], do: context |> say(text) |> settled()

    for {ordinal, says, not_said} <- [
          {3, ["repeat fresh", "repeat three"], ["repeat one", "repeat four"]},
          {1, ["repeat one"], ["repeat fresh", "repeat three", "repeat four"]}
        ] do
      assert {:ok, _} =
               World.rollback(context, @thread, ordinal, %{"restoreFiles" => false}).reply

      settled(context)
      context = World.fork_thread(context, @thread, "to #{ordinal}", codex())
      World.dispatch_message(context, "to #{ordinal}", "go on", codex())
      World.await_latest_run(context, "to #{ordinal}", "completed")

      prompt = List.last(codex_prompts(context))
      for text <- says, do: assert(prompt =~ "User: #{text}")
      for text <- not_said, do: refute(prompt =~ text)
    end
  end

  # A scheduled task's fresh session that main's version ran says nothing of it: later
  # runs are handed the thread as they were then.
  test "a run from before the field leaves the thread as it was", %{context: context} do
    say(context, "repeat fresh", @fresh)
    settled(context)
    %{"id" => id} = run = run(context, "repeat fresh")
    World.put_entity(context, @thread, "run", id, %{"s" => Map.put(run, "freshSession", nil)})

    say(context, "go on", codex())
    settled(context)
    assert [prompt] = codex_prompts(context)
    assert prompt =~ "User: repeat one"
    assert prompt =~ "User: repeat fresh"
  end

  test "a pending fork refuses it, and the fork still takes its history over",
       %{context: context} do
    context = World.fork_thread(context, @thread, "fork")
    before = World.state(context, "fork")
    context = World.dispatch_message(context, "fork", "start over", @fresh)
    assert {:error, "This fork has not taken over its history yet" <> _, _} = context.reply

    for kind <- ~w(run message context-transfer),
        do: assert(World.entities(context, "fork", kind) == StreamState.list(before, kind))

    assert is_binary(Handoff.fresh_refusal(before))

    World.dispatch_message(context, "fork", "go on")
    World.await_latest_run(context, "fork", "completed")
    assert {:ok, _} = World.dispatch_message(context, "fork", "start over", @fresh).reply
  end

  # --- helpers ------------------------------------------------------------------------

  defp codex, do: %{"modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}}

  defp say(context, text, fields \\ %{}),
    do: World.dispatch_message(context, @thread, text, fields)

  defp queue(context, text, fields \\ %{}),
    do: assert({:ok, _} = say(context, text, Map.merge(@queued, fields)).reply)

  defp dispatch(context, type, fields \\ %{}) do
    %{"type" => type, "threadId" => World.thread_id(context, @thread)}
    |> Map.merge(fields)
    |> HalC2.Orchestration.dispatch()
  end

  # A command on the queued message that reads `text`.
  defp command(context, type, text, fields \\ %{}) do
    fields = Map.put(fields, "runId", run(context, text)["id"])
    assert {:ok, _} = dispatch(context, type, fields)
  end

  defp state(context), do: World.state(context, @thread)
  defp runs(state), do: state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])
  defp run(context, text), do: World.run_for(context, @thread, text)
  defp queued(context), do: context |> World.queued(@thread) |> Enum.map(&elem(&1, 0))

  # The held turn answers, and the queue behind it runs out.
  defp release(context) do
    open_gate(context)
    settled(context)
  end

  defp open_gate(context) do
    gate = Path.join(context.mc.home, "gate")
    File.mkdir_p!(gate)
    File.write!(Path.join(gate, "turn-released"), "")
  end

  defp settled(context) do
    ended? = &Enum.all?(runs(&1), fn run -> run["status"] in @ended end)
    World.await_state(context, @thread, ended?, 30_000)
  end

  # The provider's name for the conversation each run's turn was in, in the runs' order,
  # leaving out those that say none: a turn that left background work running does not.
  defp conversations(context) do
    turns = World.entities(context, @thread, "provider-turn")

    for %{"activeAttemptId" => attempt} = run <- runs(state(context)),
        run["status"] != "cancelled",
        native =
          Enum.find_value(
            turns,
            &(&1["runAttemptId"] == attempt && get_in(&1, ["nativeThreadRef", "nativeId"]))
          ),
        do: native
  end

  # The prompts Claude was sent with some of the thread's history.
  defp handed(context),
    do: Enum.filter(World.claude_prompts(context), &(&1 =~ "conversation_history"))

  # Each turn's message behind the history Codex was given ahead of it.
  defp codex_prompts(context) do
    for input <- World.provider_inputs(context, ".whole"),
        do: Enum.map_join(input, "\n", &(&1["text"] || ""))
  end

  defp finish_background_work(context) do
    [%{"id" => id} = work] =
      for %{"type" => "command_execution", "status" => "running"} = item <-
            World.entities(context, @thread, "turn-item"),
          do: item

    World.put_entity(context, @thread, "turn-item", id, %{
      "s" => Map.put(work, "status", "completed")
    })
  end
end
