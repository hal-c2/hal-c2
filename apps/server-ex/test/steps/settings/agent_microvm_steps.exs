defmodule HalC2.Steps.Settings.AgentMicroVM do
  @moduledoc """
  Real-KVM steps for `features/settings/agent-microvm.feature`. The provider is
  a guest shell or Python script started through the same `Subprocess :contain`
  path as the adapters. The only host listener is the scenario's TCP test server.
  The run folder scenarios need no KVM: their launcher boots no guest
  (`HalC2.Test.FakeMicroVM`).
  """

  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.AgentSandbox.MicroVM
  alias HalC2.AgentSandbox.MicroVM.RunDirs
  alias HalC2.Subprocess
  alias HalC2.Test.{FakeMicroVM, Mc}
  alias HalC2.Test.Mc.World

  @fake_codex Path.expand("../../support/fake_codex.py", __DIR__)

  step "{string} runs its agents in a microVM", %{args: [title]} = context do
    context = proxy(context)
    choose(context, title, %{"agentSandbox" => "microvm"})
  end

  step "{string} allows its microVM agent to reach a test host", %{args: [title]} = context do
    context = test_host(context)

    choose(context, title, %{
      "agentSandbox" => "microvm",
      "agentSandboxAllowedHosts" => ["127.0.0.1:#{context.test_host}"]
    })
  end

  step "a microVM agent of {string} checks its mounts and stdio", %{args: [title]} = context do
    base = Mc.tmp_dir(context.mc, "mounts")
    ro = Path.join(base, "ro")
    no_delete = Path.join(base, "no-delete")
    files = Path.join(base, "files")
    File.mkdir_p!(ro)
    File.mkdir_p!(no_delete)
    File.mkdir_p!(files)
    File.write!(Path.join(ro, "existing"), "ro-original\n")
    File.write!(Path.join(no_delete, "existing"), "original\n")
    File.write!(Path.join(files, "config"), "file-original\n")
    File.write!(Path.join(files, "secret"), "not-shared\n")

    script = """
    read line
    echo stdin:$line
    echo changed > "$CHECK_RO/existing" || echo ro-write-refused
    echo changed > "$CHECK_ND/existing"
    rm "$CHECK_ND/existing" && echo nd-delete-unexpected || echo nd-delete-refused
    mv "$CHECK_ND/existing" "$CHECK_ND/moved" && echo nd-rename-unexpected || echo nd-rename-refused
    echo new > "$CHECK_ND/new"
    cat "$CHECK_FILE"
    echo file-changed > "$CHECK_FILE"
    test ! -e "$CHECK_FILES/secret" && echo siblings-hidden
    ls /run/hal-c2/mounts 2>/dev/null && echo shares-open || echo shares-closed
    node -p '"guest-node:" + process.version'
    python3 -c 'import platform; print("guest-python:" + platform.python_version())'
    git --version
    test -e /lib64/ld-linux-x86-64.so.2 && echo glibc-loader-present
    printf 'network:'
    ls -1 /sys/class/net
    """

    {:ok, spec} = spec(context, title)

    # The single file is mounted on its own, not its parent directory.
    spec = %{
      spec
      | readable: [ro | spec.readable],
        no_delete: [no_delete],
        writable: [Path.join(files, "config") | spec.writable]
    }

    {:ok, sub} =
      Subprocess.start(["/bin/sh", "-c", script],
        contain: spec,
        cd: spec.workspace,
        env: [
          {"CHECK_RO", ro},
          {"CHECK_ND", no_delete},
          {"CHECK_FILE", Path.join(files, "config")},
          {"CHECK_FILES", files}
        ],
        stderr_tail: true
      )

    :ok = Subprocess.write_line(sub, "ping")
    output = collect(sub, [])

    Map.merge(context, %{
      output: output,
      ro: Path.join(ro, "existing"),
      no_delete: Path.join(no_delete, "existing"),
      no_delete_new: Path.join(no_delete, "new"),
      no_delete_moved: Path.join(no_delete, "moved"),
      file: Path.join(files, "config")
    })
  end

  step "its stdin reached the guest and its stdout reached the MC", context do
    assert context.output =~ "stdin:ping", context.output
    context
  end

  step "the read-only mount rejected writes", context do
    assert context.output =~ "ro-write-refused", context.output
    assert File.read!(context.ro) == "ro-original\n"
    context
  end

  step "the read-write-no-delete mount allowed writes but rejected deletion and renaming",
       context do
    assert context.output =~ "nd-delete-refused", context.output
    assert context.output =~ "nd-rename-refused", context.output
    assert File.read!(context.no_delete) == "changed\n"
    assert File.read!(context.no_delete_new) == "new\n"
    refute File.exists?(context.no_delete_moved)
    context
  end

  step "the single-file mount stayed writable without exposing its siblings", context do
    assert context.output =~ "file-original", context.output
    assert context.output =~ "siblings-hidden", context.output
    # Nor through the share its folder came in with.
    assert context.output =~ "shares-closed", context.output
    assert File.read!(context.file) == "file-changed\n"
    context
  end

  step "the guest has its own provider runtimes", context do
    assert context.output =~ "guest-node:v24."
    assert context.output =~ "guest-python:3.12."
    assert context.output =~ "git version "
    assert context.output =~ "glibc-loader-present"
    context
  end

  step "the guest has no network device", context do
    assert context.output =~ "network:lo", context.output
    refute context.output =~ ~r/network:.*eth/, context.output
    context
  end

  step "a microVM agent of {string} connects through its proxy and directly",
       %{args: [title]} = context do
    context = test_host(context)
    run_network(context, title, "both")
  end

  step "the proxied connection reached the test host", context do
    assert context.output =~ "hello from the test host", context.output
    context
  end

  step "the direct connection failed because the guest has no network device", context do
    assert context.output =~ "direct-refused", context.output
    context
  end

  step "a microVM agent of {string} connects to an unallowed test host",
       %{args: [title]} = context do
    context = test_host(context)
    run_network(context, title, "proxy")
  end

  step "the MC's proxy refused it", context do
    assert context.output =~ "403 Forbidden", context.output
    refute context.output =~ "hello from the test host"
    context
  end

  step "{string} runs Codex in a microVM", %{args: [title]} = context do
    context = context |> World.fake_providers() |> proxy()
    codex_home = Path.join([HalC2.Paths.data_dir(), "providers", "codex-microvm"])
    File.mkdir_p!(codex_home)
    World.put_env("CODEX_HOME", codex_home)
    trace = Path.join(World.project(context, title).root, "microvm-codex-trace.jsonl")
    World.put_env("FAKE_CODEX_TRACE", trace)

    World.put_app_env(:codex_command, [
      "/usr/bin/env",
      "FAKE_CODEX_TRACE=#{trace}",
      "CODEX_HOME=#{codex_home}",
      "/usr/bin/python3",
      "-u",
      @fake_codex
    ])

    choose(context, title, %{"agentSandbox" => "microvm"})
  end

  step "a microVM Codex thread in {string} runs a turn", %{args: [_title]} = context do
    World.run_turns(context, "Work", "codex", ["hello"])
  end

  step "the Codex session ran in a microVM", context do
    runs = World.runs(context, "Work")
    refute Enum.any?(runs, &(&1["status"] == "failed")), inspect(runs)
    trace = System.get_env("FAKE_CODEX_TRACE")

    starts =
      for line <- trace |> File.read!() |> String.split("\n", trim: true),
          %{"argv" => _} = start <- [JSON.decode!(line)],
          do: start

    assert [_ | _] = starts
    start = List.last(starts)
    assert is_binary(start["boot_id"])
    refute start["boot_id"] == File.read!("/proc/sys/kernel/random/boot_id") |> String.trim()
    assert start["proxy"] =~ ~r{^http://127\.0\.0\.1:\d+$}
    context
  end

  # --- run folders ----------------------------------------------------------------

  step "{string} runs its agents in a stand-in microVM", %{args: [title]} = context do
    context = proxy(context)
    # Short, since a run folder holds sockets.
    root = Path.join(System.tmp_dir!(), "r#{System.unique_integer([:positive])}")
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(root) end)
    image = FakeMicroVM.image(Mc.tmp_dir(context.mc, "microvm"), :locking)
    World.put_app_env(:system_architecture, "x86_64-pc-linux-gnu")
    World.put_app_env(:agent_microvm, [run_dir: root] ++ image)

    context
    |> choose(title, %{"agentSandbox" => "microvm"})
    |> Map.put(:run_folders, root)
  end

  step "an agent of {string} is running in its microVM", %{args: [title]} = context do
    :telemetry_test.attach_event_handlers(self(), [[:hal_c2, :agent_microvm, :removed]])
    # What a Force stop kills.
    Mc.ensure({Registry, keys: :duplicate, name: HalC2.Subprocess.Threads})
    # The MC sweeps by itself here, only sooner.
    Mc.ensure({RunDirs, every_ms: 20})
    {:ok, spec} = spec(context, title)

    {:ok, %{reader: reader} = sub} =
      Subprocess.start(["agent"], contain: spec, cd: spec.workspace, durable: spec.thread_id)

    assert_receive {:subprocess_lines, ^reader, ["ready"]}, 10_000
    Subprocess.ack(sub)
    assert [folder] = File.ls!(context.run_folders)
    Map.merge(context, %{agent: sub, agent_thread: spec.thread_id, agent_folder: folder})
  end

  step "that agent is force stopped", %{agent: %{reader: reader}} = context do
    Subprocess.kill_thread(context.agent_thread)
    assert_receive {:subprocess_eof, ^reader}, 10_000
    # Killed, its launcher took nothing with it.
    assert File.ls!(context.run_folders) == [context.agent_folder]
    context
  end

  step "the run folders have been untouched for a while", context do
    FakeMicroVM.age(context.run_folders)
    context
  end

  step "the MC has removed the agent's run folder", context do
    folder = Path.join(context.run_folders, context.agent_folder)
    assert_receive {[:hal_c2, :agent_microvm, :removed], _, _, %{dir: ^folder}}, 10_000
    assert File.ls!(context.run_folders) == []
    context
  end

  step "a microVM agent of {string} that outlives the MC is running",
       %{args: [title]} = context do
    # Its first sweep finds nothing yet, and the next is far off.
    Mc.ensure({RunDirs, []})
    {_launcher, folder} = launch(context, title)
    Map.put(context, :running_folder, folder)
  end

  step "another microVM agent of {string} was killed with its launcher",
       %{args: [title]} = context do
    {launcher, folder} = launch(context, title)
    FakeMicroVM.stop(launcher, :kill)
    assert folder in File.ls!(context.run_folders)
    Map.put(context, :killed_folder, folder)
  end

  step "the running agent still has its run folder", context do
    # The sweep of the MC's start is over once the service answers.
    :sys.get_state(RunDirs)
    assert context.running_folder in File.ls!(context.run_folders)
    context
  end

  step "the killed agent's run folder is gone", context do
    :sys.get_state(RunDirs)
    refute context.killed_folder in File.ls!(context.run_folders)
    context
  end

  # A launch of `title`'s agent that no part of the MC holds; ends with the scenario.
  defp launch(context, title) do
    {:ok, spec} = spec(context, title)
    [_launcher, request] = argv = MicroVM.wrap(["agent"], [], spec)
    {FakeMicroVM.start(argv), request |> Path.dirname() |> Path.basename()}
  end

  defp run_network(context, title, mode) do
    %{root: root} = World.project(context, title)
    script = Path.join(root, "microvm-network-check.py")

    File.write!(script, """
    import os, socket, sys
    mode = sys.argv[1]
    port = int(os.environ["TEST_PORT"])
    if mode in ["proxy", "both"]:
        s = socket.create_connection(("127.0.0.1", int(os.environ["PROXY_PORT"])), 5)
        s.sendall(f"CONNECT 127.0.0.1:{port} HTTP/1.1\\r\\n\\r\\n".encode())
        received = b""
        while True:
            data = s.recv(65536)
            if not data:
                break
            received += data
        print(received.decode(errors="replace"))
    if mode in ["direct", "both"]:
        try:
            socket.create_connection(("127.0.0.1", port), 2)
            print("direct-unexpected")
        except OSError:
            print("direct-refused")
    """)

    {:ok, spec} = spec(context, title)

    {:ok, sub} =
      Subprocess.start(["/usr/bin/python3", script, mode],
        contain: spec,
        cd: root,
        env: [
          {"TEST_PORT", "#{context.test_host}"},
          {"PROXY_PORT", "#{MicroVM.proxy_port(spec)}"}
        ],
        stderr_tail: true
      )

    Map.put(context, :output, collect(sub, []))
  end

  defp spec(context, title) do
    %{id: id, root: root} = World.project(context, title)
    settings = HalC2.Settings.for_project(id)

    HalC2.AgentSandbox.spec(%{
      provider: "codex",
      workspace: root,
      thread_id: "agent-microvm-#{System.unique_integer([:positive])}",
      tier: "microvm",
      extra_hosts: List.wrap(settings["agentSandboxAllowedHosts"])
    })
  end

  defp choose(context, title, settings) do
    %{id: id} = World.project(context, title)
    World.update_settings(context, %{"projectSettingsOverrides" => %{id => settings}})
  end

  defp proxy(context) do
    dir =
      Path.join(
        System.get_env("XDG_RUNTIME_DIR") || System.tmp_dir!(),
        "m#{rem(System.unique_integer([:positive]), 100_000)}"
      )

    File.rm_rf!(dir)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(dir) end)
    World.put_app_env(:agent_sandbox_socket_dir, dir)
    Mc.ensure(HalC2.AgentSandbox.Proxy)
    Map.put(context, :proxy, true)
  end

  defp test_host(%{test_host: _} = context), do: context

  defp test_host(context) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    {:ok, port} = :inet.port(listener)
    acceptor = HalC2.Pump.spawn_link(__MODULE__, {:accept, listener})
    :ok = :gen_tcp.controlling_process(listener, acceptor)
    ExUnit.Callbacks.on_exit(fn -> :gen_tcp.close(listener) end)
    Map.put(context, :test_host, port)
  end

  @doc false
  def step(state, :start), do: accept(state)

  def step({:accept, _listener} = state, {:called, {:ok, socket}}) do
    :gen_tcp.send(socket, "hello from the test host\n")
    :gen_tcp.close(socket)
    accept(state)
  end

  def step({:accept, _listener}, {:called, {:error, :closed}}), do: {:done, :ok}

  def step({:accept, _listener} = state, {:called, {:error, _}}), do: accept(state)

  defp accept({:accept, listener} = state),
    do: {:call, {:gen_tcp, :accept, [listener]}, state}

  defp collect(%Subprocess{reader: reader} = sub, acc) do
    receive do
      {:subprocess_lines, ^reader, lines} ->
        Subprocess.ack(sub)
        collect(sub, acc ++ lines)

      {:subprocess_eof, ^reader} ->
        Enum.join(acc ++ [Subprocess.stderr_tail(sub)], "\n")
    after
      45_000 -> flunk("the microVM agent did not finish: #{Enum.join(acc, "\n")}")
    end
  end
end
