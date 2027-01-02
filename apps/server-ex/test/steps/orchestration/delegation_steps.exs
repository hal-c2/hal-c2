defmodule HalC2.Steps.Orchestration.Delegation do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  Steps for `features/mc/orchestration/delegation.feature`.

  The caller is the parent thread's agent on the fake Codex CLI; its `delegate_task`,
  `task_status` and `task_cancel` calls go through the MCP server
  (`HalC2.Test.Mc.World.mcp_tool/5`). A task's child thread is named "subagent" in
  the scenario. Children run on the fake CLIs too: a task "wait for it" keeps
  working until the scenario steers it with "say <answer>", which ends its turn
  with that answer.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Orchestration.Delegation
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Test.WsClient

  # The session of the subagent the fake Grok spawns in the background (`fake_acp.py`).
  @grok_child_session "0f8e2a4c-5b6d-4e7f-8a9b-1c2d3e4f5a6b"

  @grok_models %{
    "id" => "model",
    "name" => "Model",
    "type" => "select",
    "currentValue" => "grok-code-fast-1",
    "options" => [%{"value" => "grok-code-fast-1", "name" => "Grok Code Fast"}]
  }

  # --- the caller ----------------------------------------------------------------

  step "thread {string} has a running turn on {string} in worktree {string}",
       %{args: [thread, "codex", path]} = context do
    context = World.providers(context)
    root = World.project(context).root
    dir = Mc.tmp_dir(context.mc, "worktree")
    World.git!(root, ["worktree", "add", "-q", "-b", "work", dir])

    context =
      World.launch_titled(context, thread, nil, "wait for it", %{
        "workspaceStrategy" => %{
          "type" => "existing_worktree",
          "worktreePath" => dir,
          "branch" => "work"
        }
      })

    World.await_runs(context, thread, ["running"])
    Map.put(context, :worktrees, %{path => dir})
  end

  step "{string} has no active run on the calling provider", %{args: [thread]} = context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, thread)
      })

    World.await_runs(context, thread, ["interrupted"])
    context
  end

  step "the task names a provider this MC does not have", context do
    Map.put(context, :delegate_input, %{"target" => %{"providerInstanceId" => "nowhere"}})
  end

  step "the task asks for full access while {string} is approval-required",
       %{args: [thread]} = context do
    World.patch_thread(context, thread, %{"runtimeMode" => "approval-required"})
    Map.put(context, :delegate_input, %{"runtimeMode" => "full-access"})
  end

  step "the task asks for default mode while {string} is in plan mode",
       %{args: [thread]} = context do
    context = in_mode(context, thread, "plan")
    Map.put(context, :delegate_input, %{"interactionMode" => "default"})
  end

  # An agent is held to the mode its turn was sent in (hal-c2#4315).
  step "the running turn of {string} was sent in {string} mode, and the user has switched it to {string} since",
       %{args: [thread, sent_in, switched]} = context do
    context = in_mode(context, thread, sent_in)
    set_mode(context, thread, switched)
    assert World.thread(context, thread)["interactionMode"] == switched
    context
  end

  step "the agent in {string} delegates a task in {string} mode",
       %{args: [thread, mode]} = context do
    delegate(context, thread, %{"mode" => "async", "interactionMode" => mode})
  end

  step "the subagent works in {string} mode", %{args: [mode]} = context do
    World.await_runs(context, "subagent", ["running"])
    assert World.thread(context, "subagent")["interactionMode"] == mode
    context
  end

  # Switches `thread` to `mode` and has it work on a turn sent in it.
  defp in_mode(context, thread, mode) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, thread)
      })

    World.await_runs(context, thread, ["interrupted"])
    set_mode(context, thread, mode)

    {{:ok, _}, context} =
      World.send_message(context, thread, "wait for it", %{"interactionMode" => mode})

    World.await_runs(context, thread, ["interrupted", "running"])
    context
  end

  defp set_mode(context, thread, mode) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.interaction-mode.set",
        "threadId" => World.thread_id(context, thread),
        "interactionMode" => mode
      })
  end

  step "the turn of {string} fails", %{args: [thread]} = context do
    World.await_runs(context, thread, ["failed"])
    context
  end

  step "the task, its node and its turn item are {string}", %{args: [status]} = context do
    assert_status(context, status)
  end

  step "the task's status says its subagent stopped before it finished", context do
    assert {:ok, %{"workState" => "interrupted", "hasPendingChildRuns" => false} = status} =
             status(context)

    assert status["next"] =~ "not its answer"
    context
  end

  # The task's own status and its node's and timeline item's agree.
  defp assert_status(context, status) do
    state = World.state(context, context.task_parent)
    assert task(context)["status"] == status
    assert StreamState.get(state, "node")[context.task_id]["status"] == status

    assert StreamState.get(state, "turn-item")["turn-item:subagent:#{context.task_id}"]["status"] ==
             status

    context
  end

  step "the task, its node and its turn item end {string}", %{args: [status]} = context do
    await_task(context, &(&1["status"] == status))
    assert_status(context, status)
  end

  # The agent finishes its turn (a steer it answers), as distinct from the user
  # stopping it: only the stop keeps its tasks from waking it later.
  step "the turn of {string} ended", %{args: [thread]} = context do
    World.send_turn(context, thread, "say Carrying on")
    World.await_runs(context, thread, ["completed"])
    context
  end

  # --- delegating ----------------------------------------------------------------

  step "the agent in {string} delegates {string}", %{args: [caller, task]} = context do
    delegate(context, caller, %{"task" => String.replace(task, "\\n", "\n")})
  end

  step "the agent in {string} delegates a task whose first line is {int} characters long",
       %{args: [caller, length]} = context do
    line = String.duplicate("a", length)
    context |> delegate(caller, %{"task" => line <> "\nwait for it"}) |> Map.put(:line, line)
  end

  step "the agent in {string} delegates with a title and no task", %{args: [caller]} = context do
    delegate_untasked(context, caller, %{"title" => "Migration"})
  end

  step "the agent in {string} delegates with a blank task", %{args: [caller]} = context do
    delegate_untasked(context, caller, %{"title" => "Migration", "task" => " \n"})
  end

  defp delegate_untasked(context, caller, input),
    do: Map.put(context, :mcp_result, World.mcp_tool(context, caller, "delegate_task", input))

  # --- a Claude subagent's calls ------------------------------------------------------

  # Claude's turn in `thread` stays open ("wait for it"); in it Claude starts a subagent
  # (tool use agent-1), which calls `delegate_task` (tool use sub-call-1).
  step "thread {string} on {string} has a subagent running",
       %{args: [thread, "claudeAgent"]} = context do
    selection = %{"instanceId" => "claudeAgent", "model" => "claude-sonnet-4-6"}

    context =
      World.launch_titled(context, thread, nil, "wait for it", %{"modelSelection" => selection})

    World.await_runs(context, thread, ["running"])

    claude_says(context, thread, [
      claude_tool_use(nil, "agent-1", "Agent", %{"prompt" => "Fan out"}),
      %{
        "type" => "system",
        "subtype" => "task_started",
        "task_id" => "task-agent-1",
        "tool_use_id" => "agent-1",
        "prompt" => "Fan out",
        "task_type" => "local_agent"
      },
      claude_tool_use("agent-1", "sub-call-1", "mcp__hal-c2__delegate_task", %{
        "task" => "wait for it"
      })
    ])

    context
  end

  step "the subagent in {string} delegates a task", %{args: [thread]} = context do
    Map.put(context, :mcp_result, claude_delegates(context, thread, "sub-call-1"))
  end

  step "Claude in {string} delegates a task itself", %{args: [thread]} = context do
    claude_says(context, thread, [
      claude_tool_use(nil, "own-call-1", "mcp__hal-c2__delegate_task", %{"task" => "wait for it"})
    ])

    Map.put(context, :mcp_result, claude_delegates(context, thread, "own-call-1"))
  end

  step "the refusal says a native subagent can't own HAL-C2 workers and to start such work with delegate_task",
       context do
    assert {:error, _, message} = context.mcp_result
    assert message =~ "A native subagent can't own HAL-C2 workers"
    assert message =~ "nothing can wake it"
    assert message =~ "must itself be started with delegate_task"
    context
  end

  step "{string} has no delegated task", %{args: [caller]} = context do
    assert [%{"origin" => "provider_native"}] =
             StreamState.list(World.stream(context, caller), "subagent")

    context
  end

  step "{string} has a delegated task", %{args: [caller]} = context do
    assert {:ok, %{"taskId" => task}} = context.mcp_result

    assert task in Enum.map(
             StreamState.list(World.stream(context, caller), "subagent"),
             & &1["id"]
           )

    context
  end

  step "{string} has no subagent task", %{args: [caller]} = context do
    assert StreamState.list(World.stream(context, caller), "subagent") == []
    context
  end

  step "the agent in {string} delegates a task", %{args: [caller]} = context do
    delegate(context, caller, %{})
  end

  step "the agent in {string} delegates a task without naming a provider",
       %{args: [caller]} = context do
    delegate(context, caller, %{})
  end

  step "the agent in {string} delegates a task to {string} without a model",
       %{args: [caller, instance]} = context do
    delegate(context, caller, %{"target" => %{"providerInstanceId" => instance}})
  end

  step "the agent in {string} delegates a task and waits", %{args: [caller]} = context do
    delegate(context, caller, %{"mode" => "wait"})
  end

  step "the agent in {string} delegates a task and waits {int} second(s)",
       %{args: [caller, seconds]} = context do
    delegate(context, caller, %{"mode" => "wait", "timeoutMs" => seconds * 1_000})
  end

  step ~r/^the agent in "(?<caller>[^"]+)" delegates a task and waits (?<asked>\S+) ms$/,
       %{args: [caller, asked]} = context do
    input =
      case asked do
        "none" -> %{"mode" => "wait"}
        ms -> %{"mode" => "wait", "timeoutMs" => number(ms)}
      end

    context |> delegate(caller, input) |> Map.put(:asked, input["timeoutMs"])
  end

  # A caller on another provider than the background's Codex parent; the wait is
  # synchronous, so a wait the caller's cap does not cut short holds the scenario.
  step "the agent in {string} on {string} delegates a task to {string} and waits 2 hours",
       %{args: [caller, instance, target]} = context do
    input = %{
      "task" => "wait for it",
      "mode" => "wait",
      "timeoutMs" => 2 * 60 * 60 * 1_000,
      "target" => %{"providerInstanceId" => target}
    }

    result = World.mcp_tool(context, caller, "delegate_task", input, instance)
    Map.put(context, :wait_result, result)
  end

  step "the agent in {string} delegated a task without waiting", %{args: [caller]} = context do
    delegate(context, caller, %{"mode" => "async"})
  end

  step "the agent in {string} delegated a task", %{args: [caller]} = context do
    delegate(context, caller, %{"mode" => "async"})
  end

  step "the agent in {string} delegated a task that is still working",
       %{args: [caller]} = context do
    context = delegate(context, caller, %{"mode" => "async"})
    World.await_runs(context, "subagent", ["running"])
    context
  end

  # archive-delete.feature: the caller's own turn ended after it delegated; the task
  # still works.
  step "an idle thread has a running task delegated through the MC", context do
    caller = World.current(context)
    {{:ok, _}, context} = World.send_message(context, caller, "wait for it")
    World.await_runs(context, caller, ["running"])
    context = delegate(context, caller, %{"mode" => "async"})
    World.await_runs(context, "subagent", ["running"])
    World.send_turn(context, caller, "say Carrying on")
    World.await_runs(context, caller, ["completed"])
    context
  end

  step "the user tries to archive the thread", context do
    id = World.thread_id(context, context.task_parent)
    {reply, context} = World.dispatch(context, %{"type" => "thread.archive", "threadId" => id})
    Map.put(context, :reply, reply)
  end

  step "the MC refuses and leaves the thread available to receive the result", context do
    parent = context.task_parent
    assert {:error, message, _} = context.reply
    assert message =~ "has delegated tasks still working"
    assert World.thread(context, parent)["archivedAt"] == nil
    complete(context, "Done")
    assert await_result_message(context, parent)["text"] =~ "Done"
    context
  end

  step "the agent in {string} delegated a task that completed", %{args: [caller]} = context do
    context = delegate(context, caller, %{"mode" => "async", "task" => "say Done"})
    await_task(context, &(&1["status"] == "completed"))
    context
  end

  step "the agent in {string} delegated a task and is waiting", %{args: [caller]} = context do
    delegate(context, caller, %{"mode" => "wait"})
  end

  # Every call of `World.mcp/5` has the id 1.
  step "the provider of {string} cancels that tool call", %{args: [caller]} = context do
    %{authorization: auth} = HalC2.Mcp.server(World.thread_id(context, caller), "codex")

    cancelled = %{
      "jsonrpc" => "2.0",
      "method" => "notifications/cancelled",
      "params" => %{"requestId" => 1}
    }

    assert {202, _} = HalC2.Mcp.handle(auth, JSON.encode!(cancelled))
    assert {:ok, %{"waitEnded" => true}} = Task.await(context.wait)
    context
  end

  step "the agent in {string} delegated a task and waited until it timed out",
       %{args: [caller]} = context do
    context = delegate(context, caller, %{"mode" => "wait", "timeoutMs" => 1})
    assert {:ok, %{"waitTimedOut" => true}} = Task.await(context.wait)
    context
  end

  # Each task's child thread goes by the task's name. A result message quotes the
  # task's title, and the fake Codex plays the caller's wake turn from it: "where
  # are we" answers and ends the turn.
  step "the agent in {string} delegated tasks {string}, {string} and {string} without waiting",
       %{args: [caller | names]} = context do
    Enum.reduce(names, context, fn name, context ->
      context =
        delegate(context, caller, %{"mode" => "async", "title" => "where are we with #{name}"})

      context
      |> put_in([:threads, name], context.threads["subagent"])
      |> put_in([Access.key(:named_tasks, %{}), name], context.task_id)
    end)
  end

  step "the agent in {string} delegated tasks {string}, {string}, {string} and {string} without waiting",
       %{args: [caller | names]} = context do
    named_tasks(context, caller, names)
  end

  step "{string} was woken for the completion of {string}", %{args: [parent, name]} = context do
    context = complete_named(context, name)
    # The caller's own turn ends, and the result runs as its next turn.
    World.send_turn(context, parent, "say Carrying on")
    [wake] = await_wakes(context, parent, [name])
    Map.put(context, :last_wake, wake)
  end

  # The caller's busy turn holds the wake for `first` in its queue, so `second` joins
  # it whatever the timing. Were the caller idle, that wake could run and end before
  # `second` lands, and `second` would get a wake of its own (#634).
  step "{string} and {string} complete afterwards, while {string} works on another turn",
       %{args: [first, second, parent]} = context do
    ended = Enum.map(World.runs(context, parent), & &1["status"])
    World.send_turn(context, parent, "wait for it")
    World.await_runs(context, parent, ended ++ ["running"])
    context = context |> complete_named(first) |> complete_named(second)
    World.send_turn(context, parent, "say Carrying on")
    Map.put(context, :later, [first, second])
  end

  step "{string} is woken again for them", %{args: [parent]} = context do
    wakes = await_wakes(context, parent, context.later)
    assert Enum.all?(wakes, &(&1["ordinal"] > context.last_wake["ordinal"]))
    Map.put(context, :later_wakes, wakes)
  end

  step "{string} finishes after the wake for them ended", %{args: [name]} = context do
    await_wakes(context, context.task_parent, context.later)
    context = complete_named(context, name)
    await_wakes(context, context.task_parent, [name])
    context
  end

  # Every task's result is in one wake of the caller that ran, and in no other message.
  step "each task's result reached {string} in exactly one wake turn",
       %{args: [parent]} = context do
    runs = Map.new(World.runs(context, parent), &{&1["id"], &1})

    for {_name, task_id} <- context.named_tasks do
      assert [message] =
               Enum.filter(messages(context, parent), &(&1["text"] =~ ~s(taskId="#{task_id}")))

      assert task_id in message["delegatedCompletion"]["taskIds"]
      assert runs[message["runId"]]["status"] == "completed"
    end

    context
  end

  step "every task's delivery is {string}", %{args: [delivery]} = context do
    tasks = StreamState.get(World.state(context, context.task_parent), "subagent")

    for {_name, task_id} <- context.named_tasks,
        do: assert(tasks[task_id]["completionDelivery"]["state"] == delivery)

    context
  end

  # Each result is delivered once, and two that land together ride one turn.
  step "completions that arrive together share one wake turn", context do
    assert [_] = Enum.uniq_by(context.later_wakes, & &1["id"])

    for name <- context.later do
      assert [_] =
               Enum.filter(
                 messages(context, "parent"),
                 &(&1["text"] =~ ~s(taskId="#{context.named_tasks[name]}"))
               )
    end

    context
  end

  # --- the subagent ----------------------------------------------------------------

  step "the subagent completes with {string}", %{args: [answer]} = context do
    complete(context, answer)
  end

  step "the subagent completes", context do
    complete(context, "Done")
  end

  step ~r/^"Codex" is turned (?<switch>off|on again) for the project of "(?<caller>[^"]+)"$/,
       %{args: [switch, caller]} = context do
    Mc.ensure(HalC2.Orchestration.OwedResults)
    project = World.thread(context, caller)["projectId"]

    World.update_settings(context, %{
      "projectSettingsOverrides" => %{
        project => %{"providerInstances" => %{"codex" => %{"enabled" => switch == "on again"}}}
      }
    })
  end

  # The turn waits for the gate "answer", which ends it with no message, as a turn whose
  # provider was turned off since takes none.
  step "the agent in {string} delegated a task that takes a while",
       %{args: [caller]} = context do
    File.mkdir_p!(Path.join(context.mc.home, "gate"))
    context = delegate(context, caller, %{"mode" => "async", "task" => "answer from gate"})
    World.await_runs(context, "subagent", ["running"])
    context
  end

  step "the subagent finishes its turn", context do
    World.open_gate(context, "answer", "Done")
    await_task(context, &(&1["status"] == "completed"))
    context
  end

  step "the turn the result started in {string} fails, as {string} is turned off",
       %{args: [parent, provider]} = context do
    message = await_result_message(context, parent)

    run =
      World.await_run(context, parent, fn run ->
        run["id"] == message["runId"] and run["status"] == "failed"
      end)

    assert run["failure"] =~ "#{provider} is turned off"
    context
  end

  step "the agent of {string} is not given the result", context do
    assert given_results(context) == 0
    context
  end

  step "the agent of {string} is given the result once", %{args: [parent]} = context do
    World.await_state(context, parent, fn _ -> given_results(context) == 1 end)
    # Whatever else changes, it has it.
    context = World.update_settings(context, %{"enableAssistantStreaming" => true})
    :ok = HalC2.Orchestration.OwedResults.sync()
    Delegation.flush_pending(World.thread_id(context, parent))
    assert given_results(context) == 1
    assert length(result_messages(context, parent)) == 2
    context
  end

  # The child's run end is reported again, as a provider replaying the end of its turn
  # after it reconnects does: twice at once, so the reports race each other too.
  step "the same completion is delivered again after a reconnect", context do
    child = World.thread_id(context, "subagent")
    [%{"id" => run_id, "status" => "completed"}] = World.runs(context, "subagent")
    message = await_result_message(context, context.task_parent)

    repeats =
      for _ <- 1..2 do
        Task.async(fn -> HalC2.Orchestration.Delegation.finished(child, run_id, "completed") end)
      end
      |> Task.await_many()

    Map.merge(context, %{repeats: repeats, result_message: message, settled: task(context)})
  end

  step "{string} receives one wake turn", %{args: [parent]} = context do
    wakes =
      Enum.filter(messages(context, parent), &(&1["delegatedCompletion"]["taskIds"] != nil))

    assert [%{"id" => id, "runId" => run_id}] = wakes
    assert id == context.result_message["id"]
    assert [^run_id] = for(m <- wakes, do: m["runId"])

    # The caller's own turn, and the one run that carries the result behind it.
    assert [%{"status" => "running"}, %{"id" => ^run_id, "status" => "queued"}] =
             World.runs(context, parent)

    context
  end

  step "the repeat is acknowledged without another wake", context do
    assert context.repeats == [:ok, :ok]
    # The task is as the first report left it: same result, same delivery, same time.
    assert task(context) == context.settled
    assert %{"completionDelivery" => %{"state" => "delivered"}} = task(context)

    assert [_one] =
             Enum.filter(
               World.events(context, context.task_parent),
               &(&1.kind == "message" and &1.entity == context.result_message["id"])
             )

    context
  end

  step "the subagent is still working after {int} second(s)", %{args: [_seconds]} = context do
    result = Task.await(context.wait)
    assert [%{"status" => "running"}] = World.runs(context, "subagent")
    Map.put(context, :wait_result, result)
  end

  step "the subagent's turn ends with two assistant messages", context do
    context = delegate(context, "parent", %{"mode" => "async", "task" => "say First | Second"})
    await_task(context, &(&1["status"] == "completed"))
    context
  end

  step "the subagent fails without an assistant message", context do
    context = delegate(context, "parent", %{"mode" => "async", "task" => "fail now"})
    await_task(context, &(&1["status"] == "failed"))
    context
  end

  step "the subagent's provider is stopped", context do
    World.await_state(context, "subagent", fn state ->
      sessions = StreamState.list(state, "provider-session")
      sessions != [] and Enum.all?(sessions, &(&1["status"] == "stopped"))
    end)

    context
  end

  # --- what the caller sees --------------------------------------------------------

  step "a new thread marked as a subagent of {string} exists", %{args: [parent]} = context do
    child = World.thread(context, "subagent")

    assert %{"parentThreadId" => parent_id, "relationshipToParent" => "subagent"} =
             child["lineage"]

    assert parent_id == World.thread_id(context, parent)
    context
  end

  step "it was created by an agent through MCP", context do
    [message | _] = messages(context, "subagent")
    assert %{"createdBy" => "agent", "creationSource" => "mcp"} = message
    context
  end

  step "its first message ends with the task prompt", context do
    [message | _] = messages(context, "subagent")
    assert String.ends_with?(message["text"], context.task)
    context
  end

  step "the subagent's first message names {string} as the thread that delegated it",
       %{args: [parent]} = context do
    [message | _] = messages(context, "subagent")
    assert message["text"] =~ ~s(delegated by the thread "#{parent}")
    context
  end

  step "it says the final message is the report to that thread", context do
    [message | _] = messages(context, "subagent")
    assert message["text"] =~ "final message is your report"
    context
  end

  step "it says to finish its own work, including its own workers, before the last turn",
       context do
    [message | _] = messages(context, "subagent")

    assert message["text"] =~
             "Finish your own work, including waiting on your background work and your own workers"

    context
  end

  # The thread the scenario just made: a batch-created one, else the subagent.
  step "its title is {string}", %{args: [title]} = context do
    case context[:titled] do
      nil -> assert World.thread(context, "subagent")["title"] == title
      id -> World.await_row(id, &(&1["title"] == title))
    end

    context
  end

  step "the subagent thread's title is the first 80 characters", context do
    assert World.thread(context, "subagent")["title"] == String.slice(context.line, 0, 80)
    context
  end

  step "the subagent thread works in worktree {string}", %{args: [path]} = context do
    assert World.thread(context, "subagent")["worktreePath"] == context.worktrees[path]
    context
  end

  # --- workspaces -----------------------------------------------------------------

  step "the agent in {string} delegates a task with workspace {string}",
       %{args: [caller, json]} = context do
    context
    |> World.worktree_setup()
    |> delegate(caller, %{"mode" => "async", "workspace" => workspace_input(context, json)})
  end

  step "the agent in {string} delegated a task with workspace {string}",
       %{args: [caller, json]} = context do
    context
    |> World.worktree_setup()
    |> delegate(caller, %{"mode" => "async", "workspace" => workspace_input(context, json)})
  end

  step "the task asks for the workspace {string}", %{args: [json]} = context do
    context = World.worktree_setup(context)
    input = Map.put(context[:delegate_input] || %{}, "workspace", workspace_input(context, json))
    Map.put(context, :delegate_input, input)
  end

  step "the task's caller {string} works in the project root", %{args: [thread]} = context do
    World.patch_thread(context, thread, %{"worktreePath" => nil})
    context
  end

  step "the subagent thread works in the project root", context do
    assert World.thread(context, "subagent")["worktreePath"] == nil
    context
  end

  step "the task's caller {string} is approval-required", %{args: [thread]} = context do
    World.patch_thread(context, thread, %{"runtimeMode" => "approval-required"})
    context
  end

  step "{string} has a commit that is not on any other branch", %{args: [thread]} = context do
    path = World.thread(context, thread)["worktreePath"]
    File.write!(Path.join(path, "local.txt"), "local\n")
    World.git!(path, ["add", "local.txt"])
    World.git!(path, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "local"])
    Map.put(context, :local_commit, World.git!(path, ["rev-parse", "HEAD"]))
  end

  step "a caller thread whose checkout is not part of its project's repository", context do
    dir = Mc.tmp_dir(context.mc, "elsewhere")
    World.git!(dir, ["init", "-q"])
    World.patch_thread(context, "parent", %{"worktreePath" => dir, "branch" => "main"})
    context
  end

  step "it delegates a task in a new worktree", context do
    delegate(context, "parent", %{"workspace" => %{"type" => "worktree"}})
  end

  step "the delegation is refused with advice to share the caller's workspace", context do
    assert {:error, "workspace_outside_project", message} = context.mcp_result
    assert message =~ "Leave workspace out to share the caller's checkout."
    context
  end

  step "no task is created", context do
    assert StreamState.list(World.state(context, "parent"), "subagent") == []
    context
  end

  step "the project has another worktree {string} on branch {string}",
       %{args: [path, branch]} = context do
    dir = Mc.tmp_dir(context.mc, "other")
    World.git!(World.project(context).root, ["worktree", "add", "-q", "-b", branch, dir])
    Map.update(context, :worktrees, %{path => dir}, &Map.put(&1, path, dir))
  end

  step "the subagent thread works in a new worktree other than {string}",
       %{args: [path]} = context do
    child = World.await_row(World.thread_id(context, "subagent"), & &1["worktreePath"])
    assert child["worktreePath"] != context.worktrees[path]
    assert File.dir?(child["worktreePath"])
    context
  end

  step "that worktree has the caller's commit", context do
    path = World.thread(context, "subagent")["worktreePath"]
    assert World.git!(path, ["rev-parse", "HEAD"]) == context.local_commit
    context
  end

  step "the task's status reports that worktreePath and branch", context do
    child = World.thread(context, "subagent")
    assert {:ok, status} = status(context)
    assert status["worktreePath"] == child["worktreePath"]
    assert status["branch"] == child["branch"]
    assert status["workspace"] == "worktree"
    refute status["worktreePath"] == World.thread(context, "parent")["worktreePath"]
    context
  end

  step "the task in {string} says the subagent works there", %{args: [parent]} = context do
    child = World.thread(context, "subagent")
    assert is_binary(child["worktreePath"])

    World.await_state(context, parent, fn state ->
      [task] = StreamState.list(state, "subagent")
      task["checkout"] == Map.take(child, ~w(worktreePath branch))
    end)

    context
  end

  step "the subagent's first turn starts in it, after it was prepared", context do
    World.await_runs(context, "subagent", ["running"])
    child = World.thread(context, "subagent")
    assert child["worktreePath"]
    [turn] = StreamState.list(World.state(context, "subagent"), "provider-turn")
    assert turn
    context
  end

  step "the subagent thread works in a new worktree on branch {string}",
       %{args: [branch]} = context do
    child = World.await_row(World.thread_id(context, "subagent"), & &1["worktreePath"])
    assert child["branch"] == branch
    assert File.dir?(child["worktreePath"])
    context
  end

  step "the subagent thread works in worktree {string} on branch {string}",
       %{args: [path, branch]} = context do
    child = World.thread(context, "subagent")
    assert child["worktreePath"] == context.worktrees[path]
    assert child["branch"] == branch
    context
  end

  step "{string} has only the first task", %{args: [caller]} = context do
    assert [task] = StreamState.list(World.state(context, caller), "subagent")
    assert task["id"] == context.task_id
    assert task["status"] == "running"
    context
  end

  step "the project has no worktree besides {string}", %{args: [path]} = context do
    listed =
      context
      |> World.project()
      |> Map.fetch!(:root)
      |> World.git!(["worktree", "list", "--porcelain"])
      |> String.split("\n")
      |> Enum.filter(&String.starts_with?(&1, "worktree "))
      |> Enum.map(&String.replace_prefix(&1, "worktree ", ""))

    assert Enum.sort(listed) == Enum.sort([World.project(context).root, context.worktrees[path]])
    context
  end

  # The project's post-checkout hook fails, so `git worktree add` fails.
  step "adding the next worktree fails", context do
    context = World.worktree_setup(context)
    hook = Path.join([World.project(context).root, ".git", "hooks", "post-checkout"])
    File.mkdir_p!(Path.dirname(hook))
    File.write!(hook, "#!/bin/sh\nexit 1\n")
    File.chmod!(hook, 0o755)
    context
  end

  # The hook waits for the gate file, which opens when the scenario ends.
  step "the next worktree is held while it is prepared", context do
    hold_worktree(context)
  end

  # A child making its worktree, held at the checkout until the scenario ends.
  step "a child is preparing its worktree for a delegated task", context do
    context =
      context
      |> hold_worktree()
      |> delegate("parent", %{
        "mode" => "async",
        "workspace" => workspace_input(context, "{'type':'worktree'}")
      })

    World.await_runs(context, "subagent", ["preparing"])
    context
  end

  # Preparing is work under way: the task reads running, works, and wakes its caller.
  step "task_status reports {string} while that work is under way",
       %{args: [reported]} = context do
    assert {:ok, %{"status" => ^reported, "workState" => "preparing"} = status} =
             status(context)

    assert %{"hasPendingChildRuns" => true, "preparation" => %{}} = status
    assert status["next"] == HalC2.Orchestration.Delegation.running_next()
    context
  end

  step "a child has finished preparing but its provider has yet to start the turn", context do
    context = context |> hold_turn_start() |> delegate("parent", %{"mode" => "async"})
    World.await_runs(context, "subagent", ["starting"])
    context
  end

  step "delegate_task and task_status report {string}", %{args: [reported]} = context do
    assert {:ok, %{"status" => ^reported}} = context.mcp_result
    assert {:ok, %{"status" => ^reported, "workState" => "working"}} = status(context)
    assert task(context)["status"] == "running"
    context
  end

  step "the provider starts the turn", context do
    File.write!(context.turn_gate, "")
    World.await_runs(context, "subagent", ["running"])
    context
  end

  step "task_status reports {string}", %{args: [reported]} = context do
    assert {:ok, %{"status" => ^reported, "workState" => "working"}} = status(context)
    context
  end

  # Codex holds the child's turn/start (FAKE_CODEX_HOLD_TURN_START) until the gate file
  # "turn-start" exists in its gate directory (`World.providers/1`), opened at the
  # scenario's end if it has not been.
  defp hold_turn_start(context) do
    gate = Path.join(context.mc.home, "gate")
    File.mkdir_p!(gate)
    World.put_os_env("FAKE_CODEX_HOLD_TURN_START", "1")
    turn_gate = Path.join(gate, "turn-start")
    ExUnit.Callbacks.on_exit(fn -> File.write(turn_gate, "") end)
    Map.merge(context, %{hold_start: true, turn_gate: turn_gate})
  end

  defp hold_worktree(context) do
    context = World.worktree_setup(context)
    dir = Mc.tmp_dir(context.mc, "gate")
    gate = Path.join(dir, "open")
    hook = Path.join([World.project(context).root, ".git", "hooks", "post-checkout"])
    File.mkdir_p!(Path.dirname(hook))

    File.write!(hook, """
    #!/bin/sh
    i=0
    while [ ! -f #{sh(gate)} ] && [ -d #{sh(dir)} ] && [ $i -lt 1500 ]; do sleep 0.02; i=$((i+1)); done
    """)

    File.chmod!(hook, 0o755)
    ExUnit.Callbacks.on_exit(fn -> File.write(gate, "") end)
    Map.put(context, :worktree_gate, gate)
  end

  step "the worktree is ready", context do
    File.write!(context.worktree_gate, "")
    World.await_runs(context, "subagent", ["running"])
    context
  end

  step "it says the subagent's workspace is being prepared, at which stage and since when",
       context do
    assert {:ok, %{"workState" => "preparing", "preparation" => preparation}} =
             context.mcp_result

    assert preparation["stage"] in ["Preparing workspace", "Preparing worktree"]
    assert {:ok, _, _} = DateTime.from_iso8601(preparation["since"])
    context
  end

  step "the task's status says its subagent is working", context do
    assert {:ok, %{"workState" => "working"} = status} = status(context)
    refute Map.has_key?(status, "preparation")
    context
  end

  # Cancelled once the checkout is under way, held at the hook.
  step "the worktree setup is cancelled", context do
    child = World.thread_id(context, "subagent")

    checking_out? = fn snapshot ->
      snapshot &&
        Enum.any?(snapshot["stages"], &(&1["id"] == "checkout" and &1["status"] == "running"))
    end

    snapshot = HalC2.WorktreeSetup.subscribe(child, self())

    unless checking_out?.(snapshot) do
      receive_setup = fn receive_setup ->
        receive do
          {:hal_c2_worktree_setup, ^child, snapshot} ->
            if checking_out?.(snapshot), do: :ok, else: receive_setup.(receive_setup)
        after
          10_000 -> flunk("the worktree setup never got to the checkout")
        end
      end

      receive_setup.(receive_setup)
    end

    {reply, context} = World.call(context, "worktreeSetup.cancel", %{"threadId" => child})
    assert {:ok, %{"cancelled" => true}} = reply
    context
  end

  step "the task ends {string} with the result {string}",
       %{args: [status, text]} = context do
    await_task(context, &(&1["status"] == status))
    task = task(context)

    assert task["result"] =~ text
    assert task["completionDelivery"]["state"] == "delivered"
    context
  end

  # Its caller has heard the task failed, and may have given the work to another agent.
  step "retrying the subagent's setup is refused", context do
    child = World.thread_id(context, "subagent")
    {reply, context} = World.call(context, "worktreeSetup.retry", %{"threadId" => child})
    assert {:ok, %{"retried" => false}} = reply

    assert %{"stages" => stages} = HalC2.WorktreeSetup.subscribe(child, self())
    assert Enum.find(stages, &(&1["id"] == "agent"))["status"] == "skipped"
    context
  end

  step "the answer and the follow-up's status say the worktree is missing and what to do",
       context do
    assert %{"status" => "queued", "worktreeMissing" => true, "next" => next} = context.sent
    assert next =~ "hal_c2_queue_resume"
    assert next =~ "delegate_task"

    assert {:ok, %{"worktreeMissing" => true, "workState" => "idle", "next" => ^next}} =
             status(context)

    context
  end

  step "adding a worktree works again and the agent resumes the subagent's queue", context do
    File.rm!(Path.join([World.project(context).root, ".git", "hooks", "post-checkout"]))
    child = World.thread_id(context, "subagent")

    assert {:ok, %{"retriedWorktree" => true}} =
             World.mcp_tool(context, "parent", "hal_c2_queue_resume", %{"threadId" => child})

    context
  end

  step "the subagent works on {string} in a worktree of its own", %{args: [text]} = context do
    await_task(context, &(&1["status"] == "completed"))
    path = World.thread(context, "subagent")["worktreePath"]
    refute path in [nil, World.project(context).root]

    state = World.state(context, "subagent")
    run = StreamState.get(state, "run")[context.sent["runId"]]
    assert run["status"] == "completed"
    assert StreamState.fetch(state, "message", run["userMessageId"])["text"] =~ text
    assert %{"cwd" => ^path} = List.last(World.codex_sessions(context))["params"]
    context
  end

  step "the subagent never ran", context do
    state = World.state(context, "subagent")
    assert StreamState.list(state, "provider-turn") == []
    refute Enum.any?(StreamState.list(state, "run"), &(&1["status"] in ~w(running completed)))
    context
  end

  step "the subagent runs on {string} with the caller's model", %{args: [instance]} = context do
    selection = World.thread(context, "subagent")["modelSelection"]
    assert selection["instanceId"] == instance
    assert selection["model"] == World.thread(context, "parent")["modelSelection"]["model"]
    context
  end

  step "the subagent runs on {string} with that provider's default model",
       %{args: [instance]} = context do
    default =
      HalC2.Environment.providers()
      |> Enum.find(&(&1["instanceId"] == instance))
      |> Map.fetch!("models")
      |> Enum.find(& &1["isDefault"])

    assert World.thread(context, "subagent")["modelSelection"] == %{
             "instanceId" => instance,
             "model" => default["slug"]
           }

    context
  end

  step "{string} has a subagent task owned by the app with a node and a turn item",
       %{args: [parent]} = context do
    state = World.state(context, parent)
    task = task(context)
    assert task["origin"] == "app_owned"
    assert StreamState.get(state, "node")[task["id"]]["kind"] == "subagent"

    assert Enum.any?(
             StreamState.list(state, "turn-item"),
             &(&1["type"] == "subagent" and &1["subagentId"] == task["id"])
           )

    context
  end

  step "the task id starts with {string}", %{args: [prefix]} = context do
    assert String.starts_with?(context.task_id, prefix)
    context
  end

  step "the tool fails with code {string}", %{args: [code]} = context do
    assert {:error, ^code, _} = context.mcp_result
    context
  end

  step "the wait returns status completed with summary {string}", %{args: [summary]} = context do
    assert {:ok, %{"status" => "completed", "summary" => ^summary} = result} =
             Task.await(context.wait)

    refute result["waitTimedOut"]
    context
  end

  step "the wait returns the task as working and says the wait timed out", context do
    assert {:ok, %{"workState" => "working", "waitTimedOut" => true}} = context.wait_result
    context
  end

  # A child that keeps working holds the wait for its whole budget: short budgets are
  # waited out, the long ones (which the scenario cannot sit through) are read from
  # the budget the call used.
  step "thread {string} runs on Codex", %{args: [thread]} = context do
    assert World.thread(context, thread)["modelSelection"]["instanceId"] == "codex"
    context
  end

  step "the agent in {string} delegates a task and waits {int} minutes",
       %{args: [caller, minutes]} = context do
    input = %{"mode" => "wait", "timeoutMs" => minutes * 60_000}
    context |> delegate(caller, input) |> Map.put(:asked, input["timeoutMs"])
  end

  # Ten minutes are not waited out: what would cut the wait at ten minutes is Codex's
  # tool limit (the `tool_timeout_sec` its session is given) or the MC's own cap, and
  # both are past the wait asked for.
  step "the subagent is still working after {int} minutes", %{args: [minutes]} = context do
    World.await_runs(context, "subagent", ["running"])

    budget =
      min(
        HalC2.Orchestration.Delegation.wait_budget(context.asked),
        HalC2.Mcp.max_wait_ms("codex")
      )

    assert budget == context.asked and budget > minutes * 60_000
    assert HalC2.Mcp.tool_timeout_ms() > budget
    context
  end

  step "the wait is still open", context do
    assert Task.yield(context.wait, 0) == nil
    assert task(context)["status"] == "running"
    context
  end

  step ~r/^the wait lasts at most (?<used>\S+) ms$/, %{args: [used]} = context do
    used = number(used)

    if used <= 5_000 do
      assert {:ok, %{"waitTimedOut" => true}} = Task.await(context.wait, used + 5_000)
      assert System.monotonic_time(:millisecond) - context.wait_started < used + 1_000
    else
      assert Task.yield(context.wait, 0) == nil
      assert HalC2.Orchestration.Delegation.wait_budget(context.asked) == used
    end

    context
  end

  # Four minutes are not waited out: the open wait is read with the budget its call
  # used (`Delegation.delegate_wait_limit/2`), and a wait of the same call shape that
  # times out shows the handles it returns.
  step "an agent calls delegate_task in wait mode without an explicit timeout and the child runs longer than 4 minutes",
       context do
    context = context |> delegate("parent", %{"mode" => "wait"}) |> Map.put(:asked, nil)
    World.await_runs(context, "subagent", ["running"])
    context
  end

  step "the call returns after 4 minutes with the task id, child thread id and waitTimedOut set to true",
       context do
    assert Task.yield(context.wait, 0) == nil
    assert Delegation.delegate_wait_limit(context.asked, "codex") == 4 * 60_000
    # Under the 5-minute tool timeout MCP clients commonly keep.
    assert Delegation.delegate_wait_limit(context.asked, "codex") < 5 * 60_000

    context = delegate(context, "parent", %{"mode" => "wait", "timeoutMs" => 1})

    assert {:ok, %{"waitTimedOut" => true, "taskId" => task, "childThreadId" => child}} =
             Task.await(context.wait)

    assert task == context.task_id and child == World.thread_id(context, "subagent")
    context
  end

  step "an explicit timeoutMs override is still honoured, while thread_wait keeps its 10-minute default",
       context do
    assert Delegation.delegate_wait_limit(30 * 60_000, "codex") == 30 * 60_000
    assert Delegation.delegate_wait_limit(1_000, "codex") == 1_000
    assert HalC2.Mcp.Tools.wait_timeout(nil) == 10 * 60_000
    context
  end

  # An ACP provider's MCP client gives up on a tool call after 60 s, so its callers'
  # waits are cut to `HalC2.Mcp.max_wait_ms/1` (55 s), shortened here to 1 s.
  step ~s(a parent agent calls "delegate_task" in blocking mode and the child runs longer than the bounded observation window),
       context do
    assert HalC2.Mcp.max_wait_ms("grok") < 60_000
    previous = Application.get_env(:hal_c2, :acp_max_wait_ms)
    Application.put_env(:hal_c2, :acp_max_wait_ms, 1_000)

    ExUnit.Callbacks.on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :acp_max_wait_ms, previous),
        else: Application.delete_env(:hal_c2, :acp_max_wait_ms)
    end)

    context =
      context
      |> World.named_thread("acp", "demo")
      |> World.patch_thread("acp", %{
        "modelSelection" => %{"instanceId" => "grok", "model" => "fake/one"},
        "providerInstanceId" => "grok"
      })
      |> World.running_turn("acp")
      # A child whose provider is slow to start its turn holds the call no longer.
      |> hold_turn_start()

    delegate(context, "acp", %{"mode" => "wait", "target" => %{"providerInstanceId" => "codex"}})
  end

  step "the observation window elapses", context do
    Map.put(context, :wait_result, Task.await(context.wait, 10_000))
  end

  step "the tool returns the child task handles and recovery guidance before the MCP client times out",
       context do
    assert {:ok, %{"waitTimedOut" => true, "taskId" => task, "childThreadId" => child} = reply} =
             context.wait_result

    assert task == context.task_id and child == World.thread_id(context, "subagent")
    assert reply["status"] == "starting"
    assert reply["next"] == Delegation.running_next()
    waited = System.monotonic_time(:millisecond) - context.wait_started
    assert waited >= 1_000 and waited < HalC2.Mcp.max_wait_ms("grok") + 5_000
    context
  end

  step "{string} receives a system message carrying the delegated task result {string}",
       %{args: [parent, result]} = context do
    message = await_result_message(context, parent)
    assert message["createdBy"] == "system"
    assert message["text"] =~ ~s(taskId="#{context.task_id}")
    assert message["text"] =~ "\n#{result}\n"
    Map.put(context, :result_message, message)
  end

  step "{string} receives the delegated task result as a message",
       %{args: [parent]} = context do
    message = await_result_message(context, parent)
    assert message["text"] =~ ~s(taskId="#{context.task_id}")
    context
  end

  step "the message runs after the caller's active turn", context do
    assert [%{"status" => "running"}, %{"status" => "queued"} = queued] =
             World.runs(context, "parent")

    assert queued["id"] == context.result_message["runId"]
    context
  end

  step "the task delivery is {string}", %{args: [delivery]} = context do
    await_task(context, &(&1["completionDelivery"]["state"] == delivery))
    context
  end

  step "no result message is queued into {string}", %{args: [parent]} = context do
    assert {:ok, %{"status" => "completed"}} = Task.await(context.wait)
    assert [%{"status" => "running"}] = World.runs(context, parent)
    refute Enum.any?(messages(context, parent), &(&1["text"] =~ "<delegated_task_result"))
    context
  end

  step "the task summary is the last one", context do
    assert {:ok, %{"summary" => "Second"}} =
             World.mcp_tool(context, "parent", "task_status", %{"taskId" => context.task_id})

    context
  end

  step "the user rolled back the task's turn in its thread", context do
    roll_back(context)
    context
  end

  # The user's own rollback, through the command, not the runs' records.
  step "the user rewinds the subagent to before its turn, keeping its files", context do
    child = World.thread_id(context, "subagent")
    scope = HalC2.Checkpoint.scope_id(child)

    {reply, context} =
      World.dispatch(context, %{
        "type" => "checkpoint.rollback",
        "threadId" => child,
        "scopeId" => scope,
        "checkpointId" => HalC2.Checkpoint.checkpoint_id(scope, 0),
        "restoreFiles" => false
      })

    assert {:ok, _} = reply
    World.await_runs(context, "subagent", ["rolled_back"])
    context
  end

  step "the subagent completes and the first report of its end fails", context do
    complete_unheard(context, fn -> :ok end)
  end

  step "the subagent completes, and the user rolls back its turn before the caller hears it",
       context do
    complete_unheard(context, fn -> roll_back(context) end)
  end

  step "the subagent completes, and the user rolls back its turn and asks again before the caller hears it",
       context do
    complete_unheard(context, fn ->
      roll_back(context)
      World.send_turn(context, "subagent", "wait for it")
      World.await_runs(context, "subagent", ["rolled_back", "running"])
      cancel_queued_turn(context)
    end)
  end

  step "{string} is told the task was cancelled without an answer",
       %{args: [parent]} = context do
    message = await_result_message(context, parent)
    assert message["text"] =~ ~s(status="cancelled")
    assert message["text"] =~ "\n(no answer)\n"
    context
  end

  step "the agent in {string} delegated a task to Claude that is still working",
       %{args: [caller]} = context do
    context =
      context
      |> World.fake_providers()
      |> delegate(caller, %{
        "task" => "start and wait",
        "target" => %{"providerInstanceId" => "claudeAgent"}
      })

    World.await_claude(context, "subagent", &World.prompt_started?/1)
    context
  end

  # Claude holds the answer to the prompt that continues it for its gate, so the turn
  # that says nothing is all it has run.
  step "the MC restarts and Claude reports the work the restart cut off in a turn that says nothing",
       context do
    World.put_os_env("FAKE_CLAUDE_ORPHANED", "task-old-1")
    World.put_os_env("FAKE_CLAUDE_ORPHANED_SILENT", "1")
    context = %{context | mc: HalC2.Test.Mc.restart(context.mc), clients: %{}}

    # The continuation's turn started, or its run is over already.
    continuation = fn state ->
      Enum.find(StreamState.list(state, "run"), &(&1["ordinal"] == 2))
    end

    World.await_value(context, "subagent", continuation)

    World.await_claude(context, "subagent", fn runtime ->
      World.prompt_started?(runtime) or
        continuation.(World.state(context, "subagent"))["completedAt"] != nil
    end)

    context
  end

  step "the subagent's continued turn is still running", context do
    assert [%{"status" => "interrupted"}, %{"status" => "running"}] =
             World.runs(context, "subagent")

    context
  end

  step "Claude answers the subagent's continued turn with {string}",
       %{args: [answer]} = context do
    World.open_gate(context, "orphan-reported")
    World.await_runs(context, "subagent", ["interrupted", "completed"])
    assert answer in World.replies(context, "subagent")
    context
  end

  step "{string} is told once that the task is {string}", %{args: [caller, status]} = context do
    await_result_message(context, caller)

    assert [text] =
             for(
               %{"text" => "<delegated_task_result" <> _ = text} <- messages(context, caller),
               do: text
             )

    assert text =~ ~s(taskId="#{context.task_id}")
    assert text =~ ~s(status="#{status}")
    # Acknowledged once the caller's turn about it has read it.
    assert task(context)["completionDelivery"]["state"] in ~w(delivered acknowledged)
    context
  end

  step "the task ended when its child's turn did", context do
    task = task(context)
    child = World.await_stream(task["childThreadId"], & &1)
    run = child |> HalC2.StreamState.list("run") |> Enum.max_by(& &1["ordinal"])
    assert task["completedAt"] == run["completedAt"]
    context
  end

  step "the task summary is {string}", %{args: [summary]} = context do
    assert task(context)["result"] == summary
    context
  end

  # The task as its caller had it before the child's end reached it.
  # Ends the caller's turns first, including the one the result woke.
  step "the caller was never told the task ended", context do
    open = %{"status" => "running", "completedAt" => nil}
    parent = World.thread_id(context, context.task_parent)
    quiet(parent, 10)

    {:ok, _} =
      HalC2.Streams.commit(parent, :thread, [
        {"subagent", context.task_id,
         %{
           "s" =>
             Map.merge(open, %{
               "result" => nil,
               "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil}
             })
         }},
        {"node", context.task_id, %{"s" => open}},
        {"turn-item", "turn-item:subagent:#{context.task_id}", %{"s" => open}}
      ])

    context
  end

  step "the turn that delegated the task was rolled back since", context do
    parent = World.thread_id(context, context.task_parent)

    {:ok, _} =
      HalC2.Streams.commit(
        parent,
        :thread,
        for(
          run <- World.runs(context, context.task_parent),
          do: {"run", run["id"], %{"s" => %{"status" => "rolled_back"}}}
        )
      )

    :ok = HalC2.Streams.flush_shell(parent)
    context
  end

  step "the delivered result says why it failed", context do
    message = await_result_message(context, "parent")
    assert message["text"] =~ ~s(status="failed")
    assert message["text"] =~ "\nthe turn failed\n"
    refute message["text"] =~ "(no answer)"
    context
  end

  step "the agent asks for the task's status", context do
    Map.put(context, :mcp_result, status(context))
  end

  step "it sees the child thread, provider, model, status and whether child runs are pending",
       context do
    assert {:ok, status} = context.mcp_result
    assert status["childThreadId"] == World.thread_id(context, "subagent")
    assert status["providerInstanceId"] == "codex"
    assert status["model"] == "gpt-5.4"
    assert status["status"] == "running"
    assert status["hasPendingChildRuns"] == true
    context
  end

  step "the work state is {string} until the task ends and {string} after",
       %{args: [working, done]} = context do
    assert {:ok, %{"workState" => ^working}} = context.mcp_result
    complete(context, "Done")
    assert {:ok, %{"workState" => ^done, "hasPendingChildRuns" => false}} = status(context)
    context
  end

  step "the agent in {string} asks for the status of task {string}",
       %{args: [caller, task_id]} = context do
    result = World.mcp_tool(context, caller, "task_status", %{"taskId" => task_id})
    Map.put(context, :mcp_result, result)
  end

  # How a caller names its task: the id it was given, that id without its prefix (what a
  # compacted context may keep of it), or the subagent's thread (hal-c2#2612).
  step "the agent in {string} asks for the status of the task by {string}",
       %{args: [caller, name]} = context do
    result =
      World.mcp_tool(context, caller, "task_status", %{"taskId" => task_ref(context, name)})

    Map.put(context, :mcp_result, result)
  end

  step "it is the task, and the work state is {string}", %{args: [state]} = context do
    task_id = context.task_id

    assert {:ok, %{"taskId" => ^task_id, "status" => "running", "workState" => ^state}} =
             context.mcp_result

    context
  end

  step "the agent in {string} cancels the task by {string}", %{args: [caller, name]} = context do
    result =
      World.mcp_tool(context, caller, "task_cancel", %{"taskId" => task_ref(context, name)})

    assert {:ok, %{"status" => "cancelled"}} = result
    Map.put(context, :mcp_result, result)
  end

  step "the agent cancels the task", context do
    result = World.mcp_tool(context, "parent", "task_cancel", %{"taskId" => context.task_id})
    Map.put(context, :mcp_result, result)
  end

  step "the subagent's turn is interrupted", context do
    assert {:ok, _} = context.mcp_result
    World.await_runs(context, "subagent", ["interrupted"])
    context
  end

  step "a message is queued behind the subagent's turn", context do
    {{:ok, _}, context} = World.send_message(context, "subagent", "and another thing")
    context
  end

  step "the subagent's turn is interrupted and the message behind it cancelled", context do
    assert {:ok, _} = context.mcp_result
    World.await_runs(context, "subagent", ["interrupted", "cancelled"])
    context
  end

  step "the task is cancelled and its delivery disposed", context do
    task = task(context)
    assert task["status"] == "cancelled"
    assert task["completionDelivery"]["state"] == "disposed"
    context
  end

  # --- delivery commands ---------------------------------------------------------------

  step "the wake policy is changed to always", context do
    {reply, context} = World.dispatch(context, wake_command(context, "always"))
    assert {:ok, _} = reply
    await_task(context, &(&1["completionWake"] == "always"))
    context
  end

  step "the result is delivered as a message when the task ends", context do
    complete(context, "Done")
    await_task(context, &(&1["completionDelivery"]["state"] == "delivered"))
    assert await_result_message(context, "parent")["text"] =~ "\nDone\n"
    assert {:ok, %{"status" => "completed"}} = Task.await(context.wait)
    context
  end

  step "a delegated task of {string} finished with a delivered result",
       %{args: [parent]} = context do
    context = delegate(context, parent, %{"mode" => "async"})
    complete(context, "Done")
    await_task(context, &(&1["completionDelivery"]["state"] == "delivered"))
    message = await_result_message(context, parent)
    assert Enum.any?(World.runs(context, parent), &(&1["userMessageId"] == message["id"]))
    Map.put(context, :result_message, message)
  end

  step "the caller acknowledges the delivery naming the run that saw it", context do
    [seen | _] = World.runs(context, "parent")

    {reply, context} =
      World.dispatch(context, delivery_command(context, "acknowledge", seen["id"]))

    assert {:ok, _} = reply
    Map.put(context, :seen_run, seen["id"])
  end

  step "the task records which run observed its result", context do
    assert task(context)["completionDelivery"] == %{
             "state" => "acknowledged",
             "observedByRunId" => context.seen_run
           }

    # The agent has the result, so its queued result message is not run.
    World.await_state(context, "parent", fn state ->
      Enum.any?(
        StreamState.list(state, "run"),
        &(&1["userMessageId"] == context.result_message["id"] and &1["status"] == "cancelled")
      )
    end)

    context
  end

  step "disposing a delivery stops it from being delivered again", context do
    {reply, context} = World.dispatch(context, delivery_command(context, "dispose"))
    assert {:ok, _} = reply

    assert %{"state" => "disposed", "observedByRunId" => nil} =
             task(context)["completionDelivery"]

    # Acknowledging a disposed delivery leaves it disposed.
    {reply, context} = World.dispatch(context, delivery_command(context, "acknowledge", nil))
    assert {:ok, _} = reply
    assert task(context)["completionDelivery"]["state"] == "disposed"

    # A task disposed while it works sends no result when it ends.
    context = delegate(context, "parent", %{"mode" => "async"})
    {reply, context} = World.dispatch(context, delivery_command(context, "dispose"))
    assert {:ok, _} = reply
    complete(context, "Late")
    assert task(context)["completionDelivery"]["state"] == "disposed"
    refute Enum.any?(messages(context, "parent"), &(&1["text"] =~ context.task_id))
    context
  end

  step "a delegated task result was delivered into {string} as a message",
       %{args: [parent]} = context do
    context = delegate(context, parent, %{"mode" => "async"})
    complete(context, "Done")
    message = await_result_message(context, parent)
    assert message["delegatedCompletion"]["taskIds"] == [context.task_id]
    assert message["delegatedCompletion"]["acceptedAt"] == nil
    Map.put(context, :result_message, message)
  end

  step "the provider accepts the delivery", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "notification.delivery.accept",
        "commandId" => "command:mailbox-accepted:#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, "parent"),
        "messageId" => context.result_message["id"]
      })

    context
  end

  step "the message is recorded as accepted, separately from the agent reading it", context do
    message =
      StreamState.get(World.state(context, "parent"), "message")[context.result_message["id"]]

    assert is_binary(message["delegatedCompletion"]["acceptedAt"])

    assert task(context)["completionDelivery"] == %{
             "state" => "delivered",
             "observedByRunId" => nil
           }

    context
  end

  step "a client requests a delegated task for the active run of {string}",
       %{args: [parent]} = context do
    [run] = World.runs(context, parent)
    thread = World.thread(context, parent)

    {reply, context} =
      World.dispatch(context, %{
        "type" => "delegated_task.request",
        "parentThreadId" => thread["id"],
        "parentRunId" => run["id"],
        "parentNodeId" => run["rootNodeId"],
        "task" => "wait for it",
        "modelSelection" => thread["modelSelection"],
        "runtimeMode" => thread["runtimeMode"],
        "interactionMode" => thread["interactionMode"]
      })

    assert {:ok, _} = reply
    context |> Map.put(:task, "wait for it") |> await_child(parent)
  end

  step "a subagent thread starts as if the agent had delegated it", context do
    child = World.thread(context, "subagent")
    parent_id = World.thread_id(context, "parent")

    assert %{"parentThreadId" => ^parent_id, "relationshipToParent" => "subagent"} =
             child["lineage"]

    World.await_runs(context, "subagent", ["running"])
    assert [%{"text" => text} | _] = messages(context, "subagent")
    assert String.ends_with?(text, "wait for it")

    assert %{"origin" => "app_owned", "status" => "running", "childThreadId" => child_id} =
             task(context)

    assert child_id == child["id"]
    assert {:ok, %{"workState" => "working"}} = status(context)
    context
  end

  # --- work the subagent owes (hal-c2/hal-c2#508) ------------------------------------

  step "the agent in {string} delegated a task whose subagent left a command running in the background",
       %{args: [caller]} = context do
    context = delegate(context, caller, %{"mode" => "async"})
    World.await_runs(context, "subagent", ["running"])
    leave_background(context, "The dev server is running.")
  end

  step "the subagent's turn ended while a command it started is still running in the background",
       context do
    World.await_runs(context, "subagent", ["running"])
    leave_background(context, "The dev server is running.")
  end

  # The subagent's own task answers at once, and its result waits behind the subagent's
  # turn. The task is titled so the subagent's turn about it holds (the fake Codex keeps
  # a turn whose text says "wait" open).
  step "the subagent's turn ended while a task it delegated finished but that result has not reached it",
       context do
    context = delegate_own(context, %{"task" => "say Found it", "title" => "wait here"})
    World.await_state(context, "subagent", &own_settled?(&1, context))
    World.send_turn(context, "subagent", "say Waiting on my task.")
    World.await_runs(context, "subagent", ["completed", "running"])
    context
  end

  # Its turn about its own task answers with where it is ("where are we").
  step "the subagent's turn ended while a task it delegated itself is still working", context do
    context = delegate_own(context, %{"task" => "wait for it", "title" => "where are we"})

    World.await_stream(context.own_child, fn state ->
      Enum.map(StreamState.list(state, "run"), & &1["status"]) == ["running"]
    end)

    World.send_turn(context, "subagent", "say Waiting on my task.")
    World.await_row(World.thread_id(context, "subagent"), &(&1["runningBackgroundTasks"] != []))
    context
  end

  step "the subagent's own task is done and the subagent's turn about it ends", context do
    own = Map.update!(context, :threads, &Map.put(&1, "own", context.own_child))
    World.send_turn(own, "own", "say Found it")
    await_task(context, &(&1["status"] == "completed"))
    context
  end

  step "the task summary is the answer of the subagent's turn about its own task", context do
    assert task(context)["result"] =~ ~r/^on native-thread-\d+ history /
    context
  end

  step "the agent in {string} asks for the task's status", %{args: [_caller]} = context do
    Map.put(context, :mcp_result, status(context))
  end

  step "the work state is {string}", %{args: [state]} = context do
    if state == "result_available", do: await_task(context, &(&1["status"] == "completed"))
    assert {:ok, %{"workState" => ^state}} = status(context)
    context
  end

  step "the task is still running and the work state is {string}", %{args: [state]} = context do
    assert {:ok, %{"status" => "running", "workState" => ^state}} = status(context)
    context
  end

  step "the subagent's provider session ends", context do
    World.await_row(World.thread_id(context, "subagent"), &(&1["runningBackgroundTasks"] != []))
    :ok = HalC2.Orchestration.release_session(World.thread_id(context, "subagent"))
    context
  end

  # Codex reports the command's exit; between turns the MC wakes Codex with a turn of
  # its own about it, which the fake answers "Hello from codex".
  step "the command ends and the subagent's turn about it ends", context do
    {_pid, runtime} = World.codex_runtime(context, "subagent")
    ordinal = length(World.runs(context, "subagent")) + 1

    World.codex_notify(context, "subagent", "item/completed", %{
      "threadId" => runtime.native_thread_id,
      "turnId" => "native-turn-1",
      "item" => %{
        "type" => "commandExecution",
        "id" => "cmd-bg",
        "command" => "npm run dev",
        "status" => "completed",
        "aggregatedOutput" => "bye",
        "exitCode" => 0
      }
    })

    World.await_state(context, "subagent", fn state ->
      Enum.any?(
        StreamState.list(state, "run"),
        &(&1["ordinal"] == ordinal and &1["status"] == "completed")
      )
    end)

    await_task(context, &(&1["status"] == "completed"))
    context
  end

  step "{string} receives one result message, with the answer of the subagent's turn about the command",
       %{args: [parent]} = context do
    await_result_message(context, parent)
    assert [message] = result_messages(context, parent)
    assert message["text"] =~ "\nHello from codex\n"
    context
  end

  step "no result message to {string} says {string}", %{args: [parent, text]} = context do
    refute Enum.any?(result_messages(context, parent), &(&1["text"] =~ text))
    context
  end

  step "the task summary is the answer of the subagent's turn about the command", context do
    assert task(context)["result"] == "Hello from codex"
    context
  end

  step "the subagent answered {string} with a turn to handle an update from a monitor queued behind it",
       %{args: [answer]} = context do
    World.await_runs(context, "subagent", ["running"])
    queue(context, "rate limit")
    end_turn(context, answer)
    context
  end

  # A Monitor tool item still running in the subagent's turn, as Claude leaves
  # one (it runs on after the turn); the subagent never marked it as work it
  # waits on, so it stays out of `pendingBackgroundTasks` (what holds a thread
  # Working). Written to the stream as a provider reports it, the way the
  # delegation property's monitor command does.
  step "the subagent answered {string} with a monitor running that it marked as not waited on",
       %{args: [answer]} = context do
    World.await_runs(context, "subagent", ["running"])
    [%{"id" => run_id}] = World.runs(context, "subagent")
    child = World.thread_id(context, "subagent")
    item = "turn-item:monitor-1"

    {:ok, _} =
      HalC2.Streams.commit(child, :thread, [
        {"turn-item", item,
         %{
           "s" => %{
             "id" => item,
             "nodeId" => item,
             "ordinal" => 1_000,
             "type" => "dynamic_tool",
             "toolName" => "Monitor",
             "runId" => run_id,
             "input" => %{"command" => "tail -f log/dev.log"},
             "status" => "running",
             "nativeItemRef" => %{"driver" => "claudeAgent", "nativeId" => "mon-1"}
           }
         }}
      ])

    Map.put(context, :monitor_answer, answer)
  end

  step "the subagent's turn ends", context do
    end_turn(context, context[:monitor_answer] || "Done")

    World.await_row(
      World.thread_id(context, "subagent"),
      &(&1["runningBackgroundTasks"] != [] and &1["pendingBackgroundTasks"] == [])
    )

    context
  end

  step "that turn ends without a word", context do
    await_task(context, &(&1["status"] == "completed"))
    context
  end

  step "the subagent answered {string} and then {string}, with a third turn still working",
       %{args: [first, second]} = context do
    World.await_runs(context, "subagent", ["running"])
    queue(context, "say " <> second)
    queue(context, "wait for it")
    end_turn(context, first)
    World.await_runs(context, "subagent", ["completed", "completed", "running"])
    context
  end

  step "the subagent's second turn was rolled back before the task settled", context do
    [_, second, _] = World.runs(context, "subagent")
    child = World.thread_id(context, "subagent")

    {:ok, _} =
      HalC2.Streams.commit(child, :thread, [
        {"run", second["id"], %{"s" => %{"status" => "rolled_back"}}}
      ])

    assert task(context)["status"] == "running"
    context
  end

  step "the third turn ends without a word", context do
    {_pid, runtime} = World.codex_runtime(context, "subagent")

    World.codex_notify(context, "subagent", "turn/completed", %{
      "threadId" => runtime.native_thread_id,
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "completed"}
    })

    await_task(context, &(&1["status"] == "completed"))
    context
  end

  # --- models a task names ---------------------------------------------------------

  step "a provider offers {string}", %{args: [model]} = context do
    codex_models(context, ["gpt-6-luna", model], [])
  end

  step "an agent requests {string} which the provider does not offer",
       %{args: [model]} = context do
    delegate(context, "parent", %{
      "target" => %{"providerInstanceId" => "codex", "model" => model}
    })
  end

  step "the refusal suggests retrying with {string}", %{args: [model]} = context do
    assert {:error, "model_unavailable", message} = context.mcp_result
    assert message =~ "is not advertised by provider codex. Did you mean #{model}?"
    context
  end

  # Six current models and four superseded ones, the superseded listed first.
  step "the provider advertises ten models", context do
    current = for n <- 1..6, do: "gpt-6-current-#{n}"
    legacy = for n <- 1..4, do: "gpt-5-legacy-#{n}"

    context
    |> codex_models(current, legacy, legacy ++ current)
    |> Map.put(:models, current ++ legacy)
  end

  step "an agent requests an unrelated model name", context do
    delegate(context, "parent", %{
      "target" => %{"providerInstanceId" => "codex", "model" => "vendor/zeta"}
    })
  end

  step "the refusal lists eight models with current ones first and explains how to find the remaining two",
       context do
    assert {:error, "model_unavailable", message} = context.mcp_result

    assert message ==
             "Model vendor/zeta is not advertised by provider codex. Advertised models: " <>
               Enum.join(Enum.take(context.models, 8), ", ") <>
               " and 2 more; orchestrator_capabilities with a query finds them."

    context
  end

  # Codex's model list: `current` and `legacy` (each offering an upgrade), in `order`,
  # re-read now. The first current model is the default.
  defp codex_models(context, current, legacy, order \\ nil) do
    listed =
      for slug <- order || current ++ legacy do
        %{
          "id" => slug,
          "model" => slug,
          "displayName" => slug,
          "isDefault" => slug == hd(current)
        }
        |> then(&if(slug in legacy, do: Map.put(&1, "upgrade", hd(current)), else: &1))
      end

    World.put_os_env("FAKE_CODEX_MODELS", JSON.encode!(listed))
    :ok = HalC2.Codex.Provider.load()
    context
  end

  # --- the model the provider ran ------------------------------------------------------

  @claude_listed [
    %{"value" => "opus", "resolvedModel" => "claude-opus-5-5", "displayName" => "Opus 5.5"},
    %{"value" => "sonnet", "resolvedModel" => "claude-sonnet-5-5", "displayName" => "Sonnet 5.5"},
    %{
      "value" => "claude-opus-4-5",
      "resolvedModel" => "claude-opus-4-5",
      "displayName" => "Opus 4.5"
    }
  ]

  step "the agent in {string} delegated a task to {string} on {string}",
       %{args: [caller, instance, model]} = context do
    # Claude Code lists its Claude 5 models under aliases (`opus` for `claude-opus-5-5`).
    if instance == "claudeAgent" do
      World.put_os_env("FAKE_CLAUDE_MODELS", JSON.encode!(@claude_listed))
      :ok = HalC2.Claude.Provider.load()
    end

    context =
      delegate(context, caller, %{
        "mode" => "async",
        "target" => %{"providerInstanceId" => instance, "model" => model}
      })

    assert {:ok, %{"taskId" => _}} = context.mcp_result
    World.await_runs(context, "subagent", ["running"])
    context
  end

  # Claude's answer comes from `model`, and its turn ends.
  step "Claude reports running the task on {string}", %{args: [model]} = context do
    claude_says(context, "subagent", [
      %{
        "type" => "assistant",
        "parent_tool_use_id" => nil,
        "message" => %{
          "id" => "m-review",
          "model" => model,
          "role" => "assistant",
          "content" => [%{"type" => "text", "text" => "The review found nothing."}]
        }
      },
      %{"type" => "result", "subtype" => "success", "is_error" => false}
    ])

    await_task(context, &(&1["status"] == "completed"))
    context
  end

  step "the task's status and the child's runs name {string} as the model that ran",
       %{args: [model]} = context do
    assert {:ok, %{"executedModel" => ^model}} = status(context)
    assert [%{"appliedModel" => ^model}] = World.runs(context, "subagent")
    context
  end

  step "the result the parent receives starts with {string}", %{args: [note]} = context do
    assert task(context)["result"] == note <> "\n\nThe review found nothing."
    context
  end

  step "the result the parent receives does not say another model ran", context do
    assert task(context)["result"] == "The review found nothing."
    context
  end

  # --- background waits ----------------------------------------------------------------

  step "an agent calls {string} with task IDs that do not match any background task on the thread",
       %{args: [tool]} = context do
    selection = %{"instanceId" => "claudeAgent", "model" => "claude-sonnet-4-6"}

    context =
      World.launch_titled(context, "worker", nil, "wait for it", %{"modelSelection" => selection})

    World.await_runs(context, "worker", ["running"])

    reply =
      World.mcp_tool(context, "worker", tool, %{"taskIds" => ["placeholder"]}, "claudeAgent")

    Map.put(context, :mcp_result, reply)
  end

  step "the tool returns an error instead of succeeding with zero matched tasks", context do
    assert {:error, "invalid_request", message} = context.mcp_result
    assert message =~ "None of these IDs is running background work on this thread"
    context
  end

  # --- options on the caller's model ------------------------------------------------

  step "{string} runs with fast mode on", %{args: [thread]} = context do
    selection = World.thread(context, thread)["modelSelection"]

    World.patch_thread(context, thread, %{
      "modelSelection" => Map.put(selection, "options", [%{"id" => "fastMode", "value" => true}])
    })

    context
  end

  step "{string} delegates a task that sets the reasoning effort to {string}",
       %{args: [caller, effort]} = context do
    instance = World.thread(context, caller)["modelSelection"]["instanceId"]

    delegate(context, caller, %{
      "target" => %{
        "providerInstanceId" => instance,
        "options" => [%{"id" => "reasoningEffort", "value" => effort}]
      }
    })
  end

  step "{string} delegates a task on another model", %{args: [caller]} = context do
    %{"instanceId" => instance, "model" => model} =
      World.thread(context, caller)["modelSelection"]

    other =
      Enum.find_value(HalC2.Environment.providers(), fn provider ->
        provider["instanceId"] == instance &&
          Enum.find_value(provider["models"] || [], &(&1["slug"] != model && &1["slug"]))
      end) || flunk("#{instance} advertises no model besides #{model}")

    delegate(context, caller, %{
      "target" => %{"providerInstanceId" => instance, "model" => other}
    })
  end

  step "the subagent runs with effort {string} and fast mode on", %{args: [effort]} = context do
    assert {:ok, %{"taskId" => _}} = context.mcp_result
    options = subagent_options(context)
    assert options["reasoningEffort"] == effort
    assert options["fastMode"] == true
    context
  end

  step "the subagent runs without fast mode", context do
    assert {:ok, %{"taskId" => _}} = context.mcp_result
    refute Map.has_key?(subagent_options(context), "fastMode")
    context
  end

  # Codex's GPT-6 Luna offers reasoning levels and no faster tier; the thread's stored
  # selection still names fast mode, off.
  step "{string} was launched on a model without fast mode, with fast mode stored off",
       %{args: [thread]} = context do
    World.put_os_env(
      "FAKE_CODEX_MODELS",
      JSON.encode!([
        %{
          "model" => "gpt-6-luna",
          "displayName" => "GPT-6 Luna",
          "isDefault" => true,
          "defaultReasoningEffort" => "medium",
          "supportedReasoningEfforts" =>
            for(effort <- ~w(low medium high), do: %{"reasoningEffort" => effort})
        }
      ])
    )

    :ok = HalC2.Codex.Provider.load()

    World.patch_thread(context, thread, %{
      "modelSelection" => %{
        "instanceId" => "codex",
        "model" => "gpt-6-luna",
        "options" => [
          %{"id" => "reasoningEffort", "value" => "high"},
          %{"id" => "fastMode", "value" => false}
        ]
      }
    })

    context
  end

  step "the agent in {string} asks for the orchestrator's capabilities",
       %{args: [thread]} = context do
    assert {:ok, capabilities} = World.mcp_tool(context, thread, "orchestrator_capabilities")
    Map.merge(context, %{capabilities: capabilities, task_parent: thread})
  end

  step "the inherited options do not include fast mode", context do
    assert context.capabilities["inheritedOptions"] == [
             %{"id" => "reasoningEffort", "value" => "high"}
           ]

    context
  end

  step "it delegates a task giving those inherited options", context do
    delegate(context, context.task_parent, %{
      "target" => %{
        "providerInstanceId" => context.capabilities["inheritedProviderInstanceId"],
        "model" => context.capabilities["inheritedModel"],
        "options" => context.capabilities["inheritedOptions"]
      }
    })
  end

  step "the subagent starts with only the options its model has", context do
    assert {:ok, %{"taskId" => _}} = context.mcp_result
    assert subagent_options(context) == %{"reasoningEffort" => "high"}
    context
  end

  defp subagent_options(context) do
    selection = World.thread(context, "subagent")["modelSelection"]
    Map.new(selection["options"] || [], &{&1["id"], &1["value"]})
  end

  # --- messages steered into a subagent -------------------------------------------

  step "a subagent is running a turn that no task is waiting on", context do
    context = delegate(context, "parent", %{"mode" => "async", "task" => "say Done"})
    await_task(context, &(&1["status"] == "completed"))
    World.send_turn(context, "subagent", "wait")
    World.await_runs(context, "subagent", ["completed", "running"])
    context
  end

  step "the parent sends it a message that steers the running turn", context do
    result =
      World.mcp_tool(context, "parent", "hal_c2_thread_send", %{
        "threadId" => World.thread_id(context, "subagent"),
        "message" => "Check the docs too"
      })

    Map.put(context, :mcp_result, result)
  end

  step "the parent is told the message was steered", context do
    assert {:ok, %{"delivery" => "steer_active"}} = context.mcp_result
    context
  end

  step "no task is opened for it", context do
    assert [%{"status" => "completed"}] =
             StreamState.list(World.state(context, "parent"), "subagent")

    context
  end

  step "the parent is not shown waiting on the subagent", context do
    parent = World.state(context, "parent")

    refute Enum.any?(
             StreamState.list(parent, "subagent"),
             &(&1["status"] in ~w(preparing starting running waiting))
           )

    refute HalC2.Orchestration.Delegation.working_task?(
             World.thread_id(context, "parent"),
             World.thread_id(context, "subagent")
           )

    context
  end

  # --- review rounds ----------------------------------------------------------------

  step "a delegated review task has finished", context do
    context = delegate(context, "parent", %{"mode" => "async", "task" => "say Looks good"})
    await_task(context, &(&1["status"] == "completed"))
    context
  end

  step "the parent wants the child to review again", context do
    Map.put(context, :instructions, HalC2.Mcp.instructions(false))
  end

  step "the instructions tell it to start a new delegated task with the full context and a new request id",
       context do
    assert context.instructions =~
             "start a new `delegate_task` with the full context and a new `clientRequestId`"

    context
  end

  step "cancelling the finished task leaves later runs of the child thread alone", context do
    World.send_turn(context, "subagent", "wait")
    World.await_runs(context, "subagent", ["completed", "running"])

    assert {:error, "task_not_cancellable", _} =
             World.mcp_tool(context, "parent", "task_cancel", %{"taskId" => context.task_id})

    assert ["completed", "running"] = Enum.map(World.runs(context, "subagent"), & &1["status"])
    assert task(context)["status"] == "completed"
    context
  end

  # --- access modes per provider ---------------------------------------------------

  step ~r/^"(?<thread>[^"]+)" is in (?<mode>full access|auto-accept edits|auto)$/,
       %{args: [thread, mode]} = context do
    World.patch_thread(context, thread, %{"runtimeMode" => access_mode(mode)})
    context
  end

  step "the agent in {string} delegates a task to Muse Code asking for auto-accept edits",
       %{args: [caller]} = context do
    context
    |> with_muse()
    |> delegate(caller, %{
      "target" => %{"providerInstanceId" => "muse"},
      "runtimeMode" => "auto-accept-edits"
    })
  end

  step "the agent in {string} delegates a task to Muse Code without naming an access mode",
       %{args: [caller]} = context do
    context |> with_muse() |> delegate(caller, %{"target" => %{"providerInstanceId" => "muse"}})
  end

  step "the MC's list of Muse models was read before {string} was added",
       %{args: [model]} = context do
    context = with_muse(context)
    listed = %{"modelId" => "fake/one", "providerId" => "meta", "displayLabel" => "Fake One"}
    added = %{"modelId" => model, "providerId" => "meta", "displayLabel" => model}
    HalC2.Test.FakeAcp.configure(context, "muse", &Map.put(&1, "models", [listed, added]))
    refute model in muse_models()
    Map.put(context, :muse_reads, muse_reads(context))
  end

  step "the agent delegates a task to {string}", %{args: [model]} = context do
    target = %{"providerInstanceId" => "muse", "model" => model}
    delegate(context, "parent", %{"target" => target})
  end

  step "the MC reads Muse's models again", context do
    assert muse_reads(context) == context.muse_reads + 1
    assert length(muse_models()) == 2
    context
  end

  step "the task starts on {string}", %{args: [model]} = context do
    assert {:ok, %{"taskId" => _}} = context.mcp_result

    assert %{"instanceId" => "muse", "model" => ^model} =
             World.thread(context, "subagent")["modelSelection"]

    assert [%{"params" => %{"modelId" => ^model}}] =
             HalC2.Test.FakeAcp.received(context, "session/start", "muse")

    context
  end

  defp muse_reads(context),
    do: length(HalC2.Test.FakeAcp.received(context, "model/list", "muse"))

  defp muse_models do
    muse = Enum.find(HalC2.Environment.providers(), &(&1["instanceId"] == "muse"))
    Enum.map(muse["models"], & &1["slug"])
  end

  step "the tool fails and lists the access modes Muse Code offers", context do
    assert {:error, "runtime_mode_unsupported", message} = context.mcp_result

    assert message =~ "approval-required, full-access"
    assert World.state(context, "parent") |> StreamState.list("subagent") == []
    context
  end

  # Muse offers approval-required and full access; auto-accept edits sits between them.
  step "the subagent runs in the broadest mode Muse Code offers that does not exceed {string}'s",
       context do
    assert {:ok, %{"taskId" => _}} = context.mcp_result
    assert World.thread(context, "subagent")["runtimeMode"] == "approval-required"
    context
  end

  step "an agent asks for the orchestrator's capabilities", context do
    context = with_muse(context)

    Map.put(
      context,
      :mcp_result,
      World.mcp_tool(context, "parent", "orchestrator_capabilities")
    )
  end

  step "each provider lists the access modes it offers", context do
    assert {:ok, %{"providers" => providers}} = context.mcp_result
    modes = Map.new(providers, &{&1["providerInstanceId"], &1["runtimeModes"]})
    assert modes["muse"] == ~w(approval-required full-access)
    assert modes["codex"] == ~w(approval-required auto-accept-edits auto full-access)
    context
  end

  # The provider is on for the MC and in another project, and off only in the
  # caller's project (its `providerInstances` switch there).
  step "{string} is turned off for the project of {string} and on in another project",
       %{args: [instance, caller]} = context do
    HalC2.Test.FakeAcp.services()
    context = HalC2.Test.FakeAcp.install(context, instance, %{}, enabled: true)

    {_, context} =
      HalC2.Test.FakeAcp.await_providers(
        context,
        &match?(%{}, HalC2.Test.FakeAcp.find(&1, instance))
      )

    context = World.create_project(context, "other")
    mine = World.thread(context, caller)["projectId"]
    other = World.project(context, "other").id
    {settings, version} = HalC2.Settings.get()
    overrides = Map.get(settings, "projectSettingsOverrides", %{})

    settings =
      Map.put(
        settings,
        "projectSettingsOverrides",
        Map.merge(overrides, %{
          mine => %{"providerInstances" => %{instance => %{"enabled" => false}}},
          other => %{"providerInstances" => %{instance => %{"enabled" => true}}}
        })
      )

    {:ok, _} = HalC2.Settings.put(settings, version)
    context
  end

  step "{string} is listed as unable to run a child task, saying it is off for this project",
       %{args: [instance]} = context do
    entry = Enum.find(context.capabilities["providers"], &(&1["providerInstanceId"] == instance))
    assert entry["canRunChildTask"] == false
    assert Enum.any?(entry["constraints"], &(&1 =~ "turned off for this project"))
    context
  end

  # The fake Pi offers approval-required, auto-accept edits and full access; a thread the
  # caller launches through `create_threads` inherits its mode.
  step "the agent in {string} launches a thread on Pi without naming an access mode",
       %{args: [caller]} = context do
    context = with_pi(context)
    result = launch_on_pi(context, caller, %{})
    assert {:ok, %{"threads" => [%{"threadId" => id}]}} = result
    Map.merge(context, %{launched: id, launch_caller: caller})
  end

  # `hal_c2_thread_launch` needs a full-access caller, so what it inherits is full access:
  # the step-down is only seen on a provider that lacks that, here a plugin's.
  step "the agent in {string} launches a project thread on a provider that offers no full access without naming an access mode",
       %{args: [caller]} = context do
    context =
      context
      |> HalC2.Steps.Plugins.Turns.providers()
      |> HalC2.Steps.Plugins.Fixtures.install(
        "acme",
        HalC2.Steps.Plugins.Fixtures.provider("acme",
          runtime_modes: ~w(approval-required auto-accept-edits)
        )
      )
      |> HalC2.Steps.Plugins.Fixtures.enable("acme")

    assert {:ok, %{"threadId" => id}} = launch_project(context, caller, "acme", %{})
    Map.put(context, :launched, id)
  end

  step "the project thread runs in auto-accept edits, the broadest mode that provider offers",
       context do
    thread = HalC2.Mcp.Tools.thread(context.launched)
    assert thread["runtimeMode"] == "auto-accept-edits"
    assert thread["modelSelection"]["instanceId"] == "acme"
    context
  end

  step "the agent in {string} launches a project thread on Muse Code asking for auto-accept edits",
       %{args: [caller]} = context do
    context = with_muse(context)

    Map.put(
      context,
      :mcp_result,
      launch_project(context, caller, "muse", %{"runtimeMode" => "auto-accept-edits"})
    )
  end

  step "the launch fails listing the access modes Muse Code offers and starts no thread",
       context do
    assert {:error, "runtime_mode_unsupported", message} = context.mcp_result
    assert message =~ "approval-required, full-access"

    id = "thread:mcp:#{World.thread_id(context, "parent")}:launch:launch-muse"
    assert HalC2.Mcp.Tools.thread(id) == nil
    context
  end

  step "the new thread runs in auto-accept edits, the broadest mode Pi offers that does not exceed auto",
       context do
    thread = HalC2.Mcp.Tools.thread(context.launched)
    assert thread["runtimeMode"] == "auto-accept-edits"
    assert thread["modelSelection"]["instanceId"] == "pi"
    context
  end

  step "asking for auto by name is refused with the modes Pi offers", context do
    assert {:error, "runtime_mode_unsupported", message} =
             launch_on_pi(context, context.launch_caller, %{"runtimeMode" => "auto"})

    assert message =~ "approval-required, auto-accept-edits, full-access"
    context
  end

  defp launch_project(context, caller, instance, fields) do
    provider = HalC2.Test.FakeAcp.find(HalC2.Environment.providers(), instance)

    World.mcp_tool(
      context,
      caller,
      "hal_c2_thread_launch",
      Map.merge(
        %{
          "clientRequestId" => "launch-#{instance}",
          "modelSelection" => %{
            "instanceId" => instance,
            "model" => hd(provider["models"])["slug"]
          }
        },
        fields
      )
    )
  end

  defp launch_on_pi(context, caller, fields) do
    World.mcp_tool(context, caller, "create_threads", %{
      "clientRequestId" => "pi-#{map_size(fields)}",
      "threads" => [Map.merge(%{"target" => %{"providerInstanceId" => "pi"}}, fields)]
    })
  end

  defp with_pi(context) do
    HalC2.Test.FakeAcp.services()
    context = HalC2.Test.FakeAcp.install_pi(context, %{}, enabled: true)

    {_, context} =
      HalC2.Test.FakeAcp.await_providers(
        context,
        &match?(%{"models" => [_ | _]}, HalC2.Test.FakeAcp.find(&1, "pi"))
      )

    context
  end

  defp access_mode("full access"), do: "full-access"
  defp access_mode("auto"), do: "auto"
  defp access_mode("auto-accept edits"), do: "auto-accept-edits"

  # An enabled Muse Code with a model, so a task can name it.
  defp with_muse(context) do
    HalC2.Test.FakeAcp.services()
    context = HalC2.Test.FakeAcp.install_muse(context, %{}, enabled: true)

    {_, context} =
      HalC2.Test.FakeAcp.await_providers(
        context,
        &match?(%{"models" => [_ | _]}, HalC2.Test.FakeAcp.find(&1, "muse"))
      )

    context
  end

  step "the agent in {string} delegated a task to Grok whose subagent left work running in the background",
       %{args: [caller]} = context do
    grok_background(context, caller)
  end

  step "the agent in {string} delegated a task whose subagent's run ended with other work still going",
       %{args: [caller]} = context do
    context = grok_background(context, caller)
    World.await_runs(context, "subagent", ["completed"])
    context
  end

  step "the subagent's work is stopped", context do
    assert {:ok, %{"status" => "cancelled"}} = context.mcp_result
    World.await_row(World.thread_id(context, "subagent"), &(&1["pendingBackgroundTasks"] == []))
    context
  end

  step "the task is {string}", %{args: [status]} = context do
    assert task(context)["status"] == status
    context
  end

  # A Grok subagent whose turn ended with a shell and a subagent of its own still running.
  defp grok_background(context, caller) do
    context =
      HalC2.Test.FakeAcp.install(context, "grok", %{"configOptions" => [@grok_models]},
        enabled: true
      )

    {_, context} =
      HalC2.Test.FakeAcp.await_providers(
        context,
        &match?(%{"models" => [_ | _]}, HalC2.Test.FakeAcp.find(&1, "grok"))
      )

    context =
      delegate(context, caller, %{
        "mode" => "async",
        "task" => "Start the dev server in the background",
        "target" => %{"providerInstanceId" => "grok"}
      })

    World.await_row(World.thread_id(context, "subagent"), &(&1["runningBackgroundTasks"] != []))
    assert task(context)["status"] == "running"
    context
  end

  # The fake Grok's background turn left a shell (task-sh) and a subagent (its session)
  # running; Grok reports both ended.
  step "Grok reports the subagent's background work ended", context do
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, World.thread_id(context, "subagent"))
    runtime = :sys.get_state(pid)

    for task <- ["task-sh", @grok_child_session] do
      send(
        pid,
        {:json_rpc, runtime.conn,
         {:notification, "x.ai/task_completed",
          %{
            "sessionId" => runtime.session_id,
            "update" => %{
              "sessionUpdate" => "task_completed",
              "task_snapshot" => %{"task_id" => task}
            }
          }}}
      )
    end

    context
  end

  # The report is held at its retry, as one given up on would never come.
  step "the subagent completed with {string}, and the report of its end was lost",
       %{args: [answer]} = context do
    lost_report(context, answer)
  end

  defp lost_report(context, answer) do
    reporter = report_held(context, answer)
    assert task(context)["status"] == "running"
    Map.put(context, :reporter, reporter)
  end

  # Completes the task's child with `answer`, fails the first report of its end, as a
  # thread it reads that restarts under it would, and holds the report at its retry.
  # Returns the reporter, which goes on when sent `:retry`.
  defp report_held(context, answer) do
    World.await_runs(context, "subagent", ["running"])
    failed = :atomics.new(1, [])
    child = World.thread_id(context, "subagent")
    World.put_app_env(:delegation_hook, {__MODULE__, :fail_first_report, [failed, child]})
    gate = :"delegation_retry_gate_#{System.unique_integer([:positive])}"
    :ok = :logger.add_handler(gate, __MODULE__.RetryGate, %{config: self()})
    # A failing step leaves no gate to the next scenario.
    ExUnit.Callbacks.on_exit(fn -> :logger.remove_handler(gate) end)

    World.send_turn(context, "subagent", "say " <> answer)
    assert_receive {:retrying, reporter}, 15_000
    :logger.remove_handler(gate)
    reporter
  end

  # The `:delegation_hook` of `report_held/2`.
  def fail_first_report(failed, child, :reporting, child) do
    if :atomics.exchange(failed, 1, 1) == 0, do: exit(:restarting)
  end

  def fail_first_report(_failed, _child, _stage, _id), do: :ok

  step "the subagent's session is released and the MC's periodic check runs", context do
    child = World.thread_id(context, "subagent")
    World.await_row(child, &(&1["activeRunId"] == nil))
    assert :ok = HalC2.Orchestration.release_session(child)
    HalC2.Orchestration.IdleSessions.check()
    context
  end

  step "the lost report, arriving after all, does not deliver it again", context do
    ref = Process.monitor(context.reporter)
    send(context.reporter, :retry)
    assert_receive {:DOWN, ^ref, _, _, _}, 15_000
    assert [_one] = result_messages(context, context.task_parent)
    context
  end

  # --- cancelling one queued completion (upstream #32815) -----------------------------

  # "one" is delegated from the caller's first turn and "two" from its second, so each
  # has a wake of its own; both finish while that second turn still works, and both
  # wakes wait in its queue. The fake Codex plays each wake turn from the task's title.
  step "the results of two finished children wait in the parent's queue", context do
    context =
      delegate(context, "parent", %{"mode" => "async", "title" => "where are we with one"})

    context =
      context
      |> put_in([:threads, "one"], context.threads["subagent"])
      |> put_in([Access.key(:named_tasks, %{}), "one"], context.task_id)

    World.send_turn(context, "parent", "say Carrying on")
    World.await_runs(context, "parent", ["completed"])
    World.send_turn(context, "parent", "wait for it")
    World.await_runs(context, "parent", ["completed", "running"])

    context =
      delegate(context, "parent", %{"mode" => "async", "title" => "where are we with two"})

    context =
      context
      |> put_in([:threads, "two"], context.threads["subagent"])
      |> put_in([:named_tasks, "two"], context.task_id)
      |> complete_named("one")
      |> complete_named("two")

    World.await_state(context, "parent", &(length(queued_wakes(&1)) == 2))
    context
  end

  step "the user cancels the first", context do
    one = context.named_tasks["one"]
    state = World.state(context, "parent")
    [{run, _message}] = Enum.filter(queued_wakes(state), fn {_, ids} -> ids == [one] end)

    assert {:ok, _} =
             HalC2.Orchestration.dispatch(%{
               "type" => "queued-run.cancel",
               "threadId" => World.thread_id(context, "parent"),
               "runId" => run["id"]
             })

    Map.put(context, :cancelled_wake, run["id"])
  end

  # The caller's turn ends, and the wake left in the queue runs next.
  step "the parent is still woken with the second child's result", context do
    World.send_turn(context, "parent", "say Carrying on")
    [_wake] = await_wakes(context, "parent", ["two"])

    state = World.state(context, "parent")
    assert StreamState.get(state, "run")[context.cancelled_wake]["status"] == "cancelled"
    tasks = StreamState.get(state, "subagent")
    assert tasks[context.named_tasks["one"]]["completionDelivery"]["state"] == "disposed"
    refute tasks[context.named_tasks["two"]]["completionDelivery"]["state"] == "disposed"
    context
  end

  # --- cancelling a task that only waits on background work (upstream #21676) --------

  step "the subagent of task {string} ended its turn and left a command running in the background",
       %{args: [name]} = context do
    context = delegate(context, "parent", %{"mode" => "async"})
    World.await_runs(context, "subagent", ["running"])

    context
    |> leave_background("The dev server is running.")
    |> put_in([:threads, name], context.threads["subagent"])
    |> put_in([Access.key(:named_tasks, %{}), name], context.task_id)
  end

  step "{string} cancels task {string}", %{args: [caller, name]} = context do
    result =
      World.mcp_tool(context, caller, "task_cancel", %{"taskId" => context.named_tasks[name]})

    assert {:ok, %{}} = result
    Map.put(context, :mcp_result, result)
  end

  step "the background command is stopped", context do
    World.await_row(World.thread_id(context, "subagent"), &(&1["runningBackgroundTasks"] == []))
    context
  end

  step "task {string} reads {string}", %{args: [name, status]} = context do
    assert {:ok, %{"status" => ^status}} = context.mcp_result

    assert {:ok, %{"status" => ^status, "workState" => "result_available"}} =
             World.mcp_tool(context, context.task_parent, "task_status", %{
               "taskId" => context.named_tasks[name]
             })

    context
  end

  # The task, its node and its turn item have ended, its result wakes no one, and the
  # caller has no open task on the subagent.
  step "{string} is no longer waiting for it", %{args: [parent]} = context do
    task = task(context)
    assert task["status"] in ~w(completed failed interrupted cancelled)
    assert task["completionDelivery"]["state"] == "disposed"
    assert_status(context, task["status"])

    refute MapSet.member?(
             Delegation.open_tasks(World.thread_id(context, parent)),
             World.thread_id(context, "subagent")
           )

    context
  end

  step "the subagent's command is stopped", context do
    World.await_row(World.thread_id(context, "subagent"), &(&1["runningBackgroundTasks"] == []))
    context
  end

  # --- backlog: roles, targets, request keys ------------------------------------------

  step "the agent in {string} delegates the task {string} with role {string}",
       %{args: [caller, task, role]} = context do
    delegate(context, caller, %{"task" => task, "role" => role})
  end

  step "the agent in {string} delegates the task {string} with no role",
       %{args: [caller, task]} = context do
    delegate(context, caller, %{"task" => task})
  end

  step "the subagent's first message is {string} and then the task",
       %{args: [prefix]} = context do
    [message | _] = messages(context, "subagent")
    assert String.ends_with?(message["text"], "#{prefix}\n\n#{context.task}")
    context
  end

  step "the subagent's first message is the task unchanged", context do
    [message | _] = messages(context, "subagent")
    assert String.ends_with?(message["text"], context.task)
    refute message["text"] =~ "Act as the"
    context
  end

  step "{string} runs on a {string} instance that is healthy",
       %{args: [thread, driver]} = context do
    assert World.thread(context, thread)["modelSelection"]["instanceId"] == driver

    assert %{"enabled" => true} =
             Enum.find(HalC2.Environment.providers(), &(&1["instanceId"] == driver))

    context
  end

  step "{string} runs on a {string} instance that is disabled",
       %{args: [thread, driver]} = context do
    context = World.update_settings(context, %{"providers" => %{driver => %{"enabled" => false}}})
    assert World.thread(context, thread)["modelSelection"]["instanceId"] == driver
    context
  end

  step "another healthy {string} instance exists", %{args: [driver]} = context do
    context =
      World.update_settings(context, %{
        "providerInstances" => %{"codex2" => %{"driver" => driver}}
      })

    assert %{"enabled" => true, "driver" => ^driver} =
             Enum.find(HalC2.Environment.providers(), &(&1["instanceId"] == "codex2"))

    Map.put(context, :other_instance, "codex2")
  end

  step "the agent in {string} delegates a task naming the provider kind {string}",
       %{args: [caller, driver]} = context do
    delegate(context, caller, %{"target" => %{"driverKind" => driver}})
  end

  step "the subagent runs on the instance {string} runs on", %{args: [parent]} = context do
    assert World.thread(context, "subagent")["modelSelection"]["instanceId"] ==
             World.thread(context, parent)["modelSelection"]["instanceId"]

    context
  end

  step "the subagent runs on the other healthy instance", context do
    assert World.thread(context, "subagent")["modelSelection"]["instanceId"] ==
             context.other_instance

    context
  end

  step "the agent in {string} delegates a task and names the provider kind {string} but none is healthy",
       %{args: [caller, driver]} = context do
    context = World.update_settings(context, %{"providers" => %{driver => %{"enabled" => false}}})
    delegate(context, caller, %{"target" => %{"driverKind" => driver}})
  end

  step "the agent in {string} delegates a task and names an instance that is not registered",
       %{args: [caller]} = context do
    delegate(context, caller, %{"target" => %{"providerInstanceId" => "ghost"}})
  end

  step "the agent in {string} delegates a task and names an instance of a different kind than the kind given",
       %{args: [caller]} = context do
    context =
      World.update_settings(context, %{
        "providerInstances" => %{"claude" => %{"driver" => "claudeAgent"}}
      })

    delegate(context, caller, %{
      "target" => %{"providerInstanceId" => "claude", "driverKind" => "codex"}
    })
  end

  step "the agent in {string} delegates a task and names a model the provider does not advertise",
       %{args: [caller]} = context do
    delegate(context, caller, %{"target" => %{"providerInstanceId" => "codex", "model" => "nope"}})
  end

  # A provider, model and descriptor of `type` from what this MC advertises, so the
  # option checks run against a model that really has the option.
  defp find_descriptor(type) do
    found =
      for provider <- HalC2.Environment.providers(),
          model <- provider["models"] || [],
          descriptor <- get_in(model, ["capabilities", "optionDescriptors"]) || [],
          descriptor["type"] == type or type == :any do
        {provider["instanceId"], model["slug"], descriptor}
      end

    List.first(found) || flunk("no advertised model has a #{type} option")
  end

  defp option_case(context, caller, type, options_for) do
    {instance, model, descriptor} = find_descriptor(type)

    context =
      Map.put(context, :option_case, %{
        instance: instance,
        model: model,
        descriptor: descriptor
      })

    delegate(context, caller, %{
      "target" => %{
        "providerInstanceId" => instance,
        "model" => model,
        "options" => options_for.(descriptor)
      }
    })
  end

  step "the agent in {string} delegates a task with the same option given twice",
       %{args: [caller]} = context do
    option_case(context, caller, :any, fn %{"id" => id} = descriptor ->
      value = if descriptor["type"] == "boolean", do: true, else: hd(descriptor["options"])["id"]
      [%{"id" => id, "value" => value}, %{"id" => id, "value" => value}]
    end)
  end

  step "the agent in {string} delegates a task with an option the model does not have",
       %{args: [caller]} = context do
    option_case(context, caller, :any, fn _descriptor ->
      [%{"id" => "noSuchOption", "value" => "x"}]
    end)
  end

  step "the agent in {string} delegates a task with a true or false option given a word",
       %{args: [caller]} = context do
    option_case(context, caller, "boolean", fn %{"id" => id} ->
      [%{"id" => id, "value" => "yes"}]
    end)
  end

  step "the agent in {string} delegates a task with a choice option given a value outside its choices",
       %{args: [caller]} = context do
    option_case(context, caller, "select", fn %{"id" => id} ->
      [%{"id" => id, "value" => "no-such-choice"}]
    end)
  end

  step ~r/^the message names the model and the provider and says (?<problem>.+)$/,
       %{args: [problem]} = context do
    assert {:error, _code, message} = context.mcp_result
    %{instance: instance, model: model, descriptor: descriptor} = context.option_case
    assert message =~ "Model #{model} on provider #{instance} rejected options:"

    cond do
      problem =~ "more than once" ->
        assert message =~ "Option #{descriptor["id"]} was specified more than once."

      problem =~ "unknown" ->
        assert message =~ "Unknown option noSuchOption; supported options:"
        assert message =~ descriptor["id"]

      problem =~ "boolean" ->
        assert message =~ "Option #{descriptor["id"]} expects a boolean value."

      problem =~ "one of the choices" ->
        assert message =~ "Option #{descriptor["id"]} must be one of:"
    end

    context
  end

  step "the agent in {string} delegated a task with request key {string}",
       %{args: [caller, key]} = context do
    context = delegate(context, caller, %{"mode" => "async", "clientRequestId" => key})
    Map.merge(context, %{request_key: key, first_task_id: context.task_id})
  end

  step "no second subagent thread is started", context do
    assert [_one] = StreamState.list(World.state(context, context.task_parent), "subagent")
    context
  end

  step "it receives the same task id", context do
    assert {:ok, %{"taskId" => task_id}} = context.mcp_result
    assert task_id == context.first_task_id
    context
  end

  step "a delegated task of {string} finished with an answer that fits one read",
       %{args: [parent]} = context do
    context = delegate(context, parent, %{"mode" => "async"})
    complete(context, "Done")
  end

  step "a delegated task of {string} finished", %{args: [parent]} = context do
    context = delegate(context, parent, %{"mode" => "async"})
    complete(context, "Done")
  end

  step "the agent in {string} reads the subagent's thread from the start",
       %{args: [caller]} = context do
    result =
      World.mcp_tool(context, caller, "hal_c2_thread_read", %{
        "threadId" => World.thread_id(context, "subagent")
      })

    assert {:ok, %{"items" => items}} = result
    assert Enum.any?(items, &(&1["text"] =~ "Done"))
    Map.put(context, :mcp_result, result)
  end

  step "the task's delivery is {string} and {string} is not woken for it",
       %{args: [delivery, parent]} = context do
    await_task(context, &(&1["completionDelivery"]["state"] == delivery))

    refute Enum.any?(
             World.runs(context, parent),
             &(&1["status"] in ["queued"] and wake_run?(context, parent, &1))
           )

    context
  end

  # The child says one thing while working and its answer last, then its turn ends.
  step "a delegated task of {string} finished after a progress message",
       %{args: [parent]} = context do
    context = delegate(context, parent, %{"mode" => "async"})
    World.await_runs(context, "subagent", ["running"])
    {_pid, runtime} = World.codex_runtime(context, "subagent")
    at = %{"threadId" => runtime.native_thread_id, "turnId" => runtime.turn.native_turn_id}

    for {id, text} <- [{"msg-progress", "Working on it"}, {"msg-answer", "Done"}] do
      message = %{"type" => "agentMessage", "id" => id, "text" => text}

      World.codex_notify(
        context,
        "subagent",
        "item/started",
        Map.put(at, "item", %{message | "text" => ""})
      )

      World.codex_notify(context, "subagent", "item/completed", Map.put(at, "item", message))
    end

    World.codex_notify(context, "subagent", "turn/completed", %{
      "threadId" => runtime.native_thread_id,
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "completed"}
    })

    await_task(
      context,
      &(&1["status"] == "completed" and &1["completionDelivery"]["state"] == "delivered")
    )

    progress =
      context
      |> World.state("subagent")
      |> StreamState.list("turn-item")
      |> Enum.find(&(&1["type"] == "assistant_message"))

    Map.put(context, :progress_item_id, progress["id"])
  end

  step "the agent in {string} reads just the progress message of the subagent's thread",
       %{args: [caller]} = context do
    result =
      World.mcp_tool(context, caller, "hal_c2_thread_read", %{
        "threadId" => World.thread_id(context, "subagent"),
        "itemId" => context.progress_item_id
      })

    assert {:ok, %{"items" => [%{"text" => "Working on it"}]}} = result
    Map.put(context, :mcp_result, result)
  end

  step "the agent in {string} waits on the subagent's thread", %{args: [caller]} = context do
    result =
      World.mcp_tool(context, caller, "hal_c2_thread_wait", %{
        "threadId" => World.thread_id(context, "subagent"),
        "timeoutMs" => 5_000
      })

    Map.put(context, :mcp_result, result)
  end

  step "the wait reports only the status", context do
    assert {:ok, %{"status" => "completed", "timedOut" => false}} = context.mcp_result
    context
  end

  step "the task's delivery is still pending", context do
    state = task(context)["completionDelivery"]["state"]
    assert state in ["pending", "delivered"]
    # The wake that carries it still waits for the caller.
    assert Enum.any?(World.runs(context, context.task_parent), &(&1["status"] == "queued"))
    context
  end

  step "the agent in {string} delegated a task that is not finished and whose subagent has nothing running or in the background",
       %{args: [caller]} = context do
    context = delegate(context, caller, %{"mode" => "async"})
    context = lost_report(context, "Done")
    assert [%{"status" => "completed"}] = World.runs(context, "subagent")
    assert task(context)["status"] == "running"
    context
  end

  step "the tool reports the task {string}", %{args: [status]} = context do
    assert {:ok, %{"status" => ^status}} = context.mcp_result
    context
  end

  # --- backlog: later wakes and left-behind work --------------------------------------------

  step "the subagent answered {string} and left a command running in the background",
       %{args: [answer]} = context do
    World.await_runs(context, "subagent", ["running"])
    leave_background(context, answer)
  end

  # Codex reports the command's exit, and the MC wakes Codex for it. The command's output
  # holds that turn open (the fake Codex keeps a turn whose text says "wait"), and Codex
  # ends it with `answer`.
  step "the command ends and the subagent's provider wakes it to finish with {string}",
       %{args: [answer]} = context do
    {_pid, runtime} = World.codex_runtime(context, "subagent")

    World.codex_notify(context, "subagent", "item/completed", %{
      "threadId" => runtime.native_thread_id,
      "turnId" => "native-turn-1",
      "item" => %{
        "type" => "commandExecution",
        "id" => "cmd-bg",
        "command" => "npm run dev",
        "status" => "completed",
        "aggregatedOutput" => "wait for it",
        "exitCode" => 0
      }
    })

    World.await_runs(context, "subagent", ["completed", "running"])
    assert task(context)["status"] == "running"
    end_turn(context, answer)
    await_task(context, &(&1["status"] == "completed"))
    context
  end

  # --- a follow-up waits for what its child still awaits (upstream #34958, #36411) -----

  # Its delegate's result wakes it in a turn titled "wait", so that turn holds.
  step "a finished subagent starts another delegate during a follow-up", context do
    context = follow_up(context, "wait for the review notes")

    assert {:ok, %{"taskId" => task_id, "childThreadId" => child}} =
             World.mcp_tool(context, "subagent", "delegate_task", %{
               "task" => "wait for it",
               "title" => "wait here",
               "mode" => "async"
             })

    World.await_row(child, & &1)
    Map.merge(context, %{own_task: task_id, own_child: child})
  end

  step "the subagent ends its turn with an interim answer", context do
    World.await_stream(context.own_child, fn state ->
      Enum.map(StreamState.list(state, "run"), & &1["status"]) == ["running"]
    end)

    end_turn(context, "Interim: my reviewer is still at it.")
    World.await_runs(context, "subagent", ["completed", "completed"])
    World.await_row(World.thread_id(context, "subagent"), &(&1["pendingBackgroundTasks"] != []))
    context
  end

  # The delegate answers, its result wakes the subagent (titled "wait", so that turn
  # holds), and the subagent ends that turn with its final answer.
  step "the follow-up stays open until the subagent processes the delegate's result", context do
    assert task(context)["status"] == "running"
    own = Map.update!(context, :threads, &Map.put(&1, "own", context.own_child))
    World.send_turn(own, "own", "say Found it")
    World.await_state(context, "subagent", &own_settled?(&1, context))
    World.await_runs(context, "subagent", ["completed", "completed", "running"])
    assert task(context)["status"] == "running"
    end_turn(context, "Final: the review found 2 issues.")
    await_task(context, &(&1["status"] == "completed"))
    context
  end

  step "the parent receives only the final answer", context do
    assert task(context)["result"] == "Final: the review found 2 issues."
    [result] = Enum.filter(result_messages(context, "parent"), &(&1["text"] =~ context.task_id))
    assert result["text"] =~ "Final: the review found 2 issues."
    refute Enum.any?(result_messages(context, "parent"), &(&1["text"] =~ "Interim"))
    context
  end

  step "a delegated child starts a background command during a follow-up", context do
    follow_up(context, "wait for the build")
  end

  step "its turn ends while it awaits the command", context do
    follow_up_background(context)
  end

  # The command ends and Codex wakes the child for it; the command's output holds that
  # turn open (it says "wait") until the child ends it with its final answer.
  step "the follow-up stays open through the child's wake and delivers the final answer",
       context do
    assert task(context)["status"] == "running"
    {_pid, runtime} = World.codex_runtime(context, "subagent")

    World.codex_notify(context, "subagent", "item/completed", %{
      "threadId" => runtime.native_thread_id,
      "turnId" => context.follow_up_turn,
      "item" => %{
        "type" => "commandExecution",
        "id" => "cmd-bg",
        "command" => "npm run dev",
        "status" => "completed",
        "aggregatedOutput" => "wait for it",
        "exitCode" => 0
      }
    })

    World.await_runs(context, "subagent", ["completed", "completed", "running"])
    assert task(context)["status"] == "running"
    end_turn(context, "Final: the build passed.")
    await_task(context, &(&1["status"] == "completed"))
    assert task(context)["result"] == "Final: the build passed."
    [result] = Enum.filter(result_messages(context, "parent"), &(&1["text"] =~ context.task_id))
    assert result["text"] =~ "Final: the build passed."
    refute Enum.any?(result_messages(context, "parent"), &(&1["text"] =~ "Interim"))
    context
  end

  step "the child's follow-up turn ended while waiting for a background command", context do
    context |> follow_up("wait for the build") |> follow_up_background()
  end

  step "the parent cancels the follow-up", context do
    result = World.mcp_tool(context, "parent", "task_cancel", %{"taskId" => context.task_id})
    Map.put(context, :mcp_result, result)
  end

  step "the command stops and the follow-up reports cancellation", context do
    assert {:ok, %{"taskId" => id, "status" => "cancelled"}} = context.mcp_result
    assert id == context.task_id
    World.await_row(World.thread_id(context, "subagent"), &(&1["runningBackgroundTasks"] == []))
    assert {:ok, %{"status" => "cancelled"}} = status(context)
    assert task(context)["completionDelivery"]["state"] == "disposed"
    context
  end

  # "parent" delegated a task its subagent finished, read its result, then sends that
  # subagent `message` from its turn: a task of its own, which the context then tracks.
  defp follow_up(context, message) do
    context = context |> delegate("parent", %{"mode" => "async"}) |> complete("First pass done.")
    assert {:ok, %{"status" => "completed"}} = status(context)
    World.await_runs(context, "subagent", ["completed"])

    assert {:ok, %{"taskId" => follow_up}} =
             World.mcp_tool(context, "parent", "hal_c2_thread_send", %{
               "threadId" => World.thread_id(context, "subagent"),
               "message" => message
             })

    refute follow_up == context.task_id
    World.await_runs(context, "subagent", ["completed", "running"])
    Map.merge(context, %{task_id: follow_up, first_task: context.task_id})
  end

  # The follow-up's turn ends with an interim answer while the command it started runs on.
  defp follow_up_background(context) do
    {_pid, runtime} = World.codex_runtime(context, "subagent")
    context = Map.put(context, :follow_up_turn, runtime.turn.native_turn_id)
    context = leave_background(context, "Interim: the build is running.")
    World.await_runs(context, "subagent", ["completed", "completed"])
    assert task(context)["status"] == "running"
    context
  end

  # --- a follow-up is a task of its own (upstream #17696, #32504, #33446) ------------

  step "{string} delegated {string}, which finished with the answer {string}",
       %{args: [parent, name, answer]} = context do
    context = context |> named_tasks(parent, [name]) |> complete(answer)
    World.await_runs(context, name, ["completed"])
    context
  end

  step "{string} sends the subagent {string} in the same child thread",
       %{args: [parent, text]} = context do
    assert {:ok, %{"taskId" => follow_up} = sent} =
             World.mcp_tool(context, parent, "hal_c2_thread_send", %{
               "threadId" => World.thread_id(context, "subagent"),
               "message" => text
             })

    Map.merge(context, %{task_id: follow_up, first_task: context.task_id, sent: sent})
  end

  step "a new task tracks the follow-up in that thread", context do
    refute context.task_id == context.first_task
    child = World.thread_id(context, "subagent")

    assert %{"childThreadId" => ^child, "prompt" => "Fix them", "origin" => "app_owned"} =
             task(context)

    context
  end

  step "{string} still finishes with {string}", %{args: [name, answer]} = context do
    assert %{"status" => "completed", "result" => ^answer} = named_task(context, name)
    context
  end

  # Its answer is the fake Codex's to a message it has no part for. The status is read last:
  # reading it first would take the result instead of waiting for it.
  step "the follow-up's status, result and completion reach {string} on their own",
       %{args: [parent]} = context do
    await_task(context, &(&1["status"] == "completed"))
    own = context.sent["runId"]
    answer = task(context)["result"]
    refute answer in [nil, "", named_task(context, "task-1")["result"]]

    for {id, said} <- [{context.first_task, "Found 3 bugs"}, {context.task_id, answer}] do
      await_delivered(context, parent, id)
      assert [message] = delivered(context, parent, id)
      assert message["text"] =~ said
    end

    assert {:ok, %{"status" => "completed", "summary" => ^answer, "childRunId" => ^own}} =
             status(context)

    context
  end

  # The messages that bring `parent` the result of the task `task_id`: exactly one is due.
  defp delivered(context, parent, task_id),
    do: Enum.filter(result_messages(context, parent), &(&1["text"] =~ ~s(taskId="#{task_id}")))

  defp await_delivered(context, parent, task_id) do
    World.await_state(context, parent, fn state ->
      Enum.any?(StreamState.list(state, "message"), &(&1["text"] =~ ~s(taskId="#{task_id}")))
    end)
  end

  step "a finished subagent's thread ran {string} and then the follow-up {string}",
       %{args: [first, second]} = context do
    context = context |> follow_up("wait for it") |> end_turn("Fixed all 3.")
    await_task(context, &(&1["status"] == "completed"))

    Map.merge(context, %{
      named_tasks: %{first => context.first_task, second => context.task_id}
    })
  end

  step "{string} asks for the status and result of {string}",
       %{args: [parent, name]} = context do
    Map.put(
      context,
      :mcp_result,
      World.mcp_tool(context, parent, "task_status", %{"taskId" => context.named_tasks[name]})
    )
  end

  step "it gets {string}'s run, not the later one", %{args: [name]} = context do
    [first, later] = World.runs(context, "subagent")
    id = context.named_tasks[name]
    own = first["id"]

    assert {:ok,
            %{
              "taskId" => ^id,
              "childRunId" => ^own,
              "status" => "completed",
              "summary" => "First pass done."
            }} = context.mcp_result

    refute own == later["id"]
    context
  end

  # A third task, its turn cut off by the restart and continued in a run of its own.
  step "a follow-up continued after a restart stays the task it was", context do
    override = %{"continueThreadsAfterServerUpdate" => true}
    project = World.project(context, "demo").id

    context =
      World.update_settings(context, %{"projectSettingsOverrides" => %{project => override}})

    earlier = for {name, _} <- context.named_tasks, do: named_task(context, name)

    assert {:ok, %{"taskId" => third, "runId" => own}} =
             World.mcp_tool(context, "parent", "hal_c2_thread_send", %{
               "threadId" => World.thread_id(context, "subagent"),
               "message" => "wait for the changelog"
             })

    World.await_runs(context, "subagent", ["completed", "completed", "running"])
    context = %{context | task_id: third, mc: Mc.restart(context.mc), clients: %{}}
    await_task(context, &(&1["status"] == "completed"))

    assert [_, _, %{"id" => ^own, "status" => "interrupted"}, %{"status" => "completed"} = last] =
             World.runs(context, "subagent")

    assert task(context)["result"] == run_answer(context, "subagent", last["id"])
    await_delivered(context, "parent", third)
    assert [_] = delivered(context, "parent", third)

    assert {:ok, %{"taskId" => ^third, "childRunId" => ^own, "status" => "completed"}} =
             status(context)

    now = World.state(context, "parent") |> StreamState.get("subagent")
    for task <- earlier, do: assert(now[task["id"]] == task)
    context
  end

  # What the agent said last in the run `run_id` of `thread`.
  defp run_answer(context, thread, run_id) do
    context
    |> messages(thread)
    |> Enum.filter(&(&1["role"] == "assistant" and &1["runId"] == run_id))
    |> List.last(%{})
    |> Map.get("text")
  end

  # The caller read the result, which cancelled the wake queued for it, and its turn is
  # over: only the follow-up's result wakes it again.
  step "{string} delegated the task {string} and it finished",
       %{args: [parent, name]} = context do
    context = context |> named_tasks(parent, [name]) |> complete("First pass done.")
    World.await_runs(context, name, ["completed"])
    assert {:ok, %{"status" => "completed"}} = status(context)
    World.send_turn(context, parent, "say Over to you")
    World.await_runs(context, parent, ["completed", "cancelled"])
    context
  end

  # `mix hal_c2.thread send` from the project's folder, with no thread's sign-in.
  step "a message is sent to the subagent of {string} from a shell that is not a thread",
       %{args: [name]} = context do
    context = World.providers(context)
    {:ok, _} = Application.ensure_all_started(:inets)
    argv = ["send", World.thread_id(context, name), "say Fixed all 3"]
    root = World.project(context, "demo").root
    assert {:ok, _lines, 0} = HalC2.ThreadCommand.run(argv, root, fn _ -> :ok end)
    context
  end

  step "a new task in {string} tracks the follow-up", %{args: [parent]} = context do
    child = World.thread_id(context, "subagent")

    assert [%{"id" => id, "childThreadId" => ^child, "prompt" => "say Fixed all 3"}] =
             context
             |> World.state(parent)
             |> StreamState.list("subagent")
             |> Enum.reject(&(&1["id"] == context.task_id))

    Map.merge(context, %{task_id: id, first_task: context.task_id})
  end

  step "{string} is woken with its result when it finishes", %{args: [parent]} = context do
    await_task(context, &(&1["status"] == "completed"))
    assert task(context)["result"] == "Fixed all 3"
    await_delivered(context, parent, context.task_id)
    assert [message] = delivered(context, parent, context.task_id)
    assert message["text"] =~ "Fixed all 3"
    assert [_, _, wake] = World.runs(context, parent)
    assert wake["userMessageId"] == message["id"]
    context
  end

  step "{string} sent a follow-up to the finished subagent of task {string}",
       %{args: ["parent", name]} = context do
    context = follow_up(context, "wait for it")
    put_in(context, [Access.key(:named_tasks, %{}), name], context.first_task)
  end

  step "the subagent queued a continuation on its own thread and ended its turn with {string}",
       %{args: [answer]} = context do
    assert {:ok, %{"status" => "queued"}} =
             World.mcp_tool(context, "subagent", "hal_c2_thread_send", %{
               "threadId" => World.thread_id(context, "subagent"),
               "message" => "wait, then finish",
               "mode" => "queue"
             })

    context = end_turn(context, answer)
    World.await_runs(context, "subagent", ["completed", "completed", "running"])
    context
  end

  step "the continuation finishes with {string}", %{args: [answer]} = context do
    assert task(context)["status"] == "running"
    assert result_messages(context, "parent") |> Enum.all?(&(not (&1["text"] =~ context.task_id)))
    context = end_turn(context, answer)
    await_task(context, &(&1["status"] == "completed"))
    context
  end

  step "the follow-up task's result is {string}", %{args: [answer]} = context do
    assert task(context)["result"] == answer
    await_delivered(context, "parent", context.task_id)
    assert [message] = delivered(context, "parent", context.task_id)
    assert message["text"] =~ answer
    refute message["text"] =~ "HANDOFF"
    context
  end

  # --- a follow-up behind another turn of its subagent (upstream #21487) ----------------

  # The user's message has the finished subagent at work, so the follow-up's run waits
  # behind it.
  step "the agent in {string} delegated a task whose run is queued behind the subagent's turn",
       %{args: [parent]} = context do
    context = queued_follow_up(context, parent)

    # `the run starts` ends the turn before it.
    Map.put(context, :start_run, fn context ->
      context = end_turn(context, "Looked around.")
      World.await_runs(context, "subagent", ["completed", "completed", "running"])
      context
    end)
  end

  step ~r/^the status says the task is (?<state>queued|working)$/,
       %{args: [state]} = context do
    reported = %{"queued" => "queued", "working" => "running"}[state]
    own = context.sent["runId"]
    assert {:ok, %{"status" => ^reported, "childRunId" => ^own}} = status(context)
    assert task(context)["status"] == "running"
    context
  end

  # The user stops the subagent's turn, which holds what is queued behind it.
  step "the agent in {string} delegated a task whose run waits in a queue held for the user",
       %{args: [parent]} = context do
    context = queued_follow_up(context, parent)
    queue(context, "And check the docs")

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, "subagent")
      })

    World.await_state(context, "subagent", fn state ->
      runs = state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

      match?(
        [
          %{"status" => "completed"},
          %{"status" => "interrupted"},
          %{"status" => "queued", "queueHeld" => true},
          %{"status" => "queued", "queueHeld" => true}
        ],
        runs
      )
    end)

    context
  end

  step "another message waits in the same queue", context do
    own = context.sent["runId"]
    assert [_, _, %{"id" => ^own}, %{"id" => other}] = World.runs(context, "subagent")
    Map.put(context, :other_run, other)
  end

  step "the task's run is removed from the queue", context do
    assert {:ok, %{"status" => "cancelled"}} = context.mcp_result
    assert %{"status" => "cancelled"} = child_run(context, context.sent["runId"])
    assert task(context)["status"] == "cancelled"
    context
  end

  step "the other message stays queued", context do
    assert %{"status" => "queued", "queueHeld" => true} = child_run(context, context.other_run)
    context
  end

  defp child_run(context, id),
    do: Enum.find(World.runs(context, "subagent"), &(&1["id"] == id))

  # "parent" delegated a task its subagent finished; the user then sent the subagent a
  # message it works on, and the agent queued a follow-up behind that.
  defp queued_follow_up(context, parent) do
    context = context |> delegate(parent, %{"mode" => "async"}) |> complete("First pass done.")
    assert {:ok, %{"status" => "completed"}} = status(context)
    World.await_runs(context, "subagent", ["completed"])
    World.send_turn(context, "subagent", "wait, and look around")
    World.await_runs(context, "subagent", ["completed", "running"])

    assert {:ok, %{"taskId" => id, "status" => "queued"} = sent} =
             World.mcp_tool(context, parent, "hal_c2_thread_send", %{
               "threadId" => World.thread_id(context, "subagent"),
               "message" => "wait, then fix them",
               "mode" => "queue"
             })

    Map.merge(context, %{task_id: id, first_task: context.task_id, sent: sent})
  end

  # --- a child's work stays in its own thread (upstream #36473) ---------------------------

  step "a parent thread delegates work to a child task thread", context do
    context = context |> delegate("parent", %{"mode" => "async"}) |> end_caller_turn("parent")
    Map.put(context, :parent_items, items(context, "parent"))
  end

  step "the child task thread emits tool calls and messages", context do
    {_pid, runtime} = World.codex_runtime(context, "subagent")
    at = %{"threadId" => runtime.native_thread_id, "turnId" => runtime.turn.native_turn_id}
    command = %{"type" => "commandExecution", "id" => "cmd-child", "command" => "ls"}

    for {method, item} <- [
          {"item/started", Map.put(command, "status", "inProgress")},
          {"item/completed",
           Map.merge(command, %{
             "status" => "completed",
             "aggregatedOutput" => "README.md",
             "exitCode" => 0
           })},
          {"item/started", %{"type" => "agentMessage", "id" => "msg-child", "text" => ""}},
          {"item/completed",
           %{"type" => "agentMessage", "id" => "msg-child", "text" => "Found a README."}}
        ] do
      World.codex_notify(context, "subagent", method, Map.put(at, "item", item))
    end

    context = complete(context, "Child done")

    World.await_state(context, "parent", fn state ->
      Enum.any?(StreamState.list(state, "turn-item"), &(&1["type"] == "notification"))
    end)

    context
  end

  # The parent has gained nothing but the notification of the child's result.
  step "those child thread items stay on the child thread and are not duplicated onto the parent run",
       context do
    child = items(context, "subagent")
    assert Enum.any?(child, &(&1["type"] == "command_execution"))
    assert Enum.any?(child, &(&1["text"] == "Found a README."))

    parent = items(context, "parent")
    known = MapSet.new(context.parent_items, & &1["id"])
    own = "turn-item:subagent:#{context.task_id}"
    assert [%{"type" => "notification"}] = Enum.reject(parent, &(&1["id"] in known))
    assert [%{"id" => ^own}] = Enum.filter(parent, &(&1["type"] == "subagent"))
    ids = MapSet.new(parent, & &1["id"])
    refute Enum.any?(child, &(&1["id"] in ids))
    context
  end

  defp items(context, thread), do: StreamState.list(World.state(context, thread), "turn-item")

  # --- a child is a Codex subagent (upstream #36525) ----------------------------------------

  step "a thread delegates a task to a Codex provider", context do
    Map.put(context, :delegate_input, %{"target" => %{"providerInstanceId" => "codex"}})
  end

  step "the MC launches the child session", context do
    delegate(context, "parent", %{"mode" => "async"})
  end

  # The caller's own session, started first, says nothing of the kind.
  step "the Codex session is started with its thread source marked as a subagent", context do
    World.await_runs(context, "subagent", ["running"])

    assert [caller, %{"threadSource" => "subagent"}] =
             World.codex_requests(context, "thread/start")

    refute Map.has_key?(caller, "threadSource")
    context
  end

  step "the subagent answered {string} while a command it started was running in the background",
       %{args: [answer]} = context do
    World.await_runs(context, "subagent", ["running"])
    context = leave_background(context, answer)
    Map.put(context, :left_behind, :command)
  end

  # Its own task's wake holds its turn open (titled "wait"), so that turn ends when the
  # test ends it.
  step "the subagent answered {string} while a task it delegated itself was still running",
       %{args: [answer]} = context do
    context = delegate_own(context, %{"task" => "wait for it", "title" => "wait here"})

    World.await_stream(context.own_child, fn state ->
      Enum.map(StreamState.list(state, "run"), & &1["status"]) == ["running"]
    end)

    end_turn(context, answer)
    World.await_row(World.thread_id(context, "subagent"), &(&1["pendingBackgroundTasks"] != []))
    assert task(context)["status"] == "running"
    Map.put(context, :left_behind, :task)
  end

  # Codex's own subagent (`spawnAgent`) carries on in its own thread after the turn.
  step "the subagent answered {string} while a subagent Codex spawned for it was still running",
       %{args: [answer]} = context do
    World.await_runs(context, "subagent", ["running"])
    {_pid, runtime} = World.codex_runtime(context, "subagent")
    at = %{"threadId" => runtime.native_thread_id, "turnId" => runtime.turn.native_turn_id}

    World.codex_notify(
      context,
      "subagent",
      "item/started",
      Map.put(at, "item", %{
        "type" => "collabAgentToolCall",
        "id" => "collab-1",
        "tool" => "spawnAgent",
        "prompt" => "List the modules in lib",
        "senderThreadId" => runtime.native_thread_id,
        "receiverThreadIds" => ["native-child-1"],
        "status" => "completed",
        "agentsStates" => %{"native-child-1" => %{"status" => "running"}}
      })
    )

    end_turn(context, answer)
    World.await_runs(context, "subagent", ["completed"])
    World.await_row(World.thread_id(context, "subagent"), &(&1["runningBackgroundTasks"] != []))
    assert task(context)["status"] == "running"
    Map.put(context, :left_behind, :native)
  end

  # The work ends, and the subagent's turn about it ends without a word, so its answer
  # stays the task's result. Codex's own subagent ends in its own thread, which wakes no
  # turn of the subagent's.
  step "that work settles", context do
    if context.left_behind == :native, do: end_native(context), else: settle_left_behind(context)
  end

  defp settle_left_behind(context) do
    case context.left_behind do
      :command ->
        {_pid, runtime} = World.codex_runtime(context, "subagent")

        World.codex_notify(context, "subagent", "item/completed", %{
          "threadId" => runtime.native_thread_id,
          "turnId" => "native-turn-1",
          "item" => %{
            "type" => "commandExecution",
            "id" => "cmd-bg",
            "command" => "npm run dev",
            "status" => "completed",
            "aggregatedOutput" => "wait for it",
            "exitCode" => 0
          }
        })

      :task ->
        own = Map.update!(context, :threads, &Map.put(&1, "own", context.own_child))
        World.send_turn(own, "own", "say Found it")
    end

    World.await_runs(context, "subagent", ["completed", "running"])
    assert task(context)["status"] == "running"
    {_pid, runtime} = World.codex_runtime(context, "subagent")

    World.codex_notify(context, "subagent", "turn/completed", %{
      "threadId" => runtime.native_thread_id,
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "completed"}
    })

    context
  end

  step "the task finishes with {string}", %{args: [answer]} = context do
    await_task(context, &(&1["status"] == "completed"))
    assert task(context)["result"] == answer
    Map.put(context, :answer, answer)
  end

  step "{string} is woken once with that result", %{args: [parent]} = context do
    await_result_message(context, parent)
    assert [message] = result_messages(context, parent)
    assert message["text"] =~ "\n#{context.answer}\n"
    context
  end

  # The subagent opened the pull request and linked it to its own thread, as its
  # instructions say; the MC has synced its head and checks (still running).
  step "the subagent of {string} opened pull request {int} and its checks are still running",
       %{args: [caller, number]} = context do
    context = delegate(context, caller, %{"mode" => "async"})
    World.await_runs(context, "subagent", ["running"])
    child = World.thread_id(context, "subagent")
    key = %{"host" => "github.com", "repository" => "acme/app", "number" => number}

    {:ok, _} =
      HalC2.Orchestration.dispatch(
        Map.merge(key, %{
          "type" => "thread.pull-request.link",
          "commandId" => "command:link-pr:#{HalC2.Environment.uuid4()}",
          "threadId" => child,
          "url" => "https://github.com/acme/app/pull/#{number}",
          "source" => "agent"
        })
      )

    {:ok, _} =
      HalC2.Orchestration.dispatch(
        Map.merge(key, %{
          "type" => "thread.pull-request-link.sync",
          "commandId" => "command:sync-pr:#{HalC2.Environment.uuid4()}",
          "threadId" => child,
          "snapshot" => %{
            "state" => "open",
            "title" => "PR",
            "headSha" => "abc4242",
            "checksState" => "pending",
            "syncedAt" => World.iso_from_now(0)
          },
          "stack" => nil
        })
      )

    context
  end

  step "the subagent finishes its task", context do
    end_turn(context, "Done")
    await_task(context, &(&1["status"] == "completed"))
    context
  end

  step "the result delivered to {string} names pull request {int}, its head commit and that its checks are pending",
       %{args: [parent, number]} = context do
    await_result_message(context, parent)
    assert [message] = result_messages(context, parent)
    assert message["text"] =~ "acme/app##{number}"
    assert message["text"] =~ "abc4242"
    assert message["text"] =~ "checks pending"
    context
  end

  # --- backlog: deliveries and the caller's settled run -------------------------------------

  # The caller's turn settles, and its delivery is answered with the run read before.
  step ~r/^the caller's run (?<settled>failed in the provider|completed its checkpoint) just before the caller (?<command>acknowledges|disposes|accepts) the delivery$/,
       %{args: [settled, command]} = context do
    parent = context.task_parent
    [seen | _] = World.runs(context, parent)

    case settled do
      "failed in the provider" ->
        {_pid, runtime} = World.codex_runtime(context, parent)

        World.codex_notify(context, parent, "turn/completed", %{
          "threadId" => runtime.native_thread_id,
          "turn" => %{
            "id" => runtime.turn.native_turn_id,
            "status" => "failed",
            "error" => %{"message" => "the turn failed"}
          }
        })

      "completed its checkpoint" ->
        World.send_turn(context, parent, "say Carrying on")
    end

    ended = if settled == "failed in the provider", do: "failed", else: "completed"

    World.await_state(context, parent, fn state ->
      run = StreamState.get(state, "run")[seen["id"]]
      run["status"] == ended and (ended == "failed" or run["checkpointId"] != nil)
    end)

    command =
      case command do
        "acknowledges" ->
          delivery_command(context, "acknowledge", seen["id"])

        "disposes" ->
          delivery_command(context, "dispose")

        "accepts" ->
          %{
            "type" => "notification.delivery.accept",
            "threadId" => World.thread_id(context, parent),
            "messageId" => context.result_message["id"]
          }
      end

    {reply, context} = World.dispatch(context, command)
    assert {:ok, _} = reply
    Map.put(context, :seen_run, seen["id"])
  end

  step "the run stays {word}", %{args: [ended]} = context do
    run = StreamState.get(World.state(context, context.task_parent), "run")[context.seen_run]
    assert run["status"] == ended
    if ended == "completed", do: assert(run["checkpointId"] != nil)
    context
  end

  # The wake for the result runs next, unless answering the delivery cancelled it; then a
  # message of the user's does. Without a result seen, a message of the user's runs.
  step "the next run of {string} can start", %{args: [parent]} = context do
    if context[:seen_run], do: next_run(context, parent), else: runs_again(context, parent)
  end

  defp next_run(context, parent) do
    later = fn ->
      Enum.filter(World.runs(context, parent), &(&1["id"] != context.seen_run))
    end

    unless Enum.any?(later.(), &(&1["status"] in ["queued", "running", "completed"])),
      do: World.send_turn(context, parent, "say Next")

    World.await_state(context, parent, fn state ->
      Enum.any?(
        StreamState.list(state, "run"),
        &(&1["id"] != context.seen_run and &1["status"] in ["running", "completed"])
      )
    end)

    run = StreamState.get(World.state(context, parent), "run")[context.seen_run]
    assert run["status"] in ["failed", "completed"]
    context
  end

  # The caller's checkpoint is held while the wake policy is changed, so whatever
  # the command plans is planned from a run that has not settled yet; releasing
  # the checkpoint then settles it, and the change must not put it back to
  # running (upstream #25662 planned from such a stale read). The task must not
  # wake its caller always already: a wait the message below steers gives up and
  # switches its task to always, so the scenario's task is one that is not waited on.
  step "the run of {string} completed its checkpoint just before the wake policy is changed to always",
       %{args: [parent]} = context do
    parent_id = World.thread_id(context, parent)

    Application.put_env(
      :hal_c2,
      :effects_hook,
      {__MODULE__, :hold_checkpoint, [self(), parent_id]}
    )

    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :effects_hook) end)
    [seen | _] = World.runs(context, parent)
    World.send_turn(context, parent, "say Carrying on")
    assert_receive {:checkpoint_held, effect, holder}, 5_000

    {reply, context} = World.dispatch(context, wake_command(context, "always"))
    assert {:ok, _} = reply

    Application.delete_env(:hal_c2, :effects_hook)
    send(holder, {:release_checkpoint, effect})

    World.await_state(context, parent, fn state ->
      run = StreamState.get(state, "run")[seen["id"]]
      run["status"] == "completed" and run["checkpointId"] != nil
    end)

    Map.put(context, :seen_run, seen["id"])
  end

  # The task "one" ends while the caller still works, so its wake waits in the queue;
  # a message of the user's waits behind it, queued on the model the thread has now.
  step "the completion of {string} is queued for {string} while it works on {string}",
       %{args: [name, parent, model]} = context do
    assert World.thread(context, parent)["modelSelection"]["model"] == model

    context =
      delegate(context, parent, %{"mode" => "async", "title" => "where are we with #{name}"})

    context =
      context
      |> put_in([:threads, name], context.threads["subagent"])
      |> put_in([Access.key(:named_tasks, %{}), name], context.task_id)

    World.send_turn(context, parent, "say user later", %{
      "dispatchMode" => %{"type" => "queue_after_active"}
    })

    context = complete_named(context, name)

    World.await_state(context, parent, fn state ->
      messages = StreamState.get(state, "message")

      Enum.any?(StreamState.list(state, "run"), fn run ->
        run["status"] == "queued" and
          get_in(messages, [run["userMessageId"], "delegatedCompletion"]) != nil
      end)
    end)

    context
  end

  step "the user switches {string} to {string} before the completion is delivered",
       %{args: [parent, model]} = context do
    assert {:ok, _} =
             HalC2.Orchestration.dispatch(%{
               "type" => "thread.model-selection.set",
               "threadId" => World.thread_id(context, parent),
               "modelSelection" => %{"instanceId" => "codex", "model" => model}
             })

    context
  end

  # The caller's turn ends, and the queued wake runs next.
  step "the wake for {string} runs on {string}", %{args: [name, model]} = context do
    parent = context.task_parent
    World.send_turn(context, parent, "say wrapping up")

    state =
      World.await_state(context, parent, fn state ->
        messages = StreamState.get(state, "message")

        Enum.any?(StreamState.list(state, "run"), fn run ->
          run["status"] == "completed" and
            context.named_tasks[name] in (get_in(messages, [
                                            run["userMessageId"],
                                            "delegatedCompletion",
                                            "taskIds"
                                          ]) || [])
        end)
      end)

    messages = StreamState.get(state, "message")

    wake =
      Enum.find(StreamState.list(state, "run"), fn run ->
        context.named_tasks[name] in (get_in(messages, [
                                        run["userMessageId"],
                                        "delegatedCompletion",
                                        "taskIds"
                                      ]) || [])
      end)

    assert wake["modelSelection"]["model"] == model
    context
  end

  step "the thread {string} stays on {string}", %{args: [parent, model]} = context do
    assert World.thread(context, parent)["modelSelection"]["model"] == model
    context
  end

  # Queued on the old model before the switch: its pick gives way to the later one
  # (`HalC2.Orchestration.Selection`), unlike upstream #22579.
  step "a message the user queued before the switch runs on {string} too",
       %{args: [model]} = context do
    parent = context.task_parent

    state =
      World.await_state(context, parent, fn state ->
        messages = StreamState.get(state, "message")

        Enum.any?(StreamState.list(state, "run"), fn run ->
          run["status"] == "completed" and
            get_in(messages, [run["userMessageId"], "text"]) == "say user later"
        end)
      end)

    messages = StreamState.get(state, "message")

    run =
      Enum.find(StreamState.list(state, "run"), fn run ->
        get_in(messages, [run["userMessageId"], "text"]) == "say user later"
      end)

    assert run["modelSelection"]["model"] == model
    assert World.thread(context, parent)["modelSelection"]["model"] == model
    context
  end

  # The caller's turn has ended in its provider, and its checkpoint is held while it is
  # being taken.
  step "the run of {string} is finishing and taking its checkpoint",
       %{args: [parent]} = context do
    context = delegate(context, parent, %{"mode" => "async"})
    World.await_runs(context, "subagent", ["running"])
    parent_id = World.thread_id(context, parent)

    Application.put_env(
      :hal_c2,
      :effects_hook,
      {__MODULE__, :hold_checkpoint, [self(), parent_id]}
    )

    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :effects_hook) end)
    [seen | _] = World.runs(context, parent)
    World.send_turn(context, parent, "say Carrying on")
    assert_receive {:checkpoint_held, effect, holder}, 5_000
    assert World.runs(context, parent) |> hd() |> Map.fetch!("status") == "running"
    Map.merge(context, %{held_checkpoint: {effect, holder}, seen_run: seen["id"]})
  end

  step "the subagent of {string} finishes at that moment", %{args: [_parent]} = context do
    complete(context, "Done")
    {effect, holder} = context.held_checkpoint
    Application.delete_env(:hal_c2, :effects_hook)
    send(holder, {:release_checkpoint, effect})
    context
  end

  step "the run of {string} stays completed with its checkpoint", %{args: [parent]} = context do
    World.await_state(context, parent, fn state ->
      run = StreamState.get(state, "run")[context.seen_run]
      run["status"] == "completed" and run["checkpointId"] != nil
    end)

    context
  end

  step "the subagent's result is delivered to {string}", %{args: [parent]} = context do
    message = await_result_message(context, parent)
    assert message["text"] =~ "\nDone\n"

    World.await_state(context, parent, fn state ->
      Enum.any?(
        StreamState.list(state, "run"),
        &(&1["userMessageId"] == message["id"] and &1["status"] in ["running", "completed"])
      )
    end)

    run = StreamState.get(World.state(context, parent), "run")[context.seen_run]
    assert run["status"] == "completed" and run["checkpointId"] != nil
    context
  end

  # The `:effects_hook` of the step above: holds the caller's checkpoint capture.
  def hold_checkpoint(
        test,
        thread_id,
        :execute,
        %{"type" => "checkpoint.capture", "threadId" => thread_id, "id" => id}
      ) do
    send(test, {:checkpoint_held, id, self()})

    receive do
      {:release_checkpoint, ^id} -> :ok
    end
  end

  def hold_checkpoint(_test, _thread_id, _stage, _record), do: :ok

  # --- backlog: the hint to end the turn ----------------------------------------------------

  # Each is delegated with a request key, so waiting on it again is the same call.
  step "the agent in {string} delegated a task that is still running",
       %{args: [caller]} = context do
    context = delegate(context, caller, %{"mode" => "async", "clientRequestId" => "hinted"})
    World.await_runs(context, "subagent", ["running"])
    context
  end

  step "the agent in {string} delegated a task that is finished", %{args: [caller]} = context do
    context =
      delegate(context, caller, %{
        "mode" => "async",
        "task" => "say Done",
        "clientRequestId" => "hinted"
      })

    await_task(context, &(&1["status"] == "completed"))
    context
  end

  step "the agent in {string} delegated a task that is blocked on a question for the user",
       %{args: [caller]} = context do
    context = delegate(context, caller, %{"mode" => "async", "clientRequestId" => "hinted"})
    child_question(context)
  end

  step "the agent in {string} delegated a task that is blocked on an approval",
       %{args: [caller]} = context do
    context = delegate(context, caller, %{"mode" => "async", "clientRequestId" => "hinted"})
    child_approval(context)
  end

  step "the agent in {string} asks for the status of the task", %{args: [caller]} = context do
    result = World.mcp_tool(context, caller, "task_status", %{"taskId" => context.task_id})
    Map.put(context, :mcp_result, result)
  end

  step "the agent in {string} waits 1 second on the task", %{args: [caller]} = context do
    result =
      World.mcp_tool(context, caller, "delegate_task", %{
        "task" => context.task,
        "mode" => "wait",
        "timeoutMs" => 1_000,
        "clientRequestId" => "hinted"
      })

    Map.put(context, :mcp_result, result)
  end

  step "the agent in {string} waits on {string}'s run of the task",
       %{args: [caller, _parent]} = context do
    result =
      World.mcp_tool(context, caller, "hal_c2_thread_wait", %{
        "threadId" => World.thread_id(context, "subagent"),
        "timeoutMs" => 1
      })

    Map.put(context, :mcp_result, result)
  end

  step "the result says that the completion wakes {string}, so it should end its turn and not poll",
       %{args: [_parent]} = context do
    assert {:ok, %{"next" => next}} = context.mcp_result
    assert next =~ "Completion wakes this thread, so end your turn"
    assert next =~ "Do not wait on it or poll it"
    context
  end

  # Upstream #34924: the agent that started an async delegate has other work of its own.
  step "an agent has other work after starting an asynchronous delegate", context do
    context = delegate(context, "parent", %{"mode" => "async", "clientRequestId" => "free"})
    World.await_runs(context, "subagent", ["running"])
    Map.put(context, :delegated, context.mcp_result)
  end

  # What it hears of the task while it works: delegate_task's own answer and task_status.
  step "the agent receives a still-running task result", context do
    Map.put(context, :results, [context.delegated, status(context)])
  end

  step "the guidance says to continue that work without waiting or polling and end the turn when done",
       context do
    for result <- context.results do
      assert {:ok, %{"status" => status, "next" => next}} = result
      assert status in ~w(starting running)
      assert next =~ "carry on with work that does not need its result"
      assert next =~ "Do not wait on it or poll it"
      assert next =~ "end your turn once your other work is done"
    end

    context
  end

  step "the result does not say that the completion wakes {string}, so it should end its turn and not poll",
       %{args: [_parent]} = context do
    assert {:ok, result} = context.mcp_result
    refute Map.has_key?(result, "next")
    context
  end

  step "the subagent's run stops on an approval", context do
    child_approval(context)
  end

  step "the wait returns the task as working with the approval's request, kind and run",
       context do
    result = Task.await(context.wait)
    [%{"id" => run_id}] = World.runs(context, "subagent")

    assert {:ok,
            %{
              "status" => "running",
              "workState" => "working",
              "pendingRequest" => %{"requestId" => request, "kind" => kind, "runId" => ^run_id}
            } = status} = result

    assert request == context.child_request
    assert is_binary(kind) and kind != "user_input"
    refute status["waitTimedOut"]
    Map.put(context, :wait_result, result)
  end

  step "the subagent keeps running once the approval is answered", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "commandId" => "command:respond:#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, "subagent"),
        "requestId" => context.child_request,
        "decision" => "accept"
      })

    World.await_state(context, "subagent", fn state ->
      get_in(StreamState.get(state, "runtime-request"), [context.child_request, "status"]) ==
        "resolved"
    end)

    assert [%{"status" => "running"}] = World.runs(context, "subagent")
    assert task(context)["status"] == "running"
    context
  end

  step "the task's later result still wakes {string}", %{args: [parent]} = context do
    complete(context, "Done")
    assert await_result_message(context, parent)["text"] =~ "Done"
    context
  end

  step "the subagent asks the user a question and stops until it is answered", context do
    child_question(context)
  end

  step "the wait returns the task as working with a pending question, not timed out",
       context do
    assert {:ok,
            %{
              "status" => "running",
              "pendingRequest" => %{"requestId" => request, "kind" => "user_input"}
            } = result} = Task.await(context.wait)

    assert request == context.child_request
    refute result["waitTimedOut"]
    Map.put(context, :wait_result, result)
  end

  step "the result tells the agent how to read and answer the question on the subagent's thread",
       context do
    %{"pendingRequest" => %{"next" => next}} = context.wait_result
    assert next =~ "hal_c2_pending_request_read"
    assert next =~ "hal_c2_pending_request_respond"
    assert next =~ World.thread_id(context, "subagent")
    assert next =~ context.child_request
    context
  end

  # A fresh wait on a fresh task: its subagent asks without stopping (Codex's async
  # question), and the wait still ends only with the task's answer.
  step "a question the subagent asks while it keeps working does not end the wait",
       context do
    context =
      context |> delegate(context.task_parent, %{"mode" => "wait"}) |> child_async_question()

    World.send_turn(context, "subagent", "say Done again")

    assert {:ok, %{"status" => "completed", "summary" => "Done again"} = result} =
             Task.await(context.wait)

    refute result["pendingRequest"]
    context
  end

  step "the agent in {string} delegated a task whose subagent asked a question and kept working",
       %{args: [caller]} = context do
    context |> delegate(caller, %{"mode" => "async"}) |> child_async_question()
  end

  step ~r/^the task ends (?<ending>cancelled|interrupted|completed|failed)$/,
       %{args: [ending]} = context do
    case ending do
      "cancelled" ->
        assert {:ok, _} =
                 World.mcp_tool(context, "parent", "task_cancel", %{"taskId" => context.task_id})

      "interrupted" ->
        assert {:ok, _} =
                 HalC2.Orchestration.dispatch(%{
                   "type" => "run.interrupt",
                   "threadId" => World.thread_id(context, "subagent")
                 })

      # Codex ends the turn: a message the user wrote would answer the question.
      "completed" ->
        end_child_turn(context, %{"status" => "completed"})

      "failed" ->
        end_child_turn(context, %{
          "status" => "failed",
          "error" => %{"message" => "the turn failed"}
        })
    end

    await_task(context, &(&1["status"] == ending))
    context
  end

  step ~r/^the question is (?<state>dismissed|still open to be answered)$/,
       %{args: [state]} = context do
    status = if state == "dismissed", do: "cancelled", else: "pending"

    World.await_state(context, Map.get(context, :question_thread, "subagent"), fn child ->
      get_in(StreamState.get(child, "runtime-request"), [context.child_request, "status"]) ==
        status
    end)

    context
  end

  # The child's Codex ends its running turn as `turn` says.
  defp end_child_turn(context, turn) do
    {_pid, runtime} = World.codex_runtime(context, "subagent")

    World.codex_notify(context, "subagent", "turn/completed", %{
      "threadId" => runtime.native_thread_id,
      "turn" => Map.put(turn, "id", runtime.turn.native_turn_id)
    })
  end

  # The child's Codex asks a question without stopping its turn (an async question,
  # answered by a message).
  defp child_async_question(context) do
    World.await_runs(context, "subagent", ["running"])
    {_, runtime} = World.codex_runtime(context, "subagent")

    World.codex_notify(context, "subagent", "item/completed", %{
      "threadId" => runtime.native_thread_id,
      "turnId" => runtime.turn.native_turn_id,
      "item" => %{
        "type" => "agentMessage",
        "id" => "msg-async",
        "delivery" => "async",
        "text" => "",
        "questions" => [%{"title" => "Which color?", "options" => ["Red", "Blue"]}]
      }
    })

    assert %{"responseCapability" => %{"type" => "message"}} =
             request = World.await_request(context, "subagent")

    Map.put(context, :child_request, request["id"])
  end

  # The child's provider asks for an answer, and its turn stops until it has one.
  defp child_request(context, method, params) do
    World.await_runs(context, "subagent", ["running"])
    {pid, runtime} = World.codex_runtime(context, "subagent")
    rpc = System.unique_integer([:positive])
    item = "item-#{rpc}"
    send(pid, {:json_rpc, runtime.conn, {:request, rpc, method, Map.put(params, "itemId", item)}})
    request = "runtime-request:codex:#{item}"

    World.await_state(context, "subagent", fn state ->
      get_in(StreamState.get(state, "runtime-request"), [request, "status"]) == "pending"
    end)

    Map.merge(context, %{child_request: request, child_rpc: rpc})
  end

  defp child_approval(context),
    do:
      child_request(context, "item/commandExecution/requestApproval", %{
        "command" => "ls",
        "reason" => "list it"
      })

  defp child_question(context),
    do:
      child_request(context, "item/tool/requestUserInput", %{
        "questions" => [
          %{
            "id" => "q1",
            "header" => "Question",
            "question" => "Which database?",
            "options" => [%{"label" => "Postgres"}, %{"label" => "SQLite"}]
          }
        ]
      })

  # --- a child's requests reach its caller -------------------------------------------------

  step "{string} is now in {word} mode", %{args: [thread, mode]} = context do
    id = World.thread_id(context, thread)

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => %{"runtimeMode" => mode}}}])

    context
  end

  step "the agent in {string} delegated a task and an earlier MC archived {string}",
       %{args: [caller, caller]} = context do
    context = context |> delegate(caller, %{"mode" => "async"}) |> end_caller_turn(caller)
    archived_by_earlier_mc(context, caller)
    World.await_row(World.thread_id(context, caller), &(&1["archivedAt"] != nil))
    context
  end

  # This MC refuses to archive a caller whose task still works; one that archived it
  # before that refusal left the thread as this commits it.
  defp archived_by_earlier_mc(context, caller) do
    id = World.thread_id(context, caller)
    at = HalC2.Orchestration.Entities.now()

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => %{"archivedAt" => at}}}])

    :ok
  end

  step "the agent in {string} delegated a task it cancelled", %{args: [caller]} = context do
    context = delegate(context, caller, %{"mode" => "async"})
    World.await_runs(context, "subagent", ["running"])
    {:ok, _} = World.mcp_tool(context, caller, "task_cancel", %{"taskId" => context.task_id})
    await_task(context, &(&1["status"] == "cancelled"))
    # The cancel ends the task before its child's run is interrupted: the
    # question the next step asks needs the run settled either way.
    World.await_runs(context, "subagent", ["interrupted"])
    context
  end

  # A child still working asks through its provider; one whose task was cancelled has
  # no turn left to ask from, so its request stands as it would have been stored.
  step "the subagent's question opens", context do
    if Enum.any?(World.runs(context, "subagent"), &(&1["status"] == "running")) do
      child_question(context)
    else
      id = World.thread_id(context, "subagent")
      request = "runtime-request:codex:late-#{System.unique_integer([:positive])}"

      {:ok, _} =
        HalC2.Streams.commit(id, :thread, [
          {"runtime-request", request,
           %{
             "s" => %{
               "id" => request,
               "kind" => "user_input",
               "status" => "pending",
               "createdAt" => HalC2.Orchestration.Entities.now()
             }
           }}
        ])

      Map.put(context, :child_request, request)
    end
  end

  # Told by the turn writer as the request opens, which this waits for; telling it
  # again after is a no-op.
  step ~r/^"(?<caller>[^"]+)" hears once of the subagent's (?<kind>question|approval), with its task and thread$/,
       %{args: [caller, kind]} = context do
    await_request_message(context, caller)
    :ok = Delegation.request_opened(World.thread_id(context, "subagent"), context.child_request)
    assert [message] = request_messages(context, caller)
    child = World.thread_id(context, "subagent")

    for part <- [context.task_id, child, context.child_request],
        do: assert(message["text"] =~ part)

    assert message["text"] =~
             ~s(kind="#{if kind == "question", do: "user_input", else: "command"}")

    assert message["notification"]["source"]["taskIds"] == [context.task_id]
    Map.put(context, :request_message, message)
  end

  step ~r/^the message tells it (?<told>to answer the question itself|the approval is its to decide|to pass the approval on to the user)$/,
       %{args: [told]} = context do
    expected =
      case told do
        "to answer the question itself" -> "waits on your answer"
        "the approval is its to decide" -> "you run at full access"
        "to pass the approval on to the user" -> "only the user can give"
      end

    text = context.request_message["text"]
    assert text =~ expected
    assert text =~ "hal_c2_pending_request_read"
    # Only an answer the caller may give names the tool that gives it.
    assert text =~ "hal_c2_pending_request_respond" ==
             (told != "to pass the approval on to the user")

    context
  end

  step "{string} does not hear of the subagent's question", %{args: [caller]} = context do
    :ok = Delegation.request_opened(World.thread_id(context, "subagent"), context.child_request)
    assert request_messages(context, caller) == []
    context
  end

  step "the question notice is steered into the running turn of {string}",
       %{args: [parent]} = context do
    await_request_message(context, parent)
    :ok = Delegation.request_opened(World.thread_id(context, "subagent"), context.child_request)
    assert [message] = request_messages(context, parent)
    assert [%{"id" => run_id, "status" => "running"}] = World.runs(context, parent)
    assert message["runId"] == run_id
    Map.put(context, :request_message, message)
  end

  # The notice names no model of its own, so the thread keeps the one it was given.
  step "the model the user picked for {string} is left as it was",
       %{args: [parent]} = context do
    picked = context.picked_models[parent]
    assert picked["model"] != nil
    assert World.thread(context, parent)["modelSelection"] == picked
    assert context.request_message["modelSelection"] in [nil, picked]
    context
  end

  # The caller's turn is one the fake Codex ends as a steer for it arrives ("finishing"):
  # it completes the turn and refuses the steer, as Codex does once its turn moved on.
  step "a subagent's question notice is being steered into the turn of {string}",
       %{args: [parent]} = context do
    World.send_turn(context, parent, "say Carrying on")
    World.await_runs(context, parent, ["completed"])
    World.send_turn(context, parent, "finishing the work")
    World.await_runs(context, parent, ["completed", "running"])
    picked = World.thread(context, parent)["modelSelection"]

    context
    |> Map.update(:picked_models, %{parent => picked}, &Map.put(&1, parent, picked))
    |> delegate(parent, %{"mode" => "async"})
  end

  step "that turn ends before the notice lands", context do
    child_question(context)
  end

  step "the notice is queued for {string} on the model the user picked for it",
       %{args: [parent]} = context do
    await_request_message(context, parent)
    [_, %{"id" => finishing}] = World.runs(context, parent) |> Enum.take(2)

    # The refused steer is sent again as a message queued behind the turn, so its own
    # run follows the finished one.
    queued = fn state ->
      runs = StreamState.get(state, "run")

      with [message] <-
             Enum.filter(
               StreamState.list(state, "message"),
               &String.starts_with?(&1["id"], "message:delegate-request:")
             ),
           %{"status" => "completed"} <- runs[finishing],
           run when run != nil <-
             Enum.find(Map.values(runs), &(&1["userMessageId"] == message["id"])),
           true <- run["id"] != finishing,
           do: run,
           else: (_ -> nil)
    end

    run = queued.(World.await_state(context, parent, &(queued.(&1) != nil)))

    picked = context.picked_models[parent]
    assert run["modelSelection"]["model"] == picked["model"]
    assert run["providerInstanceId"] == picked["instanceId"]
    assert World.thread(context, parent)["modelSelection"] == picked
    context
  end

  # Nothing starts a held queue but a resume: the child's turn ends with two messages
  # waiting behind it, held.
  step "the subagent has two messages queued behind its turn", context do
    queue_two(context)
    context
  end

  step "the subagent's turn ends with its queue held", context do
    state = queue_two(context)
    id = World.thread_id(context, "subagent")

    {:ok, _} =
      HalC2.Streams.commit(
        id,
        :thread,
        for(
          run <- StreamState.list(state, "run"),
          run["status"] == "queued",
          do: {"run", run["id"], %{"s" => %{"queueHeld" => true}}}
        )
      )

    World.send_turn(context, "subagent", "say Done")
    World.await_runs(context, "subagent", ["completed", "queued", "queued"])
    context
  end

  # The move names this MC as its destination, which answers that it did not arrive, as
  # another would.
  step "{string} is moving to another machine", %{args: [parent]} = context do
    id = World.thread_id(context, parent)
    move = %{"id" => "move-1", "mc" => to_string(node()), "label" => "desktop"}
    {:ok, _} = HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => %{"moving" => move}}}])
    :ok = HalC2.Streams.flush_shell(id)
    context
  end

  step "the move of {string} is called off", %{args: [parent]} = context do
    Mc.ensure(HalC2.ThreadMove)
    HalC2.ThreadMove.settle()
    World.await_state(context, parent, fn _ -> World.thread(context, parent)["moving"] == nil end)
    context
  end

  step "{string} hears once that the subagent's queue is held, and how to resume it",
       %{args: [parent]} = context do
    child = World.thread_id(context, "subagent")

    held = fn state ->
      state
      |> StreamState.list("message")
      |> Enum.filter(&String.starts_with?(&1["id"], "message:delegate-held:"))
    end

    World.await_state(context, parent, &(held.(&1) != []))

    # A report retried, or a later check of the child, finds the same held runs.
    :ok = Delegation.finished(child, hd(World.runs(context, "subagent"))["id"], "completed")
    assert [message] = held.(World.state(context, parent))

    assert message["text"] =~ ~s(queued="2")
    assert message["text"] =~ "hal_c2_queue_resume"
    assert message["text"] =~ child
    context
  end

  # The boot's continue has run by the time the restart returns; the report of a turn
  # that ended has once it is made again here.
  step "{string} hears nothing of the subagent's queue", %{args: [parent]} = context do
    case World.runs(context, "subagent") do
      [%{"id" => id, "status" => "completed"} | _] ->
        :ok = Delegation.finished(World.thread_id(context, "subagent"), id, "completed")

      _ ->
        :ok
    end

    refute Enum.any?(
             StreamState.list(World.state(context, parent), "message"),
             &String.starts_with?(&1["id"], "message:delegate-held:")
           )

    context
  end

  step "the task is still {string}", %{args: [status]} = context do
    assert task(context)["status"] == status
    context
  end

  # A pull request's news, queued behind the subagent's turn as `PullRequests.Wakes`
  # queues it: a notification the MC sends as the user.
  step "the agent in {string} delegated a task whose subagent has a pull request wake queued",
       %{args: [caller]} = context do
    context = delegate(context, caller, %{"mode" => "async"})
    queue_pr_wake(context)
    context
  end

  step "the subagent's provider fails its turn", context do
    child = World.thread_id(context, "subagent")
    {_pid, runtime} = World.codex_runtime(context, "subagent")
    turn = runtime.turn.native_turn_id

    World.codex_notify(context, "subagent", "error", %{
      "error" => %{
        "message" => "You've hit your usage limit.",
        "codexErrorInfo" => %{"usageLimitExceeded" => nil}
      },
      "willRetry" => false,
      "turnId" => turn
    })

    World.codex_notify(context, "subagent", "turn/completed", %{
      "threadId" => runtime.native_thread_id,
      "turn" => %{"id" => turn, "status" => "failed"}
    })

    World.await_row(child, &(&1["activeRunId"] == nil))
    context
  end

  step "the subagent's queued wake is held for the user", context do
    World.await_state(context, "subagent", fn state ->
      match?(%{"status" => "queued", "queueHeld" => true}, held_wake(state))
    end)

    context
  end

  step "the task settles as {string} with that run as its result", %{args: [status]} = context do
    await_task(context, &(&1["status"] == status))
    [ended] = Enum.filter(World.runs(context, "subagent"), &(&1["status"] == status))
    task = task(context)
    assert task["completedAt"] == (ended["completedAt"] || ended["updatedAt"])
    assert get_in(task, ["completionDelivery", "state"]) in ~w(pending delivered acknowledged)
    context
  end

  step "its status says no child runs are pending", context do
    assert {:ok, %{"hasPendingChildRuns" => false, "workState" => state}} = status(context)
    assert state in ~w(result_available interrupted)
    context
  end

  step "the held wake stays for the user to resume or discard", context do
    assert %{"status" => "queued", "queueHeld" => true} =
             held_wake(World.state(context, "subagent"))

    context
  end

  # The state a task was left in before a held wake stopped counting as work: the
  # subagent's turn ended behind a held wake and its report never reached the task.
  # The turn answers and is then stopped: a turn that completed would release the
  # held wake (messages no person wrote run once the newest run completes), while
  # a stopped one leaves it held, its answer still the task's result.
  step "a task whose subagent's turn ended and whose only queued wake is held for the user",
       context do
    context = delegate(context, "parent", %{"mode" => "async", "task" => "say and wait Done"})
    child = World.thread_id(context, "subagent")

    World.await_state(context, "subagent", fn state ->
      Enum.any?(
        StreamState.list(state, "message"),
        &(&1["role"] == "assistant" and &1["text"] =~ "Done")
      )
    end)

    queue_pr_wake(context)
    wake = held_wake(World.state(context, "subagent"))

    {:ok, _} =
      HalC2.Streams.commit(child, :thread, [{"run", wake["id"], %{"s" => %{"queueHeld" => true}}}])

    losing_report(child, fn ->
      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "run.interrupt",
          "threadId" => child,
          "holdQueue" => false
        })
    end)

    World.await_runs(context, "subagent", ["interrupted", "queued"])
    context
  end

  # Runs `fun`, which ends the turn of `child`, and loses the report of that end to its caller.
  defp losing_report(child, fun) do
    World.put_app_env(:delegation_hook, {__MODULE__, :lose_report, [self(), child]})
    fun.()
    assert_receive {:report_lost, reporter}, 15_000
    ref = Process.monitor(reporter)
    Process.exit(reporter, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    Application.delete_env(:hal_c2, :delegation_hook)
  end

  # The `:delegation_hook` of `losing_report/2`: the child's report waits to be killed.
  def lose_report(test, child, :reporting, child) do
    send(test, {:report_lost, self()})
    Process.sleep(:infinity)
  end

  def lose_report(_test, _child, _stage, _id), do: :ok

  step "the task settles with its subagent's last run as its result", context do
    await_task(context, &(&1["status"] == "interrupted"))
    assert task(context)["result"] =~ "Done"

    assert %{"status" => "queued", "queueHeld" => true} =
             held_wake(World.state(context, "subagent"))

    context
  end

  defp queue_pr_wake(context) do
    World.await_runs(context, "subagent", ["running"])

    {:ok, _} =
      HalC2.Orchestration.dispatch(
        World.message_command(context, "subagent", "Checks are failing.", %{
          "createdBy" => "system",
          "creationSource" => "server",
          "dispatchMode" => %{"type" => "queue_after_active"},
          "notification" => %{
            "source" => %{"kind" => "pull_request", "pullRequests" => ["github.com/o/r#1"]},
            "outcome" => "failure",
            "summary" => "o/r#1: checks failing"
          }
        })
      )

    World.await_runs(context, "subagent", ["running", "queued"])
  end

  defp held_wake(state) do
    messages = StreamState.get(state, "message")

    Enum.find(
      StreamState.list(state, "run"),
      &(&1["status"] == "queued" and messages[&1["userMessageId"]]["notification"] != nil)
    )
  end

  defp queue_two(context) do
    World.await_runs(context, "subagent", ["running"])

    for text <- ["first", "second"] do
      {:ok, _} =
        HalC2.Orchestration.dispatch(
          World.message_command(context, "subagent", text, %{
            "dispatchMode" => %{"type" => "queue_after_active"}
          })
        )
    end

    World.await_runs(context, "subagent", ["running", "queued", "queued"])
  end

  defp await_request_message(context, thread) do
    World.await_state(context, thread, fn state ->
      state
      |> StreamState.list("message")
      |> Enum.any?(&String.starts_with?(&1["id"], "message:delegate-request:"))
    end)
  end

  defp request_messages(context, thread) do
    context
    |> World.state(thread)
    |> StreamState.list("message")
    |> Enum.filter(&String.starts_with?(&1["id"], "message:delegate-request:"))
  end

  # --- a wait that no longer holds its caller's turn (Upstream #27387, #32573) -----------

  step "the agent in {string} delegated a task and is waiting on it",
       %{args: [caller]} = context do
    context |> delegate(caller, %{"mode" => "wait"}) |> await_started()
  end

  step "the agent in {string} delegated a task and waits on it", %{args: [caller]} = context do
    delegate(context, caller, %{"mode" => "wait"})
  end

  # The fake Codex answers a steer that is not "say ..." in the turn, which keeps running
  # while the file "keep-turn" exists. The thread is literal so codex_runtime_steps' "the
  # user steers \"also check docs\"" matches only its own step.
  step "the user steers \"parent\"", context do
    File.write!(Path.join(context.mc.home, "keep-turn"), "")

    {{:ok, _}, context} =
      World.send_message(context, "parent", "keep going", %{
        "deliveryIntent" => "steer",
        "dispatchMode" => %{"type" => "steer_active"}
      })

    context
  end

  # The steer ended the wait: it named the task and that its end wakes the caller.
  step "the subagent completes while the turn of {string} still runs",
       %{args: [parent]} = context do
    assert {:ok, %{"taskId" => task_id, "waitEnded" => true} = reply} = Task.await(context.wait)
    assert task_id == context.task_id
    assert reply["status"] == "running"
    [%{"id" => run_id, "status" => "running"}] = World.runs(context, parent)
    context = complete(context, "Done")

    assert %{"status" => "running"} =
             Enum.find(World.runs(context, parent), &(&1["id"] == run_id))

    context
  end

  step "{string}'s run ends before the wait returns", %{args: [parent]} = context do
    World.send_turn(context, parent, "say Over to the worker")
    World.await_runs(context, parent, ["completed"])
    context
  end

  step "the task finishes", context do
    complete(context, "Done")
  end

  # Woken once: the wait, which ended with the run, did not hand the result over too.
  step "{string} is woken with the task's result", %{args: [parent]} = context do
    message = await_result_message(context, parent)
    assert message["text"] =~ ~s(taskId="#{context.task_id}")
    assert {:ok, %{"waitEnded" => true} = reply} = Task.await(context.wait)
    refute reply["status"] == "completed"
    assert task(context)["completionDelivery"]["state"] == "delivered"
    context
  end

  # --- a question notice whose question is gone (Upstream #25680) -------------------------

  step "a delegated child asked a question and a wake about it is queued on its busy parent",
       context do
    ask_and_queue_notice(context, &child_question/1)
  end

  # Codex's async question: the child works on, and a message answers it (#3175).
  step "a delegated child asked a question without stopping and a wake about it is queued on its busy parent",
       context do
    ask_and_queue_notice(context, &child_async_question/1)
  end

  step "a wake about a child's answered question is queued on its busy parent, ahead of two messages of the user",
       context do
    context |> ask_and_queue_notice(&child_question/1) |> answer_child() |> queue_users_messages()
  end

  step "a wake about a child's open question is queued on its busy parent, ahead of two messages of the user",
       context do
    context |> ask_and_queue_notice(&child_async_question/1) |> queue_users_messages()
  end

  defp queue_users_messages(context) do
    context
    |> World.queue_message("parent", "First of mine")
    |> World.queue_message("parent", "Second of mine")
  end

  # The caller delegates, and its child asks with `ask` while the caller's turn runs.
  defp ask_and_queue_notice(context, ask) do
    context = delegate(context, "parent", %{"mode" => "async"})
    World.await_runs(context, "subagent", ["running"])
    context = queue_notice(context, ask)
    assert [%{"status" => "running"}, %{"status" => "queued"}] = World.runs(context, "parent")
    context
  end

  # Its turn ends with the question open, which closes it, unless a message answers it:
  # that one stays open for the user, so the child ends its turn by itself, not on a
  # message, which would close it.
  step "the child finishes before the parent's turn ends", context do
    if message_question?(context) do
      end_turn(context, "Done")
      await_task(context, &(&1["status"] == "completed"))
      await_child_request(context, "pending")
    else
      context |> complete("Done") |> await_child_request("cancelled")
    end
  end

  step "its question is answered before the parent's turn ends", context do
    answer_child(context)
  end

  # Codex settles a request it waits on itself, as its own timeout does. One it works on
  # past is the user's to dismiss.
  step "its question is closed before the parent's turn ends", context do
    if message_question?(context) do
      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "thread.user-input.dismiss",
          "threadId" => World.thread_id(context, "subagent"),
          "requestId" => context.child_request
        })
    else
      {_, runtime} = World.codex_runtime(context, "subagent")

      World.codex_notify(context, "subagent", "serverRequest/resolved", %{
        "threadId" => runtime.native_thread_id,
        "requestId" => context.child_rpc
      })
    end

    await_child_request(context, "cancelled")
  end

  defp asked(context) do
    context
    |> World.state("subagent")
    |> StreamState.get("runtime-request")
    |> Map.fetch!(context.child_request)
  end

  defp message_question?(context), do: asked(context)["responseCapability"]["type"] == "message"

  defp answer_child(context) do
    # Codex names the questions it waits on; the MC numbers the others.
    question = if message_question?(context), do: "0", else: "q1"

    answer_child(context, %{"answers" => %{question => "Postgres"}})
  end

  step "the parent is not woken about that question", context do
    World.send_turn(context, "parent", "say Carrying on")

    state =
      World.await_state(context, "parent", fn state ->
        StreamState.get(state, "run")[context.notice_run]["status"] != "queued"
      end)

    assert StreamState.get(state, "run")[context.notice_run]["status"] == "cancelled"
    context
  end

  # --- every way the queue starts (#3720) --------------------------------------------------

  step "the parent's turn ends", context do
    World.send_turn(context, "parent", "say Carrying on")
    context
  end

  step "the user sends the parent another message just as its turn ends", context do
    held = end_parent_turn_held(context)
    known = MapSet.new(World.runs(context, "parent"), & &1["id"])
    World.send_turn(context, "parent", "Third of mine")
    [sent] = for run <- World.runs(context, "parent"), run["id"] not in known, do: run["id"]
    let_go(held)
    Map.update!(context, :queued, &(&1 ++ [sent]))
  end

  # The parent's turn ended, and the process that starts its queue then is held on its
  # way there (`hold_start_next/4`): the thread is idle and its queue still waits.
  defp end_parent_turn_held(context) do
    parent = World.thread_id(context, "parent")
    HalC2.Test.Env.put_app(:streams_hook, {__MODULE__, :hold_start_next, [self(), parent]})
    World.send_turn(context, "parent", "say Carrying on")
    assert_receive {:start_next_held, held}, 5_000
    HalC2.Test.Env.put_app(:streams_hook, nil)
    held
  end

  defp let_go(held) do
    ref = Process.monitor(held)
    send(held, :go_on)
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
  end

  # A `:streams_hook`: holds the first `Orchestration.start_next/1` as it asks for `thread`.
  @doc false
  def hold_start_next(test, thread, :ensured, thread) do
    {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)

    if Enum.any?(stack, &match?({HalC2.Orchestration, :start_next, 1, _}, &1)) do
      send(test, {:start_next_held, self()})

      receive do
        :go_on -> :ok
      after
        10_000 -> :ok
      end
    end
  end

  def hold_start_next(_test, _thread, _stage, _id), do: :ok

  step "the parent's turn ends with its queue held and the user resumes it", context do
    held = end_parent_turn_held(context)
    hold_queue(context)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "queue.resume",
        "threadId" => World.thread_id(context, "parent")
      })

    let_go(held)
    context
  end

  # Held as a usage limit holds it. A Stop would stop the child too.
  defp hold_queue(context) do
    for id <- [context.notice_run | context.queued],
        do: World.put_entity(context, "parent", "run", id, %{"s" => %{"queueHeld" => true}})
  end

  # What an MC that stopped leaves of a run no provider took yet.
  step "the MC stops as that wake is about to start, and starts again", context do
    held = end_parent_turn_held(context)

    World.put_entity(context, "parent", "run", context.notice_run, %{
      "s" => %{"status" => "starting", "queuePosition" => nil}
    })

    let_go(held)
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  step "the wake leaves the queue without running", context do
    state =
      World.await_state(context, "parent", fn state ->
        StreamState.get(state, "run")[context.notice_run]["status"] not in ~w(queued starting)
      end)

    run = StreamState.get(state, "run")[context.notice_run]
    assert %{"status" => "cancelled", "queuePosition" => nil, "startedAt" => nil} = run
    assert is_binary(run["completedAt"])
    context
  end

  step "the user's messages start instead, in the order they were sent", context do
    state = await_queued(context, &(&1["status"] == "completed"))
    runs = Enum.map(context.queued, &StreamState.get(state, "run")[&1])
    started = Enum.map(runs, & &1["startedAt"])
    assert length(started) >= 2 and started == Enum.sort(started)

    # What Codex was given, in order: the user's messages and nothing about the question.
    texts = for run <- runs, do: StreamState.get(state, "message")[run["userMessageId"]]["text"]
    given = context |> World.provider_inputs() |> Enum.map(&inspect/1)
    mine = Enum.filter(given, &(&1 =~ " of mine"))
    assert length(mine) == length(texts)
    for {input, text} <- Enum.zip(mine, texts), do: assert(input =~ text)
    notice = StreamState.get(state, "run")[context.notice_run]["userMessageId"]

    assert %{"notification" => %{"requestId" => request}} =
             StreamState.get(state, "message")[notice]

    assert request == context.child_request
    refute Enum.any?(given, &(&1 =~ request))
    context
  end

  # The restart cut the child's turn off, and its report wakes the parent ahead of the
  # held queue; the fake Codex keeps that turn running until it is steered to an answer.
  step "the user's messages wait, held, until the user resumes the queue", context do
    assert %{"notification" => %{"source" => %{"kind" => "delegated_task"}}} =
             await_result_message(context, "parent")

    World.await_latest_run(context, "parent", "running")
    World.send_turn(context, "parent", "say Heard")
    World.await_latest_run(context, "parent", "completed")
    :ok = HalC2.Orchestration.start_next(World.thread_id(context, "parent"))
    state = World.state(context, "parent")

    for {id, position} <- Enum.with_index(context.queued, 1) do
      assert %{"status" => "queued", "queueHeld" => true, "queuePosition" => ^position} =
               StreamState.get(state, "run")[id]
    end

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "queue.resume",
        "threadId" => World.thread_id(context, "parent")
      })

    await_queued(context, &(&1["status"] == "completed"))
    context
  end

  # The fake Codex keeps the wake's turn running until it is steered to an answer.
  step "the parent is woken about that question before the user's messages start", context do
    state =
      World.await_state(context, "parent", fn state ->
        StreamState.get(state, "run")[context.notice_run]["status"] == "running"
      end)

    runs = StreamState.get(state, "run")
    for id <- context.queued, do: assert(runs[id]["status"] == "queued")
    assert asked(context)["status"] == "pending"

    World.send_turn(context, "parent", "say Seen")
    await_queued(context, &(&1["status"] == "completed"))
    context
  end

  defp await_queued(context, fun) do
    World.await_state(context, "parent", fn state ->
      Enum.all?(context.queued, &fun.(StreamState.get(state, "run")[&1]))
    end)
  end

  defp await_child_request(context, status) do
    World.await_state(context, "subagent", fn state ->
      get_in(StreamState.get(state, "runtime-request"), [context.child_request, "status"]) ==
        status
    end)

    context
  end

  # --- how a child's question waits, and when its notice goes -------------------------------

  # `delegated` is what the shared step "the subagent asks the user a question" reads.
  step "the agent in {string} delegated a task and its turn has ended",
       %{args: [parent]} = context do
    context = context |> delegate(parent, %{"mode" => "async"}) |> end_caller_turn(parent)

    Map.put(context, :delegated, %{
      "childThreadId" => World.thread_id(context, "subagent"),
      "taskId" => context.task_id
    })
  end

  # The question that stops the subagent, then, once that is answered, one it asks and
  # works on.
  step "it is told whether the subagent is blocked or still working", context do
    await_request_message(context, "parent")
    assert [blocked] = request_messages(context, "parent")
    assert blocked["text"] =~ "The subagent waits on your answer."
    refute blocked["text"] =~ "keeps working"

    context = answer_child(context, %{"answers" => %{"q1" => "Postgres"}})
    end_notice_turn(context)
    context = child_async_question(context)

    World.await_state(context, "parent", fn state ->
      Enum.count(
        StreamState.list(state, "message"),
        &String.starts_with?(&1["id"], "message:delegate-request:")
      ) == 2
    end)

    assert [working] = request_messages(context, "parent") -- [blocked]
    assert working["text"] =~ "The subagent keeps working meanwhile."
    refute working["text"] =~ "waits on your answer"
    end_notice_turn(context)
  end

  # The task's title, "wait for it", keeps the caller's turn about a question running.
  defp end_notice_turn(context) do
    World.await_run(context, "parent", &(&1["status"] == "running"))
    end_caller_turn(context, "parent")
  end

  # A third question, its notice queued behind the caller's running turn.
  step "a wake still queued when the question is answered is cancelled", context do
    World.send_turn(context, "parent", "wait for it")
    World.await_run(context, "parent", &(&1["status"] == "running"))
    context = context |> queue_notice() |> answer_child(%{"answers" => %{"q1" => "Postgres"}})
    World.send_turn(context, "parent", "say Carrying on")

    state =
      World.await_state(context, "parent", fn state ->
        StreamState.get(state, "run")[context.notice_run]["status"] != "queued"
      end)

    assert StreamState.get(state, "run")[context.notice_run]["status"] == "cancelled"
    context
  end

  defp answer_child(context, answer) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(
        Map.merge(answer, %{
          "type" => "runtime-request.respond",
          "commandId" => "command:respond:#{System.unique_integer([:positive])}",
          "threadId" => World.thread_id(context, "subagent"),
          "requestId" => context.child_request
        })
      )

    await_child_request(context, "resolved")
  end

  # The caller's Codex refuses steers while the child's question opens, so its notice
  # waits in the queue behind the caller's running turn instead of joining it.
  defp queue_notice(context, ask \\ &child_question/1) do
    reject = Path.join(context.mc.home, "reject-steer")
    File.write!(reject, "")
    context = ask.(context)

    queued = fn state ->
      runs = StreamState.list(state, "run")

      Enum.find_value(StreamState.list(state, "message"), fn message ->
        String.starts_with?(message["id"], "message:delegate-request:") and
          Enum.find(runs, &(&1["userMessageId"] == message["id"] and &1["status"] == "queued"))
      end)
    end

    run = queued.(World.await_state(context, "parent", &queued.(&1)))
    File.rm!(reject)
    Map.put(context, :notice_run, run["id"])
  end

  # --- a question notice in a running Claude turn ---------------------------------------------

  # Claude has a command it called still to run when the question comes.
  step "the agent in {string} delegated a task and runs on Claude",
       %{args: ["parent"]} = context do
    context =
      context
      |> World.fake_providers()
      |> claude_parent()
      |> delegate("parent", %{
        "mode" => "async",
        "target" => %{"providerInstanceId" => "codex"}
      })

    claude_says(context, "parent", [
      claude_tool_use(nil, "pending-1", "Bash", %{"command" => "npm test"})
    ])

    context
  end

  step "the subagent asks a question meant for {string}", %{args: [_parent]} = context do
    child_question(context)
  end

  # Claude reads a message sent with priority "next" at its next tool boundary; one sent
  # "now" cancels the tools it has pending.
  step "the question notice is sent to Claude to read at its next tool boundary", context do
    World.await_provider_log(context, "claude", fn entry ->
      get_in(entry, ["in", "priority"]) == "next" and
        inspect(get_in(entry, ["in", "message", "content"]), limit: :infinity) =~
          "<delegated_task_request"
    end)

    refute Enum.any?(
             World.provider_log(context, "claude"),
             &(get_in(&1, ["in", "priority"]) == "now")
           )

    context
  end

  step "the tools Claude has pending keep running", context do
    assert [%{"status" => "running"}] =
             Enum.filter(items(context, "parent"), &(&1["type"] == "command_execution"))

    context
  end

  # --- results across wake turns and retries (Upstream #34568) ---------------------------

  # The first's answer says "wait", so the caller's wake turn for it keeps running
  # until the scenario ends it.
  step "{string} delegated two tasks and the first finishes while the second still runs",
       %{args: [parent]} = context do
    context = named_tasks(context, parent, ["first", "second"])
    World.await_runs(context, "first", ["running"])
    World.send_turn(context, "first", "say first done, wait")
    first = context.named_tasks["first"]

    World.await_state(context, parent, fn state ->
      StreamState.get(state, "subagent")[first]["status"] == "completed"
    end)

    assert named_task(context, "second")["status"] == "running"
    context
  end

  step "{string} runs a wake turn before the second task finishes",
       %{args: [parent]} = context do
    context = in_wake_for(context, parent, "first")
    World.send_turn(context, parent, "say Heard")

    World.await_state(context, parent, fn state ->
      StreamState.get(state, "run")[context.wake_run["id"]]["status"] == "completed"
    end)

    context
  end

  # The wake turn is stopped and sent again, as a turn restarted as a new attempt is.
  step "{string} retries a turn before the second task finishes", %{args: [parent]} = context do
    context = in_wake_for(context, parent, "first")

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, parent),
        "runId" => context.wake_run["id"]
      })

    World.await_state(context, parent, fn state ->
      StreamState.get(state, "run")[context.wake_run["id"]]["status"] == "interrupted"
    end)

    context = World.dispatch_message(context, parent, "wait for it")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_latest_run(context, parent, "running")
    context
  end

  step "the first task's result and the still-owed second task remain preserved for {string}",
       %{args: [parent]} = context do
    [first, second] = Enum.map(["first", "second"], &context.named_tasks[&1])
    # The fake Codex echoes a steer in its answer ("steered: ..."): only the messages.
    carrying = fn id ->
      Enum.filter(
        messages(context, parent),
        &(&1["role"] == "user" and &1["text"] =~ ~s(taskId="#{id}"))
      )
    end

    assert [_] = carrying.(first)
    assert named_task(context, "first")["completionDelivery"]["state"] == "delivered"
    owed = named_task(context, "second")
    assert owed["status"] == "running"
    assert owed["completionDelivery"]["state"] == "pending"
    assert owed["completionWake"] == "always"

    context = complete_named(context, "second")

    World.await_state(context, parent, fn state ->
      Enum.any?(
        StreamState.list(state, "message"),
        &(&1["role"] == "user" and &1["text"] =~ ~s(taskId="#{second}"))
      )
    end)

    assert [_] = carrying.(second)
    assert [_] = carrying.(first)
    context
  end

  # The caller's own turn ends, and the wake for `name` runs as its next turn.
  defp in_wake_for(context, parent, name) do
    task_id = context.named_tasks[name]
    World.send_turn(context, parent, "say Carrying on")

    state =
      World.await_state(context, parent, fn state ->
        Enum.any?(StreamState.list(state, "run"), &wake_for?(state, &1, task_id, "running"))
      end)

    run = Enum.find(StreamState.list(state, "run"), &wake_for?(state, &1, task_id, "running"))
    Map.put(context, :wake_run, run)
  end

  # --- a stop that hangs (hal-c2#2430) ----------------------------------------------------

  # The subagent's stops never answer. The MC's effects clock is the test's: each try of
  # a stop arms its time limit with it, and the try that hangs lets that time pass.
  step "the agent in {string} delegated a task whose subagent does not answer a stop",
       %{args: [caller]} = context do
    context = delegate(context, caller, %{"mode" => "async"})
    World.await_runs(context, "subagent", ["running"])
    unanswered_stops(context)
  end

  step "the task is stopped", context do
    caller = context.task_parent
    instance = get_in(World.thread(context, caller), ["modelSelection", "instanceId"])
    input = %{"taskId" => context.task_id}

    stop =
      Task.async(fn -> World.mcp_tool(context, caller, "task_cancel", input, instance) end)

    Map.put(context, :stop, stop)
  end

  step "each attempt to stop it gives up after 30 seconds and is retried", context do
    assert stop_limits(5) == List.duplicate(30_000, 5)
    context
  end

  step "once the retries run out the stop fails", context do
    assert {:ok, %{"status" => "cancelled", "interruptFailed" => reason}} =
             Task.await(context.stop, 30_000)

    assert reason =~ "gave up after 30 seconds"
    assert_stop_failed(context)
    context
  end

  # As the user's Stop of the caller leaves it (`Delegation.stop_delegated/1`): the task
  # marked, its cancel cut off by the MC stopping.
  step "a delegated task's stop was still running when the MC stopped", context do
    context = delegate(context, "parent", %{"mode" => "async"})
    World.await_runs(context, "subagent", ["running"])
    parent_id = World.thread_id(context, "parent")

    HalC2.Streams.transact(parent_id, :thread, fn state ->
      {[
         HalC2.Orchestration.upsert(
           state,
           "subagent",
           context.task_id,
           &Map.put(&1, "stopRequestedAt", HalC2.Orchestration.Entities.now())
         )
       ], :ok}
    end)

    context
  end

  step "its subagent does not answer a stop", context do
    unanswered_stops(context)
  end

  step "the MC starts and replays the stop", context do
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  step "the stop fails once its retries run out", context do
    assert stop_limits(5) == List.duplicate(30_000, 5)
    assert task(context)["status"] == "cancelled"
    assert_stop_failed(context)
    context
  end

  step "later runs of that thread can start", context do
    World.put_app_env(:effects_hook, nil)
    runs_again(context, "subagent")
  end

  defp unanswered_stops(context) do
    child = World.thread_id(context, "subagent")
    World.put_app_env(:effects_hook, {__MODULE__, :unanswered_stop, [child]})
    World.put_app_env(:effects_timer, {__MODULE__, :effects_clock, [self()]})
    context
  end

  @doc false
  # The hung try's time passes at once: the worker handles the limit after the try started.
  def unanswered_stop(
        child,
        :execute,
        %{"type" => "provider-turn.interrupt", "threadId" => child} = record
      ) do
    send(
      Process.whereis(HalC2.Orchestration.Effects),
      {:attempt_timeout, record["id"], record["attempts"]}
    )

    Process.sleep(:infinity)
  end

  def unanswered_stop(_child, _stage, _record), do: :ok

  @doc false
  # Retries wait no time; the limits a stop's tries arm are told to the test.
  def effects_clock(_test, _ms, {:retry, _} = message), do: send(self(), message)
  def effects_clock(test, ms, message), do: send(test, {:effects_timer, ms, message})

  # The limits the subagent's stop armed, one per try, in order, once `tries` are armed:
  # the stop runs beside the scenario.
  defp stop_limits(tries) do
    for _ <- 1..tries do
      assert_receive {:effects_timer, ms, {:attempt_timeout, _id, _attempt}},
                     HalC2.Test.Wait.ms()

      ms
    end
  end

  # The last try's limit is armed before the stop fails, so its effects end first.
  defp assert_stop_failed(context) do
    child = World.thread_id(context, "subagent")
    :ok = HalC2.Orchestration.Effects.drain(child, HalC2.Test.Wait.ms())
    refute_received {:effects_timer, _ms, {:attempt_timeout, _id, _attempt}}

    assert [%{"status" => "failed", "attempts" => 5, "error" => error}] =
             child
             |> HalC2.Orchestration.Effects.effects()
             |> Enum.filter(&(&1["type"] == "provider-turn.interrupt"))

    assert error =~ "gave up after 30 seconds"
  end

  # A message of the user's to `thread` starts a run and it ends.
  # The turn still running ends first, so what is awaited is a run that started after.
  defp runs_again(context, thread) do
    if Enum.any?(World.runs(context, thread), &(&1["status"] in ["queued", "running"])) do
      World.send_turn(context, thread, "say Carrying on")

      World.await_state(context, thread, fn state ->
        not Enum.any?(StreamState.list(state, "run"), &(&1["status"] in ["queued", "running"]))
      end)
    end

    known = Enum.map(World.runs(context, thread), & &1["id"])
    World.send_turn(context, thread, "say Next")

    World.await_state(context, thread, fn state ->
      Enum.any?(
        StreamState.list(state, "run"),
        &(&1["id"] not in known and &1["status"] == "completed")
      )
    end)

    context
  end

  # --- backlog: stopping ------------------------------------------------------------------

  # The caller's turn is over and its task is recorded as running, with a child thread
  # that never started a run for it: nothing will ever end that task by itself.
  step "{string} is idle and lists a delegated task as running", %{args: [parent]} = context do
    stuck_task(context, parent)
  end

  # A client that saw the task running and resumes past its end: it holds the stream's
  # newest offset with a copy from before it, so nothing it is sent mentions the task.
  step "a client still shows a delegated task of {string} as running",
       %{args: [parent]} = context do
    stuck_task(context, parent)
  end

  step "the task already ended as {string}", %{args: [status]} = context do
    parent_id = World.thread_id(context, context.task_parent)
    assert {:ok, %{"status" => ^status}} = Delegation.cancel(parent_id, context.task_id)

    shape = %{"type" => "stream", "mc" => Atom.to_string(node()), "stream" => parent_id}
    client = context.mc |> Mc.connect() |> Mc.sub(1, shape)
    {head, client} = Mc.await(client, &(&1["t"] == "live" and &1["id"] == 1))

    client =
      client
      |> Mc.unsub(1)
      |> WsClient.send_json(%{
        "t" => "sub",
        "id" => 2,
        "shape" => shape,
        "offset" => head["offset"],
        "handle" => head["handle"]
      })

    {_, client} = Mc.await(client, &(&1["t"] == "live" and &1["id"] == 2))
    Map.put(context, :stale_client, client)
  end

  step "the client shows the task as {string}", %{args: [status]} = context do
    task_id = context.task_id

    shows? = fn
      %{"t" => "events", "id" => 2, "events" => events} ->
        Enum.any?(
          events,
          &match?([_, "subagent", ^task_id, %{"s" => %{"status" => ^status}}, _], &1)
        )

      _ ->
        false
    end

    assert {:ok, _} = context.stop_result
    {_, _} = Mc.await(context.stale_client, shows?)
    context
  end

  defp stuck_task(context, parent) do
    World.send_turn(context, parent, "say Carrying on")
    World.await_runs(context, parent, ["completed"])
    [%{"id" => run_id}] = World.runs(context, parent)
    parent_id = World.thread_id(context, parent)
    child_id = HalC2.Environment.uuid4()
    task_id = "node:subagent:" <> HalC2.Environment.uuid4()
    at = HalC2.Orchestration.Entities.now()

    {:ok, _} =
      HalC2.Streams.commit(child_id, :thread, [
        {"thread", child_id,
         %{
           "s" => %{
             "id" => child_id,
             "title" => "stuck",
             "projectId" => World.thread(context, parent)["projectId"],
             "lineage" => %{
               "relationshipToParent" => "subagent",
               "parentThreadId" => parent_id,
               "rootThreadId" => parent_id
             },
             "createdAt" => at,
             "updatedAt" => at
           }
         }}
      ])

    {:ok, _} =
      HalC2.Streams.commit(parent_id, :thread, [
        {"subagent", task_id,
         %{
           "s" => %{
             "id" => task_id,
             "origin" => "app_owned",
             "childThreadId" => child_id,
             "title" => "stuck",
             "completionWake" => "always",
             "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil},
             "status" => "running",
             "runId" => run_id,
             "startedAt" => at
           }
         }},
        {"node", task_id,
         %{"s" => %{"id" => task_id, "kind" => "subagent", "status" => "running"}}},
        {"turn-item", "turn-item:subagent:#{task_id}",
         %{
           "s" => %{
             "id" => "turn-item:subagent:#{task_id}",
             "nodeId" => task_id,
             "runId" => run_id,
             "ordinal" => 1_000,
             "type" => "subagent",
             "status" => "running"
           }
         }}
      ])

    context
    |> put_in([:threads, "subagent"], child_id)
    |> Map.merge(%{task_id: task_id, task_parent: parent})
  end

  step "no run of the subagent was ever bound to that task", context do
    assert World.runs(context, "subagent") == []
    context
  end

  step "the agent in {string} delegated a task whose subagent is running its turn",
       %{args: [caller]} = context do
    context = delegate(context, caller, %{"mode" => "async"})
    World.await_runs(context, "subagent", ["running"])
    context
  end

  step "the task settles from that turn's outcome and {string} is woken once",
       %{args: [parent]} = context do
    assert {:ok, _} = context.stop_result
    await_task(context, &(&1["status"] == "interrupted"))
    await_result_message(context, parent)
    assert [message] = result_messages(context, parent)
    assert message["text"] =~ ~s(status="interrupted")
    context
  end

  # Upstream #32307: the child's turn ended, but a subagent its provider started inside
  # that turn still reads as running, and nothing will report its end: no run of the
  # child is left, so nothing but the stale item holds the task open.
  step "a delegated child finished with no live work but a native subagent still appears active",
       context do
    context = delegate(context, "parent", %{"mode" => "async"})
    World.await_runs(context, "subagent", ["running"])
    [%{"id" => run_id}] = World.runs(context, "subagent")
    item = "turn-item:native-agent-1"

    {:ok, _} =
      HalC2.Streams.commit(World.thread_id(context, "subagent"), :thread, [
        {"turn-item", item,
         %{
           "s" => %{
             "id" => item,
             "nodeId" => item,
             "ordinal" => 1_000,
             "type" => "subagent",
             "prompt" => "Look around",
             "runId" => run_id,
             "status" => "running",
             "nativeItemRef" => %{"driver" => "codex", "nativeId" => "native-agent-1"}
           }
         }}
      ])

    end_turn(context, "Done")
    World.await_runs(context, "subagent", ["completed"])
    World.await_row(World.thread_id(context, "subagent"), &(&1["runningBackgroundTasks"] != []))
    assert task(context)["status"] == "running"
    context
  end

  # The Agents panel's Stop: the child's run whose background work is pending, and what
  # it delegated.
  step "the user stops the task", context do
    [%{"id" => run_id}] = World.runs(context, "subagent")

    result =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, "subagent"),
        "runId" => run_id,
        "stopDelegated" => true
      })

    Map.put(context, :stop_result, result)
  end

  step "the task leaves the parent's running list", context do
    assert {:ok, _} = context.stop_result
    await_task(context, &(&1["status"] == "completed"))
    assert_status(context, "completed")

    running =
      context
      |> World.state(context.task_parent)
      |> StreamState.list("subagent")
      |> Enum.filter(&(&1["status"] not in ~w(completed failed cancelled interrupted)))

    assert running == []
    # Its result reaches "parent" once.
    await_result_message(context, "parent")
    assert [_] = result_messages(context, "parent")
    context
  end

  step "the user stops the subagent", context do
    result =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, "subagent"),
        "stopDelegated" => true
      })

    Map.put(context, :stop_result, result)
  end

  step "{string} is not woken with a result", %{args: [parent]} = context do
    assert get_in(task(context), ["completionDelivery", "state"]) == "disposed"
    assert wake_messages(context, parent) == []
    assert result_messages(context, parent) == []
    assert Enum.all?(World.runs(context, parent), &(&1["status"] == "completed"))
    context
  end

  # The task's subagent works on after the caller's turn that delegated it, and the
  # caller is in a later turn.
  step "the agent in {string} delegated task {string} in an earlier turn",
       %{args: [caller, name]} = context do
    context = named_tasks(context, caller, [name])
    World.send_turn(context, caller, "say Carrying on")
    World.await_runs(context, caller, ["completed"])
    World.send_turn(context, caller, "wait for it")
    World.await_runs(context, caller, ["completed", "running"])
    context
  end

  step "the subagent of {string} is still working", %{args: [name]} = context do
    World.await_runs(context, name, ["running"])
    assert named_task(context, name)["status"] == "running"
    context
  end

  # The caller's turn ended as stopped in its provider, which stops nothing it delegated.
  step "{string} is stopped but the subagent of its task {string} is still working",
       %{args: [parent, name]} = context do
    context = named_tasks(context, parent, [name])
    {_pid, runtime} = World.codex_runtime(context, parent)

    World.codex_notify(context, parent, "turn/completed", %{
      "threadId" => runtime.native_thread_id,
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "interrupted"}
    })

    World.await_runs(context, parent, ["interrupted"])
    World.await_runs(context, name, ["running"])
    assert named_task(context, name)["status"] == "running"
    context
  end

  step "the user presses Stop on {string}", %{args: [parent]} = context do
    press_stop(context, parent)
  end

  step "the user presses Stop on {string} again", %{args: [parent]} = context do
    press_stop(context, parent)
  end

  step "the subagent of {string} is stopped", %{args: [name]} = context do
    World.await_runs(context, name, ["interrupted"])
    context
  end

  step "the task {string} is cancelled", %{args: [name]} = context do
    task_id = context.named_tasks[name]

    state =
      World.await_state(context, context.task_parent, fn state ->
        StreamState.get(state, "subagent")[task_id]["status"] == "cancelled"
      end)

    assert StreamState.get(state, "node")[task_id]["status"] == "cancelled"
    context
  end

  # --- a task left running after its subagent finished (upstream #20310) --------------

  step "the agent in {string} sent a follow-up to the task {string}",
       %{args: ["parent", name]} = context do
    context = follow_up(context, "wait for it")

    context
    |> put_in([:threads, name], World.thread_id(context, "subagent"))
    |> put_in([:tasks, context.task_id], context.task_id)
    |> put_in([Access.key(:named_tasks, %{}), name], context.task_id)
  end

  # Its last turn ends, and the report of that end never reaches the caller.
  step "the subagent of {string} has finished with nothing running, queued or waiting",
       %{args: [name]} = context do
    child = World.thread_id(context, name)
    losing_report(child, fn -> end_turn(context, "Fixed all 3.") end)
    World.await_runs(context, name, ["completed", "completed"])
    assert HalC2.Orchestration.Delegation.quiet?(World.state(context, name))
    context
  end

  step "{string} still shows as running on {string}", %{args: [name, parent]} = context do
    assert context.task_parent == parent
    assert named_task(context, name)["status"] == "running"
    context
  end

  step "the agent in {string} also delegated task {string}, whose subagent is still working",
       %{args: [parent, name]} = context do
    context = named_tasks(context, parent, [name])
    World.await_runs(context, name, ["running"])
    assert named_task(context, name)["status"] == "running"
    context
  end

  # The Stop a client's Stop button sends.
  defp press_stop(context, parent) do
    HalC2.Orchestration.dispatch(%{
      "type" => "run.interrupt",
      "threadId" => World.thread_id(context, parent),
      "stopDelegated" => true
    })

    context
  end

  step "an agent interrupts the run of {string} with hal_c2_thread_interrupt",
       %{args: [parent]} = context do
    interrupt_by_agent(context, parent)
    World.await_runs(context, parent, ["completed", "interrupted"])
    context
  end

  defp interrupt_by_agent(context, parent) do
    assert {:ok, %{"interrupted" => true}} =
             World.mcp_tool(context, parent, "hal_c2_thread_interrupt", %{
               "threadId" => World.thread_id(context, parent)
             })
  end

  step "the subagent of {string} keeps working", %{args: [name]} = context do
    task_id = context.named_tasks[name]
    child = World.state(context, name)
    assert StreamState.list(child, "run") |> Enum.map(& &1["status"]) == ["running"]

    assert StreamState.get(World.state(context, context.task_parent), "subagent")[task_id][
             "status"
           ] == "running"

    context
  end

  # --- what the agent is told -------------------------------------------------------

  step "an agent reads the description of delegate_task", context do
    tool = Enum.find(HalC2.Mcp.Tools.list(), &(&1["name"] == "delegate_task"))
    Map.put(context, :read_tool, tool)
  end

  step "it says to leave the access mode inherited unless the user asks for a supervised subagent",
       context do
    assert runtime_mode_text(context) =~
             ~r/Leave it inherited unless the user asks for a supervised subagent/

    context
  end

  step "that a supervised subagent waits for a person on each action that needs approval",
       context do
    assert runtime_mode_text(context) =~
             ~r/supervised subagent .* waits for a person on each action that needs approval/

    context
  end

  step "that a narrower mode is not a read-only switch, so a limit belongs in the task itself",
       context do
    assert runtime_mode_text(context) =~ ~r/not a read-only switch: .* in the task itself/
    context
  end

  defp runtime_mode_text(context),
    do: context.read_tool["inputSchema"]["properties"]["runtimeMode"]["description"]

  # Upstream #25359: what an agent reads before it delegates, the instructions and every
  # tool it is given.
  step "the user asks an agent for 20 workers on the same model", context do
    texts =
      [HalC2.Mcp.instructions(false), HalC2.Mcp.instructions(true)] ++
        Enum.map(HalC2.Mcp.Tools.list(), &JSON.encode!/1)

    Map.put(context, :agent_reads, texts)
  end

  step "nothing in the instructions given to the agent limits it to one delegated task per model",
       context do
    limit = ~r/\bone (child|task|worker|subagent|delegat\w*)\b[^.]*\bper (named )?model\b/i
    for text <- context.agent_reads, do: refute(text =~ limit)
    context
  end

  # --- a finished task's answer (upstream #19759) -----------------------------------

  step "the agent in {string} delegated a task that finished with its answer",
       %{args: [caller]} = context do
    context = delegate(context, caller, %{"mode" => "async", "task" => "say Found 3 bugs"})
    await_task(context, &(&1["status"] == "completed"))
    context
  end

  step "the answer is given once, not again as the latest answer", context do
    assert {:ok, %{"summary" => "Found 3 bugs"} = status} = context.mcp_result
    refute Map.has_key?(status, "latestAnswer")
    context
  end

  step "a later answer that differs from the result is still given", context do
    World.send_turn(context, "subagent", "say Fixed them")
    World.await_runs(context, "subagent", ["completed", "completed"])

    assert {:ok, %{"summary" => "Found 3 bugs", "latestAnswer" => "Fixed them"}} =
             status(context)

    context
  end

  # Whether `run` of `parent` is a delegated-result wake.
  defp wake_run?(context, parent, run) do
    message = StreamState.get(World.state(context, parent), "message")[run["userMessageId"]]
    message != nil and get_in(message, ["delegatedCompletion", "taskIds"]) != nil
  end

  # --- backlog: wakes ------------------------------------------------------------------

  # Ends the task `name`'s child with an answer the fake Codex keeps waiting on ("wait"),
  # then the caller's own turn, so the caller's wake for it starts and stays running.
  defp in_wake(context, parent, name) do
    task_id = context.named_tasks[name]
    World.await_runs(context, name, ["running"])
    World.send_turn(context, name, "say #{name} done, wait")

    World.await_state(context, parent, fn state ->
      StreamState.get(state, "subagent")[task_id]["status"] == "completed"
    end)

    World.send_turn(context, parent, "say Carrying on")

    state =
      World.await_state(context, parent, fn state ->
        Enum.any?(StreamState.list(state, "run"), &wake_for?(state, &1, task_id, "running"))
      end)

    run = Enum.find(StreamState.list(state, "run"), &wake_for?(state, &1, task_id, "running"))
    Map.put(context, :wake_run, run)
  end

  defp wake_for?(state, run, task_id, status) do
    message = StreamState.get(state, "message")[run["userMessageId"]] || %{}

    run["status"] == status and
      task_id in (get_in(message, ["delegatedCompletion", "taskIds"]) || [])
  end

  # --- an agent's stop (upstream #33420) ---------------------------------------------------------

  step "the agent of {string} stops the run of {string} with the reason {string}",
       %{args: [caller, target, reason]} = context do
    context = World.running_turn(context, target)
    stopped = context.running
    context = World.running_turn(context, caller)

    assert {:ok, %{"interrupted" => true}} =
             World.mcp_tool(context, caller, "hal_c2_thread_interrupt", %{
               "threadId" => World.thread_id(context, target),
               "reason" => reason
             })

    World.await_runs(context, target, ["interrupted"])
    Map.put(context, :stopped_run, stopped)
  end

  # What a client shows of the run: its items in the thread's timeline.
  step "the user looks at the run of {string}", %{args: [target]} = context do
    {items, context} = World.timeline(context, target)
    Map.put(context, :seen, Enum.filter(items, &(&1["runId"] == context.stopped_run)))
  end

  step "it says an agent stopped it, with the reason {string}", %{args: [reason]} = context do
    message = "Stopped by an agent: #{reason}"
    assert [_] = Enum.filter(context.seen, &(&1["message"] == message))
    context
  end

  step "it does not say the user stopped it", context do
    refute inspect(context.seen, limit: :infinity) =~ ~r/by (the )?user/i
    context
  end

  # --- a wake its caller's user restarts (upstream #33469) -----------------------------

  # "two" ends while the wake for "one" is with the caller, so its result waits for that
  # wake to end.
  step "two children of a thread have finished and the parent is being woken with their results",
       context do
    context =
      context
      |> named_tasks("parent", ["one", "two"])
      |> in_wake("parent", "one")
      |> complete_named("two")

    assert named_task(context, "two")["completionDelivery"]["state"] == "pending"
    context
  end

  step "the user steers the parent while the wake restarts", context do
    context =
      World.dispatch_message(context, "parent", "say On to the release", %{
        "deliveryIntent" => "restart"
      })

    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    wake = context.wake_run["id"]

    World.await_state(context, "parent", fn state ->
      StreamState.get(state, "run")[wake]["status"] == "interrupted"
    end)

    context
  end

  # Once each, in what Codex was sent.
  step "the parent still receives both children's results", context do
    await_delivered(context, "parent", context.named_tasks["two"])

    World.await_state(context, "parent", fn state ->
      not Enum.any?(
        StreamState.list(state, "run"),
        &(&1["status"] in ~w(queued starting running))
      )
    end)

    sent =
      for method <- ["turn/start", "turn/steer"],
          %{"input" => input} <- World.codex_requests(context, method),
          do: Enum.map_join(input, "\n", &(&1["text"] || ""))

    assert Enum.any?(sent, &(&1 =~ "On to the release"))

    for name <- ["one", "two"] do
      result = ~s(<delegated_task_result taskId="#{context.named_tasks[name]}")
      assert [text] = Enum.filter(sent, &(&1 =~ result))
      assert text =~ "#{name} done"
    end

    context
  end

  # Delegates one task per name; each child thread and task is kept under its name.
  defp named_tasks(context, caller, names, input \\ %{}) do
    Enum.reduce(names, context, fn name, context ->
      title = input["title"] || "where are we with #{name}"

      context =
        delegate(
          context,
          caller,
          Map.merge(%{"mode" => "async", "title" => title}, Map.delete(input, "title"))
        )

      context
      |> put_in([:threads, name], context.threads["subagent"])
      |> put_in([Access.key(:named_tasks, %{}), name], context.task_id)
    end)
  end

  defp named_task(context, name) do
    StreamState.get(World.state(context, context.task_parent), "subagent")[
      context.named_tasks[name]
    ]
  end

  defp wake_messages(context, parent) do
    Enum.filter(
      messages(context, parent),
      &(get_in(&1, ["delegatedCompletion", "taskIds"]) != nil)
    )
  end

  defp await_wake(context, parent, fun) do
    World.await_state(context, parent, fn state ->
      Enum.any?(
        StreamState.list(state, "message"),
        &(get_in(&1, ["delegatedCompletion", "taskIds"]) != nil and fun.(&1))
      )
    end)

    Enum.find(wake_messages(context, parent), fun)
  end

  # Ends the named task's child the way its ending says, and waits for the task.
  defp end_named(context, name, ending) do
    task_id = context.named_tasks[name]

    case ending do
      "complete" ->
        complete_named(context, name)

      "fail" ->
        World.await_runs(context, name, ["running"])
        {_pid, runtime} = World.codex_runtime(context, name)

        World.codex_notify(context, name, "turn/completed", %{
          "threadId" => runtime.native_thread_id,
          "turn" => %{
            "id" => runtime.turn.native_turn_id,
            "status" => "failed",
            "error" => %{"message" => "the turn failed"}
          }
        })

        World.await_state(context, context.task_parent, fn state ->
          StreamState.get(state, "subagent")[task_id]["status"] == "failed"
        end)

        context

      "stop" ->
        {:ok, _} =
          HalC2.Orchestration.dispatch(%{
            "type" => "run.interrupt",
            "threadId" => World.thread_id(context, name)
          })

        World.await_state(context, context.task_parent, fn state ->
          StreamState.get(state, "subagent")[task_id]["status"] in ["interrupted", "cancelled"]
        end)

        context
    end
  end

  step "the turn of {string} ended while a task titled {string} were still working",
       %{args: [parent, title]} = context do
    context = named_tasks(context, parent, ["one"], %{"title" => title})
    World.send_turn(context, parent, "say Carrying on")
    World.await_runs(context, parent, ["completed"])
    context
  end

  step "the turn of {string} ended while a task with no title were still working",
       %{args: [parent]} = context do
    context = named_tasks(context, parent, ["one"], %{"title" => ""})
    World.send_turn(context, parent, "say Carrying on")
    World.await_runs(context, parent, ["completed"])
    context
  end

  step "the turn of {string} ended while three tasks were still working",
       %{args: [parent]} = context do
    context = named_tasks(context, parent, ["one", "two", "three"])
    World.send_turn(context, parent, "say Carrying on")
    World.await_runs(context, parent, ["completed"])
    context
  end

  # The parent is busy with a held turn while the tasks end, so their results
  # gather in one queued wake; ending that turn wakes it for them together.
  defp finish_and_wake(context, parent, endings) do
    context = World.send_turn(context, parent, "wait for it")
    World.await_runs(context, parent, ["completed", "running"])

    context =
      Enum.reduce(endings, context, fn {name, ending}, context ->
        end_named(context, name, ending)
      end)

    World.send_turn(context, parent, "say Carrying on")
    context
  end

  step "the task completes and {string} is woken for it", %{args: [parent]} = context do
    finish_and_wake(context, parent, [{"one", "complete"}])
  end

  step "the task fails and {string} is woken for it", %{args: [parent]} = context do
    finish_and_wake(context, parent, [{"one", "fail"}])
  end

  step "the task is cancelled or interrupted and {string} is woken for it",
       %{args: [parent]} = context do
    finish_and_wake(context, parent, [{"one", "stop"}])
  end

  step "all three complete and {string} is woken for it", %{args: [parent]} = context do
    finish_and_wake(context, parent, [
      {"one", "complete"},
      {"two", "complete"},
      {"three", "complete"}
    ])
  end

  step "two complete and one is cancelled and {string} is woken for it",
       %{args: [parent]} = context do
    finish_and_wake(context, parent, [{"one", "complete"}, {"two", "complete"}, {"three", "stop"}])
  end

  step "one fails and one is cancelled and {string} is woken for it",
       %{args: [parent]} = context do
    finish_and_wake(context, parent, [{"one", "fail"}, {"two", "stop"}, {"three", "complete"}])
  end

  step "the timeline of {string} shows a delegated task notification reading {string}",
       %{args: [parent, summary]} = context do
    message = await_wake(context, parent, &(get_in(&1, ["notification", "summary"]) == summary))
    assert message["notification"]["summary"] == summary
    Map.put(context, :wake_message, message)
  end

  step "the notification's outcome is {string}", %{args: [outcome]} = context do
    assert context.wake_message["notification"]["outcome"] == outcome
    context
  end

  # A task started by command, as a client starts one, with the given wake policy.
  defp request_delegated(context, parent, fields) do
    [run] = World.runs(context, parent)
    thread = World.thread(context, parent)

    {reply, context} =
      World.dispatch(
        context,
        Map.merge(
          %{
            "type" => "delegated_task.request",
            "parentThreadId" => thread["id"],
            "parentRunId" => run["id"],
            "parentNodeId" => run["rootNodeId"],
            "task" => "wait for it",
            "modelSelection" => thread["modelSelection"],
            "runtimeMode" => thread["runtimeMode"],
            "interactionMode" => thread["interactionMode"]
          },
          fields
        )
      )

    assert {:ok, _} = reply
    context |> Map.put(:task, "wait for it") |> await_child(parent)
  end

  step "the agent in {string} delegated a task that wakes it only once it is idle",
       %{args: [caller]} = context do
    request_delegated(context, caller, %{"completionWake" => "settled_only"})
  end

  step "the subagent completes while the turn of {string} is still running",
       %{args: [parent]} = context do
    assert Enum.any?(World.runs(context, parent), &(&1["status"] == "running"))
    context = Map.put(context, :parent_runs_before, World.runs(context, parent))
    complete(context, "Done")
  end

  step "{string} is not woken and nothing is queued for it", %{args: [parent]} = context do
    assert [%{"status" => "running"}] = World.runs(context, parent)
    assert wake_messages(context, parent) == []
    context
  end

  step "the result can be read from the task's status", context do
    assert {:ok, %{"summary" => summary}} = status(context)
    assert summary in ["Done", "three done"]
    context
  end

  step "{string} runs on a provider that can take messages mid-turn",
       %{args: [parent]} = context do
    # OpenCode takes a message mid-turn as its next prompt; Claude would cancel its
    # pending tools (Upstream #15892).
    selection = %{"instanceId" => "opencode", "model" => "openai/gpt-4.1"}

    context =
      World.launch_titled(context, parent, nil, "wait for it", %{"modelSelection" => selection})

    World.await_runs(context, parent, ["running"])
    [run] = World.runs(context, parent)
    Map.put(context, :parent_run, run["id"])
  end

  step "{string} runs on a provider that cannot take messages mid-turn",
       %{args: [parent]} = context do
    # The background's Codex parent: its delegated results queue behind the turn.
    [run] = World.runs(context, parent)
    Map.put(context, :parent_run, run["id"])
  end

  step "the agent in {string} delegated a task that always wakes it",
       %{args: [caller]} = context do
    delegate(context, caller, %{
      "mode" => "async",
      "target" => %{"providerInstanceId" => "codex"}
    })
  end

  step "the wake message joins the running turn", context do
    parent = context.task_parent
    message = await_wake(context, parent, &(&1["runId"] == context.parent_run))
    assert message["runId"] == context.parent_run
    assert length(World.runs(context, parent)) == 1
    context
  end

  step "the wake message waits in the queue behind the running turn", context do
    parent = context.task_parent
    message = await_wake(context, parent, fn _ -> true end)

    assert [%{"id" => running, "status" => "running"}, %{"status" => "queued"} = queued] =
             World.runs(context, parent)

    assert running == context.parent_run
    assert queued["userMessageId"] == message["id"]
    context
  end

  step "the running turn is never interrupted or restarted for it", context do
    run =
      Enum.find(World.runs(context, context.task_parent), &(&1["id"] == context.parent_run))

    assert run["status"] == "running"
    context
  end

  step "a wake for the finished task {string} of {string} is queued behind a running turn",
       %{args: [name, parent]} = context do
    context = named_tasks(context, parent, ["one", "two"])
    context = complete_named(context, name)
    assert {_run, _message} = queued_wake!(context, parent)
    context
  end

  defp queued_wake!(context, parent) do
    state =
      World.await_state(context, parent, fn state ->
        messages = StreamState.get(state, "message")

        Enum.any?(StreamState.list(state, "run"), fn run ->
          run["status"] == "queued" and
            get_in(messages, [run["userMessageId"], "delegatedCompletion", "taskIds"]) != nil
        end)
      end)

    messages = StreamState.get(state, "message")

    Enum.find_value(StreamState.list(state, "run"), fn run ->
      message = messages[run["userMessageId"]]

      if (run["status"] == "queued" and message) &&
           get_in(message, ["delegatedCompletion", "taskIds"]) != nil,
         do: {run, message}
    end)
  end

  step "task {string} of the same turn finishes", %{args: [name]} = context do
    complete_named(context, name)
  end

  step "no second wake is queued", context do
    assert length(wake_messages(context, context.task_parent)) == 1
    context
  end

  step "the queued wake now names {string} and {string}", %{args: [one, two]} = context do
    {_run, message} = queued_wake!(context, context.task_parent)

    assert MapSet.new(message["delegatedCompletion"]["taskIds"]) ==
             MapSet.new([context.named_tasks[one], context.named_tasks[two]])

    context
  end

  step "{string} is running the turn that woke it for task {string}",
       %{args: [parent, name]} = context do
    # Titled with "wait", which the fake Codex holds the wake turn on.
    context = named_tasks(context, parent, ["one", "two", "three"], %{"title" => "wait a while"})

    context = complete_named(context, name)
    World.send_turn(context, parent, "say Carrying on")

    World.await_state(context, parent, fn state ->
      messages = StreamState.get(state, "message")

      Enum.any?(StreamState.list(state, "run"), fn run ->
        run["status"] == "running" and
          get_in(messages, [run["userMessageId"], "delegatedCompletion", "taskIds"]) != nil
      end)
    end)

    context
  end

  step "tasks {string} and {string} of the same original turn finish",
       %{args: [one, two]} = context do
    context |> complete_named(one) |> complete_named(two)
  end

  step "they are not added to the running wake", context do
    [message] = wake_messages(context, context.task_parent)
    assert message["delegatedCompletion"]["taskIds"] == [context.named_tasks["one"]]
    Map.put(context, :first_wake_id, message["id"])
  end

  step "when that turn ends {string} is woken once more, for {string} and {string} together",
       %{args: [parent, one, two]} = context do
    World.send_turn(context, parent, "say Carrying on")

    message =
      await_wake(
        context,
        parent,
        &(&1["id"] != context.first_wake_id and
            MapSet.new(&1["delegatedCompletion"]["taskIds"]) ==
              MapSet.new([context.named_tasks[one], context.named_tasks[two]]))
      )

    assert message
    assert length(wake_messages(context, parent)) == 2
    context
  end

  # Four tasks; "one" and "two" each woke the caller, the second once the first wake
  # had ended, and the caller is idle again.
  step "the tasks of one turn of {string} already woke it twice", %{args: [parent]} = context do
    context = named_tasks(context, parent, ["one", "two", "three", "four"])
    context = complete_named(context, "one")
    World.send_turn(context, parent, "say Carrying on")
    await_wakes(context, parent, ["one"])
    context = complete_named(context, "two")
    [wake] = await_wakes(context, parent, ["two"])
    assert length(wake_messages(context, parent)) == 2
    Map.put(context, :last_wake, wake)
  end

  # Each lands with the caller idle, once the wake before it has ended.
  step "{string} and then {string} finish, each after the wake before it ended",
       %{args: names} = context do
    Enum.reduce(names, context, fn name, context ->
      context = complete_named(context, name)
      await_wakes(context, context.task_parent, [name])
      context
    end)
  end

  step "{string} is woken four times, once for each task", %{args: [parent]} = context do
    wakes = wake_messages(context, parent)
    assert length(wakes) == 4

    assert Enum.map(wakes, & &1["delegatedCompletion"]["taskIds"]) ==
             Enum.map(~w(one two three four), &[context.named_tasks[&1]])

    context
  end

  step "a wake for task {string} is queued", %{args: [name]} = context do
    {_run, message} = queued_wake!(context, context.task_parent)
    assert message["delegatedCompletion"]["taskIds"] == [context.named_tasks[name]]
    context
  end

  step "{string} was archived by an earlier MC while the task was still working",
       %{args: [parent]} = context do
    context = end_caller_turn(context, parent)
    archived_by_earlier_mc(context, parent)
    context
  end

  step "{string} was deleted while the task was still working", %{args: [parent]} = context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.delete",
        "threadId" => World.thread_id(context, parent)
      })

    context
  end

  step "{string} is not woken and no message is added to it", %{args: [parent]} = context do
    assert wake_messages(context, parent) == []
    assert result_messages(context, parent) == []
    context
  end

  step "the task's delivery is {string}", %{args: [delivery]} = context do
    await_task(context, &(&1["completionDelivery"]["state"] == delivery))
    context
  end

  step "the result can still be read from the task's status", context do
    assert {:ok, %{"summary" => "Done", "status" => "completed"}} = status(context)
    context
  end

  # One of the two has already finished, so a wake for it is queued when the user
  # stops the turn; the other is still working.
  step "the agent in {string} delegated tasks {string} and {string} without waiting",
       %{args: [caller, one, two]} = context do
    context = named_tasks(context, caller, [one, two])
    context = complete_named(context, one)
    assert {_run, _message} = queued_wake!(context, caller)
    context
  end

  step "the turn of {string} is cut off by an agent with hal_c2_thread_interrupt",
       %{args: [parent]} = context do
    [%{"id" => run_id} | _] =
      Enum.filter(World.runs(context, parent), &(&1["status"] == "running"))

    interrupt_by_agent(context, parent)
    await_cut_off(context, parent, run_id)
  end

  step "the turn of {string} is cut off by the user's message sent to go in at once",
       %{args: [parent]} = context do
    [%{"id" => run_id} | _] =
      Enum.filter(World.runs(context, parent), &(&1["status"] == "running"))

    assert {{:ok, _}, context} =
             World.dispatch(context, %{
               "type" => "message.dispatch",
               "commandId" => "command:urgent",
               "threadId" => World.thread_id(context, parent),
               "messageId" => "message:urgent",
               "text" => "say Turning round",
               "attachments" => [],
               "dispatchMode" => %{"type" => "restart_active", "targetRunId" => run_id}
             })

    await_cut_off(context, parent, run_id)
  end

  step "the turn of {string} is cut off by a client's interrupt that leaves tasks going",
       %{args: [parent]} = context do
    [%{"id" => run_id} | _] =
      Enum.filter(World.runs(context, parent), &(&1["status"] == "running"))

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, parent)
      })

    await_cut_off(context, parent, run_id)
  end

  defp await_cut_off(context, parent, run_id) do
    World.await_state(
      context,
      parent,
      &(StreamState.get(&1, "run")[run_id]["status"] == "interrupted")
    )

    context
  end

  step "{string} is woken once for {string}", %{args: [parent, name]} = context do
    woken_once(context, parent, name)
  end

  step "once {string} finishes, {string} is woken once for {string}",
       %{args: [name, parent, name]} = context do
    context |> complete_named(name) |> woken_once(parent, name)
  end

  # A turn of the caller's started with the task's result, and no other message has it.
  defp woken_once(context, parent, name) do
    task_id = context.named_tasks[name]

    World.await_state(context, parent, fn state ->
      state
      |> StreamState.list("run")
      |> Enum.any?(fn run ->
        Enum.any?(~w(running completed), &wake_for?(state, run, task_id, &1))
      end)
    end)

    assert [_] =
             Enum.filter(
               wake_messages(context, parent),
               &(task_id in &1["delegatedCompletion"]["taskIds"])
             )

    context
  end

  step "{string} is not woken for either", %{args: [parent]} = context do
    World.await_state(context, parent, fn state ->
      tasks = StreamState.get(state, "subagent")

      Enum.all?(context.named_tasks, fn {_name, task_id} ->
        tasks[task_id]["completionDelivery"]["state"] == "disposed"
      end)
    end)

    refute Enum.any?(
             World.runs(context, parent),
             &(&1["status"] in ["queued", "running", "completed"] and
                 wake_run?(context, parent, &1))
           )

    context
  end

  # --- interrupting and stopping a wake turn ------------------------------------------

  step "{string} is in the wake turn for the completion of {string}",
       %{args: [parent, name]} = context do
    in_wake(context, parent, name)
  end

  step "{string} is in the wake turn for the completion of {string} while {string} still works",
       %{args: [parent, name, other]} = context do
    context |> named_tasks(parent, [name, other]) |> in_wake(parent, name)
  end

  step "{string} was woken to hear that task {string} finished",
       %{args: [parent, name]} = context do
    context |> named_tasks(parent, [name]) |> in_wake(parent, name)
  end

  step "during that wake it delegated task {string} without waiting",
       %{args: [name]} = context do
    context = named_tasks(context, context.task_parent, [name])
    assert named_task(context, name)["runId"] == context.wake_run["id"]
    context
  end

  # A sibling that ends while the wake runs waits for it to end (`flush_pending/1`).
  step "{string} finished before the interrupt", %{args: [name]} = context do
    context = complete_named(context, name)
    assert named_task(context, name)["completionDelivery"]["state"] == "pending"
    context
  end

  step "{string} finishes after the interrupt", %{args: [name]} = context do
    Map.put(context, :after_interrupt, name)
  end

  # An interrupt that is not the user's Stop: the subagents keep working.
  step "the user interrupts the wake turn", context do
    parent = context.task_parent

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, parent),
        "runId" => context.wake_run["id"]
      })

    World.await_state(context, parent, fn state ->
      StreamState.get(state, "run")[context.wake_run["id"]]["status"] == "interrupted"
    end)

    case context[:after_interrupt] do
      nil -> context
      name -> complete_named(context, name)
    end
  end

  # A later wake carries the result, and starts as the interrupted one ends.
  step "{string} is woken again for {string}", %{args: [parent, name]} = context do
    task_id = context.named_tasks[name]

    state =
      World.await_state(context, parent, fn state ->
        Enum.any?(StreamState.list(state, "message"), fn message ->
          task_id in (get_in(message, ["delegatedCompletion", "taskIds"]) || []) and
            message["id"] != context.wake_run["userMessageId"]
        end)
      end)

    [message] =
      Enum.filter(
        StreamState.list(state, "message"),
        &(task_id in (get_in(&1, ["delegatedCompletion", "taskIds"]) || []))
      )

    World.await_state(context, parent, fn state ->
      Enum.any?(
        StreamState.list(state, "run"),
        &(&1["userMessageId"] == message["id"] and &1["status"] in ~w(running completed))
      )
    end)

    assert named_task(context, name)["completionDelivery"]["state"] in [
             "delivered",
             "acknowledged"
           ]

    context
  end

  step "{string} is not delivered again", %{args: [name]} = context do
    task_id = context.named_tasks[name]

    assert [_] =
             Enum.filter(
               wake_messages(context, context.task_parent),
               &(task_id in &1["delegatedCompletion"]["taskIds"])
             )

    context
  end

  # The task ended, by its own answer or by the Stop, and no wake carries it.
  step "{string} is not woken for {string}", %{args: [parent, name]} = context do
    task_id = context.named_tasks[name]

    World.await_state(context, context.task_parent, fn state ->
      StreamState.get(state, "subagent")[task_id]["status"] in ~w(completed failed cancelled)
    end)

    assert named_task(context, name)["completionDelivery"]["state"] == "disposed"

    refute Enum.any?(
             wake_messages(context, parent),
             &(task_id in &1["delegatedCompletion"]["taskIds"])
           )

    context
  end

  step "the result of {string} can still be read, and that {string} was cancelled",
       %{args: [one, two]} = context do
    [finished, stopped] =
      for name <- [one, two] do
        input = %{"taskId" => context.named_tasks[name]}
        {:ok, status} = World.mcp_tool(context, context.task_parent, "task_status", input)
        status
      end

    assert finished["status"] == "completed"
    assert finished["summary"] =~ "#{one} done"
    assert finished["workState"] == "result_available"
    assert stopped["status"] == "cancelled"
    context
  end

  step "a wake already queued for that turn is cancelled", context do
    parent = context.task_parent
    [message] = wake_messages(context, parent)
    run = Enum.find(World.runs(context, parent), &(&1["userMessageId"] == message["id"]))
    assert run["status"] == "cancelled"
    context
  end

  step "a wake for the finished tasks {string} and {string} of {string} is queued",
       %{args: [one, two, parent]} = context do
    context = named_tasks(context, parent, [one, two])
    context = context |> complete_named(one) |> complete_named(two)
    {_run, message} = queued_wake!(context, parent)

    assert MapSet.new(message["delegatedCompletion"]["taskIds"]) ==
             MapSet.new([context.named_tasks[one], context.named_tasks[two]])

    context
  end

  defp delivery_for(context, task_id, action) do
    [run | _] = World.runs(context, context.task_parent)

    command = %{
      "type" => "delegated_task.completion-delivery.#{action}",
      "parentThreadId" => World.thread_id(context, context.task_parent),
      "taskId" => task_id
    }

    command =
      if action == "acknowledge",
        do: Map.put(command, "observedByRunId", run["id"]),
        else: command

    {reply, context} = World.dispatch(context, command)
    assert {:ok, _} = reply
    context
  end

  step "the agent acknowledges the result of {string}", %{args: [name]} = context do
    delivery_for(context, context.named_tasks[name], "acknowledge")
  end

  step "the agent acknowledges the results of both tasks", context do
    context
    |> delivery_for(context.named_tasks["one"], "acknowledge")
    |> delivery_for(context.named_tasks["two"], "acknowledge")
  end

  step "the agent disposes the delivery of both tasks", context do
    context
    |> delivery_for(context.named_tasks["one"], "dispose")
    |> delivery_for(context.named_tasks["two"], "dispose")
  end

  step "the queued wake names only {string}", %{args: [name]} = context do
    {_run, message} = queued_wake!(context, context.task_parent)
    assert message["delegatedCompletion"]["taskIds"] == [context.named_tasks[name]]
    context
  end

  step "the queued wake is cancelled and never runs", context do
    parent = context.task_parent
    [message] = wake_messages(context, parent)

    World.await_state(context, parent, fn state ->
      Enum.any?(
        StreamState.list(state, "run"),
        &(&1["userMessageId"] == message["id"] and &1["status"] == "cancelled")
      )
    end)

    context
  end

  # --- backlog: delivery commands, wake policy, results, native subagents ----------------

  # A "parent" thread on Claude with its turn running, for provider-started work.
  defp claude_parent(context, fields \\ %{}) do
    selection = %{"instanceId" => "claudeAgent", "model" => "claude-sonnet-4-6"}

    context =
      World.launch_titled(
        context,
        "parent",
        nil,
        "wait for it",
        Map.merge(%{"modelSelection" => selection}, fields)
      )

    World.await_runs(context, "parent", ["running"])
    context
  end

  # Claude starts a subagent of its own in "parent" (an Agent tool call and its
  # task_started), as the existing Claude steps drive it. Keeps the newest
  # provider-native subagent and its child thread in the context.
  defp start_native(context, suffix, input, started) do
    before =
      context
      |> World.state("parent")
      |> StreamState.list("subagent")
      |> Enum.map(& &1["id"])

    claude_says(context, "parent", [
      claude_tool_use(nil, "agent-#{suffix}", "Agent", input),
      Map.merge(
        %{
          "type" => "system",
          "subtype" => "task_started",
          "task_id" => "task-agent-#{suffix}",
          "tool_use_id" => "agent-#{suffix}",
          "task_type" => "local_agent"
        },
        started
      )
    ])

    state =
      World.await_state(context, "parent", fn state ->
        Enum.any?(
          StreamState.list(state, "subagent"),
          &(&1["origin"] == "provider_native" and &1["id"] not in before)
        )
      end)

    native =
      state
      |> StreamState.list("subagent")
      |> Enum.filter(&(&1["origin"] == "provider_native" and &1["id"] not in before))
      |> List.last()

    context
    |> Map.put(:native, native)
    |> put_in([:threads, "native-child"], native["childThreadId"])
  end

  step "a subagent that the provider of {string} started by itself",
       %{args: [_parent]} = context do
    context = claude_parent(context)
    start_native(context, "own", %{"prompt" => "Fan out"}, %{"prompt" => "Fan out"})
  end

  defp try_delivery_command(context, command) do
    {reply, context} = World.dispatch(context, command)
    context |> Map.put(:command_reply, reply) |> Map.put(:reply, reply)
  end

  step "a client tries to acknowledge its completion delivery for that subagent", context do
    try_delivery_command(context, %{
      "type" => "delegated_task.completion-delivery.acknowledge",
      "parentThreadId" => World.thread_id(context, "parent"),
      "taskId" => context.native["id"],
      "observedByRunId" => nil
    })
  end

  step "a client tries to dispose its completion delivery for that subagent", context do
    try_delivery_command(context, %{
      "type" => "delegated_task.completion-delivery.dispose",
      "parentThreadId" => World.thread_id(context, "parent"),
      "taskId" => context.native["id"]
    })
  end

  step "a client tries to change its wake policy for that subagent", context do
    try_delivery_command(context, %{
      "type" => "delegated_task.wake-policy",
      "parentThreadId" => World.thread_id(context, "parent"),
      "taskId" => context.native["id"],
      "completionWake" => "always"
    })
  end

  step "the agent in {string} delegated task {string} that always wakes it",
       %{args: [caller, name]} = context do
    named_tasks(context, caller, [name])
  end

  step "the wake policy of {string} is set to always again", %{args: [name]} = context do
    context =
      try_delivery_command(context, %{
        "type" => "delegated_task.wake-policy",
        "parentThreadId" => World.thread_id(context, context.task_parent),
        "taskId" => context.named_tasks[name],
        "completionWake" => "always"
      })

    Map.update!(context, :reply, &rename_reply(&1, context.named_tasks[name], name))
  end

  # The refusal's ids in the names the scenario gives them, for the common
  # "the command fails with {string}" step (which reads `context.reply`).
  defp rename_reply(value, id, name) when is_binary(value),
    do: String.replace(value, id, name)

  defp rename_reply(value, id, name) when is_tuple(value),
    do: value |> Tuple.to_list() |> Enum.map(&rename_reply(&1, id, name)) |> List.to_tuple()

  defp rename_reply(value, id, name) when is_list(value),
    do: Enum.map(value, &rename_reply(&1, id, name))

  defp rename_reply(value, id, name) when is_map(value),
    do: Map.new(value, fn {k, v} -> {k, rename_reply(v, id, name)} end)

  defp rename_reply(value, _id, _name), do: value

  step "a task of {string} that wakes it only once idle finished while its turn was running",
       %{args: [parent]} = context do
    context = request_delegated(context, parent, %{"completionWake" => "settled_only"})
    context = complete(context, "Done")
    assert task(context)["completionDelivery"]["state"] == "acknowledged"
    context
  end

  step "the turn of {string} is still running", %{args: [parent]} = context do
    assert Enum.any?(World.runs(context, parent), &(&1["status"] == "running"))
    picked = World.thread(context, parent)["modelSelection"]
    Map.update(context, :picked_models, %{parent => picked}, &Map.put(&1, parent, picked))
  end

  step "the turn of {string} has ended", %{args: [parent]} = context do
    World.send_turn(context, parent, "say Carrying on")
    World.await_runs(context, parent, ["completed"])
    context
  end

  step "the task's wake policy is changed to always", context do
    {reply, context} = World.dispatch(context, wake_command(context, "always"))
    assert {:ok, _} = reply
    context
  end

  step "the result is delivered to {string} now", %{args: [parent]} = context do
    await_task(context, &(&1["completionDelivery"]["state"] == "delivered"))
    assert await_wake(context, parent, fn _ -> true end)["text"] =~ "\nDone\n"
    context
  end

  step "no wake is sent and the result stays readable from the task's status", context do
    assert wake_messages(context, context.task_parent) == []
    assert {:ok, %{"summary" => "Done"}} = status(context)
    context
  end

  defp request_command(context, parent, run) do
    thread = World.thread(context, parent)

    %{
      "type" => "delegated_task.request",
      "parentThreadId" => thread["id"],
      "parentRunId" => run["id"],
      "parentNodeId" => run["rootNodeId"],
      "task" => "wait for it",
      "modelSelection" => thread["modelSelection"],
      "runtimeMode" => thread["runtimeMode"],
      "interactionMode" => thread["interactionMode"]
    }
  end

  step "a client requests a delegated task for a run that already ended of {string}",
       %{args: [parent]} = context do
    [run] = World.runs(context, parent)
    World.send_turn(context, parent, "say Carrying on")
    World.await_runs(context, parent, ["completed"])
    try_delivery_command(context, request_command(context, parent, run))
  end

  step "a client requests a delegated task for the active run and a node that is not part of it of {string}",
       %{args: [parent]} = context do
    [run] = World.runs(context, parent)

    try_delivery_command(
      context,
      Map.put(request_command(context, parent, run), "parentNodeId", "node:not-in-run")
    )
  end

  step ~r/^the command fails saying (?<reason>the parent run is not active|the parent node is not part of the active run|it is not an app-owned task of thread ".+")$/,
       %{args: [reason]} = context do
    assert {:error, _, _} = context.command_reply
    text = inspect(context.command_reply)

    cond do
      reason =~ "app-owned" ->
        assert text =~ "is not an app-owned task of thread"

      reason =~ "node" ->
        assert text =~ "is not part of active run"

      true ->
        assert text =~ "is not active"
    end

    context
  end

  # Ends the subagent's running Codex turn the way `ending` says, with no answer
  # of its own unless the ending gives one first.
  defp end_child(context, ending) do
    context = delegate(context, "parent", %{"mode" => "async"})
    World.await_runs(context, "subagent", ["running"])
    {_pid, runtime} = World.codex_runtime(context, "subagent")
    at = %{"threadId" => runtime.native_thread_id, "turnId" => runtime.turn.native_turn_id}

    case ending do
      "completed" ->
        World.codex_notify(context, "subagent", "turn/completed", %{
          "threadId" => runtime.native_thread_id,
          "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "completed"}
        })

        await_task(context, &(&1["status"] == "completed"))

      "interrupted" ->
        {:ok, _} =
          HalC2.Orchestration.dispatch(%{
            "type" => "run.interrupt",
            "threadId" => World.thread_id(context, "subagent")
          })

        await_task(context, &(&1["status"] == "interrupted"))

      "failed" ->
        message = %{"type" => "agentMessage", "id" => "msg-before-failure", "text" => "Answered"}

        World.codex_notify(
          context,
          "subagent",
          "item/started",
          Map.put(at, "item", %{message | "text" => ""})
        )

        World.codex_notify(
          context,
          "subagent",
          "item/completed",
          Map.put(at, "item", message)
        )

        World.codex_notify(context, "subagent", "error", %{
          "threadId" => runtime.native_thread_id,
          "turnId" => runtime.turn.native_turn_id,
          "willRetry" => true,
          "error" => %{"message" => "Rate limit reached"}
        })

        World.codex_notify(context, "subagent", "turn/completed", %{
          "threadId" => runtime.native_thread_id,
          "turn" => %{
            "id" => runtime.turn.native_turn_id,
            "status" => "failed",
            "error" => %{"message" => "Rate limit reached"}
          }
        })

        await_task(context, &(&1["status"] == "failed"))
    end

    context
  end

  step "the subagent's turn completes without an assistant message", context do
    end_child(context, "completed")
  end

  step "the subagent's turn is interrupted without an assistant message", context do
    end_child(context, "interrupted")
  end

  # --- a failed task keeps its subagent's last word (upstream #34915) -----------------

  # The subagent answers "Answered", then its turn fails with "Rate limit reached".
  step "a delegated child task wrote an assistant message before failing with an error",
       context do
    end_child(context, "failed")
  end

  step "the parent reads or receives the failed task outcome", context do
    Map.merge(context, %{
      mcp_result: status(context),
      failed_message: await_result_message(context, "parent")
    })
  end

  step "the failure result includes both the error and the child's last non-empty assistant message",
       context do
    result = "Rate limit reached\n\nLast assistant message before the task failed:\nAnswered"
    assert task(context)["result"] == result
    assert {:ok, %{"status" => "failed", "summary" => ^result}} = context.mcp_result
    assert context.failed_message["text"] =~ "\n#{result}\n</delegated_task_result>"
    context
  end

  # A second task whose subagent fails at once, without a word.
  step "if the child wrote no assistant message before failing, only the error is returned",
       context do
    context = delegate(context, "parent", %{"mode" => "async", "task" => "fail now"})
    await_task(context, &(&1["status"] == "failed"))
    assert task(context)["result"] == "the turn failed"
    assert {:ok, %{"summary" => "the turn failed"}} = status(context)
    context
  end

  # Codex's weekly window is used up and resets in two hours; the turn fails on it.
  step "the subagent's turn stops on a usage limit that resets in two hours", context do
    context = delegate(context, "parent", %{"mode" => "async"})
    World.await_runs(context, "subagent", ["running"])
    {_pid, runtime} = World.codex_runtime(context, "subagent")
    reset = DateTime.utc_now() |> DateTime.add(2 * 3600, :second) |> DateTime.to_unix()

    World.codex_notify(context, "subagent", "account/rateLimits/updated", %{
      "rateLimits" => %{
        "limitId" => "codex",
        "primary" => %{"usedPercent" => 40, "windowDurationMins" => 300},
        "secondary" => %{
          "usedPercent" => 100,
          "windowDurationMins" => 10_080,
          "resetsAt" => reset
        }
      }
    })

    World.codex_notify(context, "subagent", "error", %{
      "threadId" => runtime.native_thread_id,
      "turnId" => runtime.turn.native_turn_id,
      "willRetry" => false,
      "error" => %{
        "message" => "You've hit your usage limit.",
        "codexErrorInfo" => "usageLimitExceeded"
      }
    })

    World.codex_notify(context, "subagent", "turn/completed", %{
      "threadId" => runtime.native_thread_id,
      "turn" => %{
        "id" => runtime.turn.native_turn_id,
        "status" => "failed",
        "error" => %{"message" => "You've hit your usage limit."}
      }
    })

    await_task(context, &(&1["status"] == "failed"))
    context
  end

  step "the task's result says the usage limit was reached and when it resets", context do
    %{"resetAt" => reset} =
      context
      |> World.entities("subagent", "turn-item")
      |> Enum.find(&(&1["type"] == "error"))
      |> Map.fetch!("failure")

    assert is_binary(reset)
    result = task(context)["result"]

    assert result =~
             ~r/^Usage limit reached: Codex usage limit reached\. The weekly limit resets in /

    assert String.ends_with?(result, "(resets at #{reset})")
    assert await_result_message(context, "parent")["text"] =~ result
    Map.put(context, :limit_result, result)
  end

  step "so does the task's status", context do
    assert {:ok, %{"summary" => summary}} = status(context)
    assert summary == context.limit_result
    context
  end

  step "the task's result reads {string}", %{args: [result]} = context do
    assert task(context)["result"] == result
    context
  end

  step "{string} is titled {string}", %{args: [_thread, title]} = context do
    claude_parent(context, %{"title" => title})
  end

  step "the provider of {string} starts its second subagent with neither a title nor a prompt",
       %{args: [_parent]} = context do
    context =
      start_native(context, "first", %{"prompt" => "First task"}, %{"prompt" => "First task"})

    start_native(context, "second", %{}, %{})
  end

  step "the subagent's thread is titled {string}", %{args: [title]} = context do
    row = World.await_row(context.native["childThreadId"], & &1)
    assert row["title"] == title
    context
  end

  step "the provider of {string} starts a subagent with no title and a prompt of 100 characters",
       %{args: [_parent]} = context do
    prompt = String.duplicate("a", 100)
    context = claude_parent(context)
    context = start_native(context, "long", %{"prompt" => prompt}, %{"prompt" => prompt})
    Map.put(context, :long_prompt, prompt)
  end

  step "the subagent's thread is titled with the prompt's first 69 characters followed by {string}",
       %{args: [suffix]} = context do
    row = World.await_row(context.native["childThreadId"], & &1)
    assert row["title"] == String.slice(context.long_prompt, 0, 69) <> suffix
    context
  end

  # The prompt's 69th and 70th UTF-16 units are the emoji's surrogate pair, so a cut
  # at 69 units would fall through it.
  step "the provider of {string} starts a subagent with no title and a prompt with an emoji where the cut falls",
       %{args: [_parent]} = context do
    prompt = String.duplicate("a", 68) <> "🔥" <> String.duplicate("b", 30)
    context = claude_parent(context)
    start_native(context, "emoji", %{"prompt" => prompt}, %{"prompt" => prompt})
  end

  step "the subagent's title is cut before the emoji, not through it, and followed by {string}",
       %{args: [suffix]} = context do
    row = World.await_row(context.native["childThreadId"], & &1)
    assert row["title"] == String.duplicate("a", 68) <> suffix
    context
  end

  step "the agents list shows that title without a replacement character", context do
    row = World.await_row(context.native["childThreadId"], & &1)
    refute row["title"] =~ "�"
    assert String.valid?(row["title"])
    context
  end

  # 66 units of "a", then the joined emoji as one grapheme of 8 units: it does
  # not fit the 69-unit budget, so the cut falls before it whole. (Before the
  # grapheme cut this step expected the emoji's first member to survive.)
  step "the provider of {string} starts a subagent with no title and a prompt with a joined emoji where the cut falls",
       %{args: [_parent]} = context do
    prompt = String.duplicate("a", 66) <> "👨‍👩‍👧" <> String.duplicate("b", 30)
    context = claude_parent(context)
    start_native(context, "joined", %{"prompt" => prompt}, %{"prompt" => prompt})
  end

  step "the subagent's title is cut before the joined emoji, and is followed by {string}",
       %{args: [suffix]} = context do
    row = World.await_row(context.native["childThreadId"], & &1)
    assert row["title"] == String.duplicate("a", 66) <> suffix
    context
  end

  # Each emoji of the outline is one grapheme: a flag is 4 UTF-16 units, ❤️ is
  # 2, and the couple sequence is 8, against the title cut's budget of 69.
  step "the provider of {string} starts a subagent with no title and a prompt of {int} letters and the emoji {string}",
       %{args: [_parent, letters, emoji]} = context do
    prompt = String.duplicate("a", letters) <> emoji <> String.duplicate("b", 30)
    context = claude_parent(context)
    start_native(context, "boundary", %{"prompt" => prompt}, %{"prompt" => prompt})
  end

  step "the subagent's title is {int} letters and the emoji {string} followed by {string}",
       %{args: [kept, emoji, suffix]} = context do
    emoji = if emoji == "none", do: "", else: emoji
    row = World.await_row(context.native["childThreadId"], & &1)
    assert row["title"] == String.duplicate("a", kept) <> emoji <> suffix
    context
  end

  # The child is visited (a client has it open) and its caller's turn has finished,
  # as a parent the user can settle is.
  step "a delegated Codex subagent of {string} is open in a client",
       %{args: [parent]} = context do
    context = delegate(context, parent, %{"mode" => "async"})
    World.await_runs(context, "subagent", ["running"])
    child = World.thread_id(context, "subagent")

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.visit",
        "threadId" => child,
        "visitedAt" => HalC2.Orchestration.Entities.now()
      })

    World.send_turn(context, parent, "say Carrying on")
    World.await_runs(context, parent, ["completed"])
    context
  end

  step "the user settles {string}", %{args: [parent]} = context do
    assert {:ok, _} =
             HalC2.Orchestration.dispatch(%{
               "type" => "thread.settle",
               "threadId" => World.thread_id(context, parent)
             })

    context
  end

  step "the user sends the subagent another message", context do
    before_ids =
      context |> World.runs("subagent") |> Enum.map(& &1["id"]) |> MapSet.new()

    context = Map.put(context, :runs_before_reply, before_ids)
    World.send_turn(context, "subagent", "say Still here")
    context
  end

  # The run the "say Still here" message started (or steered) is the one that must
  # end: an older completed run of the subagent does not count, as upstream #23456
  # was that new run never ending.
  step "the subagent's reply is shown and its run completes", context do
    before_ids = context[:runs_before_reply] || MapSet.new()

    World.await_state(context, "subagent", fn state ->
      messages = StreamState.list(state, "message")
      runs = StreamState.list(state, "run")

      sent =
        Enum.find(messages, &(&1["role"] == "user" and &1["text"] =~ "say Still here"))

      reply_run =
        sent &&
          Enum.find(
            runs,
            &(&1["id"] == sent["runId"] or &1["userMessageId"] == sent["id"] or
                not MapSet.member?(before_ids, &1["id"]))
          )

      Enum.any?(
        messages,
        &(&1["role"] == "assistant" and &1["text"] =~ "Still here")
      ) and match?(%{"status" => "completed"}, reply_run)
    end)

    context
  end

  step "thread {string} is snoozed", %{args: [parent]} = context do
    context = claude_parent(context)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.snooze",
        "threadId" => World.thread_id(context, parent),
        "snoozedUntil" => World.iso_from_now(World.days(1))
      })

    context
  end

  step "the provider of {string} starts a subagent", %{args: [_parent]} = context do
    start_native(context, "fresh", %{"prompt" => "Check something"}, %{
      "prompt" => "Check something"
    })
  end

  step "the subagent's thread is not snoozed, settled or archived", context do
    child =
      context.native["childThreadId"]
      |> World.await_stream(& &1)
      |> StreamState.get("thread")
      |> Map.fetch!(context.native["childThreadId"])

    assert child["snoozedUntil"] == nil
    assert child["settledOverride"] == nil
    assert child["settledAt"] == nil
    assert child["archivedAt"] == nil
    Map.put(context, :native_child_thread, child)
  end

  step "it has never been visited", context do
    assert context.native_child_thread["lastVisitedAt"] == nil
    context
  end

  step "the provider of {string} starts a subagent with the prompt {string}",
       %{args: [_parent, prompt]} = context do
    context = claude_parent(context)
    start_native(context, "prompted", %{"prompt" => prompt}, %{"prompt" => prompt})
  end

  step "the subagent's thread opens with the message {string} written by the agent",
       %{args: [text]} = context do
    [message | _] = messages(context, "native-child")
    assert message["text"] == text
    assert message["role"] == "user"
    assert message["createdBy"] == "agent"
    Map.put(context, :native_first_message, message)
  end

  step "the message names {string} as the thread that sent it", %{args: [parent]} = context do
    assert context.native_first_message["senderThreadId"] == World.thread_id(context, parent)
    context
  end

  # --- helpers -----------------------------------------------------------------------

  # `delegate_task` as Claude calls it for its tool use `tool_use`.
  defp claude_delegates(context, thread, tool_use) do
    params = %{
      "name" => "delegate_task",
      "arguments" => %{"task" => "wait for it"},
      "_meta" => %{"claudecode/toolUseId" => tool_use}
    }

    case World.mcp(context, thread, "tools/call", params, "claudeAgent") do
      {200, %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}}} ->
        %{"code" => code, "message" => message} = JSON.decode!(text)
        {:error, code, message}

      {200, %{"result" => %{"structuredContent" => result}}} ->
        {:ok, result}
    end
  end

  # Claude's messages to the runtime of `thread`, handled once this returns.
  defp claude_says(context, thread, messages) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, thread))
    session = :sys.get_state(pid).session
    for message <- messages, do: send(pid, {:claude, session, {:message, message}})
    :sys.get_state(pid)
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

  # Calls delegate_task; a waiting call runs in a task (`context.wait`) until the step
  # that ends it. Once the child exists it is the scenario's "subagent" thread.
  defp delegate(context, caller, input) do
    input =
      %{"task" => "wait for it"}
      |> Map.merge(context[:delegate_input] || %{})
      |> Map.merge(input)

    context = Map.put(context, :task, input["task"])

    instance =
      get_in(World.thread(context, caller) || %{}, ["modelSelection", "instanceId"]) || "codex"

    if input["mode"] == "wait" do
      started = System.monotonic_time(:millisecond)

      wait =
        Task.async(fn -> World.mcp_tool(context, caller, "delegate_task", input, instance) end)

      await_child(Map.merge(context, %{wait: wait, wait_started: started}), caller)
    else
      case World.mcp_tool(context, caller, "delegate_task", input, instance) do
        {:ok, %{"taskId" => _}} = result ->
          context |> Map.put(:mcp_result, result) |> await_child(caller) |> await_started()

        result ->
          Map.put(context, :mcp_result, result)
      end
    end
  end

  # The caller's newest task; an earlier one keeps its place under `:tasks`.
  # delegate_task answers before the child's provider starts its turn; a scenario goes
  # on from a child whose provider took it, as a quick start leaves it, unless it holds
  # that start (`hold_start`).
  defp await_started(%{hold_start: true} = context), do: context

  defp await_started(context) do
    World.await_run(context, "subagent", &(&1["status"] != "starting"))
    context
  end

  defp await_child(context, caller) do
    known = Map.values(context[:tasks] || %{})
    fresh = fn state -> Enum.reject(StreamState.list(state, "subagent"), &(&1["id"] in known)) end
    state = World.await_state(context, caller, &(fresh.(&1) != []))
    [task] = fresh.(state)
    World.await_row(task["childThreadId"], & &1)
    context = put_in(context, [Access.key(:tasks, %{}), task["id"]], task["id"])

    context
    |> put_in([:threads, "subagent"], task["childThreadId"])
    |> Map.merge(%{task_id: task["id"], task_parent: caller})
  end

  # A scenario's worktree names stand for the directories it made.
  defp workspace_input(context, json) do
    json =
      json
      |> String.replace("'", ~s("))
      |> then(
        &Enum.reduce(context[:worktrees] || %{}, &1, fn {name, dir}, json ->
          String.replace(json, ~s("#{name}"), JSON.encode!(dir))
        end)
      )

    JSON.decode!(json)
  end

  defp task(context),
    do: StreamState.get(World.state(context, context.task_parent), "subagent")[context.task_id]

  defp await_task(context, fun) do
    World.await_state(context, context.task_parent, fn state ->
      task = StreamState.get(state, "subagent")[context.task_id]
      task != nil and fun.(task)
    end)
  end

  defp task_ref(context, "its id"), do: context.task_id

  defp task_ref(context, "its id without a prefix"),
    do: String.replace_prefix(context.task_id, "node:subagent:", "")

  defp task_ref(context, "its subagent's thread"), do: World.thread_id(context, "subagent")

  defp status(context),
    do:
      World.mcp_tool(context, context.task_parent, "task_status", %{"taskId" => context.task_id})

  # Steers the working child with an answer, which ends its turn.
  defp complete(context, answer) do
    World.await_runs(context, "subagent", ["running"])
    World.send_turn(context, "subagent", "say " <> answer)
    await_task(context, &(&1["status"] == "completed"))
    context
  end

  # Steers the working child of the task called `name` to its answer.
  defp complete_named(context, name) do
    task_id = context.named_tasks[name]
    World.await_runs(context, name, ["running"])
    World.send_turn(context, name, "say #{name} done")

    World.await_state(context, context.task_parent, fn state ->
      StreamState.get(state, "subagent")[task_id]["status"] == "completed"
    end)

    context
  end

  # The caller's queued runs that wake it with results, each with the tasks it carries.
  defp queued_wakes(state) do
    messages = StreamState.get(state, "message")

    for run <- StreamState.list(state, "run"),
        run["status"] == "queued",
        ids = get_in(messages, [run["userMessageId"], "delegatedCompletion", "taskIds"]),
        ids != nil,
        do: {run, ids}
  end

  # The parent's finished runs that delivered the results of the tasks `names`, in that order.
  defp await_wakes(context, parent, names) do
    wakes = fn state ->
      messages = StreamState.get(state, "message")

      for name <- names do
        Enum.find(StreamState.list(state, "run"), fn run ->
          run["status"] == "completed" and
            (get_in(messages, [run["userMessageId"], "text"]) || "") =~
              ~s(taskId="#{context.named_tasks[name]}")
        end)
      end
    end

    context |> World.await_state(parent, &Enum.all?(wakes.(&1))) |> wakes.()
  end

  defp messages(context, thread) do
    context
    |> World.state(thread)
    |> StreamState.list("message")
    |> Enum.sort_by(& &1["createdAt"])
  end

  defp await_result_message(context, parent) do
    state =
      World.await_state(context, parent, fn state ->
        Enum.any?(StreamState.list(state, "message"), &(&1["text"] =~ "<delegated_task_result"))
      end)

    Enum.find(StreamState.list(state, "message"), &(&1["text"] =~ "<delegated_task_result"))
  end

  defp wake_command(context, wake) do
    %{
      "type" => "delegated_task.wake-policy",
      "parentThreadId" => World.thread_id(context, context.task_parent),
      "taskId" => context.task_id,
      "completionWake" => wake
    }
  end

  defp delivery_command(context, action, observed \\ nil) do
    %{
      "type" => "delegated_task.completion-delivery.#{action}",
      "parentThreadId" => World.thread_id(context, context.task_parent),
      "taskId" => context.task_id
    }
    |> then(&if(action == "acknowledge", do: Map.put(&1, "observedByRunId", observed), else: &1))
  end

  # Ends the subagent's running turn the way Codex ends one that started a dev server
  # and left it running: the command's item is still in progress at the turn's end.
  defp leave_background(context, answer) do
    {_pid, runtime} = World.codex_runtime(context, "subagent")
    at = %{"threadId" => runtime.native_thread_id, "turnId" => runtime.turn.native_turn_id}

    World.codex_notify(
      context,
      "subagent",
      "item/started",
      Map.put(at, "item", %{
        "type" => "commandExecution",
        "id" => "cmd-bg",
        "command" => "npm run dev",
        "processId" => "4275",
        "source" => "unifiedExecStartup",
        "status" => "inProgress"
      })
    )

    end_turn(context, answer)
    World.await_row(World.thread_id(context, "subagent"), &(&1["runningBackgroundTasks"] != []))
    context
  end

  # Codex's own subagent answers in its own thread and ends its turn there.
  defp end_native(context) do
    child = %{"threadId" => "native-child-1", "turnId" => "native-child-turn-1"}
    said = %{"type" => "agentMessage", "id" => "child-msg", "text" => "lib has three modules"}
    World.codex_notify(context, "subagent", "item/completed", Map.put(child, "item", said))

    World.codex_notify(
      context,
      "subagent",
      "turn/completed",
      Map.put(child, "turn", %{"id" => child["turnId"], "status" => "completed"})
    )

    context
  end

  # The caller's own turn ends, its task still working: a running thread is not archived
  # (thread-organization.feature), and stopping it would stop the task too.
  defp end_caller_turn(context, caller) do
    World.send_turn(context, caller, "say Carrying on")

    World.await_state(context, caller, fn state ->
      Enum.all?(
        HalC2.StreamState.list(state, "run"),
        &(&1["status"] not in ~w(preparing starting running waiting))
      )
    end)

    context
  end

  # Ends the subagent's running turn with `answer`, as Codex reports it.
  defp end_turn(context, answer) do
    {_pid, runtime} = World.codex_runtime(context, "subagent")
    at = %{"threadId" => runtime.native_thread_id, "turnId" => runtime.turn.native_turn_id}
    message = %{"type" => "agentMessage", "id" => "msg-end", "text" => answer}

    World.codex_notify(
      context,
      "subagent",
      "item/started",
      Map.put(at, "item", %{message | "text" => ""})
    )

    World.codex_notify(context, "subagent", "item/completed", Map.put(at, "item", message))

    World.codex_notify(context, "subagent", "turn/completed", %{
      "threadId" => runtime.native_thread_id,
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "completed"}
    })
  end

  # A message queued behind the subagent's running turn.
  defp queue(context, text) do
    count = length(World.runs(context, "subagent"))

    World.send_turn(context, "subagent", text, %{
      "dispatchMode" => %{"type" => "queue_after_active"}
    })

    World.await_state(context, "subagent", &(length(StreamState.list(&1, "run")) > count))
  end

  # The subagent delegates a task of its own, without waiting.
  defp delegate_own(context, input) do
    World.await_runs(context, "subagent", ["running"])

    assert {:ok, %{"taskId" => task_id, "childThreadId" => child}} =
             World.mcp_tool(context, "subagent", "delegate_task", Map.put(input, "mode", "async"))

    World.await_row(child, & &1)
    Map.merge(context, %{own_task: task_id, own_child: child})
  end

  defp own_settled?(state, context) do
    case StreamState.get(state, "subagent")[context.own_task] do
      %{"status" => "completed"} -> true
      _ -> false
    end
  end

  # How many turns an agent was given with a task's result in them.
  defp given_results(context) do
    context
    |> World.codex_requests("turn/start")
    |> Enum.count(
      &(inspect(&1, limit: :infinity, printable_limit: :infinity) =~ "<delegated_task_result")
    )
  end

  defp result_messages(context, thread),
    do: Enum.filter(messages(context, thread), &(&1["text"] =~ "<delegated_task_result"))

  defp number(text), do: text |> String.replace(",", "") |> String.to_integer()

  # Completes the task's child with the first report of its end failed, and holds that
  # report at its retry; `meanwhile` runs before it. The caller has no result until
  # the retry.
  defp complete_unheard(context, meanwhile) do
    reporter = report_held(context, "Done")

    refute Enum.any?(
             StreamState.list(World.state(context, context.task_parent), "message"),
             &(&1["text"] =~ "<delegated_task_result")
           )

    assert task(context)["status"] == "running"
    meanwhile.()
    ref = Process.monitor(reporter)
    send(reporter, :retry)
    assert_receive {:DOWN, ^ref, _, _, _}, 15_000

    result =
      context
      |> World.state(context.task_parent)
      |> StreamState.list("message")
      |> Enum.find(&(&1["text"] =~ "<delegated_task_result"))

    Map.put(context, :result_message, result)
  end

  # A turn the user queued in the child behind the running one, then cancelled: the
  # child's newest run, and an ended one.
  defp cancel_queued_turn(context) do
    child = task(context)["childThreadId"]
    ordinal = child |> World.await_stream(& &1) |> StreamState.list("run") |> length()
    at = HalC2.Orchestration.Entities.now()

    {:ok, _} =
      HalC2.Streams.commit(child, :thread, [
        {"run", "run:cancelled",
         %{
           "s" => %{
             "id" => "run:cancelled",
             "threadId" => child,
             "ordinal" => ordinal + 1,
             "status" => "cancelled",
             "completedAt" => at,
             "updatedAt" => at
           }
         }}
      ])
  end

  defp roll_back(context) do
    child = task(context)["childThreadId"]
    runs = child |> World.await_stream(& &1) |> StreamState.list("run")

    {:ok, _} =
      HalC2.Streams.commit(
        child,
        :thread,
        for(run <- runs, do: {"run", run["id"], %{"s" => %{"status" => "rolled_back"}}})
      )
  end

  defp quiet(thread_id, attempts) do
    HalC2.Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => thread_id})

    World.await_stream(
      thread_id,
      fn state ->
        runs = HalC2.StreamState.list(state, "run")
        if Enum.all?(runs, &(&1["status"] not in ~w(running queued))), do: state
      end,
      500
    )
  rescue
    error ->
      if attempts > 1, do: quiet(thread_id, attempts - 1), else: reraise(error, __STACKTRACE__)
  end
end

defmodule HalC2.Steps.Orchestration.Delegation.RetryGate do
  @moduledoc "A logger handler that holds a delegated task report at its retry."
  def log(%{msg: msg}, %{config: test}) do
    text = msg |> elem(1) |> IO.chardata_to_string()

    if text =~ "delegated task report" do
      # Released by the scenario, or by its end if it failed first.
      ref = Process.monitor(test)
      send(test, {:retrying, self()})

      receive do
        :retry -> :ok
        {:DOWN, ^ref, _, _, _} -> :ok
      end

      Process.demonitor(ref, [:flush])
    end
  rescue
    _ -> :ok
  end
end
