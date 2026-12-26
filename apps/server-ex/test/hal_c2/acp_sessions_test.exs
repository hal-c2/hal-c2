defmodule HalC2.Acp.SessionsTest do
  use ExUnit.Case, async: false

  alias HalC2.Acp.Sessions
  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Test.FakeBwrap

  @moduletag :tmp_dir
  @fake_acp Path.expand("../support/fake_acp.py", __DIR__)

  setup %{tmp_dir: dir} do
    app = Path.join(dir, "app")
    File.mkdir_p!(app)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: app)
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :acp_commands, %{"opencode" => ["python3", "-u", @fake_acp]})
    on_exit(fn -> Application.delete_env(:hal_c2, :acp_commands) end)

    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!({Registry, keys: :unique, name: HalC2.Acp.Registry})
    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})

    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "workspaceRoot" => app
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", _}]}}, HalC2.Test.Wait.ms()
    :ok
  end

  test "sessions list, import once, resume on the first message, and delete" do
    input = %{"instanceId" => "opencode", "projectId" => "p1"}

    assert {:ok, %{"sessions" => [first, second], "canResume" => true, "canDelete" => true}} =
             Sessions.list(input)

    assert %{"sessionId" => "old-1", "title" => "Earlier work", "importedThreadId" => nil} = first
    assert %{"sessionId" => "old/2", "title" => nil} = second

    import = Map.merge(input, %{"sessionId" => "old-1", "title" => "Earlier work"})
    assert {:ok, %{"threadId" => thread_id, "imported" => true}} = Sessions.import(import)

    assert thread_id ==
             "thread:provider:acpRegistry:provider-instance:opencode:native-thread:old-1"

    assert {:ok, %{"threadId" => ^thread_id, "imported" => false}} = Sessions.import(import)

    assert_receive {:hal_c2_shell,
                    {:rows, _, [{^thread_id, {"thread", %{"title" => "Earlier work"}}}]}},
                   HalC2.Test.Wait.ms()

    assert {:ok, %{"sessions" => [%{"importedThreadId" => ^thread_id}, _]}} = Sessions.list(input)

    # The imported thread's first message continues the agent's session.
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => thread_id,
        "messageId" => "m1",
        "text" => "continue",
        "modelSelection" => %{"instanceId" => "opencode", "model" => "fake/one"}
      })

    state = await_run(thread_id)

    assert [%{"nativeThreadRef" => %{"nativeId" => "old-1"}}] =
             StreamState.list(state, "provider-thread")

    # An imported session is deleted with its thread, not on its own.
    assert {:error, %{"reason" => "session_delete_failed"}} =
             Sessions.delete(Map.put(input, "sessionId", "old-1"))

    assert {:ok, %{"deleted" => true}} = Sessions.delete(Map.put(input, "sessionId", "old/2"))
  end

  # hal-c2#3971
  test "the sessions of a folder whose name ends in a space are listed and imported",
       %{tmp_dir: dir} do
    root = Path.join(dir, "app ")
    File.mkdir_p!(root)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: root)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p2",
        "workspaceRoot" => root
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{"p2", _}]}}, HalC2.Test.Wait.ms()
    input = %{"instanceId" => "opencode", "projectId" => "p2"}

    assert {:ok, %{"sessions" => [%{"sessionId" => "old-1", "cwd" => ^root}, _]}} =
             Sessions.list(input)

    assert {:ok, %{"imported" => true}} =
             Sessions.import(Map.merge(input, %{"sessionId" => "old-1", "title" => "Earlier"}))
  end

  # An access flip must not strand the credential a live ACP session was
  # given: the next turn relaunches with the rotated one, and the old agent
  # process is stopped rather than left linked to the runtime.
  test "flipping browser access relaunches the session and stops the old agent" do
    start_supervised!(HalC2.Mcp)
    input = %{"instanceId" => "opencode", "projectId" => "p1"}
    import = Map.merge(input, %{"sessionId" => "old-1", "title" => "Earlier work"})
    assert {:ok, %{"threadId" => thread_id, "imported" => true}} = Sessions.import(import)

    assert_receive {:hal_c2_shell, {:rows, _, [{^thread_id, {"thread", _}}]}},
                   HalC2.Test.Wait.ms()

    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)

    message = fn id, text ->
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => thread_id,
        "messageId" => id,
        "text" => text,
        "modelSelection" => %{"instanceId" => "opencode", "model" => "fake/one"}
      })
    end

    {:ok, _} = message.("m1", "continue")
    await_runs(thread_id, 1)

    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread_id)
    %{conn: old_conn} = :sys.get_state(runtime)
    %{authorization: auth} = HalC2.Mcp.server(thread_id, "opencode")

    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        Map.put(settings, "projectSettingsOverrides", %{
          "p1" => %{"enableAgentBrowserAccess" => false}
        }),
        version
      )

    {:ok, _} = message.("m2", "again")
    await_runs(thread_id, 2)

    %{conn: new_conn} = :sys.get_state(runtime)
    assert new_conn != old_conn
    refute Process.alive?(old_conn)

    ping = JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"})
    assert {401, _} = HalC2.Mcp.handle(auth, ping)
  end

  # A session released without a relaunch (here: its agent process died)
  # closes its MCP-over-ACP bridge instead of leaving it for the next launch.
  test "releasing a session closes its MCP-over-ACP bridge" do
    start_supervised!(HalC2.Mcp)
    input = %{"instanceId" => "opencode", "projectId" => "p1"}
    import = Map.merge(input, %{"sessionId" => "old-1", "title" => "Earlier work"})
    assert {:ok, %{"threadId" => thread_id, "imported" => true}} = Sessions.import(import)

    assert_receive {:hal_c2_shell, {:rows, _, [{^thread_id, {"thread", _}}]}},
                   HalC2.Test.Wait.ms()

    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => thread_id,
        "messageId" => "m1",
        "text" => "continue",
        "modelSelection" => %{"instanceId" => "opencode", "model" => "fake/one"}
      })

    await_runs(thread_id, 1)
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread_id)
    %{conn: conn} = :sys.get_state(runtime)

    {:ok, bridge} =
      HalC2.Mcp.OverAcp.start_link(
        endpoint: HalC2.Mcp.endpoint(),
        authorization: HalC2.Mcp.server(thread_id, "opencode").authorization
      )

    {:ok, _connection} = HalC2.Mcp.OverAcp.connect(bridge, "hal-c2")
    down = Process.monitor(bridge)
    :sys.replace_state(runtime, &%{&1 | mcp_bridge: bridge})

    Process.exit(conn, :kill)
    assert_receive {:DOWN, ^down, :process, ^bridge, _}, 5_000
    assert :sys.get_state(runtime).mcp_bridge == nil
  end

  test "providers and logout go to the agent" do
    input = %{"instanceId" => "opencode", "projectId" => "p1"}

    assert {:ok,
            %{"providers" => [%{"providerId" => "openai", "current" => %{"apiType" => "openai"}}]}} =
             Sessions.providers(input)

    assert {:ok, %{"configured" => true}} =
             Sessions.set_provider(
               Map.merge(input, %{
                 "providerId" => "openai",
                 "apiType" => "openai",
                 "baseUrl" => "https://x"
               })
             )

    assert {:ok, %{"disabled" => true}} =
             Sessions.disable_provider(Map.put(input, "providerId", "openai"))

    assert {:ok, %{"loggedOut" => true}} = Sessions.logout(%{"instanceId" => "opencode"})
  end

  # Main check 50702864003: a probe the MC started after a provider change ran beside
  # the disable's agent, both wrote the fake's state file, and the disable's agent
  # died before answering (`:closed`).
  test "provider calls succeed while other runs of the agent share its state", %{
    tmp_dir: dir
  } do
    state = Path.join(dir, "acp-state.json")

    Application.put_env(:hal_c2, :acp_commands, %{
      "opencode" => ["env", "FAKE_ACP_STATE=#{state}", "python3", "-u", @fake_acp]
    })

    input = %{"instanceId" => "opencode", "projectId" => "p1", "providerId" => "openai"}
    set = Map.merge(input, %{"apiType" => "openai", "baseUrl" => "https://x"})

    calls =
      List.duplicate(
        [
          fn -> Sessions.set_provider(set) end,
          fn -> Sessions.disable_provider(input) end,
          fn -> Sessions.providers(input) end
        ],
        4
      )

    results =
      calls
      |> List.flatten()
      |> Task.async_stream(& &1.(), max_concurrency: 12, timeout: 30_000)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.all?(results, &match?({:ok, _}, &1)), inspect(results)
    # Every run of the agent recorded both of its calls.
    assert length(JSON.decode!(File.read!(state))["calls"]) == 24
  end

  # hal-c2#3362: an agent that dies during a session or provider call says why, as a
  # thread's agent does: how it ended and its last lines, its secrets redacted.
  test "an agent that dies during a call says why, its secrets redacted" do
    dies = ~S"""
    import json, sys
    for line in sys.stdin:
        m = json.loads(line)
        if m.get("method") == "initialize":
            caps = {"providers": {}, "sessionCapabilities": {"list": {}}, "auth": {"logout": {}}}
            print(json.dumps({"jsonrpc": "2.0", "id": m["id"],
                              "result": {"protocolVersion": 1, "agentCapabilities": caps}}), flush=True)
        else:
            sys.stderr.write("panic: refused key sk-ant-api03-AbCdEf_GhIjKlMnOpQr-AA\n")
            sys.stderr.flush()
            sys.exit(2)
    """

    Application.put_env(:hal_c2, :acp_commands, %{"opencode" => ["python3", "-u", "-c", dies]})
    input = %{"instanceId" => "opencode", "projectId" => "p1"}
    ended = "#{HalC2.Acp.label("opencode")} process exited with code 2"
    said = "#{ended}\npanic: refused key [redacted]"

    assert {:error,
            %{
              "reason" => "providers_list_failed",
              "message" => "Could not list ACP providers.",
              "cause" => ^said
            }} = Sessions.providers(input)

    assert {:error, %{"reason" => "session_import_failed", "message" => ^ended, "cause" => ^said}} =
             Sessions.list(input)

    assert {:error, %{"reason" => "logout_failed", "message" => ^ended, "cause" => ^said}} =
             Sessions.logout(%{"instanceId" => "opencode"})

    # The caller's own exits are its own again.
    refute Process.info(self(), :trap_exit) == {:trap_exit, true}
    refute_received {:EXIT, _, _}
  end

  # hal-c2#3993: these start an agent in the project's folder, whose configuration it reads.
  describe "an agent started for a project's sessions and providers" do
    setup %{tmp_dir: dir} do
      log = Path.join(dir, "starts")
      agent = FakeBwrap.logged(["python3", "-u", @fake_acp], log)
      Application.put_env(:hal_c2, :acp_commands, %{"opencode" => agent})
      {:ok, log: log, app: Path.join(dir, "app")}
    end

    @input %{"instanceId" => "opencode", "projectId" => "p1", "providerId" => "openai"}
    @calls [
      list: {&Sessions.list/1, @input, "session_import_failed"},
      delete:
        {&Sessions.delete/1, Map.put(@input, "sessionId", "old/2"), "session_delete_failed"},
      providers: {&Sessions.providers/1, @input, "providers_list_failed"},
      set_provider:
        {&Sessions.set_provider/1,
         Map.merge(@input, %{"apiType" => "openai", "baseUrl" => "https://x"}),
         "provider_configuration_failed"},
      disable_provider: {&Sessions.disable_provider/1, @input, "provider_configuration_failed"}
    ]

    for name <- Keyword.keys(@calls) do
      @tag call: name
      test "#{name} starts it in the project's sandbox", %{call: name, app: app} = ctx do
        {call, input, _} = @calls[name]
        FakeBwrap.sandbox(ctx.tmp_dir, "p1")

        assert {:ok, _} = call.(input)
        assert [%{contained: true}] = FakeBwrap.starts(ctx.log, app)
      end

      @tag call: name
      test "#{name} starts nothing when the sandbox cannot be made", %{call: name} = ctx do
        {call, input, failed} = @calls[name]
        FakeBwrap.sandbox(ctx.tmp_dir, "p1")
        reason = FakeBwrap.missing()

        assert {:error, %{"reason" => ^failed, "message" => ^reason}} = call.(input)
        assert FakeBwrap.starts(ctx.log, ctx.app) == []
      end

      @tag call: name
      test "#{name} leaves an untrusted project's configuration out", %{call: name} = ctx do
        {call, input, _} = @calls[name]

        for trusted <- [true, false] do
          trust(trusted)
          assert {:ok, _} = call.(input)

          assert %{project_config: ^trusted, contained: false} =
                   List.last(FakeBwrap.starts(ctx.log, ctx.app))
        end
      end
    end

    test "Cursor is told that a project is untrusted", ctx do
      agent = FakeBwrap.logged(["python3", "-u", @fake_acp], ctx.log)
      Application.put_env(:hal_c2, :acp_commands, %{"cursor" => agent})

      for trusted <- [true, false] do
        trust(trusted)
        assert {:ok, _} = Sessions.list(%{@input | "instanceId" => "cursor"})
        %{command: command} = List.last(FakeBwrap.starts(ctx.log, ctx.app))
        assert String.ends_with?(command, "--workspace-untrusted") == not trusted
      end
    end

    # A project's folder may lie in the worktree of another project's thread.
    test "it is started as the chosen project asks, not the one around it", ctx do
      thread = "around"
      at = HalC2.Orchestration.Entities.now()

      row =
        %{"threadId" => thread, "projectId" => "p2", "title" => "Around"}
        |> Map.merge(%{"modelSelection" => %{"instanceId" => "codex", "model" => "m"}})
        |> Map.merge(%{"runtimeMode" => "full-access", "interactionMode" => "default"})
        |> HalC2.Orchestration.Entities.thread(at)
        |> Map.put("worktreePath", ctx.tmp_dir)

      patches = [{"thread", thread, HalC2.Patch.diff(nil, row)}]
      :ok = HalC2.Streams.transact(thread, :thread, fn _state -> {patches, :ok} end)

      assert_receive {:hal_c2_shell, {:rows, _, [{^thread, _}]}}, HalC2.Test.Wait.ms()
      assert HalC2.Projects.at(ctx.app) == "p2"
      trust(false)
      FakeBwrap.sandbox(ctx.tmp_dir, "p1")

      assert {:ok, _} = Sessions.list(@input)
      assert [%{contained: true, project_config: false}] = FakeBwrap.starts(ctx.log, ctx.app)
    end

    # Signing out belongs to no project: it starts in a folder that holds none.
    test "signing out needs no sandbox", ctx do
      FakeBwrap.sandbox(ctx.tmp_dir, "p1")
      FakeBwrap.missing()

      assert {:ok, %{"loggedOut" => true}} = Sessions.logout(%{"instanceId" => "opencode"})
      {:ok, scratch} = HalC2.Paths.real(System.tmp_dir!())
      assert [%{contained: false}] = FakeBwrap.starts(ctx.log, scratch)
    end
  end

  defp trust(trusted) do
    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => "p1",
        "trusted" => trusted
      })
  end

  test "an unknown project is refused" do
    assert {:error, %{"reason" => "project_not_found"}} =
             Sessions.list(%{"instanceId" => "opencode", "projectId" => "nope"})
  end

  defp await_runs(thread_id, count) do
    receive do
      {:hal_c2_stream, ^thread_id, _} ->
        state = HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))
        completed = Enum.count(StreamState.list(state, "run"), &(&1["status"] == "completed"))
        if completed >= count, do: state, else: await_runs(thread_id, count)
    after
      10_000 -> flunk("the runs did not complete")
    end
  end

  defp await_run(thread_id) do
    receive do
      {:hal_c2_stream, ^thread_id, _} ->
        state = HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))

        case StreamState.list(state, "run") do
          [%{"status" => "completed"} | _] -> state
          _ -> await_run(thread_id)
        end
    after
      10_000 -> flunk("the run did not complete")
    end
  end
end
