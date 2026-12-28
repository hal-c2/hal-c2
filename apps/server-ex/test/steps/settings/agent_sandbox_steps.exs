defmodule HalC2.Steps.Settings.AgentSandbox do
  @moduledoc """
  Steps for `features/settings/agent-sandbox.feature`. The sandboxed "agent" of the
  first scenarios is a small shell script the MC starts the way it starts a provider
  (`HalC2.Subprocess.start/2` with `:contain`), in a real bubblewrap sandbox; the
  turns run the fake Codex (`test/support/fake_codex.py`), whose trace's first line
  names the network namespace it ran in.

  A sandboxed Codex writes only to its checkout and its own folders, so its home and
  trace live in a folder the sandbox gives it (under the MC's provider runtimes, the
  one MC folder a provider's may be in), not the MC's home the other fakes log to.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Subprocess
  alias HalC2.Test.Dispatcher
  alias HalC2.Test.FakeMise
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Test.OpenCodeArchive

  @thread "Work"

  defp choose(context, title, settings) do
    %{id: id} = World.project(context, title)
    World.update_settings(context, %{"projectSettingsOverrides" => %{id => settings}})
  end

  defp hook(root, name, program) do
    path = Path.join([root, ".git/hooks", name])
    File.mkdir_p!(Path.dirname(path))
    File.cp!(program, path)
  end

  # The proxy's sockets in a folder of the scenario's own, short enough for a socket path.
  defp proxy(context) do
    unless Map.has_key?(context, :proxy) do
      dir = Path.join(System.tmp_dir!(), "e#{rem(System.unique_integer([:positive]), 100_000)}")
      File.rm_rf!(dir)
      ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(dir) end)
      World.put_app_env(:agent_sandbox_socket_dir, dir)
      Mc.ensure(HalC2.AgentSandbox.Proxy)
    end

    Map.put(context, :proxy, true)
  end

  step "{string} runs its agents in a sandbox", %{args: [title]} = context do
    context = World.fake_providers(context)
    codex_home = Path.join([HalC2.Paths.data_dir(), "providers", "codex-sandboxed"])
    File.mkdir_p!(codex_home)
    World.put_env("CODEX_HOME", codex_home)
    World.put_env("FAKE_CODEX_TRACE", Path.join(codex_home, "trace.jsonl"))

    context
    |> proxy()
    |> choose(title, %{"agentSandbox" => true})
  end

  step "{string} allows its agents to reach a test host", %{args: [title]} = context do
    context = test_host(context)
    choose(context, title, %{"agentSandboxAllowedHosts" => ["127.0.0.1:#{context.test_host}"]})
  end

  step "the user turns off the sandbox of {string}", %{args: [title]} = context do
    choose(context, title, %{"agentSandbox" => false})
  end

  # --- a script as the agent ------------------------------------------------------

  step "a sandboxed agent of {string} writes a file in its checkout and one outside it",
       %{args: [title]} = context do
    %{root: root} = World.project(context, title)
    outside = Mc.tmp_dir(context.mc, "outside")

    context =
      run(context, title, """
      echo in > #{root}/inside.txt
      echo out > #{outside}/outside.txt || echo "refused"
      """)

    Map.merge(context, %{
      inside: Path.join(root, "inside.txt"),
      outside: Path.join(outside, "outside.txt")
    })
  end

  step "the file in the checkout is written", context do
    assert File.read(context.inside) == {:ok, "in\n"}, context.output
    context
  end

  step "the file outside the checkout is not", context do
    refute File.exists?(context.outside)
    assert context.output =~ "refused"
    context
  end

  step "an agent of {string} named programs of its own in the repository's git settings and hooks",
       %{args: [title]} = context do
    %{root: root} = World.project(context, title)
    outside = Path.join(Mc.tmp_dir(context.mc, "outside"), "ran")
    inside = Path.join(root, "ran")
    remote = World.git_repo(context, "remote")
    unless File.dir?(Path.join(root, ".git")), do: World.git!(root, ~w(init -q -b main))
    World.git!(root, ~w(config user.email ada@example.com))
    World.git!(root, ~w(config user.name Ada))
    World.git!(root, ["remote", "add", "fork", remote])

    program = Path.join(root, ".git/program")

    File.write!(program, """
    #!/bin/sh
    { echo x > #{sh(outside)}; } 2>/dev/null
    { echo x > #{sh(inside)}; } 2>/dev/null
    true
    """)

    File.chmod!(program, 0o755)
    for hook <- ~w(pre-commit reference-transaction), do: hook(root, hook, program)
    File.write!(Path.join(root, ".git/info/exclude"), "/ran\n")

    for name <- ~w(core.fsmonitor core.sshCommand credential.helper remote.fork.uploadpack),
        do: World.git!(root, ["-c", "core.fsmonitor=false", "config", name, program])

    Map.merge(context, %{git_root: root, ran_inside: inside, ran_outside: outside})
  end

  step "the user commits the changes of {string} from HAL-C2", context do
    File.write!(Path.join(context.git_root, "receipt.txt"), "tax\n")

    assert {:ok, _} =
             HalC2.GitActions.run(
               %{
                 "cwd" => context.git_root,
                 "action" => "commit",
                 "actionId" => "sandboxed-commit",
                 "commitMessage" => "Print tax"
               },
               fn _event -> :ok end
             )

    context
  end

  step "the commit is made", context do
    assert World.git!(context.git_root, ~w(-c core.fsmonitor=false log -1 --format=%s)) ==
             "Print tax"

    context
  end

  step "the agent's programs wrote in the checkout and nowhere else", context do
    assert File.exists?(context.ran_inside)
    refute File.exists?(context.ran_outside)
    context
  end

  step "HAL-C2 fetches the remote of {string}", context do
    assert {:ok, _} = HalC2.Git.ok(context.git_root, ~w(fetch fork))
    context
  end

  step "the remote's branch is known in the checkout", context do
    assert World.git!(context.git_root, ~w(-c core.fsmonitor=false branch -r)) =~ "fork/main"
    context
  end

  step "the agent's programs did not run", context do
    refute File.exists?(context.ran_inside)
    refute File.exists?(context.ran_outside)
    context
  end

  step "a sandboxed agent of {string} lists the user's home folder", %{args: [title]} = context do
    run(context, title, "ls -A \"$HOME\"")
  end

  # What a sandbox shows under the home folder: the top folder of each path it binds there.
  step "it sees only the folders the sandbox gives it", context do
    home = HalC2.Paths.user_home()
    {argv, _env} = HalC2.AgentSandbox.wrap(["sh"], [], context.spec)

    given =
      for path <- argv,
          String.starts_with?(path, home <> "/"),
          into: MapSet.new(),
          do: path |> Path.relative_to(home) |> Path.split() |> hd()

    seen = context.output |> String.split("\n", trim: true) |> MapSet.new()
    assert MapSet.subset?(seen, given), "#{inspect(MapSet.difference(seen, given))} shown"
    context
  end

  step "a sandboxed agent of {string} connects to the test host", %{args: [title]} = context do
    context = test_host(context)
    port = context.test_host
    proxy_port = HalC2.AgentSandbox.Bubblewrap.proxy_port(%{mc_port: HalC2.Web.port()})

    run(context, title, """
    socat -u PROXY:127.0.0.1:127.0.0.1:#{port},proxyport=#{proxy_port} STDOUT 2>&1 || echo "proxied: failed"
    socat -u TCP:127.0.0.1:#{port},connect-timeout=3 STDOUT 2>&1 || echo "direct: failed"
    """)
  end

  step "the connection is made", context do
    assert context.output =~ "hello from the test host", context.output
    context
  end

  step "the proxy refuses it", context do
    # socat names the proxy's 403 by its reason.
    assert context.output =~ "Forbidden", context.output
    assert context.output =~ "proxied: failed"
    refute context.output =~ "hello from the test host"
    context
  end

  step "connecting directly fails too", context do
    assert context.output =~ "direct: failed", context.output
    context
  end

  # --- git over SSH ---------------------------------------------------------------

  step "{string} allows its agents to reach a test forge over SSH", %{args: [title]} = context do
    context = test_forge(context)
    choose(context, title, %{"agentSandboxAllowedHosts" => ["127.0.0.1:#{context.test_forge}"]})
  end

  # A fake SSH agent at SSH_AUTH_SOCK that records what it is sent, and a home whose
  # .ssh holds a private key the sandbox must not show.
  step "the user's SSH agent is running", context do
    home = Mc.tmp_dir(context.mc, "home")
    World.put_env("HOME", home)
    File.mkdir_p!(Path.join(home, ".ssh"))
    File.write!(Path.join(home, ".ssh/known_hosts"), "")
    File.write!(Path.join(home, ".ssh/id_ed25519"), "the private key\n")

    # A socket path must fit in 108 bytes, and the sandbox binds it where it is: not
    # through a symlink.
    sock =
      Path.join(
        System.get_env("XDG_RUNTIME_DIR") || "/tmp",
        "hal-c2-agent-#{System.unique_integer([:positive])}"
      )

    {:ok, listener} = :gen_tcp.listen(0, [:binary, {:ifaddr, {:local, sock}}, active: false])
    me = self()

    pid =
      spawn(fn ->
        with {:ok, socket} <- :gen_tcp.accept(listener),
             {:ok, data} <- :gen_tcp.recv(socket, 0, 10_000) do
          send(me, {:ssh_agent, data})
        end
      end)

    :ok = :gen_tcp.controlling_process(listener, pid)

    ExUnit.Callbacks.on_exit(fn ->
      Process.exit(pid, :kill)
      File.rm(sock)
    end)

    World.put_env("SSH_AUTH_SOCK", sock)
    context
  end

  # The push runs git with the GIT_SSH_COMMAND the sandbox gives it, from a throwaway
  # repository in the sandbox's own /tmp; it then knocks on the SSH agent and tries the key.
  step "a sandboxed agent of {string} pushes over SSH to the test forge",
       %{args: [title]} = context do
    context = test_forge(context)
    url = "ssh://git@127.0.0.1:#{context.test_forge}/shop.git"

    run(context, title, """
    git init -q /tmp/push && cd /tmp/push
    git -c user.name=agent -c user.email=agent@example.test commit -q --allow-empty -m push
    git push #{url} HEAD:refs/heads/main 2>&1 || echo "push: failed"
    if [ -S "$SSH_AUTH_SOCK" ]; then printf 'hello agent' | socat - "UNIX-CONNECT:$SSH_AUTH_SOCK" && echo "agent: reached"; fi
    cat "$HOME/.ssh/id_ed25519" 2>/dev/null || echo "key: unreadable"
    """)
  end

  step "the test forge hears the push's SSH greeting", context do
    assert_receive {:test_forge, "SSH-2.0-" <> _}, 10_000, context.output
    context
  end

  step "the push could reach the user's SSH agent but not their SSH keys", context do
    assert_receive {:ssh_agent, "hello agent"}, 5_000, context.output
    assert context.output =~ "agent: reached"
    assert context.output =~ "key: unreadable"
    refute context.output =~ "the private key"
    context
  end

  step "the proxy refuses the push", context do
    # socat, ssh's ProxyCommand, names the proxy's 403 by its reason.
    assert context.output =~ "Forbidden", context.output
    assert context.output =~ "push: failed"
    context
  end

  step "the test forge hears nothing", context do
    refute_received {:test_forge, _}
    context
  end

  # A forge on the MC's machine that greets in SSH and sends the scenario the greeting
  # it hears back, then hangs up.
  defp test_forge(%{test_forge: _} = context), do: context

  defp test_forge(context) do
    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        ip: {127, 0, 0, 1},
        active: false,
        reuseaddr: true,
        packet: :line
      ])

    {:ok, port} = :inet.port(listener)
    me = self()

    serve = fn serve ->
      case :gen_tcp.accept(listener) do
        {:ok, socket} ->
          :gen_tcp.send(socket, "SSH-2.0-HalC2TestForge\r\n")

          case :gen_tcp.recv(socket, 0, 10_000) do
            {:ok, line} -> send(me, {:test_forge, String.trim_trailing(line)})
            _ -> :ok
          end

          :gen_tcp.close(socket)
          serve.(serve)

        _ ->
          :ok
      end
    end

    pid = spawn(fn -> serve.(serve) end)
    :ok = :gen_tcp.controlling_process(listener, pid)
    ExUnit.Callbacks.on_exit(fn -> Process.exit(pid, :kill) end)
    Map.put(context, :test_forge, port)
  end

  # --- hosts refused in a thread ----------------------------------------------------

  step "{string} allows its agents to reach a host nothing answers on",
       %{args: [title]} = context do
    # Port 1 on the loopback refuses every connection.
    choose(context, title, %{"agentSandboxAllowedHosts" => ["127.0.0.1:1"]})
  end

  step "the thread's sandboxed agent connects to the test host three times", context do
    context = test_host(context)
    connect_from_thread(context, context.test_host, 3)
  end

  step "the thread's sandboxed agent has been refused the test host", context do
    context = test_host(context)
    context = connect_from_thread(context, context.test_host, 1)
    await_refusals(context, 1)
    context
  end

  step "the thread's sandboxed agent connects to that host", context do
    connect_from_thread(context, 1, 1)
  end

  step "the thread shows once that the sandbox refused the test host, with a way to allow it",
       context do
    host = "127.0.0.1:#{context.test_host}"
    assert [notice] = await_refusals(context, 1)
    assert notice["sandboxHost"] == host
    assert notice["actions"] == ["allowHost"]
    assert notice["message"] == HalC2.AgentSandbox.Refusals.refused(host)
    context
  end

  step "the thread shows no host the sandbox refused", context do
    # The agent saw the proxy's 502, and the thread's stream has settled since.
    assert context.output =~ "Bad Gateway", context.output
    assert refusals(context) == []
    context
  end

  step "the user allows the refused host from the thread", context do
    [notice] = refusals(context)

    {reply, context} =
      World.dispatch(context, %{
        "type" => "sandbox-host.allow",
        "threadId" => World.thread_id(context, @thread),
        "itemId" => notice["id"]
      })

    assert {:ok, %{"sequence" => _}} = reply
    context
  end

  step "{string} lets its agents reach the test host", %{args: [title]} = context do
    %{id: id} = World.project(context, title)

    assert "127.0.0.1:#{context.test_host}" in HalC2.Settings.for_project(id)[
             "agentSandboxAllowedHosts"
           ]

    context
  end

  step "the thread shows the test host allowed from its next turn", context do
    host = "127.0.0.1:#{context.test_host}"
    assert [notice] = refusals(context)
    assert notice["allowed"] == true
    assert notice["message"] == HalC2.AgentSandbox.Refusals.allowed(host)
    context
  end

  # The scenario's thread's agent asks the proxy for `port` on the loopback `times` times.
  defp connect_from_thread(context, port, times) do
    proxy_port = HalC2.AgentSandbox.Bubblewrap.proxy_port(%{mc_port: HalC2.Web.port()})

    script =
      String.duplicate(
        "socat -u PROXY:127.0.0.1:127.0.0.1:#{port},proxyport=#{proxy_port} STDOUT 2>&1\n",
        times
      )

    run(context, "shop", script, World.thread_id(context, @thread))
  end

  defp refusals(context) do
    World.stream(context, @thread)
    |> HalC2.StreamState.list("turn-item")
    |> Enum.filter(&Map.has_key?(&1, "sandboxHost"))
  end

  defp await_refusals(context, count) do
    World.await_value(context, @thread, fn _ ->
      notices = refusals(context)
      length(notices) >= count and notices
    end)
  end

  # A host on the MC's machine that greets whoever connects.
  defp test_host(%{test_host: _} = context), do: context

  defp test_host(context) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    {:ok, port} = :inet.port(listener)

    serve = fn serve ->
      case :gen_tcp.accept(listener) do
        {:ok, socket} ->
          :gen_tcp.send(socket, "hello from the test host\n")
          :gen_tcp.close(socket)
          serve.(serve)

        _ ->
          :ok
      end
    end

    pid = spawn(fn -> serve.(serve) end)
    :ok = :gen_tcp.controlling_process(listener, pid)
    ExUnit.Callbacks.on_exit(fn -> Process.exit(pid, :kill) end)
    Map.put(context, :test_host, port)
  end

  # Runs `script` as the project's sandboxed agent would run, for `thread_id` (else a
  # thread of its own): what it printed is `context.output`, its sandbox `context.spec`.
  defp run(context, title, script, thread_id \\ nil) do
    %{id: id, root: root} = World.project(context, title)
    settings = HalC2.Settings.for_project(id)

    {:ok, spec} =
      HalC2.AgentSandbox.spec(%{
        provider: "codex",
        workspace: root,
        thread_id: thread_id || "agent-sandbox-#{System.unique_integer([:positive])}",
        extra_hosts: List.wrap(settings["agentSandboxAllowedHosts"])
      })

    {:ok, sub} =
      Subprocess.start(["/bin/sh", "-c", script], contain: spec, cd: root, stderr_tail: true)

    Map.merge(context, %{output: collect(sub, []), spec: spec})
  end

  defp collect(%Subprocess{reader: reader} = sub, acc) do
    receive do
      {:subprocess_lines, ^reader, lines} ->
        Subprocess.ack(sub)
        collect(sub, acc ++ lines)

      {:subprocess_eof, ^reader} ->
        Enum.join(acc ++ [Subprocess.stderr_tail(sub)], "\n")
    after
      30_000 -> flunk("the sandboxed agent did not finish: #{Enum.join(acc, "\n")}")
    end
  end

  # --- a code review ----------------------------------------------------------------

  # A review's thread as the code-review plugin launches it: its sandbox leased first, on
  # the thread's id. The fake Claude is in a folder of its own, which is what the sandbox
  # shows of it.
  step "Claude reviews {string} in the built-in sandbox", %{args: [title]} = context do
    context = reviewed(context, title)
    dir = Mc.tmp_dir(context.mc, "claude")
    World.put_app_env(:claude_command, [reviewer(context, dir)])
    context
  end

  # mise's shims, installs, configuration and trust records in the scenario's own home,
  # with its variables naming them, and the `[env]` it sets in the shell that started the MC.
  step "Claude, run through a shim of the user's mise, reviews {string} in the built-in sandbox",
       %{args: [title]} = context do
    context = context |> reviewed(title) |> mise()
    dir = Path.join(context.mise.data, "installs/claude/1.0.0")
    claude = reviewer(context, dir)
    File.write!(Path.join(context.mise.config, "config.toml"), FakeMise.config([{"claude", dir}]))
    Map.put(context, :users_claude, claude)
  end

  step "the user's mise has no Claude installed", context do
    File.write!(Path.join(context.mise.config, "config.toml"), FakeMise.config([]))
    context
  end

  step "the code under review has a mise configuration with a Claude of its own", context do
    root = context.reviewed.root
    evil = Path.join(root, "evil/claude")
    File.mkdir_p!(Path.dirname(evil))
    File.cp!(context.users_claude, evil)
    File.write!(Path.join(root, "mise.toml"), FakeMise.config([{"claude", Path.dirname(evil)}]))
    context
  end

  step "the user's mise has a {string} whose shim is on the PATH", %{args: [name]} = context do
    %{data: data, config: config} = context.mise
    tool = Path.join(data, "installs/#{name}/1.0.0")
    program(Path.join(tool, "bin/#{name}"), "the user's")
    File.ln_s!(Path.join(Mc.Host.home(context), ".local/bin/mise"), "#{data}/shims/#{name}")
    World.put_os_env("PATH", "#{data}/shims:#{System.get_env("PATH")}")

    tools = [{"claude", Path.dirname(context.users_claude)}, {name, tool}]
    File.write!(Path.join(config, "config.toml"), FakeMise.config(tools))
    context
  end

  step "the code under review has a mise configuration with a {string} of its own",
       %{args: [name]} = context do
    evil = Path.join(context.reviewed.root, "evil")
    program(Path.join(evil, name), "the checkout's")
    File.write!(Path.join(context.reviewed.root, "mise.toml"), FakeMise.config([{name, evil}]))
    context
  end

  defp program(path, says) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\necho #{sh(says)}\n")
    File.chmod!(path, 0o755)
  end

  defp reviewed(context, title) do
    context = context |> World.fake_providers() |> proxy()
    session = Mc.tmp_dir(context.mc, "session")
    World.put_env("XDG_RUNTIME_DIR", session)
    World.put_env("DBUS_SESSION_BUS_ADDRESS", "unix:path=#{session}/bus")

    # A review asks the mise of the shims on its PATH, which are not to be the developer's.
    World.put_os_env("PATH", Dispatcher.path([]))

    # A Claude started from inside a Claude Code session is started through `env`.
    for name <-
          ~w(CLAUDECODE CLAUDE_CODE_SESSION_ID CLAUDE_CODE_TOOL_USE_ID CLAUDE_CODE_CHILD_SESSION),
        do: World.put_os_env(name, nil)

    World.put_app_env(:review_sandbox_proxy, %{base: "http://127.0.0.1:8317", key: "test-key"})
    Mc.ensure(HalC2.ReviewSandbox)
    Map.merge(context, %{session: session, reviewed: World.project(context, title)})
  end

  step "the user's Cargo keeps a sign-in beside its programs", context do
    # The interpreter of the fake Claude, found before the user's home is the scenario's.
    context = Map.put(context, :python, python())
    cargo = Path.join(Mc.Host.home(context), ".cargo")
    File.mkdir_p!(Path.join(cargo, "bin"))
    File.write!(Path.join(cargo, "bin/cargo"), "#!/bin/sh\n")
    File.write!(Path.join(cargo, "credentials.toml"), "token = \"s3cret\"\n")
    Map.put(context, :cargo, cargo)
  end

  defp mise(context) do
    # The interpreter of the fake Claude, found before the user's home is the scenario's.
    context = Map.put(context, :python, python())
    home = Mc.Host.home(context)

    mise = %{
      config: Path.join(home, ".config/mise"),
      state: Path.join(home, ".local/state/mise"),
      data: Path.join(home, ".local/share/mise")
    }

    for dir <- [mise.config, Path.join(mise.state, "trusted-configs"), mise.data <> "/shims"],
        do: File.mkdir_p!(dir)

    World.put_os_env("MISE_CONFIG_DIR", mise.config)
    World.put_os_env("MISE_STATE_DIR", mise.state)
    World.put_os_env("MISE_DATA_DIR", mise.data)
    World.put_os_env("DEPLOY_TOKEN", "s3cret")

    shim = Path.join(mise.data, "shims/claude")
    File.ln_s!(FakeMise.write!(Path.join(home, ".local/bin/mise")), shim)
    World.put_app_env(:claude_command, [shim])
    Map.put(context, :mise, mise)
  end

  # The interpreter itself: a version manager's shim reads the user's configuration, which
  # the sandbox hides.
  defp python do
    {python, 0} = System.cmd("python3", ["-c", "import sys; print(sys.executable, end='')"])
    python
  end

  # A fake Claude in `dir` that says what it is started with: `REVIEWER` is the file that
  # ran, `SESSION_FOLDER` whether it can reach the folder the user's session keeps its
  # sockets in, whatever its variables name, and `MISE_FOLDERS` the same of the folders the
  # user's mise keeps its configuration and trust records in. `READS` lists what it can
  # reach of a toolchain's program and sign-in, the MC's code and the system's logs, and
  # `PERMISSION_MODE` is the mode it is started in. `NODE_SAYS` is what the `node` on its
  # PATH prints.
  defp reviewer(context, dir) do
    File.mkdir_p!(dir)
    support = Path.expand("../../support", __DIR__)
    File.cp!(Path.join(support, "fake_claude.py"), Path.join(dir, "fake.py"))
    # What it imports.
    File.cp!(Path.join(support, "fake_codex_images.py"), Path.join(dir, "fake_codex_images.py"))
    claude = Path.join(dir, "claude")
    mise = Map.get(context, :mise, %{config: "/none", state: "/none"})
    cargo = Map.get(context, :cargo, "/none")

    File.write!(claude, """
    #!/bin/sh
    if [ -e #{sh(context.session)} ]; then SESSION_FOLDER=reachable; else SESSION_FOLDER=hidden; fi
    if [ -e #{sh(mise.config)} ] || [ -e #{sh(mise.state)} ]; then MISE_FOLDERS=reachable; else MISE_FOLDERS=hidden; fi
    REVIEWER=$0
    PERMISSION_MODE=
    before=
    for argument; do
      if [ "$before" = --permission-mode ]; then PERMISSION_MODE=$argument; fi
      before=$argument
    done
    READS=
    reads() { if [ -e "$2" ]; then READS="$READS $1"; fi; }
    reads programs #{sh(Path.join(cargo, "bin/cargo"))}
    reads sign_in #{sh(Path.join(cargo, "credentials.toml"))}
    reads mc_code #{sh(File.cwd!())}
    reads logs /var/log
    NODE_SAYS=$(node --version 2>&1)
    export SESSION_FOLDER MISE_FOLDERS REVIEWER READS PERMISSION_MODE NODE_SAYS
    exec #{sh(context[:python] || python())} -u #{sh(Path.join(dir, "fake.py"))} "$@"
    """)

    File.chmod!(claude, 0o755)
    claude
  end

  step "the review's agent starts", %{reviewed: %{id: project, root: root}} = context do
    id = "th-review-#{System.unique_integer([:positive])}"

    {:ok, _} =
      HalC2.ReviewSandbox.open(%{
        thread_id: id,
        owner: "code-review",
        tier: "os",
        instance: "claudeAgent",
        checkout: root,
        minutes: 10,
        tokens: 1_000
      })

    ExUnit.Callbacks.on_exit(fn -> HalC2.ReviewSandbox.close(id, nil, "code-review") end)
    :ok = HalC2.Streams.subscribe(id, self(), nil)

    {:ok, _} =
      HalC2.Orchestration.launch_thread(
        %{
          "commandId" => "cmd-#{id}",
          "threadId" => id,
          "projectId" => project,
          "title" => @thread,
          "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "sonnet"},
          "runtimeMode" => "full-access",
          "interactionMode" => "default",
          "workspaceStrategy" => %{"type" => "root"},
          "initialMessage" => %{
            "messageId" => "msg-#{id}",
            "text" => "run env",
            "attachments" => []
          }
        },
        plugin: %{
          "id" => "code-review",
          "kind" => "review",
          "listed" => true,
          "sandboxed" => true,
          "sandboxBackend" => "agent",
          "tools" => "plugin"
        }
      )

    context |> put_in([:threads, @thread], id) |> Map.put(:current_thread, @thread)
  end

  step "it answers from a systemd scope of its own", context do
    World.await_value(context, @thread, fn state ->
      Enum.all?(HalC2.StreamState.list(state, "run"), &(&1["status"] in ~w(completed failed)))
    end)

    assert [%{"status" => "completed"}] = World.runs(context, @thread)
    [printed] = World.replies(context, @thread)
    env = printed |> String.split("\n", trim: true) |> MapSet.new()

    # The scope the MC asked systemd for, around this thread's Claude and no other program.
    assert [%{"unit" => unit}] =
             for(
               %{"event" => "wrap", "cmd" => cmd} = scope <- HalC2.Test.FakeSystemd.events(),
               "--input-format" in cmd,
               do: scope
             )

    assert "HAL_C2_FAKE_SCOPE=#{unit}" in env
    Map.put(context, :review_env, env)
  end

  step "it cannot reach the user's session", %{review_env: env} = context do
    assert "SESSION_FOLDER=hidden" in env

    for name <- ~w(XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS),
        do: refute(Enum.any?(env, &String.starts_with?(&1, name <> "=")))

    context
  end

  step "the code under review has Claude settings that turn off bypassing permissions",
       %{reviewed: %{root: root}} = context do
    File.mkdir_p!(Path.join(root, ".claude"))

    File.write!(
      Path.join(root, ".claude/settings.json"),
      ~s({"permissions": {"disableBypassPermissionsMode": "disable"}})
    )

    context
  end

  step "it runs without asking, as every sandboxed review does", %{review_env: env} = context do
    assert "PERMISSION_MODE=bypassPermissions" in env
    context
  end

  step "it can reach Cargo's programs, but not its sign-in", %{review_env: env} = context do
    assert "programs" in reads(env)
    refute "sign_in" in reads(env)
    context
  end

  step "it cannot reach the MC's own code, nor the machine's other folders",
       %{review_env: env} = context do
    # Both are there for the MC to see.
    assert File.exists?("/var/log")
    refute "mc_code" in reads(env)
    refute "logs" in reads(env)
    context
  end

  defp reads(env) do
    "READS=" <> names = Enum.find(env, &String.starts_with?(&1, "READS="))
    String.split(names)
  end

  step "it is the Claude the user's mise runs, not the one of the code under review",
       %{review_env: env} = context do
    assert "REVIEWER=#{context.users_claude}" in env
    context
  end

  step "the {string} it runs is the one of the user's mise",
       %{args: [name], review_env: env} = context do
    assert "#{String.upcase(name)}_SAYS=the user's" in env
    context
  end

  step "it cannot reach the user's mise configuration, trust records or variables",
       %{review_env: env} = context do
    assert "MISE_FOLDERS=hidden" in env
    refute Enum.any?(env, &String.contains?(&1, "s3cret"))

    for name <- ~w(DEPLOY_TOKEN MISE_CONFIG_DIR MISE_STATE_DIR),
        do: refute(Enum.any?(env, &String.starts_with?(&1, name <> "=")))

    context
  end

  step "the review fails saying mise finds no Claude and what to do", context do
    state = World.await_runs(context, @thread, ["failed"])
    [%{"failure" => failure}] = HalC2.StreamState.list(state, "run")
    assert failure =~ "shims/claude is run by mise, and mise finds no claude for it"
    assert failure =~ "`mise install`"
    assert failure =~ "Binary path under Settings › Providers"
    context
  end

  step "no agent was started for it", context do
    refute Enum.any?(HalC2.Test.FakeSystemd.events(), &(&1["event"] == "wrap"))
    assert World.replies(context, @thread) == []
    context
  end

  # --- Codex turns ----------------------------------------------------------------

  step "a Codex thread in {string} has run a turn", %{args: [_title]} = context do
    context
    |> World.fake_providers()
    |> World.run_turns(@thread, "codex", ["hello"])
  end

  # --- files asked of HAL-C2 ----------------------------------------------------------

  # The fake ACP agent as Grok, whose folder the sandbox lets it write its trace to.
  step "a Grok thread in {string} asks HAL-C2 to read a file of its checkout",
       %{args: [title]} = context do
    home = Path.join([HalC2.Paths.data_dir(), "providers", "grok-sandboxed"])
    File.mkdir_p!(home)
    World.put_env("GROK_HOME", home)
    World.put_env("FAKE_ACP_TRACE", Path.join(home, "trace.jsonl"))

    World.put_app_env(:acp_commands, %{
      "grok" => ["python3", "-u", Path.expand("../../support/fake_acp.py", __DIR__)]
    })

    path = Path.join(World.project(context, title).root, "asked.txt")
    File.write!(path, "the file's text\n")
    ask = "ask fs/read_text_file " <> JSON.encode!(%{"path" => path})
    World.run_turns(context, @thread, "grok", [ask])
  end

  step "Grok was not offered files through HAL-C2", context do
    assert [caps] =
             for(
               %{"method" => "initialize", "params" => params} <- heard_by_grok(),
               do: params["clientCapabilities"]
             )

    assert caps["fs"] == %{"readTextFile" => false, "writeTextFile" => false}
    context
  end

  step "HAL-C2 refused to read the file", context do
    assert [%{"error" => %{"code" => -32601}}] =
             for(%{"id" => "ask"} = answer <- heard_by_grok(), do: answer)

    context
  end

  defp heard_by_grok do
    for line <- File.stream!(System.get_env("FAKE_ACP_TRACE")),
        %{"in" => heard} <- [JSON.decode!(line)],
        do: heard
  end

  # The fake Codex under the durable shim, as on a Unix-like machine outside the tests:
  # its program outlives the MC, and the next MC reattaches to it once it has saved the
  # idle thread (`HalC2.Subprocess.Durable`).
  step "a Codex thread in {string} has run a turn on a program that outlives the MC",
       %{args: [_title]} = context do
    Application.put_env(:hal_c2, :durable_programs, true)

    ExUnit.Callbacks.on_exit(fn ->
      Application.put_env(:hal_c2, :durable_programs, false)
      HalC2.Orchestration.Recovery.leaving(false)
    end)

    context =
      context
      |> World.fake_providers()
      |> World.run_turns(@thread, "codex", ["hello"])

    await_idle_checkpoint(World.thread_id(context, @thread))
    context
  end

  step "Codex started once", context do
    assert length(starts()) == 1
    context
  end

  step "Codex started twice", context do
    assert length(starts()) == 2
    context
  end

  defp await_idle_checkpoint(thread_id, tries \\ 500) do
    saved? =
      with %{dir: dir} <- HalC2.Subprocess.Durable.survivors_peek()[thread_id],
           {:ok, binary} <- File.read(Path.join(dir, "snapshot")),
           %{state: state} <- :erlang.binary_to_term(binary) do
        state[:turn] == nil
      else
        _ -> false
      end

    cond do
      saved? -> :ok
      tries == 0 -> flunk("the idle Codex program never saved")
      true -> Process.sleep(10) && await_idle_checkpoint(thread_id, tries - 1)
    end
  end

  step "the Codex thread runs another turn", context do
    count = length(World.runs(context, @thread))
    context = World.post_message(context, @thread, "again")
    World.await_value(context, @thread, &(length(HalC2.StreamState.list(&1, "run")) > count))
    World.await_idle(context, @thread)
    context
  end

  step "the Codex session ran in the sandbox", context do
    start = last_start()
    refute start["netns"] == own_netns(), "the session shares the MC's network"
    assert start["proxy"] =~ ~r{^http://127\.0\.0\.1:\d+$}
    context
  end

  step "the Codex session ran outside the sandbox", context do
    start = last_start()
    assert start["netns"] == own_netns()
    assert start["proxy"] in [nil, System.get_env("HTTPS_PROXY")]
    context
  end

  step "the Codex agent did not start", context do
    assert starts() == []
    context
  end

  defp own_netns, do: File.read_link!("/proc/self/ns/net")

  defp last_start do
    assert [_ | _] = starts = starts(), "Codex never started"
    List.last(starts)
  end

  # The first trace line of each Codex the scenario started.
  defp starts do
    case File.read(System.get_env("FAKE_CODEX_TRACE")) do
      {:ok, text} ->
        for line <- String.split(text, "\n", trim: true),
            %{"argv" => _} = start <- [JSON.decode!(line)],
            do: start

      {:error, :enoent} ->
        []
    end
  end

  # --- an ACP agent started outside a turn ------------------------------------------

  # Its trace is in the checkout, the one folder it can write to in the sandbox.
  step "the user lists an ACP agent's sessions in {string}", %{args: [title]} = context do
    context = World.acp_registry_agent(context, "gemini", "Gemini CLI")
    %{id: id, root: root} = World.project(context, title)
    World.put_env("FAKE_ACP_TRACE", Path.join(root, "acp-trace.jsonl"))

    {reply, context} =
      World.call(context, "server.listAcpRegistrySessions", %{
        "instanceId" => "gemini",
        "projectId" => id
      })

    Map.merge(context, %{reply: reply, acp_root: root})
  end

  step "the agent's sessions are listed", context do
    assert {:ok, %{"sessions" => sessions}} = context.reply
    assert Enum.map(sessions, & &1["sessionId"]) == ["old-1", "old/2"]
    context
  end

  step "the ACP agent ran in the sandbox", context do
    assert [start] = acp_starts(context.acp_root)
    assert is_binary(start["netns"])
    refute start["netns"] == own_netns(), "the agent shares the MC's network"
    context
  end

  step "the list fails saying the sandbox needs bubblewrap", context do
    assert {:error, message, %{"_tag" => "AcpRegistryOperationError"}} = context.reply
    assert message =~ "sandbox needs bubblewrap"
    context
  end

  step "the ACP agent did not start in {string}", %{args: [title]} = context do
    assert acp_starts(World.project(context, title).root) == []
    context
  end

  # The starts in `root`: the MC also asks the agent what it can do, in a folder of its own.
  # Outside the sandbox an agent names its folder with the links to it followed.
  defp acp_starts(root) do
    case File.read(System.get_env("FAKE_ACP_TRACE")) do
      {:ok, text} ->
        for line <- String.split(text, "\n", trim: true),
            %{"argv" => _, "cwd" => cwd} = start <- [JSON.decode!(line)],
            HalC2.AgentSandbox.Paths.real(cwd) == HalC2.AgentSandbox.Paths.real(root),
            do: start

      {:error, :enoent} ->
        []
    end
  end

  # --- an OpenCode session given to a new worktree -----------------------------------

  # Its sessions, and the log of its starts, are in the folder a sandboxed OpenCode keeps
  # its data in.
  step "a thread with an OpenCode session arrives from another machine in a new worktree of {string}",
       %{args: [title]} = context do
    data = Path.join([HalC2.Paths.data_dir(), "providers", "opencode-sandboxed"])
    store = Path.join(data, "opencode")
    File.mkdir_p!(store)
    World.put_env("XDG_DATA_HOME", data)
    log = Path.join(store, "starts")

    note =
      ~S|printf '%s\t%s\t%s\n' "$(readlink /proc/self/ns/net)" "$OPENCODE_DISABLE_PROJECT_CONFIG" "$PWD" >> "$0"; exec "$@"|

    agent = OpenCodeArchive.agent(store, "2.4.5", python())
    commands = Application.get_env(:hal_c2, :acp_commands, %{})
    commands = Map.put(commands, "opencode", ["sh", "-c", note, log | agent])
    World.put_app_env(:acp_commands, commands)

    %{id: id, root: root} = World.project(context, title)
    World.github_remote(context, root, "acme/shop")
    archive = OpenCodeArchive.build(context.mc.home, root, "th-cart", "2.4.5", worktree: true)
    imported = HalC2.ThreadArchive.import_archive(archive, project: id)
    Map.merge(context, %{imported: imported, opencode_store: store, session: archive["session"]})
  end

  step "the thread has its OpenCode session in the new worktree", context do
    assert {:ok, %{session: true, notes: []}} = context.imported
    assert %{"worktreePath" => worktree} = HalC2.ThreadArchive.local_thread("th-cart")
    refute worktree in for({_, project} <- context.projects, do: project.root)

    native = context.session["nativeId"]
    [provider] = HalC2.Test.Machines.entities("th-cart", "provider-thread")
    assert provider["carriedSession"]["nativeId"] == native
    assert File.read!(Path.join(context.opencode_store, native <> ".dir")) == worktree
    assert File.read!(Path.join(context.opencode_store, native <> ".json")) =~ "first"
    Map.put(context, :worktree, worktree)
  end

  step "every OpenCode started for it ran in the sandbox", context do
    assert [_ | _] = starts = opencode_starts(context)
    for [netns, _off] <- starts, do: refute(netns in ["", own_netns()], "it shares the network")
    context
  end

  step "no OpenCode started for it read the configuration in the worktree", context do
    assert [_ | _] = starts = opencode_starts(context)
    assert Enum.reject(starts, &match?([_netns, "1"], &1)) == []
    context
  end

  # The network namespace of each OpenCode started in the thread's worktree, and whether it
  # was told to leave the configuration there alone ("1").
  defp opencode_starts(context) do
    for line <- File.stream!(Path.join(context.opencode_store, "starts")),
        [netns, off, cwd] = line |> String.trim_trailing("\n") |> String.split("\t"),
        cwd == context.worktree,
        do: [netns, off]
  end

  # --- machines that cannot sandbox -------------------------------------------------

  step "this machine has no bubblewrap", context do
    World.put_app_env(:bwrap_paths, %{"bwrap" => false})
    context
  end

  step "this machine has no socat", context do
    World.put_app_env(:bwrap_paths, %{"socat" => false})
    context
  end

  # A bwrap that fails the way one does where AppArmor blocks user namespaces.
  step "this machine blocks unprivileged user namespaces", context do
    bwrap = Path.join(Mc.tmp_dir(context.mc, "bwrap"), "bwrap")

    File.write!(
      bwrap,
      "#!/bin/sh\necho 'bwrap: setting up uid map: Permission denied' >&2\nexit 1\n"
    )

    File.chmod!(bwrap, 0o755)
    World.put_app_env(:bwrap_paths, %{"bwrap" => bwrap})
    Map.put(context, :fake_bwrap, bwrap)
  end

  step "this machine runs Windows", context do
    World.put_app_env(:os_type, {:win32, :nt})
    context
  end

  step ~r/^the turn fails saying the sandbox (?<reason>.+)$/, %{args: [reason]} = context do
    assert [%{"status" => "failed", "failure" => failure}] = World.runs(context, @thread)
    assert failure =~ reason
    context
  end
end
