defmodule HalC2.LocalServersTest do
  # The servers a thread started: who started each, what is sent to them and how one is
  # stopped. The scenarios are in features/preview/surfaces.feature. The listeners are the
  # test's own, never the ones this machine has.
  use ExUnit.Case, async: false

  alias HalC2.LocalServers
  alias HalC2.LocalServers.Host
  alias HalC2.LocalServers.Owner
  alias HalC2.LocalServers.Stop
  alias HalC2.Subprocess
  alias HalC2.Test.FakeHost
  alias HalC2.Test.FakeServer

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    home = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :local_servers_stop_ms, 200)
    listen([])

    on_exit(fn ->
      FakeHost.stop()
      Application.put_env(:hal_c2, :home, home)

      for key <- ~w(local_servers_stop_ms local_servers_listeners local_servers_probe os_type)a,
          do: Application.delete_env(:hal_c2, key)
    end)

    start_supervised!(LocalServers)
    :ok
  end

  defp listen(entries), do: Application.put_env(:hal_c2, :local_servers_listeners, entries)

  # A server that says what it receives, started with `env` by a shell that has ended.
  defp server(env, flags \\ []) do
    server = FakeServer.open()
    command = FakeServer.command(server, flags) <> " >/dev/null 2>&1 &"
    {"", 0} = System.cmd("sh", ["-c", command], env: env)
    server = FakeServer.await(server, if("--worker" in flags, do: 2, else: 1))
    Map.put(server, :entries, for(p <- server.processes, do: {p.port, p.pid, "python3", false}))
  end

  defp scan do
    send(LocalServers, :scan)
    :sys.get_state(LocalServers).base["servers"]
  end

  defp stop(server, change \\ %{}) do
    Stop.request(
      Map.merge(
        Map.take(server, ~w(threadId port pid processStart)),
        change
      )
    )
  end

  # What a client that saw the fake machine's `pid` on 5173 names.
  defp seen(pid) do
    start = FakeHost.now().processes[pid].started
    %{"threadId" => "t1", "port" => 5173, "pid" => pid, "processStart" => start}
  end

  defp refused(reply) do
    assert {:error, %{"_tag" => "PreviewStopLocalServerError", "reason" => reason}} = reply
    reason
  end

  # The MC's scan asks the listeners of this VM for a page, a test's own end among them.
  test "a fake server is awaited past connections that are not its own" do
    server = FakeServer.open()
    connect = fn -> :gen_tcp.connect({127, 0, 0, 1}, server.control, [:binary]) end
    {:ok, page} = connect.()
    :ok = :gen_tcp.send(page, "GET / HTTP/1.1\r\nhost: localhost\r\n\r\n")
    {:ok, silent} = connect.()
    :ok = :gen_tcp.close(silent)

    {"", 0} = System.cmd("sh", ["-c", FakeServer.command(server) <> " >/dev/null 2>&1 &"])
    assert %{processes: [%{pid: pid}]} = FakeServer.await(server)
    assert is_integer(pid)
  end

  # --- what is sent to a listener --------------------------------------------------------

  test "a thread's server that appears while someone watches is sent nothing" do
    {:ok, %{"servers" => []}} = LocalServers.subscribe(self())
    assert scan() == []
    server = server([Owner.env("t1")])
    listen(server.entries)
    # Named as a configured address too, which is asked for a page otherwise.
    url = "http://localhost:#{server.port}/app"
    {:ok, _} = LocalServers.subscribe_urls(self(), [url], :named)

    port = server.port
    assert [%{"threadId" => "t1", "port" => ^port}] = scan()
    assert_receive {:hal_c2_watched, _, {:hal_c2_local_servers, _, %{"servers" => [told]}}}
    assert %{"threadId" => "t1", "port" => ^port, "url" => ^url} = told
    scan()
    assert FakeServer.received(server) == []
  end

  test "a listener no thread started is asked for a page, as before" do
    # This VM, and so what it starts, may itself run under an agent of another MC.
    FakeHost.start()
    server = server([], ["--html"])
    FakeHost.add(FakeHost.process(:stranger, ports: [server.port]))
    LocalServers.subscribe(self())
    assert [%{"url" => url} = found] = scan()
    assert url == "http://localhost:#{server.port}"
    refute is_map_key(found, "threadId")
    assert [%{"event" => "connection"}, %{"event" => "data"}] = FakeServer.received(server)
  end

  test "what another MC's thread started is listed without a thread, and sent nothing" do
    {name, value} = Owner.env("t1")
    [_home, thread] = String.split(value, "/")
    server = server([{name, "0123456789ab/" <> thread}])
    listen(server.entries)
    LocalServers.subscribe(self())
    assert [found] = scan()
    refute is_map_key(found, "threadId")
    assert FakeServer.received(server) == []
    # Not by a client that names the thread both MCs have, either.
    [%{pid: pid}] = server.processes
    named = %{"threadId" => "t1", "processStart" => Host.started([pid])[pid]}
    assert refused(stop(found, named)) == "not_owned"
    assert FakeServer.received(server) == []
  end

  test "a listener whose owner cannot be told is neither asked nor listed" do
    FakeHost.start()
    test = self()
    Application.put_env(:hal_c2, :local_servers_probe, &send(test, {:asked, &1}))
    FakeHost.add(FakeHost.process(:hidden, ports: [6379]))
    LocalServers.subscribe(self())
    assert scan() == []
    refute_received {:asked, _}
  end

  # Found by the property: what was once taken for the agent stayed hidden after it.
  test "a server in its agent's process group is listed once the agent has ended" do
    FakeHost.start()
    agent = FakeHost.add(FakeHost.process({:agent, "t1"}))
    server = FakeHost.process({:server, "t1", nil}, group: agent, ports: [5173])
    FakeHost.add(server)
    LocalServers.subscribe(self())
    assert scan() == []
    FakeHost.change(&FakeHost.drop(&1, agent))
    assert [%{"threadId" => "t1", "port" => 5173}] = scan()
  end

  # --- who started a process -------------------------------------------------------------

  test "a process belongs to a thread on evidence only" do
    FakeHost.start()
    agent = FakeHost.add(FakeHost.process({:agent, "t1"}))
    FakeHost.add(FakeHost.process({:shell, "t2", "term"}))
    add = fn is, opts -> FakeHost.add(FakeHost.process(is, opts)) end

    expected = %{
      add.({:server, "t1", nil}, []) => {:thread, "t1", nil},
      add.({:server, "t2", "term"}, []) => {:thread, "t2", "term"},
      # Started with a clean environment: its scope, then what started it.
      add.({:server, "t1", nil}, known_by: :scope) => {:thread, "t1", nil},
      add.({:server, "t2", "term"}, known_by: :scope) => {:thread, "t2", "term"},
      add.(:stranger, parent: agent) => {:thread, "t1", nil},
      add.(:stranger, scope: "halc2-agent-of-another-mc") => :other,
      # The agent's own program, and what runs in its process group.
      agent => :agent,
      add.({:server, "t1", nil}, group: agent) => :agent,
      add.(:other_mc, parent: agent) => :other,
      add.(:stranger, env: {:ok, ""}) => :other,
      add.(:stranger, []) => :none,
      add.(:hidden, []) => :unknown,
      FakeHost.own() => :none,
      999_999 => :gone
    }

    assert Owner.find(Map.keys(expected), Owner.facts()) == expected
  end

  # Every provider's adapter names its thread as `durable:`, so this holds for them all.
  for durable <- [false, true] do
    test "what a thread's program starts names the thread, durable: #{durable}" do
      Application.put_env(:hal_c2, :durable_programs, unquote(durable))
      on_exit(fn -> Application.put_env(:hal_c2, :durable_programs, false) end)
      {name, value} = Owner.env("t1")
      command = ["sh", "-c", ~s(sh -c 'echo "$#{name}"'; read end)]
      {:ok, sub} = Subprocess.start(command, durable: "t1", env: [{"OTHER", "1"}])
      assert_receive {:subprocess_lines, _, [^value]}, 5_000
      Subprocess.stop(sub)
    end
  end

  # --- the stop --------------------------------------------------------------------------

  test "a stop ends every process of the server, without the service that lists it" do
    server = server([Owner.env("t1")], ["--stubborn", "--worker"])
    listen(server.entries)
    LocalServers.subscribe(self())
    assert [listed] = scan()
    # Its other watchers would wait with it.
    :sys.suspend(LocalServers)
    assert stop(listed) == {:ok, nil}
    :sys.resume(LocalServers)
    for index <- 0..1, do: assert(FakeServer.said(server, index) == [%{"event" => "term"}])
  end

  test "a stop is refused when anything is not as the client saw it" do
    server = server([Owner.env("t1")])
    listen(server.entries)
    LocalServers.subscribe(self())
    assert [listed] = scan()

    assert refused(stop(listed, %{"threadId" => "t2"})) == "not_owned"
    assert refused(stop(listed, %{"processStart" => "earlier"})) == "changed"
    assert refused(stop(listed, %{"pid" => listed["pid"] + 1})) == "changed"
    assert refused(stop(listed, %{"port" => 1})) == "not_listening"
    assert refused(Stop.request(Map.delete(listed, "processStart"))) == "invalid"
    assert FakeServer.received(server) == []
  end

  test "a stop is refused as changed when another process joins the port meanwhile" do
    FakeHost.start()
    process = FakeHost.process({:server, "t1", nil}, ports: [5173])
    named = seen(FakeHost.add(process))
    # Just before the port is read the second time.
    FakeHost.later(4, &FakeHost.put(&1, 9_000, process))

    assert refused(Stop.request(named)) == "changed"
    assert FakeHost.now().signals == []
  end

  test "a stop is refused for the MC, what started it, an agent and a terminal's shell" do
    FakeHost.start()
    agent = FakeHost.add(FakeHost.process({:agent, "t1"}))
    in_group = FakeHost.add(FakeHost.process({:server, "t1", nil}, group: agent))
    shell = FakeHost.add(FakeHost.process({:shell, "t1", "term"}))
    above = FakeHost.now().processes[FakeHost.own()].parent

    for {pid, port} <- Enum.with_index([FakeHost.own(), above, agent, in_group, shell], 4_000) do
      FakeHost.listen(pid, port)
      start = FakeHost.now().processes[pid].started
      named = %{"threadId" => "t1", "port" => port, "pid" => pid, "processStart" => start}
      assert refused(Stop.request(named)) == "protected"
    end

    assert FakeHost.now().signals == []
  end

  test "a process that got the id of one that was asked to stop is not killed" do
    FakeHost.start()
    process = FakeHost.process({:server, "t1", nil}, ports: [5173], term: :reused)
    pid = FakeHost.add(process)
    start = FakeHost.now().processes[pid].started

    assert Stop.request(seen(pid)) == {:ok, nil}

    assert [{:TERM, ^pid, %{started: ^start}, _}] = FakeHost.now().signals
  end

  test "a stop takes what the server started, but no shell, agent or other thread's below it" do
    FakeHost.start()
    server = FakeHost.add(FakeHost.process({:server, "t1", nil}, ports: [5173]))
    below = &FakeHost.add(FakeHost.process(&1, parent: server))
    worker = below.({:server, "t1", nil})
    for is <- [{:shell, "t1", "term"}, {:agent, "t1"}, {:server, "t2", nil}], do: below.(is)

    assert Stop.request(seen(server)) == {:ok, nil}
    assert [{:TERM, ^server, _, _}, {:TERM, ^worker, _, _}] = FakeHost.now().signals
  end

  test "a stop ends what only its parent showed to be the thread's, though that ends first" do
    FakeHost.start()
    server = FakeHost.add(FakeHost.process({:server, "t1", nil}, ports: [5173]))
    hidden = [parent: server, known_by: :parent, env: :hidden, term: :ignores]
    worker = FakeHost.add(FakeHost.process({:server, "t1", nil}, hidden))

    assert Stop.request(seen(server)) == {:ok, nil}
    refute is_map_key(FakeHost.now().processes, worker)
    signals = for {name, pid, _, _} <- FakeHost.now().signals, do: {name, pid}
    assert signals == [{:TERM, server}, {:TERM, worker}, {:KILL, worker}]
  end

  test "an agent that gets a process id of the server is never signalled, whenever it does" do
    Application.put_env(:hal_c2, :local_servers_stop_ms, 0)

    for look <- 1..25, taken <- [:first, :second] do
      FakeHost.stop()
      FakeHost.start()
      process = FakeHost.process({:server, "t1", nil}, ports: [5173], term: :ignores)
      [first, second] = for _ <- 1..2, do: FakeHost.add(process)
      pid = if taken == :first, do: first, else: second
      named = seen(first)
      agent = FakeHost.process({:agent, "t1"}, ports: [5173])
      FakeHost.later(look, &FakeHost.put(&1, pid, agent))
      Stop.request(named)

      reached = for {_, _, process, _} <- FakeHost.now().signals, do: process.is
      assert {look, taken, Enum.uniq(reached) -- [{:server, "t1", nil}]} == {look, taken, []}
    end
  end

  test "Windows lists what serves pages, tells no owner and refuses a stop" do
    FakeHost.start()
    Application.put_env(:hal_c2, :os_type, {:win32, :nt})
    Application.put_env(:hal_c2, :local_servers_probe, fn _ -> "http" end)
    pid = FakeHost.add(FakeHost.process({:server, "t1", nil}, ports: [5173]))
    LocalServers.subscribe(self())
    assert [%{"port" => 5173, "pid" => ^pid} = found] = scan()
    refute is_map_key(found, "threadId")
    assert refused(stop(found, %{"threadId" => "t1", "processStart" => "s"})) == "unsupported"
    assert FakeHost.now().signals == []
  end

  # --- what the system says --------------------------------------------------------------

  test "an environment is read from /proc, but not from what a program wrote over it" do
    name = Owner.name()
    assert Host.parse_environ("A=1\0#{name}=home/dDE\0B=\0") == {:ok, "home/dDE"}
    assert Host.parse_environ("A=1\0B=two words\0") == {:ok, nil}
    assert Host.parse_environ("postgres: checkpointer\0\0\0") == :hidden
    assert Host.parse_environ("") == :hidden
  end

  test "macOS' ps gives environments and starts" do
    name = Owner.name()

    out = """
      12 node server.js #{name}=in/args PATH=/bin #{name}=home/dDE
     345 vite --port 5173 PATH=/bin HOME=/Users/me
    6789 /usr/bin/python3 -m http.server
    """

    assert Host.parse_ps_env(out) == %{
             12 => {:ok, "home/dDE"},
             345 => {:ok, nil},
             6789 => :hidden
           }

    out = """
      12 S+      12 Tue Dec 22 10:11:12 2026
     345 Z       12 Tue Dec 22 10:11:13 2026
    """

    assert Host.parse_ps_started(out) == %{12 => "Tue Dec 22 10:11:12 2026"}
  end
end
