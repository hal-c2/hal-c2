defmodule HalC2.AgentSandboxTest do
  # The agent sandbox's rules that need no sandbox to check: what the egress proxy
  # lets through, which folders a provider may write, the Seatbelt profile a Mac
  # would run under, and how bubblewrap's binds are ordered. The sandbox itself is
  # proven in features/settings/agent-sandbox.feature.
  use ExUnit.Case, async: false

  alias HalC2.AgentSandbox
  alias HalC2.AgentSandbox.Bubblewrap
  alias HalC2.AgentSandbox.Proxy
  alias HalC2.AgentSandbox.Seatbelt
  alias HalC2.Test.Loaderless

  @moduletag :tmp_dir

  describe "the egress proxy's allowlist" do
    test "a host without a port means 443" do
      assert Proxy.allowed?(["api.openai.com"], "api.openai.com", 443)
      refute Proxy.allowed?(["api.openai.com"], "api.openai.com", 80)
      assert Proxy.allowed?(["host:8443"], "host", 8443)
      refute Proxy.allowed?(["host:8443"], "host", 443)
    end

    test "a wildcard covers subdomains, not the domain or look-alikes" do
      assert Proxy.allowed?(["*.github.com"], "api.github.com", 443)
      assert Proxy.allowed?(["*.github.com"], "a.b.github.com", 443)
      refute Proxy.allowed?(["*.github.com"], "github.com", 443)
      refute Proxy.allowed?(["*.github.com"], "evilgithub.com", 443)
      refute Proxy.allowed?(["github.com"], "github.com.evil.test", 443)
    end

    test "case and a trailing dot do not matter" do
      assert Proxy.allowed?(["GitHub.com"], "github.COM.", 443)
    end

    test "only CONNECT requests name a target" do
      assert Proxy.target("CONNECT api.openai.com:443 HTTP/1.1\r\nHost: x") ==
               {:ok, "api.openai.com", 443}

      assert Proxy.target("CONNECT [::1]:8080 HTTP/1.1") == {:ok, "::1", 8080}
      assert Proxy.target("GET http://example.com/ HTTP/1.1") == {:error, :not_connect}
      assert Proxy.target("CONNECT a b:443 HTTP/1.1") == {:error, :not_connect}
    end
  end

  test "a provider's hosts are its API's, the forges', the MC's and the project's" do
    hosts =
      AgentSandbox.hosts("codex", [
        " HTTPS://Example.com/ ",
        "*.example.org",
        "host:8443",
        "not a host",
        ""
      ])

    assert "api.openai.com" in hosts
    assert "github.com" in hosts
    assert "github.com:22" in hosts
    assert "127.0.0.1:#{HalC2.Web.port()}" in hosts
    assert ["*.example.org", "example.com", "host:8443"] -- hosts == []
    refute "api.anthropic.com" in hosts
    refute Enum.any?(hosts, &(&1 =~ ~r{[ /]} or &1 == ""))
  end

  # Two runs of one checkout share the MC's home the default folder follows, and the
  # proxy of one would remove the other's listeners (`HalC2.Test.TmpDir.own_egress!/0`).
  test "a test run's egress proxy has a folder of its own" do
    dir = Proxy.base_dir()
    assert Path.basename(dir) =~ ~r/^hal-c2-test-#{System.pid()}-/
    assert File.dir?(dir)
    # A listener's socket is "/<12 bytes>/s" below it, and must fit in 100 bytes.
    assert byte_size(dir) + 15 <= 100
  end

  describe "the egress proxy's listeners" do
    setup %{tmp_dir: dir} do
      HalC2.Test.Mc.World.put_app_env(:home, dir)
      # A socket path must fit in 108 bytes, even with a long external TMPDIR.
      sockets =
        Path.join(
          System.get_env("XDG_RUNTIME_DIR") || System.tmp_dir!(),
          "p#{System.unique_integer([:positive])}"
        )

      HalC2.Test.Env.put_app(:agent_sandbox_socket_dir, sockets)
      on_exit(fn -> File.rm_rf!(sockets) end)

      %{sockets: sockets}
    end

    # The listeners are Unix sockets on Linux.
    @tag skip: :os.type() != {:unix, :linux}
    test "one acceptor failing leaves the proxy, its sessions and the other listeners" do
      start_supervised!(Proxy)
      proxy = Process.whereis(Proxy)
      {:ok, %{socket: a}} = Proxy.listen(["a.test"])
      {:ok, %{socket: b}} = Proxy.listen(["b.test"])
      :ok = Proxy.put_session("t1", "k1")

      %{acceptor: acceptor} =
        :sys.get_state(Proxy).listeners |> Map.values() |> Enum.find(&(&1.endpoint.socket == a))

      ref = Process.monitor(acceptor)
      Process.exit(acceptor, {:accept, :econnaborted})
      assert_receive {:DOWN, ^ref, :process, _, {:accept, :econnaborted}}

      assert Proxy.listen(["a.test"]) == {:ok, %{socket: a}}
      assert Process.whereis(Proxy) == proxy
      assert Proxy.session("t1") == "k1"

      for path <- [a, b], do: assert(refused?(path, "c.test:443"))
    end

    @tag skip: :os.type() != {:unix, :linux}
    test "a new proxy listens again only where a durable agent goes out", %{sockets: sockets} do
      start_supervised!(Proxy)
      {:ok, %{socket: kept}} = Proxy.listen(["kept.test"])
      {:ok, %{socket: dropped}} = Proxy.listen(["dropped.test"])

      durable = Path.join(HalC2.Subprocess.Durable.root(), "d1")
      File.mkdir_p!(durable)
      :ok = Proxy.used_by(durable, ["kept.test"])

      :ok = stop_supervised(Proxy)
      start_supervised!(Proxy)

      assert refused?(kept, "c.test:443")
      refute File.exists?(Path.dirname(dropped))
      assert sockets |> File.ls!() |> length() == 1
    end
  end

  describe "an upgrade from a release before the connections table" do
    test "makes the table, which outlives the proxy" do
      # The application's master keeps the table for the tests after this one.
      proxy = start_supervised!(Proxy)
      true = :ets.delete(:hal_c2_agent_sandbox_proxy_workers)

      :ok = :sys.suspend(proxy)
      :ok = :sys.change_code(proxy, Proxy, :old, [])
      :ok = :sys.resume(proxy)

      assert :ets.info(:hal_c2_agent_sandbox_proxy_workers, :owner) == proxy

      assert :ets.info(:hal_c2_agent_sandbox_proxy_workers, :heir) ==
               :application_controller.get_master(:hal_c2)
    end
  end

  describe "a thread's tunnels" do
    setup %{tmp_dir: dir} do
      HalC2.Test.Mc.World.put_app_env(:home, dir)

      sockets =
        Path.join(
          System.get_env("XDG_RUNTIME_DIR") || System.tmp_dir!(),
          "p#{System.unique_integer([:positive])}"
        )

      HalC2.Test.Env.put_app(:agent_sandbox_socket_dir, sockets)
      on_exit(fn -> File.rm_rf!(sockets) end)

      start_supervised!(Proxy)
      {:ok, upstream} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(upstream)
      on_exit(fn -> :gen_tcp.close(upstream) end)
      %{upstream: upstream, port: port}
    end

    @tag skip: :os.type() != {:unix, :linux}
    test "are gone when close_thread returns", %{upstream: upstream, port: port} do
      {client, server} = tunnel("t-close", upstream, port)

      :ok = Proxy.close_thread("t-close")

      # Both ends see the tunnel closed; nothing more crosses it.
      assert :gen_tcp.recv(server, 0, 5_000) == {:error, :closed}
      assert :gen_tcp.recv(client, 0, 5_000) == {:error, :closed}
    end

    # A close waits for a busy proxy, however long it stays busy: it has no timeout to
    # run out, so it never returns while the tunnel still relays. The trace shows the
    # close reached the proxy, with no sleep.
    @tag skip: :os.type() != {:unix, :linux}
    test "wait for a busy proxy, and are gone when it answers",
         %{upstream: upstream, port: port} do
      {client, server} = tunnel("t-busy", upstream, port)

      [{_key, worker, "t-busy"}] =
        :ets.match_object(:hal_c2_agent_sandbox_proxy_workers, {:_, :_, "t-busy"})

      proxy = Process.whereis(Proxy)
      :ok = :sys.suspend(proxy)
      1 = :erlang.trace(proxy, true, [:receive])
      closing = Task.async(fn -> Proxy.close_thread("t-busy") end)
      assert_receive {:trace, ^proxy, :receive, {:"$gen_call", _, {:close_thread, "t-busy"}}}
      :erlang.trace(proxy, false, [:receive])

      assert Task.yield(closing, 0) == nil
      assert Process.alive?(worker)

      :ok = :sys.resume(proxy)
      assert Task.await(closing) == :ok
      refute Process.alive?(worker)
      assert :gen_tcp.recv(server, 0, 5_000) == {:error, :closed}
      assert :gen_tcp.recv(client, 0, 5_000) == {:error, :closed}
    end

    # A close the proxy never answers, because it was busy and then went down, still
    # returns only once the thread's connections are gone.
    @tag skip: :os.type() != {:unix, :linux}
    test "are gone when close_thread returns, even past a proxy that went down",
         %{upstream: upstream, port: port} do
      {client, server} = tunnel("t-down", upstream, port)

      [{_key, worker, "t-down"}] =
        :ets.match_object(:hal_c2_agent_sandbox_proxy_workers, {:_, :_, "t-down"})

      proxy = Process.whereis(Proxy)
      :ok = :sys.suspend(proxy)
      1 = :erlang.trace(proxy, true, [:receive])
      closing = Task.async(fn -> Proxy.close_thread("t-down") end)
      # The close is in the proxy's mailbox before the proxy goes.
      assert_receive {:trace, ^proxy, :receive, {:"$gen_call", _, {:close_thread, "t-down"}}}
      Process.exit(proxy, :kill)

      assert Task.await(closing) == :ok
      refute Process.alive?(worker)
      assert :gen_tcp.recv(server, 0, 5_000) == {:error, :closed}
      assert :gen_tcp.recv(client, 0, 5_000) == {:error, :closed}
    end

    # The MC's file descriptors are every thread's: one sandboxed agent opening
    # connections without end would leave the MC none.
    @tag skip: :os.type() != {:unix, :linux}
    test "past the most a listener has at once wait for one to end",
         %{upstream: upstream, port: port} do
      HalC2.Test.Env.put_app(:agent_sandbox_connections, 2)
      {first, _server} = tunnel("t-many", upstream, port)
      {_second, _server} = tunnel("t-many", upstream, port)

      {:ok, %{socket: path}} = Proxy.listen(["127.0.0.1:#{port}"], "t-many")
      third = ask(path, "c.test:443")
      assert :gen_tcp.recv(third, 0, 500) == {:error, :timeout}

      # Another thread's connections are its own.
      {_other, _server} = tunnel("t-other", upstream, port)

      :ok = :gen_tcp.close(first)
      assert {:ok, "HTTP/1.1 403" <> _} = :gen_tcp.recv(third, 0, 5_000)
    end

    @tag skip: :os.type() != {:unix, :linux}
    test "that crashed do not count against the listener", %{upstream: upstream, port: port} do
      HalC2.Test.Env.put_app(:agent_sandbox_connections, 1)
      {_client, _server} = tunnel("t-dead", upstream, port)

      [{_key, worker, "t-dead"}] =
        :ets.match_object(:hal_c2_agent_sandbox_proxy_workers, {:_, :_, "t-dead"})

      ref = Process.monitor(worker)
      Process.exit(worker, :kill)
      assert_receive {:DOWN, ^ref, :process, _, :killed}

      {:ok, %{socket: path}} = Proxy.listen(["127.0.0.1:#{port}"], "t-dead")
      assert {:ok, "HTTP/1.1 403" <> _} = :gen_tcp.recv(ask(path, "c.test:443"), 0, 5_000)
    end

    @tag skip: :os.type() != {:unix, :linux}
    test "end with the proxy that tracks them", %{upstream: upstream, port: port} do
      {client, server} = tunnel("t-crash", upstream, port)

      :ok = stop_supervised(Proxy)

      assert :gen_tcp.recv(server, 0, 5_000) == {:error, :closed}
      assert :gen_tcp.recv(client, 0, 5_000) == {:error, :closed}
    end
  end

  # A tunnel through `thread_id`'s listener to the `upstream` server on `port`, shown
  # relaying both ways: {the agent's end, the server's end}.
  defp tunnel(thread_id, upstream, port) do
    {:ok, %{socket: path}} = Proxy.listen(["127.0.0.1:#{port}"], thread_id)
    {:ok, client} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false], 5_000)
    :ok = :gen_tcp.send(client, "CONNECT 127.0.0.1:#{port} HTTP/1.1\r\n\r\n")
    {:ok, server} = :gen_tcp.accept(upstream, 5_000)

    assert "HTTP/1.1 200" <> _ =
             read_header(client, "", System.monotonic_time(:millisecond) + 5_000)

    :ok = :gen_tcp.send(client, "ping")
    assert :gen_tcp.recv(server, 4, 5_000) == {:ok, "ping"}
    :ok = :gen_tcp.send(server, "pong")
    assert :gen_tcp.recv(client, 4, 5_000) == {:ok, "pong"}
    {client, server}
  end

  # The proxy's answer to a CONNECT, through its blank line and nothing past it.
  defp read_header(socket, read, deadline) do
    if String.contains?(read, "\r\n\r\n") do
      read
    else
      left = max(deadline - System.monotonic_time(:millisecond), 0)
      {:ok, byte} = :gen_tcp.recv(socket, 1, left)
      read_header(socket, read <> byte, deadline)
    end
  end

  # A connection to the listener at `path`, asking for `target`.
  defp ask(path, target) do
    {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false], 5_000)
    :ok = :gen_tcp.send(socket, "CONNECT #{target} HTTP/1.1\r\n\r\n")
    socket
  end

  # Whether the listener at `path` answers a CONNECT to `target` with a 403.
  defp refused?(path, target) do
    {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false], 5_000)
    :ok = :gen_tcp.send(socket, "CONNECT #{target} HTTP/1.1\r\n\r\n")
    {:ok, reply} = :gen_tcp.recv(socket, 0, 5_000)
    :gen_tcp.close(socket)
    String.starts_with?(reply, "HTTP/1.1 403")
  end

  describe "an allowed host" do
    test "is the bare host of a pasted URL, its port and wildcard kept" do
      assert AgentSandbox.host_pattern("https://example.com/") == {:ok, "example.com"}
      assert AgentSandbox.host_pattern(" HTTP://Example.COM ") == {:ok, "example.com"}

      assert AgentSandbox.host_pattern("https://user:pw@api.example.com:8443/v1?q=1#top") ==
               {:ok, "api.example.com:8443"}

      assert AgentSandbox.host_pattern("*.example.org/") == {:ok, "*.example.org"}
      assert AgentSandbox.host_pattern("intranet:8080") == {:ok, "intranet:8080"}
      assert AgentSandbox.host_pattern("example.com.") == {:ok, "example.com"}
      assert AgentSandbox.host_pattern("  ") == :blank
    end

    test "is refused with a reason when it names no host" do
      for entry <- [
            "exa mple.com",
            "https:///path",
            "example.com:99999",
            "a.*.com",
            "[::1]:443",
            42
          ] do
        assert {:error, reason} = AgentSandbox.host_pattern(entry)
        assert reason =~ "is not a host"
      end
    end
  end

  describe "the state a project's row carries" do
    @on %{"projectSettingsOverrides" => %{"p1" => %{"agentSandbox" => true}}}

    test "is off unless the project or the environment turns it on" do
      project = %{"id" => "p1", "workspaceRoot" => "/srv/shop"}
      machine = %{"os" => {:ok, Bubblewrap}}

      assert AgentSandbox.state(project, %{}, machine) == %{"on" => false, "tier" => "off"}

      assert AgentSandbox.state(%{project | "id" => "p2"}, @on, machine) == %{
               "on" => false,
               "tier" => "off"
             }

      assert AgentSandbox.state(%{project | "id" => "p2"}, %{"agentSandbox" => true}, machine) ==
               %{"on" => true, "tier" => "os", "driver" => "bubblewrap"}

      off = %{
        "agentSandbox" => true,
        "projectSettingsOverrides" => %{"p1" => %{"agentSandbox" => false}}
      }

      assert AgentSandbox.state(project, off, machine) == %{"on" => false, "tier" => "off"}
    end

    test "names the driver this machine sandboxes with, or why it cannot" do
      project = %{"id" => "p1", "workspaceRoot" => "/srv/shop"}

      assert AgentSandbox.state(project, @on, %{"os" => {:ok, Seatbelt}}) ==
               %{"on" => true, "tier" => "os", "driver" => "seatbelt"}

      assert AgentSandbox.state(project, @on, %{"os" => {:error, "needs socat"}}) ==
               %{"on" => true, "tier" => "os", "reason" => "needs socat"}

      # Not checked yet: only that it is on. Another tier's answer is not this one's.
      assert AgentSandbox.state(project, @on, nil) == %{"on" => true, "tier" => "os"}

      assert AgentSandbox.state(project, @on, %{"microvm" => {:error, "needs /dev/kvm"}}) ==
               %{"on" => true, "tier" => "os"}
    end

    test "says a project holding the home folder cannot be contained" do
      home = %{"id" => "p1", "workspaceRoot" => HalC2.Paths.user_home()}

      assert %{"on" => true, "reason" => reason} =
               AgentSandbox.state(home, @on, %{"os" => {:ok, Bubblewrap}})

      assert reason =~ "holds your home folder"
    end
  end

  describe "a provider's writable folders" do
    setup %{tmp_dir: dir} do
      previous = Application.fetch_env(:hal_c2, :home)
      Application.put_env(:hal_c2, :home, Path.join(dir, "mc"))

      on_exit(fn ->
        case previous do
          {:ok, home} -> Application.put_env(:hal_c2, :home, home)
          :error -> Application.delete_env(:hal_c2, :home)
        end
      end)

      %{home: Path.join(dir, "home"), mc: Path.join(dir, "mc")}
    end

    test "are the provider's own", %{home: home} do
      lookup = lookup(%{"HOME" => home})
      assert AgentSandbox.provider_dirs("codex", lookup) == [Path.join(home, ".codex")]

      assert AgentSandbox.provider_dirs("claudeAgent", lookup) ==
               [Path.join(home, ".claude"), Path.join(home, ".claude.json")]

      assert AgentSandbox.provider_dirs("some-registry-agent", lookup) == []
    end

    test "are never the home folder, above it, or the MC's own", %{home: home, mc: mc} do
      for dir <- [home, Path.dirname(home), "/", mc, Path.join(mc, "secrets")] do
        assert AgentSandbox.provider_dirs("codex", lookup(%{"HOME" => home, "CODEX_HOME" => dir})) ==
                 [],
               "#{dir} was writable"
      end
    end

    test "may be a profile the MC keeps for its agents", %{home: home, mc: mc} do
      profile = Path.join([mc, "providers", "antigravity", "default"])

      assert profile in AgentSandbox.provider_dirs(
               "antigravity",
               lookup(%{"HOME" => home, "GEMINI_HOME" => profile})
             )
    end
  end

  describe "the Seatbelt profile" do
    test "writes only to the checkout and the provider's folders, and reaches only the proxy and the MC" do
      profile =
        Seatbelt.profile(
          ["/usr/bin/true"],
          [{"CODEX_HOME", "/Users/sam/.codex"}],
          spec(:seatbelt)
        )

      assert profile =~ ~s{(deny file-write*)\n}

      assert profile =~
               ~s{(allow file-write* (subpath "/work/shop") (subpath "/Users/sam/.codex")}

      assert profile =~ ~s{(deny file-write* (subpath "/work/shop/.git/hooks"))}
      assert profile =~ ~s{(deny network*)}
      assert profile =~ ~s{(remote ip "localhost:51000") (remote ip "localhost:3780")}
    end

    test "quotes paths" do
      spec = %{spec(:seatbelt) | workspace: ~s{/work/a "b"\\c}}
      assert Seatbelt.profile(["/usr/bin/true"], [], spec) =~ ~s{(subpath "/work/a \\"b\\"\\\\c")}
    end

    test "writes no rule that would cover every path when nothing is protected" do
      profile = Seatbelt.profile(["/usr/bin/true"], [], %{spec(:seatbelt) | protected: []})
      refute profile =~ ~s{(deny file-write* )}
      refute profile =~ ~s{(deny file-write* )\n}
    end
  end

  describe "bubblewrap's arguments" do
    test "bind a folder before what is inside it, and keep git's hooks read-only", %{tmp_dir: dir} do
      workspace = Path.join(dir, "shop")
      hooks = Path.join(workspace, ".git/hooks")
      File.mkdir_p!(hooks)
      spec = %{spec(:bubblewrap) | workspace: workspace, protected: [hooks], writable: []}

      args = Bubblewrap.arguments(["/usr/bin/true"], [], spec)
      binds = pairs(args)

      assert index(binds, {"--bind-try", workspace}) < index(binds, {"--ro-bind-try", hooks})
      assert ["--unshare-net", "--unshare-user"] -- args == []
      assert Enum.take(args, -2) == ["sh", "/usr/bin/true"]
    end

    test "bind a path that leads through a symlink inside another bind where it leads",
         %{tmp_dir: dir} do
      home = HalC2.Paths.user_home()
      tools = Path.join(dir, "tools")
      real = Path.join(tools, "1.0")
      File.mkdir_p!(Path.join(real, "bin"))
      File.ln_s!(real, Path.join(tools, "latest"))
      workspace = Path.join(dir, "shop")
      File.mkdir_p!(workspace)

      spec = %{
        spec(:bubblewrap)
        | workspace: workspace,
          writable: [tools, Path.join([tools, "latest", "bin"])]
      }

      binds = Bubblewrap.arguments(["/usr/bin/true"], [{"HOME", home}], spec) |> pairs()
      assert {"--bind-try", Path.join(real, "bin")} in binds
      refute {"--bind-try", Path.join([tools, "latest", "bin"])} in binds
    end
  end

  describe "git over SSH" do
    # A home with an SSH agent's socket, known_hosts and a private key beside it.
    setup %{tmp_dir: dir} do
      home = Path.join(dir, "home")
      File.mkdir_p!(Path.join(home, ".ssh"))
      File.write!(Path.join(home, ".ssh/known_hosts"), "")
      File.write!(Path.join(home, ".ssh/id_ed25519"), "secret")
      # A socket path must fit in 108 bytes, even with a long external TMPDIR.
      sock =
        Path.join(
          System.get_env("XDG_RUNTIME_DIR") || "/tmp",
          "a#{System.unique_integer([:positive])}"
        )

      {:ok, agent} = :gen_tcp.listen(0, [{:ifaddr, {:local, sock}}])

      # The proxy command names socat wherever it is; this machine need not have it.
      paths = Application.get_env(:hal_c2, :bwrap_paths)
      Application.put_env(:hal_c2, :bwrap_paths, %{"socat" => "/usr/bin/socat"})

      on_exit(fn ->
        :gen_tcp.close(agent)
        File.rm(sock)

        if paths,
          do: Application.put_env(:hal_c2, :bwrap_paths, paths),
          else: Application.delete_env(:hal_c2, :bwrap_paths)
      end)

      %{env: [{"HOME", home}, {"SSH_AUTH_SOCK", sock}], home: home, sock: sock}
    end

    test "goes through the proxy, never asking, with the known hosts of the user", %{
      env: env,
      home: home
    } do
      {"GIT_SSH_COMMAND", command} =
        List.keyfind(AgentSandbox.env(env, spec(:bubblewrap)), "GIT_SSH_COMMAND", 0)

      assert command =~ ~r{ProxyCommand=\S*socat - PROXY:127\.0\.0\.1:%h:%p,proxyport=39281'}
      assert command =~ "ssh -F /dev/null "
      assert command =~ "BatchMode=yes"
      assert command =~ "StrictHostKeyChecking=accept-new"

      assert command =~
               ~r|UserKnownHostsFile="/tmp/hal-c2-ssh-known_hosts-[0-9a-f]{16}" "#{Regex.escape(home)}/\.ssh/known_hosts"'|

      {"GIT_SSH_COMMAND", mac} =
        List.keyfind(AgentSandbox.env(env, spec(:seatbelt)), "GIT_SSH_COMMAND", 0)

      assert mac =~ "ProxyCommand=/usr/bin/nc -X connect -x 127.0.0.1:51000 %h %p'"
    end

    test "keeps a home with a space in it, and learns keys apart from other sandboxes", %{
      tmp_dir: dir
    } do
      home = Path.join(dir, "my home")
      File.mkdir_p!(Path.join(home, ".ssh"))
      File.write!(Path.join(home, ".ssh/known_hosts"), "")

      learned = fn ->
        {"GIT_SSH_COMMAND", command} =
          List.keyfind(AgentSandbox.env([{"HOME", home}], spec(:seatbelt)), "GIT_SSH_COMMAND", 0)

        assert command =~ ~s("#{home}/.ssh/known_hosts"')
        [file] = Regex.run(~r{/tmp/hal-c2-ssh-known_hosts-\w+}, command)
        file
      end

      refute learned.() == learned.()
    end

    test "is not offered where the sandbox has no SSH bridge" do
      spec = %{spec(:bubblewrap) | driver: HalC2.AgentSandbox.MicroVM}
      refute List.keyfind(AgentSandbox.env([], spec), "GIT_SSH_COMMAND", 0)
    end

    test "bubblewrap shows the SSH agent's socket and known_hosts, never the keys", %{
      env: env,
      home: home,
      sock: sock
    } do
      binds = Bubblewrap.arguments(["/usr/bin/true"], env, spec(:bubblewrap)) |> pairs()
      assert {"--bind-try", sock} in binds
      assert {"--ro-bind-try", Path.join(home, ".ssh/known_hosts")} in binds

      refute Enum.any?(binds, fn {_, path} ->
               path =~ "id_ed25519" or path == Path.join(home, ".ssh")
             end)
    end

    test "the Seatbelt profile reaches the SSH agent's socket and reads only known_hosts", %{
      env: env,
      home: home,
      sock: sock
    } do
      profile = Seatbelt.profile(["/usr/bin/true"], env, spec(:seatbelt))
      assert profile =~ ~s{(allow network-outbound (remote unix-socket (path-literal "#{sock}")))}
      assert profile =~ ~s{(subpath "#{home}/.ssh/known_hosts")}
      refute profile =~ "id_ed25519"
      refute profile =~ ~s{(subpath "#{home}/.ssh")}
    end

    test "without an SSH agent nothing more is bound", %{home: home} do
      binds =
        Bubblewrap.arguments(
          ["/usr/bin/true"],
          [{"HOME", home}, {"SSH_AUTH_SOCK", ""}],
          spec(:bubblewrap)
        )
        |> pairs()

      assert Enum.all?(binds, fn {_, path} -> not String.starts_with?(path, "/run/user") end)
    end
  end

  # A home folder whose `tmp` leads to another drive, as `~/tmp/xb` did in #2289.
  describe "bubblewrap's binds through a symlink" do
    setup %{tmp_dir: dir} do
      home = Path.join(dir, "home")
      drive = Path.join(dir, "drive")
      File.mkdir_p!(home)
      File.mkdir_p!(Path.join(drive, "mc/providers/codex"))
      File.mkdir_p!(Path.join(drive, "shop/.git/hooks"))
      File.ln_s!(drive, Path.join(home, "tmp"))
      File.mkdir_p!(Path.join(dir, "egress"))

      previous = System.get_env("HOME")
      System.put_env("HOME", home)
      on_exit(fn -> System.put_env("HOME", previous) end)

      link = Path.join(home, "tmp")

      spec = %{
        spec(:bubblewrap)
        | workspace: Path.join(link, "shop"),
          writable: [Path.join(link, "mc/providers/codex")],
          readable: [Path.join(link, "mc/providers")],
          protected: [Path.join(link, "shop/.git/hooks")],
          endpoint: %{socket: Path.join(dir, "egress/s")}
      }

      %{home: home, drive: drive, link: link, spec: spec}
    end

    test "a writable folder behind a symlinked parent is bound at both its paths",
         %{home: home, drive: drive, link: link, spec: spec} do
      binds = Bubblewrap.arguments(["/usr/bin/true"], [{"HOME", home}], spec) |> pairs()

      for at <- [link, drive] do
        assert {"--bind-try", Path.join(at, "shop")} in binds
        assert {"--ro-bind-try", Path.join(at, "shop/.git/hooks")} in binds
      end
    end

    test "a writable folder inside a read-only one comes after it, at both its paths",
         %{home: home, drive: drive, link: link, spec: spec} do
      binds = Bubblewrap.arguments(["/usr/bin/true"], [{"HOME", home}], spec) |> pairs()

      for at <- [link, drive] do
        outer = index(binds, {"--ro-bind-try", Path.join(at, "mc/providers")})
        assert outer < index(binds, {"--bind-try", Path.join(at, "mc/providers/codex")})
      end
    end

    test "a symlinked writable folder is bound where it is and where it leads",
         %{home: home, drive: drive, spec: spec} do
      leaf = Path.join(home, "shop")
      File.ln_s!(Path.join(drive, "shop"), leaf)

      binds =
        Bubblewrap.arguments(["/usr/bin/true"], [{"HOME", home}], %{spec | workspace: leaf})
        |> pairs()

      assert {"--bind-try", leaf} in binds
      assert {"--bind-try", Path.join(drive, "shop")} in binds
    end

    test "a read-only folder inside a writable one inside a read-only one stays",
         %{home: home, link: link, spec: spec} do
      inner = Path.join(link, "mc/providers/codex/auth")
      File.mkdir_p!(inner)

      binds =
        Bubblewrap.arguments(["/usr/bin/true"], [{"HOME", home}], %{
          spec
          | readable: [Path.join(link, "mc/providers"), inner]
        })
        |> pairs()

      assert index(binds, {"--bind-try", Path.join(link, "mc/providers/codex")}) <
               index(binds, {"--ro-bind-try", inner})
    end

    @bwrap (case Bubblewrap.check() do
              :ok -> false
              {:error, why} -> why
            end)
    @tag skip: @bwrap
    test "in a real sandbox, writable folders take writes through the link and where it leads",
         %{home: home, drive: drive, link: link, spec: spec} do
      writable =
        for at <- [link, drive], sub <- ["shop", "mc/providers/codex"], do: at <> "/" <> sub

      read_only =
        for at <- [link, drive], sub <- ["mc/providers", "shop/.git/hooks"], do: at <> "/" <> sub

      script =
        Enum.map_join(writable ++ read_only, "\n", fn folder ->
          ~s{if echo x > "#{folder}/f" 2>/dev/null; then echo "wrote #{folder}"; fi}
        end)

      [bwrap | args] = Bubblewrap.wrap(["/bin/sh", "-c", script], [{"HOME", home}], spec)
      {output, 0} = System.cmd(bwrap, args, stderr_to_stdout: true)

      for folder <- writable, do: assert(output =~ "wrote #{folder}\n")
      for folder <- read_only, do: refute(output =~ "wrote #{folder}\n")
    end

    # hal-c2/hal-c2#3840
    @tag skip: @bwrap || Loaderless.unavailable()
    test "in a real sandbox, a program behind `env` starts, and fails to, as it does without one",
         %{home: home, spec: spec} do
      run = fn argv ->
        [bwrap | args] = Bubblewrap.wrap(argv, [{"HOME", home}], spec)
        System.cmd(bwrap, args, env: [{"i", "kept"}, {"GONE", "x"}], stderr_to_stdout: true)
      end

      program = Loaderless.copy(Path.join(spec.workspace, "no-loader"))
      report = ["/bin/sh", "-c", ~S(echo "i=$i gone=${GONE-unset}"; exit 127)]

      assert {"i=kept gone=x\n", 127} = run.(report)
      assert {"i=kept gone=unset\n", 127} = run.(["env", "-u", "GONE" | report])

      for env <- [[], ["env", "-u", "GONE"]] do
        assert {said, 125} = run.(env ++ [program])
        assert said =~ "\n[spawner] execvp(): failed: cannot start '#{program}'\n"
      end
    end
  end

  defp lookup(vars), do: fn name -> Map.get(vars, name) end

  defp spec(driver) do
    %{
      driver: if(driver == :seatbelt, do: Seatbelt, else: Bubblewrap),
      provider: "codex",
      workspace: "/work/shop",
      writable: [],
      readable: [],
      protected: ["/work/shop/.git/hooks"],
      hosts: [],
      endpoint:
        if(driver == :seatbelt, do: %{port: 51_000}, else: %{socket: "/run/egress/abc/s"}),
      mc_port: 3780,
      key: "key"
    }
  end

  # The binds among bubblewrap's arguments, as {flag, path}.
  defp pairs(args) do
    args
    |> Enum.chunk_every(3, 1, :discard)
    |> Enum.flat_map(fn
      [flag, path, path] when flag in ["--bind-try", "--ro-bind-try"] -> [{flag, path}]
      _ -> []
    end)
  end

  defp index(list, item),
    do: Enum.find_index(list, &(&1 == item)) || flunk("#{inspect(item)} not bound")
end
