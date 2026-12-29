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

      for key <- ~w(local_servers_stop_ms local_servers_listeners local_servers_probe
                    local_servers_listing_ms os_type)a,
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
    LocalServers.scan()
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

  test "what a terminal's commands started ends, and nothing else of its thread does" do
    FakeHost.start()
    shell = FakeHost.add(FakeHost.process({:shell, "t1", "dev"}))
    server = FakeHost.add(FakeHost.process({:server, "t1", "dev"}, parent: shell, term: :ignores))
    orphan = FakeHost.add(FakeHost.process({:server, "t1", "dev"}))

    for is <- [{:server, "t1", "other"}, {:server, "t1", nil}, {:server, "t2", "dev"}],
        do: FakeHost.add(FakeHost.process(is))

    assert Stop.started_in("t1", "dev") == :ok
    signals = for {name, pid, _, _} <- FakeHost.now().signals, do: {name, pid}
    assert Enum.sort(signals) == [{:KILL, server}, {:TERM, server}, {:TERM, orphan}]
  end

  test "what a closed terminal left ends, and what its new shell started stays" do
    FakeHost.start()
    shell = FakeHost.add(FakeHost.process({:shell, "t1", "dev"}))
    FakeHost.add(FakeHost.process({:server, "t1", "dev"}, parent: shell))
    left = FakeHost.add(FakeHost.process({:server, "t1", "dev"}))

    assert Stop.left_by("t1", "dev") == :ok
    assert [{:TERM, ^left, _, _}] = FakeHost.now().signals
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

  # --- a scan that takes its time or fails -----------------------------------------------

  # Has each listing wait until the test says what it finds: `{:listing, pid}` comes here,
  # and `found/2` goes back.
  defp hold_listings do
    test = self()

    listen(fn ->
      send(test, {:listing, self()})

      receive do
        {:found, what} -> what
      after
        HalC2.Test.Wait.ms() -> exit(:no_listing)
      end
    end)

    Application.put_env(:hal_c2, :local_servers_probe, fn _ -> "http" end)
  end

  defp listing do
    assert_receive {:listing, pid}, 5_000
    pid
  end

  defp found(pid, ports),
    do: send(pid, {:found, for(port <- ports, do: {port, FakeHost.own(), "node", false})})

  defp ports(%{"servers" => servers}), do: Enum.map(servers, & &1["port"])

  defp told(ref) do
    assert_receive {:hal_c2_watched, refs, {:hal_c2_local_servers, _, list}}, 5_000
    assert ref in refs
    ports(list)
  end

  # Waits until everything sent to the service so far was handled.
  defp handled, do: :sys.get_state(LocalServers)

  # The listeners here are no thread's: processes of a made up machine.
  defp nobodys do
    FakeHost.stop()
    FakeHost.start()

    for pid <- [4_000_001 | Enum.to_list(11..21)],
        do: FakeHost.change(&FakeHost.put(&1, pid, FakeHost.process(:stranger)))
  end

  test "a client is answered with the last list while a scan runs, and told what it finds" do
    nobodys()
    hold_listings()
    {:ok, first} = LocalServers.subscribe(self(), :a)
    assert ports(first) == []
    found(listing(), [5173])
    assert told(:a) == [5173]

    LocalServers.rescan()
    slow = listing()
    assert {:ok, last} = LocalServers.subscribe(self(), :b)
    assert ports(last) == [5173]
    found(slow, [5173, 5174])
    assert told(:a) == [5173, 5174]
  end

  test "a scan asked for during one starts when that has finished, once" do
    nobodys()
    hold_listings()
    {:ok, _} = LocalServers.subscribe(self(), :a)
    slow = listing()
    for _ <- 1..3, do: LocalServers.rescan()
    handled()
    refute_received {:listing, _}

    # What the first saw before the change is told, then what there is now.
    found(slow, [5173])
    assert told(:a) == [5173]
    found(listing(), [])
    assert told(:a) == []
    handled()
    refute_received {:listing, _}
  end

  test "a client that leaves during a scan is told nothing, the one that stays is" do
    nobodys()
    hold_listings()
    test = self()

    {leaver, ref} =
      spawn_monitor(fn ->
        send(test, {:joined, LocalServers.subscribe(self(), :gone)})
        receive do: (:leave -> :ok)
      end)

    assert_receive {:joined, {:ok, _}}
    slow = listing()
    send(leaver, :leave)
    assert_receive {:DOWN, ^ref, _, _, _}
    {:ok, _} = LocalServers.subscribe(self(), :a)
    {:ok, _} = LocalServers.subscribe(self(), :b)
    LocalServers.unsubscribe(self(), :b)
    found(slow, [5173])
    found(listing(), [5173])
    assert told(:a) == [5173]
    assert Map.keys(handled().watchers) == [self()]
  end

  test "what a scan finds after the last client left is dropped" do
    nobodys()
    hold_listings()
    {:ok, _} = LocalServers.subscribe(self(), :a)
    slow = listing()
    LocalServers.unsubscribe(self(), :a)
    handled()
    ref = Process.monitor(slow)
    found(slow, [5173])
    assert_receive {:DOWN, ^ref, _, _, _}
    assert %{base: nil, timer: nil, watchers: watchers} = handled()
    assert watchers == %{}
    refute_received {:hal_c2_watched, _, _}
    refute_received {:listing, _}
  end

  test "a scan that outlives the service it ran for does the next one no harm" do
    nobodys()
    hold_listings()
    {:ok, _} = LocalServers.subscribe(self(), :a)
    slow = listing()
    :ok = stop_supervised!(LocalServers)
    start_supervised!(LocalServers)
    {:ok, _} = LocalServers.subscribe(self(), :b)
    current = listing()
    ref = Process.monitor(slow)
    found(slow, [5173])
    assert_receive {:DOWN, ^ref, _, _, _}
    assert handled().base == nil
    found(current, [5174])
    assert told(:b) == [5174]
  end

  test "a scan that fails or crashes leaves the list as it was, and the next one runs" do
    nobodys()
    Application.put_env(:hal_c2, :local_servers_probe, fn _ -> "http" end)
    listen([{5173, FakeHost.own(), "node", false}])
    {:ok, _} = LocalServers.subscribe(self(), :a)
    assert [%{"port" => 5173}] = scan()
    assert told(:a) == [5173]

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        listen({:error, "'lsof' timed out after 10000 ms"})
        assert [%{"port" => 5173}] = scan()
        assert [%{"port" => 5173}] = scan()
        listen(fn -> exit(:kaboom) end)
        assert [%{"port" => 5173}] = scan()
      end)

    assert log =~ "local servers stay as last found, a scan failed: 'lsof' timed out"
    # Once, however long it goes on.
    assert length(String.split(log, "stay as last found")) == 2
    refute_received {:hal_c2_watched, _, _}

    listen([])
    assert scan() == []
    assert told(:a) == []
  end

  # --- an upgrade in place ---------------------------------------------------------------

  # The state the version before scans ran on their own had, with its next scan due.
  defp older(state) do
    Map.drop(state, [:scan, :again, :waiting, :failing])
  end

  test "a service upgraded in place keeps its watchers and list, and goes on scanning" do
    nobodys()
    Application.put_env(:hal_c2, :local_servers_probe, fn _ -> "http" end)
    listen([{5173, FakeHost.own(), "node", false}])
    {:ok, _} = LocalServers.subscribe(self(), :a)
    scan()
    assert told(:a) == [5173]

    :sys.suspend(LocalServers)
    :sys.replace_state(LocalServers, &older/1)
    assert is_reference(:sys.get_state(LocalServers).timer)
    :ok = :sys.change_code(LocalServers, LocalServers, "1", [])
    :sys.resume(LocalServers)

    assert {:ok, last} = LocalServers.subscribe(self(), :b)
    assert ports(last) == [5173]
    listen([{5174, FakeHost.own(), "node", false}])
    assert [%{"port" => 5174}] = scan()
    assert told(:a) == [5174]
  end

  test "a service taken back to the older version during a scan has its next one due" do
    nobodys()
    hold_listings()
    {:ok, _} = LocalServers.subscribe(self(), :a)
    slow = listing()

    :sys.suspend(LocalServers)
    :ok = :sys.change_code(LocalServers, LocalServers, {:down, "1"}, [])
    state = :sys.get_state(LocalServers)
    assert state == older(state)
    assert is_reference(state.timer)
    Process.exit(slow, :kill)
  end

  # --- the programs that list ------------------------------------------------------------

  # Puts `programs`, shell scripts by name, first on the PATH, with nothing else on it for
  # `only: true`, and has the listening ports asked of them.
  defp programs(dir, os, programs, opts \\ []) do
    bin = Path.join(dir, "bin")
    File.rm_rf!(bin)
    File.mkdir_p!(bin)

    for {name, script} <- programs do
      File.write!(Path.join(bin, name), "#!/bin/sh\n" <> script)
      File.chmod!(Path.join(bin, name), 0o755)
    end

    path = System.get_env("PATH")
    on_exit(fn -> System.put_env("PATH", path) end)
    System.put_env("PATH", if(opts[:only], do: bin, else: bin <> ":" <> path))
    nobodys()
    Application.put_env(:hal_c2, :os_type, os)
    Application.put_env(:hal_c2, :local_servers_probe, fn _ -> "http" end)
    Application.delete_env(:hal_c2, :local_servers_listeners)
  end

  # A script that writes `lines`.
  defp lines(lines), do: Enum.map_join(lines, "\n", &"printf '%s\\n' '#{&1}'")

  @linux {:unix, :linux}
  @macos {:unix, :darwin}
  @node ["p#{4_000_001}", "cnode", "n127.0.0.1:5173"]

  test "an lsof that does not end is stopped at its deadline, and the list stays", %{tmp_dir: dir} do
    programs(dir, @macos, %{"lsof" => lines(@node)})
    {:ok, _} = LocalServers.subscribe(self(), :a)
    assert [%{"port" => 5173, "processName" => "node"}] = scan()

    pid_file = Path.join(dir, "pid")
    Application.put_env(:hal_c2, :local_servers_listing_ms, 300)
    programs(dir, @macos, %{"lsof" => "echo $$ > '#{pid_file}'\nexec sleep 600"})

    log =
      ExUnit.CaptureLog.capture_log(fn -> assert [%{"port" => 5173}] = scan() end)

    assert log =~ "timed out after 300 ms"
    pid = pid_file |> File.read!() |> String.trim() |> String.to_integer()
    assert Host.started([pid]) == %{}
  end

  @tag :capture_log
  test "an lsof that failed is told from one that found nothing", %{tmp_dir: dir} do
    programs(dir, @macos, %{"lsof" => lines(@node)})
    {:ok, _} = LocalServers.subscribe(self(), :a)
    assert [%{"port" => 5173}] = scan()

    programs(dir, @macos, %{"lsof" => "echo 'lsof: no pwd entry' >&2\nexit 1"})
    assert [%{"port" => 5173}] = scan()
    assert LocalServers.holders(5173) == []

    # What it listed counts, whatever else it complains of.
    programs(dir, @macos, %{"lsof" => lines(@node) <> "\necho 'lsof: no pwd entry' >&2\nexit 1"})
    assert [%{"port" => 5173}] = scan()
    assert LocalServers.holders(5173) == [4_000_001]

    programs(dir, @macos, %{"lsof" => "exit 1"})
    assert scan() == []
  end

  @ss [
    ~s|LISTEN 0 511 127.0.0.1:3001 0.0.0.0:* users:(("node",pid=11,fd=18))|,
    ~s|LISTEN 0 511 [::1]:3002 [::]:* users:(("node",pid=12,fd=18))|,
    ~s|LISTEN 0 511 0.0.0.0:3003 0.0.0.0:* users:(("npm run dev",pid=13,fd=18))|,
    ~s|LISTEN 0 511 [::]:3004 [::]:* users:(("node",pid=14,fd=18))|,
    ~s|LISTEN 0 511 *:3005 *:* users:(("master",pid=15,fd=6),("worker",pid=16,fd=6),("worker",pid=16,fd=7))|,
    ~s|LISTEN 0 511 127.0.0.1%lo:3006 0.0.0.0:* users:(("node",pid=17,fd=18))|,
    ~s|LISTEN 0 511 [::1]%lo:3007 [::]:* users:(("node",pid=18,fd=18))|,
    ~s|LISTEN 0 511 [::ffff:127.0.0.1]:3008 *:* users:(("java",pid=19,fd=18))|,
    # An address of one interface, one of the network and one of another user.
    ~s|LISTEN 0 4096 127.0.0.53%lo:3009 0.0.0.0:* users:(("resolved",pid=20,fd=18))|,
    ~s|LISTEN 0 4096 192.168.1.5:3010 0.0.0.0:* users:(("node",pid=21,fd=18))|,
    ~s|LISTEN 0 4096 127.0.0.1:3011 0.0.0.0:* |
  ]
  # The same as `lsof` has it.
  @lsof ~w(p11 cnode n127.0.0.1:3001 p12 cnode n[::1]:3002 p13 cnpm\\x20run\\x20dev n*:3003
           p14 cnode n*:3004 p15 cmaster n*:3005 p16 cworker n*:3005 n*:3005
           p17 cnode n127.0.0.1:3006 p18 cnode n[::1]:3007 p19 cjava n127.0.0.1:3008
           p20 cresolved n127.0.0.53:3009 p21 cnode n192.168.1.5:3010)

  # What the scan would ask, as `{port, pid, name, ipv6?}`, one for each port.
  defp asked do
    test = self()
    ref = make_ref()

    Application.put_env(:hal_c2, :local_servers_probe, fn {:listener, listener} ->
      send(test, {ref, listener})
      "http"
    end)

    # A service of its own has asked nothing yet.
    :ok = stop_supervised!(LocalServers)
    start_supervised!(LocalServers)
    {:ok, _} = LocalServers.subscribe(self(), :a)
    LocalServers.scan()
    asked(ref) |> Enum.sort()
  end

  defp asked(ref) do
    receive do
      {^ref, listener} -> [listener | asked(ref)]
    after
      0 -> []
    end
  end

  test "Linux lists with ss, and what it says is what lsof says", %{tmp_dir: dir} do
    programs(dir, @linux, %{"ss" => lines(@ss), "lsof" => "echo 'not me' >&2; exit 1"})
    by_ss = asked()

    assert by_ss == [
             {3001, 11, "node", false},
             {3002, 12, "node", true},
             {3003, 13, "npm run dev", false},
             {3004, 14, "node", false},
             {3005, 16, "worker", false},
             {3006, 17, "node", false},
             {3007, 18, "node", true},
             {3008, 19, "java", false}
           ]

    assert Enum.sort(LocalServers.holders(3005)) == [15, 16]
    assert LocalServers.holders(3011) == []

    # An `ss` too old for `-H` leaves it to `lsof`, and so does none at all.
    programs(dir, @linux, %{"ss" => "echo usage >&2; exit 255", "lsof" => lines(@lsof)})
    unescaped = for {port, pid, name, v6} <- asked(), do: {port, pid, unescape(name), v6}
    assert unescaped == by_ss
    assert Enum.sort(LocalServers.holders(3005)) == [15, 16]

    programs(dir, @linux, %{"lsof" => lines(@lsof)}, only: true)
    assert LocalServers.holders(3001) == [11]
    programs(dir, @linux, %{}, only: true)
    assert LocalServers.holders(3001) == []
  end

  # `lsof` writes a space in a program's name as `\\x20`.
  defp unescape(name), do: String.replace(name, "\\x20", " ")

  test "this machine's own listing has a listener of this VM", %{tmp_dir: _dir} do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    Application.delete_env(:hal_c2, :local_servers_listeners)
    assert LocalServers.holders(port) == [String.to_integer(System.pid())]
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
