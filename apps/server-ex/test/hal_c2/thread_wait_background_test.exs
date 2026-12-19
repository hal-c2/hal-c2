defmodule HalC2.ThreadWaitBackgroundTest do
  # `hal_c2_thread_wait` on a thread whose turn ended while a command it awaits
  # (`hal_c2_background_wait`) still runs. Regression (upstream #34696): the wait
  # answered with the ended turn at once, before the command's end woke Claude's
  # answering turn. It now waits that turn out, and still ends when the hold does.
  use ExUnit.Case, async: false

  alias HalC2.Claude.ThreadRuntime
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Build"
  # An agent outside any thread, with no project of its own, reaches any thread.
  @caller %{row: %{"id" => nil, "projectId" => nil}, max_wait_ms: 60_000}

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      # The fake's turn leaves a background command (task task-build-1) running.
      |> World.launch_on(@thread, "claudeAgent", "background commands: build")

    World.await_runs(context, @thread, ["completed"])
    id = World.thread_id(context, @thread)
    [first] = World.runs(context, @thread)
    assert {:ok, ["task-build-1"]} = ThreadRuntime.await_background(id, ["task-build-1"], true)
    World.await_row(id, &match?([_], &1["pendingBackgroundTasks"]))
    {:ok, context: context, id: id, first: first["id"]}
  end

  test "waits out the awaited command and the wake turn its end starts",
       %{context: context, id: id, first: first} do
    wait = wait(id)

    says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-build-1",
      "tool_use_id" => "build-1",
      "status" => "completed",
      "summary" => "The build passed"
    })

    says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-build-done",
        "content" => [%{"type" => "text", "text" => "The build passed"}]
      }
    })

    says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed", "completed"])
    [_, wake] = World.runs(context, @thread)

    assert {:ok, %{"runId" => run, "status" => "completed", "timedOut" => false}} =
             Task.await(wait, 15_000)

    assert run == wake["id"] and run != first
  end

  test "ends when the agent stops waiting on the command", %{id: id, first: first} do
    wait = wait(id)
    assert {:ok, ["task-build-1"]} = ThreadRuntime.await_background(id, ["task-build-1"], false)

    assert {:ok, %{"runId" => ^first, "status" => "completed", "timedOut" => false}} =
             Task.await(wait, 15_000)
  end

  test "ends when the CLI running the command exits", %{context: context, id: id, first: first} do
    wait = wait(id)
    Process.exit(:sys.get_state(runtime(context)).session, :kill)

    assert {:ok, %{"runId" => ^first, "timedOut" => false}} = Task.await(wait, 15_000)
  end

  test "times out as waiting while the command still runs", %{id: id, first: first} do
    assert {:ok, %{"runId" => ^first, "status" => "waiting", "timedOut" => true}} =
             HalC2.Mcp.Tools.run(
               "hal_c2_thread_wait",
               %{"threadId" => id, "timeoutMs" => 1},
               @caller
             )

    assert [%{"status" => "running"}] =
             for(
               %{"type" => "command_execution"} = item <-
                 StreamState.list(
                   HalC2.Streams.Server.state(HalC2.Streams.ensure(id)),
                   "turn-item"
                 ),
               do: item
             )
  end

  defp wait(id),
    do:
      Task.async(fn ->
        HalC2.Mcp.Tools.run("hal_c2_thread_wait", %{"threadId" => id}, @caller)
      end)

  defp says(context, message) do
    pid = runtime(context)
    send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})
  end

  defp runtime(context) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    pid
  end
end
