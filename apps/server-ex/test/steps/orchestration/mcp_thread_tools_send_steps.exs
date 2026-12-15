defmodule HalC2.Steps.Orchestration.McpThreadToolsSend do
  @moduledoc """
  Steps for the send and interrupt refusals of
  `features/mc/orchestration/mcp-thread-tools.feature`: what an agent is told when the
  orchestrator, the target's modes, a mistyped id or a lost worktree stop a send or an
  interrupt. Outcomes go in `context.mcp_result`, as
  `HalC2.Steps.Orchestration.McpThreadTools` keeps them.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.StreamState
  alias HalC2.Test.Mc.World

  @stopping "The running turn is being stopped and cannot be steered into. Queue the message instead."
  @cannot_stop "Acme cannot stop a run once it has started."
  @not_cloned "The repository was not cloned. Retry the clone first."

  # --- the orchestrator's reason ----------------------------------------------------

  # The fake acknowledges the stop and goes on with the turn, past Codex's own
  # deadline for it (`:codex_interrupt_deadline_ms`).
  step "{string} has a turn running that the user is stopping and the provider has not stopped yet",
       %{args: [thread]} = context do
    File.touch!(Path.join(context.mc.home, "ignore-interrupt"))
    World.put_app_env(:codex_interrupt_deadline_ms, 600_000)
    context = World.send_turn(context, thread, "wait for it")
    World.await_runs(context, thread, ["running"])
    [%{"id" => run}] = World.runs(context, thread)

    context =
      World.command(context, %{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, thread),
        "runId" => run
      })

    assert {:ok, _} = context.reply

    assert World.state(context, thread).entities["turn-item"][
             "turn-item:run:#{run}:signal:interrupt-request"
           ]

    Map.put(context, :stopping_run, run)
  end

  step "it fails with the orchestrator's reason for refusing it", context do
    assert {:error, "orchestration_error", @stopping} = context.mcp_result
    Map.put(context, :refusal, @stopping)
  end

  step "not only with the name of the command that failed", context do
    refute context.refusal =~ "message.dispatch"
    assert [%{"id" => run, "status" => "running"}] = World.runs(context, context.sent_to)
    assert run == context.stopping_run
    context
  end

  # A run the thread's record calls running, with no provider session behind it: as
  # after the MC lost the provider process without hearing the turn end.
  step "{string} has a turn running whose provider session is gone",
       %{args: [thread]} = context do
    context = World.add_run(context, thread, "running")
    World.await_row(World.thread_id(context, thread), &(&1["activeRunId"] != nil))
    [%{"id" => run}] = World.runs(context, thread)
    Map.put(context, :lost_run, run)
  end

  step "the turn without a session is interrupted and the message starts a new one", context do
    assert {:ok, %{"runId" => run, "delivery" => "restart_active"}} = context.mcp_result
    assert run != context.lost_run

    World.await_state(context, context.sent_to, fn state ->
      runs = StreamState.get(state, "run")

      runs[context.lost_run]["status"] == "interrupted" and
        runs[run]["status"] == "completed"
    end)

    context
  end

  # --- the other orchestration tools ------------------------------------------------

  # Each tool gets a refusal only the orchestrator gives, past the tool's own checks.
  step "the orchestrator refuses the agent's {string} with a reason of its own",
       %{args: [tool]} = context do
    case tool do
      # The task names no target, so only the launch finds the provider turned off.
      "delegate_task" ->
        id = World.project(context, "demo").id

        context
        |> World.update_settings(%{
          "projectSettingsOverrides" => %{
            id => %{"providerInstances" => %{"codex" => %{"enabled" => false}}}
          }
        })
        |> Map.put(:reason, HalC2.Settings.provider_off(id, "codex"))

      "hal_c2_thread_interrupt" ->
        context
        |> cannot_stop()
        |> World.add_run("t2", "running", nil, %{
          "providerInstanceId" => "acme",
          "modelSelection" => %{"instanceId" => "acme", "model" => "acme-1"}
        })
        |> Map.put(:reason, @cannot_stop)

      "task_cancel" ->
        context = cannot_stop(context)

        assert {:ok, %{"taskId" => task, "childThreadId" => child}} =
                 World.mcp_tool(context, "caller", "delegate_task", %{
                   "task" => "wait",
                   "mode" => "async",
                   "target" => %{"providerInstanceId" => "acme"}
                 })

        World.await_row(child, &(&1["activeRunId"] != nil))
        Map.merge(context, %{task: task, reason: @cannot_stop})

      # The project's clone failed after the caller started, so no thread starts in it.
      "create_threads" ->
        id = World.project(context, "demo").id
        HalC2.Test.Mc.ensure(HalC2.ProjectClones)

        :sys.replace_state(HalC2.ProjectClones, fn state ->
          :ets.insert(HalC2.ProjectClones, {id, "failed"})
          state
        end)

        Map.put(context, :reason, @not_cloned)
    end
  end

  step "the agent of {string} calls {string}", %{args: [caller, tool]} = context do
    arguments =
      case tool do
        "delegate_task" -> %{"task" => "say Done", "mode" => "async"}
        "hal_c2_thread_interrupt" -> %{"threadId" => World.thread_id(context, "t2")}
        "task_cancel" -> %{"taskId" => context.task}
        "create_threads" -> %{"threads" => [%{"prompt" => "say hi"}]}
      end

    Map.merge(context, %{
      tool: tool,
      mcp_result: World.mcp_tool(context, caller, tool, arguments)
    })
  end

  step "the reply carries the orchestrator's own reason, not only a generic dispatch failure",
       context do
    reason = context.reason

    case {context.tool, context.mcp_result} do
      {"delegate_task", result} ->
        assert {:error, "task_not_started", ^reason} = result

      {"hal_c2_thread_interrupt", result} ->
        assert {:error, "orchestration_error", ^reason} = result

      # The task is cancelled either way; the child the stop did not reach says why.
      {"task_cancel", result} ->
        assert {:ok, %{"status" => "cancelled", "interruptFailed" => ^reason}} = result

      {"create_threads", result} ->
        assert {:error, "orchestration_error", "Unable to create thread 1: " <> ^reason} =
                 result
    end

    context
  end

  # A provider plugin that cannot stop a run once it has started.
  defp cannot_stop(context) do
    capabilities = HalC2.Plugins.ProviderAdapter.capabilities() -- [:interrupt]

    context
    |> HalC2.Steps.Plugins.Turns.providers()
    |> Fixtures.install("acme", Fixtures.provider("acme", capabilities: capabilities))
    |> Fixtures.enable("acme")
  end

  # --- a finished delegated thread ----------------------------------------------------

  step "a delegated thread has finished", context do
    assert {:ok, %{"childThreadId" => child}} =
             World.mcp_tool(context, "caller", "delegate_task", %{
               "task" => "say Done",
               "mode" => "async"
             })

    context = put_in(context, [:threads, "child"], child)
    World.await_runs(context, "child", ["completed"])
    World.await_row(child, &(&1["activeRunId"] == nil))
    context
  end

  step "the parent tries to steer or restart it", context do
    results =
      for mode <- ~w(steer restart) do
        World.mcp_tool(context, "caller", "hal_c2_thread_send", %{
          "threadId" => World.thread_id(context, "child"),
          "message" => "one more thing",
          "mode" => mode
        })
      end

    Map.put(context, :mcp_results, results)
  end

  step "the refusal explains that {string} or {string} starts another turn",
       %{args: [auto, queue]} = context do
    for {mode, result} <- Enum.zip(~w(steer restart), context.mcp_results) do
      assert {:error, "thread_not_sendable", message} = result
      assert message =~ "no running turn to #{mode}"
      assert message =~ ~s(mode "#{auto}" or "#{queue}" to start a new turn)
    end

    assert [_] = World.runs(context, "child")
    context
  end

  # --- a mistyped delegated id --------------------------------------------------------

  # As upstream stores it: the command id after the prefix is URI-encoded.
  step "a delegated thread exists with escaped colons in its command identifier", context do
    stored = "thread:delegated-task:command%3Amcp%3Aabc"
    context = World.create_thread(context, "delegated", "demo", %{"threadId" => stored})
    Map.put(context, :stored_id, stored)
  end

  step "an agent messages the unescaped identifier", context do
    result =
      World.mcp_tool(context, "caller", "hal_c2_thread_send", %{
        "threadId" => "thread:delegated-task:command:mcp:abc",
        "message" => "hello"
      })

    Map.put(context, :mcp_result, result)
  end

  step "the refusal suggests the exact stored identifier without sending anything", context do
    assert {:error, "thread_not_found", message} = context.mcp_result
    assert message =~ "Did you mean `#{context.stored_id}`?"
    assert World.runs(context, "delegated") == []
    assert World.entities(context, "delegated", "message") == []
    context
  end

  # --- a target above the caller's modes ----------------------------------------------

  step "a target thread has broader permissions than the calling agent", context do
    context =
      context
      |> World.patch_thread("caller", %{"runtimeMode" => "approval-required"})
      |> World.patch_thread("t2", %{"runtimeMode" => "full-access"})
      |> World.send_turn("t2", "wait for it")

    World.await_runs(context, "t2", ["running"])
    context
  end

  step "the agent tries to send to or interrupt that thread", context do
    target = World.thread_id(context, "t2")

    results = [
      World.mcp_tool(context, "caller", "hal_c2_thread_send", %{
        "threadId" => target,
        "message" => "stop that"
      }),
      World.mcp_tool(context, "caller", "hal_c2_thread_interrupt", %{"threadId" => target})
    ]

    Map.put(context, :mcp_results, results)
  end

  step "the refusal identifies the target and both modes and explains that an authorized user must act there because no approval is pending",
       context do
    target = World.thread_id(context, "t2")

    for result <- context.mcp_results do
      assert {:error, "runtime_mode_escalation_denied", message} = result

      assert message ==
               ~s(Thread "#{target}" runs in full-access/default, above this caller's ) <>
                 "approval-required/default limit. This call does not create an approval " <>
                 "request. Have the user act directly in the target thread through an " <>
                 "authorized client."
    end

    # Neither reached the turn.
    assert [%{"status" => "running"}] = World.runs(context, "t2")
    context
  end

  # --- worktrees a send needs ---------------------------------------------------------

  # Its worktree was removed, and git cannot make it again: the path sits under a file.
  step "an idle thread whose missing worktree cannot be recreated", context do
    blocker = Path.join(context.mc.home, "not-a-directory")
    File.write!(blocker, "")

    World.worktree_thread(context, "lost", "demo", %{
      "worktreePath" => Path.join(blocker, "wt"),
      "branch" => "hal-c2/lost"
    })
  end

  step "an agent messages it to start a new turn", context do
    result =
      World.mcp_tool(context, "caller", "hal_c2_thread_send", %{
        "threadId" => World.thread_id(context, "lost"),
        "message" => "say hi"
      })

    Map.put(context, :mcp_result, result)
  end

  step "the send reports the restore failure and no turn starts", context do
    assert {:error, "thread_not_sendable", message} = context.mcp_result
    assert message =~ ~s(Could not make the worktree of "hal-c2/lost" again)
    assert World.runs(context, "lost") == []
    assert World.entities(context, "lost", "message") == []
    context
  end

  step "a thread still running after its worktree disappeared", context do
    context =
      context
      |> World.worktree_thread("live", "demo")
      |> World.send_turn("live", "wait for it")

    World.await_runs(context, "live", ["running"])
    path = World.thread(context, "live")["worktreePath"]

    # Gone, and a file where it was, so it could not be made again either.
    File.rm_rf!(path)
    File.write!(path, "")
    context
  end

  step "an agent steers that turn", context do
    result =
      World.mcp_tool(context, "caller", "hal_c2_thread_send", %{
        "threadId" => World.thread_id(context, "live"),
        "message" => "say steered",
        "mode" => "steer"
      })

    Map.put(context, :mcp_result, result)
  end

  step "the running provider receives the message even if the checkout cannot be recreated",
       context do
    assert {:ok, %{"delivery" => "steer_active"}} = context.mcp_result
    World.await_runs(context, "live", ["completed"])
    assert "turn/steer" in World.codex_methods(context)
    context
  end
end
