defmodule HalC2.Steps.Orchestration.DelegationIdsAndIdle do
  @moduledoc """
  Steps for two rows of `features/mc/orchestration/delegation.feature`: the id a
  subagent thread is given (upstream #34877) and the state a task reads as while
  its child is left with nothing but a queue held for the user (upstream #36529).
  The rest of that file's steps are in `delegation_steps.exs`; these are apart so
  the two files never race for a step name.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  # A subagent thread's id, as `HalC2.Orchestration.Delegation.start/3` builds it.
  @short_id ~r/^thread:subagent:[0-9a-f]{16}$/

  # --- a subagent thread's own id (upstream #34877) --------------------------------

  step "an agent delegates a subagent task, including from an already delegated thread",
       context do
    child = delegated(context, "parent")
    context = put_in(context, [:threads, "subagent"], child)
    World.await_runs(context, "subagent", ["running"])
    grandchild = delegated(context, "subagent")
    Map.put(context, :child_ids, [child, grandchild])
  end

  step "the subagent thread receives a fixed-length 16-hex short id prefixed with {string}",
       %{args: [prefix]} = context do
    [child, grandchild] = context.child_ids
    refute child == grandchild

    # The same length however deep delegation nests: the grandchild's id is no longer
    # for being cut from an already delegated thread.
    for id <- context.child_ids do
      assert id =~ @short_id
      assert String.starts_with?(id, prefix)
      assert byte_size(id) == byte_size(prefix) + 16
    end

    context
  end

  # A subagent thread from before the fix: its id was its parent's and the task's
  # together, which nested delegation grew past 100 characters. The thread and the
  # finished task that names it are the fixture, since no code writes such an id any
  # more; what is under test is that the MC goes on by the id the task recorded.
  step "pre-existing subagent tasks with longer legacy thread ids still resume into their existing thread without creating duplicates",
       context do
    parent = World.thread_id(context, "parent")
    legacy = legacy_id(legacy_id(parent))
    assert byte_size(legacy) > 100

    {context, earlier} = finished_task(context)

    context =
      World.launch_titled(context, "legacy", nil, "wait for it", %{
        "threadId" => legacy,
        "lineage" => %{
          "parentThreadId" => parent,
          "relationshipToParent" => "subagent",
          "rootThreadId" => parent
        }
      })

    World.await_runs(context, "legacy", ["running"])
    World.send_turn(context, "legacy", "say Ready")
    World.await_runs(context, "legacy", ["completed"])

    context =
      World.put_entity(context, "parent", "subagent", earlier, %{
        "s" => %{"childThreadId" => legacy}
      })

    before = parent_tasks(context)

    assert {:ok, %{"taskId" => follow_up}} =
             World.mcp_tool(context, "parent", "hal_c2_thread_send", %{
               "threadId" => legacy,
               "message" => "and check the docs"
             })

    refute follow_up == earlier

    # One more task, on the thread the task named: no second child was started for it.
    tasks = parent_tasks(context)
    assert length(tasks) == length(before) + 1
    assert Enum.find(tasks, &(&1["id"] == follow_up))["childThreadId"] == legacy

    assert {:ok, %{"childThreadId" => ^legacy}} =
             World.mcp_tool(context, "parent", "task_status", %{"taskId" => follow_up})

    World.await_state(context, "legacy", fn state ->
      Enum.any?(StreamState.list(state, "message"), &(&1["text"] == "and check the docs"))
    end)

    context
  end

  # --- a child left with only a held queue (upstream #36529) -----------------------

  step "a delegated task thread has a queued follow-up that startup recovery places on hold",
       context do
    {context, first} = finished_task(context)
    child = World.thread_id(context, "subagent")

    # The user sets the finished child working on a turn of its own, and the caller
    # queues a follow-up behind that turn: a task of its own, its run still to start.
    World.send_turn(context, "subagent", "wait, and look around")
    World.await_runs(context, "subagent", ["completed", "running"])

    assert {:ok, %{"taskId" => follow_up, "status" => "queued"}} =
             World.mcp_tool(context, "parent", "hal_c2_thread_send", %{
               "threadId" => child,
               "message" => "wait, then fix them",
               "mode" => "queue"
             })

    refute follow_up == first

    # While the turn ahead of it runs, the queued run is work the task waits on.
    assert {:ok, %{"workState" => "working"}} = task_status(context, follow_up)

    Map.put(context, :follow_up_task, follow_up)
  end

  step "runtime reconciliation runs on startup", context do
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  step "the parent delegated task transitions to idle while the child follow-up remains queued and held",
       context do
    World.await_state(context, "subagent", fn state ->
      match?(
        [
          %{"status" => "completed"},
          %{"status" => "interrupted"},
          %{"status" => "queued", "queueHeld" => true}
        ],
        state |> StreamState.list("run") |> Enum.sort_by(&(&1["ordinal"] || 0))
      )
    end)

    assert {:ok, %{"workState" => "idle"}} = task_status(context, context.follow_up_task)

    task =
      World.state(context, "parent")
      |> StreamState.get("subagent")
      |> Map.get(context.follow_up_task)

    assert task["status"] == "running"
    context
  end

  # --- helpers ---------------------------------------------------------------------

  # `caller` delegates a task without waiting; the child's thread id.
  defp delegated(context, caller) do
    assert {:ok, %{"childThreadId" => child}} =
             World.mcp_tool(context, caller, "delegate_task", %{
               "mode" => "async",
               "task" => "wait for it"
             })

    World.await_row(child, & &1)
    child
  end

  # "parent" delegates a task its child answers, named "subagent" from here on.
  defp finished_task(context) do
    child = delegated(context, "parent")
    context = put_in(context, [:threads, "subagent"], child)
    World.await_runs(context, "subagent", ["running"])
    World.send_turn(context, "subagent", "say First pass done.")

    [task] =
      context
      |> parent_tasks()
      |> Enum.filter(&(&1["childThreadId"] == child))

    World.await_state(context, "parent", fn state ->
      StreamState.get(state, "subagent")[task["id"]]["status"] == "completed"
    end)

    World.await_runs(context, "subagent", ["completed"])
    {context, task["id"]}
  end

  defp parent_tasks(context),
    do: context |> World.state("parent") |> StreamState.list("subagent")

  defp task_status(context, task_id),
    do: World.mcp_tool(context, "parent", "task_status", %{"taskId" => task_id})

  # A subagent thread's id as it was built before upstream #34877: the parent's id and
  # the task's, so each delegation added the whole of the one above it.
  defp legacy_id(parent),
    do: "thread:delegated-task:" <> parent <> ":node:subagent:" <> HalC2.Environment.uuid4()
end
