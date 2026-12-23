defmodule HalC2.McpWaitingUpgradeTest do
  @moduledoc """
  Verifies that long-lived MCP waits (`delegate_task` with `mode: "wait"`,
  `hal_c2_thread_wait` and `hal_c2_project_clone`) hold zero frames of `HalC2.Web.Entry`, `HalC2.Web.Router`,
  `HalC2.Mcp`, `HalC2.Mcp.Tools`, or `HalC2.Orchestration.Delegation` while waiting,
  so two consecutive code reloads can `soft_purge` every module without touching
  the in-flight HTTP request or direct caller.
  """

  use ExUnit.Case, async: false

  alias HalC2.Flows
  alias HalC2.Flows.Run
  alias HalC2.Orchestration.Delegation
  alias HalC2.Streams
  alias HalC2.Test.CloneGate
  alias HalC2.Test.PeerEnv

  @moduletag :tmp_dir
  @moduletag capture_log: true

  @wait 10_000
  @project "project-mcp-upgrade"
  @modules [
    HalC2.Web.Entry,
    HalC2.Web.Router,
    HalC2.Mcp,
    HalC2.Mcp.Tools,
    HalC2.Orchestration.Delegation
  ]
  @flow_modules [
    HalC2.Web.Entry,
    HalC2.Web.Router,
    HalC2.Mcp,
    HalC2.Mcp.Tools,
    HalC2.Flows,
    HalC2.Flows.Live,
    HalC2.Flows.Run
  ]

  # Stub effects runner so delegated turns stay running until the test commits their end.
  defmodule EffectsStub do
    use GenServer

    def start_link(_),
      do: GenServer.start_link(__MODULE__, nil, name: HalC2.Orchestration.Effects)

    def child_spec(arg), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [arg]}}

    @impl true
    def init(nil), do: {:ok, nil}

    @impl true
    def handle_call(_req, _from, state), do: {:reply, :ok, state}
  end

  setup %{tmp_dir: dir} do
    unless Node.alive?() do
      {_, 0} = System.cmd("epmd", ["-daemon"])

      {:ok, _} =
        Node.start(
          :"hal_c2_mcp_upgrade#{System.unique_integer([:positive])}@127.0.0.1",
          :longnames
        )
    end

    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)

    {_, 0} =
      System.cmd("git", ~w(-c user.name=t -c user.email=t@t commit -q --allow-empty -m init),
        cd: work
      )

    Application.put_env(:hal_c2, :home, dir)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(Streams)
    start_supervised!({Registry, keys: :duplicate, name: Delegation.Waits})
    start_supervised!(HalC2.Shell)
    start_supervised!(EffectsStub)
    start_supervised!(HalC2.Mcp)

    server =
      start_supervised!(
        {Bandit, plug: HalC2.Web.Entry, ip: :loopback, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => @project,
        "title" => "Upgrade",
        "workspaceRoot" => work
      })

    await_row(@project)
    %{url: "http://127.0.0.1:#{port}/mcp", work: work}
  end

  test "POST /mcp delegate_task mode: wait survives two reloads and soft_purges all modules",
       %{url: url, work: work} do
    parent = "thread-parent-#{System.unique_integer([:positive])}"
    seed_thread(parent, work, "running")
    %{authorization: auth} = HalC2.Mcp.server(parent, "codex")

    req_id = "req-#{System.unique_integer([:positive])}"

    request =
      Task.async(fn ->
        post_mcp(url, auth, %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{
            "name" => "delegate_task",
            "arguments" => %{
              "task" => "Check the build",
              "mode" => "wait",
              "timeoutMs" => 15_000,
              "clientRequestId" => req_id
            }
          }
        })
      end)

    {task_id, child_id, conn_pid} = await_delegation_wait(parent)
    assert_in_pump(conn_pid)

    assert_two_reloads(@modules, conn_pid, fn ->
      commit_note(child_id, "still working")
      # Let the waiting connection process handle the non-terminal stream event and re-enter Pump.
      assert_in_pump(conn_pid)
    end)

    # Settle the delegated child task so the waiting HTTP request completes.
    settle_task(parent, task_id, child_id, "all green")

    {200, headers, body} = Task.await(request, @wait)
    assert header(headers, "cache-control") == "no-store"

    answer = JSON.decode!(body)["result"]["structuredContent"]
    assert answer["taskId"] == task_id
    assert answer["status"] == "completed"
    assert Registry.lookup(Delegation.Waits, task_id) == []
  end

  test "POST /mcp hal_c2_thread_wait survives two reloads and soft_purges all modules",
       %{url: url, work: work} do
    caller = "thread-caller-#{System.unique_integer([:positive])}"
    target = "thread-target-#{System.unique_integer([:positive])}"
    seed_thread(caller, work, "running")
    run_id = seed_thread(target, work, "running")
    %{authorization: auth} = HalC2.Mcp.server(caller, "codex")

    before_subs = stream_subscribers(target)

    request =
      Task.async(fn ->
        post_mcp(url, auth, %{
          "jsonrpc" => "2.0",
          "id" => 2,
          "method" => "tools/call",
          "params" => %{
            "name" => "hal_c2_thread_wait",
            "arguments" => %{"threadId" => target, "runId" => run_id, "timeoutMs" => 15_000}
          }
        })
      end)

    conn_pid = await_new_subscriber(target, before_subs)
    assert_in_pump(conn_pid)

    assert_two_reloads(@modules, conn_pid, fn ->
      commit_note(target, "mid-turn progress")
      assert_in_pump(conn_pid)
    end)

    finish_run(target, run_id)

    {200, headers, body} = Task.await(request, @wait)
    assert header(headers, "cache-control") == "no-store"

    answer = JSON.decode!(body)["result"]["structuredContent"]
    assert answer["threadId"] == target
    assert answer["runId"] == run_id
    assert answer["status"] == "completed"
    assert answer["timedOut"] == false
    refute MapSet.member?(stream_subscribers(target), conn_pid)
  end

  test "POST /mcp hal_c2_project_clone survives two reloads and soft_purges what serves it",
       %{url: url, work: work, tmp_dir: dir} do
    on_exit(CloneGate.git_config(%{"protocol.ext.allow" => "always"}))
    port = CloneGate.listen()
    bare = CloneGate.repo(dir, %{"README.md" => "hi\n"})
    dest = Path.join(dir, "checkout")
    caller = "thread-caller-#{System.unique_integer([:positive])}"
    seed_thread(caller, work, "running")
    %{authorization: auth} = HalC2.Mcp.server(caller, "codex")

    request =
      Task.async(fn ->
        post_mcp(url, auth, %{
          "jsonrpc" => "2.0",
          "id" => 4,
          "method" => "tools/call",
          "params" => %{
            "name" => "hal_c2_project_clone",
            "arguments" => %{
              "remoteUrl" => CloneGate.transport_url(port, "clone", bare),
              "destinationPath" => dest
            }
          }
        })
      end)

    gate = CloneGate.await("clone")
    assert_two_reloads([HalC2.Mcp.Tools.Projects | @modules], nil, fn -> :ok end)
    CloneGate.release(gate, "ok")

    {200, _headers, body} = Task.await(request, @wait)
    assert %{"cwd" => ^dest} = JSON.decode!(body)["result"]["structuredContent"]
  end

  test "direct Delegation.wait/3 survives two reloads and soft_purges Delegation",
       %{work: work} do
    parent = "thread-direct-#{System.unique_integer([:positive])}"
    child = "thread-child-#{System.unique_integer([:positive])}"
    seed_thread(parent, work, "running")
    child_run = seed_thread(child, work, "running")
    task_id = "node:subagent:direct-#{System.unique_integer([:positive])}"
    now = iso_now()

    {:ok, _} =
      Streams.commit(parent, :thread, [
        put("subagent", task_id, %{
          "id" => task_id,
          "parentThreadId" => parent,
          "childThreadId" => child,
          "childRunId" => child_run,
          "task" => "direct wait",
          "status" => "running",
          "completionWake" => "settled_only",
          "createdAt" => now,
          "updatedAt" => now
        })
      ])

    waiter = Task.async(fn -> Delegation.wait(parent, task_id, 15_000) end)

    [{waiter_pid, _}] =
      await_until(fn -> Registry.lookup(Delegation.Waits, task_id) end, &(&1 != []))

    assert_in_pump(waiter_pid)

    assert_two_reloads([Delegation], waiter_pid, fn ->
      commit_note(child, "still going")
      assert_in_pump(waiter_pid)
    end)

    settle_task(parent, task_id, child, "done")

    assert {:ok, %{"taskId" => ^task_id, "status" => "completed"}} = Task.await(waiter, @wait)
    assert Registry.lookup(Delegation.Waits, task_id) == []
  end

  test "direct Mcp.Tools.run hal_c2_thread_wait (owning-MC erpc entrypoint) survives two reloads",
       %{work: work} do
    caller_id = "thread-erpc-caller-#{System.unique_integer([:positive])}"
    target = "thread-erpc-target-#{System.unique_integer([:positive])}"
    seed_thread(caller_id, work, "running")
    run_id = seed_thread(target, work, "running")
    {"thread", caller_row} = HalC2.Shell.row(node(), caller_id)
    before_subs = stream_subscribers(target)

    waiter =
      Task.async(fn ->
        HalC2.Mcp.Tools.run(
          "hal_c2_thread_wait",
          %{"threadId" => target, "runId" => run_id, "timeoutMs" => 15_000},
          %{thread_id: caller_id, instance: "codex", row: caller_row}
        )
      end)

    waiter_pid = await_new_subscriber(target, before_subs)
    assert_in_pump(waiter_pid)

    assert_two_reloads([HalC2.Mcp.Tools], waiter_pid, fn ->
      commit_note(target, "still running")
      assert_in_pump(waiter_pid)
    end)

    finish_run(target, run_id)

    assert {:ok, %{"threadId" => ^target, "runId" => ^run_id, "status" => "completed"}} =
             Task.await(waiter, @wait)

    refute MapSet.member?(stream_subscribers(target), waiter_pid)
  end

  test "POST /mcp hal_c2_thread_wait for a moved thread parks in HalC2.Pump and survives two reloads",
       %{url: url, work: work, tmp_dir: dir} do
    peer_home = Path.join(dir, "peer-mc")
    peer_work = Path.join(dir, "peer-work")
    File.mkdir_p!(peer_work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: peer_work)

    {:ok, peer, b} =
      :peer.start_link(%{
        name: :"hal_c2_mcp_peer#{System.unique_integer([:positive])}",
        host: ~c"127.0.0.1",
        longnames: true,
        args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      })

    on_exit(fn ->
      try do
        :peer.stop(peer)
      catch
        _, _ -> :ok
      end
    end)

    PeerEnv.start_mc(&:erpc.call(b, &1, &2, &3), start_mc: true, home: peer_home, port: 0)

    caller = "thread-remote-caller-#{System.unique_integer([:positive])}"
    target = "thread-remote-target-#{System.unique_integer([:positive])}"
    seed_thread(caller, work, "running")
    run_id = seed_remote_thread(b, target, peer_work, "running")
    seed_moved_thread(target, work, b)

    %{authorization: auth} = HalC2.Mcp.server(caller, "codex")
    before_pump = pump_processes()
    before_remote_subs = remote_stream_subscribers(b, target)

    http =
      Task.async(fn ->
        post_mcp(url, auth, %{
          "jsonrpc" => "2.0",
          "id" => 3,
          "method" => "tools/call",
          "params" => %{
            "name" => "hal_c2_thread_wait",
            "arguments" => %{"threadId" => target, "runId" => run_id, "timeoutMs" => 15_000}
          }
        })
      end)

    _remote_waiter =
      await_until(
        fn ->
          remote_stream_subscribers(b, target)
          |> MapSet.difference(before_remote_subs)
          |> Enum.at(0)
        end,
        &is_pid/1
      )

    waiter_pid =
      await_until(
        fn ->
          pump_processes()
          |> MapSet.difference(before_pump)
          |> Enum.at(0)
        end,
        &is_pid/1
      )

    assert_in_pump(waiter_pid)

    assert_two_reloads(@modules, waiter_pid, fn ->
      # Unrelated :DOWN messages are ignored by :erpc.check_response and return to Pump.
      send(waiter_pid, {:DOWN, make_ref(), :process, self(), :noproc})
      assert_in_pump(waiter_pid)
    end)

    finish_remote_run(b, target, run_id)

    {200, _headers, body} = Task.await(http, @wait)
    decoded = JSON.decode!(body)
    refute decoded["result"]["isError"]

    payload = JSON.decode!(hd(decoded["result"]["content"])["text"])
    assert payload["threadId"] == target
    assert payload["runId"] == run_id
    assert payload["status"] == "completed"
    assert payload["timedOut"] == false
  end

  test "cross-MC hal_c2_thread_wait returns thread_unreachable when the owning MC is down",
       %{work: work} do
    caller = "thread-down-caller-#{System.unique_integer([:positive])}"
    target = "thread-down-target-#{System.unique_integer([:positive])}"
    seed_thread(caller, work, "running")
    seed_moved_thread(target, work, :"hal_c2_missing_mc@127.0.0.1")

    assert {:error, "thread_unreachable", message} =
             HalC2.Mcp.Tools.call(
               "hal_c2_thread_wait",
               %{"threadId" => target, "timeoutMs" => 5_000},
               %{thread_id: caller, instance: "codex"}
             )

    assert message =~ "unreachable"
  end

  test "POST /mcp flow-offered tool parks in HalC2.Pump and survives two reloads and soft_purges all modules",
       %{url: url, work: work} do
    {flow_id, proposal} = start_proposal_tool_flow("approve_release")
    caller = "thread-flow-caller-#{System.unique_integer([:positive])}"
    seed_thread(caller, work, "running")
    %{authorization: auth} = HalC2.Mcp.server(caller, "codex")

    before_pump = pump_processes()

    request =
      Task.async(fn ->
        post_mcp(url, auth, %{
          "jsonrpc" => "2.0",
          "id" => 10,
          "method" => "tools/call",
          "params" => %{
            "name" => "approve_release",
            "arguments" => %{"item" => "v1.2"}
          }
        })
      end)

    run_id = await_proposal_run(flow_id)
    [{run_pid, _}] = Registry.lookup(Flows.Registry, {:run, flow_id, run_id})
    hibernated(run_pid)

    conn_pid =
      await_until(
        fn ->
          pump_processes()
          |> MapSet.difference(before_pump)
          |> Enum.at(0)
        end,
        &is_pid/1
      )

    assert_in_pump(conn_pid)

    {:current_stacktrace, frames} = Process.info(conn_pid, :current_stacktrace)
    frame_modules = MapSet.new(frames, &elem(&1, 0))

    for mod <- @flow_modules do
      refute MapSet.member?(frame_modules, mod),
             "Expected zero frames of #{inspect(mod)} on waiting connection, got: #{inspect(frames)}"
    end

    assert_two_reloads(@flow_modules, conn_pid, fn ->
      # Unrelated flow call / monitor messages are ignored and re-arm in Pump.
      send(conn_pid, {:hal_c2_flow_call, make_ref(), :ignored})
      send(conn_pid, {:DOWN, make_ref(), :process, self(), :noproc})
      assert_in_pump(conn_pid)
    end)

    assert {:ok, %{}} =
             Flows.decide_run(%{
               "flowId" => flow_id,
               "runId" => run_id,
               "nodeId" => proposal,
               "decision" => "approved"
             })

    {200, headers, body} = Task.await(request, @wait)
    assert header(headers, "cache-control") == "no-store"

    decoded = JSON.decode!(body)
    refute decoded["result"]["isError"]
    assert decoded["result"]["structuredContent"] == %{"answer" => %{"item" => "v1.2"}}
  end

  test "POST /mcp flow-offered tool returns a clean error instead of hanging if Live dies",
       %{url: url, work: work} do
    {flow_id, _proposal} = start_proposal_tool_flow("crash_release")
    caller = "thread-flow-crash-#{System.unique_integer([:positive])}"
    seed_thread(caller, work, "running")
    %{authorization: auth} = HalC2.Mcp.server(caller, "codex")

    before_pump = pump_processes()

    request =
      Task.async(fn ->
        post_mcp(url, auth, %{
          "jsonrpc" => "2.0",
          "id" => 11,
          "method" => "tools/call",
          "params" => %{
            "name" => "crash_release",
            "arguments" => %{"item" => "v1.3"}
          }
        })
      end)

    run_id = await_proposal_run(flow_id)
    [{run_pid, _}] = Registry.lookup(Flows.Registry, {:run, flow_id, run_id})
    hibernated(run_pid)

    conn_pid =
      await_until(
        fn ->
          pump_processes()
          |> MapSet.difference(before_pump)
          |> Enum.at(0)
        end,
        &is_pid/1
      )

    assert_in_pump(conn_pid)

    [{live_pid, _}] = Registry.lookup(Flows.Registry, flow_id)
    Process.exit(live_pid, :kill)

    {200, headers, body} = Task.await(request, @wait)
    assert header(headers, "cache-control") == "no-store"

    decoded = JSON.decode!(body)
    assert decoded["result"]["isError"] == true
    failure = JSON.decode!(hd(decoded["result"]["content"])["text"])
    assert failure["code"] == "flow_failed"
    assert failure["message"] =~ "The flow stopped during this run"
  end

  test "Mcp.Tools.call delegate_task without a binary thread_id returns an error without recursing" do
    assert {:error, "capability_denied", _} = HalC2.Mcp.Tools.call("delegate_task", %{}, %{})

    assert {:error, "capability_denied", _} =
             HalC2.Mcp.Tools.call("delegate_task", %{}, %{thread_id: 123})
  end

  # --- helpers ---------------------------------------------------------------------------

  defp put(kind, id, map), do: {kind, id, %{"s" => map}}

  defp assert_two_reloads(modules, waiting_pid, between) do
    for pass <- 1..2 do
      for module <- modules do
        {^module, binary, file} = :code.get_object_code(module)
        {:module, ^module} = :code.load_binary(module, file, binary)

        old =
          for p <- Process.list(),
              :erlang.check_process_code(p, module),
              do:
                {if(p == waiting_pid, do: {:waiter, p}, else: p),
                 Process.info(p, :current_stacktrace)}

        assert old == [],
               "Pass #{pass}: still on old #{inspect(module)}: #{inspect(old, pretty: true)}"

        assert :code.soft_purge(module),
               "Pass #{pass}: could not soft_purge #{inspect(module)}"
      end

      if pass == 1, do: between.()
    end
  end

  defp assert_in_pump(pid) do
    await_until(
      fn ->
        case Process.info(pid, :current_function) do
          {:current_function, {HalC2.Pump, _, _}} -> true
          _ -> false
        end
      end,
      & &1
    )
  end

  defp post_mcp(url, authorization, payload) do
    {:ok, {{_, status, _}, headers, body}} =
      :httpc.request(
        :post,
        {String.to_charlist(url),
         [
           {~c"authorization", String.to_charlist(authorization)},
           {~c"accept", ~c"application/json"}
         ], ~c"application/json", JSON.encode!(payload)},
        [timeout: @wait],
        body_format: :binary
      )

    {status, headers, body}
  end

  defp header(headers, name) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(to_string(k)) == name, do: to_string(v)
    end)
  end

  defp seed_thread(id, work, run_status) do
    now = iso_now()
    run_id = "run-#{System.unique_integer([:positive])}"

    {:ok, _} =
      Streams.commit(id, :thread, [
        put("thread", id, %{
          "id" => id,
          "projectId" => @project,
          "title" => "Thread #{id}",
          "workspaceRoot" => work,
          "runtimeMode" => "full-access",
          "interactionMode" => "default",
          "modelSelection" => %{
            "provider" => "codex",
            "model" => "gpt-5.4",
            "options" => [%{"provider" => "codex", "model" => "gpt-5.4"}]
          },
          "createdAt" => now,
          "updatedAt" => now
        }),
        put("run", run_id, %{
          "id" => run_id,
          "threadId" => id,
          "ordinal" => 1,
          "status" => run_status,
          "providerInstanceId" => "codex",
          "createdAt" => now,
          "updatedAt" => now
        })
      ])

    await_row(id)
    run_id
  end

  defp commit_note(thread_id, text) do
    id = "msg-#{System.unique_integer([:positive])}"
    now = iso_now()

    {:ok, _} =
      Streams.commit(thread_id, :thread, [
        put("message", id, %{
          "id" => id,
          "role" => "assistant",
          "text" => text,
          "streaming" => true,
          "createdAt" => now,
          "updatedAt" => now
        })
      ])
  end

  defp finish_run(thread_id, run_id) do
    run = Streams.get(thread_id, "run", run_id)

    {:ok, _} =
      Streams.commit(thread_id, :thread, [
        put("run", run_id, Map.merge(run, %{"status" => "completed", "updatedAt" => iso_now()}))
      ])
  end

  defp settle_task(parent, task_id, child_id, text) do
    sub = Streams.get(parent, "subagent", task_id)
    now = iso_now()

    {:ok, _} =
      Streams.commit(parent, :thread, [
        put(
          "subagent",
          task_id,
          Map.merge(sub, %{
            "status" => "completed",
            "result" => text,
            "completedAt" => now,
            "updatedAt" => now
          })
        )
      ])

    for run <- HalC2.StreamState.list(Streams.state(child_id), "run") do
      finish_run(child_id, run["id"])
    end
  end

  defp await_delegation_wait(parent) do
    await_until(
      fn ->
        subs = HalC2.StreamState.list(Streams.state(parent), "subagent")

        Enum.find_value(subs, fn sub ->
          case Registry.lookup(Delegation.Waits, sub["id"]) do
            [{pid, _}] -> {sub["id"], sub["childThreadId"], pid}
            _ -> nil
          end
        end)
      end,
      &(&1 != nil)
    )
  end

  defp pump_processes do
    for p <- Process.list(),
        match?({:current_function, {HalC2.Pump, _, _}}, Process.info(p, :current_function)),
        into: MapSet.new(),
        do: p
  end

  defp seed_moved_thread(id, work, peer_node) do
    now = iso_now()

    {:ok, _} =
      Streams.commit(id, :thread, [
        put("thread", id, %{
          "id" => id,
          "projectId" => @project,
          "title" => "Moved #{id}",
          "workspaceRoot" => work,
          "runtimeMode" => "full-access",
          "interactionMode" => "default",
          "movedTo" => %{"mc" => Atom.to_string(peer_node), "projectId" => @project, "at" => now},
          "createdAt" => now,
          "updatedAt" => now
        })
      ])

    await_row(id)
  end

  defp seed_remote_thread(peer_node, id, work, run_status) do
    now = iso_now()
    run_id = "run-#{System.unique_integer([:positive])}"

    {:ok, _} =
      :erpc.call(peer_node, Streams, :commit, [
        "projects",
        :projects,
        [
          put("project", @project, %{
            "id" => @project,
            "title" => "Remote Project",
            "workspaceRoot" => work,
            "createdAt" => now,
            "updatedAt" => now
          })
        ]
      ])

    {:ok, _} =
      :erpc.call(peer_node, Streams, :commit, [
        id,
        :thread,
        [
          put("thread", id, %{
            "id" => id,
            "projectId" => @project,
            "title" => "Remote #{id}",
            "workspaceRoot" => work,
            "runtimeMode" => "full-access",
            "interactionMode" => "default",
            "createdAt" => now,
            "updatedAt" => now
          }),
          put("run", run_id, %{
            "id" => run_id,
            "threadId" => id,
            "ordinal" => 1,
            "status" => run_status,
            "providerInstanceId" => "codex",
            "createdAt" => now,
            "updatedAt" => now
          })
        ]
      ])

    await_until(
      fn -> :erpc.call(peer_node, HalC2.Shell, :row, [peer_node, id]) end,
      &(&1 != nil)
    )

    run_id
  end

  defp remote_stream_subscribers(peer_node, stream_id) do
    pid = :erpc.call(peer_node, Streams, :ensure, [stream_id])
    %{subscribers: subs} = :erpc.call(peer_node, :sys, :get_state, [pid])
    Map.keys(subs) |> MapSet.new()
  end

  defp finish_remote_run(peer_node, thread_id, run_id) do
    run = :erpc.call(peer_node, Streams, :get, [thread_id, "run", run_id])

    {:ok, _} =
      :erpc.call(peer_node, Streams, :commit, [
        thread_id,
        :thread,
        [
          put("run", run_id, Map.merge(run, %{"status" => "completed", "updatedAt" => iso_now()}))
        ]
      ])
  end

  defp stream_subscribers(stream_id) do
    pid = Streams.ensure(stream_id)
    %{subscribers: subs} = :sys.get_state(pid)
    Map.keys(subs) |> MapSet.new()
  end

  defp await_new_subscriber(stream_id, before) do
    await_until(
      fn ->
        stream_subscribers(stream_id)
        |> MapSet.difference(before)
        |> Enum.at(0)
      end,
      &is_pid/1
    )
  end

  defp await_row(id) do
    unless HalC2.Shell.row(node(), id) do
      receive do
        {:hal_c2_shell, _} -> await_row(id)
      after
        @wait -> flunk("no sidebar row for #{id}")
      end
    end
  end

  defp await_until(fun, pred, deadline \\ System.monotonic_time(:millisecond) + @wait) do
    val = fun.()

    if pred.(val) do
      val
    else
      if System.monotonic_time(:millisecond) >= deadline do
        flunk("Condition not met before timeout; last value: #{inspect(val)}")
      else
        Process.sleep(15)
        await_until(fun, pred, deadline)
      end
    end
  end

  defp iso_now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp start_proposal_tool_flow(tool_name) do
    start_supervised!(HalC2.ScheduledTasks)
    start_supervised!(Flows.Supervisor)

    {:ok, %{"id" => flow_id}} = Flows.create("MCP tool #{tool_name}")

    {:ok, %{"id" => trigger}} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "trigger.mcpTool",
        "position" => %{"x" => 0, "y" => 0}
      })

    {:ok, _} =
      Flows.update_node(%{
        "flowId" => flow_id,
        "nodeId" => trigger,
        "config" => %{"name" => tool_name, "arguments" => ["item"]}
      })

    {:ok, %{"id" => proposal}} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "proposal",
        "position" => %{"x" => 200, "y" => 0}
      })

    {:ok, %{"id" => answer}} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "tool.answer",
        "position" => %{"x" => 400, "y" => 0}
      })

    {:ok, _} =
      Flows.connect(%{
        "flowId" => flow_id,
        "from" => %{"nodeId" => trigger, "port" => "arguments"},
        "to" => %{"nodeId" => proposal, "port" => "value"}
      })

    {:ok, _} =
      Flows.connect(%{
        "flowId" => flow_id,
        "from" => %{"nodeId" => proposal, "port" => "approved"},
        "to" => %{"nodeId" => answer, "port" => "value"}
      })

    {:ok, _} = Flows.set_enabled(flow_id, true)
    {flow_id, proposal}
  end

  defp await_proposal_run(flow_id) do
    stream = Flows.stream_id(flow_id)

    await_until(
      fn ->
        stream
        |> Streams.state()
        |> HalC2.StreamState.list("flowRun")
        |> Enum.find_value(fn run -> if Run.proposal_waits?(run), do: run["id"] end)
      end,
      &is_binary/1
    )
  end

  defp hibernated(pid) do
    await_until(
      fn ->
        Process.info(pid, :current_function) == {:current_function, {:erlang, :hibernate, 3}}
      end,
      & &1
    )
  end
end
