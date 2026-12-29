defmodule HalC2.ClaudeSubagentTest do
  # A subagent's stream-json, recorded in the order Claude interleaves it with the
  # parent's: what it says, streams and runs goes to its own thread, never the turn.
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Survey"

  setup %{tmp_dir: dir} = tags do
    # An interrupt the fake never answers: the test plays Claude's answer to it.
    if tags[:hold_interrupt], do: World.put_env("FAKE_CLAUDE_HOLD_INTERRUPT", "1")
    World.put_env("FAKE_CLAUDE_STOP_TASKS", Path.join(dir, "stops"))

    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      # The fake leaves a turn that says "wait" open: the test plays Claude's side.
      |> World.launch_on(@thread, "claudeAgent", "wait for the survey")

    World.await_running(context, @thread)
    # The fake's own init for that prompt lands when it lands; wait for its receipt,
    # the session it names on the provider thread, so it never arrives between the
    # turns a test plays and waits with a wake there.
    World.await_value(context, @thread, fn state ->
      Enum.find(StreamState.list(state, "provider-thread"), & &1["nativeThreadRef"])
    end)

    {:ok, context: context}
  end

  test "a subagent's messages go to its thread while the parent's turn streams on",
       %{context: context} do
    side = &Map.put(&1, "parent_tool_use_id", "agent-1")

    for message <- [
          # The parent starts streaming its answer...
          stream("p1", {:start, "p1"}),
          stream("p1", {:block, 0}),
          stream("p1", {:delta, 0, "Asking a "}),
          # ...and calls a subagent, which streams and speaks under its tool call.
          assistant("p2", [tool_use("agent-1", "Agent", %{"prompt" => "Check the tests"})]),
          task("task_started", %{"prompt" => "Check the tests", "task_type" => "local_agent"}),
          side.(user("Check the tests")),
          side.(stream("s1", {:start, "s1"})),
          side.(stream("s1", {:block, 0})),
          side.(stream("s1", {:delta, 0, "Running"})),
          side.(
            assistant("s1", [
              %{"type" => "thinking", "thinking" => "Which tests?"},
              %{"type" => "text", "text" => "Running the tests"},
              tool_use("sub-bash", "Bash", %{"command" => "mix test"}),
              tool_use("sub-todo", "TodoWrite", %{"todos" => []})
            ])
          ),
          task("task_progress", %{"summary" => "Ran mix test"}),
          side.(user([result("sub-bash", "12 tests, 0 failures"), result("sub-todo", "ok")])),
          # A subagent this runtime never saw a call for: not this turn's.
          Map.put(
            assistant("x1", [%{"type" => "text", "text" => "Stray"}]),
            "parent_tool_use_id",
            "agent-gone"
          ),
          side.(assistant("s2", [%{"type" => "text", "text" => "The tests pass"}])),
          user([result("agent-1", "The tests pass")]),
          assistant("p3", [%{"type" => "text", "text" => "They pass"}]),
          %{
            "type" => "result",
            "subtype" => "success",
            "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
          }
        ],
        do: claude_says(context, message)

    World.await_runs(context, @thread, ["completed"])
    state = World.stream(context, @thread)
    items = StreamState.list(state, "turn-item")

    assert ["Asking a ", "They pass"] =
             items
             |> Enum.filter(&(&1["type"] == "assistant_message"))
             |> Enum.sort_by(& &1["ordinal"])
             |> Enum.map(& &1["text"])

    assert [] = Enum.filter(items, &(&1["type"] in ["command_execution", "reasoning"]))
    assert [] = StreamState.list(state, "plan")
    refute Enum.any?(items, &(&1["status"] == "running"))

    assert [%{"status" => "completed", "result" => "The tests pass", "childThreadId" => child}] =
             StreamState.list(state, "subagent")

    child = child |> HalC2.Streams.ensure() |> HalC2.Streams.Server.state()
    child_items = child |> StreamState.list("turn-item") |> Enum.sort_by(& &1["ordinal"])

    assert [
             {"user_message", "Check the tests"},
             {"reasoning", "Which tests?"},
             {"assistant_message", "Running the tests"},
             {"command_execution", "12 tests, 0 failures"},
             {"dynamic_tool", "ok"},
             {"reasoning", "Ran mix test"},
             {"assistant_message", "The tests pass"}
           ] = Enum.map(child_items, &{&1["type"], &1["output"] || &1["text"]})

    refute Enum.any?(child_items, &(&1["status"] == "running"))

    # Between turns a subagent's chatter is not Claude starting a turn by itself.
    claude_says(context, side.(assistant("s3", [%{"type" => "text", "text" => "Late"}])))
    assert %{turn: nil, wake: nil} = :sys.get_state(runtime(context))
    assert [%{}] = StreamState.list(World.stream(context, @thread), "run")
  end

  # Claude sends a complete message one block per event, all under the message's id.
  # Regression: a subagent's thinking then its text under one id crashed the runtime,
  # and with it the CLI and every background agent in it.
  test "each block of a message Claude sends one at a time is its own item",
       %{context: context} do
    side = &Map.put(&1, "parent_tool_use_id", "agent-1")
    pid = runtime(context)

    for message <- [
          stream("p1", {:start, "p1"}),
          event(%{
            "type" => "content_block_start",
            "index" => 0,
            "content_block" => %{"type" => "thinking", "thinking" => ""}
          }),
          assistant("p1", [%{"type" => "thinking", "thinking" => "Ask a subagent"}]),
          stream("p1", {:block, 1}),
          stream("p1", {:delta, 1, "Asking"}),
          assistant("p1", [%{"type" => "text", "text" => "Asking"}]),
          assistant("p1", [tool_use("agent-1", "Agent", %{"prompt" => "Check the tests"})]),
          side.(user("Check the tests")),
          side.(assistant("s1", [%{"type" => "thinking", "thinking" => "Which tests?"}])),
          side.(assistant("s1", [%{"type" => "text", "text" => "The tests pass"}])),
          user([result("agent-1", "The tests pass")]),
          %{"type" => "result", "subtype" => "success"}
        ],
        do: claude_says(context, message)

    World.await_runs(context, @thread, ["completed"])
    assert runtime(context) == pid

    texts = fn items ->
      items
      |> Enum.filter(&(&1["type"] in ["reasoning", "assistant_message"]))
      |> Enum.sort_by(& &1["ordinal"])
      |> Enum.map(&{&1["type"], &1["text"], &1["status"]})
    end

    state = World.stream(context, @thread)

    assert [
             {"reasoning", "Ask a subagent", "completed"},
             {"assistant_message", "Asking", "completed"}
           ] = texts.(StreamState.list(state, "turn-item"))

    [%{"childThreadId" => child}] = StreamState.list(state, "subagent")
    child = child |> HalC2.Streams.ensure() |> HalC2.Streams.Server.state()

    assert [
             {"reasoning", "Which tests?", "completed"},
             {"assistant_message", "The tests pass", "completed"}
           ] = texts.(StreamState.list(child, "turn-item"))
  end

  test "a subagent's answer shows once though Claude's tool result adds its agent id",
       %{context: context} do
    side = &Map.put(&1, "parent_tool_use_id", "agent-1")

    for message <- [
          assistant("p1", [tool_use("agent-1", "Agent", %{"prompt" => "Check the tests"})]),
          side.(user("Check the tests")),
          side.(assistant("s1", [%{"type" => "text", "text" => "The tests pass"}])),
          user([
            result("agent-1", [
              %{"type" => "text", "text" => "The tests pass"},
              %{"type" => "text", "text" => "agentId: a1b2c3 (for resuming this agent)"},
              %{"type" => "text", "text" => "<usage>total_tokens: 1200</usage>"}
            ])
          ]),
          %{"type" => "result", "subtype" => "success"}
        ],
        do: claude_says(context, message)

    World.await_runs(context, @thread, ["completed"])
    assert ["The tests pass"] = child_messages(context)
  end

  # Between turns a background subagent's messages wait with a wake for its run; its
  # delegate_task is refused there too, and its task's summary is not its answer.
  test "a background subagent between turns keeps its tool calls and its answer",
       %{context: context} do
    side = &Map.put(&1, "parent_tool_use_id", "agent-1")
    thread_id = World.thread_id(context, @thread)

    for message <- [
          assistant("p1", [
            tool_use("agent-1", "Agent", %{"prompt" => "Survey", "run_in_background" => true})
          ]),
          task("task_started", %{"prompt" => "Survey", "is_backgrounded" => true}),
          side.(user("Survey")),
          user([result("agent-1", "Async agent launched")]),
          %{"type" => "result", "subtype" => "success"}
        ],
        do: claude_says(context, message)

    World.await_runs(context, @thread, ["completed"])

    # The thread's stream held, the wake's run cannot start: its messages wait.
    stream = HalC2.Streams.ensure(thread_id)
    :sys.suspend(stream)

    try do
      claude_says(context, assistant("w1", [%{"type" => "text", "text" => "Checking in"}]))

      claude_says(
        context,
        side.(assistant("s1", [tool_use("call-1", "mcp__hal-c2__delegate_task", %{})]))
      )

      assert %{turn: nil, wake: %{buffer: [_, _]}} = :sys.get_state(runtime(context))
      assert HalC2.Claude.ThreadRuntime.subagent_tool?(thread_id, "call-1")
      refute HalC2.Claude.ThreadRuntime.subagent_tool?(thread_id, "call-other")
    after
      :sys.resume(stream)
    end

    for message <- [
          side.(assistant("s2", [%{"type" => "text", "text" => "Found three files"}])),
          task("task_notification", %{"status" => "completed", "summary" => "Agent completed"}),
          %{"type" => "result", "subtype" => "success"}
        ],
        do: claude_says(context, message)

    World.await_runs(context, @thread, ["completed", "completed"])
    assert ["Found three files"] = child_messages(context)

    assert [%{"status" => "completed", "result" => "Agent completed"}] =
             StreamState.list(World.stream(context, @thread), "subagent")
  end

  # Claude sends a start again under the uuid it had; a resume is a start of its own.
  test "a replayed start leaves a finished subagent finished, and a resume runs it again",
       %{context: context} do
    started = %{"uuid" => "start-1", "prompt" => "Survey", "is_backgrounded" => true}

    for message <- [
          assistant("p1", [
            tool_use("agent-1", "Agent", %{"prompt" => "Survey", "run_in_background" => true})
          ]),
          task("task_started", started),
          user([result("agent-1", "Async agent launched")]),
          task("task_notification", %{"status" => "completed", "summary" => "All surveyed"}),
          task("task_started", started)
        ],
        do: claude_says(context, message)

    assert %{work: work} = :sys.get_state(runtime(context))
    assert work == %{}

    assert [%{"id" => id, "status" => "completed", "result" => "All surveyed"}] =
             StreamState.list(World.stream(context, @thread), "subagent")

    claude_says(context, task("task_started", %{started | "uuid" => "start-2"}))
    assert %{work: %{"agent-1" => _}} = :sys.get_state(runtime(context))

    assert [%{"id" => ^id, "status" => "running"}] =
             StreamState.list(World.stream(context, @thread), "subagent")
  end

  # A Stop cuts short the tool calls a subagent has open, as it does the turn's own: they
  # end interrupted, whatever the subagent's own call then says (Upstream #29801).
  @tag :hold_interrupt
  test "a Stop ends the open tool call of a subagent interrupted though its own call errs",
       %{context: context} do
    side = &Map.put(&1, "parent_tool_use_id", "agent-1")

    for message <- [
          assistant("p1", [tool_use("agent-1", "Agent", %{"prompt" => "Check the tests"})]),
          task("task_started", %{"prompt" => "Check the tests", "task_type" => "local_agent"}),
          side.(user("Check the tests")),
          side.(assistant("s1", [tool_use("sub-bash", "Bash", %{"command" => "sleep 60"})]))
        ],
        do: claude_says(context, message)

    {child, "running"} = await_member_tool(context, &(&1 == "running"))
    stop(context)

    # Claude ends the subagent's call with an error it does not mark as the Stop's.
    claude_says(
      context,
      user([%{result("agent-1", "Interrupted") | "is_error" => true}])
    )

    assert await_member_tool(context, &(&1 != "running")) == {child, "interrupted"}

    assert subagent_status(context) == "failed"
  end

  test "a background subagent stopped between turns ends its open tool call interrupted",
       %{context: context} do
    side = &Map.put(&1, "parent_tool_use_id", "agent-1")

    for message <- [
          assistant("p1", [
            tool_use("agent-1", "Agent", %{"prompt" => "Survey", "run_in_background" => true})
          ]),
          task("task_started", %{"prompt" => "Survey", "is_backgrounded" => true}),
          side.(user("Survey")),
          side.(assistant("s1", [tool_use("sub-bash", "Bash", %{"command" => "sleep 60"})])),
          user([result("agent-1", "Async agent launched")]),
          %{"type" => "result", "subtype" => "success"}
        ],
        do: claude_says(context, message)

    World.await_runs(context, @thread, ["completed"])
    {child, "running"} = await_member_tool(context, &(&1 == "running"))
    stop(context)

    # The subagent ends cancelled, as Claude reports a task it stopped; its call ran.
    assert await_member_tool(context, &(&1 != "running")) == {child, "interrupted"}

    assert subagent_status(context) == "cancelled"
  end

  # Claude stops the one it is asked to; the end it says is the subagent's.
  test "stopping one background subagent ends it alone, its open tool call interrupted",
       %{context: context, tmp_dir: dir} do
    stops = stop_ends(dir, %{"task-agent-1" => %{"status" => "stopped"}})
    survey(context)
    {child, "running"} = await_member_tool(context, &(&1 == "running"))

    assert {:ok, %{"sequence" => _}} = stop_subagent(context)
    assert File.read!(stops) == "task-agent-1\n"
    assert subagent_status(context) == "cancelled"
    assert await_member_tool(context, &(&1 != "running")) == {child, "interrupted"}
    assert [%{"status" => "running"}] = World.runs(context, @thread)

    # It ended: another Stop of it has nothing to ask of Claude.
    assert {:ok, _} = stop_subagent(context)
    assert File.read!(stops) == "task-agent-1\n"
  end

  # No turn waits to hear of it, and Claude starts none for a task the user stopped.
  test "a subagent stopped between turns ends as Claude says, with no wake",
       %{context: context, tmp_dir: dir} do
    ends = %{"status" => "completed", "summary" => "All surveyed"}
    stop_ends(dir, %{"task-agent-1" => ends})
    survey(context)
    claude_says(context, %{"type" => "result", "subtype" => "success"})
    # A Claude that says when it is idle has its notices held for the turn answering them.
    idle = %{"type" => "system", "subtype" => "session_state_changed", "state" => "idle"}
    claude_says(context, idle)
    World.await_runs(context, @thread, ["completed"])

    assert {:ok, _} = stop_subagent(context)

    assert [%{"status" => "completed", "result" => "All surveyed"}] =
             StreamState.list(World.stream(context, @thread), "subagent")

    assert %{turn: nil, work: work, stopping: stopping} = :sys.get_state(runtime(context))
    assert {work, stopping} == {%{}, %{}}
  end

  # Its caller waits on, and Claude's answer is still to come.
  test "a stop that is out as the MC updates in place ends the subagent as Claude says",
       %{context: context} do
    survey(context)
    claude_says(context, %{"type" => "result", "subtype" => "success"})
    idle = %{"type" => "system", "subtype" => "session_state_changed", "state" => "idle"}
    claude_says(context, idle)
    World.await_runs(context, @thread, ["completed"])

    pid = runtime(context)
    [%{"id" => id}] = StreamState.list(World.stream(context, @thread), "subagent")
    {:ok, _, "task-agent-1"} = GenServer.call(pid, {:stop_subagent, id})
    :ok = :sys.suspend(pid)
    :ok = :sys.change_code(pid, HalC2.Claude.ThreadRuntime, nil, nil)
    :ok = :sys.resume(pid)

    ends = %{"status" => "completed", "summary" => "All surveyed"}
    claude_says(context, task("task_notification", ends))
    assert %{turn: nil, work: work, notices: []} = :sys.get_state(pid)
    assert work == %{}

    assert [%{"status" => "completed", "result" => "All surveyed"}] =
             StreamState.list(World.stream(context, @thread), "subagent")
  end

  test "a stop Claude does not confirm, or nobody can ask of it, leaves the subagent running",
       %{context: context, tmp_dir: dir} do
    World.put_app_env(:claude_stop_outcome_ms, 20)
    stops = stop_ends(dir, %{})
    survey(context)

    assert stop_subagent(context) ==
             {:error, "Claude subagent Stop was not confirmed by a native outcome."}

    assert File.read!(stops) == "task-agent-1\n"

    assert stop_subagent(context, %{"runId" => "run:another"}) ==
             {:error, "The requested native subagent cannot be stopped on this run."}

    assert [%{"status" => "running"}] =
             StreamState.list(World.stream(context, @thread), "subagent")

    assert %{stopping: stopping} = :sys.get_state(runtime(context))
    assert stopping == %{}
  end

  # Upstream #24254: the advisor runs at Anthropic. Its call and its result both come in
  # assistant messages, and the result's own type says whether it failed.
  test "an advisor call ends as its result says, the turn's own and a subagent's",
       %{context: context} do
    for message <- [
          assistant("p1", [tool_use("agent-1", "Agent", %{"prompt" => "Check the tests"})]),
          task("task_started", %{"prompt" => "Check the tests", "task_type" => "local_agent"})
        ],
        do: claude_says(context, message)

    for {prefix, side} <- [
          {"own", & &1},
          {"sub", &Map.put(&1, "parent_tool_use_id", "agent-1")}
        ],
        {id, content} <- [
          {"down", %{"type" => "advisor_tool_result_error", "error_code" => "overloaded"}},
          {"up", %{"type" => "advisor_result", "text" => "Looks right."}}
        ],
        tool = "srvtoolu_#{prefix}_#{id}",
        message <- [
          assistant("m-#{tool}", [
            %{"type" => "server_tool_use", "id" => tool, "name" => "advisor", "input" => %{}}
          ]),
          assistant("r-#{tool}", [
            %{"type" => "advisor_tool_result", "tool_use_id" => tool, "content" => content}
          ])
        ],
        do: claude_says(context, side.(message))

    ended = [
      {"advisor", "failed", "overloaded"},
      {"advisor", "completed", "Looks right."}
    ]

    assert World.await_state(context, @thread, &(advisor_calls(&1) == ended))
    [%{"childThreadId" => child}] = World.entities(context, @thread, "subagent")
    assert World.await_stream(child, &(advisor_calls(&1) == ended))
  end

  # The effort a call names is the subagent's from its start; its transcript, which may
  # name another, is not asked (upstream #29651).
  test "a subagent called with an effort keeps it", %{context: context, tmp_dir: dir} do
    World.put_os_env("CLAUDE_CONFIG_DIR", dir)

    for message <- [
          assistant("p1", [
            tool_use("agent-1", "Agent", %{
              "prompt" => "Survey",
              "effort" => "low",
              "model" => "claude-opus-5-5"
            })
          ]),
          task("task_started", %{"prompt" => "Survey", "task_type" => "local_agent"})
        ],
        do: claude_says(context, message)

    transcript(context, dir, %{"effort" => "max", "model" => "claude-haiku-4-5"})
    claude_says(context, user([result("agent-1", "Done")]))
    claude_says(context, %{"type" => "result", "subtype" => "success"})
    World.await_runs(context, @thread, ["completed"])

    assert %{"model" => "claude-opus-5-5", "options" => options} = child_selection(context)
    assert [%{"value" => "low"}] = Enum.filter(options, &(&1["id"] == "effort"))
  end

  # Its first reply says it, long before the subagent ends.
  test "the effort a running subagent works at shows from its first reply", %{
    context: context,
    tmp_dir: dir
  } do
    World.put_os_env("CLAUDE_CONFIG_DIR", dir)

    for message <- [
          assistant("p1", [
            tool_use("agent-1", "Agent", %{"prompt" => "Survey", "model" => "claude-opus-5-5"})
          ]),
          task("task_started", %{"prompt" => "Survey", "task_type" => "local_agent"})
        ],
        do: claude_says(context, message)

    _ = :sys.get_state(runtime(context))
    refute Enum.any?(child_selection(context)["options"] || [], &(&1["id"] == "effort"))

    transcript(context, dir, %{"effort" => "high", "model" => "claude-opus-5-5"})
    said = assistant("s1", [%{"type" => "text", "text" => "On it"}])
    claude_says(context, Map.put(said, "parent_tool_use_id", "agent-1"))
    _ = :sys.get_state(runtime(context))

    assert [%{"status" => "running"}] =
             StreamState.list(World.stream(context, @thread), "subagent")

    options = child_selection(context)["options"]
    assert [%{"value" => "high"}] = Enum.filter(options, &(&1["id"] == "effort"))
  end

  # Claude names no model as it launches one: its replies do.
  test "a subagent launched without a model shows the one its first reply names", %{
    context: context
  } do
    model = fn ->
      [subagent] = StreamState.list(World.stream(context, @thread), "subagent")
      {subagent["model"], child_selection(context)["model"]}
    end

    replies = fn id, model ->
      said = assistant(id, [%{"type" => "text", "text" => "On it"}])
      said = if model, do: put_in(said["message"]["model"], model), else: said
      claude_says(context, Map.put(said, "parent_tool_use_id", "agent-1"))
      _ = :sys.get_state(runtime(context))
    end

    for message <- [
          assistant("p1", [tool_use("agent-1", "Agent", %{"prompt" => "Survey"})]),
          task("task_started", %{"prompt" => "Survey", "task_type" => "local_agent"})
        ],
        do: claude_says(context, message)

    _ = :sys.get_state(runtime(context))
    {_, parents} = before = model.()
    assert before == {nil, parents}

    # Words Claude Code writes itself name no model.
    replies.("s0", "<synthetic>")
    assert model.() == before

    replies.("s1", "claude-haiku-4-5")
    assert model.() == {"claude-haiku-4-5", "claude-haiku-4-5"}

    replies.("s2", nil)
    replies.("s3", "claude-opus-4-6")
    assert model.() == {"claude-haiku-4-5", "claude-haiku-4-5"}
  end

  # The MC was updated while the subagent ran: what the runtime kept of it does not say
  # whether its model is still to come (review of hal-c2#4365).
  for {launched, shown} <- [{nil, "claude-haiku-4-5"}, {"claude-opus-4-6", "claude-opus-4-6"}] do
    test "a subagent of an older MC's, launched on #{launched || "no model"}, shows #{shown}", %{
      context: context
    } do
      input =
        Map.reject(%{"prompt" => "Survey", "model" => unquote(launched)}, &(elem(&1, 1) == nil))

      claude_says(context, assistant("p1", [tool_use("agent-1", "Agent", input)]))

      :sys.replace_state(runtime(context), fn state ->
        update_in(state.work["agent-1"], &Map.delete(&1, :model_unknown))
      end)

      said =
        put_in(
          assistant("s1", [%{"type" => "text", "text" => "On it"}])["message"]["model"],
          "claude-haiku-4-5"
        )

      claude_says(context, Map.put(said, "parent_tool_use_id", "agent-1"))
      _ = :sys.get_state(runtime(context))

      assert [%{"model" => unquote(shown)}] =
               StreamState.list(World.stream(context, @thread), "subagent")

      assert child_selection(context)["model"] == unquote(shown)
    end
  end

  # The reply may reach the transcript just after the task's end does (upstream #34848).
  test "an effort written after the subagent ended is read once more", %{
    context: context,
    tmp_dir: dir
  } do
    World.put_os_env("CLAUDE_CONFIG_DIR", dir)
    World.put_app_env(:claude_transcript_flush_ms, 3_600_000)

    for message <- [
          assistant("p1", [
            tool_use("agent-1", "Agent", %{"prompt" => "Survey", "model" => "claude-opus-5-5"})
          ]),
          task("task_started", %{"prompt" => "Survey", "task_type" => "local_agent"}),
          user([result("agent-1", "Done")]),
          %{"type" => "result", "subtype" => "success"}
        ],
        do: claude_says(context, message)

    World.await_runs(context, @thread, ["completed"])
    refute Enum.any?(child_selection(context)["options"] || [], &(&1["id"] == "effort"))

    transcript(context, dir, %{"effort" => "max", "model" => "claude-opus-5-5"})
    [sub] = StreamState.list(World.stream(context, @thread), "subagent")
    pid = runtime(context)

    # The second look, which the runtime's timer asks for.
    send(
      pid,
      {:subagent_transcript,
       %{
         sub: %{id: sub["id"], thread: sub["threadId"], child: sub["childThreadId"]},
         what: :effort,
         dir: dir,
         session: :sys.get_state(pid).session_id,
         task: "task-agent-1",
         instance: "claudeAgent",
         again: false
       }}
    )

    _ = :sys.get_state(pid)
    options = child_selection(context)["options"]
    assert [%{"value" => "max"}] = Enum.filter(options, &(&1["id"] == "effort"))
  end

  test "a command left in the background goes on showing its output between turns, and keeps it",
       %{context: context, tmp_dir: dir} do
    World.put_app_env(:claude_output_poll_ms, 3_600_000)
    pid = runtime(context)
    root = Path.join(dir, "claude-#{File.stat!(dir).uid}")
    :sys.replace_state(pid, &Map.put(&1, :output_root, root))
    session = :sys.get_state(pid).session_id
    folder = Path.join([root, "-work", session, "tasks"])
    File.mkdir_p!(folder)
    file = Path.join(folder, "task-bash.output")
    File.write!(file, "one\n")
    bash = %{"task_id" => "task-bash", "tool_use_id" => "bash-1"}

    for message <- [
          assistant("p1", [
            tool_use("bash-1", "Bash", %{"command" => "make", "run_in_background" => true})
          ]),
          task("task_started", Map.merge(bash, %{"task_type" => "local_bash"})),
          user([result("bash-1", "Command running in background with ID: task-bash")]),
          %{"type" => "result", "subtype" => "success"}
        ],
        do: claude_says(context, message)

    World.await_runs(context, @thread, ["completed"])

    item = fn ->
      World.stream(context, @thread)
      |> StreamState.list("turn-item")
      |> Enum.find(&(&1["type"] == "command_execution"))
    end

    %{"id" => id, "status" => "running"} = item.()
    tail = fn -> HalC2.Orchestration.CommandTail.get(World.thread_id(context, @thread), id) end

    [follower] = Map.values(:sys.get_state(pid).outputs)
    File.write!(file, "two\n", [:append])
    send(follower, :read)
    _ = :sys.get_state(follower)
    assert tail.() == "one\ntwo\n"

    File.write!(file, "three\n", [:append])
    ended = %{"status" => "completed", "summary" => "Build finished"}
    claude_says(context, task("task_notification", Map.merge(bash, ended)))
    _ = :sys.get_state(pid)
    assert %{"status" => "completed", "output" => "one\ntwo\nthree\n"} = item.()
    assert tail.() == nil
    assert :sys.get_state(pid).outputs == %{}
    refute Process.alive?(follower)
  end

  # A background subagent in the middle of a command, its parent's turn still open.
  defp survey(context) do
    for message <- [
          assistant("p1", [
            tool_use("agent-1", "Agent", %{"prompt" => "Survey", "run_in_background" => true})
          ]),
          task("task_started", %{"prompt" => "Survey", "is_backgrounded" => true}),
          user([result("agent-1", "Async agent launched")]),
          Map.put(
            assistant("s1", [tool_use("sub-bash", "Bash", %{"command" => "sleep 60"})]),
            "parent_tool_use_id",
            "agent-1"
          )
        ],
        do: claude_says(context, message)

    _ = :sys.get_state(runtime(context))
  end

  # What Claude says each task it is asked to stop ended as; the file lists those asked.
  defp stop_ends(dir, ends) do
    stops = Path.join(dir, "stops")
    File.write!(stops <> ".ends", JSON.encode!(ends))
    stops
  end

  defp stop_subagent(context, fields \\ %{}) do
    [sub] = StreamState.list(World.stream(context, @thread), "subagent")

    HalC2.Orchestration.dispatch(
      Map.merge(
        %{
          "type" => "subagent.stop",
          "threadId" => sub["threadId"],
          "runId" => sub["runId"],
          "subagentId" => sub["id"]
        },
        fields
      )
    )
  end

  defp child_selection(context) do
    [%{"childThreadId" => child}] = StreamState.list(World.stream(context, @thread), "subagent")
    [thread] = child |> HalC2.Streams.state() |> StreamState.list("thread")
    thread["modelSelection"]
  end

  # The transcript Claude keeps of the subagent, whose one reply says `said`.
  defp transcript(context, dir, %{"effort" => effort, "model" => model}) do
    session = :sys.get_state(runtime(context)).session_id
    folder = Path.join([dir, "projects", "-work", session, "subagents"])
    File.mkdir_p!(folder)
    reply = %{"type" => "assistant", "effort" => effort, "message" => %{"model" => model}}
    File.write!(Path.join(folder, "agent-task-agent-1.jsonl"), JSON.encode!(reply) <> "\n")
  end

  defp advisor_calls(state) do
    for %{"type" => "dynamic_tool"} = item <-
          Enum.sort_by(StreamState.list(state, "turn-item"), & &1["ordinal"]),
        do: {item["toolName"], item["status"], item["output"]}
  end

  defp stop(context) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, @thread)
      })
  end

  # The one subagent's status once it has ended.
  defp subagent_status(context) do
    World.await_value(context, @thread, fn state ->
      case StreamState.list(state, "subagent") do
        [%{"status" => status}] when status != "running" -> status
        _ -> nil
      end
    end)
  end

  # The subagent's thread, and the status of its one command once `pred` holds for it.
  defp await_member_tool(context, pred) do
    [%{"childThreadId" => child}] =
      World.await_value(context, @thread, fn state ->
        match?([%{"childThreadId" => _}], StreamState.list(state, "subagent")) &&
          StreamState.list(state, "subagent")
      end)

    status =
      World.await_stream(child, fn state ->
        case Enum.find(StreamState.list(state, "turn-item"), &(&1["type"] == "command_execution")) do
          %{"status" => status} -> pred.(status) && status
          nil -> nil
        end
      end)

    {child, status}
  end

  defp stream(_id, {:start, id}),
    do: event(%{"type" => "message_start", "message" => %{"id" => id}})

  defp stream(_id, {:block, index}),
    do:
      event(%{
        "type" => "content_block_start",
        "index" => index,
        "content_block" => %{"type" => "text", "text" => ""}
      })

  defp stream(_id, {:delta, index, text}),
    do:
      event(%{
        "type" => "content_block_delta",
        "index" => index,
        "delta" => %{"type" => "text_delta", "text" => text}
      })

  defp event(event), do: %{"type" => "stream_event", "event" => event}

  defp assistant(id, content),
    do: %{"type" => "assistant", "message" => %{"id" => id, "content" => content}}

  defp user(content),
    do: %{"type" => "user", "message" => %{"role" => "user", "content" => content}}

  defp tool_use(id, name, input),
    do: %{"type" => "tool_use", "id" => id, "name" => name, "input" => input}

  defp result(id, content),
    do: %{"type" => "tool_result", "tool_use_id" => id, "content" => content, "is_error" => false}

  defp task(subtype, fields),
    do:
      Map.merge(
        %{
          "type" => "system",
          "subtype" => subtype,
          "task_id" => "task-agent-1",
          "tool_use_id" => "agent-1"
        },
        fields
      )

  defp child_messages(context) do
    [%{"childThreadId" => child}] = StreamState.list(World.stream(context, @thread), "subagent")

    child
    |> HalC2.Streams.ensure()
    |> HalC2.Streams.Server.state()
    |> StreamState.list("turn-item")
    |> Enum.filter(&(&1["type"] == "assistant_message"))
    |> Enum.sort_by(& &1["ordinal"])
    |> Enum.map(& &1["text"])
  end

  defp runtime(context) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    pid
  end

  defp claude_says(context, message) do
    pid = runtime(context)
    send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})
  end
end
