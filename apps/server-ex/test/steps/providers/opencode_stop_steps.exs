defmodule HalC2.Steps.Providers.OpencodeStop do
  @moduledoc """
  Steps for `features/providers/opencode.feature`: a Stop OpenCode 2 leaves unanswered
  (upstream #34840). The scripted fake (`test/support/fake_acp_scripted.py`) holds the
  turn's prompt until the file "finish" appears, reading nothing meanwhile, so its
  `session/cancel` goes unanswered; the file then lets it say more and finish the turn on
  its own, which reaches the thread only while the MC kept its connection.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.FakeAcp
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
