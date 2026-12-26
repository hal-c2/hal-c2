defmodule HalC2.Steps.Threads.FreshSessions do
  @moduledoc """
  Steps for the MC's scenarios of `features/threads/fresh-sessions.feature`. Its thread runs
  on the fake Claude (`test/support/fake_claude.py`), whose every prompt is logged; "hold the
  turn" has it answer once the turn is released.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Orchestration.Handoff
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @models %{"codex" => "gpt-5.4", "claudeAgent" => "claude-haiku-4-5"}
  @fresh %{"freshSession" => true}
  @ended ~w(completed failed interrupted)

  # --- arranging ----------------------------------------------------------------------

  step "{string} has several finished turns", %{args: [thread]} = context do
    context = claude(context)

    context =
      Enum.reduce(["repeat one", "repeat two", "repeat three"], context, &run(&2, thread, &1))

    Map.merge(context, %{
      earlier: World.runs(context, thread),
      messages: World.entities(context, thread, "message"),
      old_session: session(context, thread)
    })
  end

  # The fresh session's turn is still running, for what is to be queued behind it.
  step "{string} ran on Codex, then on Claude, and then started a fresh session on Claude",
       %{args: [thread]} = context do
    context
    |> claude()
    |> switch(thread, "codex")
    |> run(thread, "repeat on Codex")
    |> switch(thread, "claudeAgent")
    |> run(thread, "repeat on Claude")
    |> start(thread, "hold the turn", @fresh)
  end

  step "{string} is working with {string} queued", %{args: [thread, text]} = context do
    context
    |> claude()
    |> start(thread, "hold the turn")
    |> World.queue_message(thread, text)
  end

  # A fork of the thread did work and was merged back, which waits for the next message.
  step "a merge back into {string} is pending", %{args: [thread]} = context do
    context =
      context
      |> claude()
      |> run(thread, "repeat one")
      |> World.fork_thread(thread, "fork")
      |> run("fork", "repeat fork work")

    context =
      World.command(context, %{
        "type" => "thread.merge_back",
        "sourceThreadId" => World.thread_id(context, "fork"),
        "targetThreadId" => World.thread_id(context, thread),
        "sourcePoint" => %{"type" => "latest_stable"},
        "createdBy" => "user"
      })

    assert {:ok, _} = context.reply
    assert [%{"status" => "pending"}] = merge_backs(context, thread)
    context
  end

  step "an agent in {string} may write to {string}", %{args: [caller, thread]} = context do
    context = context |> claude() |> run(thread, "repeat one")

    context =
      context
      |> World.create_thread(caller, nil, %{
        "modelSelection" => %{"instanceId" => "codex", "model" => @models["codex"]}
      })
      |> World.add_run(caller, "running")

    World.await_row(World.thread_id(context, caller), &(&1["activeRunId"] != nil))
    context
  end

  # --- acting -------------------------------------------------------------------------

  # As a client sends it: with no mode, a message steers the turn that runs.
  step "a message is sent to {string} as a fresh session", %{args: [thread]} = context do
    before = World.state(context, thread)

    context
    |> World.dispatch_message(thread, "start over on the billing bug", @fresh)
    |> Map.merge(%{thread: thread, before: before})
  end

  step "it sends {string} to {string} as a fresh session", %{args: [text, thread]} = context do
    assert {:ok, result} =
             World.mcp_tool(context, "Plan billing", "hal_c2_thread_send", %{
               "threadId" => World.thread_id(context, thread),
               "message" => text,
               "freshSession" => true
             })

    Map.merge(context, %{mcp_result: result, sent_text: text})
  end

  step "the user switches {string} back to Codex", %{args: [thread]} = context do
    context |> release(thread) |> switch(thread, "codex") |> run(thread, "Carry on")
  end

  # Claude went down, and the new process finds no such session.
  step "the agent's session is lost and restarted", context do
    thread = context.current
    context = release(context, thread)
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, thread))
    ref = Process.monitor(runtime)
    :ok = DynamicSupervisor.terminate_child(HalC2.Plugins.sessions("claudeAgent"), runtime)
    assert_receive {:DOWN, ^ref, :process, ^runtime, _}
    File.rm_rf!(Path.join(context.claude_dir, "projects"))
    lost = native(context, thread, World.latest_run(context, thread))
    context = run(context, thread, "Carry on")
    assert native(context, thread, World.latest_run(context, thread)) not in [nil, lost]
    context
  end

  step "a message queued behind the fresh session runs", context do
    context |> World.queue_message(context.current, "Carry on") |> release(context.current)
  end

  # --- what happened --------------------------------------------------------------------

  step "the agent starts a new conversation with none of the earlier turns handed over",
       context do
    assert {:ok, _} = context.reply
    run = World.await_latest_run(context, context.thread, "completed")
    assert %{"freshSession" => true, "ordinal" => 4} = run
    assert List.last(World.claude_prompts(context)) == "start over on the billing bug"

    assert [old] =
             context.earlier |> Enum.map(&native(context, context.thread, &1)) |> Enum.uniq()

    assert is_binary(old)
    assert native(context, context.thread, run) not in [nil, old]
    context
  end

  step "the thread keeps its earlier turns in its history", context do
    runs = World.runs(context, context.thread)
    assert Enum.take(runs, 3) == context.earlier

    # Each earlier message and answer as it was, and the fresh one after them.
    assert length(context.messages) == 6
    messages = World.entities(context, context.thread, "message")
    assert context.messages -- messages == []

    assert [%{"text" => "start over on the billing bug"}] =
             Enum.filter(messages -- context.messages, &(&1["role"] == "user"))

    context
  end

  # With no work in it, the first session went as the fresh one started. One with work is
  # left alone, and goes with the fresh session sent once that is done.
  step "the old Claude session is released once its background work is done", context do
    thread = context.thread
    first = context.old_session
    assert_receive {:DOWN, _, :process, ^first, _}

    context = run(context, thread, "only the command in the background")
    busy = session(context, thread)

    [%{"nativeThreadRef" => %{"nativeId" => conversation}}] =
      World.entities(context, thread, "provider-thread")

    [work] = working(context, thread)

    context = run(context, thread, "start over again", @fresh)
    refused = World.latest_run(context, thread)
    assert %{"status" => "failed"} = refused
    refute refused["freshSession"]
    assert failure(context, thread, refused) == Handoff.left_busy_refusal()["message"]
    assert Process.alive?(busy)
    refute_received {:DOWN, _, :process, ^busy, _}
    assert [%{"id" => id}] = working(context, thread)
    assert id == work["id"]

    context =
      context
      |> World.put_entity(thread, "turn-item", id, %{
        "s" => Map.put(work, "status", "completed")
      })
      |> run(thread, "start over again", @fresh)

    run = World.latest_run(context, thread)
    assert %{"status" => "completed", "freshSession" => true} = run
    assert native(context, thread, run) not in [nil, conversation]
    assert_receive {:DOWN, _, :process, ^busy, _}
    context
  end

  step "the agent is given only the turns since the fresh session", context do
    thread = context.current
    run = World.await_latest_run(context, thread, "completed")
    assert %{"ordinal" => 4, "providerInstanceId" => instance} = run
    fresh = World.runs(context, thread) |> Enum.find(&(&1["ordinal"] == 3))
    assert fresh["freshSession"]
    assert Enum.at(World.claude_prompts(context), 1) == "hold the turn"

    prompt =
      if instance == "codex",
        do: hd(List.last(World.codex_requests(context, "turn/start"))["input"])["text"],
        else: List.last(World.claude_prompts(context))

    # In the fresh session's own conversation it has them, and is handed nothing.
    if native(context, thread, run) == native(context, thread, fresh) do
      assert prompt == "Carry on"
    else
      assert Regex.scan(~r/^## Run (\d+)/m, prompt, capture: :all_but_first) == [["3"]]
      assert prompt =~ "User: hold the turn\n"
      refute prompt =~ "repeat on"
      assert String.ends_with?(prompt, "\n\nCarry on")
    end

    # Codex goes on in a conversation of its own, not the one from before.
    if instance == "codex" do
      first = World.runs(context, thread) |> Enum.find(&(&1["ordinal"] == 1))
      assert native(context, thread, run) not in [nil, native(context, thread, first)]
    end

    context
  end

  step "the fresh message waits for the current turn instead of steering it", context do
    assert {:ok, _} = context.reply
    thread = context.thread
    state = World.state(context, thread)

    [message] =
      for %{"text" => "start over on the billing bug"} = m <- StreamState.list(state, "message"),
          do: m

    assert %{"freshSession" => true, "runId" => id} = message
    assert %{"status" => "queued"} = state.entities["run"][id]
    assert %{"status" => "running"} = state.entities["run"][context.running]
    Map.put(context, :fresh, id)
  end

  step "{string} runs in the new conversation after it", %{args: [text]} = context do
    thread = context.thread
    context = release(context, thread)

    assert World.claude_prompts(context) ==
             ["hold the turn", "start over on the billing bug", text]

    runs = World.state(context, thread).entities["run"]
    [queued] = context.queued
    assert %{"status" => "completed", "freshSession" => true} = runs[context.fresh]
    assert runs[queued]["status"] == "completed"
    refute runs[queued]["freshSession"]

    [old, new, after_it] =
      for id <- [context.running, context.fresh, queued], do: native(context, thread, runs[id])

    assert is_binary(old)
    assert new not in [nil, old]
    assert after_it == new
    context
  end

  step "it is refused with the reason", context do
    assert {:error, message, _} = context.reply
    assert message =~ "Work merged back into this thread waits for its next message"
    assert message =~ "Send a message first, then start the fresh session."

    for kind <- ~w(run message context-transfer) do
      assert World.entities(context, context.thread, kind) ==
               StreamState.list(context.before, kind)
    end

    assert [%{"status" => "pending"}] = merge_backs(context, context.thread)
    context
  end

  step "{string} starts a fresh session with that message", %{args: [thread]} = context do
    run = World.await_latest_run(context, thread, "completed")
    assert run["id"] == context.mcp_result["runId"]
    assert %{"freshSession" => true, "ordinal" => 2} = run
    assert World.claude_prompts(context) == ["repeat one", context.sent_text]
    [first | _] = World.runs(context, thread)
    assert native(context, thread, run) not in [nil, native(context, thread, first)]
    context
  end

  # --- helpers ----------------------------------------------------------------------------

  # The fake Claude, with its prompts logged, its sessions kept on disk, and names of their
  # own for its sessions and messages, as Claude Code has them.
  defp claude(context) do
    dir = Mc.tmp_dir(context.mc, "claude")
    World.put_os_env("CLAUDE_CONFIG_DIR", dir)
    World.put_os_env("FAKE_SESSIONS", "1")
    World.put_os_env("FAKE_CLAUDE_PROCESS_IDS", "1")
    context |> World.log_claude_prompts() |> Map.put(:claude_dir, dir)
  end

  # Sends `text` and waits until its run has ended.
  defp run(context, thread, text, extra \\ %{}) do
    ended = ended(World.state(context, thread))
    context = World.dispatch_message(context, thread, text, extra)
    assert {:ok, _} = context.reply
    World.await_state(context, thread, &(ended(&1) > ended), 30_000)
    Map.delete(context, :reply)
  end

  defp ended(state), do: state |> StreamState.list("run") |> Enum.count(&(&1["status"] in @ended))

  # Sends `text`, whose turn runs until it is released.
  defp start(context, thread, text, extra \\ %{}) do
    context = World.dispatch_message(context, thread, text, extra)
    assert {:ok, _} = context.reply
    run = World.await_latest_run(context, thread, "running", 30_000)
    context |> Map.delete(:reply) |> Map.put(:running, run["id"])
  end

  # The running turn answers, and the queue behind it runs out.
  defp release(context, thread) do
    gate = Path.join(context.mc.home, "gate")
    File.mkdir_p!(gate)
    File.write!(Path.join(gate, "turn-released"), "")

    World.await_state(
      context,
      thread,
      &Enum.all?(StreamState.list(&1, "run"), fn run -> run["status"] in @ended end),
      30_000
    )

    context
  end

  defp switch(context, thread, instance) do
    context =
      World.command(context, %{
        "type" => "provider.switch",
        "threadId" => World.thread_id(context, thread),
        "modelSelection" => %{"instanceId" => instance, "model" => @models[instance]}
      })

    assert {:ok, _} = context.reply
    Map.delete(context, :reply)
  end

  # The provider's name for the conversation a run's turn was in.
  defp native(context, thread, run) do
    context
    |> World.entities(thread, "provider-turn")
    |> Enum.find_value(fn turn ->
      if turn["runAttemptId"] == run["activeAttemptId"],
        do: get_in(turn, ["nativeThreadRef", "nativeId"])
    end)
  end

  # The process Claude's session runs in, watched for its end.
  defp session(context, thread) do
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, thread))
    %{session: session} = :sys.get_state(runtime)
    assert is_pid(session)
    Process.monitor(session)
    session
  end

  defp working(context, thread) do
    context
    |> World.entities(thread, "turn-item")
    |> Enum.filter(&(&1["type"] == "command_execution" and &1["status"] == "running"))
  end

  defp failure(context, thread, run) do
    context
    |> World.entities(thread, "turn-item")
    |> Enum.find_value(&(&1["runId"] == run["id"] and &1["failure"]["message"]))
  end

  defp merge_backs(context, thread) do
    context
    |> World.entities(thread, "context-transfer")
    |> Enum.filter(&(&1["type"] == "merge_back"))
  end
end
