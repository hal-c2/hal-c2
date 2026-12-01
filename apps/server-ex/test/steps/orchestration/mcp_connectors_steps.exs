defmodule HalC2.Steps.Orchestration.McpConnectors do
  @moduledoc """
  Steps for `features/mc/orchestration/mcp-connectors.feature`: the user's own
  MCP connectors (`HalC2.Mcp.Connectors`), written through `HalC2.Settings` as
  a client saves them and read off what each provider session was given. The
  Background's project and Codex thread are `HalC2.Steps.Orchestration.McpServer`'s.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Mcp.Connectors
  alias HalC2.Test.Mc.World

  @token "conn-token-123"

  # --- configuring --------------------------------------------------------------

  step "the user configured a stdio MCP connector {string} running {string} with a secret token",
       %{args: [name, command]} = context do
    configure(context, %{
      "id" => "conn-#{name}",
      "name" => name,
      "transport" => "stdio",
      "command" => command,
      "args" => ["--read-only"],
      "env" => [%{"name" => "TOKEN", "value" => @token, "sensitive" => true}]
    })
  end

  step "the user configured an HTTP MCP connector {string} at {string} with a secret authorization header",
       %{args: [name, url]} = context do
    configure(context, %{
      "id" => "conn-#{name}",
      "name" => name,
      "transport" => "http",
      "url" => url,
      "headers" => [
        %{"name" => "Authorization", "value" => "Bearer #{@token}", "sensitive" => true}
      ]
    })
  end

  step "the user turned the connector {string} off", %{args: [name]} = context do
    edit_connectors(context, fn connectors ->
      Enum.map(connectors, fn
        %{"name" => ^name} = connector -> Map.put(connector, "enabled", false)
        connector -> connector
      end)
    end)
  end

  step "the user removed the connector {string}", %{args: [name]} = context do
    edit_connectors(context, &Enum.reject(&1, fn connector -> connector["name"] == name end))
  end

  step "project {string} turned the connector {string} off",
       %{args: [project, name]} = context do
    id = World.project(context, project).id
    {settings, version} = HalC2.Settings.get()
    overrides = Map.get(settings, "projectSettingsOverrides", %{})

    settings =
      Map.put(
        settings,
        "projectSettingsOverrides",
        Map.put(overrides, id, %{"disabledMcpConnectors" => ["conn-#{name}"]})
      )

    {:ok, _} = HalC2.Settings.put(settings, version)
    context
  end

  # --- what a session was given ---------------------------------------------------

  step "the agent is given the connector {string} as the command {string} with its token in its environment",
       %{args: [name, command]} = context do
    server = codex_server(context, name)
    assert server["command"] == command
    assert server["args"] == ["--read-only"]
    assert server["env"]["TOKEN"] == @token
    context
  end

  step "the agent is given the connector {string} at that address with its authorization header",
       %{args: [name]} = context do
    server = codex_server(context, name)
    assert server["url"] == "https://mcp.example.test/v1"
    assert server["http_headers"]["Authorization"] == "Bearer #{@token}"
    context
  end

  step "the agent is still given the {string} server", %{args: [name]} = context do
    assert %{"url" => url} = codex_server(context, name)
    assert String.ends_with?(url, "/mcp")
    context
  end

  step "the agent is given no connector {string}", %{args: [name]} = context do
    servers = get_in(latest_session(context), ["params", "config", "mcp_servers"]) || %{}
    refute Map.has_key?(servers, name)
    context
  end

  step "the agent's {string} server is HAL-C2's own, not the command {string}",
       %{args: [name, _command]} = context do
    server = codex_server(context, name)
    assert String.ends_with?(server["url"], "/mcp")
    refute Map.has_key?(server, "command")
    context
  end

  step "the connector {string} is still on for other projects", %{args: [name]} = context do
    assert [%{name: ^name}] =
             context
             |> stored_settings()
             |> HalC2.Settings.resolve(nil)
             |> Connectors.enabled()

    context
  end

  # --- secrets ---------------------------------------------------------------------

  step "the settings document says the token is redacted and carries no token", context do
    {settings, _version} = HalC2.Settings.get()
    assert [%{"env" => [%{"value" => "", "valueRedacted" => true}]}] = settings["mcpConnectors"]
    refute inspect(settings) =~ @token
    context
  end

  step "the settings file on disk carries no token", context do
    path = Path.join(HalC2.Paths.config_dir(), "settings.json")
    refute File.read!(path) =~ @token
    context
  end

  step "no secret of the connector {string} is kept", %{args: [_name]} = context do
    dir = Path.join(HalC2.Paths.data_dir(), "secrets")
    assert Path.wildcard(Path.join(dir, "mcp-connector-*.bin")) == []
    context
  end

  # --- Claude and Muse shapes -------------------------------------------------------

  step "a Claude agent of {string} is given the {string} server and both connectors in Claude's shape",
       %{args: [thread, name]} = context do
    thread_id = World.thread_id(context, thread)
    mcp = HalC2.Mcp.for_agent(thread_id, "claudeAgent")
    servers = HalC2.Claude.Protocol.mcp_servers(mcp, Connectors.for_thread(thread_id))

    assert %{"type" => "http", "url" => url} = servers[name]
    assert String.ends_with?(url, "/mcp")

    assert servers["github"] == %{
             "type" => "stdio",
             "command" => "github-mcp",
             "args" => ["--read-only"],
             "env" => %{"TOKEN" => @token}
           }

    assert servers["docs"] == %{
             "type" => "http",
             "url" => "https://mcp.example.test/v1",
             "headers" => %{"Authorization" => "Bearer #{@token}"}
           }

    context
  end

  step "a Muse agent of {string} is given the connector {string} as an optional HTTP server",
       %{args: [thread, name]} = context do
    servers = muse_servers(context, thread)

    assert servers[name] == %{
             "transport" => "streamableHttp",
             "mode" => "optional",
             "url" => "https://mcp.example.test/v1",
             "headers" => %{"Authorization" => "Bearer #{@token}"}
           }

    context
  end

  step "a Muse agent of {string} is given no connector {string}",
       %{args: [thread, name]} = context do
    refute Map.has_key?(muse_servers(context, thread), name)
    context
  end

  # --- ACP sessions ------------------------------------------------------------------

  step "the ACP agent is given the connector {string} as the command {string} with its token in its environment",
       %{args: [name, command]} = context do
    assert [server] = acp_servers(context, name)
    assert server["command"] == command
    assert %{"name" => "TOKEN", "value" => @token} in server["env"]
    context
  end

  step "the ACP agent is given the connector {string} at that address with its authorization header",
       %{args: [name]} = context do
    assert [server] = acp_servers(context, name)
    assert server["type"] == "http"
    assert server["url"] == "https://mcp.example.test/v1"
    assert %{"name" => "Authorization", "value" => "Bearer #{@token}"} in server["headers"]
    context
  end

  step "the ACP agent is given no connector {string}", %{args: [name]} = context do
    assert acp_servers(context, name) == []
    context
  end

  # --- helpers -------------------------------------------------------------------------

  defp configure(context, connector) do
    edit_connectors(context, &(&1 ++ [connector]))
  end

  defp edit_connectors(context, edit) do
    {settings, version} = HalC2.Settings.get()
    connectors = edit.(settings["mcpConnectors"] || [])
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "mcpConnectors", connectors), version)
    context
  end

  defp stored_settings(_context) do
    {settings, _version} = HalC2.Settings.get()
    settings
  end

  defp latest_session(context) do
    assert [_ | _] = sessions = World.codex_sessions(context)
    List.last(sessions)
  end

  defp codex_server(context, name) do
    server = get_in(latest_session(context), ["params", "config", "mcp_servers", name])
    assert server, "the Codex session was given no MCP server #{inspect(name)}"
    server
  end

  defp muse_servers(context, thread) do
    thread
    |> then(&World.thread_id(context, &1))
    |> Connectors.for_thread()
    |> Connectors.muse()
  end

  defp acp_servers(context, name) do
    params = World.acp_requests(context, "session/new") |> List.last()
    assert params, "the fake ACP agent was given no session"
    Enum.filter(params["mcpServers"] || [], &(&1["name"] == name))
  end
end
