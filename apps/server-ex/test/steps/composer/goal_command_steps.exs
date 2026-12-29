defmodule HalC2.Steps.Composer.GoalCommand do
  @moduledoc """
  Steps for the Rule "A goal command takes over the running turn on Codex and Claude" of
  `features/composer/queue-and-steer.feature`.

  The fakes keep a turn whose text says "wait" running until it is interrupted, and a goal
  with "wait" in it so too. Codex's goal is the fake's own (`fake_codex_goals.py`).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @paused ~s({"objective": "ship the fix", "status": "paused"})
  @caller "Another agent"

  # Every way into a running turn, each on a working thread of its own with "later" queued.
  step ~r/^the user sends "(?<command>[^"]+)" from the composer, the queue's Steer or a HAL-C2 tool$/,
       %{args: [command]} = context do
    if command == "/goal resume", do: World.put_os_env("FAKE_CODEX_GOAL", @paused)
    provider = if World.current(context) == "Claude thread", do: "Claude", else: "Codex"
    Mc.ensure(HalC2.Mcp)

    context =
      context |> World.create_thread(@caller) |> World.numbered_run(@caller, 1, "running")

    {context, threads} =
      Enum.reduce(~w(composer steer tool tool_steer)a, {context, []}, fn way, {context, done} ->
        title = "#{provider} by #{way}"
        context = World.working_thread(context, title, provider)
        {{:ok, _}, context} = World.send_message(context, title, "later")
        working = Enum.find(World.runs(context, title), &(&1["status"] == "running"))
        context = goal_by(way, context, title, command, working["id"])
        {context, [{title, working["id"]} | done]}
      end)

    Map.merge(context, %{goal_threads: threads, goal_provider: provider})
  end

  step "the running turn stops", context do
    for {title, working} <- stopped(context) do
      state = World.await_thread(context, title, &(status(&1, working) == "interrupted"))
      assert StreamState.get(state, "run")[working]["steeredByRunId"] != nil
    end

    # A clear or a pause then does its work, in a turn of its own.
    unless context[:goal_threads],
      do: World.await_runs(context, World.current(context), ["interrupted", "completed"])

    context
  end

  step ~r/^"(?<command>[^"]+)" runs next, ahead of the rest of the queue$/,
       %{args: [command]} = context do
    for {title, working} <- context.goal_threads do
      # The goal is the provider's, in the command's own run.
      World.await_thread(context, title, fn state ->
        goal = goal(state)
        goal["objective"] == "ship the fix" and goal["status"] in ~w(active complete)
      end)

      goal = World.run_for(context, title, command)
      assert goal["status"] in ~w(running completed)
      assert World.runs(context, title) |> hd() |> Map.get("steeredByRunId") == goal["id"]

      # Codex's fake finishes the goal and Claude's works on, so "later" is behind either way.
      if context.goal_provider == "Codex",
        do: World.await_runs(context, title, ~w(interrupted completed completed))

      assert [^working, run_id, later] = Enum.map(World.runs(context, title), & &1["id"])
      assert run_id == goal["id"]
      assert later == World.run_for(context, title, "later")["id"]
    end

    assert World.codex_requests(context, "turn/steer") == []
    context
  end

  step "the goal drives the running turn", context do
    context = codex_thread(context, "Goal thread")
    {{:ok, _}, context} = World.send_message(context, "Goal thread", "/goal wait for the release")
    World.await_thread(context, "Goal thread", &(goal(&1)["status"] == "active"))
    [%{"status" => "running", "id" => id}] = World.runs(context, "Goal thread")
    as_composer(%{context | current: "Goal thread"}, id)
  end

  # The thread has a goal, which Codex is not working toward.
  step "a turn the user started is running", context do
    World.put_os_env("FAKE_CODEX_GOAL", @paused)
    context = World.working_thread(context, "User's thread")
    [%{"status" => "running", "id" => id}] = World.runs(context, "User's thread")
    context = as_composer(%{context | current: "User's thread"}, id)
    Map.put(context, :turn_ends, &turn_ends/1)
  end

  step "the turn is only finishing its background work", context do
    World.put_os_env("FAKE_CODEX_GOAL", @paused)
    title = "Background thread"
    context = codex_thread(context, title)
    {{:ok, _}, context} = World.send_message(context, title, "serve it in the background")
    World.await_runs(context, title, ["completed"])
    assert [%{"status" => "running"}] = commands(context, title)
    context = as_composer(%{context | current: title}, nil)
    # "the background work keeps running" is Claude's step too (`HalC2.Steps.Providers.Claude`).
    Map.put(context, :background_kept, &background_kept/1)
  end

  step "the user sets a goal and later clears it", context do
    shown =
      for {title, commands} <- [
            {"Codex goal", ["/goal wait for the release", "/goal pause", "/goal clear"]},
            {"Claude goal", ["/goal wait for the release", "/goal clear"]}
          ],
          into: %{} do
        instance = if title == "Claude goal", do: "claudeAgent", else: "codex"

        World.create_thread(context, title, nil, %{
          "modelSelection" => %{"instanceId" => instance, "model" => "model"}
        })
        |> then(&{title, {&1, commands}})
      end

    Enum.reduce(shown, context, fn {title, {made, commands}}, context ->
      context = put_in(context.threads[title], made.threads[title])

      states =
        for command <- commands do
          {{:ok, _}, _} = composer(context, title, command)

          wanted =
            case command do
              "/goal clear" -> nil
              "/goal pause" -> "paused"
              _ -> "active"
            end

          state = World.await_thread(context, title, &(goal(&1)["status"] == wanted))
          {command, goal(state)}
        end

      World.await_thread(context, title, fn state ->
        state
        |> StreamState.list("run")
        |> Enum.all?(&(&1["status"] in ~w(interrupted completed)))
      end)

      Map.update(context, :goals_shown, %{title => states}, &Map.put(&1, title, states))
    end)
  end

  step "the thread shows the goal's state", context do
    assert [{_, %{"objective" => "wait for the release", "status" => "active"}}, paused, cleared] =
             context.goals_shown["Codex goal"]

    assert {"/goal pause", %{"objective" => "wait for the release", "status" => "paused"}} =
             paused

    assert {"/goal clear", nil} = cleared

    assert [{_, %{"objective" => "wait for the release", "status" => "active"}}, ^cleared] =
             context.goals_shown["Claude goal"]

    context
  end

  step ~s(no "Goal set", "Goal cleared" or "Goal paused" reply appears in the conversation),
       context do
    for title <- Map.keys(context.goals_shown),
        said <- replies(context, title),
        do: refute(said =~ ~r/^Goal (set|cleared|paused)/)

    context
  end

  step ~s("No goal set" still answers a goal command with nothing to act on), context do
    for title <- Map.keys(context.goals_shown) do
      {{:ok, _}, _} = composer(context, title, "/goal clear")

      World.await_thread(context, title, fn _ ->
        String.starts_with?(List.last(replies(context, title)) || "", "No goal set")
      end)
    end

    context
  end

  # The turn was left to end by itself, with the command waiting behind it: neither stopped
  # for it nor given it.
  defp turn_ends(context) do
    title = World.current(context)
    assert [{"/goal clear", _}] = World.queued(context, title)
    World.complete_codex_turn(context, title)
    World.await_runs(context, title, ["completed", "completed"])
    assert World.codex_requests(context, "turn/interrupt") == []
    assert World.codex_requests(context, "turn/steer") == []
    assert goal(World.stream(context, title)) == nil
  end

  # The command ran in a turn of its own, and Codex was asked to stop nothing.
  defp background_kept(context) do
    title = World.current(context)
    World.await_runs(context, title, ["completed", "completed"])
    assert [%{"status" => "running"}] = commands(context, title)
    assert World.codex_requests(context, "turn/interrupt") == []
    assert World.codex_requests(context, "thread/backgroundTerminals/terminate") == []
  end

  # --- ways in ----------------------------------------------------------------------

  defp goal_by(:composer, context, title, command, _working) do
    {{:ok, _}, context} = composer(context, title, command)
    context
  end

  defp goal_by(:steer, context, title, command, working) do
    {{:ok, _}, context} = World.send_message(context, title, command)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "queued-message.promote-to-steer",
        "threadId" => World.thread_id(context, title),
        "queuedRunId" => World.run_for(context, title, command)["id"],
        "targetRunId" => working
      })

    context
  end

  defp goal_by(:tool, context, title, command, _working) do
    assert {:ok, %{"messageId" => _}} =
             World.mcp_tool(context, @caller, "hal_c2_thread_send", %{
               "threadId" => World.thread_id(context, title),
               "message" => command
             })

    context
  end

  defp goal_by(:tool_steer, context, title, command, working) do
    {{:ok, _}, context} = World.send_message(context, title, command)

    assert {:ok, _} =
             World.mcp_tool(context, @caller, "hal_c2_queue_promote_to_steer", %{
               "threadId" => World.thread_id(context, title),
               "queuedRunId" => World.run_for(context, title, command)["id"],
               "targetRunId" => working
             })

    context
  end

  # As the composer sends a message: the MC decides what the turn does with it.
  defp composer(context, title, text) do
    World.send_message(context, title, text, %{
      "deliveryIntent" => "auto",
      "dispatchMode" => %{"type" => "start_immediately"}
    })
  end

  # What "the user sends ..." sends from here on, and the turn the outcome is about.
  defp as_composer(context, working) do
    Map.merge(context, %{
      working_run: working,
      send_message: fn context, text ->
        {{:ok, _}, context} = composer(context, World.current(context), text)
        context
      end
    })
  end

  defp stopped(%{goal_threads: threads}), do: threads
  defp stopped(context), do: [{World.current(context), context.working_run}]

  defp codex_thread(context, title) do
    World.create_thread(context, title, nil, %{
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
    })
  end

  defp status(state, run_id), do: StreamState.get(state, "run")[run_id]["status"]

  defp goal(state),
    do: state |> StreamState.list("provider-thread") |> Enum.find_value(& &1["goal"])

  defp commands(context, title) do
    context
    |> World.stream(title)
    |> StreamState.list("turn-item")
    |> Enum.filter(&(&1["type"] == "command_execution"))
  end

  defp replies(context, title) do
    context
    |> World.stream(title)
    |> StreamState.list("message")
    |> Enum.filter(&(&1["role"] == "assistant"))
    |> Enum.map(& &1["text"])
  end
end
