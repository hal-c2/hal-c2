defmodule HalC2.Orchestration.McpServersTest do
  # hal-c2#4224: what an agent says of its MCP servers goes into the MC's log, so nothing
  # but their names and states may come out of it.
  use ExUnit.Case, async: false

  alias HalC2.Orchestration.McpServers
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Review"

  # As Claude Code answers `mcp_status`: each server with its whole configuration.
  @claude_says %{
    "mcpServers" => [
      %{
        "name" => "hal-c2",
        "status" => "connected",
        "serverInfo" => %{"name" => "hal-c2", "version" => "1"},
        "config" => %{
          "type" => "http",
          "url" => "http://127.0.0.1:1/leaked-url",
          "headers" => %{"Authorization" => "Bearer leaked-token"}
        },
        "tools" => [%{"name" => "code_review_report"}]
      },
      %{
        "name" => "db",
        "status" => "failed",
        "error" => "leaked-error",
        "config" => %{
          "command" => "db",
          "args" => ["--password=leaked-arg"],
          "env" => %{"K" => "leaked-env"}
        }
      },
      %{"name" => "odd", "status" => %{"leaked" => "status"}}
    ]
  }

  defp working(dir, instance) do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.launch_on(@thread, instance, "wait for me")

    World.await_running(context, @thread)
    World.thread_id(context, @thread)
  end

  test "Claude's servers come as names and states alone", %{tmp_dir: dir} do
    World.put_env("FAKE_CLAUDE_MCP_STATUS", JSON.encode!(@claude_says))

    assert McpServers.states(working(dir, "claudeAgent")) ==
             {:ok,
              [
                %{"name" => "hal-c2", "state" => "connected"},
                %{"name" => "db", "state" => "failed"},
                %{"name" => "odd", "state" => "unknown"}
              ]}
  end

  test "a Claude that says nothing of them is not known", %{tmp_dir: dir} do
    World.put_env("FAKE_CLAUDE_MCP_STATUS", "{}")

    assert McpServers.states(working(dir, "claudeAgent")) ==
             {:error, "not known: its agent did not say"}
  end

  test "Codex's servers come with whether they have tools", %{tmp_dir: dir} do
    assert McpServers.states(working(dir, "codex")) ==
             {:ok, [%{"name" => "weather", "state" => "ready"}]}
  end

  test "a thread with no agent running has none to tell", %{tmp_dir: dir} do
    _ = working(dir, "codex")

    assert McpServers.states("no-such-thread") ==
             {:error, "not known: its agent has no live session that says"}
  end
end
