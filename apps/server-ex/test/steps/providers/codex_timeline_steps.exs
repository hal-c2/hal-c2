defmodule HalC2.Steps.Providers.CodexTimeline do
  @moduledoc """
  Steps for what a thread shows of Codex's own reports in `features/providers/codex.feature`:
  an MCP server that did not start, and the command a subagent runs. Codex runs on
  `fake_codex.py`; a subagent's reports are sent to the thread's runtime as the app-server
  would send them.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @thread "Codex work"

  # --- an MCP server that does not start ----------------------------------------------------

  @mcp_error "MCP client for `example_mcp` failed to start: handshaking with MCP server failed"

  step "a Codex thread starts a turn with a configured MCP server that fails to start", context do
    context = World.fake_providers(context)
    World.put_os_env("FAKE_CODEX_MCP_FAILED", "example_mcp: " <> @mcp_error)
    World.launch_on(context, @thread, "codex", "hello")
  end

  step "the thread shows a notice naming the failed MCP server and its error", context do
    World.await_runs(context, @thread, ["completed"])
    assert [notice] = notices(context)
    assert notice["title"] == "MCP server example_mcp failed to start"
    assert notice["message"] == @mcp_error
    assert notice["status"] == "completed"
    assert notice["runId"] == World.latest_run(context, @thread)["id"]

    # The same app-server's next turn does not say it again.
    context = World.post_message(context, @thread, "again")
    World.await_runs(context, @thread, ["completed", "completed"])
    assert notices(context) == [notice]
    context
  end

  defp notices(context) do
    for %{"type" => "system_notice"} = item <-
          StreamState.list(World.stream(context, @thread), "turn-item"),
        do: item
  end

  # --- the command a subagent runs ----------------------------------------------------------

  step "Codex spawned a native subagent that is running {string}", %{args: [command]} = context do
    context |> subagent_runs(@thread, "native-child-1", command) |> Map.put(:command, command)
  end

  step "the subagent row shows the child's current command progress", context do
    await_command(context, @thread, "running", context.command)

    # The next thing it starts takes its place, a tool it calls too.
    child_item(context, @thread, "native-child-1", %{
      "type" => "mcpToolCall",
      "id" => "native-child-1-tool",
      "server" => "docs",
      "tool" => "search_docs"
    })

    await_command(context, @thread, "running", "search_docs")
    child_command(context, @thread, "native-child-1", "again", context.command)
    await_command(context, @thread, "running", context.command)
    context
  end

  step "when the child finishes or the thread reopens idle, the live command progress is cleared",
       context do
    # Codex says the child finished.
    collab(context, @thread, "completed", "native-child-1", %{
      "status" => "completed",
      "message" => "green"
    })

    await_command(context, @thread, "completed", nil)

    # The MC goes while the child of another thread runs: the thread opened again, with
    # nothing running, shows no command.
    title = "Codex reopened"
    context = subagent_runs(context, title, "native-child-2", context.command)
    await_command(context, title, "running", context.command)
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    await_command(context, title, "interrupted", nil)
    context
  end

  # Codex starts `child` in the running turn of thread `title`, and it runs `command`.
  defp subagent_runs(context, title, child, command) do
    context = context |> World.fake_providers() |> World.launch_on(title, "codex", "wait for me")
    World.await_running(context, title)
    collab(context, title, "started", child, %{"status" => "running"})
    child_command(context, title, child, "cmd", command)
    context
  end

  defp collab(context, title, event, child, agent) do
    {_, runtime} = World.codex_runtime(context, title)

    World.codex_notify(context, title, "item/#{event}", %{
      "threadId" => runtime.native_thread_id,
      "turnId" => runtime.turn.native_turn_id,
      "item" => %{
        "type" => "collabAgentToolCall",
        "id" => "collab-1",
        "tool" => "spawnAgent",
        "prompt" => "Run the tests",
        "senderThreadId" => runtime.native_thread_id,
        "receiverThreadIds" => [child],
        "status" => if(event == "started", do: "inProgress", else: "completed"),
        "agentsStates" => %{child => agent}
      }
    })
  end

  defp child_command(context, title, child, id, command) do
    child_item(context, title, child, %{
      "type" => "commandExecution",
      "id" => "#{child}-#{id}",
      "command" => command
    })
  end

  defp child_item(context, title, child, item) do
    World.codex_notify(context, title, "item/started", %{
      "threadId" => child,
      "turnId" => "#{child}-turn",
      "item" => item
    })
  end

  # Waits until the thread's one subagent and its row both read as `status` and show
  # `command`, or none.
  defp await_command(context, title, status, command) do
    World.await_value(context, title, fn state ->
      with [subagent] <- StreamState.list(state, "subagent"),
           row = StreamState.get(state, "turn-item")["turn-item:subagent:#{subagent["id"]}"],
           do: Enum.all?([subagent, row], &({&1["status"], &1["progress"]} == {status, command}))
    end)
  end
end
