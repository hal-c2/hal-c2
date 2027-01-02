defmodule HalC2.McpTest do
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Test.CloneGate

  @moduletag :tmp_dir
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)
  @project "project-mcp"

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)

    {_, 0} =
      System.cmd("git", ~w(-c user.name=t -c user.email=t@t commit -q --allow-empty -m init),
        cd: work
      )

    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])
    on_exit(fn -> Application.delete_env(:hal_c2, :codex_command) end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})

    start_supervised!({Registry, keys: :unique, name: HalC2.Claude.Registry},
      id: :claude_registry
    )

    start_supervised!({Registry, keys: :unique, name: HalC2.Acp.Registry}, id: :acp_registry)
    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    start_supervised!(HalC2.Mcp)
    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => @project,
        "title" => "Work",
        "workspaceRoot" => work
      })

    await_row(@project)
    %{work: work, dir: dir}
  end

  test "an agent launches a thread and works its own queue" do
    {caller, tool} = caller("wait for it")

    {:ok, launched} =
      tool.("hal_c2_thread_launch", %{"title" => "Side quest", "message" => "hello"})

    assert %{"projectId" => @project, "runId" => run_id} = launched
    assert is_binary(run_id)
    launched_id = launched["threadId"]

    assert [%{"status" => "completed"}] = runs(await_statuses(launched_id, ["completed"]))

    assert %{"createdBy" => "agent", "creationSource" => "mcp", "title" => "Side quest"} =
             StreamState.get(current(launched_id), "thread")[launched_id]

    {:ok, _} = tool.("hal_c2_thread_send", %{"message" => "first later", "mode" => "queue"})
    {:ok, _} = tool.("hal_c2_thread_send", %{"message" => "second later", "mode" => "queue"})
    [_, first, second] = runs(await_statuses(caller, ["running", "queued", "queued"]))

    {:ok, %{"items" => items, "nextCursor" => nil}} = tool.("hal_c2_queue_list", %{})
    assert Enum.map(items, & &1["text"]) == ["first later", "second later"]

    {:ok, _} =
      tool.("hal_c2_queue_edit", %{"queuedRunId" => second["id"], "text" => "second, edited"})

    {:ok, _} =
      tool.("hal_c2_queue_reorder", %{
        "queuedRunId" => second["id"],
        "beforeRunId" => first["id"]
      })

    {:ok, _} = tool.("hal_c2_queue_cancel", %{"queuedRunId" => first["id"]})

    {:ok, %{"items" => items}} = tool.("hal_c2_queue_list", %{})
    assert [%{"queuedRunId" => id, "text" => "second, edited"}] = items
    assert id == second["id"]

    assert {:ok, %{"text" => "second, edited", "truncated" => false}} =
             tool.("hal_c2_queue_read", %{"queuedRunId" => id})

    assert {:error, text} = tool.("hal_c2_queue_cancel", %{"queuedRunId" => first["id"]})
    assert text =~ "invalid_request"
  end

  test "an agent's send joins the running turn, or says it waits when the turn refuses it",
       %{dir: dir} do
    reject = keep_turns(dir)
    {caller, tool} = caller("wait for it")
    [%{"id" => running}] = runs(current(caller))

    assert {:ok, %{"delivery" => "steer_active", "runId" => ^running, "status" => "running"}} =
             tool.("hal_c2_thread_send", %{"message" => "also this"})

    File.write!(reject, "")

    assert {:ok, %{"delivery" => "queue_after_active", "runId" => waiting, "status" => "queued"}} =
             tool.("hal_c2_thread_send", %{"message" => "and that"})

    assert [%{"id" => ^running}, %{"id" => ^waiting}] =
             runs(await_statuses(caller, ["running", "queued"]))

    # A steer asked for by name is not turned into a wait.
    assert {:error, _} =
             tool.("hal_c2_thread_send", %{"message" => "now", "mode" => "steer"})

    await_statuses(caller, ["running", "queued"])
  end

  # The turn the send was meant for ends just before the thread takes the message.
  test "an agent's send whose turn ended meanwhile says it started one", %{dir: dir} do
    keep_turns(dir)
    {caller, tool} = caller("wait for it")
    [%{"id" => ended}] = runs(current(caller))
    HalC2.Test.Env.put_app(:streams_hook, {__MODULE__, :end_turn_first, [self(), caller]})

    assert {:ok, %{"delivery" => "start_immediately", "runId" => started}} =
             tool.("hal_c2_thread_send", %{"message" => "also this"})

    assert_received :turn_ended

    assert [%{"id" => ^ended}, %{"id" => ^started}] =
             runs(await_statuses(caller, ["completed", "completed"]))
  end

  # A `:streams_hook`: ends the turn of `thread_id` once, as a send to it is dispatched.
  def end_turn_first(test, thread_id, :ensured, thread_id) do
    {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)

    if List.keymember?(stack, Orchestration, 0) do
      Application.delete_env(:hal_c2, :streams_hook)
      # In a process of its own: this one is in the middle of the send.
      Task.await(Task.async(fn -> finish(thread_id, ["completed"]) end), :infinity)
      send(test, :turn_ended)
    end
  end

  def end_turn_first(_test, _thread_id, _stage, _stream_id), do: :ok

  # What a finished subagent is sent is new work, whose end its caller waits for: also
  # when the user is at work there and their turn does not take the message.
  test "an agent's send that waits behind the user's turn in its subagent wakes it when done",
       %{dir: dir} do
    reject = keep_turns(dir)
    {caller, tool} = caller("wait for it")
    task = %{"task" => "hello", "mode" => "async", "clientRequestId" => "job"}
    {:ok, %{"taskId" => first, "childThreadId" => child}} = tool.("delegate_task", task)
    await_statuses(child, ["completed"])
    await_results(caller, 1)
    await_row(child)

    send_turn(child, "wait for the user")
    await_statuses(child, ["completed", "running"])

    send = fn key, text ->
      args = %{"threadId" => child, "message" => text, "clientRequestId" => key}
      {:ok, sent} = tool.("hal_c2_thread_send", args)
      sent
    end

    # The user's turn took it: what comes of it is that turn's.
    for _ <- 1..2 do
      sent = send.("joined", "also this")
      assert sent["delivery"] == "steer_active"
      refute is_map_key(sent, "taskId")
    end

    File.write!(reject, "")
    assert %{"delivery" => "queue_after_active", "taskId" => task_id} = send.("waits", "and that")
    assert is_binary(task_id) and task_id != first
    assert %{"status" => "running"} = subagent(caller, task_id)
    # A send made again is the same message, and so the same task.
    assert %{"delivery" => "queue_after_active", "taskId" => ^task_id} =
             send.("waits", "and that")

    await_statuses(child, ["completed", "running", "queued"])
    File.rm!(reject)
    finish(child, ["completed", "completed", "completed"])
    await_results(caller, 2)
    assert %{"status" => "completed"} = subagent(caller, task_id)
    assert length(StreamState.list(current(caller), "subagent")) == 2
  end

  test "an agent's fresh send waits for the running turn and never steers it" do
    {caller, tool} = caller("wait for it")
    steer = %{"message" => "over", "freshSession" => true, "mode" => "steer"}

    assert {:error, text} = tool.("hal_c2_thread_send", steer)
    assert text =~ "invalid_request"
    assert text =~ "A fresh session starts with a turn of its own"
    assert [%{"status" => "running"}] = runs(current(caller))

    {:ok, _} = tool.("hal_c2_thread_send", %{"message" => "over", "freshSession" => true})
    {:ok, _} = tool.("hal_c2_thread_send", %{"message" => "later", "mode" => "queue"})
    state = await_statuses(caller, ["running", "queued", "queued"])

    assert [false, true, false] =
             for(run <- runs(state), do: message(state, run)["freshSession"] == true)
  end

  # hal-c2/hal-c2#4457: a stateless client's bare notifications got HTTP 400, which
  # Antigravity's MCP client treats as a fatal load failure and aborts the turn.
  test "a stateless notification without request _meta is accepted, not refused" do
    {thread_id, _tool} = caller("wait for it")
    %{authorization: auth} = HalC2.Mcp.server(thread_id, "codex")
    headers = %{"mcp-protocol-version" => "2026-07-28"}

    for body <- [
          %{"jsonrpc" => "2.0", "method" => "notifications/roots/list_changed"},
          %{"jsonrpc" => "2.0", "method" => "notifications/cancelled"},
          %{
            "jsonrpc" => "2.0",
            "method" => "notifications/cancelled",
            "params" => %{"requestId" => 1}
          }
        ] do
      assert {202, _, nil} = HalC2.Mcp.handle_request(auth, headers, JSON.encode!(body))
    end

    # A stateless request still has to carry what every request must.
    bare = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"}
    assert {400, _, _} = HalC2.Mcp.handle_request(auth, headers, JSON.encode!(bare))
  end

  test "clients are told that a message can start a fresh session" do
    assert %{"threadFreshSessions" => true} = HalC2.Environment.descriptor()["capabilities"]
  end

  # Reading a credential never rotates it; preparing a session does, and a
  # revoked credential's sessions go with it. A mid-session access flip must
  # not strand the token a live session still carries.
  test "a flipped access setting rotates at preparation, never on a read" do
    start_supervised!(HalC2.Settings)
    {thread_id, _tool} = caller("wait for it")
    %{authorization: auth} = HalC2.Mcp.server(thread_id, "codex")
    assert HalC2.Mcp.prepared?(thread_id, "codex")
    assert HalC2.Mcp.current(thread_id, "codex").authorization == auth

    initialize =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "initialize",
        "params" => %{"protocolVersion" => "2025-06-18"}
      })

    {200, %{"mcp-session-id" => session_id}, _} = HalC2.Mcp.handle_request(auth, %{}, initialize)
    assert HalC2.Mcp.session?(session_id)

    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        Map.put(settings, "projectSettingsOverrides", %{
          @project => %{"enableAgentBrowserAccess" => false}
        }),
        version
      )

    # Reads keep the live credential and its session.
    assert HalC2.Mcp.server(thread_id, "codex").authorization == auth
    assert HalC2.Mcp.current(thread_id, "codex").authorization == auth
    assert HalC2.Mcp.session?(session_id)
    refute HalC2.Mcp.prepared?(thread_id, "codex")

    # Preparation rotates: the old token and its sessions are gone.
    assert HalC2.Mcp.for_agent(thread_id, "codex") == nil
    assert {401, _} = HalC2.Mcp.handle(auth, initialize)
    refute HalC2.Mcp.session?(session_id)
    assert HalC2.Mcp.current(thread_id, "codex") == nil
    assert HalC2.Mcp.prepared?(thread_id, "codex")
  end

  # A new thread's first turn can prepare its session before the sidebar lists the
  # thread. It read the environment's settings then, so its agent got the tools its
  # project withholds, and the next turn, reading the project's, relaunched the session
  # and ended its background work.
  test "a thread's first turn follows its project's access settings" do
    start_supervised!(HalC2.Settings)
    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        Map.put(settings, "projectSettingsOverrides", %{
          @project => %{"enableAgentBrowserAccess" => false}
        }),
        version
      )

    # The sidebar is held, so the thread has no row yet.
    shell = Process.whereis(HalC2.Shell)
    :sys.suspend(shell)
    thread_id = launch("hello")
    assert HalC2.Shell.row(node(), thread_id) == nil

    assert HalC2.Mcp.agent_access(thread_id) == MapSet.new()
    assert HalC2.Mcp.for_agent(thread_id, "codex") == nil
    :sys.resume(shell)
  end

  # A plugin's thread launched with `tools: :plugin` (an unsandboxed code review) gets
  # a server of its plugin's agent tools alone, whatever the access settings say, and
  # nothing of HAL-C2's orchestration: not listed, not callable, not described.
  test "a thread kept to its plugin's tools reaches none of HAL-C2's", %{dir: dir} do
    log = Path.join(dir, "codex.log")
    System.put_env("FAKE_CODEX_LOG", log)
    on_exit(fn -> System.delete_env("FAKE_CODEX_LOG") end)
    start_supervised!(HalC2.Settings)
    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        Map.put(settings, "projectSettingsOverrides", %{
          @project => %{"enableAgentBrowserAccess" => false}
        }),
        version
      )

    mark = %{"id" => "code-review", "kind" => "review", "tools" => "plugin"}
    thread_id = launch("hello", %{}, plugin: mark)
    await_statuses(thread_id, ["completed"])

    assert HalC2.Mcp.kept_to(thread_id) == "code-review"
    assert HalC2.Mcp.agent_access(thread_id) == MapSet.new()
    assert %{report: true, authorization: auth} = server = HalC2.Mcp.for_agent(thread_id, "codex")
    refute HalC2.Mcp.workers_only?(server)
    assert HalC2.Mcp.current(thread_id, "codex") == server
    assert HalC2.Mcp.prepared?(thread_id, "codex")
    # Preparing again keeps the token.
    assert HalC2.Mcp.for_agent(thread_id, "codex") == server

    # Codex got that server, and no word of orchestration with its turn.
    requests = for line <- File.stream!(log), do: JSON.decode!(line)
    assert Enum.any?(requests, &(JSON.encode!(&1) =~ auth))

    assert [turn | _] = for(%{"method" => "turn/start", "params" => p} <- requests, do: p)
    refute JSON.encode!(turn) =~ "hal_c2_orchestration_"

    rpc = fn method, params ->
      body = %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}
      {200, %{"result" => result}} = HalC2.Mcp.handle(auth, JSON.encode!(body))
      result
    end

    # No plugin runs here, so the list is empty rather than HAL-C2's.
    assert %{"tools" => []} = rpc.("tools/list", %{})

    for name <- ~w(hal_c2_thread_list delegate_task preview_snapshot) do
      assert %{"isError" => true, "content" => [%{"text" => text}]} =
               rpc.("tools/call", %{"name" => name, "arguments" => %{}})

      assert text =~ "capability_denied"
    end

    assert %{"instructions" => instructions} =
             rpc.("initialize", %{"protocolVersion" => "2025-06-18"})

    assert instructions =~ "only the tools of the HAL-C2 plugin"
    refute instructions =~ "delegate_task"
  end

  # Claude takes the kept server as the sandbox broker's: allowed without a prompt, and
  # no orchestration instructions in its system prompt.
  test "a Claude run on a server kept to its plugin's tools is told nothing of orchestration" do
    server = %{url: "http://127.0.0.1:1/mcp", authorization: "Bearer t"}
    kept = HalC2.Claude.Protocol.cli_args(mcp: Map.put(server, :report, true))
    ordinary = HalC2.Claude.Protocol.cli_args(mcp: server)

    assert ["--allowedTools", "mcp__hal-c2"] -- kept == []
    assert Enum.any?(ordinary, &(&1 =~ "delegate_task"))
    refute Enum.any?(kept, &(&1 =~ "delegate_task"))
  end

  # A code review launched before launches carried the `"tools"` mark is kept to its
  # plugin's tools like one launched since: preparing gives it the kept server, and a
  # broad credential an earlier MC gave its program is narrowed as it is restored, so
  # the reattached agent keeps its report tool and reaches nothing of HAL-C2's.
  test "a review launched before the tools mark is kept to its plugin's tools" do
    start_supervised!(HalC2.Settings)
    thread_id = launch("hello", %{}, plugin: %{"id" => "code-review", "kind" => "review"})
    await_statuses(thread_id, ["completed"])

    assert HalC2.Mcp.kept_to(thread_id) == "code-review"
    assert %{report: true, authorization: auth} = HalC2.Mcp.for_agent(thread_id, "codex")
    assert denied?(auth, "hal_c2_thread_list")

    # An earlier MC's credential for it: every capability, and no plugin named.
    [{_, caller, _}] = HalC2.Mcp.credentials(thread_id)
    HalC2.Mcp.revoke(thread_id)

    broad =
      caller |> Map.delete(:plugin) |> Map.put(:capabilities, MapSet.new(~w(preview device)))

    :ok = HalC2.Mcp.restore([{"old", broad, 0}])

    assert denied?("Bearer old", "hal_c2_thread_list")
    assert HalC2.Mcp.capabilities(thread_id, "codex") == MapSet.new()
    assert HalC2.Mcp.prepared?(thread_id, "codex")
    assert %{report: true, authorization: "Bearer old"} = HalC2.Mcp.for_agent(thread_id, "codex")

    # One still in the table over a release upgrade takes the same scope at its first call.
    HalC2.Mcp.revoke(thread_id)
    :ets.insert(HalC2.Mcp.Credentials, {"kept-over", broad, System.monotonic_time(:millisecond)})

    assert denied?("Bearer kept-over", "hal_c2_thread_list")
    assert [{"kept-over", %{plugin: "code-review"}, _}] = HalC2.Mcp.credentials(thread_id)
  end

  # A restored credential whose thread cannot be read is neither honoured nor taken as
  # unkept: it is refused, stays unscoped, and takes the thread's scope at the first
  # request that can read it.
  test "an earlier MC's credential is refused while its thread cannot be read" do
    start_supervised!(HalC2.Settings)
    thread_id = launch("hello", %{}, plugin: %{"id" => "code-review", "kind" => "review"})
    await_statuses(thread_id, ["completed"])
    [{_, caller, _}] = HalC2.Mcp.credentials(thread_id)
    HalC2.Mcp.revoke(thread_id)

    broad =
      caller |> Map.put(:plugin, nil) |> Map.put(:capabilities, MapSet.new(~w(preview device)))

    stop_supervised!(HalC2.Streams)
    :ok = HalC2.Mcp.restore([{"old", broad, 0}])

    assert {503, _} = HalC2.Mcp.handle("Bearer old", JSON.encode!(project_list()))
    assert [{"old", unscoped, _}] = HalC2.Mcp.credentials(thread_id)
    refute Map.has_key?(unscoped, :plugin)

    start_supervised!(HalC2.Streams)
    assert denied?("Bearer old", "hal_c2_project_list")
    assert [{"old", %{plugin: "code-review"}, _}] = HalC2.Mcp.credentials(thread_id)
  end

  # Preparing a session while its thread cannot be read gives it no server and mints
  # nothing; a credential asked for then names no plugin, so it is refused until the
  # thread can be read and then takes its scope. A live session is kept meanwhile.
  test "a session prepared while its thread cannot be read gets no server" do
    start_supervised!(HalC2.Settings)
    thread_id = launch("hello", %{}, plugin: %{"id" => "code-review", "kind" => "review"})
    await_statuses(thread_id, ["completed"])
    assert %{report: true} = HalC2.Mcp.for_agent(thread_id, "codex")
    HalC2.Mcp.revoke(thread_id)

    stop_supervised!(HalC2.Streams)
    assert HalC2.Mcp.for_agent(thread_id, "claudeAgent") == nil
    assert HalC2.Mcp.credentials(thread_id) == []

    %{authorization: auth} = HalC2.Mcp.server(thread_id, "codex")
    assert HalC2.Mcp.prepared?(thread_id, "codex")
    assert {503, _} = HalC2.Mcp.handle(auth, JSON.encode!(project_list()))

    start_supervised!(HalC2.Streams)
    assert denied?(auth, "hal_c2_project_list")
    assert [{_, %{plugin: "code-review"}, _}] = HalC2.Mcp.credentials(thread_id)
  end

  # Streams whose stream supervisor is gone have a registry but no stream that can
  # start: the thread reads as unreadable, never as a crash in preparing a session.
  test "a thread whose stream cannot start is read as unreadable" do
    start_supervised!(HalC2.Settings)
    thread_id = launch("hello", %{}, plugin: %{"id" => "code-review", "kind" => "review"})
    await_statuses(thread_id, ["completed"])
    HalC2.Mcp.revoke(thread_id)

    :ok = Supervisor.terminate_child(HalC2.Streams, HalC2.Streams.Supervisor)
    assert HalC2.Mcp.for_agent(thread_id, "codex") == nil
    %{authorization: auth} = HalC2.Mcp.server(thread_id, "codex")
    assert {503, _} = HalC2.Mcp.handle(auth, JSON.encode!(project_list()))

    {:ok, _} = Supervisor.restart_child(HalC2.Streams, HalC2.Streams.Supervisor)
    assert denied?(auth, "hal_c2_project_list")
  end

  # A review's session that got no server while its thread could not be read cannot
  # report, so once the thread can be read it is not prepared and relaunches for its
  # plugin's server. Any other session without a credential keeps running.
  test "a review session that got no server relaunches for one once its thread can be read" do
    start_supervised!(HalC2.Settings)
    review = launch("hello", %{}, plugin: %{"id" => "code-review", "kind" => "review"})
    await_statuses(review, ["completed"])
    other = launch("hello")
    await_statuses(other, ["completed"])
    HalC2.Mcp.revoke(review)
    HalC2.Mcp.revoke(other)

    stop_supervised!(HalC2.Streams)
    assert HalC2.Mcp.for_agent(review, "codex") == nil
    assert HalC2.Mcp.prepared?(review, "codex")

    start_supervised!(HalC2.Streams)
    refute HalC2.Mcp.prepared?(review, "codex")
    assert %{report: true} = HalC2.Mcp.for_agent(review, "codex")
    assert HalC2.Mcp.prepared?(review, "codex")
    assert HalC2.Mcp.prepared?(other, "codex")
  end

  defp project_list,
    do: %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => "hal_c2_project_list", "arguments" => %{}}
    }

  # An ordinary plugin thread is not kept: only a code review's old mark is read so.
  test "another plugin's thread without the tools mark keeps HAL-C2's tools" do
    start_supervised!(HalC2.Settings)
    thread_id = launch("hello", %{}, plugin: %{"id" => "issue-tracker", "kind" => "implement"})
    await_statuses(thread_id, ["completed"])

    assert HalC2.Mcp.kept_to(thread_id) == nil
    assert %{authorization: auth} = server = HalC2.Mcp.for_agent(thread_id, "codex")
    refute Map.has_key?(server, :report)
    refute denied?(auth, "hal_c2_project_list")
  end

  defp denied?(auth, name) do
    body = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => name, "arguments" => %{}}
    }

    {200, %{"result" => result}} = HalC2.Mcp.handle(auth, JSON.encode!(body))
    JSON.encode!(result) =~ "capability_denied"
  end

  # New code loaded over a running server (a release upgrade) migrates it through
  # code_change, never init. A server started before MCP sessions were kept
  # has no sessions table; its initialize raised, the endpoint answered 500,
  # and no provider's MCP client could connect — so no agent tool, such as
  # code_review_report, was ever offered. The handshake must not depend on
  # the table, and the migration must make it.
  test "initialize survives code loaded over a server without a sessions table" do
    {thread_id, _tool} = caller("wait for it")
    %{authorization: auth} = HalC2.Mcp.server(thread_id, "codex")

    initialize =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "initialize",
        "params" => %{"protocolVersion" => "2025-06-18"}
      })

    :ets.delete(HalC2.Mcp.Sessions)
    assert {200, %{"mcp-session-id" => _}, _} = HalC2.Mcp.handle_request(auth, %{}, initialize)

    pid = Process.whereis(HalC2.Mcp)
    :sys.suspend(pid)
    :ok = :sys.change_code(pid, HalC2.Mcp, nil, :hot)
    :sys.resume(pid)

    {200, %{"mcp-session-id" => session_id}, _} = HalC2.Mcp.handle_request(auth, %{}, initialize)
    assert HalC2.Mcp.session?(session_id)
    assert {200, _} = HalC2.Mcp.handle(auth, initialize)
  end

  # Upstream #35810: a browser page could send a request or a preflight to /mcp and read
  # the sign-in challenge or CORS grant it got back. Agents' MCP clients send no Origin.
  test "a request to /mcp with an Origin is refused before its credential or CORS" do
    %{authorization: auth} = HalC2.Mcp.outside(nil, "full-access")

    send = fn method, headers ->
      method
      |> Plug.Test.conn("/mcp", if(method == :post, do: ping_body()))
      |> then(&Enum.reduce(headers, &1, fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end))
      |> HalC2.Web.Entry.call([])
    end

    for method <- [:post, :options, :get, :delete],
        headers <- [[], [{"authorization", auth}]] do
      conn = send.(method, [{"origin", "https://page.example"} | headers])
      assert conn.status == 403, "#{method} #{inspect(headers)}"
      assert Plug.Conn.get_resp_header(conn, "www-authenticate") == []

      refute Enum.any?(conn.resp_headers, fn {k, _} ->
               String.starts_with?(k, "access-control")
             end)
    end

    assert send.(:post, [{"authorization", auth}, {"content-type", "application/json"}]).status ==
             200

    assert send.(:post, [{"content-type", "application/json"}]).status == 401
  end

  # Upstream #34532: idle time read on the wall clock let a clock stepped back keep an
  # idle credential alive. The last use is a monotonic reading, which no step moves.
  test "a credential's idle time is read on the monotonic clock" do
    before = System.monotonic_time(:millisecond)
    %{authorization: "Bearer " <> token = auth} = HalC2.Mcp.outside(nil, "full-access")
    [{_, _, used}] = :ets.lookup(HalC2.Mcp.Credentials, token)
    assert used in before..System.monotonic_time(:millisecond)

    initialize =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "initialize",
        "params" => %{"protocolVersion" => "2025-06-18"}
      })

    {200, %{"mcp-session-id" => session_id}, _} = HalC2.Mcp.handle_request(auth, %{}, initialize)
    [{_, _, used}] = :ets.lookup(HalC2.Mcp.Credentials, token)

    day = 24 * 60 * 60 * 1_000
    assert :ets.update_element(HalC2.Mcp.Credentials, token, {3, used - day - 60_000})
    assert HalC2.Mcp.session?(session_id)
    assert {401, %{"error" => "invalid_mcp_credential"}} = HalC2.Mcp.handle(auth, ping_body())
    refute HalC2.Mcp.session?(session_id)
    assert {401, _} = HalC2.Mcp.handle(auth, ping_body())
  end

  # hal-c2/hal-c2#3152 (upstream #19491): the lapse deleted the credential, and Codex keeps
  # its session, so the next turn's agent still held a token nothing honoured.
  test "a lapsed credential answers again while its thread's next turn runs" do
    start_supervised!(HalC2.Settings)
    {thread_id, _tool} = caller("wait for it")
    auth = HalC2.Mcp.current(thread_id, "codex").authorization
    finish(thread_id, ["completed"])
    lapse(auth)

    send_turn(thread_id, "wait for it")
    await_statuses(thread_id, ["completed", "running"])
    # Codex keeps the session, and with it the token that session was given.
    assert HalC2.Mcp.prepared?(thread_id, "codex")
    assert {200, _} = HalC2.Mcp.handle(auth, ping_body())
    assert HalC2.Mcp.current(thread_id, "codex").authorization == auth

    # Its idle day starts over: it still answers once the turn is over.
    finish(thread_id, ["completed", "completed"])
    assert {200, _} = HalC2.Mcp.handle(auth, ping_body())
  end

  test "a revoked credential stays refused in its thread's next turn, lapsed or not" do
    start_supervised!(HalC2.Settings)

    for lapsed <- [true, false] do
      {thread_id, _tool} = caller("wait for it")
      auth = HalC2.Mcp.current(thread_id, "codex").authorization
      finish(thread_id, ["completed"])
      if lapsed, do: lapse(auth)
      :ok = HalC2.Mcp.revoke(thread_id)

      send_turn(thread_id, "wait for it")
      await_statuses(thread_id, ["completed", "running"])
      assert {401, _} = HalC2.Mcp.handle(auth, ping_body())
    end
  end

  test "a lapsed credential is not brought back by another thread's turn" do
    start_supervised!(HalC2.Settings)
    {idle, _tool} = caller("wait for it")
    auth = HalC2.Mcp.current(idle, "codex").authorization
    finish(idle, ["completed"])
    lapse(auth)

    {_running, _tool} = caller("wait for it")
    assert {401, _} = HalC2.Mcp.handle(auth, ping_body())
  end

  # What the user turned off while it had lapsed would have rotated it, had it lived.
  test "a lapsed credential whose access changed since stays refused" do
    start_supervised!(HalC2.Settings)
    {thread_id, _tool} = caller("wait for it")
    auth = HalC2.Mcp.current(thread_id, "codex").authorization
    finish(thread_id, ["completed"])
    lapse(auth)

    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "enableAgentDeviceAccess", true), version)
    refute HalC2.Mcp.prepared?(thread_id, "codex")

    send_turn(thread_id, "wait for it")
    await_statuses(thread_id, ["completed", "running"])
    assert {401, _} = HalC2.Mcp.handle(auth, ping_body())
    # The session was opened again, with a credential that carries the change.
    assert %{authorization: new} = HalC2.Mcp.current(thread_id, "codex")
    assert new != auth
    assert {200, _} = HalC2.Mcp.handle(new, ping_body())
  end

  # The session was kept for the turn before the change, so nothing has replaced its token.
  test "a lapsed credential stays refused while its access differs from the user's" do
    start_supervised!(HalC2.Settings)
    {thread_id, _tool} = caller("wait for it")
    auth = HalC2.Mcp.current(thread_id, "codex").authorization
    finish(thread_id, ["completed"])
    lapse(auth)
    send_turn(thread_id, "wait for it")
    await_statuses(thread_id, ["completed", "running"])

    {settings, version} = HalC2.Settings.get()

    {:ok, version} =
      HalC2.Settings.put(Map.put(settings, "enableAgentDeviceAccess", true), version)

    assert {401, _} = HalC2.Mcp.handle(auth, ping_body())
    assert HalC2.Mcp.current(thread_id, "codex").authorization == auth

    {:ok, _} = HalC2.Settings.put(Map.put(settings, "enableAgentDeviceAccess", false), version)
    assert {200, _} = HalC2.Mcp.handle(auth, ping_body())
  end

  test "a session prepared after a lapse gets a new credential" do
    start_supervised!(HalC2.Settings)
    {thread_id, _tool} = caller("wait for it")
    auth = HalC2.Mcp.current(thread_id, "codex").authorization
    finish(thread_id, ["completed"])
    lapse(auth)

    assert %{authorization: new} = HalC2.Mcp.for_agent(thread_id, "codex")
    assert new != auth
    assert {200, _} = HalC2.Mcp.handle(new, ping_body())
    assert {401, _} = HalC2.Mcp.handle(auth, ping_body())
  end

  # hal-c2/hal-c2#2729: text that was not UTF-8 in an answer failed the request as
  # an empty HTTP 500, and every call reading it with it.
  test "an answer holding text that is not UTF-8 is repaired, not failed" do
    {_thread_id, tool} = caller("wait for it")
    status = {HalC2.Codex.Provider, :status}
    kept = :persistent_term.get(status, %{})
    on_exit(fn -> HalC2.PersistentTerm.put(status, kept) end)

    HalC2.PersistentTerm.put(
      status,
      Map.put(kept, "codex", %{"installed" => true, "message" => <<"Codex said ", 0xE2, 0x04>>})
    )

    assert {:ok, %{"providers" => providers}} = tool.("orchestrator_capabilities", %{})

    assert %{"constraints" => constraints} =
             Enum.find(providers, &(&1["providerInstanceId"] == "codex"))

    assert "Codex said \uFFFD\u0004" in constraints
  end

  test "a request that raises is answered on its id with a request id to report" do
    {thread_id, _tool} = caller("wait for it")
    %{authorization: auth} = HalC2.Mcp.server(thread_id, "codex")

    call = %{"jsonrpc" => "2.0", "id" => 7, "method" => "tools/call", "params" => %{}}

    assert {200, %{"id" => 7, "result" => %{"isError" => true, "content" => [%{"text" => text}]}}} =
             HalC2.Mcp.handle(auth, JSON.encode!(call))

    assert %{"code" => "internal_error", "requestId" => request_id, "message" => message} =
             JSON.decode!(text)

    assert message =~ request_id

    listed = %{"jsonrpc" => "2.0", "id" => 8, "method" => "tools/list", "params" => %{}}

    assert {200, %{"result" => %{"tools" => [_ | _]}}} =
             HalC2.Mcp.handle(auth, JSON.encode!(listed))
  end

  test "a method other than a tool call that raises is a JSON-RPC error with a request id" do
    {thread_id, _tool} = caller("wait for it")
    %{authorization: auth} = HalC2.Mcp.server(thread_id, "codex")

    # `params` that are not an object make the handshake read fail.
    initialize = %{"jsonrpc" => "2.0", "id" => 9, "method" => "initialize", "params" => "x"}

    assert {200,
            %{
              "id" => 9,
              "error" => %{
                "code" => -32603,
                "message" => message,
                "data" => %{"requestId" => request_id}
              }
            }} = HalC2.Mcp.handle(auth, JSON.encode!(initialize))

    assert message =~ request_id
  end

  # hal-c2/hal-c2#2105: the credentials lived and died with the server.
  test "credentials and sessions outlive a crash of the server, and a revocation in the gap holds" do
    initialize =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "initialize",
        "params" => %{"protocolVersion" => "2025-06-18"}
      })

    %{authorization: kept} = HalC2.Mcp.server("t-kept", "codex")
    %{authorization: revoked} = HalC2.Mcp.server("t-revoked", "codex")
    {200, %{"mcp-session-id" => session}, _} = HalC2.Mcp.handle_request(kept, %{}, initialize)

    :ok = Supervisor.terminate_child(HalC2.Mcp.Supervisor, HalC2.Mcp)
    assert [_] = HalC2.Mcp.credentials("t-kept")
    :ok = HalC2.Mcp.revoke("t-revoked")
    {:ok, _} = Supervisor.restart_child(HalC2.Mcp.Supervisor, HalC2.Mcp)

    assert HalC2.Mcp.session?(session)
    assert {200, %{"mcp-session-id" => _}, _} = HalC2.Mcp.handle_request(kept, %{}, initialize)
    assert {401, _, _} = HalC2.Mcp.handle_request(revoked, %{}, initialize)
    assert HalC2.Mcp.credentials("t-revoked") == []
  end

  test "an agent answers a pending question through MCP" do
    {caller, tool} = caller("ask me")
    request = await_request(caller)

    assert {:ok, %{"requestIds" => [id]}} = tool.("hal_c2_pending_request_list", %{})
    assert id == request["id"]

    assert {:ok, %{"questions" => [%{"id" => "color", "question" => "Which color?"}]}} =
             tool.("hal_c2_pending_request_read", %{"requestId" => id})

    assert {:ok, %{"sequence" => _}} =
             tool.("hal_c2_pending_request_respond", %{
               "requestId" => id,
               "answers" => %{"color" => "Red"}
             })

    state = await_statuses(caller, ["completed"])

    assert [%{"status" => "resolved", "answers" => %{"color" => "Red"}}] =
             StreamState.list(state, "runtime-request")

    assert {:ok, %{"requestIds" => []}} = tool.("hal_c2_pending_request_list", %{})
  end

  test "an agent answering an approval that is over is told how it ended" do
    {caller, tool} = caller("approve the command")
    %{"id" => id, "kind" => "command"} = await_request(caller)

    assert {:ok, _} =
             Orchestration.dispatch(%{
               "type" => "runtime-request.respond",
               "threadId" => caller,
               "requestId" => id,
               "decision" => "accept"
             })

    assert {:error, text} =
             tool.("hal_c2_pending_request_respond", %{
               "requestId" => id,
               "decision" => "decline"
             })

    assert text =~ "The approval request was already decided."
  end

  test "an agent answering an approval cancelled with its turn is told so" do
    {asking, _} = caller("approve the command")
    %{"id" => id} = await_request(asking)
    {_other, tool} = caller("wait for it")

    assert {:ok, _} =
             Orchestration.dispatch(%{
               "type" => "run.interrupt",
               "threadId" => asking,
               "holdQueue" => false
             })

    await_statuses(asking, ["interrupted"])

    assert {:error, text} =
             tool.("hal_c2_pending_request_respond", %{
               "threadId" => asking,
               "requestId" => id,
               "decision" => "accept"
             })

    assert text =~ "The approval request is no longer pending (cancelled)."
  end

  # Upstream #30976: the schema an agent reads, the arguments the tool takes and the
  # number its description names are one maximum.
  test "every size an answer is capped at is named to the agent, and never refused" do
    tools = Map.new(HalC2.Mcp.Tools.list(), &{&1["name"], &1})

    for {name, sizes} <- HalC2.Mcp.Tools.sizes(), {key, maximum} <- sizes do
      tool = tools[name]
      field = tool["inputSchema"]["properties"][key]
      refute inspect(field) =~ "maximum", "#{name} refuses a large #{key}"
      digits = maximum |> Integer.to_string() |> String.replace(~r/000$/, ",000")
      assert tool["description"] <> (field["description"] || "") =~ "up to #{digits}", name

      assert HalC2.Mcp.Tools.arguments(name, %{key => maximum + 1}) == {:ok, %{key => maximum}}
      assert HalC2.Mcp.Tools.arguments(name, %{key => 1}) == {:ok, %{key => 1}}
      assert HalC2.Mcp.Tools.arguments(name, %{key => nil}) == {:ok, %{key => nil}}

      for bad <- [0, -1, 2.5, "20"] do
        assert {:error, message} = HalC2.Mcp.Tools.arguments(name, %{key => bad})
        assert message =~ "#{key} must be a whole number of at least 1"
      end
    end

    # A list tool that gains a maximum belongs in the table, not in its schema.
    for {name, tool} <- tools, limit = tool["inputSchema"]["properties"]["limit"] do
      refute inspect(limit) =~ "maximum", "#{name} refuses a large limit"
    end
  end

  test "a limit that is not a whole number of at least 1 is refused by every list" do
    {_thread_id, tool} = caller("wait for it")

    for bad <- [0, -3, 2.5, "20"], name <- ~w(hal_c2_project_list hal_c2_queue_list) do
      assert {:error, text} = tool.(name, %{"limit" => bad})
      assert text =~ "invalid_request"
    end

    assert {:ok, %{"projects" => [_]}} = tool.("hal_c2_project_list", %{"limit" => 101})
  end

  # Upstream #29149: a null `options` is one left out, wherever an agent names a model.
  test "null model options are saved as none by every tool that takes a selection", %{dir: dir} do
    {thread_id, tool} = caller("wait for it")
    selection = %{"instanceId" => "codex", "model" => "gpt-5.5"}
    null = Map.put(selection, "options", nil)
    folder = Path.join(dir, "second")
    File.mkdir_p!(folder)

    {:ok, %{"id" => project}} =
      tool.("hal_c2_project_create", %{"workspaceRoot" => folder, "defaultModelSelection" => null})

    saved = fn id -> StreamState.get(current(id), "project")[id]["defaultModelSelection"] end
    assert saved.(project) == selection

    {:ok, _} =
      tool.("hal_c2_project_update", %{"projectId" => @project, "defaultModelSelection" => null})

    assert saved.(@project) == selection

    {:ok, _} =
      tool.("hal_c2_thread_configure", %{"modelSelection" => null})

    {:ok, %{"threadId" => launched}} =
      tool.("hal_c2_thread_launch", %{
        "title" => "Side",
        "message" => "hi",
        "modelSelection" => null
      })

    for id <- [thread_id, launched] do
      chosen = StreamState.get(current(id), "thread")[id]["modelSelection"]
      assert chosen["model"] == "gpt-5.5"
      refute Map.has_key?(chosen, "options")
    end
  end

  test "an agent registers and updates projects, and lists its workspace's branches", %{
    dir: dir,
    work: work
  } do
    {_caller, tool} = caller("wait for it")
    root = Path.join(dir, "other")

    {:ok, project} =
      tool.("hal_c2_project_create", %{
        "title" => "Other",
        "workspaceRoot" => root,
        "createWorkspaceRootIfMissing" => true
      })

    assert %{"title" => "Other", "workspaceRoot" => ^root} = project
    assert File.dir?(root)
    await_row(project["id"])

    assert {:error, text} =
             tool.("hal_c2_project_create", %{"title" => "Again", "workspaceRoot" => work})

    assert text =~ "already registered"

    assert {:ok, %{"title" => "Renamed", "autoPull" => true}} =
             tool.("hal_c2_project_update", %{
               "projectId" => project["id"],
               "title" => "Renamed",
               "autoPull" => true
             })

    organize = &tool.("hal_c2_project_update", Map.put(&1, "projectId", project["id"]))

    assert {:ok, %{"pinnedAt" => at, "archivedAt" => _}} =
             organize.(%{"pinned" => true, "archived" => true})

    # Null is an argument left out.
    assert {:ok, %{"pinnedAt" => ^at, "archivedAt" => _}} =
             organize.(%{"pinned" => nil, "archived" => nil})

    HalC2.Streams.flush_shell(project["id"])

    assert {:ok, %{"project" => %{"pinnedAt" => ^at, "archivedAt" => _}}} =
             tool.("hal_c2_project_read", %{"projectId" => project["id"]})

    # Registering an archived project's folder brings that project back.
    assert {:ok, %{"id" => id, "pinnedAt" => ^at} = back} =
             tool.("hal_c2_project_create", %{"workspaceRoot" => root})

    assert id == project["id"]
    refute Map.has_key?(back, "archivedAt")

    assert {:ok, %{"isRepo" => true, "refs" => refs}} = tool.("hal_c2_worktree_list", %{})
    assert Enum.any?(refs, &(&1["name"] == "main"))

    assert {:ok, %{"attached" => false, "projectWorkspaceRoot" => ^work}} =
             tool.("hal_c2_worktree_status", %{})
  end

  # Upstream #29645: storage cleanup removes the folder and the thread still names it.
  test "branches are the project's once the thread's worktree is gone, not while it is unreadable",
       %{dir: dir} do
    {thread_id, tool} = caller("wait for it")
    folder = Path.join(dir, "worktree")
    set = %{"worktreePath" => folder}
    {:ok, _} = HalC2.Streams.commit(thread_id, :thread, [{"thread", thread_id, %{"s" => set}}])

    # The tools read the sidebar row, which is put a moment after the commit.
    assert_receive {:hal_c2_shell, {:rows, _, [{^thread_id, {_, %{"worktreePath" => ^folder}}}]}},
                   HalC2.Test.Wait.ms()

    assert {:ok, %{"isRepo" => true, "refs" => [_ | _]}} = tool.("hal_c2_worktree_list", %{})

    File.mkdir_p!(folder)
    on_exit(fn -> File.chmod(folder, 0o755) end)
    File.chmod!(folder, 0o000)
    assert {:error, text} = tool.("hal_c2_worktree_list", %{})
    assert text =~ "Could not look at the thread's worktree folder: permission denied."
  end

  describe "an agent's worktree cleanup" do
    setup do
      Application.put_env(:hal_c2, :storage_cleanup_first_ms, nil)
      on_exit(fn -> Application.delete_env(:hal_c2, :storage_cleanup_first_ms) end)
      start_supervised!(HalC2.Settings)
      start_supervised!({Registry, keys: :unique, name: HalC2.Vcs.Registry}, id: :vcs_registry)
      start_supervised!(HalC2.WorkspaceLease)
      :ok
    end

    # Worktrees of deleted threads, which the rule for them removes.
    defp left_worktrees(work, ids) do
      for id <- ids do
        {:ok, %{"worktree" => %{"path" => path}}} =
          HalC2.Vcs.create_worktree(%{
            "cwd" => work,
            "refName" => "main",
            "newRefName" => "hal-c2/#{id}"
          })

        thread = %{
          "id" => id,
          "projectId" => @project,
          "title" => id,
          "branch" => "hal-c2/#{id}",
          "worktreePath" => path,
          "createdAt" => "2026-01-01T00:00:00.000Z",
          "deletedAt" => "2026-01-02T00:00:00.000Z"
        }

        {:ok, _} = HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => thread}}])
        :ok = HalC2.Streams.flush_shell(id)
        await_row(id)
        path
      end
    end

    defp save(settings) do
      {_, version} = HalC2.Settings.get()
      {:ok, _} = HalC2.Settings.put(settings, version)
    end

    test "is read in pages and then run", %{work: work} do
      {_caller, tool} = caller("wait for it")
      paths = work |> left_worktrees(~w(left-a left-b left-c)) |> Enum.map(&Path.expand/1)
      # Saved before the service starts, which sweeps when the rules change.
      save(%{"storageCleanup" => %{"worktreeOnDelete" => true}})
      start_supervised!(HalC2.StorageCleanup)

      preview = &tool.("hal_c2_worktree_cleanup_preview", &1)

      assert {:ok, %{"entries" => [a, b], "total" => 3, "nextCursor" => 2} = first} =
               preview.(%{"limit" => 2})

      assert first["projectId"] == @project
      assert %{"worktreeOnDelete" => true, "branchOnMerge" => false} = first["rules"]
      refute Map.has_key?(first, "off")

      assert {:ok, %{"entries" => [c], "total" => 3, "nextCursor" => nil}} =
               preview.(%{"limit" => 2, "cursor" => 2})

      assert Enum.map([a, b, c], & &1["path"]) == Enum.sort(paths)
      assert Enum.all?([a, b, c], &(&1["outcome"] == "remove"))
      assert Enum.all?(paths, &File.dir?/1)

      assert {:ok, %{"entries" => entries, "total" => 3, "removed" => 3} = ran} =
               tool.("hal_c2_worktree_cleanup_run", %{})

      assert entries |> Enum.map(& &1["path"]) |> Enum.sort() == Enum.sort(paths)
      assert ran["bytesRecovered"] == entries |> Enum.map(& &1["bytes"]) |> Enum.sum()
      refute Enum.any?(paths, &File.exists?/1)
    end

    test "says a project's cleanup is Off, whatever the machine's rules", %{work: work} do
      {_caller, tool} = caller("wait for it")
      [path] = left_worktrees(work, ["left-off"])

      save(%{
        "storageCleanup" => %{"worktreeOnDelete" => true},
        "projectSettingsOverrides" => %{@project => %{"worktreeCleanup" => %{"mode" => "off"}}}
      })

      start_supervised!(HalC2.StorageCleanup)

      for name <- ~w(hal_c2_worktree_cleanup_preview hal_c2_worktree_cleanup_run) do
        assert {:ok, %{"off" => off}} = tool.(name, %{})
        assert off =~ "Automatic worktree cleanup is Off for this project"
      end

      assert File.dir?(path)
    end

    test "runs only for a full-access thread, and only where cleanup runs", %{work: work} do
      {_caller, narrow} = caller("wait for it", %{"runtimeMode" => "auto-accept-edits"})
      [path] = left_worktrees(work, ["left-narrow"])
      save(%{"storageCleanup" => %{"worktreeOnDelete" => true}})

      {_caller, wide} = caller("wait for it")
      assert {:error, text} = wide.("hal_c2_worktree_cleanup_run", %{})
      assert text =~ "Storage cleanup is not running on this machine"

      start_supervised!(HalC2.StorageCleanup)
      assert {:error, text} = narrow.("hal_c2_worktree_cleanup_run", %{})
      assert text =~ "requires a live full-access/default calling thread"
      assert File.dir?(path)

      assert {:ok, %{"entries" => [%{"outcome" => "remove"}]}} =
               narrow.("hal_c2_worktree_cleanup_preview", %{})
    end
  end

  # hal-c2#3971
  test "an agent adds the folder whose name ends in a space, not the one beside it",
       %{dir: dir} do
    {_caller, tool} = caller("wait for it")
    beside = Path.join(dir, "notes")
    root = beside <> " "
    for folder <- [beside, root], do: File.mkdir_p!(folder)

    assert {:ok, %{"title" => "notes", "workspaceRoot" => ^root}} =
             tool.("hal_c2_project_create", %{"workspaceRoot" => root})

    assert {:ok, %{"workspaceRoot" => ^beside}} =
             tool.("hal_c2_project_create", %{"workspaceRoot" => beside <> "  "})

    # Neither names a folder: nothing is made of the MC's own.
    for folder <- ["", "  ", "notes"] do
      assert {:error, _} =
               tool.("hal_c2_project_create", %{
                 "workspaceRoot" => folder,
                 "createWorkspaceRootIfMissing" => true
               })
    end
  end

  test "a handoff from a checkout another git holds the index of says so", %{work: work} do
    {_caller, tool} = caller("wait for it")
    File.write!(Path.join(work, ".git/index.lock"), "")
    on_exit(fn -> File.rm(Path.join(work, ".git/index.lock")) end)

    assert {:error, text} = tool.("hal_c2_worktree_handoff", %{"branch" => "feature/locked"})
    assert text =~ "index is locked"
    refute text =~ "not a git repository"
  end

  test "a run the user stops after its handoff is still interrupted, its continuation held" do
    {caller, tool} = caller("wait for it")

    assert {:ok, %{"continuation" => %{"status" => "scheduled"}}} =
             tool.("hal_c2_worktree_handoff", %{
               "branch" => "feature/stopped",
               "startFromOrigin" => false,
               "continuationPrompt" => "carry on"
             })

    [run, _] = runs(await_statuses(caller, ["running", "queued"]))

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => caller,
        "runId" => run["id"]
      })

    await_statuses(caller, ["interrupted", "queued"])
  end

  test "an agent renames and pins its thread, and links its pull requests" do
    {caller, tool} = caller("wait for it")

    {:ok, %{"title" => "Renamed"}} =
      tool.("hal_c2_thread_update", %{"action" => "rename", "title" => "Renamed"})

    {:ok, _} = tool.("hal_c2_thread_organize", %{"action" => "pin"})
    assert current(caller) |> StreamState.get("thread") |> get_in([caller, "pinnedAt"])

    url = "https://github.com/acme/app/pull/7"

    assert {:ok, %{"host" => "github.com", "number" => 7, "alreadyLinked" => false}} =
             tool.("link_pull_request", %{"url" => url})

    assert {:ok, %{"alreadyLinked" => true}} = tool.("link_pull_request", %{"url" => url})

    assert {:ok, %{"pullRequests" => [%{"url" => ^url, "source" => "agent"}]}} =
             tool.("list_thread_pull_requests", %{})

    assert {:ok, %{"wasLinked" => true}} =
             tool.("unlink_pull_request", %{
               "repository" => "acme/app",
               "number" => 7,
               "host" => "github.com"
             })

    assert {:ok, %{"pullRequests" => []}} = tool.("list_thread_pull_requests", %{})

    # A tombstoned link is not treated as linked by unlink or link_pull_request (hal-c2#2109).
    {:ok, _} = tool.("link_pull_request", %{"url" => url})

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.pull-request.unlink",
        "commandId" => "cmd:tombstone",
        "threadId" => caller,
        "host" => "github.com",
        "repository" => "acme/app",
        "number" => 7,
        "tombstone" => true
      })

    assert {:ok, %{"pullRequests" => []}} = tool.("list_thread_pull_requests", %{})
    assert {:ok, %{"wasLinked" => false}} = tool.("unlink_pull_request", %{"url" => url})
    assert {:ok, %{"alreadyLinked" => false}} = tool.("link_pull_request", %{"url" => url})

    assert {:ok, %{"pullRequests" => [%{"url" => ^url, "source" => "agent"}]}} =
             tool.("list_thread_pull_requests", %{})

    assert {:ok, %{"alreadyLinked" => true}} = tool.("link_pull_request", %{"url" => url})
  end

  # Upstream #20388: each layer's link keeps the stack as its own last read saw it.
  test "a stack is listed in the order of the longest layer list its links hold" do
    {caller, tool} = caller("wait for it")

    for {number, layers} <- [{3, [1, 3]}, {2, [2, 1]}, {1, [1, 2, 3]}] do
      ref = %{
        "threadId" => caller,
        "host" => "github.com",
        "repository" => "acme/app",
        "number" => number
      }

      {:ok, _} =
        tool.("link_pull_request", %{"url" => "https://github.com/acme/app/pull/#{number}"})

      stack = %{
        "kind" => "native",
        "id" => "9",
        "layers" => for(n <- layers, do: %{"number" => n})
      }

      {:ok, _} =
        Orchestration.dispatch(
          Map.merge(ref, %{
            "type" => "thread.pull-request-link.sync",
            "snapshot" => %{"state" => "open", "title" => "PR #{number}"},
            "stack" => stack
          })
        )
    end

    assert {:ok, %{"chains" => [%{"kind" => "native", "numbers" => [1, 2, 3]}]}} =
             tool.("list_thread_pull_requests", %{})
  end

  test "several pull requests are linked and unlinked in one call each, and the work log says how many" do
    {caller, tool} = caller("wait for it")
    url = &"https://github.com/acme/app/pull/#{&1}"
    links = fn -> HalC2.Projection.PullRequests.of(thread_row(caller)) end

    notices = fn ->
      for %{"type" => "system_notice"} = item <- StreamState.list(current(caller), "turn-item"),
          do: item["message"]
    end

    thread_writes = fn call ->
      :ok = HalC2.Streams.subscribe(caller, self(), nil)
      before = current(caller).seq
      result = call.()
      {result, current(caller).seq - before}
    end

    # A repeat, in either of its spellings, counts once; what is not a pull request stops
    # nothing else.
    {result, 2} =
      thread_writes.(fn ->
        tool.("link_pull_requests", %{
          "urls" => [url.(1), "nonsense", url.(2), url.(1) <> "/files", "nonsense", url.(3)]
        })
      end)

    assert {:ok,
            %{
              "linked" => [%{"repository" => "acme/app", "numbers" => [1, 2, 3], "count" => 3}],
              "linkedCount" => 3,
              "alreadyLinked" => [],
              "invalidUrls" => ["nonsense"]
            }} = result

    assert notices.() == ["Linked 3 pull requests"]

    # Nothing changed, so the thread and its work log do not either.
    assert {{:ok, %{"linkedCount" => 0, "alreadyLinked" => [%{"count" => 3}]}}, 0} =
             thread_writes.(fn ->
               tool.("link_pull_requests", %{"urls" => Enum.map(1..3, url)})
             end)

    assert {{:ok, %{"linkedCount" => 0, "invalidUrls" => ["nonsense"]}}, 0} =
             thread_writes.(fn -> tool.("link_pull_requests", %{"urls" => ["nonsense"]}) end)

    for {number, state} <- [{1, "merged"}, {2, "open"}] do
      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "thread.pull-request-link.sync",
          "threadId" => caller,
          "host" => "github.com",
          "repository" => "acme/app",
          "number" => number,
          "snapshot" => %{"state" => state},
          "stack" => nil
        })
    end

    # 3 was never read, so it is not open either.
    assert {{:ok, %{"unlinkedCount" => 2, "remaining" => 1}}, 2} =
             thread_writes.(fn ->
               tool.("unlink_pull_requests", %{"states" => ["merged", "open"]})
             end)

    assert [%{"number" => 3}] = links.()
    assert notices.() == ["Linked 3 pull requests", "Unlinked 2 pull requests"]

    # A single link says nothing of its own.
    {:ok, _} = tool.("link_pull_request", %{"url" => url.(4)})
    assert length(notices.()) == 2

    for {name, args} <- [
          {"link_pull_requests", %{"urls" => []}},
          {"link_pull_requests", %{"urls" => Enum.map(1..101, url)}},
          {"link_pull_requests", %{"urls" => url.(5)}},
          {"unlink_pull_requests", %{"states" => []}},
          {"unlink_pull_requests", %{"states" => ["merged", "draft"]}},
          {"unlink_pull_requests", %{}}
        ] do
      assert {:error, text} = tool.(name, args)
      assert text =~ "invalid_request"
    end

    assert [%{"number" => 3}, %{"number" => 4}] = links.()
  end

  # The page of a server on its own port is on that port, whichever way its host is named.
  test "a number on a server on its own port links to the address with the port", %{work: work} do
    {_caller, tool} = caller("wait for it")
    git = &System.cmd("git", ["-C", work | &1], env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])
    {_, 0} = git.(~w(remote add origin http://gitlab.internal:8080/team/app.git))

    number = fn args ->
      args = Map.merge(%{"repository" => "team/app", "number" => 5}, args)
      assert {:ok, %{"url" => url} = link} = tool.("link_pull_request", args)
      {:ok, _} = tool.("unlink_pull_request", %{"url" => url})
      # Two Forgejo servers may share a machine, each on its port.
      if url =~ "3000", do: assert(link["host"] == "forgejo.internal:3000")
      url
    end

    gitlab = "http://gitlab.internal:8080/team/app/-/merge_requests/5"
    assert number.(%{}) == gitlab
    assert number.(%{"host" => "gitlab.internal"}) == gitlab
    # Another server's port is not known from this one's.
    elsewhere = %{"host" => "gitlab.example.com", "repository" => "team/app", "number" => 5}
    assert {:ok, %{"url" => url}} = tool.("link_pull_request", elsewhere)
    refute url =~ "8080"

    {_, 0} = git.(~w(remote set-url origin http://forgejo.internal:3000/team/app.git))
    forgejo = "http://forgejo.internal:3000/team/app/pulls/5"
    assert number.(%{}) == forgejo
    assert number.(%{"host" => "forgejo.internal"}) == forgejo
    assert number.(%{"host" => "forgejo.internal:3000"}) == forgejo

    # A clone over SSH says nothing of the web port.
    {_, 0} = git.(~w(remote set-url origin ssh://git@forgejo.internal:2222/team/app.git))
    assert number.(%{}) == "https://forgejo.internal/team/app/pulls/5"
  end

  test "the pull request tools act on the caller's own thread only" do
    {caller, tool} = caller("wait for it")
    {other, _} = caller("wait for it")
    url = "https://github.com/acme/app/pull/7"
    numbers = &for(l <- HalC2.Projection.PullRequests.of(thread_row(&1)), do: l["number"])

    for id <- [other, "thread-nowhere"],
        {name, args} <- [
          {"link_pull_request", %{"url" => url}},
          {"link_pull_requests", %{"urls" => [url]}},
          {"unlink_pull_request", %{"url" => url}},
          {"unlink_pull_requests", %{"states" => ["merged"]}},
          {"list_thread_pull_requests", %{}},
          {"subscribe_pull_request", %{"url" => url}},
          {"unsubscribe_pull_request", %{"url" => url}},
          {"list_pull_request_subscriptions", %{}}
        ] do
      assert {:error, text} = tool.(name, Map.put(args, "threadId", id)), name
      assert text =~ "capability_denied"
      assert text =~ "the pull requests of its own thread only"
    end

    # The thread's own two metadata actions follow the same rule.
    for action <- ~w(link_pull_request unlink_pull_request) do
      pr = %{"repository" => "acme/app", "number" => 7, "url" => url}
      args = %{"action" => action, "pullRequest" => pr}

      assert {:error, text} =
               tool.("hal_c2_thread_update", Map.put(args, "threadId", other))

      assert text =~ "the pull requests of its own thread only"
      assert {:ok, _} = tool.("hal_c2_thread_update", Map.put(args, "threadId", caller))
    end

    # That is the reason given whatever else would refuse the call: another thread's
    # broader modes, or a caller that is not running.
    {_, narrow} = caller("wait for it", %{"runtimeMode" => "auto-accept-edits"})
    idle = launch("hello")
    await_statuses(idle, ["completed"])
    await_row(idle)

    for tool <- [narrow, tool(idle)], action <- ~w(link_pull_request unlink_pull_request) do
      pr = %{"repository" => "acme/app", "number" => 7, "url" => url}
      args = %{"action" => action, "pullRequest" => pr, "threadId" => other}
      assert {:error, text} = tool.("hal_c2_thread_update", args)
      assert text =~ "the pull requests of its own thread only"
    end

    assert {numbers.(caller), numbers.(other)} == {[], []}
    # Its own id is the same as none.
    assert {:ok, _} = tool.("link_pull_request", %{"url" => url, "threadId" => caller})
    assert {numbers.(caller), numbers.(other)} == {[7], []}
  end

  describe "a thread of another project" do
    setup %{dir: dir} do
      root = Path.join(dir, "other-work")
      File.mkdir_p!(root)

      {:ok, _} =
        HalC2.Projects.mutate(%{
          "type" => "project.create",
          "projectId" => "project-other",
          "title" => "Other",
          "workspaceRoot" => root
        })

      await_row("project-other")
      %{elsewhere: %{"projectId" => "project-other"}}
    end

    test "is messaged, changed, waited for and stopped as one of its own", %{elsewhere: elsewhere} do
      target = launch("wait for it", elsewhere)
      await_statuses(target, ["running"])
      await_row(target)
      {_caller, tool} = caller("wait for it")
      on = &tool.(&1, Map.put(&2, "threadId", target))

      for name <- ~w(hal_c2_thread_configuration hal_c2_thread_transfers
                     hal_c2_pending_request_list) do
        assert {:ok, _} = on.(name, %{}), name
      end

      assert {:ok, %{"runId" => queued}} =
               on.("hal_c2_thread_send", %{"message" => "say later", "mode" => "queue"})

      await_statuses(target, ["running", "queued"])
      assert {:ok, %{"items" => [_]}} = on.("hal_c2_queue_list", %{})
      assert {:ok, _} = on.("hal_c2_queue_cancel", %{"queuedRunId" => queued})

      assert {:ok, %{"title" => "Renamed"}} =
               on.("hal_c2_thread_update", %{"action" => "rename", "title" => "Renamed"})

      assert {:ok, _} = on.("hal_c2_thread_interrupt", %{})
      await_statuses(target, ["interrupted", "cancelled"])
      assert {:ok, %{"status" => _}} = on.("hal_c2_thread_wait", %{"timeoutMs" => 1_000})

      # Moving one to another machine stays with its project's agents.
      assert {:error, text} = on.("hal_c2_thread_move", %{"machine" => "laptop"})
      assert text =~ "thread_not_found"
    end

    test "with broader modes, or for a caller that is not running, stays out of reach", %{
      elsewhere: elsewhere
    } do
      target = launch("hello", elsewhere)
      await_statuses(target, ["completed"])
      await_row(target)
      {_caller, narrow} = caller("wait for it", %{"runtimeMode" => "auto-accept-edits"})
      idle = launch("hello")
      await_statuses(idle, ["completed"])
      await_row(idle)

      for {name, args} <- [
            {"hal_c2_thread_send", %{"message" => "hi"}},
            {"hal_c2_thread_interrupt", %{}},
            {"hal_c2_thread_update", %{"action" => "rename", "title" => "Nope"}},
            {"hal_c2_queue_resume", %{}}
          ] do
        args = Map.put(args, "threadId", target)
        assert {:error, text} = narrow.(name, args), name
        assert text =~ "runtime_mode_escalation_denied"
        assert {:error, text} = tool(idle).(name, args), name
        assert text =~ "parent_not_active"
      end

      await_statuses(target, ["completed"])
      assert thread_row(target)["title"] == "Caller"
    end

    test "that a plugin started, or a worker of one, is read but not changed", %{
      elsewhere: elsewhere
    } do
      run = launch("hello", elsewhere)
      worker = launch("hello", elsewhere)
      mark = %{"id" => "code-review", "kind" => "review", "listed" => true}
      child = %{"parentThreadId" => run, "relationshipToParent" => "subagent"}
      ours = launch("hello")

      for {id, fields} <- [
            {run, %{"plugin" => mark}},
            {worker, %{"lineage" => child}},
            {ours, %{"plugin" => mark}}
          ] do
        await_statuses(id, ["completed"])
        {:ok, _} = HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => fields}}])
        :ok = HalC2.Streams.flush_shell(id)
      end

      {_caller, tool} = caller("wait for it")

      for id <- [run, worker] do
        assert {:ok, _} = tool.("hal_c2_thread_read", %{"threadId" => id})

        for {name, args} <- [
              {"hal_c2_thread_send", %{"message" => "hi"}},
              {"hal_c2_thread_interrupt", %{}},
              {"hal_c2_thread_update", %{"action" => "rename", "title" => "Nope"}}
            ] do
          assert {:error, text} = tool.(name, Map.put(args, "threadId", id)), name
          assert text =~ "capability_denied"
          assert text =~ "is a plugin's work in another project"
        end

        await_statuses(id, ["completed"])
      end

      # In the caller's own project a plugin's thread is reached as before.
      assert {:ok, _} = tool.("hal_c2_thread_send", %{"threadId" => ours, "message" => "hi"})
    end

    test "is out of reach of a sandboxed agent and of a guest given a project", %{
      elsewhere: elsewhere
    } do
      start_supervised!(HalC2.Settings)
      target = launch("hello", elsewhere)
      await_statuses(target, ["completed"])
      await_row(target)
      {caller, sandboxed} = caller("wait for it")
      mark = %{"id" => "notes", "kind" => "run", "sandboxed" => true}

      {:ok, _} =
        HalC2.Streams.commit(caller, :thread, [{"thread", caller, %{"s" => %{"plugin" => mark}}}])

      :ok = HalC2.Streams.flush_shell(caller)
      guest = &tool_as(HalC2.Mcp.outside(&1, "full-access").authorization, &2, &3)

      for {name, args} <- [
            {"hal_c2_thread_send", %{"message" => "hi"}},
            {"hal_c2_thread_interrupt", %{}},
            {"hal_c2_thread_wait", %{"timeoutMs" => 1}}
          ],
          {who, call} <- [sandboxed: sandboxed, guest: &guest.(@project, &1, &2)] do
        assert {:error, text} = call.(name, Map.put(args, "threadId", target)), "#{who} #{name}"
        assert text =~ "The thread was not found in the calling project."
      end

      for name <- ~w(hal_c2_thread_configuration hal_c2_queue_list) do
        assert {:error, text} = sandboxed.(name, %{"threadId" => target}), name
        assert text =~ "The thread was not found in the calling project."
      end

      # A guest without one reaches every project, as before.
      assert {:ok, _} = guest.(nil, "hal_c2_thread_wait", %{"threadId" => target})
      await_statuses(target, ["completed"])
    end

    test "that is deleted, unknown or half named is answered as a read of it is", %{
      elsewhere: elsewhere
    } do
      gone = launch("hello", elsewhere)
      await_statuses(gone, ["completed"])
      await_row(gone)
      {:ok, _} = Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => gone})
      :ok = HalC2.Streams.flush_shell(gone)
      {_caller, tool} = caller("wait for it")

      for id <- [gone, "thread-nowhere"] do
        assert {:error, read} = tool.("hal_c2_thread_read", %{"threadId" => id})
        assert read =~ "thread_not_found"

        for {name, args} <- [
              {"hal_c2_thread_send", %{"message" => "hi"}},
              {"hal_c2_thread_interrupt", %{}},
              {"hal_c2_thread_configuration", %{}},
              {"hal_c2_queue_list", %{}}
            ],
            do: assert({:error, ^read} = tool.(name, Map.put(args, "threadId", id)), name)
      end
    end
  end

  test "a bare thread id is answered with the one thread of the caller's reach it matches", %{
    dir: dir
  } do
    {_caller, tool} = caller("wait for it")

    {:ok, %{"id" => elsewhere}} =
      tool.("hal_c2_project_create", %{
        "workspaceRoot" => Path.join(dir, "elsewhere"),
        "createWorkspaceRootIfMissing" => true
      })

    await_row(elsewhere)

    for {id, project} <- [
          {"mcp:ours", @project},
          {"mcp:theirs", elsewhere},
          {"thread:delegated-task:a%3Ab", @project},
          {"mcp:thread:delegated-task:a:b", @project}
        ] do
      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "thread.create",
          "threadId" => id,
          "projectId" => project,
          "title" => id,
          "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
          "runtimeMode" => "full-access",
          "interactionMode" => "default"
        })

      await_row(id)
    end

    for {name, args} <- [
          {"hal_c2_thread_send", %{"message" => "hi"}},
          {"hal_c2_thread_read", %{}}
        ],
        {id, hint} <- [
          {"ours", "Did you mean `mcp:ours`?"},
          # The caller reaches the threads of every project, so the hint names those too.
          {"theirs", "Did you mean `mcp:theirs`?"},
          # Neither of two that match is named.
          {"thread:delegated-task:a:b", nil}
        ] do
      assert {:error, text} = tool.(name, Map.put(args, "threadId", id))
      assert text =~ "thread_not_found"
      if hint, do: assert(text =~ hint), else: refute(text =~ "Did you mean")
    end
  end

  test "an agent subscribes to some of a pull request's news, on GitHub or Forgejo" do
    command!(:gh_command, System.find_executable("true"))
    {caller, tool} = caller("wait for it")
    forgejo = "https://codeberg.org/acme/shop/pulls/3"
    github = "https://github.com/acme/app/pull/7"

    assert {:ok, %{"alreadyLinked" => false, "events" => ["reviews", "checks", "merged"]}} =
             tool.("subscribe_pull_request", %{
               "url" => forgejo,
               "events" => ["merged", "checks", "reviews"]
             })

    {:ok, _} = tool.("link_pull_request", %{"url" => github})

    assert {:ok, %{"subscriptions" => [shop, app]}} =
             tool.("list_pull_request_subscriptions", %{})

    assert %{"host" => "codeberg.org", "number" => 3, "events" => ["reviews", "checks", "merged"]} =
             shop

    assert app["events"] == HalC2.PullRequests.Wakes.events()

    assert {:ok, %{"events" => ["reviews", "merged"], "wasSubscribed" => true}} =
             tool.("unsubscribe_pull_request", %{"url" => forgejo, "events" => ["checks"]})

    assert {:ok, %{"events" => [], "wasSubscribed" => true}} =
             tool.("unsubscribe_pull_request", %{"url" => github})

    # Unsubscribed, the pull request is still linked.
    assert {:ok, %{"subscriptions" => [%{"number" => 3}]}} =
             tool.("list_pull_request_subscriptions", %{})

    assert {:ok, %{"pullRequests" => [_, _]}} = tool.("list_thread_pull_requests", %{})

    links = HalC2.Projection.PullRequests.of(StreamState.get(current(caller), "thread")[caller])
    assert Enum.map(links, & &1["notify"]) == [["reviews", "merged"], []]

    # Subscribing again without events is every kind.
    assert {:ok, %{"alreadyLinked" => true}} = tool.("subscribe_pull_request", %{"url" => github})
    links = HalC2.Projection.PullRequests.of(StreamState.get(current(caller), "thread")[caller])
    refute Map.has_key?(List.last(links), "notify")

    assert {:error, text} =
             tool.("subscribe_pull_request", %{"url" => github, "events" => ["pushes"]})

    assert text =~ "Unknown events pushes"

    assert {:ok, %{"wasSubscribed" => false}} =
             tool.("unsubscribe_pull_request", %{"url" => "https://github.com/acme/app/pull/99"})

    for host <- [42, false] do
      assert {:error, text} =
               tool.("subscribe_pull_request", %{
                 "repository" => "acme/app",
                 "number" => 8,
                 "host" => host
               })

      assert text =~ "host must be a string"
    end
  end

  test "an agent asks to be woken when checks pass, sees that it did, and can take it back" do
    {caller, tool} = caller("wait for it")
    url = "https://codeberg.org/acme/shop/pulls/3"
    subscribe = &tool.("subscribe_pull_request", Map.put(&1, "url", url))

    listed = fn ->
      {:ok, %{"subscriptions" => [row]}} = tool.("list_pull_request_subscriptions", %{})
      row["passingChecks"]
    end

    saved = fn ->
      [link] =
        HalC2.Projection.PullRequests.of(StreamState.get(current(caller), "thread")[caller])

      link["notifyPassing"]
    end

    assert {:ok, %{"passingChecks" => false}} = subscribe.(%{})
    assert {listed.(), saved.()} == {false, nil}

    assert {:ok, %{"passingChecks" => true}} = subscribe.(%{"passingChecks" => true})
    assert {listed.(), saved.()} == {true, true}

    # Dropping another kind keeps it; dropping the checks takes it along.
    {:ok, _} = tool.("unsubscribe_pull_request", %{"url" => url, "events" => ["reviews"]})
    assert listed.()
    {:ok, _} = tool.("unsubscribe_pull_request", %{"url" => url, "events" => ["checks"]})
    assert {listed.(), saved.()} == {false, nil}

    {:ok, _} = subscribe.(%{"events" => ["checks"], "passingChecks" => true})
    assert listed.()
    assert {:ok, %{"passingChecks" => false}} = subscribe.(%{"passingChecks" => nil})
    refute listed.()

    assert {:error, text} = subscribe.(%{"events" => ["reviews"], "passingChecks" => true})
    assert text =~ "passingChecks needs"
    refute listed.()
  end

  # Nothing would ever wake the thread (upstream #33389).
  test "a subscription names the command its host is read with when it is missing" do
    for command <- [:gh_command, :glab_command, :az_command],
        do: command!(command, "/nonexistent/cli")

    {_caller, tool} = caller("wait for it")

    for {command, url} <- [
          {"gh", "https://github.com/acme/app/pull/7"},
          {"glab", "https://gitlab.com/acme/app/-/merge_requests/7"},
          {"glab", "https://code.acme.example/acme/app/-/merge_requests/7"},
          {"az", "https://dev.azure.com/acme/shop/_git/shop/pullrequest/7"}
        ] do
      assert {:error, text} = tool.("subscribe_pull_request", %{"url" => url})
      assert %{"code" => "invalid_request", "message" => message} = JSON.decode!(text)
      assert message =~ "#{command} is not installed"
    end

    assert {:ok, %{"pullRequests" => []}} = tool.("list_thread_pull_requests", %{})

    # Read over their API, with no command.
    for url <- [
          "https://codeberg.org/acme/shop/pulls/3",
          "https://bitbucket.org/acme/shop/pull-requests/4"
        ],
        do: assert({:ok, _} = tool.("subscribe_pull_request", %{"url" => url}))

    # A link only shows the pull request, so it is made all the same.
    url = "https://github.com/acme/app/pull/7"
    assert {:ok, %{"alreadyLinked" => false}} = tool.("link_pull_request", %{"url" => url})
  end

  test "a new subscription is one write, and drops are made from what the link has then" do
    {caller, tool} = caller("wait for it")
    forgejo = "https://codeberg.org/acme/shop/pulls/3"
    sequence = fn -> HalC2.Streams.sequence(caller) end

    before = sequence.()

    {:ok, _} =
      tool.("subscribe_pull_request", %{
        "url" => forgejo,
        "events" => ["reviews", "checks", "merged"]
      })

    assert sequence.() == before + 1

    # Two drops, each from the same view of the link: both hold.
    drop = fn events ->
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.pull-request-link.notify",
        "commandId" => "cmd-drop-#{System.unique_integer([:positive])}",
        "threadId" => caller,
        "host" => "codeberg.org",
        "repository" => "acme/shop",
        "number" => 3,
        "drop" => events
      })
    end

    {:ok, _} = drop.(["reviews"])
    {:ok, _} = drop.(["checks"])

    assert {:ok, %{"subscriptions" => [%{"events" => ["merged"]}]}} =
             tool.("list_pull_request_subscriptions", %{})
  end

  test "a plan-mode caller cannot hand off to a worktree", %{work: work} do
    {_caller, tool} = caller("wait for it", %{"interactionMode" => "plan"})

    assert {:error, text} =
             tool.("hal_c2_worktree_handoff", %{"branch" => "feature/denied"})

    assert text =~ "capability_denied"
    assert {:error, _} = HalC2.Git.ok(work, ~w(show-ref --verify refs/heads/feature/denied))
  end

  test "a plan-mode caller cannot update a full-access thread" do
    target = launch("hello")
    await_statuses(target, ["completed"])
    await_row(target)
    {_caller, tool} = caller("wait for it", %{"interactionMode" => "plan"})

    assert {:error, text} =
             tool.("hal_c2_thread_update", %{
               "threadId" => target,
               "action" => "rename",
               "title" => "Nope"
             })

    assert text =~ "interaction_mode_escalation_denied"
    assert current(target) |> StreamState.get("thread") |> get_in([target, "title"]) == "Caller"
  end

  # The user went on in Build while the turn still plans (hal-c2#4315).
  test "an agent in a turn that plans stays held to it once the thread builds" do
    target = launch("hello")
    await_statuses(target, ["completed"])
    await_row(target)
    {caller, tool} = caller("wait for it", %{"interactionMode" => "plan"})

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.interaction-mode.set",
        "threadId" => caller,
        "interactionMode" => "default"
      })

    for {name, args} <- [
          {"hal_c2_thread_send", %{"threadId" => target, "message" => "build it"}},
          {"hal_c2_thread_update",
           %{"threadId" => target, "action" => "rename", "title" => "Nope"}}
        ] do
      assert {:error, text} = tool.(name, args)
      assert text =~ "interaction_mode_escalation_denied"
    end

    # What it sends itself plans too. What the user sent to build is not its to change.
    {:ok, _} = tool.("hal_c2_thread_send", %{"message" => "my later", "mode" => "queue"})

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => caller,
        "messageId" => "built",
        "text" => "wait and build",
        "attachments" => [],
        "interactionMode" => "default",
        "dispatchMode" => %{"type" => "queue_after_active"}
      })

    [_, mine, users] = runs(await_statuses(caller, ["running", "queued", "queued"]))

    assert {:ok,
            %{"items" => [%{"interactionMode" => "plan"}, %{"interactionMode" => "default"}]}} =
             tool.("hal_c2_queue_list", %{})

    assert {:ok, %{"interactionMode" => "plan"}} =
             tool.("hal_c2_queue_read", %{"queuedRunId" => mine["id"]})

    edit = &tool.("hal_c2_queue_edit", %{"queuedRunId" => &1["id"], "text" => "wait more"})
    assert {:ok, _} = edit.(mine)
    assert {:error, text} = edit.(users)
    assert text =~ "interaction_mode_escalation_denied"
  end

  # Organize reaches threads of any project, so `no_escalation` is the only
  # guard left: a narrower caller must not archive another project's
  # broader thread.
  test "a plan-mode caller cannot organize a full-access thread of another project", %{
    dir: dir
  } do
    other_root = Path.join(dir, "other-work")
    File.mkdir_p!(other_root)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "project-other",
        "title" => "Other",
        "workspaceRoot" => other_root
      })

    await_row("project-other")
    target = launch("hello", %{"projectId" => "project-other"})
    await_statuses(target, ["completed"])
    await_row(target)

    {_caller, tool} = caller("wait for it", %{"interactionMode" => "plan"})

    assert {:error, text} =
             tool.("hal_c2_thread_organize", %{"threadId" => target, "action" => "archive"})

    assert text =~ "interaction_mode_escalation_denied"
    refute current(target) |> StreamState.get("thread") |> get_in([target, "archivedAt"])
  end

  test "a preference update while settings.json cannot be read is refused and changes nothing" do
    start_supervised!(HalC2.Settings)
    {_caller, tool} = caller("wait for it")
    path = Path.join(HalC2.Paths.config_dir(), "settings.json")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "{ not json")

    assert {:error, text} =
             tool.("hal_c2_environment_preferences_update", %{"defaultThreadEnvMode" => "local"})

    assert text =~ "orchestration_error"
    assert text =~ "Could not read"
    assert File.read!(path) == "{ not json"
  end

  test "a preference the organization's policy locks is refused by who manages it", %{dir: dir} do
    HalC2.Test.Policy.deploy(
      dir,
      HalC2.Test.Policy.document(%{"enableProviderUpdateChecks" => {false, true}})
    )

    :ok = HalC2.ManagedPolicy.load()
    start_supervised!(HalC2.Settings)
    {_caller, tool} = caller("wait for it")

    assert {:error, text} =
             tool.("hal_c2_environment_preferences_update", %{
               "enableProviderUpdateChecks" => true,
               "newWorktreesStartFromOrigin" => false
             })

    assert text =~ "enableProviderUpdateChecks is managed by Acme and cannot be changed."
    assert HalC2.Settings.settings() == %{"enableProviderUpdateChecks" => false}
  end

  test "the new tools are advertised, and an idle caller cannot use them to change things" do
    thread_id = launch("hello")
    await_statuses(thread_id, ["completed"])
    await_row(thread_id)
    tool = tool(thread_id)

    %{authorization: auth} = HalC2.Mcp.server(thread_id, "codex")

    {200, %{"result" => %{"tools" => tools}}} =
      HalC2.Mcp.handle(
        auth,
        JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"})
      )

    names = Enum.map(tools, & &1["name"])
    assert "hal_c2_queue_list" in names and "hal_c2_thread_launch" in names
    assert "delegate_task" in names and "preview_snapshot" in names

    assert {:ok, %{"threadId" => ^thread_id, "runtimeMode" => "full-access"}} =
             tool.("hal_c2_thread_configuration", %{})

    assert {:error, text} = tool.("hal_c2_thread_launch", %{"title" => "Nope"})
    assert text =~ "parent_not_active"

    assert {:error, handoff} =
             tool.("hal_c2_worktree_handoff", %{"branch" => "feature/idle"})

    assert handoff =~ "parent_not_active"

    assert {:error, update} =
             tool.("hal_c2_thread_update", %{"action" => "rename", "title" => "Nope"})

    assert update =~ "parent_not_active"
  end

  # Two delegate_task calls with one request key, the second let through while
  # the first is held just before recording its task: the claim in the record's
  # transaction is what keeps it to one task and one child.
  test "two delegations with one request key racing start one task" do
    {caller, tool} = caller("wait for it")
    test_pid = self()
    Application.put_env(:hal_c2, :delegation_hook, {__MODULE__, :starting_gate, [test_pid]})
    on_exit(fn -> Application.delete_env(:hal_c2, :delegation_hook) end)

    args = %{"task" => "hello", "mode" => "async", "clientRequestId" => "race-1"}
    first = Task.async(fn -> tool.("delegate_task", args) end)
    assert_receive {:starting, first_pid}, 5_000
    second = Task.async(fn -> tool.("delegate_task", args) end)
    assert_receive {:starting, second_pid}, 5_000
    send(first_pid, :go)
    send(second_pid, :go)

    assert {:ok, %{"taskId" => task_id, "childThreadId" => child_id}} =
             Task.await(first, 10_000)

    assert {:ok, %{"taskId" => ^task_id, "childThreadId" => ^child_id}} =
             Task.await(second, 10_000)

    assert [%{"id" => ^task_id, "childThreadId" => ^child_id}] =
             StreamState.list(current(caller), "subagent")
  end

  # Codex 0.180 names the calling thread's parent in a subagent's calls alone; a HAL-C2
  # worker is started with the same `thread_source`, and may delegate (#531).
  test "a Codex subagent may not delegate, while a worker on Codex may" do
    {caller, _tool} = caller("wait for it")
    %{authorization: auth} = HalC2.Mcp.server(caller, "codex")

    delegate = fn metadata ->
      tool_as(auth, "delegate_task", %{"task" => "hello"}, %{"x-codex-turn-metadata" => metadata})
    end

    subagent = %{"thread_source" => "subagent", "parent_thread_id" => "native-root"}
    assert {:error, text} = delegate.(subagent)
    assert %{"code" => "capability_denied"} = JSON.decode!(text)
    assert StreamState.list(current(caller), "subagent") == []

    assert {:ok, _} = delegate.(%{"thread_source" => "subagent"})
    assert {:ok, _} = delegate.(%{"parent_thread_id" => nil})
    assert {:ok, _} = delegate.("not a map")
    assert length(StreamState.list(current(caller), "subagent")) == 3

    # Its other tools stay its own.
    assert {:ok, _} =
             tool_as(auth, "hal_c2_thread_list", %{}, %{"x-codex-turn-metadata" => subagent})
  end

  @doc false
  def starting_gate(test_pid, :starting, _id) do
    send(test_pid, {:starting, self()})

    receive do
      :go -> :ok
    after
      10_000 -> :ok
    end
  end

  def starting_gate(_test_pid, _stage, _id), do: :ok

  # --- helpers ----------------------------------------------------------------------------

  test "a launch retried after its thread was created without the first message delivers it" do
    {caller, tool} = caller("wait for it")
    id = "thread:mcp:#{caller}:launch:retry-1"

    # The thread was committed, then the first message's dispatch never happened.
    {:ok, _} =
      Orchestration.launch_thread(%{
        "commandId" => id,
        "threadId" => id,
        "projectId" => @project,
        "title" => "Retry",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "workspaceStrategy" => %{"type" => "root"},
        "createdBy" => "agent",
        "creationSource" => "mcp"
      })

    args = %{"title" => "Retry", "message" => "hello again", "clientRequestId" => "retry-1"}
    assert {:ok, %{"threadId" => ^id, "runId" => run_id}} = tool.("hal_c2_thread_launch", args)
    assert is_binary(run_id)

    # A second retry answers with the same thread and sends nothing more.
    assert {:ok, %{"threadId" => ^id}} = tool.("hal_c2_thread_launch", args)

    messages =
      id |> current() |> StreamState.list("message") |> Enum.filter(&(&1["role"] == "user"))

    assert [%{"text" => "hello again"}] = messages
  end

  test "a page of a long item ends before an emoji, not through it" do
    pages = fn text, max ->
      Stream.unfold(0, fn
        nil ->
          nil

        offset ->
          {page, more?} = HalC2.Mcp.Tools.text_page(text, offset, max)
          units = div(byte_size(:unicode.characters_to_binary(page, :utf8, {:utf16, :big})), 2)
          {page, if(more?, do: offset + units)}
      end)
      |> Enum.to_list()
    end

    # Characters count as JSON clients count them: the emoji is two.
    assert pages.("a😀bc", 2) == ["a", "😀", "bc"]
    assert pages.("a😀bc", 1) == ["a", "😀", "b", "c"]
    assert pages.("abc", 20) == ["abc"]
    # An offset inside the emoji starts the page at it.
    assert HalC2.Mcp.Tools.text_page("a😀bc", 2, 2) == {"😀", true}
    # A read's textOffset applies to every item, so it often lies past a short one.
    assert HalC2.Mcp.Tools.text_page("hello", 5, 10) == {"", false}
    assert HalC2.Mcp.Tools.text_page("hello", 99, 10) == {"", false}
    assert HalC2.Mcp.Tools.text_page("hello", -3, 2) == {"he", true}
  end

  test "a refusal's reason is cut to 1000 characters, never through an emoji" do
    long = String.duplicate("x", 999) <> "😀 and the rest"

    assert HalC2.Mcp.Tools.orchestration({:error, long}) ==
             {:error, "orchestration_error", String.duplicate("x", 999)}

    assert HalC2.Mcp.Tools.orchestration({:error, %{"message" => "short"}}) ==
             {:error, "orchestration_error", "short"}
  end

  test "a batch title cut from its prompt ends before an emoji, not through it" do
    {_caller, tool} = caller("wait for it")
    prompt = String.duplicate("a", 76) <> "😀 and more work."

    assert {:ok, %{"threads" => [%{"title" => title}]}} =
             tool.("create_threads", %{
               "threads" => [%{"prompt" => prompt}],
               "clientRequestId" => "emoji-title"
             })

    assert title == String.duplicate("a", 76) <> "..."
  end

  test "a repeated batch is answered with the threads it created" do
    {_caller, tool} = caller("wait for it")
    args = %{"threads" => [%{"title" => "One"}, %{"title" => "Two"}], "clientRequestId" => "k1"}

    assert {:ok, %{"threads" => first}} = tool.("create_threads", args)
    assert {:ok, %{"threads" => again}} = tool.("create_threads", args)
    assert Enum.map(again, & &1["threadId"]) == Enum.map(first, & &1["threadId"])
    assert Enum.map(again, & &1["title"]) == ["One", "Two"]
  end

  test "a launch onto a base the repository lacks is refused before a thread is made",
       %{work: work} do
    start_supervised!(HalC2.WorktreeSetup)
    {_caller, tool} = caller("wait for it")
    git = &System.cmd("git", &1, cd: work, stderr_to_stdout: true)

    launch = fn base, extra ->
      tool.(
        "hal_c2_thread_launch",
        Map.merge(
          %{
            "title" => "Worktree",
            "message" => "Hello",
            "workspaceStrategy" => %{
              "type" => "worktree",
              "baseRef" => base,
              "startFromOrigin" => extra["startFromOrigin"] == true
            }
          },
          Map.delete(extra, "startFromOrigin")
        )
      )
    end

    threads = fn -> for {_, {"thread", _}} <- HalC2.Shell.rows(), do: :thread end
    before = length(threads.())

    assert {:error, text} = launch.("no-such-branch", %{})
    assert %{"code" => "invalid_request", "message" => message} = JSON.decode!(text)
    assert message =~ ~s("no-such-branch") and message =~ ~s("Work") and message =~ work
    assert length(threads.()) == before

    # A branch only a remote has, or a fetch from a remote first, lets it through.
    {_, 0} = git.(~w(update-ref refs/remotes/origin/feature/base HEAD))
    assert {:ok, _} = launch.("feature/base", %{})
    assert {:error, _} = launch.("feature/fetched", %{})
    {_, 0} = git.(["remote", "add", "origin", Path.join(work, "none")])
    assert {:ok, _} = launch.("feature/fetched", %{"startFromOrigin" => true})

    # A repeat of a launch is answered with its thread though its base is gone now.
    {_, 0} = git.(~w(branch feature/gone))
    assert {:ok, %{"threadId" => id}} = launch.("feature/gone", %{"clientRequestId" => "k1"})
    {_, 0} = git.(~w(branch -D feature/gone))
    assert {:error, _} = launch.("feature/gone", %{})
    assert {:ok, %{"threadId" => ^id}} = launch.("feature/gone", %{"clientRequestId" => "k1"})
  end

  # A fetch cannot bring back a default branch the remote deleted, so even a launch
  # that fetches first is refused (Upstream #36268).
  test "a launch from a remote HEAD left on a deleted branch is refused", %{work: work} do
    start_supervised!(HalC2.WorktreeSetup)
    {_caller, tool} = caller("wait for it")
    git = &System.cmd("git", &1, cd: work, stderr_to_stdout: true)

    launch = fn base ->
      tool.("hal_c2_thread_launch", %{
        "title" => "Worktree",
        "message" => "Hello",
        "workspaceStrategy" => %{
          "type" => "worktree",
          "baseRef" => base,
          "startFromOrigin" => true
        }
      })
    end

    threads = fn -> for {_, {"thread", _}} <- HalC2.Shell.rows(), do: :thread end
    before = length(threads.())

    {_, 0} = git.(["remote", "add", "origin", Path.join(work, "none")])
    {_, 0} = git.(~w(update-ref refs/remotes/origin/development HEAD))
    {_, 0} = git.(~w(symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/development))
    {_, 0} = git.(~w(update-ref -d refs/remotes/origin/development))

    for base <- ["origin/HEAD", "origin/development"] do
      assert {:error, text} = launch.(base)
      assert %{"code" => "invalid_request", "message" => message} = JSON.decode!(text)

      assert message =~ ~s("origin/development") and
               message =~ "git remote set-head origin --auto"
    end

    assert length(threads.()) == before

    {_, 0} = git.(~w(update-ref refs/remotes/origin/main HEAD))
    {_, 0} = git.(~w(symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main))
    assert {:ok, _} = launch.("origin/HEAD")
  end

  # The checkout's copy of the branch outlives it (hal-c2#3146).
  test "a launch that fetches first from a branch the remote deleted is refused",
       %{work: work, dir: dir} do
    start_supervised!(HalC2.WorktreeSetup)
    {_caller, tool} = caller("wait for it")
    git = &System.cmd("git", &1, cd: work, stderr_to_stdout: true)
    remote = Path.join(dir, "origin.git")
    {_, 0} = git.(["init", "-q", "--bare", remote])
    {_, 0} = git.(["remote", "add", "origin", remote])
    {_, 0} = git.(~w(push -q origin HEAD:refs/heads/feature/old HEAD:refs/heads/feature/kept))
    {_, 0} = git.(~w(fetch -q origin))
    {_, 0} = git.(["-C", remote, "update-ref", "-d", "refs/heads/feature/old"])

    launch = fn base, extra ->
      strategy = %{"type" => "worktree", "baseRef" => base, "startFromOrigin" => true}
      args = %{"title" => "Worktree", "message" => "Hello", "workspaceStrategy" => strategy}
      tool.("hal_c2_thread_launch", Map.merge(args, extra))
    end

    threads = fn -> for {_, {"thread", _}} <- HalC2.Shell.rows(), do: :thread end
    before = length(threads.())

    for base <- ["feature/old", "origin/feature/old"] do
      assert {:error, text} = launch.(base, %{})
      assert %{"code" => "invalid_request", "message" => message} = JSON.decode!(text)
      assert message =~ ~s("origin/feature/old", a branch the remote "origin" has deleted.)
    end

    assert length(threads.()) == before

    # A repeat of a launch is answered with its thread though its base is gone now.
    key = %{"clientRequestId" => "kept"}
    asked = count_questions(dir)
    assert {:ok, %{"threadId" => id}} = launch.("feature/kept", key)
    assert asked.() == 1
    {_, 0} = git.(["-C", remote, "update-ref", "-d", "refs/heads/feature/kept"])
    assert {:ok, %{"threadId" => ^id}} = launch.("feature/kept", key)
    assert asked.() == 1
  end

  # How often git has asked a remote for its refs since.
  defp count_questions(dir) do
    [asked, stub] = for name <- ~w(asked git-asks), do: Path.join(dir, name)
    File.write!(asked, "")

    File.write!(stub, """
    #!/bin/sh
    case "$*" in *"ls-remote "*) echo asked >> #{HalC2.Test.Shell.sh(asked)};; esac
    exec git "$@"
    """)

    File.chmod!(stub, 0o755)
    Application.put_env(:hal_c2, :git_command, stub)
    on_exit(fn -> Application.delete_env(:hal_c2, :git_command) end)
    fn -> asked |> File.read!() |> String.split("\n", trim: true) |> length() end
  end

  describe "an agent settling its own thread during its turn" do
    setup %{dir: dir} do
      gate = Path.join(dir, "gate")
      File.mkdir_p!(gate)
      env = ["env", "FAKE_CODEX_GATE=#{gate}", "python3", "-u", @fake_codex]
      Application.put_env(:hal_c2, :codex_command, env)
      %{gate: gate}
    end

    test "settles it when the turn completes", %{gate: gate} do
      {caller, tool} = caller("answer from gate file ship")

      assert {:ok, %{"settlesWhenTurnEnds" => true, "message" => message}} =
               tool.("hal_c2_thread_organize", %{"action" => "settle"})

      assert message =~ "settles when this turn ends"
      thread = own_thread(caller)
      assert %{"requestedAt" => _} = thread["settleRequest"]
      assert thread["settledOverride"] != "settled"

      File.write!(Path.join(gate, "ship"), "Done.")
      await_statuses(caller, ["completed"])
      thread = own_thread(caller)
      assert thread["settledOverride"] == "settled" and thread["settledAt"]
      assert thread["settleRequest"] == nil
    end

    # A question asked without stopping the turn outlives it; the settle the turn ends
    # with dismisses it, as a settle by hand does.
    test "dismisses a question the agent asked in the background", %{gate: gate} do
      {caller, tool} = caller("answer from gate file ship")

      {:ok, %{"settlesWhenTurnEnds" => true}} =
        tool.("hal_c2_thread_organize", %{"action" => "settle"})

      {:ok, _} =
        HalC2.Streams.commit(caller, :thread, [
          {"runtime-request", "runtime-request:codex:bg",
           %{
             "s" => %{
               "id" => "runtime-request:codex:bg",
               "status" => "pending",
               "nodeId" => "node:approval:bg",
               "responseCapability" => %{"type" => "message"}
             }
           }},
          {"turn-item", "turn-item:approval:bg",
           %{"s" => %{"id" => "turn-item:approval:bg", "status" => "running", "ordinal" => 0}}}
        ])

      File.write!(Path.join(gate, "ship"), "Done.")
      state = await_statuses(caller, ["completed"])
      assert own_thread(caller)["settledOverride"] == "settled"

      assert %{"status" => "cancelled"} =
               StreamState.get(state, "runtime-request")["runtime-request:codex:bg"]

      assert %{"status" => "cancelled"} =
               StreamState.get(state, "turn-item")["turn-item:approval:bg"]
    end

    test "drops the request when the turn is interrupted" do
      {caller, tool} = caller("answer from gate file ship")

      {:ok, %{"settlesWhenTurnEnds" => true}} =
        tool.("hal_c2_thread_organize", %{"action" => "settle"})

      {:ok, _} =
        Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => caller})

      await_statuses(caller, ["interrupted"])
      thread = own_thread(caller)
      assert thread["settledOverride"] != "settled"
      assert thread["settleRequest"] == nil
    end

    test "settles another thread at once" do
      {_caller, tool} = caller("answer from gate file ship")
      other = launch("hello", %{"title" => "Other"})
      await_statuses(other, ["completed"])
      await_row(other)

      assert {:ok, result} =
               tool.("hal_c2_thread_organize", %{"threadId" => other, "action" => "settle"})

      refute result["settlesWhenTurnEnds"]
      assert own_thread(other)["settledOverride"] == "settled"
    end
  end

  test "a thread link names the exact id under the title, its brackets escaped" do
    environment = HalC2.Environment.id()

    assert HalC2.Mcp.Tools.thread_link("t-1", "Fix [checkout] \\ (now)") ==
             "[Fix \\[checkout\\] \\\\ (now)](hal-c2://thread/#{environment}/t-1)"

    assert HalC2.Mcp.Tools.thread_link("t-1", nil) == "[t-1](hal-c2://thread/#{environment}/t-1)"
    assert HalC2.Mcp.Tools.thread_link("t-1", "") == "[t-1](hal-c2://thread/#{environment}/t-1)"
  end

  defp ping_body, do: JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"})

  # A day and a minute since its last use, then presented while its thread is idle.
  defp lapse("Bearer " <> token = auth) do
    idle_since = System.monotonic_time(:millisecond) - (24 * 60 + 1) * 60 * 1_000
    assert :ets.update_element(HalC2.Mcp.Credentials, token, {3, idle_since})
    assert {401, %{"error" => "invalid_mcp_credential"}} = HalC2.Mcp.handle(auth, ping_body())
  end

  # Has the fake Codex keep a waiting turn running after a steer; returns the file that,
  # while it exists, has it refuse them.
  defp keep_turns(dir) do
    [keep, reject] = for name <- ~w(keep reject), do: Path.join(dir, name)
    env = ["env", "FAKE_CODEX_KEEP_TURN=#{keep}", "FAKE_CODEX_REJECT_STEER=#{reject}"]
    Application.put_env(:hal_c2, :codex_command, env ++ ["python3", "-u", @fake_codex])
    File.write!(keep, "")
    reject
  end

  defp subagent(thread_id, task_id),
    do: StreamState.get(current(thread_id), "subagent")[task_id]

  # Waits until the results of `count` of its tasks reached the thread: those that end
  # while an earlier one's message still waits are added to that message.
  defp await_results(thread_id, count) do
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)
    results(thread_id, count)
  end

  defp results(thread_id, count) do
    messages = StreamState.list(current(thread_id), "message")
    got = messages |> Enum.flat_map(&(&1["delegatedCompletion"]["taskIds"] || [])) |> length()

    if got != count do
      receive do
        {:hal_c2_stream, ^thread_id, _} -> results(thread_id, count)
      after
        HalC2.Test.Wait.ms() -> flunk("#{got} results reached the caller, not #{count}")
      end
    end
  end

  defp send_turn(thread_id, text) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => thread_id,
        "messageId" => "msg-#{System.unique_integer([:positive])}",
        "text" => text,
        "attachments" => [],
        "createdBy" => "user",
        "creationSource" => "desktop",
        "mode" => "auto"
      })
  end

  # Ends the thread's held turn: the fake Codex answers a steer saying "say".
  defp finish(thread_id, statuses) do
    send_turn(thread_id, "say done")
    await_statuses(thread_id, statuses)
  end

  defp own_thread(id), do: id |> current() |> StreamState.get("thread") |> Map.fetch!(id)

  defp thread_row(id), do: StreamState.get(current(id), "thread")[id]

  describe "an agent's clone" do
    setup %{dir: dir} do
      on_exit(CloneGate.git_config(%{"protocol.ext.allow" => "always"}))

      on_exit(fn ->
        for key <- [:clone_timeout, :agent_clone_timeout, :acp_max_wait_ms],
            do: Application.delete_env(:hal_c2, key)
      end)

      port = CloneGate.listen()
      bare = CloneGate.repo(dir, %{"README.md" => "hi\n"})
      dest = Path.join(dir, "checkout")

      %{
        dest: dest,
        clone: %{
          "remoteUrl" => CloneGate.transport_url(port, "clone", bare),
          "destinationPath" => dest
        }
      }
    end

    test "outlasts the limit of a clone a client waits on", %{dest: dest, clone: clone} do
      {_caller, tool} = caller("wait for it")
      Application.put_env(:hal_c2, :clone_timeout, 300)
      agent = Task.async(fn -> tool.("hal_c2_project_clone", clone) end)
      gate = CloneGate.await("clone")

      # Started later, so the agent's is past the limit once this one is.
      assert {:error, %{"detail" => detail}} =
               HalC2.SourceControl.clone(%{clone | "destinationPath" => dest <> "-client"})

      assert detail =~ "timed out"
      CloneGate.release(gate, "ok")
      assert {:ok, %{"cwd" => ^dest}} = Task.await(agent, 30_000)
      assert File.read!(Path.join(dest, "README.md")) == "hi\n"
    end

    test "that never ends is stopped, saying it timed out", %{dest: dest, clone: clone} do
      {_caller, tool} = caller("wait for it")
      Application.put_env(:hal_c2, :agent_clone_timeout, 300)

      assert {:error, error} = tool.("hal_c2_project_clone", clone)
      assert error =~ "timed out"
      refute File.exists?(dest)
    end

    # A provider over ACP drops a tool call after a minute.
    test "that outlasts its tool call goes on, and its end wakes the thread", %{
      dest: dest,
      clone: clone
    } do
      start_supervised!(HalC2.Orchestration.Wake)
      Application.put_env(:hal_c2, :acp_max_wait_ms, 0)
      fake = Path.expand("../support/fake_acp.py", __DIR__)
      Application.put_env(:hal_c2, :acp_commands, %{"opencode" => ["python3", "-u", fake]})
      on_exit(fn -> Application.delete_env(:hal_c2, :acp_commands) end)
      on_opencode = %{"modelSelection" => %{"instanceId" => "opencode", "model" => "fake/m"}}

      for {verdict, outcome, said} <- [
            {"no such repository", "failed", "has failed: "},
            {"ok", "completed", "has finished. It is in #{dest}"}
          ] do
        caller = launch("wait for it", on_opencode)
        await_statuses(caller, ["running"])
        await_row(caller)
        tool = tool(caller, "opencode")

        assert {:ok, %{"status" => "running", "cwd" => ^dest, "note" => note}} =
                 tool.("hal_c2_project_clone", clone)

        assert note =~ "A message in this thread says when"
        CloneGate.release(CloneGate.await("clone"), verdict)
        :ok = HalC2.Orchestration.Wake.drain()

        state = await_statuses(caller, ["running", "queued"])
        [run, queued] = runs(state)
        message = StreamState.get(state, "message")[queued["userMessageId"]]
        assert message["text"] =~ said
        assert message["createdBy"] == "system"
        assert message["originRunId"] == run["id"]

        assert %{"source" => %{"kind" => "background_task"}, "outcome" => ^outcome} =
                 message["notification"]

        assert File.exists?(dest) == (verdict == "ok")
      end
    end
  end

  # A running thread of the project and a function calling tools as its agent.
  defp command!(key, path) do
    Application.put_env(:hal_c2, key, path)
    on_exit(fn -> Application.delete_env(:hal_c2, key) end)
  end

  # An update read the whole task and saved it all back, so it undid what the user
  # changed in the meantime.
  test "an agent's task update saves only what the call passes" do
    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _, _ -> {:ok, %{}} end)
    on_exit(fn -> Application.delete_env(:hal_c2, :scheduled_tasks_fire) end)
    start_supervised!(HalC2.ScheduledTasks)
    start_supervised!(HalC2.Flows.Supervisor)
    {thread_id, tool} = caller("wait for it")

    {:ok, %{"task" => %{"id" => id}}} =
      tool.("schedule_task", %{
        "title" => "Nightly",
        "prompt" => "go",
        "schedule" => %{"type" => "interval", "everyMs" => 3_600_000}
      })

    every = %{"type" => "interval", "everyMs" => 7_200_000}
    fresh = %{"type" => "worktree", "baseRef" => "origin/HEAD", "startFromOrigin" => true}

    for {passed, saved} <- [
          {%{"title" => "Weekly"}, %{"title" => "Weekly", "unbindThread" => false}},
          {%{"enabled" => false, "schedule" => every},
           %{
             "enabled" => false,
             "schedule" => every,
             "replaceWebhook" => true,
             "unbindThread" => false
           }},
          {%{"bindToCurrentThread" => false},
           %{"threadMode" => "new_thread", "workspaceStrategy" => fresh}},
          # Unbound already: its workspace is left as it is.
          {%{"bindToCurrentThread" => false}, %{"threadMode" => "new_thread"}},
          {%{"bindToCurrentThread" => true}, %{"threadId" => thread_id}}
        ] do
      args = Map.put(passed, "scheduledTaskId", id)

      assert {{:ok, _}, input} =
               traced_upsert(fn -> tool.("update_scheduled_task", args) end)

      assert input == Map.merge(%{"id" => id, "requireExisting" => true}, saved)
    end
  end

  describe "an agent's scheduled task in another project" do
    setup %{dir: dir} do
      Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _, _ -> {:ok, %{}} end)
      on_exit(fn -> Application.delete_env(:hal_c2, :scheduled_tasks_fire) end)
      start_supervised!(HalC2.ScheduledTasks)
      start_supervised!(HalC2.Flows.Supervisor)
      root = Path.join(dir, "other-work")
      File.mkdir_p!(root)

      {:ok, _} =
        HalC2.Projects.mutate(%{
          "type" => "project.create",
          "projectId" => "project-other",
          "title" => "Other",
          "workspaceRoot" => root
        })

      await_row("project-other")

      %{
        args: %{
          "prompt" => "go",
          "schedule" => %{"type" => "interval", "everyMs" => 3_600_000},
          "projectId" => "project-other"
        }
      }
    end

    test "starts a thread each run, and is its maker's to manage", %{args: args} do
      {maker, tool} = caller("wait for it")
      {_other, stranger} = caller("wait for it")
      assert {:ok, %{"task" => %{"id" => id} = task}} = tool.("schedule_task", args)

      assert %{"projectId" => "project-other", "threadId" => nil, "createdByThreadId" => ^maker} =
               task

      assert task["runtimeMode"] == "full-access"

      ids = fn tool ->
        with {:ok, %{"tasks" => t}} <- tool.("list_scheduled_tasks", %{}), do: t
      end

      assert [%{"id" => ^id}] = ids.(tool)
      assert [] = ids.(stranger)

      update = &%{"scheduledTaskId" => id, "title" => &1}
      assert {:ok, %{"title" => "Mine"}} = tool.("update_scheduled_task", update.("Mine"))
      # A user's save says nothing of who made it.
      {:ok, _} =
        HalC2.ScheduledTasks.upsert(%{"id" => id, "unbindThread" => false, "title" => "U"})

      assert [%{"title" => "U", "createdByThreadId" => ^maker}] = ids.(tool)

      assert {:error, text} =
               tool.("update_scheduled_task", Map.put(update.("No"), "bindToCurrentThread", true))

      assert text =~ "cannot post into this thread"

      for {name, args} <- [
            {"update_scheduled_task", update.("Theirs")},
            {"delete_scheduled_task", %{"scheduledTaskId" => id}},
            {"run_scheduled_task_now", %{"taskId" => id}}
          ] do
        assert {:error, text} = stranger.(name, args), name
        assert text =~ "was not found in the calling project"
      end

      # A task the user gave broader modes is not a way past the caller's own.
      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "thread.runtime-mode.set",
          "commandId" => "cmd-narrow",
          "threadId" => maker,
          "runtimeMode" => "auto"
        })

      :ok = HalC2.Streams.flush_shell(maker)
      assert {:error, text} = tool.("update_scheduled_task", update.("Broader"))
      assert text =~ "runtime_mode_escalation_denied"
      assert {:error, text} = tool.("run_scheduled_task_now", %{"taskId" => id})
      assert text =~ "Scheduled task"

      assert {:ok, %{"deleted" => true}} =
               tool.("delete_scheduled_task", %{"scheduledTaskId" => id})

      assert [] = ids.(tool)
    end

    test "is left by a deleted project as a task made in the app is", %{args: args} do
      Application.delete_env(:hal_c2, :scheduled_tasks_fire)
      {_caller, tool} = caller("wait for it")
      {:ok, %{"task" => %{"id" => agents}}} = tool.("schedule_task", args)

      {:ok, %{"task" => %{"id" => apps}}} =
        args
        |> Map.merge(%{"title" => "App", "enabled" => true, "runtimeMode" => "full-access"})
        |> Map.merge(%{
          "interactionMode" => "default",
          "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
        })
        |> HalC2.ScheduledTasks.upsert()

      {:ok, _} =
        HalC2.Projects.mutate(%{"type" => "project.delete", "projectId" => "project-other"})

      :ok = HalC2.Streams.flush_shell("project-other")

      [left, right] =
        for id <- [agents, apps] do
          HalC2.ScheduledTasks.run_now(%{"id" => id})
          {:ok, %{"tasks" => tasks}} = HalC2.ScheduledTasks.list()

          tasks
          |> Enum.find(&(&1["id"] == id))
          |> Map.take(~w(enabled lastRunStatus lastRunError))
        end

      assert left == right

      # Its maker still finds it and takes it back.
      assert {:ok, %{"tasks" => [%{"id" => ^agents}]}} = tool.("list_scheduled_tasks", %{})

      assert {:ok, %{"deleted" => true}} =
               tool.("delete_scheduled_task", %{"scheduledTaskId" => agents})
    end

    test "is refused when bound to the caller, in no project, or for a kept agent", %{args: args} do
      {caller, tool} = caller("wait for it")

      for {passed, said} <- [
            {%{"bindToCurrentThread" => true}, "cannot post into this thread"},
            {%{"freshSession" => true}, "freshSession needs a task bound to this thread"},
            {%{"projectId" => "project-nowhere"}, "The project was not found."}
          ] do
        assert {:error, text} = tool.("schedule_task", Map.merge(args, passed))
        assert text =~ said
      end

      mark = %{"id" => "notes", "kind" => "run", "sandboxed" => true}

      {:ok, _} =
        HalC2.Streams.commit(caller, :thread, [{"thread", caller, %{"s" => %{"plugin" => mark}}}])

      :ok = HalC2.Streams.flush_shell(caller)
      assert {:error, text} = tool.("schedule_task", args)
      assert text =~ "in its own project only"
      assert {:ok, %{"tasks" => []}} = HalC2.ScheduledTasks.list()

      # Its own project named is the same as none.
      assert {:ok, %{"task" => %{"threadId" => ^caller}}} =
               tool.("schedule_task", %{args | "projectId" => @project})
    end
  end

  # Runs `fun` in a traced process: its result, and what it saved a scheduled task with.
  defp traced_upsert(fun) do
    task =
      Task.async(fn ->
        receive do
          :go -> fun.()
        after
          5_000 -> flunk("The trace never started.")
        end
      end)

    HalC2.Test.CallTrace.calls({HalC2.ScheduledTasks, :upsert, 1}, [[:_]], task.pid)
    send(task.pid, :go)
    result = Task.await(task, 10_000)
    pid = task.pid
    assert_receive {:trace, ^pid, :call, {_, :upsert, [input]}}, 5_000
    {result, input}
  end

  defp caller(text, overrides \\ %{}) do
    thread_id = launch(text, overrides)
    await_statuses(thread_id, ["running"])
    await_row(thread_id)
    {thread_id, tool(thread_id)}
  end

  defp tool(thread_id, instance \\ "codex") do
    %{authorization: auth} = HalC2.Mcp.server(thread_id, instance)
    &tool_as(auth, &1, &2)
  end

  defp tool_as(auth, name, arguments, meta \\ %{}) do
    request = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => name, "arguments" => arguments, "_meta" => meta}
    }

    case HalC2.Mcp.handle(auth, JSON.encode!(request)) do
      {200, %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}}} ->
        {:error, text}

      {200, %{"result" => %{"structuredContent" => result}}} ->
        {:ok, result}
    end
  end

  defp launch(text, overrides \\ %{}, opts \\ []) do
    thread_id = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)

    {:ok, _} =
      Orchestration.launch_thread(
        Map.merge(
          %{
            "commandId" => "cmd-#{thread_id}",
            "threadId" => thread_id,
            "projectId" => @project,
            "title" => "Caller",
            "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
            "runtimeMode" => "full-access",
            "interactionMode" => "default",
            "workspaceStrategy" => %{"type" => "root"},
            "initialMessage" => %{
              "messageId" => "msg-#{thread_id}",
              "text" => text,
              "attachments" => []
            }
          },
          overrides
        ),
        opts
      )

    thread_id
  end

  defp await_row(id) do
    unless HalC2.Shell.row(node(), id) do
      receive do
        {:hal_c2_shell, _} -> await_row(id)
      after
        HalC2.Test.Wait.ms() -> flunk("no sidebar row for #{id}")
      end
    end
  end

  defp current(thread_id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))

  defp message(state, run), do: StreamState.get(state, "message")[run["userMessageId"]]

  defp runs(state), do: state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

  # Waits until the thread's runs, in order, have these statuses.
  # Subscribes once: each subscription sends the thread's state, so one per look would
  # answer itself forever.
  defp await_statuses(thread_id, statuses) do
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)
    statuses(thread_id, statuses)
  end

  defp statuses(thread_id, statuses) do
    state = current(thread_id)

    if Enum.map(runs(state), & &1["status"]) == statuses do
      state
    else
      receive do
        {:hal_c2_stream, ^thread_id, _} -> statuses(thread_id, statuses)
      after
        HalC2.Test.Wait.ms() ->
          flunk(
            "runs never reached #{inspect(statuses)}: #{inspect(Enum.map(runs(state), & &1["status"]))}"
          )
      end
    end
  end

  defp await_request(thread_id) do
    case thread_id |> current() |> StreamState.list("runtime-request") do
      [%{"status" => "pending"} = request] ->
        request

      _ ->
        receive do
          {:hal_c2_stream, ^thread_id, _} -> await_request(thread_id)
        after
          HalC2.Test.Wait.ms() -> flunk("no pending request")
        end
    end
  end
end
