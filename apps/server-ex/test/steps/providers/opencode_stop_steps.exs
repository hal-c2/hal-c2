defmodule HalC2.Steps.Providers.OpencodeStop do
  @moduledoc """
  Steps for `features/providers/opencode.feature`: stopping an OpenCode turn, its answers
  and its descendants.

  For a Stop OpenCode 2 leaves unanswered (upstream #34840) the scripted fake
  (`test/support/fake_acp_scripted.py`) holds the turn's prompt until the file "finish"
  appears, reading nothing meanwhile, so its `session/cancel` goes unanswered; the file
  then lets it say more and finish the turn on its own, which reaches the thread only
  while the MC kept its connection.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.Orchestration.ReattachAfterRestart
  alias HalC2.StreamState
  alias HalC2.Subprocess.Orphans
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.FakeSystemd
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @thread "Work"
  @turn %{
    "match" => "a stubborn task",
    "steps" => [
      %{"text" => "Working on it."},
      %{"waitFile" => "finish"},
      %{"text" => "Done after all."},
      %{"stop" => "end_turn"}
    ]
  }

  step "an OpenCode 2 turn is running", context do
    context =
      context
      |> FakeAcp.install(
        "opencode",
        %{"version" => "2.2.0", "turns" => [@turn | FakeAcp.turns()]},
        enabled: true
      )
      |> FakeAcp.thread(@thread)
      |> FakeAcp.send_message("a stubborn task")

    run = World.await_running(context, @thread)
    Map.put(context, :running, run["id"])
  end

  # The MC's deadlines, scaled from their defaults (an ACP agent's 10 s to answer a
  # `session/cancel`, the stop's 15 s to be marked unanswered) in the same order.
  step "the user chooses Stop and OpenCode 2 does not answer within the stop timeout",
       context do
    World.put_app_env(:acp_cancel_timeout_ms, 1_000)
    World.put_app_env(:stop_unanswered_ms, 1_500)

    context =
      World.command(context, %{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, @thread),
        "runId" => context.running
      })

    assert {:ok, _} = context.reply, "the stop failed: #{inspect(context.reply)}"
    World.await_state(context, @thread, &request(&1, context.running)["unresponsiveAt"])
    context
  end

  # The clients say "Agent not responding to Stop" and offer Force stop for a stop
  # marked unanswered (mc/orchestration/runs.feature).
  step "the stop fails and the client offers Force stop", context do
    state = World.state(context, @thread)
    assert %{"status" => "running", "completedAt" => nil} = state.entities["run"][context.running]
    assert request(state, context.running)["unresponsiveAt"]
    refute StreamState.get(state, "turn-item")[item(context.running, "interrupt-result")]
    context
  end

  step "if OpenCode 2 later finishes that turn on its own, the turn is still marked interrupted",
       context do
    File.write!(Path.join(FakeAcp.fake(context).dir, "finish"), "")

    World.await_state(context, @thread, fn state ->
      state.entities["run"][context.running]["status"] not in ~w(running waiting) and
        assistant_text(state) =~ "Done after all."
    end)

    assert %{"status" => "interrupted"} =
             World.state(context, @thread).entities["run"][context.running]

    context
  end

  # The turn finished as the stop went out: its prompt's answer is an ordinary end.
  step "the user stops the turn and OpenCode says the turn had already finished", context do
    context = stop_answered(context, "end_turn")
    World.await_idle(context, @thread)
    context
  end

  # OpenCode has 10 seconds to stop and the MC gives a stop 15; scaled.
  step "the user stops the turn and OpenCode does not answer the stop within 10 seconds",
       context do
    World.put_app_env(:stop_unanswered_ms, 300)
    Mc.ensure(HalC2.Orchestration.TurnWatch)
    context = stop_answered(context, "")
    World.await_state(context, @thread, &request(&1, context.stopped)["unresponsiveAt"])
    context
  end

  step "the stop succeeds", context do
    assert {:ok, _} = context.reply
    state = World.state(context, @thread)
    assert state.entities["run"][context.stopped]["status"] == "interrupted"
    assert request(state, context.stopped)["unresponsiveAt"] == nil
    assert StreamState.get(state, "turn-item")[item(context.stopped, "interrupt-result")]
    refute Enum.any?(StreamState.list(state, "turn-item"), &(&1["type"] == "error"))
    context
  end

  step "the stop fails and the turn is not shown as interrupted", context do
    state = World.state(context, @thread)
    assert %{"status" => "running", "completedAt" => nil} = state.entities["run"][context.stopped]
    assert request(state, context.stopped)["unresponsiveAt"]
    refute StreamState.get(state, "turn-item")[item(context.stopped, "interrupt-result")]
    context
  end

  # Stops the turn `test/support/fake_acp.py` holds, whose prompt then ends with `reason`,
  # or stays unanswered for "".
  defp stop_answered(context, reason) do
    File.write!(context.fakes.logs["acp"] <> ".cancel", reason)
    %{"id" => run} = World.await_running(context, @thread)

    # OpenCode has the prompt.
    World.await_state(context, @thread, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(&1["runId"] == run and &1["type"] != "user_message")
      )
    end)

    ids = %{"threadId" => World.thread_id(context, @thread), "runId" => run}

    context
    |> World.command(Map.put(ids, "type", "run.interrupt"))
    |> Map.put(:stopped, run)
  end

  # OpenCode ends its own tools' processes when it takes a `session/cancel` (1.19.6 with
  # SIGTERM, then SIGKILL 200 ms later; 2.4.5 after 3 s); what the MC answers for is the
  # OpenCode that does not. It runs `opencode acp` in a systemd scope of its own, and the
  # user's stop of an agent that ignores Stop is Force stop. One helper shares OpenCode's
  # process group, the other left it.
  step "an OpenCode run has descendant processes", context do
    ReattachAfterRestart.durable(context)
    FakeSystemd.install!(probe: :ok)

    ExUnit.Callbacks.on_exit(fn ->
      FakeSystemd.set_stop(:ok)
      FakeSystemd.uninstall!()
    end)

    heard = %{
      "sessionUpdate" => "agent_thought_chunk",
      "messageId" => "heard",
      "content" => %{"type" => "text", "text" => "Not stopping."}
    }

    turn = fn name ->
      %{
        "match" => "a task with #{name}",
        "steps" => [
          %{"helpers" => name},
          %{"text" => "Working on it."},
          %{"hang" => true, "after" => [heard]}
        ]
      }
    end

    context
    |> FakeAcp.install(
      "opencode",
      %{"version" => "2.4.5", "turns" => [turn.("helpers"), turn.("stragglers")]},
      enabled: true
    )
    |> FakeAcp.thread(@thread)
    |> with_descendants("helpers")
  end

  step "the user stops the run", context do
    force_stop(context)
  end

  step "the descendant processes are asked to stop", context do
    assert Enum.all?(context.descendants, &Orphans.gone?/1)
    assert FakeSystemd.tagged_pids(context.scope) == []
    context
  end

  # A scope systemd does not stop: until the MC could stop it, a message that would start
  # another agent fails and says that one is still running.
  step "the MC reports any that could not be stopped", context do
    context = with_descendants(context, "stragglers")
    FakeSystemd.set_stop({:error, :bus_gone})
    context = force_stop(context)
    # Only the scope still holds the helper that left OpenCode's process group.
    refute context.descendants |> List.last() |> Orphans.gone?()

    context = FakeAcp.send_message(context, "carry on")
    state = FakeAcp.await_run(context, "failed")
    assert [%{"lastError" => error}] = StreamState.list(state, "provider-session")
    assert error =~ "agents from before are still running that it could not stop"
    context
  end

  # Sends the turn that starts its helpers in the file `name`: their pids and OpenCode's.
  defp with_descendants(context, name) do
    context = FakeAcp.send_message(context, "a task with #{name}")
    run = World.await_running(context, @thread)

    await_item(Map.put(context, :running, run["id"]), "assistant_message")
    pids = FakeAcp.fake(context).dir |> Path.join(name) |> File.read!() |> String.split()
    assert length(pids) == 2
    opencode = context |> FakeAcp.starts() |> List.last() |> Map.fetch!("pid")
    descendants = [opencode | Enum.map(pids, &String.to_integer/1)]
    refute Enum.any?(descendants, &Orphans.gone?/1)

    scope =
      FakeSystemd.events() |> Enum.filter(&(&1["event"] == "wrap")) |> List.last()

    assert Enum.sort(descendants) -- FakeSystemd.tagged_pids(scope["unit"]) == []
    Map.merge(context, %{running: run["id"], descendants: descendants, scope: scope["unit"]})
  end

  defp force_stop(context) do
    ids = %{"threadId" => World.thread_id(context, @thread), "runId" => context.running}

    context = World.command(context, Map.put(ids, "type", "run.interrupt"))
    assert {:ok, _} = context.reply

    await_item(context, "reasoning")
    context = World.command(context, Map.put(ids, "type", "run.force-stop"))
    assert {:ok, _} = context.reply
    context
  end

  # The running turn shows an item of `type`.
  defp await_item(context, type) do
    World.await_state(context, @thread, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(&1["runId"] == context.running and &1["type"] == type)
      )
    end)
  end

  defp assistant_text(state) do
    state
    |> StreamState.list("turn-item")
    |> Enum.filter(&(&1["type"] == "assistant_message"))
    |> Enum.map_join(&(&1["text"] || ""))
  end

  defp request(state, run_id),
    do: StreamState.get(state, "turn-item")[item(run_id, "interrupt-request")]

  defp item(run_id, signal), do: "turn-item:run:#{run_id}:signal:#{signal}"
end
