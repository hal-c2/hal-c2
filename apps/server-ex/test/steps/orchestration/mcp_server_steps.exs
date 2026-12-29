defmodule HalC2.Steps.Orchestration.McpServer do
  @moduledoc """
  Steps for `features/mc/orchestration/mcp-server.feature`: the `hal-c2` MCP
  server, driven through `HalC2.Mcp.handle/2` as the agent of a thread would call it.

  Raw answers are kept in `context.mcp_response` (`{status, body}`); tool outcomes in
  `context.mcp_result` (see `HalC2.Test.Mc.World.mcp_tool/5`). What the fake Codex CLI
  was given for a session comes from `World.codex_sessions/1`.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Test.Mc.World

  @claude_thread "claude work"
  @acp_thread "acp work"

  # --- background ------------------------------------------------------------------

  step "thread {string} in {string} runs on {string} in full-access mode and default interaction mode",
       %{args: [thread, project, instance]} = context do
    context
    |> World.providers()
    |> World.create_thread(thread, project, %{
      "modelSelection" => %{"instanceId" => instance, "model" => "gpt-5.4"},
      "runtimeMode" => "full-access",
      "interactionMode" => "default"
    })
  end

  step "{string} has a turn running on {string}", %{args: [thread, "codex"]} = context do
    context = World.send_turn(context, thread, "wait for it")
    await_active(context, thread)
    context
  end

  # --- credentials -----------------------------------------------------------------

  step("a run of {string} starts on {string}", %{args: [thread, "codex"]} = context,
    do: new_session(context, thread)
  )

  step("a run of {string} starts", %{args: [thread]} = context, do: new_session(context, thread))

  step "the agent is given the {string} server with a bearer credential for {string} on {string}",
       %{args: [name, thread, instance]} = context do
    server = get_in(latest_session(context), ["params", "config", "mcp_servers", name])
    assert %{"url" => url, "http_headers" => %{"Authorization" => "Bearer " <> _ = auth}} = server
    assert String.ends_with?(url, "/mcp")
    assert HalC2.Mcp.server(World.thread_id(context, thread), instance).authorization == auth

    # The credential acts as that thread.
    assert {200, %{"result" => %{"structuredContent" => %{"thread" => %{"threadId" => id}}}}} =
             HalC2.Mcp.handle(auth, tool_request("hal_c2_thread_read", %{}))

    assert id == World.thread_id(context, thread)
    Map.put(context, :credential, auth)
  end

  step "the agent's {string} server allows a tool call to run longer than an hour",
       %{args: [name]} = context do
    server = get_in(latest_session(context), ["params", "config", "mcp_servers", name])
    assert server["tool_timeout_sec"] * 1_000 > 3_600_000
    context
  end

  step "a Claude agent's tool timeout is longer than an hour", context do
    turn = %{ids: %{}, launch: %{mcp: %{url: "http://x/mcp", authorization: "Bearer t"}}}
    env = HalC2.Claude.ThreadRuntime.session_env(turn)
    assert String.to_integer(List.keyfind(env, "MCP_TOOL_TIMEOUT", 0) |> elem(1)) > 3_600_000
    context
  end

  step "a wait by an agent on {string} may last an hour", %{args: [instance]} = context do
    assert HalC2.Mcp.max_wait_ms(instance) == 3_600_000
    context
  end

  step "a wait by an agent on an ACP provider may not reach a minute", context do
    assert HalC2.Mcp.max_wait_ms("opencode") < 60_000
    context
  end

  step "asking again for {string} on {string} gives the same credential",
       %{args: [thread, instance]} = context do
    assert HalC2.Mcp.server(World.thread_id(context, thread), instance).authorization ==
             context.credential

    context
  end

  step "{string} is given credentials for {string} and for {string}",
       %{args: [thread, first, second]} = context do
    id = World.thread_id(context, thread)

    Map.put(context, :credentials, [
      HalC2.Mcp.server(id, first).authorization,
      HalC2.Mcp.server(id, second).authorization
    ])
  end

  step "the two credentials are different", context do
    [first, second] = context.credentials
    assert "Bearer " <> _ = first
    assert "Bearer " <> _ = second
    assert first != second
    context
  end

  step ~r/^an MCP request arrives (?<how>with no authorization|with an unknown bearer credential|with a non-bearer authorization)$/,
       %{args: [how]} = context do
    authorization =
      case how do
        "with no authorization" -> nil
        "with an unknown bearer credential" -> "Bearer not-a-credential"
        "with a non-bearer authorization" -> "Basic " <> Base.encode64("agent:secret")
      end

    {status, headers, body} = HalC2.Mcp.handle_request(authorization, %{}, request("ping"))

    context
    |> Map.put(:mcp_response, {status, body})
    |> Map.put(:mcp_headers, headers)
  end

  step "it is answered with status {int} and error {string}",
       %{args: [status, error]} = context do
    assert {^status, %{"error" => ^error}} = context.mcp_response
    context
  end

  step "project {string} turns agent access to HAL-C2 off", %{args: [project]} = context do
    id = World.project(context, project).id
    {settings, version} = HalC2.Settings.get()
    overrides = Map.get(settings, "projectSettingsOverrides", %{})

    settings =
      Map.put(
        settings,
        "projectSettingsOverrides",
        Map.put(overrides, id, %{"enableAgentBrowserAccess" => false})
      )

    {:ok, _} = HalC2.Settings.put(settings, version)
    assert HalC2.Settings.for_project(id)["enableAgentBrowserAccess"] == false
    context
  end

  step "a new thread in {string} starts its first run before the sidebar lists it", context do
    shell = Process.whereis(HalC2.Shell)
    :sys.suspend(shell)

    try do
      context = World.launch_unlisted(context, "newcomer", "codex", "wait for it")
      await_active(context, "newcomer")
      assert HalC2.Shell.row(node(), World.thread_id(context, "newcomer")) == nil
      context
    after
      :sys.resume(shell)
    end
  end

  step "the agent is given no {string} server", %{args: [name]} = context do
    session = latest_session(context)
    assert session["method"] in ["thread/start", "thread/resume"]
    assert get_in(session, ["params", "config", "mcp_servers", name]) == nil
    context
  end

  # --- protocol --------------------------------------------------------------------

  step "the agent of {string} initializes the MCP session", %{args: [caller]} = context do
    params = %{"protocolVersion" => "2025-03-26", "capabilities" => %{}}

    context
    |> Map.put(:mcp_response, World.mcp(context, caller, "initialize", params))
    |> Map.put(:protocol_version, "2025-03-26")
  end

  step "the answer names server {string}, offers tools and includes HAL-C2's agent instructions",
       %{args: [name]} = context do
    assert {200, %{"result" => result}} = context.mcp_response
    assert result["serverInfo"]["name"] == name
    assert Map.has_key?(result["capabilities"], "tools")
    assert result["instructions"] =~ HalC2.Mcp.instructions()
    assert result["instructions"] =~ "HAL-C2"
    context
  end

  step "the protocol version is the one the agent asked for", context do
    assert {200, %{"result" => %{"protocolVersion" => version}}} = context.mcp_response
    assert version == context.protocol_version
    context
  end

  step("the agent of {string} sends a ping", %{args: [caller]} = context,
    do: Map.put(context, :mcp_response, World.mcp(context, caller, "ping"))
  )

  step "it receives an empty result", context do
    assert {200, %{"jsonrpc" => "2.0", "id" => 1, "result" => result}} = context.mcp_response
    assert result == %{}
    context
  end

  step "the agent of {string} sends a notification without an id", %{args: [caller]} = context do
    body = JSON.encode!(%{"jsonrpc" => "2.0", "method" => "notifications/initialized"})
    Map.put(context, :mcp_response, HalC2.Mcp.handle(credential(context, caller), body))
  end

  step "the server accepts it with status {int} and no body", %{args: [status]} = context do
    assert context.mcp_response == {status, nil}
    context
  end

  step("the agent of {string} calls method {string}", %{args: [caller, method]} = context,
    do: Map.put(context, :mcp_response, World.mcp(context, caller, method))
  )

  step "it receives JSON-RPC error {int} {string}", %{args: [code, message]} = context do
    assert {200, %{"id" => 1, "error" => %{"code" => ^code, "message" => ^message}}} =
             context.mcp_response

    context
  end

  step "the agent of {string} sends a body that is not JSON", %{args: [caller]} = context do
    response = HalC2.Mcp.handle(credential(context, caller), "{not json")
    Map.put(context, :mcp_response, response)
  end

  step "it receives status {int} with JSON-RPC error {int}", %{args: [status, code]} = context do
    assert {^status, %{"error" => %{"code" => ^code}}} = context.mcp_response
    context
  end

  step("the agent of {string} lists the tools", %{args: [caller]} = context,
    do: Map.put(context, :mcp_response, World.mcp(context, caller, "tools/list"))
  )

  step "a tool accepts a numeric version with a fixed set of choices", context do
    alias HalC2.Steps.Plugins.Fixtures

    plain = ~s(query: %{type: "string"})
    source = Fixtures.source("jira-tools")
    assert source =~ plain
    version = plain <> ~s(, version: %{type: "number", enum: [1, 2]})

    context
    |> Fixtures.install("jira-tools", String.replace(source, plain, version))
    |> Fixtures.enable("jira-tools")
    |> World.create_thread("caller")
  end

  step(
    "a client requests the tool definitions",
    context,
    do: Map.put(context, :mcp_response, World.mcp(context, "caller", "tools/list"))
  )

  step "the version is advertised as a number without an enumeration", context do
    assert {200, %{"result" => %{"tools" => tools}}} = context.mcp_response
    assert %{"inputSchema" => schema} = Enum.find(tools, &(&1["name"] == "jira_search"))
    assert schema["properties"]["version"] == %{"type" => "number"}
    assert schema["properties"]["query"] == %{"type" => "string"}
    context
  end

  step "every thread, queue, project, worktree, pull request, schedule, delegation, preview and device tool is listed",
       context do
    assert {200, %{"result" => %{"tools" => tools}}} = context.mcp_response

    exported =
      for file <- ~w(mcp_tools.json mcp_mc_tools.json),
          tool <-
            Application.app_dir(:hal_c2, Path.join("priv", file))
            |> File.read!()
            |> JSON.decode!(),
          do: tool["name"]

    listed = Enum.map(tools, & &1["name"])
    assert Enum.sort(listed) == Enum.sort(exported)

    for prefix <-
          ~w(hal_c2_thread_ hal_c2_queue_ hal_c2_project_ hal_c2_worktree_ preview_ device_),
        do: assert(Enum.any?(listed, &String.starts_with?(&1, prefix)), prefix)

    for name <- ~w(link_pull_request schedule_task delegate_task), do: assert(name in listed)
    assert Enum.all?(tools, &(is_binary(&1["description"]) and is_map(&1["inputSchema"])))
    context
  end

  # --- tool results ----------------------------------------------------------------

  step "the agent of {string} reads a thread that does not exist", %{args: [caller]} = context do
    response =
      World.mcp(context, caller, "tools/call", %{
        "name" => "hal_c2_thread_read",
        "arguments" => %{"threadId" => "thread-that-does-not-exist"}
      })

    Map.put(context, :mcp_response, response)
  end

  step "the tool result is marked as an error", context do
    assert {200, %{"result" => %{"isError" => true}}} = context.mcp_response
    context
  end

  step "it carries code {string} with a message", %{args: [code]} = context do
    {200, %{"result" => %{"content" => [%{"type" => "text", "text" => text}]}}} =
      context.mcp_response

    assert %{"_tag" => "OrchestratorMcpFailure", "code" => ^code, "message" => message} =
             JSON.decode!(text)

    assert message != ""
    context
  end

  step "the agent of {string} calls a tool without naming it", %{args: [caller]} = context do
    Map.put(context, :mcp_response, World.mcp(context, caller, "tools/call", %{}))
  end

  step "the message names the request id it carries", context do
    {200, %{"result" => %{"content" => [%{"text" => text}]}}} = context.mcp_response
    assert %{"requestId" => request_id, "message" => message} = JSON.decode!(text)
    assert is_binary(request_id) and message =~ request_id
    context
  end

  # A check's message is what the provider's own process said, as bytes.
  step "the last check of provider {string} failed with a message that is not UTF-8",
       %{args: [instance]} = context do
    status = {HalC2.Codex.Provider, :status}
    kept = :persistent_term.get(status, %{})
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.put(status, kept) end)
    message = <<"Codex said ", 0xE2, 0x04>>

    :persistent_term.put(
      status,
      Map.put(kept, instance, %{"installed" => true, "message" => message})
    )

    context
  end

  step "{string} is constrained by that message with its bad bytes replaced",
       %{args: [instance]} = context do
    assert "Codex said \uFFFD\u0004" in provider(context, instance)["constraints"]
    context
  end

  step("the agent of {string} calls a tool {string}", %{args: [caller, name]} = context,
    do: Map.put(context, :mcp_result, World.mcp_tool(context, caller, name))
  )

  # A thread name, never a file path: review-diffs owns `"src/old.ts" was deleted`.
  step ~r/^"(?<thread>[^".]+)" was deleted$/, %{args: [thread]} = context do
    # The agent's credential was handed out before its thread went away.
    context = Map.put(context, :credential, credential(context, thread))
    context = end_turn(context, thread)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.delete",
        "commandId" => "cmd-delete-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, thread)
      })

    World.await_row(World.thread_id(context, thread), &(&1 == nil or &1["deletedAt"] != nil))
    context
  end

  step "its agent calls any tool", context do
    {200, body} = HalC2.Mcp.handle(context.credential, tool_request("hal_c2_thread_list", %{}))
    %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} = body
    %{"code" => code, "message" => message} = JSON.decode!(text)
    Map.put(context, :mcp_result, {:error, code, message})
  end

  step "thread {string} belongs to project {string}", %{args: [thread, project]} = context do
    context =
      if Map.has_key?(context.projects, project),
        do: context,
        else: World.create_project(context, project)

    World.create_thread(context, thread, project)
  end

  # A name the scenario never made is passed on as the id it was given, as an agent
  # naming a thread it only half remembers.
  step "the agent of {string} reads {string}", %{args: [caller, thread]} = context do
    result =
      World.mcp_tool(context, caller, "hal_c2_thread_read", %{
        "threadId" => Map.get(context[:threads] || %{}, thread, thread)
      })

    Map.put(context, :mcp_result, result)
  end

  step "it receives thread {string}", %{args: [thread]} = context do
    id = World.thread_id(context, thread)
    assert {:ok, %{"thread" => %{"threadId" => ^id}}} = context.mcp_result
    context
  end

  step "threads in two projects", context do
    context
    |> World.create_project("elsewhere")
    |> World.create_thread("ours", "demo", %{"runtimeMode" => "full-access"})
    |> World.create_thread("theirs", "elsewhere", %{"runtimeMode" => "full-access"})
  end

  step "an agent reads, updates or messages a thread of the other project", context do
    id = World.thread_id(context, "theirs")
    call = &World.mcp_tool(context, "caller", &1, Map.put(&2, "threadId", id))

    Map.put(context, :replies, %{
      read: call.("hal_c2_thread_read", %{}),
      update: call.("hal_c2_thread_update", %{"action" => "rename", "title" => "Renamed there"}),
      message: call.("hal_c2_thread_send", %{"message" => "say from demo"})
    })
  end

  step "the tool targets it", context do
    id = World.thread_id(context, "theirs")
    assert {:ok, %{"thread" => %{"threadId" => ^id}}} = context.replies.read
    assert {:ok, %{"title" => "Renamed there"}} = context.replies.update
    assert {:ok, %{"runId" => run}} = context.replies.message
    World.await_row(id, &(&1["title"] == "Renamed there"))
    assert %{"id" => ^run} = World.await_latest_run(context, "theirs", "completed")

    assert Enum.any?(
             World.entities(context, "theirs", "message"),
             &(&1["text"] == "say from demo")
           )

    context
  end

  step "listing covers one project, the one named or else the caller's", context do
    listed = fn args ->
      assert {:ok, %{"threads" => threads}} =
               World.mcp_tool(context, "caller", "hal_c2_thread_list", args)

      threads |> Enum.map(& &1["threadId"]) |> Enum.sort()
    end

    ids = &Enum.sort(Enum.map(&1, fn title -> World.thread_id(context, title) end))
    elsewhere = World.project(context, "elsewhere").id
    assert listed.(%{}) == ids.(["caller", "ours"])
    assert listed.(%{"projectId" => elsewhere}) == ids.(["theirs"])
    context
  end

  step "writing to another thread needs the caller's live run and a target whose modes are no broader than the caller's",
       context do
    rename = fn ->
      World.mcp_tool(context, "caller", "hal_c2_thread_update", %{
        "threadId" => World.thread_id(context, "theirs"),
        "action" => "rename",
        "title" => "Again"
      })
    end

    context = set_mode(context, "caller", "thread.runtime-mode.set", "runtimeMode", "auto")
    assert {:error, "runtime_mode_escalation_denied", _} = rename.()
    context = set_mode(context, "theirs", "thread.runtime-mode.set", "runtimeMode", "auto")
    assert {:ok, _} = rename.()
    end_turn(context, "caller")
    assert {:error, "parent_not_active", _} = rename.()
    context
  end

  # --- access rules ----------------------------------------------------------------

  step("{string} has no run starting, running or waiting", %{args: [thread]} = context,
    do: end_turn(context, thread)
  )

  step("{string} has no active run", %{args: [thread]} = context, do: end_turn(context, thread))

  # A running thread is not archived (thread-organization.feature), but a message still
  # runs on an archived one: archived while idle, then sent a turn.
  step "{string} was archived and then given a turn", %{args: [thread]} = context do
    context = end_turn(context, thread)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.archive",
        "threadId" => World.thread_id(context, thread)
      })

    context = World.send_turn(context, thread, "wait for it")
    await_active(context, thread)
    context
  end

  # The thread still runs on its own instance; the calling agent holds another's credential.
  step "{string} is running on a different provider instance", %{args: [thread]} = context do
    await_active(context, thread)
    assert World.row(context, thread)["providerInstanceId"] in [nil, "codex"]
    Map.put(context, :mcp_instance, "claudeAgent")
  end

  step "the agent of {string} sends a message to another thread of {string}",
       %{args: [caller, project]} = context do
    context = World.create_thread(context, "other", project)

    result =
      World.mcp_tool(
        context,
        caller,
        "hal_c2_thread_send",
        %{"threadId" => World.thread_id(context, "other"), "message" => "say hi"},
        context[:mcp_instance] || "codex"
      )

    Map.put(context, :mcp_result, result)
  end

  step "the agent of {string} lists the threads of {string}",
       %{args: [caller, project]} = context do
    context = Map.put(context, :listed_project, World.project(context, project).id)
    Map.put(context, :mcp_result, World.mcp_tool(context, caller, "hal_c2_thread_list"))
  end

  step "it receives them", context do
    assert {:ok, %{"threads" => threads}} = context.mcp_result
    ids = Enum.map(threads, & &1["threadId"])

    for {_title, id} <- context.threads do
      {"thread", row} = HalC2.Shell.row(node(), id)
      if row["projectId"] == context.listed_project, do: assert(id in ids)
    end

    assert ids != []
    context
  end

  step ~r/^"(?<thread>[^"]+)" runs in (?<mode>approval-required|auto-accept-edits|auto|full-access) runtime mode$/,
       %{args: [thread, mode]} = context do
    set_mode(context, thread, "thread.runtime-mode.set", "runtimeMode", mode)
  end

  # An agent is held to the mode its turn began in, so the thread is switched between turns.
  step ~r/^"(?<thread>[^"]+)" runs in (?<mode>plan|default) interaction mode$/,
       %{args: [thread, mode]} = context do
    context =
      context
      |> end_turn(thread)
      |> set_mode(thread, "thread.interaction-mode.set", "interactionMode", mode)
      |> World.send_turn(thread, "wait for it")

    await_active(context, thread)
    context
  end

  step ~r/^thread "(?<thread>[^"]+)" in "(?<project>[^"]+)" runs in (?<mode>approval-required|auto-accept-edits|auto|full-access|plan|default) (?<kind>runtime|interaction) mode$/,
       %{args: [thread, project, mode, kind]} = context do
    World.create_thread(context, thread, project, %{"#{kind}Mode" => mode})
  end

  step "the agent of {string} changes {string}", %{args: [caller, thread]} = context do
    result =
      World.mcp_tool(context, caller, "hal_c2_thread_send", %{
        "threadId" => World.thread_id(context, thread),
        "message" => "say changed"
      })

    Map.put(context, :mcp_result, result)
  end

  step "the change is made", context do
    assert {:ok, %{"threadId" => id, "delivery" => "start_immediately"}} = context.mcp_result
    target = Enum.find_value(context.threads, fn {title, tid} -> if tid == id, do: title end)

    World.await_state(context, target, fn state ->
      Enum.any?(
        HalC2.StreamState.list(state, "message"),
        &(&1["text"] == "say changed" and
            &1["senderThreadId"] == World.thread_id(context, "caller"))
      )
    end)

    context
  end

  step ~r/^the agent of "(?<caller>[^"]+)" (?<change>creates a project|launches a thread|updates the environment preferences)$/,
       %{args: [caller, change]} = context do
    {tool, arguments} =
      case change do
        "creates a project" ->
          {"hal_c2_project_create",
           %{"workspaceRoot" => HalC2.Test.Mc.tmp_dir(context.mc, "new-project")}}

        "launches a thread" ->
          {"hal_c2_thread_launch", %{"title" => "Child", "message" => "say hi"}}

        "updates the environment preferences" ->
          {"hal_c2_environment_preferences_update", %{"defaultThreadEnvMode" => "worktree"}}
      end

    Map.put(context, :mcp_result, World.mcp_tool(context, caller, tool, arguments))
  end

  # --- a renewed credential in a running Claude thread -----------------------------

  # Each Claude start is handed its MCP servers over stdin (`World.claude_mcp_servers/1`).
  step "the agent of a running Claude thread uses the {string} server",
       %{args: [name]} = context do
    claude_with_server(context, name)
  end

  # The credential lapses once the idle agent presents it after the idle limit; the
  # thread's next turn is given a new one.
  step "the thread's credential is renewed", context do
    "Bearer " <> token = context.credential
    idle_since = System.monotonic_time(:millisecond) - (24 * 60 + 1) * 60 * 1_000
    assert :ets.update_element(HalC2.Mcp.Credentials, token, {3, idle_since})
    assert {401, _} = HalC2.Mcp.handle(context.credential, request("tools/list", %{}))

    context = World.send_turn(context, @claude_thread, "hello again")
    World.await_runs(context, @claude_thread, ["completed", "completed"])
    context
  end

  step "the agent keeps its tools with the new credential", context do
    assert [old, new] = claude_credentials(context, "hal-c2")
    assert old == context.credential
    assert length(World.claude_starts(context)) == 2
    assert new != context.credential

    assert new ==
             HalC2.Mcp.server(World.thread_id(context, @claude_thread), "claudeAgent").authorization

    # The same conversation, in a process that has the new credential.
    assert "--resume" in List.last(World.claude_starts(context))

    assert {200, %{"result" => %{"tools" => [_ | _]}}} =
             HalC2.Mcp.handle(new, request("tools/list", %{}))

    context
  end

  step "Claude's launch and process diagnostics contain no MCP credential", context do
    "Bearer " <> token = context.credential
    starts = World.claude_starts(context)
    assert starts != []

    for argv <- starts do
      refute Enum.any?(argv, &String.contains?(&1, token))
      refute "--mcp-config" in argv
    end

    refute Enum.any?(context.processes, &String.contains?(&1["command"], token))
    context
  end

  step "the old credential is refused from then on", context do
    assert {401, %{"error" => "invalid_mcp_credential"}} =
             HalC2.Mcp.handle(context.credential, request("tools/list", %{}))

    context
  end

  # --- a wall clock step (upstream #34532) ------------------------------------------

  # A Claude thread, as its next turn starts a new process with a renewed credential.
  step "a thread's MCP token has been idle for 24 hours", context do
    context = claude_with_server(context, "hal-c2")
    "Bearer " <> token = context.credential
    before = System.monotonic_time(:millisecond)
    assert {200, _} = HalC2.Mcp.handle(context.credential, request("ping"))
    [{_, _, used}] = :ets.lookup(HalC2.Mcp.Credentials, token)
    # Its last use is a reading of the monotonic clock, which no wall clock step moves.
    assert used in before..System.monotonic_time(:millisecond)
    idle_since = used - (24 * 60 + 1) * 60 * 1_000
    assert :ets.update_element(HalC2.Mcp.Credentials, token, {3, idle_since})
    context
  end

  # A test cannot step the host's clock. The token's idle time is read on the monotonic
  # clock alone (the step above checked its last use was), so a wall clock step is
  # nothing the MC sees.
  step("the host wall clock steps backward", context, do: context)

  step "the token is still rejected as expired until a new turn refreshes it", context do
    assert {401, %{"error" => "invalid_mcp_credential", "reason" => "unknown_or_expired_token"}} =
             HalC2.Mcp.handle(context.credential, request("tools/list", %{}))

    context = World.send_turn(context, @claude_thread, "hello again")
    World.await_runs(context, @claude_thread, ["completed", "completed"])
    assert [old, new] = claude_credentials(context, "hal-c2")
    assert old == context.credential and new != old

    assert {200, %{"result" => %{"tools" => [_ | _]}}} =
             HalC2.Mcp.handle(new, request("tools/list", %{}))

    assert {401, _} = HalC2.Mcp.handle(old, request("tools/list", %{}))
    context
  end

  # --- browser origins (upstream #35810) ---------------------------------------------

  # The MCP transport serves no browser page, so every Origin is one MCP refuses.
  step "an authenticated MCP client speaks only protocol version {string}",
       %{args: [version]} = context do
    context = World.providers(context)

    %{authorization: authorization} =
      HalC2.Mcp.server(World.thread_id(context, "caller"), "codex")

    Map.merge(context, %{client_version: version, client_authorization: authorization})
  end

  step "the client sends a {string} request to {string}", %{args: [method, path]} = context do
    Map.merge(context, %{mcp_path: path, discovered: stateless(context, path, method)})
  end

  step "the MC responds with valid discovery metadata instead of HTTP 400", context do
    assert {200, %{"id" => 1, "result" => result}, headers} = context.discovered
    assert %{"resultType" => "complete", "ttlMs" => 0, "cacheScope" => "private"} = result
    assert result["supportedVersions"] == [context.client_version, "2025-06-18"]
    assert %{"tools" => %{}} = result["capabilities"]
    assert result["instructions"] =~ HalC2.Mcp.instructions()
    assert result["_meta"]["io.modelcontextprotocol/serverInfo"]["name"] == "hal-c2"
    refute List.keymember?(headers, "mcp-session-id", 0)

    # What it discovered holds: with no `initialize`, its tools are listed and run.
    path = context.mcp_path
    assert {200, %{"result" => list}, _} = stateless(context, path, "tools/list")
    assert %{"resultType" => "complete", "ttlMs" => 0, "cacheScope" => "private"} = list
    assert "hal_c2_thread_list" in Enum.map(list["tools"], & &1["name"])

    call = %{"name" => "hal_c2_thread_list", "arguments" => %{}}
    assert {200, %{"result" => called}, _} = stateless(context, path, "tools/call", call)
    assert %{"resultType" => "complete", "structuredContent" => %{}} = called
    refute called["isError"]

    # And what the version asks of a server that cannot answer.
    assert {404, %{"error" => %{"code" => -32_601}}, _} = stateless(context, path, "prompts/list")
    lying = [{"mcp-method", "tools/list"}]
    assert {400, %{"error" => error}, _} = stateless(context, path, "server/discover", %{}, lying)
    assert error["code"] == -32_020

    later = %{context | client_version: "2099-01-01"}
    assert {400, %{"error" => error}, _} = stateless(later, path, "server/discover")
    assert %{"code" => -32_022, "data" => %{"supported" => supported}} = error
    assert supported == result["supportedVersions"]
    context
  end

  step "clients speaking {string} keep their existing behaviour", %{args: [version]} = context do
    ask = &post_mcp(context, context.mcp_path, &1, &2)
    client = %{"protocolVersion" => version, "capabilities" => %{}}

    assert {200, %{"result" => result}, headers} = ask.(request("initialize", client), [])
    assert result["protocolVersion"] == version
    assert {_, session} = List.keyfind(headers, "mcp-session-id", 0)
    assert HalC2.Mcp.session?(session)

    headers = [{"mcp-session-id", session}, {"mcp-protocol-version", version}]

    assert {200, %{"result" => %{"tools" => tools} = list}, _} =
             ask.(request("tools/list"), headers)

    assert "hal_c2_thread_list" in Enum.map(tools, & &1["name"])
    assert Map.keys(list) == ["tools"]
    assert {200, %{"result" => pong}, _} = ask.(request("ping"), headers)
    assert pong == %{}

    assert {200, %{"error" => %{"code" => -32_601}}, _} =
             ask.(request("server/discover"), headers)

    context
  end

  step "a browser origin is not allowed to use MCP", context do
    Map.put(context, :origin, "https://page.example")
  end

  step "it sends an unauthenticated request or a preflight to {string}",
       %{args: [path]} = context do
    responses =
      for {method, headers, body} <- [
            {:post, [{"content-type", "application/json"}], request("ping")},
            {:options,
             [
               {"access-control-request-method", "POST"},
               {"access-control-request-headers", "authorization, content-type"}
             ], nil}
          ] do
        conn = Plug.Test.conn(method, path, body)

        [{"origin", context.origin} | headers]
        |> Enum.reduce(conn, fn {k, v}, conn -> Plug.Conn.put_req_header(conn, k, v) end)
        |> HalC2.Web.Entry.call([])
      end

    Map.merge(context, %{origin_responses: responses, origin_path: path})
  end

  step "the MC returns 403 without a sign-in challenge or a cross-origin grant", context do
    for conn <- context.origin_responses do
      assert conn.status == 403
      assert Plug.Conn.get_resp_header(conn, "www-authenticate") == []

      refute Enum.any?(conn.resp_headers, fn {k, _} ->
               String.starts_with?(k, "access-control-")
             end)
    end

    # The same request without an Origin, as an agent's MCP client sends it, is still
    # asked for its credential.
    conn =
      Plug.Test.conn(:post, context.origin_path, request("ping"))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> HalC2.Web.Entry.call([])

    assert conn.status == 401
    assert Plug.Conn.get_resp_header(conn, "www-authenticate") == ["Bearer"]
    context
  end

  # --- credential lifetime ---------------------------------------------------------

  step "the agent of {string} has made no call for longer than the idle limit and has no turn in progress",
       %{args: [caller]} = context do
    context = end_turn(context, caller)
    "Bearer " <> token = auth = credential(context, caller)
    # A day and a minute since its last call (the liveness window is a day).
    idle_since = System.monotonic_time(:millisecond) - (24 * 60 + 1) * 60 * 1_000
    assert :ets.update_element(HalC2.Mcp.Credentials, token, {3, idle_since})
    Map.put(context, :credential, auth)
  end

  step "the provider session of {string} stops", %{args: [thread]} = context do
    context = Map.put(context, :credential, credential(context, thread))
    context = end_turn(context, thread)
    stop_session(context, thread)
    context
  end

  # Codex, Claude and an ACP agent (OpenCode), each with the credential its agent was
  # handed, presented once after the idle limit.
  step "the credential of {string} expired while the thread was idle",
       %{args: [caller]} = context do
    context = context |> end_turn(caller) |> claude_with_server("hal-c2")
    context = acp_agent(context, %{"mcpCapabilities" => %{"http" => true}})
    context = World.send_turn(context, @acp_thread, "hello")
    World.await_runs(context, @acp_thread, ["completed"])

    for thread <- [caller, @claude_thread, @acp_thread] do
      "Bearer " <> token = auth = handed(context, thread)
      idle_since = System.monotonic_time(:millisecond) - (24 * 60 + 1) * 60 * 1_000
      assert :ets.update_element(HalC2.Mcp.Credentials, token, {3, idle_since})
      assert {401, _} = HalC2.Mcp.handle(auth, tool_request("hal_c2_thread_list", %{}))
    end

    Map.put(context, :caller, caller)
  end

  step "{string} starts a new turn and its agent calls a tool", %{args: [caller]} = context do
    sessions = {length(World.codex_sessions(context)), acp_sessions(context)}
    context = hold_turns(context, caller)
    # Codex and the ACP agent go on in the session they had.
    assert {length(World.codex_sessions(context)), acp_sessions(context)} == sessions

    responses =
      for thread <- [caller, @claude_thread, @acp_thread] do
        HalC2.Mcp.handle(handed(context, thread), tool_request("hal_c2_thread_list", %{}))
      end

    Map.put(context, :mcp_responses, responses)
  end

  # Each session stops, which revokes its credential, and the thread's next turn runs.
  step "a credential that was revoked stays refused", context do
    threads = [context.caller, @claude_thread, @acp_thread]
    revoked = for thread <- threads, do: handed(context, thread)

    context = World.open_gate(context, "turn-released")
    for thread <- [context.caller, @acp_thread], do: end_turn(context, thread)
    World.await_runs(context, @claude_thread, ["completed", "completed"])
    for thread <- threads, do: stop_session(context, thread)
    File.rm!(Path.join([context.mc.home, "gate", "turn-released"]))

    context = hold_turns(context, context.caller)

    for {thread, old} <- Enum.zip(threads, revoked) do
      new = handed(context, thread)
      assert new != old, "#{thread} was handed its revoked credential again"
      assert {200, _} = HalC2.Mcp.handle(new, tool_request("hal_c2_thread_list", %{}))

      assert {401, %{"error" => "invalid_mcp_credential"}} =
               HalC2.Mcp.handle(old, tool_request("hal_c2_thread_list", %{}))
    end

    World.open_gate(context, "turn-released")
  end

  step ~r/^(?:it calls a tool|the old agent calls a tool with its credential)$/, context do
    response = HalC2.Mcp.handle(context.credential, tool_request("hal_c2_thread_list", %{}))
    Map.put(context, :mcp_response, response)
  end

  step "the call is refused with {string}", %{args: [error]} = context do
    assert {401, %{"error" => ^error}} = context.mcp_response
    context
  end

  # --- credential lifetime, continued ------------------------------------------------

  step "the agent of {string} holds a credential", %{args: [thread]} = context do
    Map.put(context, :credential, credential(context, thread))
  end

  step "a call with that credential is refused with {string}", %{args: [error]} = context do
    assert {401, %{"error" => ^error}} =
             HalC2.Mcp.handle(context.credential, tool_request("hal_c2_thread_list", %{}))

    context
  end

  step "{string} leaves its provider session to change workspace and a run of {string} starts again",
       %{args: [thread, _again]} = context do
    context = end_turn(context, thread)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "commandId" => "cmd-workspace-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, thread),
        "branch" => "workspace-move",
        "worktreePath" => World.project(context, "demo").root,
        "expectedWorktreePath" => nil
      })

    context = World.send_turn(context, thread, "wait again")
    await_active(context, thread)
    context
  end

  step "the agent is given the same credential", context do
    server = get_in(latest_session(context), ["params", "config", "mcp_servers", "hal-c2"])
    assert server["http_headers"]["Authorization"] == context.credential

    assert HalC2.Mcp.server(World.thread_id(context, "caller"), "codex").authorization ==
             context.credential

    context
  end

  # The stand-in pattern of `turn_lifecycle_test.exs`: the replacement registers
  # in the Codex registry (already released) while answering its own release
  # from the Claude registry, so the release sees a live session at its check.
  step "the provider session of {string} was replaced by a new one that holds the thread's credential",
       %{args: [thread]} = context do
    context = end_turn(context, thread)
    context = Map.put(context, :credential, credential(context, thread))
    thread_id = World.thread_id(context, thread)
    test = self()

    replaced =
      spawn(fn ->
        {:ok, _} = Registry.register(HalC2.Claude.Registry, thread_id, nil)
        send(test, :replaced_registered)

        receive do
          {:"$gen_call", from, :release} ->
            starter = self()

            spawn(fn ->
              {:ok, _} = Registry.register(HalC2.Codex.Registry, thread_id, nil)
              send(starter, :replacement_registered)

              receive do
                :stop -> Registry.unregister(HalC2.Codex.Registry, thread_id)
              end
            end)

            receive do
              :replacement_registered -> :ok
            after
              5_000 -> exit(:replacement_never_registered)
            end

            Registry.unregister(HalC2.Claude.Registry, thread_id)
            GenServer.reply(from, :ok)
        end
      end)

    assert_receive :replaced_registered, 5_000

    ExUnit.Callbacks.on_exit(fn ->
      if Process.alive?(replaced), do: Process.exit(replaced, :kill)
    end)

    context
  end

  step "the old session is released", context do
    assert :ok = HalC2.Orchestration.release_session(World.thread_id(context, "caller"))
    context
  end

  step "the agent of the new session can still call tools", context do
    assert {200, %{"result" => %{"tools" => [_ | _]}}} =
             HalC2.Mcp.handle(context.credential, request("tools/list", %{}))

    context
  end

  # A real failed open: the fake ACP agent refuses `session/new` until its
  # auth file exists, so preparing its session fails after minting.
  step "a credential was made for {string} and its provider session then failed to open",
       %{args: [thread]} = context do
    context =
      World.create_thread(context, "acp work", "demo", %{
        "modelSelection" => %{"instanceId" => "opencode", "model" => "openai/gpt-5"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    auth = HalC2.Mcp.server(World.thread_id(context, "acp work"), "opencode").authorization
    System.put_env("FAKE_AUTH_FILE", Path.join(context.mc.home, "no-such-auth-file"))
    ExUnit.Callbacks.on_exit(fn -> System.delete_env("FAKE_AUTH_FILE") end)

    context = World.send_turn(context, "acp work", "hello")
    World.await_runs(context, "acp work", ["failed"])
    _ = thread
    Map.put(context, :credential, auth)
  end

  step "a tool is called with that credential", context do
    Map.put(
      context,
      :mcp_response,
      HalC2.Mcp.handle(context.credential, tool_request("hal_c2_thread_list", %{}))
    )
  end

  step "the settings that grant agents browser and device access cannot be read", context do
    # The settings service is down for the one preparation, as with an
    # unreadable settings file, and is then started again (it re-reads the
    # document it last wrote).
    :ok = ExUnit.Callbacks.stop_supervised(HalC2.Settings)
    assert Process.whereis(HalC2.Settings) == nil

    capabilities =
      try do
        HalC2.Mcp.for_agent(World.thread_id(context, "caller"), "codex")
        HalC2.Mcp.capabilities(World.thread_id(context, "caller"), "codex")
      after
        HalC2.Test.Mc.ensure(HalC2.Settings)
      end

    Map.put(context, :unreadable_capabilities, capabilities)
  end

  step "the agent's credential carries neither the browser nor the device capability", context do
    assert context.unreadable_capabilities == MapSet.new()
    context
  end

  # --- browser access on the credential ----------------------------------------------

  step "the user withholds agent browser access from {string}", %{args: [project]} = context do
    id = World.project(context, project).id
    {settings, version} = HalC2.Settings.get()
    overrides = Map.get(settings, "projectSettingsOverrides", %{})

    settings =
      Map.put(
        settings,
        "projectSettingsOverrides",
        Map.put(overrides, id, %{"enableAgentBrowserAccess" => false})
      )

    {:ok, _} = HalC2.Settings.put(settings, version)
    assert HalC2.Settings.for_project(id)["enableAgentBrowserAccess"] == false
    context
  end

  step "the agent's credential carries no browser capability", context do
    capabilities = HalC2.Mcp.capabilities(World.thread_id(context, "caller"), "codex")
    assert capabilities != nil
    refute MapSet.member?(capabilities, "preview")
    context
  end

  step "a call to a {string} tool fails with code {string}",
       %{args: [prefix, code]} = context do
    auth = credential(context, "caller")

    {200, %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}}} =
      HalC2.Mcp.handle(auth, tool_request("#{prefix}status", %{}))

    assert %{"code" => ^code} = JSON.decode!(text)
    context
  end

  step "the instructions the agent receives do not tell it that browser tools exist", context do
    auth = credential(context, "caller")
    params = %{"protocolVersion" => "2025-03-26", "capabilities" => %{}}

    {200, %{"result" => %{"instructions" => instructions}}} =
      HalC2.Mcp.handle(auth, request("initialize", params))

    refute instructions =~ "preview_"
    refute instructions =~ "collaborative browser"
    assert instructions =~ "HAL-C2 orchestration"
    context
  end

  step "the agent of {string} holds a credential made while browser access was allowed",
       %{args: [thread]} = context do
    auth = credential(context, thread)
    capabilities = HalC2.Mcp.capabilities(World.thread_id(context, thread), "codex")
    assert MapSet.member?(capabilities, "preview")
    Map.put(context, :credential, auth)
  end

  step "the user withholds agent browser access from {string} and a run of {string} starts",
       %{args: [project, thread]} = context do
    id = World.project(context, project).id
    {settings, version} = HalC2.Settings.get()
    overrides = Map.get(settings, "projectSettingsOverrides", %{})

    {:ok, _} =
      HalC2.Settings.put(
        Map.put(
          settings,
          "projectSettingsOverrides",
          Map.put(overrides, id, %{"enableAgentBrowserAccess" => false})
        ),
        version
      )

    new_session(context, thread)
  end

  step "the agent is given a new credential without the browser capability", context do
    auth = HalC2.Mcp.server(World.thread_id(context, "caller"), "codex").authorization
    assert auth != context.credential

    capabilities = HalC2.Mcp.capabilities(World.thread_id(context, "caller"), "codex")
    refute MapSet.member?(capabilities, "preview")
    context
  end

  step "the answer asks for a bearer credential", context do
    assert context.mcp_headers["www-authenticate"] == "Bearer"
    context
  end

  step "it forbids storing the answer", context do
    assert context.mcp_headers["cache-control"] == "no-store"
    context
  end

  # --- the server an ACP agent is given ------------------------------------------------

  step "an ACP agent that advertises HTTP MCP servers", context do
    acp_agent(context, %{"mcpCapabilities" => %{"http" => true}})
  end

  step "an ACP agent that advertises no HTTP MCP servers", context do
    acp_agent(context, %{"mcpCapabilities" => %{}})
  end

  step "an ACP agent that can carry MCP messages over the ACP connection", context do
    acp_agent(context, %{"mcpCapabilities" => %{"http" => true, "acp" => true}})
  end

  step "a session of {string} starts on it", %{args: [_thread]} = context do
    context = World.send_turn(context, @acp_thread, "hello")
    World.await_runs(context, @acp_thread, ["completed"])
    context
  end

  step "a session of {string} starts on an ACP agent", %{args: [_thread]} = context do
    context = acp_agent(context, %{"mcpCapabilities" => %{"http" => true}})
    context = World.send_turn(context, @acp_thread, "hello")
    World.await_runs(context, @acp_thread, ["completed"])
    context
  end

  step "the agent is given the {string} server by address with its credential as an authorization header",
       %{args: [name]} = context do
    [server] = acp_servers(context, name)
    assert server["type"] == "http"
    assert String.ends_with?(server["url"], "/mcp")

    assert [%{"name" => "Authorization", "value" => "Bearer " <> _ = auth}] = server["headers"]

    assert auth ==
             HalC2.Mcp.server(World.thread_id(context, @acp_thread), "opencode").authorization

    context
  end

  step "the agent is given the {string} server as a local command speaking over standard input and output",
       %{args: [name]} = context do
    [server] = acp_servers(context, name)
    assert is_binary(server["command"])
    assert "acp-mcp-bridge" in server["args"]
    Map.put(context, :acp_server, server)
  end

  step "the credential and address reach that command through its environment, never its command line",
       context do
    server = context.acp_server
    env = Map.new(server["env"], &{&1["name"], &1["value"]})
    assert String.ends_with?(env["HAL_C2_ACP_MCP_ENDPOINT"], "/mcp")
    assert env["HAL_C2_ACP_MCP_AUTHORIZATION"] =~ "Bearer "

    command_line = Enum.join([server["command"] | server["args"]], " ")
    refute command_line =~ env["HAL_C2_ACP_MCP_AUTHORIZATION"]
    refute command_line =~ "Bearer"
    context
  end

  step "the agent is also offered the {string} server over the ACP connection under the id {string}",
       %{args: [name, server_id]} = context do
    servers = acp_servers(context, name)
    assert Enum.any?(servers, &(&1["type"] == "acp" and &1["serverId"] == server_id))
    context
  end

  step "the agent's environment names the MCP address, the credential and the command to run the call",
       context do
    [env] = World.acp_requests(context, "env")
    assert String.ends_with?(env["HAL_C2_ACP_MCP_ENDPOINT"], "/mcp")
    assert env["HAL_C2_ACP_MCP_AUTHORIZATION"] =~ "Bearer "
    assert is_binary(env["HAL_C2_ACP_MCP_NODE"]) and env["HAL_C2_ACP_MCP_NODE"] != ""
    context
  end

  step "the agent's instructions say to call the tools from its terminal when its tools are absent",
       context do
    [first | _] = acp_prompts(context)
    assert first =~ "HAL_C2_ACP_MCP_NODE"
    assert first =~ "acp-mcp-call"
    context
  end

  # --- ACP prompt instructions ---------------------------------------------------------

  step "an ACP agent of {string} has the {string} server", %{args: [_thread, _name]} = context do
    acp_agent(context, %{"mcpCapabilities" => %{"http" => true}})
  end

  step "the agent receives its first prompt, then another in the same mode, then one after the mode changed",
       context do
    context = World.send_turn(context, @acp_thread, "first ask")
    World.await_runs(context, @acp_thread, ["completed"])
    context = World.send_turn(context, @acp_thread, "second ask")
    World.await_runs(context, @acp_thread, ["completed", "completed"])

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.interaction-mode.set",
        "commandId" => "cmd-mode-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @acp_thread),
        "interactionMode" => "plan"
      })

    context = World.send_turn(context, @acp_thread, "third ask")
    World.await_runs(context, @acp_thread, ["completed", "completed", "completed"])
    context
  end

  step "the instructions are in the first prompt and in the one after the change, but not in the second",
       context do
    [first, second, third] = acp_prompts(context)
    assert first =~ "HAL-C2 orchestration"
    refute second =~ "HAL-C2 orchestration"
    assert third =~ "HAL-C2 orchestration"
    assert third =~ "interaction mode: Plan"
    context
  end

  step "the user sends {string} to an ACP agent of {string}",
       %{args: [text, _thread]} = context do
    context = acp_agent(context, %{"mcpCapabilities" => %{"http" => true}})
    context = World.send_turn(context, @acp_thread, text)
    World.await_runs(context, @acp_thread, ["completed"])
    Map.put(context, :slash_text, text)
  end

  step "the prompt is sent without HAL-C2's instructions in front of it", context do
    [first | _] = acp_prompts(context)
    assert String.starts_with?(first, context.slash_text)
    refute first =~ "HAL-C2 orchestration"
    context
  end

  # --- the local command (stdio bridge) -------------------------------------------------

  step "the local command runs with the MCP address and credential of {string}",
       %{args: [thread]} = context do
    bridge(context, thread, mc_transport())
  end

  step "the agent writes a request on its input", context do
    HalC2.Mcp.Bridge.line(context.bridge, request("tools/list", %{}))

    HalC2.Mcp.Bridge.line(
      context.bridge,
      ~s({"jsonrpc":"2.0","method":"notifications/initialized"})
    )

    HalC2.Mcp.Bridge.flush(context.bridge)
    context
  end

  step "the MC's answer is written to its output as one line", context do
    assert [line | _] = bridge_lines(context)
    assert %{"result" => %{"tools" => [_ | _]}} = JSON.decode!(line)
    context
  end

  step "acknowledgements without a body write nothing", context do
    assert length(bridge_lines(context)) == 1
    context
  end

  step "the MC answered the agent's initialization with a session and a protocol version",
       context do
    context = with_recorder(context)
    context = bridge(context, "caller", recording_transport(context.recorded))

    HalC2.Mcp.Bridge.line(
      context.bridge,
      request("initialize", %{"protocolVersion" => "2025-03-26"})
    )

    HalC2.Mcp.Bridge.flush(context.bridge)
    context
  end

  step "the agent sends its next request", context do
    HalC2.Mcp.Bridge.line(context.bridge, request("tools/list", %{}))
    HalC2.Mcp.Bridge.flush(context.bridge)
    context
  end

  step "the request carries that session and protocol version", context do
    requests = Agent.get(context.recorded, &Enum.reverse/1)

    assert [_, %{"mcp-session-id" => "session-1", "mcp-protocol-version" => "2025-03-26"}] =
             requests

    context
  end

  step "the agent sends a request before its initialization has been answered", context do
    context = with_recorder(context)
    context = bridge(context, "caller", gated_transport(context.recorded, self()))

    HalC2.Mcp.Bridge.line(
      context.bridge,
      request("initialize", %{"protocolVersion" => "2025-03-26"})
    )

    assert_receive {:init_started, worker}, 5_000
    HalC2.Mcp.Bridge.line(context.bridge, request("tools/list", %{}))

    HalC2.Mcp.Bridge.line(
      context.bridge,
      JSON.encode!(%{"jsonrpc" => "2.0", "id" => "srv-1", "result" => %{}})
    )

    assert_receive {:forwarded, "srv-1"}, 5_000
    refute_received {:forwarded, "tools/list"}
    send(worker, :release_init)
    HalC2.Mcp.Bridge.flush(context.bridge)
    context
  end

  step "the request is held until the initialization has finished", context do
    methods = Agent.get(context.recorded, &Enum.reverse/1)
    assert methods == ["initialize", "srv-1", "tools/list"]
    context
  end

  step "the agent's own responses to the MC are not held", context do
    methods = Agent.get(context.recorded, &Enum.reverse/1)

    assert Enum.find_index(methods, &(&1 == "srv-1")) <
             Enum.find_index(methods, &(&1 == "tools/list"))

    context
  end

  step "the MC answers a request as a stream of events", context do
    post = fn _endpoint, _headers, _body, emit ->
      emit.(%{
        "jsonrpc" => "2.0",
        "method" => "notifications/progress",
        "params" => %{"progress" => 1}
      })

      emit.(%{"jsonrpc" => "2.0", "id" => 1, "result" => %{}})
      {:ok, 200, %{}}
    end

    bridge(context, "caller", post)
  end

  step "the local command relays it", context do
    HalC2.Mcp.Bridge.line(context.bridge, request("tools/call", %{}))

    context =
      case context[:held_stream] do
        nil ->
          context

        # The MC holds its stream open after the first event: that event must reach
        # the agent before the stream goes on.
        held ->
          assert_receive {:stream_held, server}, 10_000
          assert_receive {:bridge_line, first}, 10_000
          send(server, {:go, held})
          Map.put(context, :first_line, first)
      end

    HalC2.Mcp.Bridge.flush(context.bridge)
    context
  end

  # The MC's own HTTP answer is played by a loopback server, over the real transport
  # (`HalC2.Mcp.Bridge.Http`): a progress event, then the answer once the test lets it.
  # A mix ends the first event's lines with CRLF and its blank line with a lone CR,
  # whose LF-less end is also where the first chunk stops.
  step ~r/^the MC answers a request as a stream of events ended by (?<endings>.+)$/,
       %{args: [endings]} = context do
    {first, second} =
      case endings do
        "a carriage return alone" -> {"\r", "\r"}
        "a carriage return and a line feed" -> {"\r\n", "\r\n"}
        "a mix of the two" -> {"\r\n", "\r"}
      end

    progress = JSON.encode!(%{"jsonrpc" => "2.0", "method" => "notifications/progress"})
    answer = JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "result" => %{}})
    test = self()
    held = make_ref()

    route = fn conn ->
      conn =
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_chunked(200)

      {:ok, conn} =
        Plug.Conn.chunk(conn, "event: message#{first}data: #{progress}#{first}#{second}")

      send(test, {:stream_held, self()})

      receive do
        {:go, ^held} -> :ok
      after
        10_000 -> :ok
      end

      {:ok, conn} =
        Plug.Conn.chunk(conn, "event: message#{second}data: #{answer}#{second}#{second}")

      conn
    end

    {base, _log} = HalC2.Test.FakeHttp.start(%{"/mcp" => route})

    context
    |> bridge("caller", &HalC2.Mcp.Bridge.Http.post/4, base <> "/mcp")
    |> Map.put(:held_stream, held)
  end

  step "each event is written to the agent's output as one line as soon as it ends", context do
    assert [first, second] = bridge_lines(context)
    assert JSON.decode!(first)["method"] == "notifications/progress"
    assert JSON.decode!(second)["id"] == 1
    # Written while the MC still held the rest of the stream.
    assert String.trim_trailing(context.first_line, "\n") == first
    context
  end

  step "each event is written to the agent's output as one line", context do
    lines = bridge_lines(context)
    assert length(lines) == 2
    assert Enum.all?(lines, &(JSON.decode!(&1)["jsonrpc"] == "2.0"))
    context
  end

  step "the MC answers with an HTTP error {int}", %{args: [status]} = context do
    bridge(context, "caller", fn _e, _h, _b, _emit -> {:ok, status, %{}} end)
  end

  step "the agent had sent a request", context do
    HalC2.Mcp.Bridge.line(context.bridge, request("tools/list", %{}))
    HalC2.Mcp.Bridge.flush(context.bridge)
    context
  end

  step "the agent had sent a notification", context do
    HalC2.Mcp.Bridge.line(
      context.bridge,
      ~s({"jsonrpc":"2.0","method":"notifications/cancelled"})
    )

    HalC2.Mcp.Bridge.flush(context.bridge)
    context
  end

  step ~r/^the agent receives error (?<code>-?\d+) "(?<message>[^"]+)" for that request$/,
       %{args: [code, message]} = context do
    assert [line] = bridge_lines(context)

    assert %{"id" => 1, "error" => %{"code" => parsed, "message" => ^message}} =
             JSON.decode!(line)

    assert parsed == String.to_integer(code)
    context
  end

  step "nothing is written, since a notification expects no answer", context do
    assert bridge_lines(context) == []
    context
  end

  step "the agent writes a line that is not valid JSON to the local command", context do
    context = bridge(context, "caller", mc_transport())
    HalC2.Mcp.Bridge.line(context.bridge, "this is not json")
    HalC2.Mcp.Bridge.flush(context.bridge)
    context
  end

  step ~r/^it receives error (?<code>-?\d+) "(?<message>[^"]+)"$/,
       %{args: [code, message]} = context do
    assert [line] = bridge_lines(context)
    assert %{"error" => %{"code" => parsed, "message" => ^message}} = JSON.decode!(line)
    assert parsed == String.to_integer(code)
    context
  end

  step ~r/^the local command is started with no MCP address$/, context do
    Map.put(
      context,
      :cli,
      HalC2.Mcp.BridgeCli.command("acp-mcp-bridge", [], %{
        "HAL_C2_ACP_MCP_AUTHORIZATION" => "Bearer x"
      })
    )
  end

  step ~r/^the local command is started with no credential$/, context do
    Map.put(
      context,
      :cli,
      HalC2.Mcp.BridgeCli.command("acp-mcp-bridge", [], %{
        "HAL_C2_ACP_MCP_ENDPOINT" => "http://127.0.0.1/mcp"
      })
    )
  end

  step "it ends with status {int} saying what is missing", %{args: [status]} = context do
    assert {:error, ^status, message} = context.cli
    assert message =~ "HAL_C2_ACP_MCP_ENDPOINT"
    assert message =~ "HAL_C2_ACP_MCP_AUTHORIZATION"
    context
  end

  # --- one tool call from a terminal ------------------------------------------------------

  step "the terminal has the MCP address and credential of {string}",
       %{args: [thread]} = context do
    env = %{
      "HAL_C2_ACP_MCP_ENDPOINT" => HalC2.Mcp.endpoint(),
      "HAL_C2_ACP_MCP_AUTHORIZATION" => credential(context, thread)
    }

    context
    |> Map.put(:terminal_env, env)
    |> Map.put(:sessions_before, :ets.info(HalC2.Mcp.Sessions, :size))
  end

  step ~r/^"call (?<tool>\S+) with (?<arguments>.+)" is run$/,
       %{args: [tool, arguments]} = context do
    Map.put(
      context,
      :cli,
      HalC2.Mcp.BridgeCli.command("acp-mcp-call", [tool, arguments], context.terminal_env)
    )
  end

  step "the tool's result is printed as JSON", context do
    assert {:ok, output} = context.cli
    assert %{"structuredContent" => %{"providers" => [_ | _]}} = JSON.decode!(output)
    context
  end

  step "the call used a fresh authenticated MCP session", context do
    assert :ets.info(HalC2.Mcp.Sessions, :size) > context.sessions_before
    context
  end

  step "a tool answers with a structured result and the same JSON as its text, plus the text {string}",
       %{args: [said]} = context do
    structured = %{"taskId" => "task-1", "status" => "failed"}

    result = %{
      "structuredContent" => structured,
      "content" => [
        %{"type" => "text", "text" => JSON.encode!(structured)},
        %{"type" => "text", "text" => said}
      ],
      "isError" => true
    }

    {base, _log} =
      HalC2.Test.FakeHttp.start(%{
        "/mcp" => fn conn ->
          case JSON.decode!(conn.assigns.fake_http_body) do
            %{"id" => id, "method" => "tools/call"} ->
              {200, %{"jsonrpc" => "2.0", "id" => id, "result" => result}}

            %{"id" => id} ->
              {200, %{"jsonrpc" => "2.0", "id" => id, "result" => %{}}}

            _ ->
              {202, %{}}
          end
        end
      })

    Map.merge(context, %{
      tool_result: result,
      terminal_env: %{
        "HAL_C2_ACP_MCP_ENDPOINT" => base <> "/mcp",
        "HAL_C2_ACP_MCP_AUTHORIZATION" => "Bearer terminal"
      }
    })
  end

  step "the tool is called from a terminal", context do
    call =
      HalC2.Mcp.BridgeCli.command("acp-mcp-call", ["task_status", "{}"], context.terminal_env)

    Map.put(context, :cli, call)
  end

  step "the printed result holds the structured result and {string}",
       %{args: [said]} = context do
    assert {:ok, output} = context.cli
    printed = JSON.decode!(output)
    assert printed["structuredContent"] == context.tool_result["structuredContent"]
    assert said in Enum.map(printed["content"], & &1["text"])
    assert printed["isError"]
    Map.put(context, :printed, printed)
  end

  step "not the JSON a second time as text", context do
    structured = context.tool_result["structuredContent"]

    for %{"text" => text} <- context.printed["content"] do
      refute JSON.decode(text) == {:ok, structured}
    end

    {:ok, output} = context.cli
    assert length(String.split(output, structured["taskId"])) == 2
    context
  end

  step "the terminal call is made with arguments that are not a JSON object", context do
    env = %{
      "HAL_C2_ACP_MCP_ENDPOINT" => HalC2.Mcp.endpoint(),
      "HAL_C2_ACP_MCP_AUTHORIZATION" => credential(context, "caller")
    }

    Map.put(
      context,
      :cli,
      HalC2.Mcp.BridgeCli.command("acp-mcp-call", ["orchestrator_capabilities", "[]"], env)
    )
  end

  step "the terminal call is made to an MC that rejects the initialization", context do
    post = fn _e, _h, body, emit ->
      %{"id" => id} = JSON.decode!(body)

      if id,
        do:
          emit.(%{
            "jsonrpc" => "2.0",
            "id" => id,
            "error" => %{"code" => -32603, "message" => "no"}
          })

      {:ok, 200, %{}}
    end

    result =
      HalC2.Mcp.Bridge.call_tool(
        "http://mc.invalid/mcp",
        "Bearer x",
        "orchestrator_capabilities",
        %{},
        post
      )

    Map.put(context, :cli, wrap_cli(result))
  end

  step "the terminal call is made for a tool that fails", context do
    post = fn _e, _h, body, emit ->
      decoded = JSON.decode!(body)
      id = decoded["id"]
      method = decoded["method"]

      cond do
        method == "initialize" ->
          emit.(%{
            "jsonrpc" => "2.0",
            "id" => id,
            "result" => %{"protocolVersion" => "2025-06-18"}
          })

        id != nil ->
          emit.(%{
            "jsonrpc" => "2.0",
            "id" => id,
            "error" => %{"code" => -32603, "message" => "it broke"}
          })

        true ->
          :ok
      end

      {:ok, 200, %{}}
    end

    result =
      HalC2.Mcp.Bridge.call_tool(
        "http://mc.invalid/mcp",
        "Bearer x",
        "hal_c2_teleport",
        %{},
        post
      )

    Map.put(context, :cli, wrap_cli(result))
  end

  step "it ends with a non-zero status and says the arguments must be a JSON object", context do
    assert {:error, status, message} = context.cli
    assert status != 0
    assert message =~ "arguments must be a JSON object"
    context
  end

  step "it ends with a non-zero status and says {string}", %{args: [said]} = context do
    assert {:error, status, message} = context.cli
    assert status != 0
    assert message =~ String.trim(said, "\"")
    context
  end

  step "it ends with a non-zero status and says {string} with the reason",
       %{args: [said]} = context do
    assert {:error, status, message} = context.cli
    assert status != 0
    assert message =~ String.trim(said, "\"")
    assert message =~ "it broke"
    context
  end

  # --- MCP over the ACP connection -----------------------------------------------------------

  step "an ACP agent connects to an MCP server over the ACP connection", context do
    over_acp(context)
  end

  step "it names a server other than {string}", %{args: [name]} = context do
    Map.put(
      context,
      :over_acp_result,
      HalC2.Mcp.OverAcp.connect(context.over_acp, "other-#{name}")
    )
  end

  step ~r/^the connection is refused with "(?<text>[^"]+)" and the name$/,
       %{args: [text]} = context do
    assert {:error, message} = context.over_acp_result
    assert message =~ text
    assert message =~ "other-hal-c2"
    context
  end

  step "an ACP agent has {int} MCP connections open over the ACP connection",
       %{args: [count]} = context do
    context = over_acp(context)

    ids =
      for _ <- 1..count do
        {:ok, id} = HalC2.Mcp.OverAcp.connect(context.over_acp, "hal-c2")
        id
      end

    Map.put(context, :over_acp_ids, ids)
  end

  # "It is refused with ..." is the shared step in stacked_pull_requests_steps:
  # it reads `World.failure/1`, so the refusal is also put where that reads.
  step "it opens another", context do
    refused(context, HalC2.Mcp.OverAcp.connect(context.over_acp, "hal-c2"))
  end

  step "an ACP agent sends an MCP message larger than 8 MiB over the ACP connection", context do
    context = over_acp(context)
    {:ok, id} = HalC2.Mcp.OverAcp.connect(context.over_acp, "hal-c2")
    big = String.duplicate("a", 8 * 1024 * 1024 + 1)
    result = HalC2.Mcp.OverAcp.message(context.over_acp, id, "tools/list", %{"pad" => big})

    context
    |> refused(result)
    |> Map.put(:over_acp_id, id)
  end

  step "the connection stays usable for smaller messages", context do
    assert {:ok, %{}} = HalC2.Mcp.OverAcp.message(context.over_acp, context.over_acp_id, "ping")
    context
  end

  step "an ACP agent has an MCP connection open over the ACP connection", context do
    context = over_acp(context)
    {:ok, id} = HalC2.Mcp.OverAcp.connect(context.over_acp, "hal-c2")

    {:ok, _} =
      HalC2.Mcp.OverAcp.message(context.over_acp, id, "initialize", %{
        "protocolVersion" => "2025-06-18"
      })

    [session_id] = Agent.get(context.recorded, & &1)
    assert HalC2.Mcp.session?(session_id)

    context |> Map.put(:over_acp_id, id) |> Map.put(:mcp_session_id, session_id)
  end

  step "it disconnects", context do
    assert :ok = HalC2.Mcp.OverAcp.disconnect(context.over_acp, context.over_acp_id)
    context
  end

  step "the MC's MCP session for it is ended", context do
    refute HalC2.Mcp.session?(context.mcp_session_id)
    context
  end

  step "a session the MC no longer has is not an error", context do
    assert :ok = HalC2.Mcp.end_session(credential(context, "caller"), context.mcp_session_id)
    assert :ok = HalC2.Mcp.end_session(credential(context, "caller"), "a-session-that-never-was")
    context
  end

  step "an ACP agent has several MCP connections open over the ACP connection", context do
    context = over_acp(context)

    ids =
      for _ <- 1..3 do
        {:ok, id} = HalC2.Mcp.OverAcp.connect(context.over_acp, "hal-c2")

        {:ok, _} =
          HalC2.Mcp.OverAcp.message(context.over_acp, id, "initialize", %{
            "protocolVersion" => "2025-06-18"
          })

        id
      end

    sessions = Agent.get(context.recorded, & &1)
    assert length(sessions) == 3
    assert Enum.all?(sessions, &HalC2.Mcp.session?/1)

    context |> Map.put(:over_acp_ids, ids) |> Map.put(:mcp_session_ids, sessions)
  end

  step "its session ends", context do
    assert :ok = HalC2.Mcp.OverAcp.dispose(context.over_acp)
    context
  end

  step "every one of them is closed", context do
    assert HalC2.Mcp.OverAcp.connection_count(context.over_acp) == 0
    refute Enum.any?(context.mcp_session_ids, &HalC2.Mcp.session?/1)
    context
  end

  # --- runtime and orchestration instructions ---------------------------------------------

  step "{string} runs on {string} with the model {string} and high reasoning effort",
       %{args: [_thread, _driver, model]} = context do
    Map.put(context, :runtime_model, model)
  end

  step "the agent's instructions say it is running in HAL-C2 through the Claude Code harness as {string} with high reasoning effort",
       %{args: [model]} = context do
    instructions = claude_system_prompt(context, model: model, effort: "high")

    assert instructions =~
             "running in HAL-C2 through the Claude Code harness, as #{model} with high reasoning effort"

    Map.put(context, :agent_instructions, instructions)
  end

  step "they say there is no need to mention this unless asked", context do
    assert context.agent_instructions =~ "No need to mention this otherwise"
    context
  end

  step "{string} runs on a provider whose model is chosen automatically",
       %{args: [_thread]} = context do
    Map.put(context, :runtime_model, "auto")
  end

  step "the agent's instructions name the harness but no model", context do
    instructions = claude_system_prompt(context, model: context.runtime_model, effort: nil)
    assert instructions =~ "through the Claude Code harness."
    refute instructions =~ "through the Claude Code harness, as"
    context
  end

  step "the agent's instructions say it can embed images and videos in its answer using Markdown with absolute file paths",
       context do
    instructions = claude_system_prompt(context, model: "claude-haiku", effort: nil)

    assert instructions =~
             "embed images and videos in your response using Markdown with absolute file paths"

    context
  end

  step "the {string} server is attached to {string}", %{args: [_name, thread]} = context do
    assert HalC2.Mcp.for_agent(World.thread_id(context, thread), "codex") != nil
    Map.put(context, :server_attached, true)
  end

  step "the {string} server is not attached to {string}", %{args: [_name, _thread]} = context do
    Map.put(context, :server_attached, false)
  end

  step "the agent's instructions require linking every pull request it creates or updates to the thread, each layer of a stack included",
       context do
    instructions = claude_system_prompt(context, model: "claude-haiku", effort: nil)
    assert instructions =~ "link_pull_request"
    assert instructions =~ "every pull request you create, take over or push to"
    assert instructions =~ "every layer"
    Map.put(context, :agent_instructions, instructions)
  end

  step "the agent's instructions say delegate_task is for another provider's model, settings the user asked for, a worktree, or work past the turn",
       context do
    told(context, [
      "Use it for another provider's model, for settings the user asked for, for a worktree of its own, and for work that outlasts this turn."
    ])
  end

  step "the agent's instructions say to link a pull request it creates, takes over or pushes to, and not one it only reads or reviews",
       context do
    told(context, [
      "every pull request you create, take over or push to for this thread, and not one you only read or review",
      "immediately after creating a PR or taking one over"
    ])
  end

  step "the agent's instructions say to open the browser preview only when the current request asks for browser work",
       context do
    told(context, [
      "Open the preview only when the current request asks for browser work, never unasked"
    ])
  end

  step "the agent's instructions say to check and record its own edit in the browser preview when the current request asks for browser work",
       context do
    told(context, [
      "only when the current request asks for browser work",
      "When it does ask, check your edit there and record it with the `preview_recording_*` tools."
    ])
  end

  step "the agent's instructions say an independent review round is a new delegated task",
       context do
    told(context, [
      "For an independent review round, start a new `delegate_task` with the full context"
    ])
  end

  step "they say a follow-up that needs the same child's context is sent to that child's thread",
       context do
    told(context, [
      "send a follow-up that needs the same child's context to its `childThreadId` with `hal_c2_thread_send`"
    ])
  end

  step "they tell it to list the thread's pull requests before finishing", context do
    assert context.agent_instructions =~
             "Before finishing PR work, call list_thread_pull_requests"

    context
  end

  step "they forbid linking unrelated pull requests", context do
    assert context.agent_instructions =~ "Do not link unrelated PRs"
    context
  end

  step "they tell it to report a link that failed", context do
    assert context.agent_instructions =~
             "report that failure instead of claiming the PR is linked"

    context
  end

  step "{string} runs on an agent that has no system prompt of its own",
       %{args: [_thread]} = context do
    context
  end

  step "{string} runs on an agent that takes a system prompt", %{args: [_thread]} = context do
    context
  end

  step "the user sends the first message of {string} and then a second one",
       %{args: [_thread]} = context do
    first = HalC2.Mcp.Instructions.first_run_prompt("first ask", 1, context.server_attached)
    second = HalC2.Mcp.Instructions.first_run_prompt("second ask", 2, context.server_attached)

    context |> Map.put(:first_message, first) |> Map.put(:second_message, second)
  end

  step "the user sends the first message of {string}", %{args: [_thread]} = context do
    Map.put(
      context,
      :first_message,
      HalC2.Mcp.Instructions.first_run_prompt("first ask", 1, context.server_attached)
    )
  end

  step "the orchestration instructions are in front of the first message", context do
    assert context.first_message =~ "<hal_c2_orchestration_instructions>"
    assert context.first_message =~ "HAL-C2 orchestration"
    assert String.ends_with?(context.first_message, "<user_request>\nfirst ask\n</user_request>")
    context
  end

  step "the second message is sent without them", context do
    assert context.second_message == "second ask"
    context
  end

  step "the message is sent without the orchestration instructions", context do
    assert context.first_message == "first ask"
    context
  end

  step "the orchestration instructions are in the agent's system prompt", context do
    instructions = claude_system_prompt(context, model: "claude-haiku", effort: nil)
    assert instructions =~ "HAL-C2 orchestration"
    assert instructions =~ HalC2.Mcp.Instructions.system_prompt(true)
    assert HalC2.Mcp.Instructions.system_prompt(false) == nil
    context
  end

  step "the user's messages are sent as written", context do
    message = HalC2.Claude.Protocol.user_message("as written") |> IO.iodata_to_binary()
    assert JSON.decode!(message)["message"]["content"] == "as written"
    context
  end

  # --- helpers ---------------------------------------------------------------------

  defp request(method, params \\ %{}),
    do: JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})

  # A request of the version `context.client_version`, as its client sends it over HTTP;
  # `headers` replace its own.
  defp stateless(context, path, method, params \\ %{}, headers \\ []) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => context.client_version,
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    named = for name <- List.wrap(params["name"]), do: {"mcp-name", name}
    own = [{"mcp-protocol-version", context.client_version}, {"mcp-method", method}] ++ named
    post_mcp(context, path, request(method, Map.put(params, "_meta", meta)), own ++ headers)
  end

  defp post_mcp(context, path, body, headers) do
    conn = Plug.Test.conn(:post, path, body)

    conn =
      [{"authorization", context.client_authorization}, {"content-type", "application/json"}]
      |> Enum.concat(headers)
      |> Enum.reduce(conn, fn {k, v}, conn -> Plug.Conn.put_req_header(conn, k, v) end)
      |> HalC2.Web.Entry.call([])

    {conn.status, JSON.decode!(conn.resp_body), conn.resp_headers}
  end

  # A Claude thread whose finished turn's agent was handed the server `name`, which answers;
  # its credential in `context.credential`.
  defp claude_with_server(context, name) do
    context =
      context
      |> World.create_thread(@claude_thread, "demo", %{
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-haiku"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })
      |> World.send_turn(@claude_thread, "hello")

    World.await_runs(context, @claude_thread, ["completed"])
    assert [auth] = claude_credentials(context, name)
    assert {200, _} = HalC2.Mcp.handle(auth, request("tools/list", %{}))
    Map.put(context, :credential, auth)
  end

  # The credential each Claude start was handed for the server `name`, oldest first.
  defp claude_credentials(context, name) do
    for servers <- World.claude_mcp_servers(context),
        do: get_in(servers, [name, "headers", "Authorization"])
  end

  # The credential the thread's agent was last handed.
  defp handed(context, @claude_thread), do: context |> claude_credentials("hal-c2") |> List.last()

  defp handed(context, @acp_thread) do
    opened =
      World.acp_requests(context, "session/new") ++ World.acp_requests(context, "session/resume")

    server =
      opened |> List.last() |> Map.fetch!("mcpServers") |> Enum.find(&(&1["name"] == "hal-c2"))

    [%{"name" => "Authorization", "value" => auth}] = server["headers"]
    auth
  end

  defp handed(context, _codex) do
    server = get_in(latest_session(context), ["params", "config", "mcp_servers", "hal-c2"])
    server["http_headers"]["Authorization"]
  end

  defp acp_sessions(context) do
    for method <- ~w(session/new session/resume session/load),
        do: length(World.acp_requests(context, method))
  end

  # A turn on each of the scenario's three threads that runs until it is let go.
  defp hold_turns(context, codex) do
    held = [{codex, "wait for it"}, {@claude_thread, "hold the turn"}, {@acp_thread, "wait"}]
    context = Enum.reduce(held, context, fn {t, text}, c -> World.send_turn(c, t, text) end)
    for {thread, _text} <- held, do: await_active(context, thread)
    context
  end

  defp tool_request(name, arguments),
    do: request("tools/call", %{"name" => name, "arguments" => arguments})

  defp credential(context, thread),
    do: HalC2.Mcp.server(World.thread_id(context, thread), "codex").authorization

  defp await_active(context, thread) do
    World.await_state(context, thread, fn state ->
      Enum.any?(HalC2.StreamState.list(state, "run"), &(&1["status"] == "running"))
    end)
  end

  # Ends the thread's running turn: steering the fake Codex with "say" answers and completes it.
  defp end_turn(context, thread) do
    if Enum.any?(World.runs(context, thread), &(&1["status"] in ~w(starting running waiting))) do
      await_active(context, thread)
      World.send_turn(context, thread, "say done")
    end

    World.await_state(context, thread, fn state ->
      Enum.all?(
        HalC2.StreamState.list(state, "run"),
        &(&1["status"] not in ~w(preparing starting running waiting))
      )
    end)

    context
  end

  defp stop_session(context, thread) do
    state = World.state(context, thread)
    [session | _] = HalC2.StreamState.list(state, "provider-session")

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "provider-session.detach",
        "commandId" => "cmd-detach-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, thread),
        "providerSessionId" => session["id"]
      })
  end

  # --- orchestrator capabilities ---------------------------------------------------

  # Option trees the size of OpenCode's, whose 567 models made the answer 258 KB.
  step "provider {string} offers {int} models, each with its own option descriptors",
       %{args: [instance, count]} = context do
    own =
      HalC2.Environment.providers()
      |> Enum.find(&(&1["instanceId"] == instance))
      |> Map.fetch!("models")
      |> length()

    models =
      for n <- 0..(count - own - 1) do
        %{
          "slug" => "bulk-model-#{n}",
          "name" => "Bulk Model #{n}",
          "capabilities" => %{
            "optionDescriptors" => [
              %{
                "id" => "variant",
                "label" => "Variant #{n}",
                "type" => "select",
                "options" =>
                  for level <- ~w(minimal low medium high xhigh max) do
                    %{"id" => level, "label" => "Reasoning #{level} for model #{n}"}
                  end
              }
            ]
          }
        }
      end

    World.put_settings(context, %{"providers" => %{instance => %{"customModels" => models}}})
  end

  step(
    "the agent of {string} asks for the orchestrator capabilities",
    %{args: [caller]} = context,
    do: capabilities(context, caller, %{})
  )

  step ~r/^the agent of "(?<caller>[^"]+)" asks for the orchestrator capabilities with (?<arguments>.+)$/,
       %{args: [caller, arguments]} = context do
    args =
      for part <- String.split(arguments, " and "), into: %{} do
        case Regex.run(~r/^(\w+)(?: (?:"(.*)"|(\d+)))?$/, part) do
          [_, "includeOptions"] -> {"includeOptions", true}
          [_, key, "", number] -> {key, String.to_integer(number)}
          [_, key, value] -> {key, value}
        end
      end

    capabilities(context, caller, args)
  end

  # A provider with a short catalog is listed whole, none of it cut short.
  step "{string} lists every current model it offers", %{args: [instance]} = context do
    own =
      HalC2.Environment.providers()
      |> Enum.find(&(&1["instanceId"] == instance))
      |> Map.fetch!("models")
      |> Enum.map(& &1["slug"])

    assert own != [], "the test MC offers no models on #{instance}"
    provider = provider(context, instance)
    assert provider, "#{instance} is not listed"
    refute provider["modelsTruncated"]
    assert provider["modelCount"] == length(own)
    assert Enum.sort(Enum.map(provider["models"], & &1["id"])) == Enum.sort(own)
    context
  end

  step "each provider lists at most 25 models, each with an id and a label", context do
    assert {:ok, %{"providers" => providers}} = context.mcp_result

    for provider <- providers do
      assert length(provider["models"]) <= 25
      assert Enum.all?(provider["models"], &(is_binary(&1["id"]) and is_binary(&1["label"])))
    end

    context
  end

  step "{string} reports {int} models in all and that its list is cut short",
       %{args: [instance, count]} = context do
    provider = provider(context, instance)
    assert provider["modelCount"] == count
    assert provider["modelsTruncated"] == true
    assert length(provider["models"]) < count
    context
  end

  step "no listed model carries option descriptors", context do
    assert {:ok, %{"providers" => providers}} = context.mcp_result
    refute Enum.any?(providers, &Enum.any?(&1["models"], fn model -> model["options"] end))
    context
  end

  step "the answer is under {int} characters, where with every option descriptor it is over {int}",
       %{args: [compact, full]} = context do
    assert {:ok, answer} = context.mcp_result
    assert String.length(JSON.encode!(answer)) < compact

    {:ok, everything} =
      World.mcp_tool(context, "caller", "orchestrator_capabilities", %{
        "providerInstanceId" => "codex",
        "includeOptions" => true
      })

    assert String.length(JSON.encode!(everything)) > full
    context
  end

  step "{string} is the only provider and lists all {int} models",
       %{args: [instance, count]} = context do
    assert {:ok, %{"providers" => [provider]}} = context.mcp_result
    assert provider["providerInstanceId"] == instance
    assert length(provider["models"]) == count
    refute provider["modelsTruncated"]
    context
  end

  step "only {string} is listed, with its option descriptors", %{args: [model]} = context do
    assert {:ok, %{"providers" => [provider]}} = context.mcp_result
    assert [%{"id" => ^model, "options" => [_ | _]}] = provider["models"]
    context
  end

  # A capabilities query matches every word on its own against a model's id and
  # label, so the expectation is computed with those semantics over the catalog
  # the query ran against — not a hard count from the old substring behavior.
  step "the listed models are those whose id or label contains every word of {string}",
       %{args: [query]} = context do
    provider = provider(context, "codex")
    words = String.split(String.downcase(query))

    expected =
      HalC2.Environment.providers()
      |> Enum.find(&(&1["instanceId"] == "codex"))
      |> Map.fetch!("models")
      |> Enum.filter(fn model ->
        text = String.downcase("#{model["slug"]} #{model["name"]}")
        Enum.all?(words, &String.contains?(text, &1))
      end)
      |> Enum.map(& &1["slug"])

    assert expected != []
    assert provider["modelCount"] == length(expected)
    assert Enum.sort(Enum.map(provider["models"], & &1["id"])) == Enum.sort(expected)

    for model <- provider["models"] do
      text = String.downcase("#{model["id"]} #{model["label"]}")
      assert Enum.all?(words, &String.contains?(text, &1))
    end

    context
  end

  step "every listed model carries its option descriptors", context do
    provider = provider(context, "codex")

    bulk = Enum.filter(provider["models"], &String.starts_with?(&1["id"], "bulk-model-"))
    assert length(bulk) > 25
    assert Enum.all?(bulk, &(&1["options"] != nil))
    context
  end

  # --- capabilities search ---------------------------------------------------------

  # Codex's own model list, as `model/list` answers it: a model Codex offers an upgrade
  # from is legacy.
  step ~r/^provider "codex" offers the models (?<models>"[^"]+"(?:(?:,| and) "[^"]+")*)(?:, and the legacy model "(?<legacy>[^"]+)")?$/,
       %{args: args} = context do
    [models | legacy] = args
    current = Regex.scan(~r/"([^"]+)"/, models, capture: :all_but_first) |> List.flatten()
    codex_models(context, current, Enum.reject(legacy, &(&1 in [nil, ""])))
  end

  step "provider {string} offers current models and one legacy model {string}",
       %{args: ["codex", legacy]} = context do
    codex_models(context, ["gpt-6-luna", "gpt-5.5"], [legacy])
  end

  step "the agent of {string} asks for the orchestrator capabilities searching {string}",
       %{args: [caller, query]} = context do
    capabilities(context, caller, %{"query" => query}) |> Map.put(:query, query)
  end

  step "{string} lists {string} and not {string}",
       %{args: [instance, listed, left_out]} = context do
    ids = listed_ids(context, instance)
    assert listed in ids
    refute left_out in ids
    context
  end

  step "a query of {string} still names the provider and lists its models",
       %{args: [query]} = context do
    context = capabilities(context, "caller", %{"query" => query})
    assert Enum.sort(listed_ids(context, query)) == Enum.sort(context.codex_current)
    context
  end

  step "the listed models are those whose id or label has both words, legacy models included",
       context do
    expected = models_with(context.codex_models, String.split(String.downcase(context.query)))
    assert Enum.any?(expected, & &1["legacy"]), "no legacy model has both words"
    assert Enum.sort(listed_ids(context, "codex")) == Enum.sort(Enum.map(expected, & &1["id"]))

    legacy = for model <- provider(context, "codex")["models"], model["legacy"], do: model["id"]
    assert legacy == for(model <- expected, model["legacy"], do: model["id"])
    context
  end

  step "{string} lists its current models", %{args: [instance]} = context do
    assert Enum.sort(listed_ids(context, instance)) == Enum.sort(context.codex_current)
    context
  end

  step "{string} reports its legacy model as left out", %{args: [instance]} = context do
    assert provider(context, instance)["legacyModelCount"] == 1
    context
  end

  step "searching {string} lists only its models whose id or label has {string} and {string}",
       %{args: [query, first, second]} = context do
    context = capabilities(context, "caller", %{"query" => query})
    expected = models_with(context.codex_models, [first, second])
    assert Enum.any?(expected, & &1["legacy"])
    assert Enum.sort(listed_ids(context, "codex")) == Enum.sort(Enum.map(expected, & &1["id"]))
    context
  end

  # An OpenCode server's catalog. Each of its first five models has an older release of its
  # family, one more model is deprecated, and three are hidden, one of them an old release.
  step "provider {string} offers {int} current models, legacy models and hidden models",
       %{args: ["opencode", count]} = context do
    current = for n <- 1..count, do: "model-#{String.pad_leading("#{n}", 2, "0")}"
    older = for slug <- Enum.take(current, 5), do: slug <> "-old"
    hidden = ["hidden-1", "hidden-2", hd(older)]

    release = fn slug, fields ->
      {slug, Map.merge(%{"id" => slug, "name" => slug, "status" => "active"}, fields)}
    end

    models =
      for(
        slug <- current,
        do: release.(slug, %{"family" => slug, "release_date" => "2026-09-22"})
      ) ++
        for(
          slug <- older,
          family = String.trim_trailing(slug, "-old"),
          do: release.(slug, %{"family" => family, "release_date" => "2025-11-24"})
        ) ++
        [release.("gone", %{"status" => "deprecated"})] ++
        for slug <- ["hidden-1", "hidden-2"], do: release.(slug, %{})

    {url, _log} =
      HalC2.Test.FakeHttp.start(%{
        "/provider" =>
          {200,
           %{
             "all" => [%{"id" => "zen", "name" => "Zen", "models" => Map.new(models)}],
             "connected" => ["zen"]
           }}
      })

    zen = &("zen/" <> &1)

    World.merge_settings(%{
      "providers" => %{
        "opencode" => %{
          "enabled" => true,
          "serverUrl" => url,
          "customModels" => ["zen/my-own"]
        }
      }
    })

    HalC2.Acp.reload("opencode")
    offered = World.provider(context, "opencode")["models"]
    assert length(offered) == length(models) + 1

    order = Enum.map(["model-30", "model-20"], zen)

    context
    |> preferences([
      %{"type" => "order", "provider" => "opencode", "modelOrder" => order}
      | for(
          slug <- hidden,
          do: %{
            "type" => "hidden",
            "provider" => "opencode",
            "model" => zen.(slug),
            "hidden" => true
          }
        )
    ])
    |> Map.merge(%{
      opencode_current: order ++ (Enum.map(current, zen) -- order),
      opencode_legacy: Enum.map(tl(older) ++ ["gone"], zen),
      opencode_hidden: Enum.map(hidden, zen)
    })
  end

  step "the user marked one legacy OpenCode model as a favourite", context do
    favourite = hd(context.opencode_legacy)

    context
    |> preferences([
      %{
        "type" => "favorite",
        "provider" => "opencode",
        "model" => favourite,
        "favorite" => true
      }
    ])
    |> Map.put(:opencode_favourite, favourite)
  end

  step "{string} lists its first {int} current models in the user's order, the favourite and any custom models",
       %{args: [instance, count]} = context do
    ids = listed_ids(context, instance)
    chosen = [context.opencode_favourite, "zen/my-own"]
    assert ids -- chosen == Enum.take(context.opencode_current, count)
    assert chosen -- ids == []
    context
  end

  # What the user hid is not counted: they left it out themselves.
  step "the models left out are counted", context do
    opencode = provider(context, "opencode")
    assert opencode["modelsTruncated"]
    left_out = opencode["modelCount"] - length(opencode["models"])
    listed = listed_ids(context, "opencode")
    assert left_out == length(context.opencode_current -- listed)
    assert opencode["legacyModelCount"] == length(context.opencode_legacy -- listed)
    context
  end

  # The background's caller runs on Codex, so it is asked again from threads on OpenCode.
  step "no legacy or hidden model is listed unless it is a favourite, custom or the caller's own",
       context do
    left_out = context.opencode_legacy ++ context.opencode_hidden
    among = fn context -> Enum.filter(listed_ids(context, "opencode"), &(&1 in left_out)) end
    assert among.(context) == [context.opencode_favourite]

    for {own, n} <- Enum.with_index([List.last(context.opencode_legacy), "zen/hidden-1"]) do
      thread = "on opencode #{n}"

      context =
        context
        |> World.create_thread(thread, "demo", %{
          "modelSelection" => %{"instanceId" => "opencode", "model" => own}
        })
        |> capabilities(thread, %{})

      assert Enum.sort(among.(context)) == Enum.sort([context.opencode_favourite, own])
    end

    context
  end

  # OpenCode names a model with its provider's id in front, and the MC refuses one without.
  step "the capabilities left the OpenCode model {string} out of the list",
       %{args: [model]} = context do
    model = opencode_model(model)
    names = for(n <- 1..40, do: "zen/model-#{n}") ++ [model]
    World.put_os_env("FAKE_ACP_MODELS", JSON.encode!(names))
    context = context |> World.fake_providers() |> acp_agent(%{})
    World.merge_settings(%{"providers" => %{"opencode" => %{"enabled" => true}}})
    HalC2.Acp.reload("opencode")
    assert Enum.any?(World.provider(context, "opencode")["models"], &(&1["slug"] == model))

    context = capabilities(context, "caller", %{})
    assert provider(context, "opencode")["modelsTruncated"]
    refute model in listed_ids(context, "opencode")
    context
  end

  step "the agent of {string} delegates a task with the argument {string}",
       %{args: [caller, argument]} = context do
    arguments = %{"task" => "hello", argument => %{"type" => "worktree"}}

    Map.put(
      context,
      :mcp_result,
      World.mcp_tool(context, caller, "delegate_task", arguments)
    )
  end

  step "it is refused naming {string} and asking whether {string} was meant",
       %{args: [given, meant]} = context do
    assert {:error, "invalid_request", message} = context.mcp_result
    assert message =~ "arguments.#{given} is not an argument of this tool"
    assert message =~ ~s(Did you mean "#{meant}"?)
    context
  end

  step "{string} has no subagent", %{args: [title]} = context do
    assert World.entities(context, title, "subagent") == []
    context
  end

  step "the agent of {string} asks what it can delegate to, sending a {string} argument",
       %{args: [caller, argument]} = context do
    capabilities(context, caller, %{argument => %{"progressToken" => 1}})
  end

  step "the capabilities are answered", context do
    assert {:ok, %{"providers" => [_ | _]}} = context.mcp_result
    context
  end

  step "the cluster also holds a machine {string} that is offline", %{args: [label]} = context do
    descriptor = %{
      "environmentId" => "env-studio",
      "label" => label,
      "platform" => %{"os" => "darwin", "arch" => "arm64"}
    }

    # It was up when it sent this, then went down.
    send(HalC2.Shell, {:nodeup, :"studio@127.0.0.1"})
    GenServer.cast(HalC2.Shell, {:peer_environment, :"studio@127.0.0.1", descriptor})
    send(HalC2.Shell, {:nodedown, :"studio@127.0.0.1"})
    _ = HalC2.Shell.online_mcs()
    context
  end

  step "the agent of {string} reads the environment and asks what it can delegate to",
       %{args: [caller]} = context do
    answers =
      for tool <- ~w(hal_c2_environment_read orchestrator_capabilities) do
        assert {:ok, %{"machines" => machines}} = World.mcp_tool(context, caller, tool, %{})
        machines
      end

    Map.put(context, :machine_answers, answers)
  end

  step "both answers list the second MC as online and {string} as offline, and nothing about how to reach them",
       %{args: [label]} = context do
    peer = :erpc.call(context.peer, HalC2.Environment, :descriptor, [])

    expected =
      Enum.sort_by(
        [
          peer
          |> Map.take(~w(environmentId label))
          |> Map.merge(%{
            "platform" => Map.delete(peer["platform"], "machineId"),
            "online" => true
          }),
          %{
            "environmentId" => "env-studio",
            "label" => label,
            "platform" => %{"os" => "darwin", "arch" => "arm64"},
            "online" => false
          }
        ],
        & &1["label"]
      )

    assert context.machine_answers == [expected, expected]
    context
  end

  step "both answers list no other machines", context do
    assert context.machine_answers == [[], []]
    context
  end

  step "the agent of {string} delegates a task to OpenCode with {string}",
       %{args: [caller, model]} = context do
    assert {:ok, %{"childThreadId" => child}} =
             World.mcp_tool(context, caller, "delegate_task", %{
               "task" => "hello",
               "target" => %{
                 "providerInstanceId" => "opencode",
                 "model" => opencode_model(model)
               }
             })

    put_in(context, [:threads, "subagent"], child)
  end

  step "the subagent runs on {string}", %{args: [model]} = context do
    model = opencode_model(model)

    [run] =
      context |> World.await_runs("subagent", ["completed"]) |> HalC2.StreamState.list("run")

    assert run["modelSelection"] == %{"instanceId" => "opencode", "model" => model}

    # The agent's session was put on it.
    assert model in for(
             %{"in" => %{"params" => %{"configId" => "model", "value" => value}}} <-
               World.provider_log(context, "acp"),
             do: value
           )

    context
  end

  defp opencode_model(name), do: "zen/#{name}"

  # OpenCode, enabled before its command was installed. It logs apart from the healthy Grok.
  step "the cached state of a provider says it was not found", context do
    context = World.fake_providers(context)
    late = Path.join(context.mc.home, "late-opencode")

    World.merge_settings(%{
      "providers" => %{
        "grok" => %{"enabled" => true},
        "opencode" => %{"enabled" => true, "binaryPath" => late}
      }
    })

    HalC2.Acp.reload("grok")
    refute World.provider(context, "grok")["status"] == "error"
    context |> Map.merge(%{late: late, late_log: late <> ".jsonl"}) |> not_found()
  end

  step("the user has since fixed it", context, do: fixed(context))

  step "an agent delegates a task or creates threads on that provider", context do
    target = %{"providerInstanceId" => "opencode"}
    healthy = length(World.provider_log(context, "acp"))

    delegate = fn ->
      World.mcp_tool(context, "caller", "delegate_task", %{"task" => "hello", "target" => target})
    end

    delegated = delegate.()
    after_one = probes(context)
    again = delegate.()
    after_two = probes(context)

    context = context |> not_found() |> fixed()
    before = probes(context)

    created =
      World.mcp_tool(context, "caller", "create_threads", %{
        "threads" => [
          %{"prompt" => "say one", "target" => target},
          %{"prompt" => "say two", "target" => %{"driverKind" => "opencode"}}
        ]
      })

    Map.merge(context, %{
      delegated: [delegated, again],
      created: created,
      probed: %{
        delegate: after_one,
        delegate_again: after_two - after_one,
        create_threads: probes(context) - before
      },
      healthy_log: healthy
    })
  end

  step "the MC probes the provider once more and goes on if it is healthy", context do
    assert %{delegate: 1, create_threads: 1} = context.probed
    assert [{:ok, %{"childThreadId" => child}}, {:ok, _}] = context.delegated
    assert {:ok, %{"threads" => [_, _] = threads}} = context.created

    for id <- [child | Enum.map(threads, & &1["threadId"])] do
      context = put_in(context, [:threads, "on it"], id)
      [run] = context |> World.await_runs("on it", ["completed"]) |> HalC2.StreamState.list("run")
      assert run["modelSelection"]["instanceId"] == "opencode"
    end

    context
  end

  step "healthy providers are not probed again", context do
    assert context.probed.delegate_again == 0
    assert length(World.provider_log(context, "acp")) == context.healthy_log
    context
  end

  step "provider {string} is switched off", %{args: ["claude"]} = context do
    World.put_settings(context, %{"providers" => %{"claudeAgent" => %{"enabled" => false}}})

    refute Enum.find(HalC2.Environment.providers(), &(&1["instanceId"] == "claudeAgent"))[
             "enabled"
           ]

    context
  end

  step "{string} is unavailable because it is switched off", %{args: ["claude"]} = context do
    provider = provider(context, "claudeAgent")
    assert provider, "claudeAgent is not listed"
    refute provider["canRunChildTask"]
    assert "Provider instance is disabled." in provider["constraints"]
    context
  end

  step "it is not reported as missing, unhealthy or signed out", context do
    assert provider(context, "claudeAgent")["constraints"] == ["Provider instance is disabled."]
    context
  end

  # --- device instructions -------------------------------------------------------------

  step ~r/^the agent of "caller" runs on (?<provider>.+) with the device capability$/,
       %{args: [provider]} = context do
    context
    |> World.put_settings(%{"enableAgentDeviceAccess" => true})
    |> Map.put(:device_provider, provider)
  end

  step "the agent of {string} runs without the device capability", context do
    context
    |> World.put_settings(%{"enableAgentDeviceAccess" => false})
    |> Map.put(:device_provider, "Codex")
  end

  step "its session starts", context do
    Map.put(
      context,
      :session_instructions,
      session_instructions(context, context.device_provider)
    )
  end

  step "its instructions say to open devices with the device tools and run every launch, tap, screenshot and recording through them",
       context do
    for text <- context.session_instructions do
      assert text =~ "`device_open`"
      assert text =~ "Run every launch, tap, screenshot and recording through those tools"
    end

    context
  end

  step "they say ssh, simctl and adb stay for builds, installs and logs, and for device actions only when the user asks",
       context do
    for text <- context.session_instructions do
      assert text =~
               "ssh, simctl and adb stay for builds, installs and logs; use them for device actions only when the user asks"
    end

    context
  end

  step "its instructions say nothing about devices", context do
    for text <- context.session_instructions do
      assert text =~ "HAL-C2 orchestration"
      refute text =~ "device_open"
      refute text =~ "HAL-C2 devices"
    end

    context
  end

  step "no device is open in the thread of {string}", %{args: [_thread]} = context do
    # Agents may use devices, on fake device tools, and the MC has opened none.
    context = World.fake_device_tools(context)
    HalC2.Test.Mc.ensure(HalC2.Devices)
    id = World.thread_id(context, "caller")
    refute Enum.any?(HalC2.Devices.state()["sessions"], &(&1["threadId"] == id))
    World.put_settings(context, %{"enableAgentDeviceAccess" => true})
  end

  step "the agent of {string} asks for a device screenshot", %{args: [caller]} = context do
    Map.put(context, :mcp_result, World.mcp_tool(context, caller, "device_screenshot"))
  end

  step "it fails saying no device is open in this thread and to open one first", context do
    assert {:error, _code, message} = context.mcp_result
    assert message == "No device is open in this thread. Call device_open first."
    context
  end

  # --- background subagents -----------------------------------------------------------

  step ~r/^"caller" lists a subagent (?<owner>of its own provider instance running in the background|running in the background that .+)$/,
       %{args: [owner]} = context do
    context = background_subagent(context, "caller")

    case owner do
      "of its own provider instance" <> _ ->
        context

      "running in the background that an earlier provider of the thread started" ->
        put_run(context, "caller", %{"providerThreadId" => "provider-thread:earlier"})

      "running in the background that runs on a different provider instance than the caller" ->
        put_run(context, "caller", %{"providerInstanceId" => "claudeAgent"})

      "running in the background that has no known owner" ->
        World.put_entity(context, "caller", "turn-item", context.background_item, %{
          "s" => %{"runId" => nil}
        })
    end
  end

  step "{string} has no active run and a subagent running in the background",
       %{args: [thread]} = context do
    context |> end_turn(thread) |> background_subagent(thread)
  end

  step "that subagent sends a message to another thread of {string}",
       %{args: [project]} = context do
    # It calls with the thread's credential, as the caller's agent does.
    context = World.create_thread(context, "other", project)

    result =
      World.mcp_tool(context, "caller", "hal_c2_thread_send", %{
        "threadId" => World.thread_id(context, "other"),
        "message" => "say hi"
      })

    Map.put(context, :mcp_result, result)
  end

  step "the message is sent", context do
    assert {:ok, _} = context.mcp_result
    context
  end

  # A stop ends the subagent where its provider reports it: Claude reports it cancelled
  # ("Stopping or rewinding a Claude thread ends its background work"), as this does.
  step "the user stops the background work of {string}", %{args: [thread]} = context do
    context =
      World.put_entity(context, thread, "turn-item", context.background_item, %{
        "s" => %{"status" => "cancelled"}
      })

    World.await_row(World.thread_id(context, thread), &(&1["runningBackgroundTasks"] == []))
    context
  end

  step "that subagent delegates a task", context do
    result =
      World.mcp_tool(context, "caller", "delegate_task", %{
        "task" => "look around",
        "mode" => "async",
        "clientRequestId" => "background-#{System.unique_integer([:positive])}"
      })

    Map.put(context, :mcp_result, result)
  end

  # Codex's model list is `current` and `legacy` (each offering an upgrade), re-read now.
  defp codex_models(context, current, legacy) do
    listed =
      for slug <- current ++ legacy do
        %{
          "id" => slug,
          "model" => slug,
          "displayName" => slug,
          "isDefault" => slug == hd(current)
        }
        |> then(&if(slug in legacy, do: Map.put(&1, "upgrade", hd(current)), else: &1))
      end

    World.put_os_env("FAKE_CODEX_MODELS", JSON.encode!(listed))
    :ok = HalC2.Codex.Provider.load()

    context
    |> Map.put(:codex_current, current)
    |> Map.put(
      :codex_models,
      for(slug <- current ++ legacy, do: %{"id" => slug, "legacy" => slug in legacy})
    )
  end

  defp models_with(models, words),
    do: Enum.filter(models, fn model -> Enum.all?(words, &String.contains?(model["id"], &1)) end)

  defp listed_ids(context, instance) do
    provider = provider(context, instance)
    assert provider, "#{instance} is not listed"
    Enum.map(provider["models"], & &1["id"])
  end

  # The instructions a session of `provider` gets with the scenario's settings, as its
  # runtime sends them.
  defp session_instructions(context, "Codex") do
    context = new_session(context, "caller")
    start = World.codex_requests(context, "turn/start") |> List.last()
    entries = start["additionalContext"] || %{}
    [entries |> Enum.sort() |> Enum.map_join("\n\n", fn {_key, entry} -> entry["value"] end)]
  end

  # Claude's system prompt, and the server's own instructions, which its native
  # subagents are given with the server's tools.
  defp session_instructions(context, "Claude, and its native subagents") do
    context =
      context
      |> World.create_thread(@claude_thread, "demo", %{
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-haiku"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })
      |> World.send_turn(@claude_thread, "hello")

    World.await_runs(context, @claude_thread, ["completed"])
    argv = World.claude_starts(context) |> List.last()
    prompt = Enum.at(argv, Enum.find_index(argv, &(&1 == "--append-system-prompt")) + 1)
    assert [auth] = claude_credentials(context, "hal-c2")
    params = %{"protocolVersion" => "2025-03-26", "capabilities" => %{}}

    {200, %{"result" => %{"instructions" => served}}} =
      HalC2.Mcp.handle(auth, request("initialize", params))

    [prompt, served]
  end

  # Cursor runs on HAL-C2's Cursor sidecar over the fake Cursor SDK, signed in; what the
  # SDK was sent is the prompt.
  defp session_instructions(context, "Cursor") do
    context = HalC2.Test.AcpFixtures.ready(context)
    path = Path.join([Application.fetch_env!(:hal_c2, :home), "provider-auth", "cursor"])
    File.mkdir_p!(path)
    File.write!(Path.join(path, "cursor.json"), JSON.encode!(%{"apiKey" => "cursor-key"}))
    context = World.put_settings(context, %{"providers" => %{"cursor" => %{"enabled" => true}}})
    context = acp_turn(context, "cursor", "default")

    sent =
      for %{"event" => "send", "message" => message} <-
            HalC2.Test.AcpFixtures.log(context, "cursor-cursor"),
          do: message

    [List.last(sent)]
  end

  # OpenCode and Grok (an ACP agent) run on the fake ACP agent.
  defp session_instructions(context, provider) do
    instance = %{"OpenCode" => "opencode", "an ACP agent" => "grok"}[provider]
    context = acp_agent(context, %{"mcpCapabilities" => %{"http" => true}})
    context = acp_turn(context, instance, "default")
    [List.last(acp_prompts(context))]
  end

  # One turn on `instance`, completed.
  defp acp_turn(context, instance, model) do
    title = "devices on #{instance}"

    context =
      context
      |> World.create_thread(title, "demo", %{
        "modelSelection" => %{"instanceId" => instance, "model" => model},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })
      |> World.send_turn(title, "hello")

    World.await_state(context, title, fn state ->
      Enum.any?(HalC2.StreamState.list(state, "run"), &(&1["status"] in ~w(completed failed)))
    end)

    assert [%{"status" => "completed"}] = World.runs(context, title)
    context
  end

  # A subagent turn-item of the thread's latest run, still running after the run ended;
  # the thread lists it as background work.
  defp background_subagent(context, thread) do
    run = World.runs(context, thread) |> Enum.max_by(& &1["ordinal"])
    assert run["status"] not in ~w(preparing starting running waiting)
    id = "turn-item:subagent:background-#{System.unique_integer([:positive])}"

    context =
      World.put_entity(context, thread, "turn-item", id, %{
        "s" => %{
          "id" => id,
          "runId" => run["id"],
          "ordinal" => 1_000,
          "type" => "subagent",
          "status" => "running",
          "title" => "background subagent"
        }
      })

    World.await_row(World.thread_id(context, thread), &(&1["runningBackgroundTasks"] != []))
    context |> Map.put(:background_item, id) |> Map.put(:background_run, run["id"])
  end

  defp put_run(context, thread, fields),
    do: World.put_entity(context, thread, "run", context.background_run, %{"s" => fields})

  defp capabilities(context, caller, args),
    do:
      Map.put(
        context,
        :mcp_result,
        World.mcp_tool(context, caller, "orchestrator_capabilities", args)
      )

  defp preferences(context, changes) do
    {_, context} =
      World.call!(context, "hal-c2.updateModelPreferences", %{"changes" => changes})

    context
  end

  defp provider(context, instance) do
    assert {:ok, %{"providers" => providers}} = context.mcp_result
    Enum.find(providers, &(&1["providerInstanceId"] == instance))
  end

  # A fresh provider session for the thread: its turn ends, its session stops and a
  # new turn starts one again.
  defp new_session(context, thread) do
    context = end_turn(context, thread)
    stop_session(context, thread)
    before = length(World.codex_sessions(context))
    context = World.send_turn(context, thread, "wait again")
    await_active(context, thread)
    assert length(World.codex_sessions(context)) > before
    context
  end

  defp latest_session(context) do
    assert [_ | _] = sessions = World.codex_sessions(context)
    List.last(sessions)
  end

  # An ACP thread on the fake agent, which reports `capabilities` merged over
  # its defaults. The background's Codex thread is untouched.
  defp acp_agent(context, capabilities) do
    caps =
      Map.merge(
        %{
          "loadSession" => true,
          "sessionCapabilities" => %{"resume" => %{}, "list" => %{}, "delete" => %{}}
        },
        capabilities
      )

    System.put_env("FAKE_ACP_CAPS", JSON.encode!(caps))
    System.put_env("FAKE_ACP_LOG", Path.join(context.mc.home, "acp-requests.log"))

    ExUnit.Callbacks.on_exit(fn ->
      System.delete_env("FAKE_ACP_CAPS")
      System.delete_env("FAKE_ACP_LOG")
    end)

    if context[:threads][@acp_thread] do
      context
    else
      World.create_thread(context, @acp_thread, "demo", %{
        "modelSelection" => %{"instanceId" => "opencode", "model" => "openai/gpt-5"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })
    end
  end

  defp acp_servers(context, name) do
    params = World.acp_requests(context, "session/new") |> List.last()
    assert params, "the fake ACP agent was given no session"
    Enum.filter(params["mcpServers"] || [], &(&1["name"] == name))
  end

  defp acp_prompts(context) do
    for params <- World.acp_requests(context, "session/prompt"),
        do: params["prompt"] |> List.first() |> Map.get("text")
  end

  # The system prompt a Claude run of "caller" is launched with, from the same
  # args its runtime builds (`HalC2.Claude.Protocol.cli_args/1`).
  defp claude_system_prompt(context, opts) do
    mcp = HalC2.Mcp.for_agent(World.thread_id(context, "caller"), "claudeAgent")
    args = HalC2.Claude.Protocol.cli_args([mcp: mcp] ++ opts)
    index = Enum.find_index(args, &(&1 == "--append-system-prompt"))
    assert index, "the Claude launch carries no system prompt"
    Enum.at(args, index + 1)
  end

  defp told(context, rules) do
    # As one line: how the text wraps is no part of a rule.
    instructions =
      context
      |> claude_system_prompt(model: "claude-haiku", effort: nil)
      |> String.replace(~r/\s+/, " ")

    for rule <- rules, do: assert(instructions =~ rule)
    context
  end

  # The provider's last probe found no command.
  defp not_found(context) do
    File.rm(context.late)
    HalC2.Acp.reload("opencode")
    assert %{"status" => "error"} = World.provider(context, "opencode")
    context
  end

  # The command is there now, and nothing has looked again.
  defp fixed(context) do
    File.write!(context.late, """
    #!/bin/sh
    export FAKE_ACP_TRACE=#{sh(context.late_log)}
    exec #{sh(context.fakes.acp)} "$@"
    """)

    File.chmod!(context.late, 0o755)
    assert %{"status" => "error"} = World.provider(context, "opencode")
    context
  end

  # How often OpenCode was probed: the sessions it opened in the MC's scratch folder for it.
  defp probes(context) do
    case File.read(context.late_log) do
      {:ok, log} ->
        log
        |> String.split("\n", trim: true)
        |> Enum.map(&JSON.decode!/1)
        |> Enum.count(
          &(get_in(&1, ["in", "method"]) == "session/new" and
              &1["in"]["params"]["cwd"] =~ "hal-c2-acp")
        )

      {:error, :enoent} ->
        0
    end
  end

  # A bridge over `post`, collecting its output lines in an agent and telling the test
  # of each as it is written.
  defp bridge(context, thread, post, endpoint \\ HalC2.Mcp.endpoint()) do
    {:ok, lines} = Agent.start_link(fn -> [] end)
    test = self()

    {:ok, bridge} =
      HalC2.Mcp.Bridge.start_link(
        endpoint: endpoint,
        authorization: credential(context, thread),
        post: post,
        out: fn line ->
          Agent.update(lines, &[line | &1])
          send(test, {:bridge_line, line})
        end
      )

    ExUnit.Callbacks.on_exit(fn -> if Process.alive?(bridge), do: GenServer.stop(bridge) end)

    context |> Map.put(:bridge, bridge) |> Map.put(:bridge_lines, lines)
  end

  defp bridge_lines(context),
    do:
      Agent.get(context.bridge_lines, &Enum.reverse/1)
      |> Enum.map(&String.trim_trailing(&1, "\n"))

  defp with_recorder(context) do
    {:ok, recorded} = Agent.start_link(fn -> [] end)
    Map.put(context, :recorded, recorded)
  end

  # The MC itself as a transport: the same handler its HTTP route calls.
  defp mc_transport do
    fn _endpoint, headers, body, emit ->
      {status, resp_headers, reply} =
        HalC2.Mcp.handle_request(headers["authorization"], headers, body)

      if reply, do: emit.(reply)
      {:ok, status, resp_headers}
    end
  end

  # Answers initialize with a session and the asked-for protocol version, and
  # records the headers of every request it is given.
  defp recording_transport(recorded) do
    fn _endpoint, headers, body, emit ->
      Agent.update(recorded, &[headers | &1])
      request = JSON.decode!(body)

      if request["method"] == "initialize" do
        emit.(%{
          "jsonrpc" => "2.0",
          "id" => request["id"],
          "result" => %{"protocolVersion" => "2025-03-26"}
        })

        {:ok, 200, %{"mcp-session-id" => "session-1"}}
      else
        if request["id"], do: emit.(%{"jsonrpc" => "2.0", "id" => request["id"], "result" => %{}})
        {:ok, 200, %{}}
      end
    end
  end

  # Like the recording transport, but initialization waits for the test to
  # release it, so what the bridge holds back can be observed.
  defp gated_transport(recorded, test) do
    fn _endpoint, _headers, body, emit ->
      request = JSON.decode!(body)
      label = request["method"] || request["id"]
      Agent.update(recorded, &[label | &1])
      send(test, {:forwarded, label})

      if request["method"] == "initialize" do
        send(test, {:init_started, self()})

        receive do
          :release_init -> :ok
        end

        emit.(%{
          "jsonrpc" => "2.0",
          "id" => request["id"],
          "result" => %{"protocolVersion" => "2025-03-26"}
        })

        {:ok, 200, %{"mcp-session-id" => "session-1"}}
      else
        if request["id"] && request["method"],
          do: emit.(%{"jsonrpc" => "2.0", "id" => request["id"], "result" => %{}})

        {:ok, 200, %{}}
      end
    end
  end

  defp wrap_cli({:ok, result}), do: {:ok, JSON.encode!(result) <> "\n"}
  defp wrap_cli({:error, message}), do: {:error, 1, message}

  # Puts a refusal where the shared "it is refused with" step reads it.
  defp refused(context, {:error, message}) do
    log = Path.join(context.mc.home, "empty-cli.log")
    File.write!(log, "")

    context
    |> Map.put(:over_acp_result, {:error, message})
    |> Map.put(:reply, {:error, message, nil})
    |> Map.put(:cli, %{log: log})
  end

  defp refused(context, other), do: Map.put(context, :over_acp_result, other)

  # An MCP-over-ACP bridge for "caller" over the MC transport, recording the
  # session ids the MC hands out.
  defp over_acp(context) do
    context = with_recorder(context)
    recorded = context.recorded

    post = fn endpoint, headers, body, emit ->
      result = mc_transport().(endpoint, headers, body, emit)

      case result do
        {:ok, _status, %{"mcp-session-id" => session_id}} ->
          Agent.update(recorded, &[session_id | &1])

        _ ->
          :ok
      end

      result
    end

    delete = fn _endpoint, headers ->
      HalC2.Mcp.end_session(headers["authorization"], headers["mcp-session-id"])
      {:ok, 200}
    end

    {:ok, bridge} =
      HalC2.Mcp.OverAcp.start_link(
        endpoint: HalC2.Mcp.endpoint(),
        authorization: credential(context, "caller"),
        post: post,
        delete: delete
      )

    ExUnit.Callbacks.on_exit(fn -> if Process.alive?(bridge), do: GenServer.stop(bridge) end)
    Map.put(context, :over_acp, bridge)
  end

  # --- a turn waiting on the user ----------------------------------------------------

  # The fake Codex asks a question and, once answered, keeps the turn running.
  step "{string} has a turn in progress waiting on the user's answer",
       %{args: [thread]} = context do
    context = end_turn(context, thread)
    context = World.send_turn(context, thread, "ask, then hold")

    World.await_state(context, thread, fn state ->
      HalC2.StreamState.list(state, "runtime-request")
      |> Enum.any?(&(&1["kind"] == "user_input" and &1["status"] == "pending"))
    end)

    context
    |> Map.put(:thread, thread)
    |> Map.put(:credential, credential(context, thread))
  end

  # The credential's last call goes back a day and a minute (the liveness window is a
  # day) while the turn waits; then the user answers and the turn goes on.
  step "the user answers after longer than the idle limit", context do
    "Bearer " <> token = context.credential
    idle_since = System.monotonic_time(:millisecond) - (24 * 60 + 1) * 60 * 1_000
    assert :ets.update_element(HalC2.Mcp.Credentials, token, {3, idle_since})

    context = World.answer_questions(context, context.thread, "Red")
    assert {:ok, _} = context.reply, "answering failed: #{inspect(context.reply)}"

    World.await_state(context, context.thread, fn state ->
      HalC2.StreamState.list(state, "runtime-request")
      |> Enum.all?(&(&1["status"] != "pending"))
    end)

    context
  end

  step "the agent of {string} calls a tool", %{args: [_caller]} = context do
    response = HalC2.Mcp.handle(context.credential, tool_request("hal_c2_thread_list", %{}))
    Map.put(context, :mcp_response, response)
  end

  # One answer, or one from the agent of each provider the scenario is shown on.
  step "the call is allowed", context do
    responses = context[:mcp_responses] || [context.mcp_response]
    assert Enum.map(responses, &elem(&1, 0)) == Enum.map(responses, fn _ -> 200 end)

    for response <- responses do
      assert {200, %{"result" => %{"structuredContent" => %{"threads" => _}} = result}} = response
      refute result["isError"]
    end

    context
  end

  # --- optional arguments given as null ----------------------------------------------

  step "an agent reads a thread with {string} set to null", %{args: [field]} = context do
    nulled = World.mcp_tool(context, "caller", "hal_c2_thread_read", %{field => nil})
    omitted = World.mcp_tool(context, "caller", "hal_c2_thread_read", %{})
    Map.merge(context, %{mcp_result: nulled, omitted_result: omitted})
  end

  step "the thread is read as if {string} had not been given", %{args: [_field]} = context do
    assert {:ok, %{"thread" => %{"threadId" => _}} = read} = context.mcp_result
    assert {:ok, ^read} = context.omitted_result
    context
  end

  step "an argument where null means clearing, such as a project's icon, still clears it",
       context do
    project = World.project(context, "demo").id
    icon = %{"kind" => "emoji", "emoji" => "🚀"}
    update = &World.mcp_tool(context, "caller", "hal_c2_project_update", &1)

    assert {:ok, _} = update.(%{"projectId" => project, "projectIcon" => icon})
    World.await_row(project, &(&1["projectIcon"] == icon))
    assert {:ok, _} = update.(%{"projectId" => project, "projectIcon" => nil})
    World.await_row(project, &(&1["projectIcon"] == nil))
    context
  end

  defp set_mode(context, thread, type, field, mode) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => type,
        "commandId" => "cmd-mode-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, thread),
        field => mode
      })

    World.await_row(World.thread_id(context, thread), &(&1[field] == mode))
    context
  end
end
