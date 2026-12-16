defmodule HalC2.Steps.Orchestration.RunsStop do
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Steps.Orchestration.Runs
  alias HalC2.Test.Mc.World

  # Stop and Force stop (upstream #27252, #28520, #31038, #34912, #35948). The fake
  # Codex app-server stands in for the provider; a provider that "does not answer" is
  # one frozen with SIGSTOP, as kernel memory throttling freezes it.

  # --- a Stop the agent does not answer ----------------------------------------------

  step "{string} has a running turn whose provider does not answer",
       %{args: [thread]} = context do
    unanswered(context, thread)
  end

  step "the thread says {string} until the turn really ends", %{args: ["Stopping"]} = context do
    assert {:ok, _} = context.reply, "the stop failed: #{inspect(context.reply)}"
    assert %{"status" => "running"} = run(context)
    assert %{} = request = request(context)
    refute request["unresponsiveAt"]
    refute result(context)
    context
  end

  step "after 15 seconds it says {string} and offers {string}",
       %{args: ["Agent not responding to Stop", "Force stop"]} = context do
    offered(context)
  end

  step "the turn is not marked stopped while the agent may still be running", context do
    assert %{"status" => "running", "completedAt" => nil} = run(context)
    refute result(context)
    context
  end

  step "later actions on {string} are not held behind the Stop", %{args: [thread]} = context do
    context = World.dispatch_message(context, thread, "Meanwhile")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    Map.delete(context, :reply)
  end

  # --- Force stop ---------------------------------------------------------------------

  step "the user was offered {string} for {string}", %{args: ["Force stop", thread]} = context do
    context = unanswered(context, thread)
    context |> World.command(Runs.stop_command(context)) |> offered()
  end

  step "the agent of {string} and its processes are killed, even while the kernel throttles them",
       %{args: [_thread]} = context do
    assert {:ok, _} = context.reply, "the force stop failed: #{inspect(context.reply)}"
    refute Process.alive?(context.runtime)
    assert HalC2.Subprocess.Orphans.gone?(context.app_server)
    context
  end

  step "the turn ends saying {string}", %{args: [message]} = context do
    Runs.await_status(context, context.running, "interrupted")
    assert %{"message" => ^message} = result(context)
    context
  end

  step "the next message to {string} starts a fresh provider session",
       %{args: [thread]} = context do
    context = World.dispatch_message(context, thread, "Next")
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    World.await_run(context, thread, &(&1["ordinal"] == 2 and &1["status"] == "running"))
    {pid, _} = World.codex_runtime(context, thread)
    assert pid != context.runtime
    assert app_server(context, thread) != context.app_server
    context
  end

  # --- a follow-up started as Force stop cleans up -----------------------------------

  step "the user chooses Force stop on a turn with another message queued", context do
    context =
      context
      |> World.running_turn("t1")
      |> World.queue_message("t1", "Follow up and wait")

    force_stop(context)
  end

  # The force stop has returned and the queue Stop held is resumed at once: whatever the
  # force stop left to settle (its killed runtime's end in `TurnWatch`, the delegation
  # wakes) settles with the follow-up running.
  step "the follow-up starts on the same session before cleanup finishes", context do
    assert {:ok, _} = context.reply, "the force stop failed: #{inspect(context.reply)}"

    context =
      World.command(context, %{
        "type" => "queue.resume",
        "threadId" => World.thread_id(context, context.thread)
      })

    assert {:ok, _} = context.reply, "queue.resume failed: #{inspect(context.reply)}"
    [follow_up] = context.queued

    World.await_run(
      context,
      context.thread,
      &(&1["id"] == follow_up and &1["status"] == "running")
    )

    {pid, _} = World.codex_runtime(context, context.thread)
    Map.merge(context, %{follow_up: pid, follow_up_server: app_server(context, context.thread)})
  end

  step "the follow-up keeps running on that session", context do
    # What the force stop set going has been handled: the killed runtime's DOWN.
    :sys.get_state(HalC2.Orchestration.TurnWatch)
    :ok = HalC2.Orchestration.Effects.drain()
    [follow_up] = context.queued

    assert %{"status" => "running"} =
             World.state(context, context.thread).entities["run"][follow_up]

    assert Process.alive?(context.follow_up)
    refute HalC2.Subprocess.Orphans.gone?(context.follow_up_server)
    assert {_, %{turn: %{ids: %{run: ^follow_up}}}} = World.codex_runtime(context, context.thread)
    context
  end

  # --- a Stop in flight as the provider opens the turn --------------------------------

  # Codex holds turn/start (FAKE_CODEX_HOLD_TURN_START) until the gate file "turn-start"
  # exists. The message and the Stop each wait on the start, so each goes from a task of
  # its own, as from two clients.
  step "a thread's run is starting and the user triggers Stop before the provider confirms the turn",
       context do
    context = context |> World.providers() |> Map.put(:thread, "t1")
    # The fake's own gate directory (`World.providers/1`).
    gate = Path.join(context.mc.home, "gate")
    File.mkdir_p!(gate)
    World.put_os_env("FAKE_CODEX_HOLD_TURN_START", "1")
    command = World.message_command(context, "t1", "wait for it")
    message = Task.async(fn -> HalC2.Orchestration.dispatch(command) end)
    run = World.await_run(context, "t1", &(&1["status"] in ["starting", "running"]))
    await_turn_start(context, System.monotonic_time(:millisecond) + 5_000)
    assert %{"startedAt" => nil} = World.state(context, "t1").entities["run"][run["id"]]

    context = Map.put(context, :running, run["id"])
    stop = Runs.stop_command(context)
    stop = Task.async(fn -> HalC2.Orchestration.dispatch(Map.put(stop, "commandId", "stop")) end)

    # The stop is recorded before Codex opens the turn.
    World.await_state(context, "t1", &StreamState.get(&1, "turn-item")[request_id(run["id"])])
    Map.merge(context, %{gate: gate, message_task: message, stop_task: stop})
  end

  step "the provider opens the turn right as or after the stop is recorded", context do
    File.write!(Path.join(context.gate, "turn-start"), "")
    assert {:ok, _} = Task.await(context.message_task, 15_000)
    Map.put(context, :reply, World.normalize_reply(Task.await(context.stop_task, 15_000)))
  end

  step "the MC immediately interrupts that provider turn so it does not keep running orphaned",
       context do
    assert {:ok, _} = context.reply, "the stop failed: #{inspect(context.reply)}"
    Runs.await_status(context, context.running, "interrupted")
    assert [_] = World.codex_requests(context, "turn/interrupt")

    for turn <- World.entities(context, "t1", "provider-turn"),
        do: assert(turn["status"] != "running", "provider turn left running: #{inspect(turn)}")

    context
  end

  # --- a Stop meeting a usage limit ----------------------------------------------------

  # Codex reports the usage limit (an `error` it will not retry) and the user's Stop
  # follows before Codex completes the turn; Codex then ends it as it does a stopped turn.
  step "a thread has a running turn that hits a usage-limit failure as the user clicks Stop",
       context do
    context = World.running_turn(context, "t1")
    {_, runtime} = World.codex_runtime(context, "t1")

    error = %{
      "threadId" => runtime.native_thread_id,
      "turnId" => runtime.turn.native_turn_id,
      "willRetry" => false,
      "error" => %{"message" => "Usage limit reached.", "codexErrorInfo" => "usageLimitExceeded"}
    }

    context
    |> World.codex_notify("t1", "error", error)
    |> World.command(Runs.stop_command(context))
  end

  step "the stop request finishes", context do
    assert {:ok, _} = context.reply, "the stop failed: #{inspect(context.reply)}"
    World.await_run(context, "t1", &(&1["id"] == context.running and &1["completedAt"] != nil))
    context
  end

  step "the MC waits for both the provider turn and the run attempt to settle", context do
    state = World.state(context, "t1")
    run = state.entities["run"][context.running]

    for turn <- StreamState.list(state, "provider-turn"),
        turn["runId"] == context.running,
        do: assert(turn["status"] not in ["running", "starting"], inspect(turn))

    for attempt <- StreamState.list(state, "run-attempt"),
        attempt["runId"] == context.running,
        do: assert(attempt["completedAt"] != nil, inspect(attempt))

    Map.put(context, :ended, run)
  end

  step "the recorded outcome keeps the usage-limit failure instead of overwriting it as cancelled",
       context do
    assert %{"status" => "failed", "failure" => failure} = context.ended
    assert failure =~ "usage limit"
    World.await_row(World.thread_id(context, "t1"), &(&1["lastErrorClass"] == "usage_limit"))
    context
  end

  # --- helpers --------------------------------------------------------------------------

  # A running turn whose app-server is frozen (SIGSTOP), its Stop unanswered: the stop's
  # "not responding" comes after `:stop_unanswered_ms`, and the runtime's own fallback
  # for a stop Codex answered never comes.
  defp unanswered(context, thread) do
    World.put_app_env(:stop_unanswered_ms, 200)
    World.put_app_env(:codex_interrupt_deadline_ms, 3_600_000)
    context = World.running_turn(context, thread)
    {runtime, _} = World.codex_runtime(context, thread)
    os_pid = app_server(context, thread)
    {_, 0} = System.cmd("kill", ["-STOP", Integer.to_string(os_pid)])

    ExUnit.Callbacks.on_exit(fn ->
      System.cmd("kill", ["-CONT", Integer.to_string(os_pid)], stderr_to_stdout: true)
    end)

    context
    |> Map.merge(%{runtime: runtime, app_server: os_pid})
    |> Map.put(:on_choose, fn context, "Force stop" -> force_stop(context) end)
  end

  defp offered(context) do
    World.await_state(context, context.thread, &request_in(&1, context.running)["unresponsiveAt"])
    assert %{"status" => "running"} = run(context)
    context
  end

  defp force_stop(context) do
    World.command(context, %{
      "type" => "run.force-stop",
      "threadId" => World.thread_id(context, context.thread),
      "runId" => context.running
    })
  end

  defp app_server(context, thread) do
    {_, runtime} = World.codex_runtime(context, thread)
    HalC2.Subprocess.os_pid(:sys.get_state(runtime.conn).sub)
  end

  defp run(context), do: World.state(context, context.thread).entities["run"][context.running]

  defp request(context), do: request_in(World.state(context, context.thread), context.running)

  defp request_in(state, run_id), do: StreamState.get(state, "turn-item")[request_id(run_id)]

  defp request_id(run_id), do: "turn-item:run:#{run_id}:signal:interrupt-request"

  defp result(context),
    do:
      StreamState.get(World.state(context, context.thread), "turn-item")[
        "turn-item:run:#{context.running}:signal:interrupt-result"
      ]

  defp await_turn_start(context, deadline) do
    cond do
      World.codex_requests(context, "turn/start") != [] ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("Codex was never asked to start the turn")

      true ->
        receive do
        after
          20 -> await_turn_start(context, deadline)
        end
    end
  end
end
