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
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc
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

  # --- a project's .mcp.json ----------------------------------------------------------

  step "project {string} has a .mcp.json with a stdio server {string} running {string}",
       %{args: [project, name, command]} = context do
    project_server(context, project, name, %{"command" => command})
  end

  step "project {string} has a .mcp.json server {string} whose environment asks for {string} and {string}",
       %{args: [project, name, first, second]} = context do
    project_server(context, project, name, %{
      "command" => "#{name}-mcp",
      "env" => %{"FIRST" => first, "SECOND" => second}
    })
  end

  step "project {string} has a .mcp.json server {string} whose environment asks for {string}",
       %{args: [project, name, value]} = context do
    project_server(context, project, name, %{
      "command" => "#{name}-mcp",
      "env" => %{"VALUE" => value}
    })
  end

  step "project {string} has a .mcp.json with an HTTP server {string} at {string}",
       %{args: [project, name, url]} = context do
    project_server(context, project, name, %{"type" => "http", "url" => url})
  end

  step "project {string} has a .mcp.json that is not valid JSON", %{args: [project]} = context do
    File.write!(mcp_json(context, project), "{\"mcpServers\": {")
    context
  end

  step "the MC lists the server {string} of project {string} as loaded from {string}",
       %{args: [name, project, source]} = context do
    {config, context} = project_config(context, project)
    assert %{"state" => "loaded", "source" => ^source, "errors" => []} = config
    assert [%{"name" => ^name, "overriddenBy" => nil}] = config["servers"]
    context
  end

  step "the MC lists the .mcp.json of project {string} as not loaded because the project is untrusted",
       %{args: [project]} = context do
    {config, context} = project_config(context, project)
    assert %{"state" => "untrusted", "servers" => []} = config
    context
  end

  step "the MC lists the server {string} of project {string} as overridden by the user's connector",
       %{args: [name, project]} = context do
    {config, context} = project_config(context, project)
    assert [%{"name" => ^name, "overriddenBy" => "connector"}] = config["servers"]
    context
  end

  step "the MC lists the .mcp.json of project {string} with the error {string}",
       %{args: [project, message]} = context do
    {config, context} = project_config(context, project)
    assert %{"state" => "error", "errors" => [error]} = config
    assert error =~ message
    context
  end

  # --- what a session was given ---------------------------------------------------

  step "the agent is given the connector {string} as the command {string}",
       %{args: [name, command]} = context do
    assert codex_server(context, name)["command"] == command
    context
  end

  step "the agent is given the connector {string} with {string} in its environment",
       %{args: [name, value]} = context do
    assert codex_server(context, name)["env"] == %{"VALUE" => value}
    context
  end

  step "the ACP agent is given the connector {string} as the command {string}",
       %{args: [name, command]} = context do
    assert [%{"command" => ^command}] = acp_servers(context, name)
    context
  end

  step "the Claude agent is given no connector {string}", %{args: [name]} = context do
    assert [_ | _] = starts = World.claude_mcp_servers(context)
    refute Map.has_key?(List.last(starts), name)
    context
  end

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

  # --- Claude and Muse sessions ------------------------------------------------------

  @claude_thread "claude caller"
  @muse_thread "muse caller"

  step "a Claude thread starts its agent", context do
    context =
      context
      |> World.create_thread(@claude_thread, "demo", %{
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-haiku"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })
      |> World.send_turn(@claude_thread, "hello")

    World.await_runs(context, @claude_thread, ["completed"])
    context
  end

  # What the fake Claude CLI was handed over stdin (`World.claude_mcp_servers/1`).
  step "the Claude agent is given the {string} server and both connectors in Claude's shape",
       %{args: [name]} = context do
    assert [_ | _] = starts = World.claude_mcp_servers(context)
    servers = List.last(starts)

    assert %{"type" => "http", "url" => url} = servers[name]
    assert String.ends_with?(url, "/mcp")

    # The fake logs every server with the headers it expanded, a stdio one's empty.
    assert Map.delete(servers["github"], "headers") == %{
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

  # The runtime's state is what `HalC2.Subprocess.Durable` snapshots to disk.
  step "the Claude agent's runtime keeps no connector's secret", context do
    thread_id = World.thread_id(context, @claude_thread)
    assert [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, thread_id)
    state = :sys.get_state(runtime)
    refute inspect(state, limit: :infinity, printable_limit: :infinity) =~ @token
    context
  end

  step "a Muse thread starts its session", context do
    Mc.ensure(HalC2.Mcp)

    context =
      context
      |> FakeAcp.install_muse(%{},
        enabled: true,
        turns: [%{"match" => "hello", "steps" => [%{"text" => "Done."}]}]
      )
      |> FakeAcp.thread(@muse_thread)
      |> FakeAcp.send_message("hello")

    FakeAcp.await_run(context, "completed")
    context
  end

  step "the Muse session is given the connector {string} as an optional HTTP server",
       %{args: [name]} = context do
    assert muse_servers(context)[name] == %{
             "transport" => "streamableHttp",
             "mode" => "optional",
             "url" => "https://mcp.example.test/v1",
             "headers" => %{"Authorization" => "Bearer #{@token}"}
           }

    context
  end

  step "the Muse session is given no connector {string}", %{args: [name]} = context do
    refute Map.has_key?(muse_servers(context), name)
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

  # --- a connector's event stream --------------------------------------------------------

  # The MC reads an MCP server's answers when it carries them for an agent, over the
  # agent's own ACP connection or its stdin; both go through `HalC2.Mcp.Bridge.Http`.
  step "a connector responds with {string}", %{args: [media_type]} = context do
    progress = %{"jsonrpc" => "2.0", "method" => "notifications/progress"}

    route = fn conn ->
      %{"id" => id} = JSON.decode!(conn.assigns.fake_http_body)
      answer = %{"jsonrpc" => "2.0", "id" => id, "result" => %{"tools" => []}}
      body = for m <- [progress, answer], do: "event: message\ndata: #{JSON.encode!(m)}\n\n"

      # As it is written, not as `put_resp_content_type/2` would have it.
      conn
      |> Plug.Conn.prepend_resp_headers([{"content-type", media_type}])
      |> Plug.Conn.send_resp(200, body)
    end

    {base, _log} = HalC2.Test.FakeHttp.start(%{"/mcp" => route})
    Map.merge(context, %{connector: base <> "/mcp", streamed: progress, media_type: media_type})
  end

  step "the MC reads the streamed messages", context do
    test = self()
    emit = &send(test, {:payload, &1})
    ask = JSON.encode!(%{"jsonrpc" => "2.0", "id" => 7, "method" => "tools/list"})

    assert {:ok, 200, headers} =
             HalC2.Mcp.Bridge.Http.post(context.connector, %{}, ask, emit)

    assert headers["content-type"] == context.media_type
    assert_received {:payload, first}
    assert_received {:payload, %{"id" => 7, "result" => %{"tools" => []}}}
    assert first == context.streamed

    over_acp =
      ExUnit.Callbacks.start_supervised!(
        {HalC2.Mcp.OverAcp, endpoint: context.connector, authorization: "Bearer test"}
      )

    {:ok, connection} = HalC2.Mcp.OverAcp.connect(over_acp, "hal-c2")

    assert HalC2.Mcp.OverAcp.message(over_acp, connection, "tools/list") ==
             {:ok, %{"tools" => []}}

    context
  end

  # --- helpers -------------------------------------------------------------------------

  defp configure(context, connector) do
    edit_connectors(context, &(&1 ++ [connector]))
  end

  # Settings may not be running yet when a scenario configures connectors before its
  # providers start (`features/providers/workspace-trust.feature`).
  defp edit_connectors(context, edit) do
    Mc.ensure(HalC2.Settings)
    {settings, version} = HalC2.Settings.get()
    connectors = edit.(settings["mcpConnectors"] || [])
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "mcpConnectors", connectors), version)
    context
  end

  defp mcp_json(context, project),
    do: Path.join(World.project(context, project).root, HalC2.Mcp.ProjectConfig.file_name())

  # Adds one server to the project's .mcp.json, keeping the ones already there.
  defp project_server(context, project, name, server) do
    path = mcp_json(context, project)

    servers =
      case File.read(path) do
        {:ok, text} -> Jason.decode!(text)["mcpServers"]
        {:error, :enoent} -> %{}
      end

    File.write!(path, Jason.encode!(%{"mcpServers" => Map.put(servers, name, server)}))
    context
  end

  # The project's row in what Settings reads over the socket.
  defp project_config(context, project) do
    id = World.project(context, project).id
    {%{"projects" => projects}, context} = World.call!(context, "mcpConnectors.projectConfigs")
    assert [config] = Enum.filter(projects, &(&1["projectId"] == id))
    {config, context}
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

  # The servers the fake Muse host's last session was started with.
  defp muse_servers(context) do
    assert [_ | _] = starts = FakeAcp.received(context, "session/start")
    List.last(starts)["params"]["config"]["mcpServers"] || %{}
  end

  defp acp_servers(context, name) do
    params = World.acp_requests(context, "session/new") |> List.last()
    assert params, "the fake ACP agent was given no session"
    Enum.filter(params["mcpServers"] || [], &(&1["name"] == name))
  end
end
