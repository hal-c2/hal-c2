defmodule HalC2.Steps.Providers.OpencodeGoal do
  @moduledoc """
  Steps for `features/providers/opencode.feature`: OpenCode's own goals.

  OpenCode keeps its goals itself and takes `/goal …` as prompt text. OpenCode 2 reports each
  change of one, which the thread's provider conversation mirrors; the MC makes none up, nor
  refuses a goal command it cannot check (`HalC2.Orchestration.goal_refusal/2` only speaks for
  Claude). Clearing or pausing a goal that was never set is therefore an ordinary turn: the
  text reaches OpenCode as it was written and the run completes.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc.World

  @thread "Work"

  # Every goal the thread's provider conversations hold (the `provider-thread` entity's).
  defp goals(context) do
    context
    |> World.state(@thread)
    |> StreamState.list("provider-thread")
    |> Enum.map(& &1["goal"])
    |> Enum.reject(&is_nil/1)
  end

  defp texts(context) do
    for %{"params" => %{"prompt" => blocks}} <- FakeAcp.received(context, "session/prompt"),
        %{"type" => "text", "text" => text} <- blocks,
        do: text
  end

  step "OpenCode has no goal set", context do
    context =
      context
      |> FakeAcp.install("opencode", %{}, enabled: true)
      |> FakeAcp.thread(@thread)

    assert goals(context) == []
    context
  end

  # The scenario names both commands: each is sent as its own turn.
  step ~r|^the user sends "/goal clear" or "/goal pause"$|, context do
    context = FakeAcp.send_message(context, "/goal clear")
    FakeAcp.await_run(context, "completed")
    context = FakeAcp.send_message(context, "/goal pause")
    FakeAcp.await_runs(context, 2)
    context
  end

  step "the turn completes with no change", context do
    World.await_stream(World.thread_id(context, @thread), fn state ->
      runs = StreamState.list(state, "run")

      if length(runs) == 2 and Enum.all?(runs, &(&1["status"] == "completed")), do: state
    end)

    # No goal was invented for the thread, and neither command was refused or rewritten
    # on its way to OpenCode.
    assert goals(context) == []
    assert texts(context) == ["/goal clear", "/goal pause"]

    assert [%{"status" => "completed"}, %{"status" => "completed"}] =
             World.runs(context, @thread)

    context
  end

  # --- a goal OpenCode reports ---

  # What OpenCode 2 sends for each change of a session's goal, nil once it is cleared.
  defp goal(status) do
    goal =
      status &&
        %{
          "id" => "goal-1",
          "objective" => "Ship the release",
          "status" => status,
          "rounds" => 0,
          "maxRounds" => 50,
          "boot" => "boot-1",
          "updatedAt" => 1_790_000_000_000
        }

    %{"sessionUpdate" => "session_info_update", "_meta" => %{"opencode/goal" => goal}}
  end

  defp turn(context, text, count) do
    context = FakeAcp.send_message(context, text)
    FakeAcp.await_runs(context, count)
    context
  end

  step "OpenCode sets a goal for the session", context do
    turns =
      for {text, status} <- [
            {"/goal pause", "paused"},
            {"/goal clear", nil},
            {"/goal", "active"}
          ],
          do: %{"match" => text, "steps" => [%{"update" => goal(status)}, %{"text" => "OK."}]}

    context
    |> FakeAcp.install("opencode", %{"version" => "2.4.5", "turns" => turns}, enabled: true)
    |> FakeAcp.thread(@thread)
    |> turn("/goal Ship the release", 1)
  end

  step "the thread shows the goal and its state", context do
    assert [%{"objective" => "Ship the release", "status" => "active"}] = goals(context)
    context
  end

  step "the goal follows OpenCode when it changes or ends", context do
    context = turn(context, "/goal pause", 2)
    assert [%{"objective" => "Ship the release", "status" => "paused"}] = goals(context)
    # The thread's row says why it is at rest.
    World.await_row(World.thread_id(context, @thread), &(&1["goalStatus"] == "paused"))

    # OpenCode's reviewer finds it met with no turn of the thread's under way.
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, World.thread_id(context, @thread))
    %{conn: conn, session_id: session} = :sys.get_state(pid)
    params = %{"sessionId" => session, "update" => goal("complete")}
    send(pid, {:json_rpc, conn, {:notification, "session/update", params}})
    :sys.get_state(pid)
    assert [%{"status" => "complete"}] = goals(context)

    context = turn(context, "/goal clear", 3)
    assert goals(context) == []
    context
  end
end
