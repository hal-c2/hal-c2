defmodule HalC2.AgentSandboxRefusalsTest do
  # The hosts the agent sandbox refuses a thread's agent, shown in the thread with a way
  # to allow them (#1997, `HalC2.AgentSandbox.Refusals`): a refusal by the allowlist on
  # the thread's own listener is one notice per host and turn, a host that could not be
  # reached is none, and Allow adds the host to the project's allowed hosts.
  use ExUnit.Case, async: false

  alias HalC2.AgentSandbox.{Proxy, Refusals}
  alias HalC2.{Orchestration, StreamState}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)

    # A socket path must fit in 108 bytes, even with a long external TMPDIR.
    sockets =
      Path.join(
        System.get_env("XDG_RUNTIME_DIR") || System.tmp_dir!(),
        "r#{System.unique_integer([:positive])}"
      )

    Application.put_env(:hal_c2, :agent_sandbox_socket_dir, sockets)

    on_exit(fn ->
      Application.delete_env(:hal_c2, :agent_sandbox_socket_dir)
      File.rm_rf!(sockets)
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Settings)

    thread_id = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => thread_id,
        "projectId" => "shop",
        "title" => "Sandboxed",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => dir
      })

    %{thread_id: thread_id}
  end

  # The listeners are Unix sockets on Linux.
  @tag skip: :os.type() != {:unix, :linux}
  test "a host the allowlist refuses shows once in the turn; one that cannot be reached does not",
       %{thread_id: thread_id} do
    run(thread_id, "run-1", "running")
    start_supervised!(Proxy)
    # Port 1 on the loopback refuses every connection.
    {:ok, %{socket: socket}} = Proxy.listen(["127.0.0.1:1"], thread_id)

    assert ask(socket, "127.0.0.1:1") =~ "HTTP/1.1 502"

    # A looping agent asks again and again: the turn shows the host once.
    for _ <- 1..3, do: assert(ask(socket, "Example.com:443") =~ "HTTP/1.1 403")
    assert ask(socket, "example.com:8443") =~ "HTTP/1.1 403"

    [notice, other] = await_notices(thread_id, 2)
    assert notice["sandboxHost"] == "example.com"
    assert notice["runId"] == "run-1"
    assert notice["actions"] == ["allowHost"]
    assert notice["message"] == "The agent sandbox refused example.com"
    assert other["sandboxHost"] == "example.com:8443"
  end

  test "the same host refused in the next turn shows again, in that turn",
       %{thread_id: thread_id} do
    run(thread_id, "run-1", "completed")
    :ok = Refusals.record(thread_id, "example.com", 443)
    :ok = Refusals.record(thread_id, "example.com", 443)
    run(thread_id, "run-2", "running")
    :ok = Refusals.record(thread_id, "example.com.", 443)

    assert notices(thread_id) |> Enum.map(& &1["runId"]) |> Enum.sort() == ["run-1", "run-2"]
  end

  test "a refusal in a thread that has run no turn, or does not exist, shows nowhere",
       %{thread_id: thread_id} do
    assert Refusals.record(thread_id, "example.com", 443) == :ok
    assert Refusals.record("nowhere", "example.com", 443) == :ok
    assert notices(thread_id) == []
  end

  test "Allow adds the host to the project's allowed hosts and marks the notices allowed",
       %{thread_id: thread_id} do
    # The project inherits the environment's list until it has its own.
    {:ok, _} =
      HalC2.Settings.update(&Map.put(&1, "agentSandboxAllowedHosts", ["registry.test"]))

    run(thread_id, "run-1", "completed")
    :ok = Refusals.record(thread_id, "example.com", 443)
    run(thread_id, "run-2", "running")
    :ok = Refusals.record(thread_id, "example.com", 443)
    [first | _] = notices(thread_id)

    assert {:ok, _} =
             Orchestration.dispatch(%{
               "type" => "sandbox-host.allow",
               "threadId" => thread_id,
               "itemId" => first["id"]
             })

    assert HalC2.Settings.for_project("shop")["agentSandboxAllowedHosts"] ==
             ["registry.test", "example.com"]

    assert HalC2.Settings.settings()["agentSandboxAllowedHosts"] == ["registry.test"]

    for notice <- notices(thread_id) do
      assert notice["allowed"] == true

      assert notice["message"] ==
               "Allowed example.com for this project, from the thread's next turn"
    end

    # Allowing it again changes nothing.
    assert {:ok, _} =
             Orchestration.dispatch(%{
               "type" => "sandbox-host.allow",
               "threadId" => thread_id,
               "itemId" => first["id"]
             })

    assert HalC2.Settings.for_project("shop")["agentSandboxAllowedHosts"] ==
             ["registry.test", "example.com"]
  end

  test "Allow is refused for anything but a refused host's notice", %{thread_id: thread_id} do
    assert {:error, "This thread has no such refused host."} =
             Orchestration.dispatch(%{
               "type" => "sandbox-host.allow",
               "threadId" => thread_id,
               "itemId" => "turn-item:nothing"
             })

    assert HalC2.Settings.for_project("shop")["agentSandboxAllowedHosts"] == nil
  end

  test "Allow in a thread whose row names no project says so", %{thread_id: thread_id} do
    run(thread_id, "run-1", "running")
    :ok = Refusals.record(thread_id, "example.com", 443)
    [notice] = notices(thread_id)

    :ok =
      HalC2.Streams.transact(thread_id, :thread, fn stream ->
        {[Orchestration.upsert(stream, "thread", thread_id, &Map.put(&1, "projectId", nil))], :ok}
      end)

    assert {:error, "This thread belongs to no project."} =
             Refusals.allow(thread_id, notice["id"])
  end

  # The listeners are Unix sockets on Linux.
  @tag skip: :os.type() != {:unix, :linux}
  test "a thread's listener closes when its runtime stops, and not while a durable program uses it",
       %{thread_id: thread_id} do
    start_supervised!(Proxy)
    hosts = ["example.com"]

    # The turn asks for the listener from a process of its own, which ends at once; the
    # runtime launching the agent asks again and holds it.
    {:ok, %{socket: socket}} = Task.await(Task.async(fn -> Proxy.listen(hosts, thread_id) end))
    released(nil)
    refute File.exists?(socket)

    runtime = runtime(hosts, thread_id)
    assert File.exists?(socket)
    stop(runtime)
    refute File.exists?(socket)
    refute File.exists?(Path.dirname(socket))

    # A durable program going out through it keeps it past its runtime, until its folder goes.
    runtime = runtime(hosts, thread_id)
    durable = Path.join(HalC2.Subprocess.Durable.root(), "d1")
    File.mkdir_p!(durable)
    :ok = Proxy.used_by(durable, hosts, thread_id)

    stop(runtime)
    assert File.exists?(socket)

    File.rm_rf!(durable)
    :ok = Proxy.durable_gone()
    released(nil)
    refute File.exists?(socket)
  end

  test "a refused IP literal shows without an Allow the allowed hosts could not hold",
       %{thread_id: thread_id} do
    run(thread_id, "run-1", "running")
    :ok = Refusals.record(thread_id, "::1", 8080)
    assert [%{"sandboxHost" => "::1:8080"} = notice] = notices(thread_id)
    refute Map.has_key?(notice, "actions")
  end

  defp run(thread_id, run_id, status) do
    :ok =
      HalC2.Streams.transact(thread_id, :thread, fn stream ->
        ordinal = Orchestration.next_ordinal(stream)

        run = %{
          "id" => run_id,
          "threadId" => thread_id,
          "status" => status,
          "ordinal" => ordinal,
          "rootNodeId" => nil,
          "providerThreadId" => nil
        }

        others =
          for %{"id" => id, "status" => "running"} <- StreamState.list(stream, "run"),
              change =
                Orchestration.upsert(stream, "run", id, &Map.put(&1, "status", "completed")),
              do: change

        {[Orchestration.create("run", run_id, run) | others], :ok}
      end)
  end

  # A runtime: a process that asked for the listener and lives until stopped.
  defp runtime(hosts, thread_id) do
    test = self()

    pid =
      spawn(fn ->
        {:ok, _} = Proxy.listen(hosts, thread_id)
        send(test, :listening)
        receive do: (:stop -> :ok)
      end)

    receive do: (:listening -> pid)
  end

  defp stop(pid) do
    ref = Process.monitor(pid)
    send(pid, :stop)
    receive do: ({:DOWN, ^ref, :process, _, _} -> :ok)
    released(pid)
  end

  # Until the proxy has seen `pid` end (any ended holder, with nil).
  defp released(pid) do
    holders = :sys.get_state(Proxy).holders

    if Enum.any?(Map.keys(holders), &(&1 == pid or (pid == nil and not Process.alive?(&1)))),
      do: released(pid),
      else: :ok
  end

  defp notices(thread_id) do
    HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))
    |> StreamState.list("turn-item")
    |> Enum.filter(&Map.has_key?(&1, "sandboxHost"))
    |> Enum.sort_by(& &1["ordinal"])
  end

  defp await_notices(thread_id, count) do
    case notices(thread_id) do
      notices when length(notices) >= count ->
        notices

      _ ->
        receive do
          {:hal_c2_stream, ^thread_id, _} -> await_notices(thread_id, count)
        after
          5_000 -> flunk("the thread showed #{inspect(notices(thread_id))}")
        end
    end
  end

  # What the listener at `path` answers a CONNECT to `target`, read until it closes.
  defp ask(path, target) do
    {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false], 5_000)
    :ok = :gen_tcp.send(socket, "CONNECT #{target} HTTP/1.1\r\n\r\n")
    reply = read_all(socket, "")
    :gen_tcp.close(socket)
    reply
  end

  defp read_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, data} -> read_all(socket, acc <> data)
      {:error, _closed} -> acc
    end
  end
end
