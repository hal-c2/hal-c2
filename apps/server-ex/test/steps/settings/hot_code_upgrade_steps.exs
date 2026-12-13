defmodule HalC2.Steps.Settings.HotCodeUpgrade do
  @moduledoc """
  Steps for features/settings/hot-code-upgrade.feature, and the release the
  background service and update scenarios share.

  The MC runs from a real release on disk (`RELEASE_ROOT`, `HalC2.Test.Mc.release/2`)
  whose code of its own includes a probe module reporting the version it was built
  as. A later version is a bundle holding the probe rebuilt, which the release handler
  installs in place; a bundle that "changes a native library" also adds a module
  loading a NIF, which only a restart can take. The service
  is the real `bin/hal-c2-service` around a stand-in `bin/hal_c2` that logs each boot and
  runs until the MC signals the stop an update restart makes.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Upgrade
  alias HalC2.Upgrade.Source

  @probe HalC2.Steps.Settings.HotCodeUpgrade.Probe
  @service Path.expand("../../../rel/overlays/bin/hal-c2-service", __DIR__)
  @echo Path.expand("../../support/echo_rpc.py", __DIR__)
  @unreachable "http://127.0.0.1:1/hal-c2-mc-{version}-{platform}.tar.gz"

  # Stands in for the release's bin/hal_c2: logs the version start_erl.data names, then
  # fails if that version is marked broken, or runs until the MC stops (a line
  # with the exit status on the `running` fifo), or stops at once.
  @fake_hal_c2 """
  #!/bin/sh
  root="$(cd "$(dirname "$0")/.." && pwd)"
  vsn="$(cut -d' ' -f2 "$root/releases/start_erl.data")"
  echo "$vsn" >> "$root/boots.log"
  echo "booted $vsn"
  [ -e "$root/broken-$vsn" ] && exit 1
  if [ -p "$root/running" ]; then
    status="$(cat "$root/running")"
    rm -f "$root/running"
    exit "$status"
  fi
  exit 0
  """

  # --- the release, shared with the other settings steps ------------------------------

  @doc """
  Makes the scenario's MC run release `version` from a release root under its
  home, with `HalC2.Upgrade` and `HalC2.Settings` started. Kept in `context.release`
  (`%{root, version}`); a scenario that has one keeps it.
  """
  def running_release(context, version \\ "1.3.0")
  def running_release(%{release: %{}} = context, _version), do: context

  def running_release(context, version) do
    :persistent_term.erase({Upgrade, :outcome})
    :persistent_term.put({Upgrade, :version}, version)
    # The release runs the probe: its beam is in the release's code before it is written.
    [{@probe, probe}] = compile_probe(version)
    ebin = Path.join([context.mc.home, "release", "lib", "hal_c2_bundle-#{version}", "ebin"])
    File.mkdir_p!(ebin)
    File.write!(Path.join(ebin, "#{@probe}.beam"), probe)
    root = Mc.release(context.mc, service: false)
    File.cp!(@service, Path.join([root, "bin", "hal-c2-service"]))
    File.write!(Path.join([root, "bin", "hal_c2"]), @fake_hal_c2)
    File.chmod!(Path.join([root, "bin", "hal_c2"]), 0o755)
    Code.put_compiler_option(:ignore_module_conflict, true)

    ExUnit.Callbacks.on_exit(fn ->
      Code.put_compiler_option(:ignore_module_conflict, false)
      :code.purge(@probe)
      :code.delete(@probe)
      :code.purge(@probe)
    end)

    Mc.ensure(HalC2.Settings)
    Mc.ensure(HalC2.Upgrade)
    # Its first boot removes old versions off the server; the scenario starts after.
    :ok = HalC2.Upgrade.await_pruned()
    Map.put(context, :release, %{root: root, version: version})
  end

  @doc """
  Builds the bundle of `version` (`:hot` changes only the probe's code, `:native`
  also its native library) and returns `{context, archive}`, the archive with its
  `.sha256` beside it, in no MC's cache yet.
  """
  def bundle(context, version, kind) do
    context = running_release(context)
    [{@probe, new}] = compile_probe(version)
    # The running version stays loaded.
    [{@probe, running}] = compile_probe(Upgrade.version())
    native = if kind == :native, do: [Mc.nif_module(context.mc)], else: []
    {context, Mc.bundle(context.mc, version, %{}, [{@probe, new, running} | native])}
  end

  @doc "Builds the bundle of `version` and puts it in this MC's cache."
  def cached_bundle(context, version, kind) do
    {context, archive} = bundle(context, version, kind)
    :ok = Source.put(version, Upgrade.platform(), archive)
    context
  end

  @doc """
  Starts `bin/hal-c2-service` for the scenario's release and waits for its first boot.
  The MC's update restart (`:restart_exit`) ends that boot with its status.
  """
  def start_service(context) do
    context = running_release(context)
    root = context.release.root
    fifo = Path.join(root, "running")
    {_, 0} = System.cmd("mkfifo", [fifo])
    World.put_env("HAL_C2_SERVICE", "1")
    World.put_app_env(:restart_exit, &stop_boot(fifo, &1))

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: [Path.join([root, "bin", "hal-c2-service"])]
      ])

    # A scenario that ends before the update lets the first boot go.
    ExUnit.Callbacks.on_exit(fn -> if File.exists?(fifo), do: stop_boot(fifo, 0) end)
    await_output(port, "booted #{context.release.version}")
    put_in(context, [:release, :service], port)
  end

  @doc "Waits for the service to exit; returns its status."
  def await_service(context), do: await_exit(context.release.service)

  @doc "The versions the service booted, in order."
  def boots(context) do
    Path.join(context.release.root, "boots.log")
    |> File.read!()
    |> String.split()
  end

  @doc "The version `releases/start_erl.data` names."
  def start_version(context) do
    Path.join([context.release.root, "releases", "start_erl.data"])
    |> File.read!()
    |> String.split()
    |> List.last()
  end

  @doc """
  Starts the scenario's MC again as `version` booted by the service, as the
  release would after an update restart. Clients reconnect afterwards.
  """
  def boot_as(context, version) do
    ExUnit.Callbacks.stop_supervised(HalC2.Upgrade)
    :persistent_term.erase({Upgrade, :outcome})
    :persistent_term.put({Upgrade, :version}, version)
    compile_probe(version)
    mc = Mc.restart(context.mc)
    Mc.ensure(HalC2.Upgrade)
    # The outcome is settled once the updater has started.
    :ok = HalC2.Upgrade.await_pruned()
    %{context | mc: mc, clients: %{}}
  end

  @doc "The `updateOutcome` a client subscribing to the MC's config is sent."
  def update_outcome(context) do
    client =
      Mc.sub(World.client(context), 1, %{"type" => "config", "mc" => Atom.to_string(node())})

    {frame, _client} = Mc.await(client, &(&1["t"] == "config"))
    frame["updateOutcome"]
  end

  @doc "Asks `server.updateServer` for `version`; the reply is `context.reply`."
  def update_to(context, version) do
    {reply, context} = World.call(context, "server.updateServer", %{"targetVersion" => version})
    Map.put(context, :reply, reply)
  end

  # --- steps --------------------------------------------------------------------------------

  step "an MC running release {string}", %{args: [version]} = context do
    context = running_release(context, version)
    assert Upgrade.version() == version
    assert apply(@probe, :version, []) == version
    context
  end

  # The MC has a socket, a terminal and an agent session open when the update comes.
  step "release {string} changes only code", %{args: [version]} = context do
    context |> cached_bundle(version, :hot) |> open_sessions()
  end

  step "release {string} changes a native library", %{args: [version]} = context do
    cached_bundle(context, version, :native)
  end

  step "the MC runs under its service", context do
    start_service(context)
  end

  # The bundle installs, but the version it names exits as soon as it starts.
  step "release {string} cannot boot", %{args: [version]} = context do
    context = cached_bundle(context, version, :native)
    File.write!(Path.join(context.release.root, "broken-#{version}"), "")
    start_service(context)
  end

  step "the user updates the MC to {string}", %{args: [version]} = context do
    update_to(context, version)
  end

  step "the MC runs {string}", %{args: [version]} = context do
    assert {:ok, %{"targetVersion" => ^version, "method" => "hot-upgrade"}} = context.reply
    assert Upgrade.version() == version
    assert apply(@probe, :version, []) == version
    assert start_version(context) == version
    assert %{"status" => "committed", "targetVersion" => ^version} = Upgrade.outcome()
    context
  end

  step "open connections, terminals and agent sessions stay up", context do
    %{terminal: terminal, shell: shell, conn: conn, os_pid: os_pid} = context.sessions

    client = HalC2.Test.WsClient.send_json(World.client(context), %{"t" => "ping"})
    {%{"t" => "pong"}, client} = HalC2.Test.WsClient.recv(client, 1_000)
    assert {:ok, %{"status" => "running", "pid" => ^shell}} = HalC2.Terminal.open(terminal)
    assert HalC2.JsonRpc.Connection.os_pid(conn) == os_pid
    assert {:ok, %{"params" => 2}} = HalC2.JsonRpc.Connection.call(conn, "echo", 2)
    World.put_client(context, client)
  end

  step "the MC installs {string} and restarts", %{args: [version]} = context do
    assert {:ok, %{"targetVersion" => ^version}} = context.reply
    assert File.dir?(Path.join([context.release.root, "lib", "hal_c2_bundle-#{version}", "ebin"]))
    assert await_service(context) == 0
    assert boots(context) == [context.release.version, version]
    assert start_version(context) == version
    boot_as(context, version)
  end

  step "after reconnecting the client is told the update committed", context do
    version = start_version(context)

    assert %{"status" => "committed", "fromVersion" => "1.3.0", "targetVersion" => ^version} =
             update_outcome(context)

    # The version that booted no longer needs the one it replaced.
    refute File.exists?(Path.join([context.release.root, "releases", "start_erl.data.previous"]))
    context
  end

  step "the MC comes back on {string}", %{args: [version]} = context do
    assert {:ok, %{"targetVersion" => target}} = context.reply
    assert await_service(context) == 0
    assert boots(context) == [version, target, version]
    assert start_version(context) == version
    context = boot_as(context, version)
    assert Upgrade.version() == version
    context
  end

  step "the client is told the update rolled back", context do
    assert %{"status" => "rolled-back", "targetVersion" => "1.4.0", "reason" => reason} =
             update_outcome(context)

    assert reason =~ "started 1.3.0 instead of 1.4.0"
    context
  end

  # --- continuing cut-off turns ----------------------------------------------------------

  # The continuation's turn starts no real Codex.
  step "continuing threads after restarts is on for the project", context do
    World.put_app_env(:codex_command, ["hal-c2-test-no-codex"])
    context = World.create_project(context, "shop")

    World.update_settings(context, %{
      "projectSettingsOverrides" => %{
        World.project(context, "shop").id => %{"continueThreadsAfterServerUpdate" => true}
      }
    })
  end

  step "an agent is mid-turn in thread {string}", %{args: [title]} = context do
    context |> World.create_thread(title, "shop") |> mid_turn(title)
  end

  # Beside the scenario's thread, the MC has cut-off turns the user moved on from:
  # one written in since (a newer queued message), one archived, one deleted.
  step "the MC restarts to finish an update", context do
    context =
      for title <- ["Wrote since", "Archived", "Deleted"], reduce: context do
        context -> context |> World.create_thread(title, "shop") |> mid_turn(title)
      end

    context = World.add_run(context, "Wrote since", "queued")
    context = World.patch_thread(context, "Archived", %{"archivedAt" => World.iso_from_now(0)})
    deleted = World.thread_id(context, "Deleted")

    {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => deleted})
    World.await_row(deleted, & &1["deletedAt"])

    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  step "{string} is asked to continue where it left off", %{args: [title]} = context do
    # Dispatched off the boot (`Recovery.continue/0`): the message is the receipt.
    World.await_state(context, title, fn _ -> continuations(context, title) != [] end)
    assert [%{"createdBy" => "agent"}] = continuations(context, title)
    context
  end

  step "a thread the user wrote in since, archived or deleted is left alone", context do
    for title <- ["Wrote since", "Archived", "Deleted"],
        do: assert(continuations(context, title) == [], "#{title} was asked to continue")

    context
  end

  # --- where the release comes from ---------------------------------------------------------

  step "a cluster peer already downloaded {string}", %{args: [version]} = context do
    a_peer_with(context, version)
  end

  defp a_peer_with(context, version) do
    # Connected first: once the peer is up this process also hears of its MC, which
    # the client's upgrade handshake cannot tell from socket messages.
    context = World.put_client(context, World.client(context))
    {context, archive} = bundle(context, version, :hot)
    peer = start_peer(context, "peer")

    # Downloaded as a release bundle is: signed, under a key both MCs
    # trust for the scenario, the signature kept beside the archive.
    key = HalC2.Minisign.generate_key()
    public = HalC2.Minisign.public_key_file(key)
    World.put_app_env(:minisign_public_key, public)
    :ok = :erpc.call(peer, Application, :put_env, [:hal_c2, :minisign_public_key, public])
    comment = "timestamp:#{System.os_time(:second)}\tfile:#{Path.basename(archive)}"
    File.write!(archive <> ".minisig", HalC2.Minisign.sign_file(archive, key, comment))

    :ok = :erpc.call(peer, Source, :put, [version, Upgrade.platform(), archive])
    World.put_env("HAL_C2_UPGRADE_URL", @unreachable)
    Map.merge(context, %{peers: [peer], build: archive})
  end

  step "a cluster peer already downloaded {string}, its web port out of this MC's reach",
       %{args: [version]} = context do
    context = a_peer_with(context, version)
    # The peer offers its link on the port it listened on, where nothing listens now.
    [peer] = context.peers
    :ok = :erpc.call(peer, Supervisor, :terminate_child, [HalC2.Supervisor, HalC2.Web])
    context
  end

  step "the MC fetches the release from the peer instead of the internet", context do
    assert {:ok, %{"targetVersion" => version}} = context.reply
    assert Upgrade.version() == version
    assert cached_sha256(version) == sha256(context.build)
    context
  end

  step "the downloaded {string} release does not match its checksum",
       %{args: [version]} = context do
    {context, archive} = bundle(context, version, :hot)
    File.write!(archive <> ".sha256", String.duplicate("0", 64))

    # Signed, as a release download is; only its checksum is wrong.
    key = HalC2.Minisign.generate_key()
    World.put_app_env(:minisign_public_key, HalC2.Minisign.public_key_file(key))
    comment = "timestamp:#{System.os_time(:second)}\tfile:#{Path.basename(archive)}"
    File.write!(archive <> ".minisig", HalC2.Minisign.sign_file(archive, key, comment))

    {:ok, {_ip, port}} =
      ThousandIsland.listener_info(
        Mc.ensure(
          {Bandit,
           plug: {Plug.Static, at: "/", from: Path.dirname(archive)},
           ip: :loopback,
           port: 0,
           startup_log: false}
        )
      )

    World.put_env(
      "HAL_C2_UPGRADE_URL",
      "http://127.0.0.1:#{port}/hal-c2-mc-{version}-{platform}.tar.gz"
    )

    context
  end

  step "the update fails and the MC keeps running {string}", %{args: [version]} = context do
    assert {:error, "ServerSelfUpdateError", %{"reason" => reason}} = context.reply
    assert reason =~ "does not match its checksum"
    assert Upgrade.version() == version
    assert apply(@probe, :version, []) == version
    refute File.exists?(Path.join([context.release.root, "lib", "hal_c2_bundle-1.4.0"]))
    context
  end

  # --- refusals -----------------------------------------------------------------------------

  step "the MC runs from a source checkout", context do
    System.delete_env("RELEASE_ROOT")
    assert Upgrade.capability() == nil
    context
  end

  step "the MC already runs {string}", %{args: [version]} = context do
    assert Upgrade.version() == version
    context
  end

  # The bundle needs a restart, and nothing started the MC that would do one.
  step "the MC was not started by its service", context do
    World.put_env("HAL_C2_SERVICE", "0")
    cached_bundle(context, "1.4.0", :native)
  end

  step ~r/^the user is told the update cannot run because (?<reason>.+)$/,
       %{args: [reason]} = context do
    expected =
      case reason do
        "a checkout updates with mix hal_c2.upgrade" -> "update it with `mix hal_c2.upgrade`"
        "it already runs that version" -> "already runs 1.3.0"
        "nothing would restart it" -> "was not started by bin/hal-c2-service"
      end

    assert {:error, "ServerSelfUpdateError", %{"reason" => message}} = context.reply
    assert message =~ expected
    assert Upgrade.version() == "1.3.0"
    context
  end

  # --- a cluster ------------------------------------------------------------------------------

  step "three connected MCs", context do
    context = running_release(context)
    peers = for name <- ["b", "c"], do: start_peer(context, name)
    # Peers reach this MC's HTTP port for the build.
    World.put_app_env(:port, context.mc.port)
    assert Enum.sort(Elixir.Node.list()) == Enum.sort(peers)
    Map.put(context, :peers, peers)
  end

  step "the developer upgrades the cluster to a new build", context do
    {context, archive} = bundle(context, "1.3.1-local.dev", :hot)
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    ExUnit.Callbacks.on_exit(fn -> Mix.shell(shell) end)
    Mix.Tasks.HalC2.Upgrade.release([node() | context.peers], archive)
    Map.put(context, :build, archive)
  end

  step "the first MC receives the build", context do
    assert_received {:mix_shell, :info, [line]}
    assert line == "#{node()}: hot-upgrade to 1.3.1-local.dev"
    assert cached_sha256("1.3.1-local.dev") == sha256(context.build)
    assert Upgrade.version() == "1.3.1-local.dev"
    assert apply(@probe, :version, []) == "1.3.1-local.dev"
    context
  end

  # Each peer knows only the first MC, and the release download is unreachable.
  step "the other MCs fetch it from the first", context do
    sum = sha256(context.build)

    for peer <- context.peers do
      assert_received {:mix_shell, :info, [line]}
      assert line == "#{peer}: hot-upgrade to 1.3.1-local.dev"
      assert :erpc.call(peer, Elixir.Node, :list, []) == [node()]
      assert :erpc.call(peer, Upgrade, :version, []) == "1.3.1-local.dev"
      assert :erpc.call(peer, @probe, :version, []) == "1.3.1-local.dev"
      home = :erpc.call(peer, Application, :fetch_env!, [:hal_c2, :home])

      archive =
        Path.join([
          home,
          "upgrades",
          "1.3.1-local.dev",
          Source.file_name("1.3.1-local.dev", Upgrade.platform())
        ])

      assert sha256(archive) == sum
    end

    context
  end

  step "a client of the first of three connected MCs, the first on a build the others do not run and no bundle of it kept",
       context do
    # Connected first: once the peers are up this process also hears of their MCs,
    # which the client's upgrade handshake cannot tell from socket messages.
    context = World.put_client(context, World.client(context))
    context = cached_bundle(context, "1.3.1-local.dev", :hot) |> update_to("1.3.1-local.dev")
    assert {:ok, _} = context.reply
    # As an MC installed without its bundle, or started from a desktop app's release.
    File.rm_rf!(Source.cache_dir("1.3.1-local.dev"))
    peers = for name <- ["b", "c"], do: start_peer(context, name)
    # Peers reach this MC's HTTP port for the build.
    World.put_app_env(:port, context.mc.port)
    Map.put(context, :peers, peers)
  end

  step "the client asks the first to send its version to the other machines", context do
    {reply, context} = World.call(context, "cluster.update", %{})
    Map.put(context, :reply, reply)
  end

  # Each peer knows only the first MC, and the release download is unreachable.
  step "the other MCs fetch it from the first and run it", context do
    sum = cached_sha256("1.3.1-local.dev")

    for peer <- context.peers do
      assert :erpc.call(peer, Upgrade, :version, []) == "1.3.1-local.dev"
      assert :erpc.call(peer, @probe, :version, []) == "1.3.1-local.dev"
      home = :erpc.call(peer, Application, :fetch_env!, [:hal_c2, :home])

      archive =
        Path.join([
          home,
          "upgrades",
          "1.3.1-local.dev",
          Source.file_name("1.3.1-local.dev", Upgrade.platform())
        ])

      assert sha256(archive) == sum
    end

    context
  end

  step "the client is told each of them updated from {string}", %{args: [from]} = context do
    assert {:ok, %{"version" => "1.3.1-local.dev", "members" => members}} = context.reply

    assert Enum.sort(for m <- members, do: m["label"]) ==
             Enum.sort(Enum.map(context.peers, &to_string/1))

    assert Enum.all?(members, &match?(%{"from" => ^from, "outcome" => "updated"}, &1))
    context
  end

  # --- helpers ------------------------------------------------------------------------------

  defp compile_probe(version) do
    Code.compile_string("""
    defmodule #{inspect(@probe)} do
      def version, do: #{inspect(version)}
    end
    """)
  end

  defp sha256(path), do: :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)

  defp cached_sha256(version) do
    Path.join([
      Application.fetch_env!(:hal_c2, :home),
      "upgrades",
      version,
      Source.file_name(version, Upgrade.platform())
    ])
    |> sha256()
  end

  defp open_sessions(context) do
    World.put_env("SHELL", "/bin/sh")
    Mc.ensure({Registry, keys: :unique, name: HalC2.Terminal.Registry})
    Mc.ensure({DynamicSupervisor, name: HalC2.Terminal.Supervisor, strategy: :one_for_one})
    Mc.ensure(HalC2.Terminal.Hub)
    terminal = %{"threadId" => "th-upgrade", "terminalId" => "term-1", "cwd" => context.mc.home}
    assert {:ok, %{"status" => "running", "pid" => shell}} = HalC2.Terminal.open(terminal)

    conn =
      Mc.ensure({HalC2.JsonRpc.Connection, cmd: ["python3", "-u", @echo], handler: self()})

    assert {:ok, _} = HalC2.JsonRpc.Connection.call(conn, "echo", 1)

    context
    |> World.put_client(World.client(context))
    |> Map.put(:sessions, %{
      terminal: terminal,
      shell: shell,
      conn: conn,
      os_pid: HalC2.JsonRpc.Connection.os_pid(conn)
    })
  end

  defp mid_turn(context, title) do
    provider_thread = "pt-#{World.slug(title)}"

    {:ok, _} =
      HalC2.Streams.commit(World.thread_id(context, title), :thread, [
        {"provider-thread", provider_thread,
         %{
           "s" => %{
             "id" => provider_thread,
             "status" => "active",
             "nativeThreadRef" => %{"type" => "codex", "threadId" => "native-#{provider_thread}"}
           }
         }}
      ])

    World.add_run(context, title, "running", nil, %{"providerThreadId" => provider_thread})
  end

  defp continuations(context, title) do
    id = World.thread_id(context, title)

    HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
    |> HalC2.StreamState.list("message")
    |> Enum.filter(&String.starts_with?(&1["text"] || "", "Continue where you left off."))
  end

  # A second BEAM MC running this checkout's code with its own home and HTTP
  # listener, on the scenario's release at 1.3.0, connected only to this MC.
  defp start_peer(context, name) do
    unless Elixir.Node.alive?() do
      {_, 0} = System.cmd("epmd", ["-daemon"])

      {:ok, _} =
        Elixir.Node.start(
          :"hal_c2_test#{System.unique_integer([:positive])}@127.0.0.1",
          :longnames
        )

      ExUnit.Callbacks.on_exit(fn -> Elixir.Node.stop() end)
    end

    {:ok, _pid, peer} =
      :peer.start_link(%{
        name: :"hal_c2#{name}#{System.unique_integer([:positive])}",
        host: ~c"127.0.0.1",
        longnames: true,
        args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1]) ++ [~c"-connect_all", ~c"false"]
      })

    home = Mc.tmp_dir(context.mc, "peer-#{name}")
    root = Path.join(home, "release")
    [{@probe, probe}] = compile_probe("1.3.0")
    ebin = Path.join([root, "lib", "hal_c2_bundle-1.3.0", "ebin"])
    File.mkdir_p!(ebin)
    File.write!(Path.join(ebin, "#{@probe}.beam"), probe)
    HalC2.Test.Release.root(root, "1.3.0", Mc.manifest("1.3.0"))
    compile_probe(Upgrade.version())

    for {key, value} <- [start_mc: false, home: home, port: 0],
        do: :ok = :erpc.call(peer, Application, :put_env, [:hal_c2, key, value])

    {:ok, _} = :erpc.call(peer, Application, :ensure_all_started, [:hal_c2])
    {:ok, web} = :erpc.call(peer, Supervisor, :start_child, [HalC2.Supervisor, HalC2.Web])
    {:ok, {_ip, port}} = :erpc.call(peer, ThousandIsland, :listener_info, [web])
    :ok = :erpc.call(peer, Application, :put_env, [:hal_c2, :port, port])
    :ok = :erpc.call(peer, System, :put_env, ["RELEASE_ROOT", root])
    :ok = :erpc.call(peer, System, :put_env, ["HAL_C2_UPGRADE_URL", @unreachable])
    :ok = :erpc.call(peer, :persistent_term, :put, [{Upgrade, :version}, "1.3.0"])

    # The peer runs the probe at 1.3.0 too.
    {:module, _} = :erpc.call(peer, :code, :load_binary, [@probe, ~c"probe", probe])

    {:ok, _} = :erpc.call(peer, Supervisor, :start_child, [HalC2.Supervisor, HalC2.Upgrade])
    peer
  end

  defp await_output(port, text, seen \\ "") do
    receive do
      {^port, {:data, data}} ->
        seen = seen <> data
        if String.contains?(seen, text), do: seen, else: await_output(port, text, seen)
    after
      5_000 -> flunk("the service never printed #{inspect(text)}; it printed #{inspect(seen)}")
    end
  end

  defp await_exit(port) do
    receive do
      {^port, {:data, _}} -> await_exit(port)
      {^port, {:exit_status, status}} -> status
    after
      10_000 -> flunk("the service did not exit")
    end
  end

  # Ends the service's running boot with `status`, as the MC stopping would.
  defp stop_boot(fifo, status),
    do: System.cmd("timeout", ["5", "sh", "-c", "echo #{status} > \"$0\"", fifo])
end
