defmodule HalC2.CodexHookStopTest do
  # What a run a Codex hook stopped says stopped it (upstream #27399, #35885): the
  # hook's own reason, under whatever event name it fired for, unless the user
  # stopped the turn too.
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Survey"

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()

    {:ok, context: context}
  end

  # Regression: a turn a hook stopped read "Stopped by the provider", the hook's
  # reason dropped, for every event name Codex reports.
  test "a hook's stop, under an event name the MC has never seen, keeps its reason",
       %{context: context} do
    context =
      World.launch_on(
        context,
        @thread,
        "codex",
        "hook futureCompactionGate stops: Save a checkpoint first"
      )

    World.await_runs(context, @thread, ["interrupted"])

    assert interrupt_message(context) ==
             "futureCompactionGate hook (project): Save a checkpoint first"
  end

  test "the user's stop wins over the hook's reason", %{context: context} do
    context = World.launch_on(context, @thread, "codex", "wait")
    World.await_running(context, @thread)
    {_pid, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "hook/completed", %{
      "threadId" => runtime.native_thread_id,
      "turnId" => runtime.turn.native_turn_id,
      "run" => %{
        "id" => "hook-1",
        "eventName" => "preCompact",
        "source" => "project",
        "status" => "stopped",
        "entries" => [%{"kind" => "stop", "text" => "Run /handoff before compacting"}]
      }
    })

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread)
      })

    World.await_runs(context, @thread, ["interrupted"])
    assert interrupt_message(context) == "Stopped by user"
  end

  defp interrupt_message(context) do
    [run] = World.runs(context, @thread)

    StreamState.get(World.stream(context, @thread), "turn-item")[
      "turn-item:run:#{run["id"]}:signal:interrupt-result"
    ]["message"]
  end
end
