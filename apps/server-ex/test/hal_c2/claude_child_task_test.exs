defmodule HalC2.ClaudeChildTaskTest do
  # A delegated Claude child's task ends with the child's own last answer, never on a
  # turn Claude ran by itself that said nothing while the answer was still to come
  # (hal-c2#3649).
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()

    project = World.project(context, "shop").id

    context =
      context
      |> World.update_settings(%{
        "projectSettingsOverrides" => %{project => %{"continueThreadsAfterServerUpdate" => true}}
      })
      |> World.launch_on("parent", "codex", "wait for it")

    World.await_runs(context, "parent", ["running"])
    {:ok, context: context}
  end

  # Claude Code 2.1.355, resumed after the restart, first reports the work its last
  # process left running, in a turn with an empty result that comes before it queues the
  # continuation's prompt.
  test "a restart's continuation runs to its own answer", %{context: context} do
    context = delegate(context, "start and wait")
    World.await_claude(context, "child", &World.prompt_started?/1)

    World.put_os_env("FAKE_CLAUDE_ORPHANED", "task-old-1")
    World.put_os_env("FAKE_CLAUDE_ORPHANED_SILENT", "1")
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}

    # The continuation's turn started, or its run is over already.
    World.await_value(context, "child", &continuation/1)

    World.await_claude(context, "child", fn runtime ->
      World.prompt_started?(runtime) or
        continuation(World.state(context, "child"))["completedAt"] != nil
    end)

    World.await_runs(context, "child", ["interrupted", "running"])
    assert task(context)["status"] == "running"

    World.open_gate(context, "orphan-reported")
    assert_one_answer(context, "Hello from claude")
    World.await_runs(context, "child", ["interrupted", "completed"])
  end

  # Claude Code gives each of several notices that come together a turn, answers them all
  # in the last one's, and leaves the others' empty.
  describe "background commands that end together" do
    setup %{context: context} do
      context = delegate(context, "start and wait")
      World.await_claude(context, "child", &World.prompt_started?/1)
      says(context, launch("build") ++ launch("tests"))
      says(context, [text("They are running"), own_result(context, "They are running")])
      World.await_runs(context, "child", ["completed"])
      {:ok, context: context}
    end

    for {cli, frames} <- [
          {"that says when it is idle", [%{"state" => "running"}, %{"state" => "idle"}]},
          {"that does not", []}
        ] do
      test "leave the task to the turn that answers them, on a CLI #{cli}", %{context: context} do
        says(context, Enum.map(unquote(Macro.escape(frames)), &activity(&1["state"])))
        await_background(context, ["task-build-1", "task-tests-1"])
        says(context, [notice("build"), notice("tests"), init(), empty_turn()])

        # A run for the empty turn, had it one, is over.
        World.await_claude(context, "child", &(&1.wake == nil))
        World.await_runs(context, "child", ["completed"])
        assert task(context)["status"] == "running"

        says(context, [init(), requesting(), text("Both passed"), notice_result("Both passed")])
        assert_one_answer(context, "Both passed")
        World.await_runs(context, "child", ["completed", "completed"])
        assert commands(context) == %{"build" => "completed", "tests" => "completed"}
      end
    end

    # Claude calls these a success, as in "a turn that ends with its command's notice due".
    for {how, extra, status} <- [
          {"out of its token budget", %{"terminal_reason" => "budget_exhausted"}, "failed"},
          {"rate limited", %{"api_error_status" => 429}, "failed"},
          {"cut off", %{"terminal_reason" => "aborted_streaming"}, "interrupted"}
        ] do
      test "end the task as #{status} when the turn that answers them asked nothing, #{how}",
           %{context: context} do
        says(context, [activity("running"), activity("idle")])
        says(context, [notice("build"), notice("tests"), activity("running"), init()])
        says(context, [Map.merge(empty_turn(), unquote(Macro.escape(extra))), activity("idle")])
        World.await_value(context, "parent", fn _ -> task(context)["status"] != "running" end)
        assert task(context)["status"] == unquote(status)
        World.await_runs(context, "child", ["completed", unquote(status)])
        assert commands(context) == %{"build" => "completed", "tests" => "completed"}
      end
    end

    test "end the task when Claude goes idle without answering", %{context: context} do
      says(context, [activity("running"), activity("idle")])
      says(context, [notice("build"), notice("tests"), activity("running"), init()])
      says(context, [empty_turn()])
      assert task(context)["status"] == "running"
      assert commands(context) == %{"build" => "running", "tests" => "running"}

      says(context, [activity("idle")])
      assert_one_answer(context, "They are running")
      World.await_runs(context, "child", ["completed"])
      assert commands(context) == %{"build" => "completed", "tests" => "completed"}
    end

    test "end the task once a CLI that does not say it is idle had its time to answer",
         %{context: context} do
      await_background(context, ["task-build-1", "task-tests-1"])
      says(context, [notice("build"), notice("tests"), init(), empty_turn()])
      send(runtime_pid(context), {:release_notices, "task-build-1"})
      assert_one_answer(context, "They are running")
    end

    test "keep a notice that came as Claude went idle for its turn", %{context: context} do
      says(context, [activity("running"), notice("build"), init(), empty_turn()])
      says(context, [notice("tests"), activity("idle")])
      World.await_value(context, "child", fn _ -> commands(context)["build"] == "completed" end)
      assert commands(context)["tests"] == "running"

      says(context, [activity("running"), init(), requesting(), text("Both passed")])
      says(context, [notice_result("Both passed"), activity("idle")])
      assert_one_answer(context, "Both passed")
    end

    # The notice held first, which Claude's idle word released, is not the one that times
    # out: the one kept has time of its own.
    test "end the task when the notice kept past idle is never answered", %{context: context} do
      Application.put_env(:hal_c2, :claude_notice_hold_ms, 50)
      on_exit(fn -> Application.delete_env(:hal_c2, :claude_notice_hold_ms) end)
      says(context, [activity("running"), notice("build"), init(), empty_turn()])
      says(context, [notice("tests"), activity("idle")])
      assert_one_answer(context, "They are running")
      World.await_value(context, "child", fn _ -> commands(context)["tests"] == "completed" end)
    end
  end

  # hal-c2#3831: no turn follows a session that is gone.
  describe "background work cut off with the session that ran it" do
    setup %{context: context} do
      context = delegate(context, "start and wait")
      World.await_claude(context, "child", &World.prompt_started?/1)
      says(context, launch("build") ++ launch("tests") ++ monitor("log"))
      says(context, [text("They are running"), own_result(context, "They are running")])
      World.await_runs(context, "child", ["completed"])
      says(context, [activity("running"), activity("idle")])
      {:ok, context: context}
    end

    test "interrupts the task when the thread is stopped", %{context: context} do
      stop(context)
      assert_interrupted(context)
      assert commands(context) == %{"build" => "interrupted", "tests" => "interrupted"}
    end

    test "interrupts the task when its session is released", %{context: context} do
      id = World.thread_id(context, "child")
      assert :ok = HalC2.Orchestration.release_session(id, "Idle.")
      assert_interrupted(context)
    end

    test "interrupts the task when one command's notice is held and the other still ran",
         %{context: context} do
      says(context, [notice("build")])
      Process.exit(runtime(context).session, :kill)
      assert_interrupted(context)
      assert commands(context) == %{"build" => "completed", "tests" => "interrupted"}
    end

    # Nothing waits on a monitor: the commands' notices, both held, were all it waited for.
    test "completes the task when only a monitor still ran", %{context: context} do
      says(context, [notice("build"), notice("tests")])
      Process.exit(runtime(context).session, :kill)
      assert_one_answer(context, "They are running")
    end

    test "tells nobody while the MC stops, which leaves the work to its next boot",
         %{context: context} do
      pid = runtime_pid(context)
      HalC2.Orchestration.Recovery.leaving(true)
      on_exit(fn -> HalC2.Orchestration.Recovery.leaving(false) end)
      Process.exit(:sys.get_state(pid).session, :kill)
      World.await_claude(context, "child", &(&1.session == nil))

      for reporter <- Task.Supervisor.children(HalC2.Streams.Tasks) do
        ref = Process.monitor(reporter)
        assert_receive {:DOWN, ^ref, _, _, _}, HalC2.Test.Wait.ms()
      end

      assert task(context)["status"] == "running"
      assert commands(context) == %{"build" => "running", "tests" => "running"}
    end
  end

  # A command that ends once the turn asked the model for the last time is news for a
  # turn of Claude's right after this one.
  describe "a background command that ends as the turn does" do
    setup %{context: context} do
      context = delegate(context, "start and wait")
      World.await_claude(context, "child", &World.prompt_started?/1)

      says(context, [activity("running"), requesting()] ++ launch("build"))
      says(context, [requesting(), notice("build"), text("The build is running")])
      says(context, [own_result(context, "The build is running")])

      World.await_runs(context, "child", ["running"])
      assert task(context)["status"] == "running"
      {:ok, context: context}
    end

    test "leaves the task to the turn that answers it", %{context: context} do
      says(context, [init(), requesting(), text("The build passed")])
      says(context, [notice_result("The build passed"), activity("idle")])
      assert_one_answer(context, "The build passed")
      World.await_runs(context, "child", ["completed"])
    end

    test "ends the task when Claude goes idle without answering", %{context: context} do
      says(context, [activity("idle")])
      assert_one_answer(context, "The build is running")
      World.await_runs(context, "child", ["completed"])
    end

    test "fails the task when the turn that answers it fails", %{context: context} do
      failed = %{"is_error" => true, "subtype" => "error_during_execution"}
      says(context, [init(), requesting(), Map.merge(notice_result("Overloaded"), failed)])
      World.await_runs(context, "child", ["failed"])
      World.await_value(context, "parent", fn _ -> task(context)["status"] == "failed" end)
    end
  end

  describe "a turn that ends with its command's notice due" do
    setup %{context: context} do
      context = delegate(context, "start and wait")
      World.await_claude(context, "child", &World.prompt_started?/1)
      says(context, [activity("running"), requesting()] ++ launch("build"))
      says(context, [requesting(), notice("build")])
      {:ok, context: context}
    end

    # Claude calls these a success (`subtype`, `is_error`), as the turn's own end does not.
    for {how, extra, status} <- [
          {"out of its token budget", %{"terminal_reason" => "budget_exhausted"}, "failed"},
          {"rate limited", %{"api_error_status" => 429}, "failed"},
          {"overloaded", %{"api_error_status" => 529}, "failed"},
          {"cut off", %{"terminal_reason" => "aborted_streaming"}, "interrupted"}
        ] do
      test "ends as #{status} when it was #{how}", %{context: context} do
        ended = Map.merge(own_result(context, "Stopped"), unquote(Macro.escape(extra)))
        says(context, [text("The build is running"), ended, activity("idle")])
        World.await_value(context, "parent", fn _ -> task(context)["status"] != "running" end)
        assert task(context)["status"] == unquote(status)
        World.await_runs(context, "child", [unquote(status)])
      end
    end

    # Neither turn sent its answer as a message: each is only in its `result`.
    test "shows its answer and the notice's, the last being the task's", %{context: context} do
      says(context, [own_result(context, "The build is running")])
      assert answers(context) == ["The build is running"]
      says(context, [init(), requesting(), notice_result("The build passed"), activity("idle")])
      assert_one_answer(context, "The build passed")
      assert answers(context) == ["The build is running", "The build passed"]
      World.await_runs(context, "child", ["completed"])
    end

    # The context meter: the second turn reports what it used only in its `result`.
    test "shows the usage of the notice's turn, not of the one before it", %{context: context} do
      said = put_in(text("The build is running"), ["message", "usage"], usage(1_000))
      says(context, [said, Map.put(own_result(context, "Running"), "usage", usage(1_500))])
      assert used_tokens(context) == 1_000

      answer = Map.put(notice_result("The build passed"), "usage", usage(2_000))
      says(context, [init(), requesting(), answer, activity("idle")])
      World.await_runs(context, "child", ["completed"])
      assert used_tokens(context) == 2_000
    end

    # A turn that fails before the model answers it used nothing.
    test "keeps the usage shown when the notice's turn fails at once", %{context: context} do
      said = put_in(text("The build is running"), ["message", "usage"], usage(1_000))
      says(context, [said, own_result(context, "Running")])
      limited = %{"api_error_status" => 429, "usage" => usage(0)}
      says(context, [init(), requesting(), Map.merge(notice_result(""), limited)])
      World.await_runs(context, "child", ["failed"])
      assert used_tokens(context) == 1_000
    end

    # What a compaction left stands in for no later turn.
    test "shows the usage of the notice's turn after a compaction", %{context: context} do
      compacted = %{
        "type" => "system",
        "subtype" => "compact_boundary",
        "compact_metadata" => %{"trigger" => "auto", "pre_tokens" => 9_000, "post_tokens" => 500}
      }

      says(context, [text("The build is running"), compacted, own_result(context, "Running")])
      assert used_tokens(context) == 500

      answer = Map.put(notice_result("The build passed"), "usage", usage(2_000))
      says(context, [init(), requesting(), answer, activity("idle")])
      World.await_runs(context, "child", ["completed"])
      assert used_tokens(context) == 2_000
    end
  end

  # Claude's own background subagents report as its background commands do, and Claude
  # answers them in a turn of its own (hal-c2#3719).
  describe "a background subagent that ends between turns" do
    setup %{context: context} do
      context = delegate(context, "start and wait")
      World.await_claude(context, "child", &World.prompt_started?/1)
      says(context, subagent("survey") ++ launch("build"))
      says(context, [text("They are running"), own_result(context, "They are running")])
      World.await_runs(context, "child", ["completed"])
      says(context, [notice("build"), init(), text("Built"), notice_result("Built")])
      World.await_runs(context, "child", ["completed", "completed"])
      {:ok, context: context}
    end

    for {cli, says_idle?} <- [{"that says when it is idle", true}, {"that does not", false}] do
      test "leaves the task to the turn that answers it, on a CLI #{cli}", %{context: context} do
        if unquote(says_idle?),
          do: says(context, [activity("running"), activity("idle")]),
          else: await_background(context, ["task-survey-1"])

        says(context, [notice("survey")])
        assert_held(context)

        says(context, [init(), requesting(), text("Found it"), notice_result("Found it")])
        assert_one_answer(context, "Found it")
        World.await_runs(context, "child", ["completed", "completed", "completed"])
        assert subagents(context) == [{"completed", "survey completed (exit code 0)"}]
      end
    end

    test "ends the task when Claude goes idle without answering", %{context: context} do
      says(context, [activity("running"), activity("idle"), notice("survey")])
      says(context, [activity("running"), init(), empty_turn()])
      assert_held(context)
      says(context, [activity("idle")])
      assert_one_answer(context, "Built")
      assert subagents(context) == [{"completed", "survey completed (exit code 0)"}]
    end

    test "ends the task when no turn comes in the time it is held", %{context: context} do
      says(context, [activity("running"), activity("idle"), notice("survey")])
      assert_held(context)
      send(runtime_pid(context), {:release_notices, "task-survey-1"})
      assert_one_answer(context, "Built")
      assert subagents(context) == [{"completed", "survey completed (exit code 0)"}]
    end

    test "ends the task when the thread is stopped", %{context: context} do
      says(context, [activity("running"), activity("idle"), notice("survey")])
      assert_held(context)
      ended = Process.monitor(runtime_pid(context))

      assert {:ok, _} =
               HalC2.Orchestration.dispatch(%{
                 "type" => "run.interrupt",
                 "threadId" => World.thread_id(context, "child")
               })

      await_task_end(context)
      assert subagents(context) == [{"completed", "survey completed (exit code 0)"}]
      # Nothing runs or is held in it any more, so the finished child's process ends too.
      assert_receive {:DOWN, ^ended, :process, _, {:shutdown, :released}}, HalC2.Test.Wait.ms()
    end

    test "ends the task when the CLI crashes", %{context: context} do
      says(context, [activity("running"), activity("idle"), notice("survey")])
      assert_held(context)
      Process.exit(runtime(context).session, :kill)
      await_task_end(context)
      assert subagents(context) == [{"completed", "survey completed (exit code 0)"}]
    end

    # No notice is held: only the end of the session can tell the caller (hal-c2#3831).
    # An earlier run than the last started the subagent.
    test "interrupts the task when the CLI crashes with the subagent running",
         %{context: context} do
      says(context, [activity("running"), activity("idle")])
      assert_held(context)
      Process.exit(runtime(context).session, :kill)
      assert_interrupted(context)
      assert [{"interrupted", _}] = subagents(context)
    end

    test "interrupts the task when the thread is stopped with the subagent running",
         %{context: context} do
      says(context, [activity("running"), activity("idle")])
      assert_held(context)
      stop(context)
      assert_interrupted(context)
      assert [{"cancelled", _}] = subagents(context)
    end

    test "ends the task when the MC restarts", %{context: context} do
      says(context, [activity("running"), activity("idle"), notice("survey")])
      assert_held(context)
      context = %{context | mc: Mc.restart(context.mc), clients: %{}}
      await_task_end(context)
      assert [{status, _}] = subagents(context)
      assert status != "running"
    end

    # The notice is of the subagent's last piece of work, not of the one it does now.
    test "goes on when it is resumed before its notice is answered", %{context: context} do
      says(context, [activity("running"), activity("idle"), notice("survey")])
      assert_held(context)

      says(context, [
        %{
          "type" => "system",
          "subtype" => "task_started",
          "task_id" => "task-survey-1",
          "tool_use_id" => "survey-2",
          "description" => "survey",
          "task_type" => "local_agent",
          "is_backgrounded" => true
        }
      ])

      send(runtime_pid(context), {:release_notices, "task-survey-1"})
      assert %{notices: [], work: %{"survey-2" => _}} = runtime(context)
      assert_held(context)

      ended = Map.put(notice("survey"), "tool_use_id", "survey-2")
      says(context, [ended, init(), requesting(), text("Found it"), notice_result("Found it")])
      assert_one_answer(context, "Found it")
    end
  end

  # The child still works on its task, whoever checks: its subagent runs.
  defp assert_held(context) do
    HalC2.Orchestration.Delegation.settle_if_quiet(World.thread_id(context, "child"))
    assert [{"running", _}] = subagents(context)
    assert task(context)["status"] == "running"
  end

  defp await_task_end(context),
    do: World.await_value(context, "parent", fn _ -> task(context)["status"] != "running" end)

  # The task ends interrupted, and its caller is told once.
  defp assert_interrupted(context) do
    World.await_value(context, "parent", fn state ->
      task(context)["status"] != "running" and results(state) != []
    end)

    assert task(context)["status"] == "interrupted"
    assert [_] = results(World.state(context, "parent"))
  end

  defp stop(context) do
    assert {:ok, _} =
             HalC2.Orchestration.dispatch(%{
               "type" => "run.interrupt",
               "threadId" => World.thread_id(context, "child")
             })
  end

  # The status and result of the child's own subagents.
  defp subagents(context) do
    for %{"origin" => "provider_native"} = sub <-
          StreamState.list(World.state(context, "child"), "subagent"),
        do: {sub["status"], sub["result"]}
  end

  # The task ends once, with `answer`, and its parent is told once.
  defp assert_one_answer(context, answer) do
    World.await_value(context, "parent", fn state ->
      task = StreamState.get(state, "subagent")[context.task]
      task["status"] != "running" and results(state) != []
    end)

    assert %{"status" => "completed", "result" => ^answer} = task(context)
    assert [result] = results(World.state(context, "parent"))
    assert result["text"] =~ answer
  end

  defp results(state) do
    for {_, %{"text" => "<delegated_task_result" <> _} = message} <-
          StreamState.get(state, "message"),
        do: message
  end

  defp delegate(context, task) do
    assert {:ok, %{"taskId" => id, "childThreadId" => child}} =
             World.mcp_tool(context, "parent", "delegate_task", %{
               "task" => task,
               "target" => %{"providerInstanceId" => "claudeAgent"}
             })

    context |> Map.put(:task, id) |> put_in([:threads, "child"], child)
  end

  defp task(context),
    do: StreamState.get(World.state(context, "parent"), "subagent")[context.task]

  # The child's background commands, by name.
  defp commands(context) do
    for %{"type" => "command_execution"} = item <-
          StreamState.list(World.state(context, "child"), "turn-item"),
        into: %{},
        do: {String.replace_prefix(item["input"], "run ", ""), item["status"]}
  end

  defp usage(input), do: %{"input_tokens" => input, "output_tokens" => 0}

  # What the child's last turn shows the context to hold.
  defp used_tokens(context) do
    context
    |> World.state("child")
    |> StreamState.list("provider-turn")
    |> List.last()
    |> get_in(["tokenUsage", "usedTokens"])
  end

  # What the child said, in order.
  defp answers(context) do
    for %{"type" => "assistant_message", "text" => text} <-
          context |> World.state("child") |> StreamState.list("turn-item"),
        do: text
  end

  defp await_background(context, tasks) do
    id = World.thread_id(context, "child")
    assert {:ok, ^tasks} = HalC2.Claude.ThreadRuntime.await_background(id, tasks, true)
  end

  defp runtime(context), do: :sys.get_state(runtime_pid(context))

  defp runtime_pid(context) do
    pid = find_runtime(context)
    assert is_pid(pid)
    pid
  end

  defp find_runtime(context) do
    case Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, "child")) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  # The child's CLI sends `messages`, which its runtime has handled on return.
  # Returns once the runtime has taken them, however long that takes on a busy machine:
  # the test's own timeout bounds it.
  defp says(context, messages) do
    pid = runtime_pid(context)
    session = :sys.get_state(pid, :infinity).session
    for message <- messages, do: send(pid, {:claude, session, {:message, message}})
    :sys.get_state(pid, :infinity)
  end

  defp activity(state),
    do: %{"type" => "system", "subtype" => "session_state_changed", "state" => state}

  defp init, do: %{"type" => "system", "subtype" => "init", "session_id" => "s-1"}
  defp requesting, do: %{"type" => "system", "subtype" => "status", "status" => "requesting"}

  defp launch(name) do
    call = %{
      "type" => "tool_use",
      "id" => "#{name}-1",
      "name" => "Bash",
      "input" => %{
        "command" => "run #{name}",
        "description" => name,
        "run_in_background" => true
      }
    }

    started = %{
      "type" => "system",
      "subtype" => "task_started",
      "task_id" => "task-#{name}-1",
      "tool_use_id" => "#{name}-1",
      "description" => name,
      "task_type" => "local_bash",
      "is_backgrounded" => true
    }

    running = %{
      "type" => "tool_result",
      "tool_use_id" => "#{name}-1",
      "content" => "Command running in background with ID: task-#{name}-1"
    }

    [assistant(call), started, %{"type" => "user", "message" => %{"content" => [running]}}]
  end

  # A `Monitor`, which runs on until it is stopped.
  defp monitor(name) do
    [%{"message" => %{"content" => [call]}} | rest] = launch(name)
    [assistant(%{call | "name" => "Monitor"}) | rest]
  end

  # One of Claude's own subagents, started in the background.
  defp subagent(name) do
    call = %{
      "type" => "tool_use",
      "id" => "#{name}-1",
      "name" => "Agent",
      "input" => %{"description" => name, "prompt" => name, "run_in_background" => true}
    }

    started = %{
      "type" => "system",
      "subtype" => "task_started",
      "task_id" => "task-#{name}-1",
      "tool_use_id" => "#{name}-1",
      "description" => name,
      "task_type" => "local_agent",
      "is_backgrounded" => true
    }

    launched = %{
      "type" => "tool_result",
      "tool_use_id" => "#{name}-1",
      "content" => "Async agent launched"
    }

    [assistant(call), started, %{"type" => "user", "message" => %{"content" => [launched]}}]
  end

  defp notice(name) do
    %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-#{name}-1",
      "tool_use_id" => "#{name}-1",
      "status" => "completed",
      "summary" => "#{name} completed (exit code 0)"
    }
  end

  defp text(text), do: assistant(%{"type" => "text", "text" => text})

  defp assistant(block) do
    message = %{"id" => "m#{System.unique_integer([:positive])}", "content" => [block]}
    %{"type" => "assistant", "message" => message}
  end

  defp empty_turn, do: Map.put(notice_result(""), "num_turns", 0)

  defp notice_result(text),
    do: Map.put(result(text), "origin", %{"kind" => "task-notification"})

  defp own_result(context, text),
    do: Map.put(result(text), "user_message_uuids", [runtime(context).turn.prompt.uuid])

  defp result(text) do
    %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "num_turns" => 1,
      "result" => text
    }
  end

  # The run a restart continues the child's first in, if it has begun.
  defp continuation(state),
    do: Enum.find(StreamState.list(state, "run"), &(&1["ordinal"] == 2))
end
