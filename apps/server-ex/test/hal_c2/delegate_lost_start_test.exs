defmodule HalC2.DelegateLostStartTest do
  # A delegated task answers before its child's provider starts the turn, and hands
  # that start to the effects worker in the background (`launch_thread` with
  # `start: :background`). Regression (hal-c2#3153 review): when the worker stopped
  # before it answered that start, the exit ended the background handoff and nothing
  # else; the child's run stayed "starting" with no effect left to start it, and the
  # task never ended to wake its parent. The run now fails, and the task with it.
  use ExUnit.Case, async: false

  alias HalC2.Orchestration.{Delegation, Effects}
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("demo")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.providers()
      |> World.launch_titled("parent", nil, "wait for it")

    World.await_runs(context, "parent", ["running"])
    {:ok, context: context, parent: World.thread_id(context, "parent")}
  end

  @doc false
  # Stops the effects worker as it takes the first turn start of a thread other than
  # `parent`: the child's, which its delegate_task call left to the background.
  def stop_worker(parent, :execute, %{"type" => "provider-turn.start", "threadId" => child})
      when child != parent do
    Application.delete_env(:hal_c2, :effects_hook)
    Process.exit(Process.whereis(Effects), :kill)
  end

  def stop_worker(_parent, _stage, _record), do: :ok

  test "a child whose start the effects worker lost fails, and its task ends failed",
       %{context: context, parent: parent} do
    World.put_app_env(:effects_hook, {__MODULE__, :stop_worker, [parent]})

    assert {:ok, %{"taskId" => task_id, "childThreadId" => child}} =
             World.mcp_tool(context, "parent", "delegate_task", %{
               "task" => "wait for it",
               "mode" => "async"
             })

    state =
      World.await_state(
        context,
        "parent",
        &(StreamState.get(&1, "subagent")[task_id]["status"] == "failed")
      )

    assert StreamState.get(state, "subagent")[task_id]["status"] == "failed"

    assert [%{"status" => "failed", "failure" => failure}] =
             StreamState.list(HalC2.Streams.state(child), "run")

    assert failure =~ "its start was lost before the provider got it"

    assert {:ok, %{"status" => "failed"}} = Delegation.task_status(parent, task_id)
  end
end
