defmodule HalC2.ClaudeProjectTrustTest do
  # What a project's own `.claude` folder says of subagents counts only for a project the
  # user trusts, as Claude itself reads it only there.
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  for {name, trusted, ttl, model} <- [
        {"a trusted project's agent file and settings count", true, "1h", "haiku"},
        {"an untrusted project's do not", false, "5m", nil}
      ] do
    @tag trusted: trusted, ttl: ttl, model: model
    test name, %{tmp_dir: dir, trusted: trusted, ttl: ttl, model: model} do
      home = Path.join(dir, "claude-home")
      File.mkdir_p!(home)
      World.put_os_env("CLAUDE_CONFIG_DIR", home)

      for name <- ["", "SUBAGENT_"],
          do: World.put_os_env("CLAUDE_CODE_#{name}PROMPT_CACHE_TTL", nil)

      for name <- ["", "_FORCE"], do: World.put_os_env("CLAUDE_CODE_SUBAGENT_MODEL#{name}", nil)
      cache(home, "5m")

      context =
        %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
        |> World.create_project("shop", %{"trusted" => trusted})
        |> then(&World.put_client(&1, World.client(&1)))
        |> World.fake_providers()

      project = Path.join(World.project(context, "shop").root, ".claude")
      File.mkdir_p!(Path.join(project, "agents"))
      cache(project, "1h")

      File.write!(
        Path.join(project, "agents/reviewer.md"),
        "---\nname: reviewer\nmodel: haiku\n---\n"
      )

      context = World.launch_on(context, "parent", "codex", "wait for it")
      World.await_runs(context, "parent", ["running"])
      World.await_row(World.thread_id(context, "parent"), & &1)
      input = %{"task" => "wait here", "target" => %{"providerInstanceId" => "claudeAgent"}}

      {:ok, %{"childThreadId" => child}} =
        World.mcp_tool(context, "parent", "delegate_task", input, "codex")

      context = put_in(context, [:threads, "child"], child)
      World.await_provider_log(context, "claude", &(get_in(&1, ["in", "type"]) == "user"))

      assert [^ttl] =
               for(
                 %{"env" => env} <- World.provider_log(context, "claude"),
                 do: env["CLAUDE_CODE_PROMPT_CACHE_TTL"]
               )

      [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, child)
      send(pid, {:claude, :sys.get_state(pid, :infinity).session, {:message, review()}})
      started = &List.first(StreamState.list(&1, "subagent"))
      assert (context |> World.await_state("child", started) |> started.())["model"] == model
    end
  end

  defp cache(folder, ttl) do
    settings = JSON.encode!(%{"subagentPromptCacheTtl" => ttl})
    File.write!(Path.join(folder, "settings.json"), settings)
  end

  defp review do
    input = %{"description" => "Review", "prompt" => "Look", "subagent_type" => "reviewer"}
    call = %{"type" => "tool_use", "id" => "agent-1", "name" => "Agent", "input" => input}
    message = %{"id" => "m-1", "role" => "assistant", "content" => [call]}
    %{"type" => "assistant", "message" => message}
  end
end
