defmodule HalC2.Steps.Platform.NodeStartup do
  import HalC2.Test.Shell, only: [sh: 1]
  @moduledoc "Steps for features/mc/platform/mc-startup.feature."
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias Exqlite.Sqlite3
  alias HalC2.Paths
  alias HalC2.Test.{ForeignMc, HeldMigrations, Launch, Mc, PeerEnv, SingleFile, Storage, WsClient}
  alias HalC2.Test.Mc.World

  # Boot configuration is read the way an MC boots: `config/config.exs` for the
  # build (dev from a checkout, prod in a release), then `config/runtime.exs` with
  # the process environment. Listeners are checked through `HalC2.Web.child_spec/1`
  # under that configuration, so no step binds the real default port.

  # --- the printed URL -------------------------------------------------------------------

  # With the scenario's user (`HalC2.Test.Storage`) the MC starts from a checkout
  # under their home, as `mix hal_c2.server` does there.
  step "a developer starts the MC from a checkout", context do
    if context[:storage_user] do
      Storage.start_checkout(context, :checkout)
    else
      [line, pairing] = World.mix_output(Mix.Tasks.HalC2.Server, :announce)
      Map.merge(context, %{printed: line, pairing_hint: pairing, boot: boot_config(:dev)})
    end
  end

  step "a developer starts the MC from the main checkout", context do
    Storage.start_checkout(context, :checkout)
  end

  step "a developer starts the MC from a linked git worktree", context do
    Storage.start_checkout(context, :worktree)
  end

  step "it prints a WebSocket URL on loopback with the MC's own access token", context do
    assert [_, port, token] =
             Regex.run(~r{ws://127\.0\.0\.1:(\d+)/ws\?protocol=3&token=(\S+)$}, context.printed),
           "printed #{inspect(context.printed)}"

    assert String.to_integer(port) == context.mc.port
    assert token == File.read!(Path.join(context.mc.home, "access-token"))
    Map.put(context, :url, {String.to_integer(port), token})
  end

  step "it says how to pair a client, since that token is not a pairing code", context do
    line = HalC2.Pair.command_line(Application.get_env(:hal_c2, :home))
    assert context.pairing_hint =~ "run `#{line}`"
    assert context.pairing_hint =~ "not a pairing code"
    context
  end

  step "a client can connect with that URL", context do
    {port, token} = context.url
    assert {:ok, client} = WsClient.connect(port, "/ws?token=#{token}")
    client = WsClient.send_json(client, %{"t" => "ping"})
    assert {%{"t" => "pong"}, _} = Mc.await(client, &(&1["t"] == "pong"))
    context
  end

  # --- port, home and bind host -----------------------------------------------------------

  step "no port is configured", context do
    World.put_os_env("HAL_C2_MC_PORT", nil)
    Map.put(context, :boot_env, :dev)
  end

  step "no port is configured for a release", context do
    World.put_os_env("HAL_C2_MC_PORT", nil)
    Map.put(context, :boot_env, :prod)
  end

  # Under WSL's default networking Windows reaches the distro through localhost, so the
  # port the MC would take must be one no Windows program listens on (`HalC2.Wsl`).
  step "the MC runs inside WSL with no port configured", context do
    World.put_app_env(:wsl, true)
    World.put_os_env("HAL_C2_MC_PORT", nil)
    Map.put(context, :boot_env, :dev)
  end

  # `netstat.exe` as Windows prints it, on the PATH: the default port and the next one.
  step "a Windows program already listens on the MC's default port", context do
    default = boot_config(context.boot_env)[:port] || 3780
    bin = Mc.tmp_dir(context.mc, "wsl-bin")
    File.mkdir_p!(bin)

    rows =
      for port <- [default, default + 1],
          do: "  TCP    0.0.0.0:#{port}           0.0.0.0:0              LISTENING\r\n"

    listing =
      "\r\nActive Connections\r\n\r\n  Proto  Local Address          Foreign Address        State\r\n" <>
        Enum.join(rows) <>
        "  TCP    127.0.0.1:50000        127.0.0.1:#{default}          ESTABLISHED\r\n"

    File.write!(Path.join(bin, "netstat.exe"), """
    #!/usr/bin/env bash
    printf '%s' #{sh(listing)}
    """)

    File.chmod!(Path.join(bin, "netstat.exe"), 0o755)
    World.put_os_env("PATH", bin <> ":" <> System.get_env("PATH"))
    Map.put(context, :windows_ports, [default, default + 1])
  end

  step "it serves clients on a port that neither WSL nor Windows uses", context do
    boot = boot_config(context.boot_env)

    {port, advertised} =
      with_app_env(
        [port: boot[:port], port_configured: boot[:port_configured], host: boot[:host]],
        fn ->
          %{start: {Bandit, :start_link, [opts]}} = HalC2.Web.child_spec([])
          {opts[:port], Application.get_env(:hal_c2, :port)}
        end
      )

    refute port in context.windows_ports
    assert port > hd(context.windows_ports)
    # Nothing in the distro listens there either.
    assert {:error, _} = :gen_tcp.connect({127, 0, 0, 1}, port, [], 1_000)
    Map.merge(context, %{served_port: port, advertised_port: advertised})
  end

  # A running MC's pairing links take its bound port from its runtime record
  # (`HalC2.RuntimeRecord`); one not running yet reads the port setting, which the
  # choice updates.
  step "its pairing link names that port", context do
    assert context.advertised_port == context.served_port
    context
  end

  step "HAL_C2_MC_PORT is {int} and HAL_C2_HOME is {string}", %{args: [port, home]} = context do
    clear_home_env()
    World.put_os_env("HAL_C2_MC_PORT", to_string(port))
    World.put_os_env("HAL_C2_HOME", home)
    Map.put(context, :boot_env, :prod)
  end

  step "the bind host is set to {string} in the environment", %{args: [host]} = context do
    World.put_os_env("HAL_C2_MC_HOST", nil)
    World.put_os_env("HAL_C2_HOST", host)
    Map.put(context, :boot_env, :prod)
  end

  step "it serves clients on port {int}", %{args: [port]} = context do
    assert {_ip, ^port} = listener(boot_config(context.boot_env))
    context
  end

  step "it listens for cluster members on port {int}, not on {int} as one run from a checkout does",
       %{args: [release, checkout]} = context do
    assert boot_config(context.boot_env)[:cluster_port] == release
    assert Keyword.get(boot_config(:dev), :cluster_port, HalC2.Cluster.dist_port()) == checkout
    context
  end

  step "it serves clients on {string}", %{args: [host]} = context do
    {:ok, ip} = :inet.parse_address(String.to_charlist(host))
    assert {^ip, _port} = listener(boot_config(context.boot_env))
    context
  end

  step "no home directory is configured", context do
    Storage.user(context)
  end

  step "its settings are in {string}", %{args: [dir]} = context do
    expected = Storage.path(context, dir)
    assert Paths.config_dir() == expected
    :ok = World.merge_settings(%{"providers" => %{"grok" => %{"enabled" => false}}})
    assert File.regular?(Path.join(expected, "settings.json"))
    context
  end

  step ~r/^its database, secrets and worktrees are in (?<dir>.+)$/, %{args: [dir]} = context do
    expected = where(context, dir)
    assert Paths.data_dir() == expected
    assert HalC2.Store.home_path() == Path.join(expected, "hal-c2.sqlite")
    assert File.regular?(HalC2.Store.home_path())
    :ok = HalC2.Secrets.put("relay-token", "s3cret")
    assert File.regular?(Path.join(expected, "secrets/relay-token.bin"))
    worktree = elem(HalC2.Vcs.worktree_path("/code/app", "feature/login"), 1)
    assert String.starts_with?(worktree, Path.join(expected, "worktrees") <> "/")
    context
  end

  step ~r/^its logs are in (?<dir>.+)$/, %{args: [dir]} = context do
    expected = where(context, dir)
    assert Path.join(Paths.state_dir(), "logs") == expected
    assert HalC2.Environment.server_config()["observability"]["logsDirectoryPath"] == expected

    for path <- [HalC2.Traces.path(), HalC2.ProviderLog.path("thread-1")],
        do: assert(String.starts_with?(path, expected <> "/"), path)

    context
  end

  step "it keeps its log in {string}", %{args: [file]} = context do
    expected = Storage.path(context, file)
    assert HalC2.LogFile.path() == expected
    :ok = HalC2.LogFile.install()
    ExUnit.Callbacks.on_exit(&HalC2.LogFile.uninstall/0)
    context
  end

  step "a line the MC logs is in that file", context do
    require Logger
    Logger.warning("mc-log-file-scenario-line")
    Logger.flush()
    HalC2.LogOutput.filesync(:hal_c2_log_file)
    assert File.read!(HalC2.LogFile.path()) =~ "mc-log-file-scenario-line"
    context
  end

  step "its downloaded tools are in {string}", %{args: [dir]} = context do
    expected = Storage.path(context, dir)
    assert String.starts_with?(HalC2.Acp.Antigravity.managed_dir(), expected <> "/")
    context
  end

  step ~r/^its database is in (?<dir>.+)$/, %{args: [dir]} = context do
    expected = where(context, dir)
    assert HalC2.Store.home_path() == Path.join(expected, "hal-c2.sqlite")
    assert File.regular?(HalC2.Store.home_path())
    context
  end

  step "the user's home has a {string} directory", %{args: [dir]} = context do
    context = Storage.user(context)
    File.mkdir_p!(Storage.path(context, dir))
    context
  end

  step "nothing is written to the user's XDG directories", context do
    for dir <- ~w(~/.config/hal-c2 ~/.local/share/hal-c2 ~/.local/state/hal-c2 ~/.cache/hal-c2),
        do: Storage.assert_untouched(context, Storage.path(context, dir))

    context
  end

  step "a user starts the MC from a release", context do
    Storage.start(context)
  end

  step "the MC starts from a checkout or a release", context do
    World.put_os_env("HAL_C2_HOST", nil)
    World.put_os_env("HAL_C2_MC_HOST", nil)
    boots = [boot_config(:dev), boot_config(:prod)]
    Map.put(context, :boots, boots)
  end

  step "only clients on the same machine can reach it", context do
    for boot <- context.boots, do: assert({{127, 0, 0, 1}, _} = listener(boot))

    # The running MC, too: its listener is on loopback, and no other address answers.
    assert {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(HalC2.Web.Listener)

    if ip = lan_address() do
      assert {:error, _} = :gen_tcp.connect(ip, port, [], 1_000)
    end

    context
  end

  step "a user starts the MC with a LAN or tailnet host address", context do
    ip = lan_address() || flunk("this machine has no non-loopback IPv4 address")
    host = ip |> :inet.ntoa() |> to_string()
    World.put_app_env(:host, host)
    %{context | mc: Mc.restart(context.mc), clients: %{}} |> Map.put(:lan_host, host)
  end

  step "clients on that network can reach it", context do
    assert {:ok, {{200, body}, _}} = lan_request(context, :get, "/.well-known/hal-c2/environment")
    assert JSON.decode!(body)["environmentId"] == context.mc.environment
    context
  end

  step "its pairing links use that address", context do
    [link] = Mc.run_task(Mix.Tasks.HalC2.Pair, [])
    base = "http://#{context.lan_host}:#{context.mc.port}/pair#token="
    assert String.starts_with?(link, base), link

    # The link's token pairs over that address.
    token = String.replace_prefix(link, base, "")

    form =
      URI.encode_query(%{
        "grant_type" => "urn:ietf:params:oauth:grant-type:token-exchange",
        "subject_token" => token,
        "subject_token_type" => "urn:hal-c2:params:oauth:token-type:environment-bootstrap",
        "client_label" => "Laptop"
      })

    assert {:ok, {{200, body}, _}} = lan_request(context, :post, "/oauth/token", form)
    assert %{"access_token" => _} = JSON.decode!(body)
    context
  end

  # --- one MC per home ---------------------------------------------------------------------

  # The other MC is an OS process of its own holding the lock as an MC does
  # (`HalC2.HomeLock`): the lock belongs to a process, and goes with it.
  step "an MC holds its HAL-C2 home", context do
    path = HalC2.HomeLock.path(Mc.tmp_dir(context.mc, "held-home"))
    Map.merge(context, %{lock: path, holder: hold_lock(path)})
  end

  step "an MC held its HAL-C2 home and was killed", context do
    path = HalC2.HomeLock.path(Mc.tmp_dir(context.mc, "held-home"))
    kill_holder(hold_lock(path))
    Map.put(context, :lock, path)
  end

  step "another MC starts on that home", context do
    Map.put(context, :claimed, HalC2.HomeLock.acquire(path: context.lock))
  end

  step "it is refused the home", context do
    assert context.claimed == {:error, :held}
    context
  end

  step "it takes the home", context do
    assert context.claimed == :ok
    context
  end

  step "the background service starts an MC on that home", context do
    Map.put(
      context,
      :waiter,
      Task.async(fn -> HalC2.HomeLock.acquire(path: context.lock, wait: true) end)
    )
  end

  step "the service's MC waits without opening the files", context do
    assert Task.yield(context.waiter, 1_500) == nil
    refute File.exists?(Path.join(Path.dirname(context.lock), "hal-c2.sqlite"))
    context
  end

  # A socket in place of systemd's, which the MC takes as the unit's (`NOTIFY_SOCKET`).
  step "the background service starts an MC on that home under a unit that waits for it",
       context do
    path = Path.join(System.tmp_dir!(), "notify-#{System.unique_integer([:positive])}.sock")
    {:ok, socket} = :socket.open(:local, :dgram)
    :ok = :socket.bind(socket, %{family: :local, path: path})

    ExUnit.Callbacks.on_exit(fn ->
      HalC2.Service.Notify.forget()
      File.rm(path)
    end)

    World.put_os_env("NOTIFY_SOCKET", path)
    :ok = HalC2.Service.Notify.claim()
    assert System.get_env("NOTIFY_SOCKET") == nil
    waiter = Task.async(fn -> HalC2.HomeLock.acquire(path: context.lock, wait: true) end)
    Map.merge(context, %{notify: socket, waiter: waiter})
  end

  step "the unit is told the MC waits for the MC holding the home, naming its process",
       context do
    assert {:ok, "STATUS=Waiting for another MC" <> rest} = :socket.recv(context.notify, 0, 5_000)
    assert rest =~ Path.dirname(context.lock)
    {:os_pid, holder} = Port.info(context.holder, :os_pid)
    # Where the system lists its file locks (Linux).
    if File.exists?("/proc/locks"), do: assert(rest =~ " (process #{holder}) ")
    assert Task.yield(context.waiter, 500) == nil
    assert :socket.recv(context.notify, 0, 500) == {:error, :timeout}
    context
  end

  # The MC's services start in order, each once the one before it is up (one_for_one), so
  # the readiness they end with comes after the home's lock and the listener.
  step "the unit is told the MC is up only once it holds the home and listens", context do
    kill_holder(context.holder)
    assert Task.await(context.waiter, 10_000) == :ok
    assert :socket.recv(context.notify, 0, 500) == {:error, :timeout}

    children = HalC2.Application.children()
    ready = Enum.find_index(children, &match?(%{id: :service_ready}, &1))

    for child <- [HalC2.HomeLock, HalC2.Web, HalC2.RuntimeRecord],
        do: assert(Enum.find_index(children, &(&1 == child)) < ready)

    %{start: {Task, :start_link, [fun]}} = Enum.at(children, ready)
    fun.()
    assert {:ok, "READY=1"} = :socket.recv(context.notify, 0, 5_000)
    context
  end

  step "it takes the home once the other MC stops", context do
    kill_holder(context.holder)
    assert Task.await(context.waiter, 10_000) == :ok
    context
  end

  defp hold_lock(path) do
    sqlite3 = System.find_executable("sqlite3") || flunk("these steps need sqlite3")
    port = Port.open({:spawn_executable, sqlite3}, [:binary, :exit_status, args: [path]])
    Port.command(port, "BEGIN EXCLUSIVE;\nSELECT 'held';\n")
    assert_receive {^port, {:data, "held" <> _}}, 5_000
    port
  end

  defp kill_holder(port) do
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    System.cmd("kill", ["-9", Integer.to_string(os_pid)])
    assert_receive {^port, {:exit_status, _}}, 5_000
  end

  # --- a damaged state database ------------------------------------------------------------

  # A home of the scenario's own (`{:mc, dir}`, as `HAL_C2_MC_HOME` gives one) whose
  # database is a few bytes of something else. "the MC starts" (common_steps.exs)
  # boots a whole MC on it with `boot_damaged/1`.
  @not_a_database "this is not an SQLite database"

  step "the MC's state database file is damaged or not a valid SQLite database", context do
    home = Mc.tmp_dir(context.mc, "damaged")
    database = Path.join([home, "data", "hal-c2.sqlite"])
    File.mkdir_p!(Path.dirname(database))
    File.write!(database, @not_a_database)
    Map.put(context, :damaged, %{home: home, database: database})
  end

  step "startup fails cleanly with an error naming the database file path", context do
    %{damaged: %{home: home, database: database}, damaged_boot: {output, status}} = context
    assert status == 65, output
    assert output =~ "The MC's state database #{database} is damaged"
    # That one line, not the store's crash or the application's.
    refute output =~ ~r/failed_to_start_child|Kernel pid terminated|\*\* \(|started: /
    assert File.read!(Path.join([home, "state", "logs", "server.log"])) =~ database
    # The user's file is left as it was.
    assert File.read!(database) == @not_a_database
    refute File.exists?(database <> "-wal")
    context
  end

  step "the error tells the user to quit HAL-C2 and move the database and its -wal\\/-shm files aside or restore a backup",
       context do
    {output, _status} = context.damaged_boot

    assert output =~
             "Quit HAL-C2, then move #{context.damaged.database} and its -wal and -shm files aside, " <>
               "or restore them from a backup"

    context
  end

  @doc """
  Starts the MC on `context.damaged.home` in a VM of its own, as a release starts it,
  since the MC halts that VM: `context.damaged_boot` is its output and exit status. It
  runs with the tests' config, and with HOME and the XDG directories in the scenario's
  folder, so nothing it does reaches the user's own.
  """
  def boot_damaged(%{damaged: %{home: home}} = context),
    do: Map.put(context, :damaged_boot, HalC2.Test.OwnVm.boot(home))

  # --- a store that has to migrate ---------------------------------------------------------

  # A migration is as slow as the scenario likes: each says which it is before it runs, and
  # waits there for the step to let it on (`HalC2.Test.HeldMigrations`).

  step "an existing database has several slow pending schema migrations at startup", context do
    thread = "migrated"
    patch = {"thread", thread, %{"s" => %{"id" => thread, "title" => "Migrated"}}}
    {:ok, _} = HalC2.Store.append([{:thread, thread, [patch]}])
    Mc.stop(context.mc)

    :ok =
      ForeignMc.sql(context.mc.store, [
        "DROP INDEX events_shell",
        "DROP INDEX messages_typed"
      ])

    :ok = ForeignMc.older(context.mc.store)
    pending = HalC2.Store.pending_migrations(context.mc.store)
    assert length(pending) == 3
    Map.put(context, :pending_migrations, pending)
  end

  step "the MC starts and clients probe its environment endpoint before migrations finish",
       context do
    booting = boot_held(context)
    {store, line} = HeldMigrations.next()

    # The first migration is held until a later step, so whatever answers does so before
    # any has run.
    probe = Mc.request(context.mc, :get, "/.well-known/hal-c2/environment")
    Map.merge(context, %{booting: booting, held: {store, line}, probe: probe})
  end

  step "the MC responds promptly with HTTP 503 and a Retry-After header instead of hanging",
       context do
    assert {503, headers, ""} = context.probe
    assert {_, seconds} = List.keyfind(headers, "retry-after", 0)
    assert String.to_integer(seconds) in 1..60

    # Only the probe is answered: everyone else finds what a stopped MC gives them.
    for path <- ["/", "/ws", "/api/auth/session"] do
      {:ok, socket} =
        :gen_tcp.connect({127, 0, 0, 1}, context.mc.port, [:binary, active: false])

      :ok = :gen_tcp.send(socket, "GET #{path} HTTP/1.1\r\nhost: mc\r\n\r\n")
      assert {:error, _closed} = :gen_tcp.recv(socket, 0, HalC2.Test.Wait.ms())
    end

    context
  end

  step "each migration logs its \"N of M\" progress and commits on its own so a restart resumes at the next migration",
       context do
    %{mc: mc, booting: booting, pending_migrations: [first, second, third]} = context
    {store, line} = context.held
    assert line == "store migration 1 of 3: #{first}"
    HeldMigrations.go(store)
    assert {^store, line} = HeldMigrations.next()
    assert line == "store migration 2 of 3: #{second}"

    # The machine goes down here: one migration is in, two are not.
    true = Node.monitor(booting, true)
    catch_error(:erpc.call(booting, :erlang, :halt, [1, [flush: false]]))
    assert_receive {:nodedown, ^booting}, HalC2.Test.Wait.ms()
    assert HalC2.Store.pending_migrations(mc.store) == [second, third]

    peer = boot_held(context)
    assert {store, line} = HeldMigrations.next()
    assert line == "store migration 1 of 2: #{second}"
    HeldMigrations.go(store)
    assert {^store, line} = HeldMigrations.next()
    assert line == "store migration 2 of 2: #{third}"
    assert {503, _, ""} = Mc.request(mc, :get, "/.well-known/hal-c2/environment")
    HeldMigrations.go(store)

    # Then it is up, at the same address, with what it had.
    assert_receive {:booted, ^peer, :ok}, HalC2.Test.Wait.ms()
    assert {200, _, descriptor} = Mc.request(mc, :get, "/.well-known/hal-c2/environment")
    assert descriptor["environmentId"] == mc.environment
    assert HalC2.Store.pending_migrations(mc.store) == []

    assert HalC2.Store.streams_present(mc.store, ["migrated"]) == MapSet.new(["migrated"])
    context
  end

  # Starts the MC again on the scenario's home and address, in a VM of its own, with each of
  # its migrations held. `{:booted, peer, :ok}` once it is up.
  defp boot_held(%{mc: mc}) do
    test = self()
    peer = Mc.peer_vm(stoppable: true)
    call = &:erpc.call(peer, &1, &2, &3)
    :ok = HeldMigrations.hold(call)

    spawn(fn ->
      booted =
        try do
          PeerEnv.start_mc(call, start_mc: true, home: mc.home, port: mc.port)
        catch
          kind, reason -> {kind, reason}
        end

      send(test, {:booted, peer, booted})
    end)

    peer
  end

  # --- the runtime record -----------------------------------------------------------------

  # The scenario's MC is up once its listener is bound (`HalC2.Test.Mc.start/3`).
  step "the MC is serving clients", context do
    assert {200, _, _} = Mc.request(context.mc, :get, "/.well-known/hal-c2/environment")
    context
  end

  step "its state directory holds a runtime record naming its process, port, origin and start time",
       context do
    path = Path.join(Paths.state_dir(), "server-runtime.json")
    assert path == HalC2.RuntimeRecord.path()
    record = path |> File.read!() |> JSON.decode!()
    assert record["version"] == 1
    assert record["pid"] == String.to_integer(System.pid())
    assert record["port"] == context.mc.port
    assert record["origin"] == "http://127.0.0.1:#{context.mc.port}"
    assert {:ok, _, _} = DateTime.from_iso8601(record["startedAt"])
    Map.put(context, :runtime_record, record)
  end

  step "that origin serves the MC's environment descriptor", context do
    assert {200, %{"environmentId" => id, "orchestrationProtocolVersion" => 3}} =
             Mc.http(context.runtime_record["origin"], :get, "/.well-known/hal-c2/environment")

    assert id == context.mc.environment
    context
  end

  step "its state directory holds no runtime record", context do
    refute File.exists?(HalC2.RuntimeRecord.path())
    context
  end

  # --- identity ---------------------------------------------------------------------------

  step "the MC starts for the first time", context do
    if context[:storage_user] do
      Storage.first_start(context)
    else
      fresh = Mc.tmp_dir(context.mc, "fresh-home")
      %{context | mc: Mc.restart(%{context.mc | home: fresh}), clients: %{}}
    end
  end

  step "it writes an access token file readable only by its owner", context do
    path = Path.join(context.mc.home, "access-token")
    assert {:ok, %File.Stat{mode: mode}} = File.stat(path)
    assert Bitwise.band(mode, 0o777) == 0o600
    Map.put(context, :token_file, path)
  end

  # As one an MC from before the marker left.
  step "an MC whose home has no marker yet", context do
    home = Mc.tmp_dir(context.mc, "marked-home")
    HalC2.Paths.ensure!(Map.new([:config, :data, :state, :cache], &{&1, home}))
    File.rm(Path.join(home, HalC2.HomeMarker.name()))
    File.write!(Path.join(home, "access-token"), "an-old-token")
    refute HalC2.HomeMarker.in?(home)
    %{context | mc: %{context.mc | home: home}}
  end

  step "each of its directories has the marker that tells another MC whose it is", context do
    dirs = HalC2.Paths.dirs()
    kinds = Enum.uniq([dirs.config, dirs.data, dirs.state, dirs.cache])
    assert context.mc.home in kinds
    for dir <- kinds, do: assert(HalC2.HomeMarker.in?(dir), "#{dir} is not marked")
    context
  end

  step "the marker holds nothing secret", context do
    marker = File.read!(Path.join(context.mc.home, HalC2.HomeMarker.name()))
    # The same words for every MC, so no part of it is this one's.
    other = Mc.tmp_dir(context.mc, "other-home")
    :ok = HalC2.HomeMarker.write(other)
    assert marker == File.read!(Path.join(other, HalC2.HomeMarker.name()))
    refute marker =~ "an-old-token"
    context
  end

  step "the next start leaves the marker as it is", context do
    marker = Path.join(context.mc.home, HalC2.HomeMarker.name())
    File.touch!(marker, 1_000_000_000)
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    assert File.stat!(marker, time: :posix).mtime == 1_000_000_000
    context
  end

  step "local tools connect with that token", context do
    token = File.read!(context.token_file)
    assert {:ok, client} = WsClient.connect(context.mc.port, "/ws?token=#{token}")
    client = WsClient.send_json(client, %{"t" => "ping"})
    assert {%{"t" => "pong"}, _} = Mc.await(client, &(&1["t"] == "pong"))
    context
  end

  step "the MC started once and recorded its environment id", context do
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}

    {200, _, %{"environmentId" => id}} =
      Mc.request(context.mc, :get, "/.well-known/hal-c2/environment")

    assert File.read!(Path.join(context.mc.home, "environment-id")) == id
    Map.put(context, :environment_id, id)
  end

  step "the MC restarts on another port", context do
    old_port = context.mc.port
    mc = Mc.restart(%{context.mc | port: 0})
    assert mc.port != old_port
    %{context | mc: mc, clients: %{}}
  end

  step "the MC's environment id file is empty, its first write cut short", context do
    path = Path.join(Paths.data_dir(), "environment-id")
    Mc.stop(context.mc)
    File.write!(path, "")
    Map.put(context, :environment_id_file, path)
  end

  step "the MC starts and later restarts", context do
    started = Mc.restart(context.mc)
    %{context | mc: Mc.restart(started), clients: %{}} |> Map.put(:first_start, started)
  end

  step "it made itself an environment id at the first start and reports it after the second",
       context do
    assert {200, _, %{"environmentId" => id}} =
             Mc.request(context.mc, :get, "/.well-known/hal-c2/environment")

    assert id =~ ~r/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/
    assert id == context.first_start.environment
    assert File.read!(context.environment_id_file) == id
    context
  end

  step "it reports the same environment id", context do
    assert {200, _, %{"environmentId" => id}} =
             Mc.request(context.mc, :get, "/.well-known/hal-c2/environment")

    assert id == context.environment_id
    context
  end

  step "no label is configured", context do
    World.put_os_env("HAL_C2_LABEL", nil)
    context
  end

  step "HAL_C2_LABEL is {string}", %{args: [label]} = context do
    World.put_os_env("HAL_C2_LABEL", label)
    context
  end

  step "a client reads the MC's environment descriptor", context do
    assert {200, _, descriptor} =
             Mc.request(context.mc, :get, "/.well-known/hal-c2/environment")

    Map.put(context, :descriptor, descriptor)
  end

  # On Linux the MC asks for a display name only under WSL, where Windows' `cmd.exe /c
  # hostname` gives it (`HalC2.Wsl`). A `cmd.exe` and a `hostnamectl` that never answer
  # stand in; each writes its pid, so only those are stopped afterwards.
  step "the MC runs on Linux and asking the system for its display hostname never answers",
       context do
    bin = Mc.tmp_dir(context.mc, "hanging-bin")
    pids = Mc.tmp_dir(context.mc, "hanging-pids")

    for name <- ["cmd.exe", "hostnamectl"],
        do: tool(bin, name, "echo $$ >> #{sh(Path.join(pids, name))}\nexec sleep 60")

    ExUnit.Callbacks.on_exit(fn ->
      for file <- File.ls!(pids),
          pid <- String.split(File.read!(Path.join(pids, file))),
          do: System.cmd("kill", ["-9", pid], stderr_to_stdout: true)

      Enum.each([:host, :failed_at], &:persistent_term.erase({HalC2.Wsl, &1}))
    end)

    World.put_app_env(:wsl, true)
    World.put_os_env("HAL_C2_LABEL", nil)
    World.put_os_env("PATH", bin <> ":" <> System.get_env("PATH", ""))
    Map.put(context, :hanging_pids, pids)
  end

  # Timed from a fresh read: what the MC remembers of an earlier failure is dropped.
  step "it stops waiting after {int} seconds and uses the machine's hostname",
       %{args: [seconds]} = context do
    Enum.each([:host, :failed_at], &:persistent_term.erase({HalC2.Wsl, &1}))
    {micros, label} = :timer.tc(&HalC2.Environment.label/0)
    {:ok, host} = :inet.gethostname()
    assert label == List.to_string(host)
    assert File.exists?(Path.join(context.hanging_pids, "cmd.exe"))
    assert div(micros, 1_000) in (seconds * 1_000 - 100)..(seconds * 1_000 + 3_000)
    context
  end

  step "the label is the machine's host name", context do
    {:ok, host} = :inet.gethostname()
    assert context.descriptor["label"] == List.to_string(host)
    context
  end

  step "the label is {string}", %{args: [label]} = context do
    assert context.descriptor["label"] == label
    context
  end

  step "it names the environment id, label, platform and server version", context do
    d = context.descriptor
    assert d["environmentId"] == context.mc.environment
    assert is_binary(d["label"]) and d["label"] != ""
    assert %{"os" => os, "arch" => arch} = d["platform"]
    assert os in ~w(linux darwin win32) and is_binary(arch)
    assert d["serverVersion"] == HalC2.Upgrade.version()
    context
  end

  step "it declares orchestration protocol version {int}", %{args: [version]} = context do
    assert context.descriptor["orchestrationProtocolVersion"] == version
    context
  end

  step "it lists the MC's capabilities", context do
    capabilities = context.descriptor["capabilities"]
    assert capabilities["serverResolvedCommandContext"] == true
    assert capabilities["attachmentUploads"] == true
    # A checkout cannot install versions, so it does not offer to.
    refute Map.has_key?(capabilities, "serverSelfUpdate")
    context
  end

  # --- the service wrapper ----------------------------------------------------------------

  step "the MC runs under the service wrapper", context do
    service_wrapper(context)
  end

  # The real bin/hal-c2-service around a stand-in bin/hal_c2 that logs each start.
  defp service_wrapper(context) do
    bin = Path.join(Mc.tmp_dir(context.mc, "release"), "bin")
    File.mkdir_p!(bin)
    wrapper = Path.join(bin, "hal-c2-service")
    File.cp!(Path.join(project_dir(), "rel/overlays/bin/hal-c2-service"), wrapper)
    File.chmod!(wrapper, 0o755)
    log = Path.join(bin, "starts.log")

    # A stand-in for bin/hal_c2: the first start exits asking for a restart (75, what
    # `HalC2.Upgrade` stops with), the second with an ordinary failure.
    File.write!(Path.join(bin, "hal_c2"), """
    #!/bin/sh
    echo "$* service=$HAL_C2_SERVICE" >> #{sh(log)}
    [ "$(wc -l < #{sh(log)})" -eq 1 ] && exit 75
    exit 3
    """)

    File.chmod!(Path.join(bin, "hal_c2"), 0o755)
    Map.put(context, :wrapper, %{path: wrapper, log: log})
  end

  step "the MC exits asking for a restart", context do
    {_, status} = System.cmd(context.wrapper.path, ["--flag"], env: [{"HAL_C2_SERVICE", nil}])
    Map.put(context, :wrapper_status, status)
  end

  step "the wrapper starts the MC again", context do
    assert ["start --flag service=1", "start --flag service=1"] =
             context.wrapper.log |> File.read!() |> String.split("\n", trim: true)

    context
  end

  step "any other exit stops the wrapper", context do
    assert context.wrapper_status == 3
    context
  end

  step "the MC command is run with a bare word that names no command or existing directory",
       context do
    context = service_wrapper(context)

    result =
      System.cmd(context.wrapper.path, ["strat"],
        cd: Mc.tmp_dir(context.mc, "cwd"),
        stderr_to_stdout: true
      )

    Map.put(context, :wrapper_result, result)
  end

  step "it fails with help instead of starting a server", context do
    {out, status} = context.wrapper_result
    assert status != 0
    assert out =~ "unknown command 'strat'"
    assert out =~ "usage: hal-c2-service"
    refute File.exists?(context.wrapper.log)
    context
  end

  step "the MC is running under the service wrapper", context do
    bin = Path.join(Mc.tmp_dir(context.mc, "release"), "bin")
    File.mkdir_p!(bin)
    wrapper = Path.join(bin, "hal-c2-service")
    File.cp!(Path.join(project_dir(), "rel/overlays/bin/hal-c2-service"), wrapper)
    File.chmod!(wrapper, 0o755)
    log = Path.join(bin, "starts.log")
    [ready, stopping, release] = for name <- ~w(ready stopping release), do: Path.join(bin, name)
    {_, 0} = System.cmd("mkfifo", [ready, stopping, release])

    # A stand-in for bin/hal_c2 that says when it is up and when it was told to stop,
    # and then stops only once it is let go, as an MC closing its threads takes a while.
    File.write!(Path.join(bin, "hal_c2"), """
    #!/bin/sh
    STOPPING=#{sh(stopping)} RELEASE=#{sh(release)} LOG=#{sh(log)}
    trap 'echo told > "$STOPPING"; read _ < "$RELEASE"; echo stopped >> "$LOG"; exit 0' TERM
    echo up > #{sh(ready)}
    while :; do sleep 1 & wait $!; done
    """)

    File.chmod!(Path.join(bin, "hal_c2"), 0o755)

    Map.put(context, :wrapper, %{
      path: wrapper,
      log: log,
      ready: ready,
      stopping: stopping,
      release: release
    })
  end

  # systemd and launchd signal the process they started, which is the wrapper. Says
  # whether the wrapper was still there while the MC was stopping, then its exit status.
  step "the service manager stops the wrapper", %{wrapper: wrapper} = context do
    script = """
    "$0" & pid=$!
    read _ < "$1"
    kill -TERM "$pid"
    read _ < "$2"
    case "$(ps -o stat= -p "$pid")" in ""|Z*) waited=no ;; *) waited=yes ;; esac
    echo go > "$3"
    wait "$pid"
    echo "$waited $?"
    """

    {out, 0} =
      System.cmd("sh", [
        "-c",
        script,
        wrapper.path,
        wrapper.ready,
        wrapper.stopping,
        wrapper.release
      ])

    Map.put(context, :wrapper_stop, String.trim(out))
  end

  step "the MC is told to stop and the wrapper waits for it", context do
    assert context.wrapper_stop == "yes 0"
    assert File.read!(context.wrapper.log) == "stopped\n"
    context
  end

  step "the MC under the service wrapper is starting and misses a stop", context do
    bin = Path.join(Mc.tmp_dir(context.mc, "release"), "bin")
    File.mkdir_p!(bin)
    wrapper = Path.join(bin, "hal-c2-service")
    File.cp!(Path.join(project_dir(), "rel/overlays/bin/hal-c2-service"), wrapper)
    File.chmod!(wrapper, 0o755)
    log = Path.join(bin, "stops.log")
    ready = Path.join(bin, "ready")
    {_, 0} = System.cmd("mkfifo", [ready])

    # A stand-in for bin/hal_c2 that drops the first TERM, as a booting BEAM does, and
    # stops on the next. It gives up after 15 seconds, so it cannot outlive a failed run.
    File.write!(Path.join(bin, "hal_c2"), """
    #!/bin/sh
    LOG=#{sh(log)}
    trap 'echo missed >> "$LOG"; trap "echo stopped >> \\"$LOG\\"; exit 0" TERM' TERM
    echo up > #{sh(ready)}
    i=0
    while [ "$i" -lt 15 ]; do sleep 1 & wait $!; i=$((i + 1)); done
    """)

    File.chmod!(Path.join(bin, "hal_c2"), 0o755)
    Map.put(context, :wrapper, %{path: wrapper, log: log, ready: ready})
  end

  step "the service manager stops the wrapper while the MC starts",
       %{wrapper: wrapper} = context do
    script = """
    "$0" & pid=$!
    read _ < "$1"
    kill -TERM "$pid"
    # A wrapper that never stops is killed, so the scenario fails rather than hangs.
    ( sleep 10; kill -KILL "$pid" ) >/dev/null 2>&1 & guard=$!
    wait "$pid"
    echo "$?"
    kill "$guard" 2>/dev/null
    """

    {out, 0} = System.cmd("sh", ["-c", script, wrapper.path, wrapper.ready])
    Map.put(context, :wrapper_stop, String.trim(out))
  end

  step "the wrapper tells the MC again until it stops", context do
    assert context.wrapper_stop == "0"
    assert File.read!(context.wrapper.log) == "missed\nstopped\n"
    context
  end

  step "the MC under the service wrapper does not stop when told", context do
    bin = Path.join(Mc.tmp_dir(context.mc, "release"), "bin")
    File.mkdir_p!(bin)
    wrapper = Path.join(bin, "hal-c2-service")
    File.cp!(Path.join(project_dir(), "rel/overlays/bin/hal-c2-service"), wrapper)
    File.chmod!(wrapper, 0o755)
    [log, pid, ready] = for name <- ~w(told.log mc.pid ready), do: Path.join(bin, name)
    {_, 0} = System.cmd("mkfifo", [ready])

    # A stand-in for bin/hal_c2 that notes each stop and goes on, as an MC hung on its way
    # down does. It gives up after 30 seconds, so it cannot outlive a failed run.
    File.write!(Path.join(bin, "hal_c2"), """
    #!/bin/sh
    trap 'echo told >> #{sh(log)}' TERM
    echo $$ > #{sh(pid)}
    echo up > #{sh(ready)}
    i=0
    while [ "$i" -lt 30 ]; do sleep 1 & wait $!; i=$((i + 1)); done
    """)

    File.chmod!(Path.join(bin, "hal_c2"), 0o755)
    Map.put(context, :wrapper, %{path: wrapper, log: log, pid: pid, ready: ready})
  end

  # With a two-second deadline for the wrapper in place of its own. Says the wrapper's exit
  # status and how many seconds the stop took.
  step "the service manager stops the wrapper and waits for it", %{wrapper: wrapper} = context do
    script = """
    HAL_C2_STOP_DEADLINE=2 "$0" & pid=$!
    read _ < "$1"
    start=$(date +%s)
    kill -TERM "$pid"
    # A wrapper that never stops is killed, so the scenario fails rather than hangs.
    ( sleep 20; kill -KILL "$pid" ) >/dev/null 2>&1 & guard=$!
    wait "$pid"
    status=$?
    kill "$guard" 2>/dev/null
    echo "$status $(($(date +%s) - start))"
    """

    {out, 0} = System.cmd("sh", ["-c", script, wrapper.path, wrapper.ready])
    [status, seconds] = out |> String.split() |> Enum.map(&String.to_integer/1)
    Map.put(context, :wrapper_stop, %{status: status, seconds: seconds})
  end

  step "the wrapper kills the MC once its stop deadline passes", context do
    # Killed (128 + SIGKILL), after the deadline and well before the guard.
    assert context.wrapper_stop.status == 137
    assert context.wrapper_stop.seconds in 2..10
    assert File.read!(context.wrapper.log) =~ "told"
    pid = context.wrapper.pid |> File.read!() |> String.trim()
    assert {_, status} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
    assert status != 0
    context
  end

  # The manager kills only the wrapper when its stop times out (KillMode=process), so a
  # timeout shorter than the wrapper's deadline would leave the MC behind.
  step "the service manager's own stop timeout is longer than that deadline", context do
    [deadline] =
      Regex.run(
        ~r/HAL_C2_STOP_DEADLINE:-(\d+)/,
        File.read!(Path.join(project_dir(), "rel/overlays/bin/hal-c2-service")),
        capture: :all_but_first
      )

    {context, tools} = service_user(context)
    assert {:ok, %{"unitPath" => unit}} = HalC2.Service.install()
    unit = File.read!(unit)
    assert [timeout] = Regex.run(~r/^TimeoutStopSec=(\d+)$/m, unit, capture: :all_but_first)
    assert String.to_integer(timeout) > String.to_integer(deadline)
    assert unit =~ ~r/^KillMode=process$/m

    World.put_app_env(:service_platform, {:unix, :darwin})
    World.put_app_env(:launchctl_command, Path.join(Path.dirname(tools), "launchctl"))
    assert {:ok, %{"unitPath" => plist}} = HalC2.Service.install()

    assert [timeout] =
             Regex.run(~r{<key>ExitTimeOut</key>\s*<integer>(\d+)</integer>}, File.read!(plist),
               capture: :all_but_first
             )

    assert String.to_integer(timeout) > String.to_integer(deadline)
    context
  end

  step "a user asks to install the background service", context do
    {context, tools} = service_user(context)
    assert {:ok, status} = HalC2.Service.install()
    Map.merge(context, %{service: status, service_tools: tools})
  end

  step "installing the background service wrote the new version but the service manager could not start it",
       context do
    {context, tools} = service_user(context)
    Storage.service_state(tools, "start-fails", true)
    assert {:error, _} = HalC2.Service.install()
    assert File.exists?(HalC2.Service.status()["unitPath"])
    Map.put(context, :service_tools, tools)
  end

  # The second ask: what status said going in, then an install the service manager can run.
  step "a user asks to install the background service again", context do
    Storage.service_state(context.service_tools, "start-fails", false)
    before = HalC2.Service.status()
    assert {:ok, status} = HalC2.Service.install()
    Map.merge(context, %{service: status, service_before: before})
  end

  step "the service status says it needs repair", context do
    assert %{"installed" => true, "current" => false, "problems" => ["service-stopped"]} =
             context.service_before

    context
  end

  step "the install starts it again", context do
    assert %{"current" => true, "problems" => []} = context.service

    restarts =
      Enum.count(calls(context), &(&1 == "systemctl --user restart --no-block hal-c2.service"))

    assert restarts == 2
    context
  end

  step "the MC is registered with the system's service manager", context do
    unit = File.read!(context.service["unitPath"])
    release = System.get_env("RELEASE_ROOT")
    assert unit =~ "ExecStart=#{release}/bin/hal-c2-service"
    # The user named no home, so the service finds the MC's directories itself.
    refute unit =~ "HAL_C2_MC_HOME"
    refute unit =~ "HAL_C2_HOME"
    assert context.service["installed"] and context.service["current"]
    assert "systemctl --user daemon-reload" in calls(context)
    assert "systemctl --user restart --no-block hal-c2.service" in calls(context)
    context
  end

  step "it starts on login", context do
    assert File.read!(context.service["unitPath"]) =~ "WantedBy=default.target"
    assert "systemctl --user enable hal-c2.service" in calls(context)
    # Lingering keeps it running after the user logs out.
    assert File.exists?(Path.join(Path.dirname(context.service_tools), "linger"))
    context
  end

  step "the user can see its status and remove it again", context do
    assert %{"installed" => true, "current" => true, "logPath" => log} = HalC2.Service.status()
    assert log == Path.join([context.mc.home, "logs", "boot-service.log"])

    assert :ok = HalC2.Service.uninstall()
    assert "systemctl --user disable --now hal-c2.service" in calls(context)
    refute HalC2.Service.status()["installed"]

    refute File.exists?(context.service["unitPath"])
    # The MC's state stays.
    assert File.exists?(Path.join(context.mc.home, "hal-c2.sqlite"))
    context
  end

  # --- release packaging and sidecars -----------------------------------------------------

  step "a maintainer builds a release bundle", context do
    version = HalC2.Upgrade.version()
    out = Mc.tmp_dir(context.mc, "out")
    path = Mix.Tasks.HalC2.Bundle.bundle(out, fake_release(context, version))
    Map.merge(context, %{bundle: path, bundle_out: out, bundle_version: version})
  end

  step "it writes one archive named for the version and platform", context do
    name = "hal-c2-mc-#{context.bundle_version}-#{HalC2.Upgrade.platform()}.tar.gz"
    assert Path.basename(context.bundle) == name
    assert Path.wildcard(Path.join(context.bundle_out, "*.tar.gz")) == [context.bundle]
    {:ok, entries} = :erl_tar.table(String.to_charlist(context.bundle), [:compressed])
    entries = Enum.map(entries, &to_string/1)
    assert Enum.any?(entries, &String.starts_with?(&1, "releases/#{context.bundle_version}"))
    assert Enum.any?(entries, &String.starts_with?(&1, "erts-17.0.5"))
    context
  end

  step "an executable single-file MC named the same without the extension", context do
    single = String.replace_suffix(context.bundle, ".tar.gz", "")
    assert File.stat!(single).mode |> Bitwise.band(0o111) != 0
    # The bundle rides unchanged behind the script.
    assert String.ends_with?(File.read!(single), File.read!(context.bundle))
    context
  end

  step "a SHA-256 file beside each", context do
    for path <- [context.bundle, String.replace_suffix(context.bundle, ".tar.gz", "")] do
      sum = :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)
      assert File.read!(path <> ".sha256") == "#{sum}  #{Path.basename(path)}\n"
    end

    context
  end

  # --- the single-file MC ---------------------------------------------------------------

  step "the single-file MC of a release", context do
    Map.merge(context, single_file(context, HalC2.Upgrade.version()))
  end

  step "a user ran the single-file MC of a release", context do
    context = Map.merge(context, single_file(context, HalC2.Upgrade.version()))
    run_single(context, context.single, [])
    File.write!(context.starts, "")
    # A file the release did not ship, to tell whether it is unpacked again.
    File.write!(Path.join([context.release_root, "bin", "local"]), "")
    context
  end

  step "the MC has since upgraded itself to {string}", %{args: [version]} = context do
    # What `HalC2.Upgrade` leaves behind after installing a version.
    File.mkdir_p!(Path.join([context.release_root, "releases", version]))

    File.write!(
      Path.join([context.release_root, "releases/start_erl.data"]),
      "17.0.5 #{version}\n"
    )

    context
  end

  step "the install was cut off before it named the release to start", context do
    # The release is in place, but start_erl.data and the finished mark never landed.
    releases = Path.join(context.release_root, "releases")
    File.rm!(Path.join(releases, "start_erl.data"))
    File.rm!(Path.join(releases, "#{HalC2.Upgrade.version()}.installed"))
    context
  end

  step "a user runs it with {string}", %{args: [arg]} = context do
    run_single(context, context.single, [arg])
  end

  step "a user runs the single-file MC of {string}", %{args: [version]} = context do
    %{single: single} = single_file(context, version)
    run_single(context, single, [])
  end

  step "the release and its runtime are unpacked in the MC's data directory", context do
    root = context.release_root
    assert root == Path.join([context.single_home, "data", "release"])
    version = HalC2.Upgrade.version()

    for dir <- ["lib/hal_c2-#{version}/ebin", "releases/#{version}", "erts-17.0.5/bin"],
        do: assert(File.dir?(Path.join(root, dir)), "#{dir} is not unpacked")

    assert File.read!(Path.join(root, "releases/start_erl.data")) == "17.0.5 #{version}\n"
    # bin/hal_c2 reads the cookie even with distribution off; the bundle has none.
    cookie = Path.join(root, "releases/COOKIE")
    assert File.read!(cookie) =~ ~r/^[0-9a-f]{64}$/
    assert Bitwise.band(File.stat!(cookie).mode, 0o077) == 0
    # Nothing is left half-unpacked beside it.
    assert File.ls!(Path.join(context.single_home, "data")) == ["release"]
    context
  end

  step "the service wrapper starts the release with {string}", %{args: [arg]} = context do
    assert starts(context) == ["#{HalC2.Upgrade.version()} #{arg}"]
    context
  end

  step "the service wrapper starts {string} with {string}", %{args: [version, arg]} = context do
    assert starts(context) == [String.trim("#{version} #{arg}")]
    context
  end

  step "the installed release is left as it was", context do
    assert File.exists?(Path.join([context.release_root, "bin", "local"]))
    context
  end

  step "the versions installed before are kept", context do
    version = HalC2.Upgrade.version()

    for dir <- [
          "releases/#{version}",
          "lib/hal_c2-#{version}",
          "releases/9.9.9",
          "lib/hal_c2-9.9.9"
        ],
        do: assert(File.dir?(Path.join(context.release_root, dir)), "#{dir} is missing")

    context
  end

  step "the machine has Node {int} or newer", %{args: [major]} = context do
    node = System.find_executable("node") || flunk("node is not installed")
    {"v" <> version, 0} = System.cmd(node, ["--version"])
    assert version |> String.split(".") |> hd() |> String.to_integer() >= major
    World.put_os_env("HAL_C2_NODE_COMMAND", nil)
    Mc.ensure(HalC2.Settings)
    context
  end

  step "the MC needs the Cursor provider", context do
    # The release's own layout (`lib/hal_c2-<version>/priv`, where mix.exs stages the
    # sidecar), put first on the code path so the application resolves to it.
    lib =
      Path.join([Mc.tmp_dir(context.mc, "rel"), "lib", "hal_c2-#{HalC2.Upgrade.version()}"])

    sidecar = Path.join(lib, "priv/cursor-acp/main.mjs")
    File.mkdir_p!(Path.dirname(sidecar))
    File.write!(sidecar, "")
    ebin = Path.join(lib, "ebin")
    File.mkdir_p!(ebin)
    true = :code.add_patha(String.to_charlist(ebin))

    command =
      try do
        HalC2.Acp.command("cursor")
      after
        :code.del_path(String.to_charlist(ebin))
      end

    Map.merge(context, %{acp_command: command, sidecar: sidecar})
  end

  step "it runs the sidecar shipped inside the release", context do
    assert {:ok, ["node", script, "--mode", _], _env} = context.acp_command
    assert script == context.sidecar
    context
  end

  # --- the desktop bootstrap --------------------------------------------------------------

  step "the desktop app launches the MC in bootstrap mode", context do
    World.put_os_env("HAL_C2_BOOTSTRAP_STDIN", "1")
    # Everything the bootstrap sets comes back when the scenario ends.
    # Restored after the scenario; a key that was unset stays unset.
    for key <- [:home, :port, :host, :desktop_token] do
      previous = Application.fetch_env(:hal_c2, key)
      World.put_app_env(key, nil)
      with {:ok, value} <- previous, do: Application.put_env(:hal_c2, key, value)
      if previous == :error, do: Application.delete_env(:hal_c2, key)
    end

    context
  end

  step "the desktop app launches the MC in bootstrap mode with the HAL-C2 home {string}",
       %{args: [home]} = context do
    context = Storage.user(context)
    desktop_bootstrap(context, %{"halC2Home" => Storage.path(context, home)})
  end

  step "the desktop app launches the MC in bootstrap mode without a HAL-C2 home", context do
    context = Storage.user(context)
    desktop_bootstrap(context, %{})
  end

  step "it writes the port, host, HAL-C2 home and bootstrap token as one line on standard input",
       context do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    hal_c2_home = Mc.tmp_dir(context.mc, "desktop-hal-c2")
    token = "desktop-#{System.unique_integer([:positive])}"

    line =
      JSON.encode!(%{
        "port" => port,
        "host" => "127.0.0.1",
        "halC2Home" => hal_c2_home,
        "desktopBootstrapToken" => token
      })

    {:ok, stdin} = StringIO.open(line <> "\n")

    :ok =
      Task.async(fn ->
        Process.group_leader(self(), stdin)
        HalC2.Desktop.configure()
      end)
      |> Task.await()

    # The MC's services come up under what the bootstrap configured, as they do
    # after `HalC2.Desktop.configure/0` in `HalC2.Application`.
    for child <- [
          HalC2.Orchestration.Wake,
          HalC2.RuntimeRecord,
          HalC2.Web,
          HalC2.Shell,
          HalC2.Streams,
          HalC2.Auth,
          HalC2.Store
        ],
        do: ExUnit.Callbacks.stop_supervised(child)

    :persistent_term.erase({HalC2.Web, :token})
    HalC2.Paths.ensure!()

    for child <- [
          {HalC2.Store, path: HalC2.Store.home_path()},
          HalC2.Auth,
          HalC2.Streams,
          HalC2.Shell,
          HalC2.Web
        ],
        do: Mc.ensure(child)

    Map.merge(context, %{desktop: %{port: port, hal_c2_home: hal_c2_home, token: token}})
  end

  step "it writes a bootstrap line asking for the standard-input lifeline, then standard input closes",
       context do
    test = self()
    World.put_app_env(:desktop_exit, &send(test, {:desktop_stdin_closed, &1}))

    line = JSON.encode!(%{"stdinLifeline" => true})
    {:ok, stdin} = StringIO.open(line <> "\n")

    :ok =
      Task.async(fn ->
        Process.group_leader(self(), stdin)
        HalC2.Desktop.configure()
      end)
      |> Task.await()

    context
  end

  step "the MC stops because the desktop app is gone", context do
    assert_receive {:desktop_stdin_closed, 0}, 1_000
    context
  end

  step "the MC listens on that host and port", context do
    port = context.desktop.port
    assert {:ok, {{127, 0, 0, 1}, ^port}} = ThousandIsland.listener_info(HalC2.Web.Listener)

    assert {200, _, %{"environmentId" => _}} =
             Mc.request(%{port: port}, :get, "/.well-known/hal-c2/environment")

    # The window pairs with the token it passed.
    assert {200, %{"access_token" => _}} = Mc.exchange(%{port: port}, context.desktop.token)
    context
  end

  step "the token never appears in the process arguments or environment", context do
    token = context.desktop.token
    refute Enum.any?(System.get_env(), fn {_k, v} -> String.contains?(v, token) end)
    refute Enum.any?(:init.get_arguments(), &(inspect(&1) =~ token))

    case File.read("/proc/#{System.pid()}/cmdline") do
      {:ok, cmdline} -> refute cmdline =~ token
      {:error, _} -> :ok
    end

    context
  end

  # --- printed URL logging & level --------------------------------------------------------

  step "the URL with its token is printed to the terminal", context do
    {_port, token} = printed_url!(context)
    Map.put(context, :announced_token, token)
  end

  step "neither the MC's log files nor its traces hold the token", context do
    token = context.announced_token

    # The announcement again, with tracing on and every log level let through: the
    # test MC logs at :warning, which would hide a token logged at info or debug.
    World.put_app_env(:trace, true)
    level = Logger.level()
    Logger.configure(level: :debug)

    log =
      try do
        ExUnit.CaptureLog.capture_log([level: :debug], fn ->
          World.mix_output(Mix.Tasks.HalC2.Server, :announce)
        end)
      after
        Logger.configure(level: level)
      end

    refute log =~ token

    logs_dir = Path.join(Paths.state_dir(), "logs")

    for file <- Path.wildcard(Path.join(logs_dir, "**/*")), File.regular?(file) do
      refute File.read!(file) =~ token, "token leaked into #{file}"
    end

    context
  end

  step "the MC's log level is {string}", %{args: [level]} = context do
    prev = Logger.level()
    Logger.configure(level: String.to_existing_atom(level))
    ExUnit.Callbacks.on_exit(fn -> Logger.configure(level: prev) end)
    context
  end

  step "it still prints its client URL", context do
    printed_url!(context)
    context
  end

  # The printed URL's port and token, which must be the MC's own.
  defp printed_url!(context) do
    assert [_, port, token] =
             Regex.run(~r{ws://127\.0\.0\.1:(\d+)/ws\?protocol=3&token=(\S+)$}, context.printed),
           "printed #{inspect(context.printed)}"

    assert String.to_integer(port) == context.mc.port
    assert token == File.read!(Path.join(context.mc.home, "access-token"))
    {String.to_integer(port), token}
  end

  # --- secrets permissions and write errors -----------------------------------------------

  # The asset signing key (`HalC2.Attachments`), as a write cut short leaves it.
  step "the saved signing key file is empty", context do
    path = Path.join([Paths.data_dir(), "secrets", "asset-signing-key"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "")
    :persistent_term.erase({HalC2.Attachments, :secret})
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase({HalC2.Attachments, :secret}) end)
    Map.put(context, :signing_key, path)
  end

  step "it saves a fresh random key and starts successfully", context do
    assert {:ok, %{"relativeUrl" => "/api/attachments/upload/" <> _}} =
             HalC2.Attachments.create_upload_url(%{
               "name" => "shot.png",
               "mimeType" => "image/png",
               "sizeBytes" => 100
             })

    assert byte_size(File.read!(context.signing_key)) == 32
    assert Bitwise.band(File.stat!(context.signing_key).mode, 0o777) == 0o600
    assert {200, _, _} = Mc.request(context.mc, :get, "/.well-known/hal-c2/environment")
    context
  end

  step "the MC creates a secret it keeps on disk", context do
    :ok = HalC2.Secrets.put("owner-only-secret", "sensitive-payload")
    Map.put(context, :secret_name, "owner-only-secret")
  end

  step "the secrets directory and the secret's file are not readable by other users", context do
    dir = Path.join(Paths.data_dir(), "secrets")
    file = Path.join(dir, context.secret_name <> ".bin")

    assert {:ok, %File.Stat{mode: dir_mode}} = File.stat(dir)
    assert Bitwise.band(dir_mode, 0o777) == 0o700

    assert {:ok, %File.Stat{mode: file_mode}} = File.stat(file)
    assert Bitwise.band(file_mode, 0o777) == 0o600
    context
  end

  step "the MC cannot write its secrets directory", context do
    dir = Path.join(Paths.data_dir(), "secrets")
    File.rm_rf!(dir)
    File.mkdir_p!(Path.dirname(dir))
    # A regular file where the secrets directory belongs stops mkdir_p! even as root.
    File.write!(dir, "not a directory")
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(dir) end)
    context
  end

  step "it needs to create a secret", context do
    result =
      try do
        HalC2.Secrets.put("blocked-secret", "cannot-be-stored")
      rescue
        error in File.Error -> {:error, error}
      end

    Map.put(context, :secret_write, result)
  end

  step "the step that needed it fails with the reason", context do
    assert {:error, %File.Error{reason: reason}} = context.secret_write
    assert reason in [:eexist, :enotdir, :eacces]
    context
  end

  step "the MC does not carry on as if the secret existed", context do
    assert HalC2.Secrets.get("blocked-secret") == nil
    context
  end

  # --- stale runtime record ---------------------------------------------------------------

  step "a runtime record whose process no longer exists", context do
    # A subshell exits immediately, yielding a real OS pid that is guaranteed dead.
    {pid_text, 0} = System.cmd("sh", ["-c", "echo $$"])
    dead_pid = pid_text |> String.trim() |> String.to_integer()

    stale_home = {:root, Mc.tmp_dir(context.mc, "stale-runtime")}
    state = Paths.mc_dirs(stale_home, System.get_env(), Paths.user_home()).state
    File.mkdir_p!(state)

    record = %{
      "version" => 1,
      "pid" => dead_pid,
      "port" => 49_999,
      "origin" => "http://127.0.0.1:49999",
      "startedAt" => World.iso_from_now(-60)
    }

    File.write!(Path.join(state, "server-runtime.json"), JSON.encode!(record) <> "\n")
    Map.put(context, :stale_runtime_home, stale_home)
  end

  step "a local tool looks for a running MC", context do
    Map.put(context, :found_runtime, HalC2.RuntimeRecord.running(context.stale_runtime_home))
  end

  step "it does not treat that MC as running", context do
    assert context.found_runtime == nil
    context
  end

  # --- the login shell's environment ------------------------------------------------------

  # Each scenario's MC gets a launcher's short environment and a fake login shell
  # (`HalC2.Test.Launch`); "the MC starts" (common_steps.exs) and the steps below boot
  # it from them.

  step "the MC is started by a service manager or a desktop launcher with a short PATH",
       context do
    login_path_shell(context)
  end

  step "the MC is started with a PATH that names a folder the login shell does not", context do
    kept = Mc.tmp_dir(context.mc, "kept")
    context = login_path_shell(context)
    update_launch(context, &put_in(&1.env["PATH"], "/usr/bin:/bin:" <> kept), kept: kept)
  end

  step "the MC adds the folders the user's login shell would have on its PATH", context do
    assert context.login_tools in search_path(context.booted)
    context
  end

  step "the folders from the login shell are searched as well", context do
    assert context.login_tools in search_path(context.booted)
    context
  end

  step "the folders from the login shell are on the MC's search path", context do
    assert context.login_tools in search_path(context.booted)
    context
  end

  step "provider and editor commands installed there can be started", context do
    assert {"agent\neditor\n", 0} =
             Launch.run(context.booted, "hal-c2-test-agent && hal-c2-test-editor")

    context
  end

  step "that folder is still searched", context do
    assert context.kept in search_path(context.booted)
    context
  end

  # Upstream #35617: the probe's own `env` was looked for on the PATH the profile left.
  step "the user's login shell profile replaces PATH with a custom path that omits {string}",
       %{args: [omitted]} = context do
    tools = login_tools(context)
    refute omitted in String.split(tools, ":")

    context
    |> World.capture_log()
    |> with_login_shell("""
    export PATH="#{tools}"
    export JAVA_HOME=/opt/profile-java
    """)
    |> Map.put(:login_tools, tools)
  end

  step "the MC probes the login shell for environment variables", context do
    Map.put(context, :booted, Launch.boot(context.launch))
  end

  step "the exported variables are still captured instead of failing to invoke system utilities",
       context do
    assert hd(search_path(context.booted)) == context.login_tools
    assert context.booted["JAVA_HOME"] == "/opt/profile-java"
    refute World.logged(context) =~ "could not read the environment of login shell"
    context
  end

  # The shell writes its own pid and its child's, then waits on a child forever with
  # the stop signals ignored. The MC's limit is set small for the scenario.
  step "the user's login shell startup ignores being asked to stop and never finishes",
       context do
    pids = Mc.tmp_dir(context.mc, "pids")

    context
    |> World.capture_log()
    |> with_login_shell("""
    trap '' TERM HUP INT
    sleep 1000 &
    echo $! > #{pids}/child
    echo $$ > #{pids}/shell
    wait
    """)
    |> update_launch(&%{&1 | opts: &1.opts ++ [timeout: 1_000, retry_timeout: 1_000]},
      pids: pids
    )
  end

  step "the user's login shell startup prints two megabytes of messages", context do
    tools = login_tools(context)

    context
    |> World.capture_log()
    |> with_login_shell("""
    head -c 2097152 /dev/zero | tr '\\0' x
    head -c 2097152 /dev/zero | tr '\\0' y >&2
    export PATH="#{tools}:/usr/bin:/bin"
    """)
    |> Map.put(:login_tools, tools)
  end

  step "the MC starts with a short PATH", context do
    Map.put(context, :booted, Launch.boot(context.launch))
  end

  step "the MC takes its PATH from the login shell", context do
    Map.put(context, :booted, Launch.boot(context.launch))
  end

  step "the MC gives up on the login shell after {int} seconds, and again after {int}, and starts",
       %{args: [first, second]} = context do
    assert HalC2.LoginShell.timeout() == first * 1_000
    assert HalC2.LoginShell.retry_timeout() == second * 1_000
    assert context.booted["PATH"] == context.launch.env["PATH"]
    assert World.logged(context) =~ "gave no environment within 1000 ms; asking it again"
    assert World.logged(context) =~ "could not read the environment of login shell"
    context
  end

  step "the login shell it started is not left running", context do
    for name <- ["shell", "child"] do
      pid = Path.join(context.pids, name) |> File.read!() |> String.trim()
      assert killed?(pid), "the login shell's #{name} (#{pid}) is still running"
    end

    context
  end

  # A bash whose startup sets the terminal's title to each command it is about to run,
  # the `.bashrc` snippet of upstream #32646. It runs its command with `eval`, so the
  # trap fires for the probe's commands too.
  step "the user's login shell runs a trap before each command that prints the command",
       context do
    tools = login_tools(context)
    data = Mc.tmp_dir(context.mc, "mise data")
    path = Path.join(Mc.tmp_dir(context.mc, "shell"), "login-shell")

    File.write!(path, """
    #!/usr/bin/env bash
    trap 'printf "\\033]0;%s\\007" "$BASH_COMMAND"' DEBUG
    export PATH=#{sh(tools <> ":/usr/bin:/bin")}
    export MISE_DATA_DIR=#{sh(data)}
    eval "$2"
    """)

    File.chmod!(path, 0o755)

    context
    |> update_launch(&put_in(&1.env["SHELL"], path))
    |> Map.merge(%{login_tools: tools, data_dir: data})
  end

  # Every variable the shell exports reads back whole: a stray title around the
  # environment would corrupt whichever variable it printed first. The shell `exec`s `env`
  # as the probe `exec`s `sh`: bash adds `_` (the program's path) only to a child it waits
  # on, so a plain `env` would list a name no login shell exports.
  step "the MC reads the login shell's PATH and data folder unchanged", context do
    assert context.booted["PATH"] == context.login_tools <> ":/usr/bin:/bin"
    assert context.booted["MISE_DATA_DIR"] == context.data_dir

    %{env: env} = context.launch
    exported = Path.join(Mc.tmp_dir(context.mc, "exported"), "env")

    {_, 0} =
      Launch.run(env, "#{sh(env["SHELL"])} -ilc #{sh("exec env -0 > " <> sh(exported))}")

    names =
      for entry <- String.split(File.read!(exported), <<0>>, trim: true),
          [name, _] <- [String.split(entry, "=", parts: 2)],
          do: name

    assert {:ok, read} = HalC2.LoginShell.read(env["SHELL"], env, 10_000)
    assert MapSet.subset?(MapSet.new(names), MapSet.new(Map.keys(read))), inspect(read)
    refute Enum.any?(Map.values(read), &String.contains?(&1, ["\e", "\a"]))
    context
  end

  # The shell takes a second before it prints anything, past a first wait set short for
  # the scenario; the second wait is long enough.
  step "the user's login shell takes longer than the first wait to print its PATH", context do
    tools = login_tools(context)

    context
    |> World.capture_log()
    |> with_login_shell("""
    sleep 1
    export PATH=#{sh(tools <> ":/usr/bin:/bin")}
    """)
    |> update_launch(&%{&1 | opts: &1.opts ++ [timeout: 300, retry_timeout: 15_000]},
      login_tools: tools
    )
  end

  step "it asks the login shell again, waiting up to {int} seconds",
       %{args: [seconds]} = context do
    assert HalC2.LoginShell.retry_timeout() == seconds * 1_000

    assert World.logged(context) =~
             "gave no environment within 300 ms; asking it again for up to 15000 ms"

    context
  end

  step "the folders it prints are on the MC's PATH", context do
    assert context.login_tools in search_path(context.booted)
    context
  end

  # "/opt/tools " stands for a folder under the scenario's own, space and all.
  step "a provider command is installed only in the directory {string} on PATH",
       %{args: ["/" <> folder]} = context do
    dir = Path.join(Mc.tmp_dir(context.mc, "root"), folder)
    File.mkdir_p!(dir)
    tool(dir, "hal-c2-test-provider", "echo provider")

    context
    |> update_launch(&put_in(&1.env["PATH"], dir <> ":/usr/bin:/bin"))
    |> Map.put(:tools_dir, dir)
  end

  step "the MC looks for the command on Linux", context do
    launch = update_in(context.launch, [:opts], &Keyword.put(&1, :platform, {:unix, :linux}))
    booted = Launch.boot(launch)
    found = :os.find_executable(~c"hal-c2-test-provider", to_charlist(booted["PATH"] || ""))
    Map.merge(context, %{booted: booted, found: found})
  end

  step "it finds the command in {string}", %{args: [folder]} = context do
    assert String.ends_with?(context.tools_dir, folder)
    assert context.found == to_charlist(Path.join(context.tools_dir, "hal-c2-test-provider"))
    assert {"provider\n", 0} = Launch.run(context.booted, "hal-c2-test-provider")
    context
  end

  step "the MC does not wait for the {int}-second limit", %{args: [seconds]} = context do
    assert HalC2.LoginShell.timeout() == seconds * 1_000
    refute World.logged(context) =~ "could not read the environment"
    context
  end

  # A stand-in for Nushell, which takes `-l -c` and not `-i`, running the three commands
  # of the MC's probe (`print`, `print -n`, `^"<program>"`) the way Nushell would.
  step "the user's login shell is Nushell and its configuration adds {string} to the PATH",
       %{args: ["~/" <> rest]} = context do
    nu = Path.join(Mc.tmp_dir(context.mc, "nushell"), "nu")

    File.write!(nu, """
    #!/bin/sh
    [ "$1" = -l ] && [ "$2" = -c ] || { echo "nu: unexpected flags $1 $2" >&2; exit 2; }
    export PATH="$HOME"/#{sh(rest)}":$PATH"
    command=$(printf '%s' "$3" | sed \
      -e 's/print -n "\\([^"]*\\)"/printf %s "\\1"/g' \
      -e 's/print "\\([^"]*\\)"/printf "%s\\\\n" "\\1"/g' \
      -e 's/\\^"/"/g')
    eval "$command"
    """)

    File.chmod!(nu, 0o755)
    launch = launch(context)

    context
    |> Map.put(:launch, put_in(launch.env["SHELL"], nu))
    |> Map.put(:nushell_path, Path.join(launch.env["HOME"], rest))
  end

  step "{string} with the home folder filled in is on the MC's search path",
       %{args: [_]} = context do
    assert context.nushell_path in search_path(context.booted)
    context
  end

  step "a variable the Nushell configuration does not set does not stop the others being read",
       context do
    refute Map.has_key?(context.booted, "SSL_CERT_FILE")
    assert context.nushell_path in search_path(context.booted)
    context
  end

  # A mise wrapper finds itself again on the PATH unless mise's record says what mise
  # added, and gives up as one that timed out would.
  step "the user's {string} and {string} are wrappers that run the real tool through mise",
       %{args: names} = context do
    dir = Mc.tmp_dir(context.mc, "wrappers")

    for name <- names do
      tool(dir, name, """
      [ -n "$__MISE_DIFF" ] || { echo "#{name}: mise found this wrapper again" >&2; exit 124; }
      echo "#{name} 1.0"
      """)
    end

    Map.merge(context, %{wrappers: dir, wrapped: names})
  end

  step "the user's login shell activates mise", context do
    with_login_shell(context, """
    export PATH="#{context.wrappers}:/usr/bin:/bin"
    export MISE_SHELL=sh
    export __MISE_DIFF=eAFrYmBgYGBkZgCCzLzizLz0vMSi1BIGBgYGBgYGAA
    export __MISE_SESSION=eAFrYmBgYGBgZgCC
    """)
  end

  step "it also takes mise's record of the folders mise added", context do
    assert context.booted["__MISE_DIFF"] == "eAFrYmBgYGBkZgCCzLzizLz0vMSi1BIGBgYGBgYGAA"
    assert context.booted["__MISE_SESSION"] == "eAFrYmBgYGBgZgCC"
    assert context.booted["MISE_SHELL"] == "sh"
    context
  end

  step "Claude and Codex answer their status checks instead of timing out", context do
    for name <- context.wrapped do
      assert {"#{name} 1.0\n", 0} == Launch.run(context.booted, "#{name} --version")
    end

    context
  end

  step "the MC is started by a desktop launcher without {string}", %{args: [name]} = context do
    context = update_launch(context, &update_in(&1.env, fn env -> Map.delete(env, name) end))
    Map.put(context, :variable, name)
  end

  step "the user's login shell exports {string}", %{args: [name]} = context do
    with_login_shell(context, "export #{name}=/login-shell/#{name}")
  end

  step "the MC starts a provider's update command", context do
    Map.put(context, :booted, Launch.boot(context.launch))
  end

  step "the command sees {string} as the login shell sets it", %{args: [name]} = context do
    assert {"/login-shell/" <> ^name, 0} = Launch.run(context.booted, ~s(printf %s "$#{name}"))
    context
  end

  step "a {string} the MC was started with is kept", %{args: [name]} = context do
    launch = put_in(context.launch, [:env, name], "/launcher/#{name}")
    booted = Launch.boot(launch)
    assert {"/launcher/" <> ^name, 0} = Launch.run(booted, ~s(printf %s "$#{name}"))
    context
  end

  step "the user's login shell fails or does not answer when the MC asks for its PATH",
       context do
    context |> World.capture_log() |> with_login_shell("exit 1")
  end

  step "the MC starts with the PATH it was given", context do
    assert context.booted["PATH"] == context.launch.env["PATH"]
    context
  end

  step "the failure is written to the log", context do
    assert World.logged(context) =~
             "could not read the environment of login shell #{context.launch.env["SHELL"]}: " <>
               "it exited with status 1"

    context
  end

  # The MC never hands its login shell a terminal: the shell runs in a session of its
  # own with standard input at end of input, whatever holds the MC's terminal. The
  # shell below notes what it got instead of waiting on it.
  step "the MC was started from a terminal another program is in the foreground of", context do
    Map.put(context, :answers, Mc.tmp_dir(context.mc, "answers"))
  end

  step "the user's shell reads its PATH only when it runs interactively", context do
    tools = login_tools(context)
    answers = context.answers

    context
    |> with_login_shell("""
    case "$1" in -*i*) export PATH="#{tools}:/usr/bin:/bin" ;; esac
    if read -r answer; then echo answered > #{answers}/input; else echo end > #{answers}/input; fi
    if (: </dev/tty) 2>/dev/null; then echo tty > #{answers}/tty; else echo none > #{answers}/tty; fi
    """)
    |> Map.put(:login_tools, tools)
  end

  step "the MC starts with the PATH from the user's interactive login shell", context do
    assert context.login_tools in search_path(context.booted)
    context
  end

  step "the shell's question for input or the terminal is answered as end of input", context do
    assert File.read!(Path.join(context.answers, "input")) == "end\n"
    assert File.read!(Path.join(context.answers, "tty")) == "none\n"
    context
  end

  step "the MC is started without an SSH agent socket", context do
    update_launch(context, &update_in(&1.env, fn env -> Map.delete(env, "SSH_AUTH_SOCK") end))
  end

  step "the user's login shell has one", context do
    socket = Path.join(Mc.tmp_dir(context.mc, "ssh"), "agent.sock")

    context
    |> with_login_shell("export SSH_AUTH_SOCK=#{socket}")
    |> Map.put(:agent_socket, socket)
  end

  step "SSH connections the MC makes use that agent", context do
    assert {context.agent_socket, 0} == Launch.run(context.booted, ~s(printf %s "$SSH_AUTH_SOCK"))
    context
  end

  step "an agent socket the MC was given is kept", context do
    booted = Launch.boot(put_in(context.launch, [:env, "SSH_AUTH_SOCK"], "/launcher/agent.sock"))
    assert booted["SSH_AUTH_SOCK"] == "/launcher/agent.sock"
    context
  end

  # A socket path has room for about 100 bytes, so the runtime folder is a short one.
  step "the MC runs on Linux without a session bus address", context do
    runtime = Path.join(System.tmp_dir!(), "hc2-run-#{System.unique_integer([:positive])}")
    File.mkdir_p!(runtime)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(runtime) end)

    context
    |> update_launch(fn launch ->
      env = launch.env |> Map.delete("DBUS_SESSION_BUS_ADDRESS")
      %{launch | env: Map.put(env, "XDG_RUNTIME_DIR", runtime)}
    end)
    |> update_launch(&%{&1 | opts: Keyword.put(&1.opts, :platform, {:unix, :linux})},
      runtime: runtime
    )
  end

  step "the user's runtime folder holds a session bus", context do
    bus = Path.join(context.runtime, "bus")
    {:ok, socket} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, String.to_charlist(bus)}])
    ExUnit.Callbacks.on_exit(fn -> :gen_tcp.close(socket) end)
    Map.put(context, :bus, bus)
  end

  step "the MC uses that session bus", context do
    assert context.booted["DBUS_SESSION_BUS_ADDRESS"] == "unix:path=" <> context.bus
    context
  end

  step "the MC is started by a service manager that sets no HOME", context do
    update_launch(context, &update_in(&1.env, fn env -> Map.delete(env, "HOME") end))
  end

  step "the MC uses the home folder of the account it runs as", context do
    assert context.booted["HOME"] == System.user_home!()
    context
  end

  step "a HOME it was given is kept", context do
    booted = Launch.boot(put_in(context.launch, [:env, "HOME"], context.mc.home))
    assert booted["HOME"] == context.mc.home
    context
  end

  # --- Windows -----------------------------------------------------------------------------

  # Windows is `config :hal_c2, :os_type` and a `;`-separated PATH whose first folder
  # holds a fake `pwsh.exe`: a script that prints the user's saved settings framed as
  # the MC's PowerShell probe frames them, so the framing and the merge are what run.

  step "the MC runs on Windows with an environment that predates the user's latest settings",
       context do
    context
    |> World.capture_log()
    |> windows_launch("C:\\Windows\\system32")
    |> windows_settings(%{
      "Path" => "C:\\Windows\\system32;C:\\Program Files\\Git\\cmd",
      "JAVA_HOME" => "C:\\Program Files\\Java\\jdk-21",
      "ProgramFiles(x86)" => "C:\\Program Files (x86)"
    })
  end

  step "the MC uses the user's current PATH and variables", context do
    bin = context.windows_bin

    assert [^bin, "C:\\Windows\\system32", "C:\\Program Files\\Git\\cmd" | usual] =
             String.split(context.booted["Path"], ";")

    assert usual == usual_folders()
    assert context.booted["JAVA_HOME"] == "C:\\Program Files\\Java\\jdk-21"
    assert context.booted["ProgramFiles(x86)"] == "C:\\Program Files (x86)"
    refute Map.has_key?(context.booted, "PATH")
    context
  end

  step "a failure to read them is written to the log without stopping the MC", context do
    pwsh = Path.join(context.windows_bin, "pwsh.exe")
    File.write!(pwsh, "#!/bin/sh\nexit 1\n")
    booted = Launch.boot(context.launch)

    assert World.logged(context) =~
             "could not read the user's environment settings with #{pwsh}: " <>
               "it exited with status 1"

    assert String.split(booted["Path"], ";") ==
             [context.windows_bin, "C:\\Windows\\system32" | usual_folders()]

    refute Map.has_key?(booted, "JAVA_HOME")
    context
  end

  step "the MC runs on Windows and the user's PATH does not name where npm, Node, Volta, pnpm, bun or scoop put commands",
       context do
    context
    |> windows_launch("C:\\Windows\\system32")
    |> windows_settings(%{"Path" => "\"c:\\windows\\System32\\\";C:/Users/ada/.bun/bin/"})
  end

  step "those usual folders under the user's profile are searched as well", context do
    path = String.split(context.booted["Path"], ";")
    for folder <- usual_folders() -- ["C:\\Users\\ada\\.bun\\bin"], do: assert(folder in path)
    assert "C:/Users/ada/.bun/bin/" in path
    context
  end

  step "a folder that is already on the PATH is not listed twice", context do
    assert String.split(context.booted["Path"], ";") ==
             [context.windows_bin, "C:\\Windows\\system32", "C:/Users/ada/.bun/bin/"] ++
               (usual_folders() -- ["C:\\Users\\ada\\.bun\\bin"])

    context
  end

  # Upstream #27938. The fake PowerShell ignores being asked to stop and holds its output
  # open, and `taskkill` does nothing, as for a process stuck in the kernel.
  step "the PowerShell that reads the user's environment on Windows is stuck and cannot be stopped",
       context do
    pids = Mc.tmp_dir(context.mc, "windows-pids")
    context = context |> World.capture_log() |> windows_launch("C:\\Windows\\system32")
    tool(context.windows_bin, "taskkill.exe", "exit 0")

    tool(context.windows_bin, "pwsh.exe", """
    trap '' TERM INT HUP
    echo $$ > #{pids}/shell
    sleep 600 &
    wait
    """)

    # The port's program leads a process group of its own: the group goes with it.
    ExUnit.Callbacks.on_exit(fn ->
      case File.read(Path.join(pids, "shell")) do
        {:ok, pid} ->
          System.cmd("kill", ["-KILL", "-" <> String.trim(pid)], stderr_to_stdout: true)

        _ ->
          :ok
      end
    end)

    update_launch(context, &%{&1 | opts: [timeout: 1_000]})
  end

  step "the MC or the desktop starts", context do
    {micros, booted} = :timer.tc(fn -> Launch.boot(context.launch) end)
    Map.merge(context, %{booted: booted, boot_ms: div(micros, 1_000)})
  end

  step "it gives up on the shell after its time limit and starts with the environment it has",
       context do
    assert context.boot_ms < 2_000, "startup took #{context.boot_ms} ms"
    assert World.logged(context) =~ "gave no environment within 1000 ms"

    assert String.split(context.booted["Path"], ";") ==
             [context.windows_bin, "C:\\Windows\\system32" | usual_folders()]

    context
  end

  # --- a leading tilde ---------------------------------------------------------------------

  step "a folder setting or flag is written as {string}", %{args: [written]} = context do
    Map.put(context, :written, written)
  end

  # `HAL_C2_HOME` and `HAL_C2_MC_HOME` (config/runtime.exs), for a user whose home is
  # "/home/someone-else" so the test's own home plays no part.
  step "the MC reads it", context do
    if context[:written] do
      home = "/home/someone-else"

      read =
        for spec <- [{:root, context.written}, {:mc, context.written}],
            do: Paths.mc_dirs(spec, %{}, home, :unix).data

      Map.merge(context, %{read: read, reading_home: home})
    else
      # The pull request scenarios share this wording for a read several clients wait on.
      HalC2.Steps.SourceControl.PullRequestReads.read_for_all(context)
    end
  end

  step "the folder is the user's home folder followed by {string}", %{args: [rest]} = context do
    root = Path.join(context.reading_home, rest)

    assert context.read == [
             Path.join([root, "data", "elixir"]),
             Path.join([root, "data"])
           ]

    context
  end

  step "{string} is not expanded to another user's home", %{args: [written]} = context do
    assert Paths.expand_home(written, context.reading_home) == written
    assert Paths.expand_home(written <> "/work", context.reading_home) == written <> "/work"
    context
  end

  # --- secrets reused ------------------------------------------------------------------------

  step "the MC already stored a secret", context do
    stored = HalC2.Secrets.get_or_create("reused-secret", fn -> "first" end)
    Map.put(context, :stored_secret, stored)
  end

  # Every caller brings a secret of its own; only one is ever stored.
  step "the MC needs that secret again, or two parts of it need it at once", context do
    again = HalC2.Secrets.get_or_create("reused-secret", fn -> "again" end)

    racers =
      1..16
      |> Enum.map(fn n ->
        Task.async(fn -> HalC2.Secrets.get_or_create("raced-secret", fn -> "racer-#{n}" end) end)
      end)
      |> Task.await_many(10_000)

    Map.merge(context, %{again: again, racers: racers})
  end

  step "every one of them gets the same stored secret", context do
    assert context.stored_secret == "first"
    assert context.again == "first"
    assert [raced] = Enum.uniq(context.racers)
    assert HalC2.Secrets.get("raced-secret") == raced
    context
  end

  # --- the service in the runtime record -----------------------------------------------------

  # The release's wrapper says so in the MC's environment; boot claims it
  # (`HalC2.Service.claim_launch/0`) and the record is written after.
  step "the MC runs under the background service", context do
    World.put_os_env("HAL_C2_SERVICE", "1")
    World.put_os_env("HAL_C2_WAIT_FOR_HOME", nil)
    claim_launch()
    rewrite_record()
    context
  end

  step "a local tool reads its runtime record", context do
    Map.put(context, :read_record, read_record())
  end

  step "the record says the service manages it", context do
    assert context.read_record["serviceManaged"] == true
    context
  end

  step "an MC started by hand is not marked as service-managed", context do
    claim_launch()
    rewrite_record()
    refute Map.has_key?(read_record(), "serviceManaged")
    context
  end

  # A terminal's shell inherits the MC's environment.
  step "the user starts another MC from one of its terminals", context do
    Map.put(context, :terminal_env, System.get_env())
  end

  step "the new MC starts as one started by hand", context do
    refute Map.has_key?(context.terminal_env, "HAL_C2_SERVICE")
    refute Map.has_key?(context.terminal_env, "HAL_C2_WAIT_FOR_HOME")
    context
  end

  # A service's MC waits for a home in use; one started by hand starts on a free home
  # at once and is told when its home is in use.
  step "it is not refused for the service's launch details", context do
    refute launch_waits?(context.terminal_env)
    path = HalC2.HomeLock.path(Mc.tmp_dir(context.mc, "terminal-home"))
    assert HalC2.HomeLock.with_lock(path, fn -> :started end) == :started
    context
  end

  # --- a record naming the MC itself, or another live MC ------------------------------------

  # Written over the running MC's own, which it then leaves alone as another's when it
  # stops (`HalC2.RuntimeRecord.terminate/2`): what an MC killed mid-run leaves.
  step "the MC stopped uncleanly and left its runtime record", context do
    left = %{
      "version" => 1,
      "pid" => String.to_integer(System.pid()),
      "port" => 49_998,
      "origin" => "http://127.0.0.1:49998",
      "startedAt" => World.iso_from_now(-60)
    }

    File.write!(HalC2.RuntimeRecord.path(), JSON.encode!(left) <> "\n")
    Map.put(context, :left_record, left)
  end

  step "the MC starts again under the same process id", context do
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  step "it checks for a running MC", context do
    Map.put(context, :read_record, read_record())
  end

  step "it starts and replaces the record", context do
    assert context.read_record["pid"] == context.left_record["pid"]
    assert context.read_record["port"] == context.mc.port
    assert context.read_record["startedAt"] != context.left_record["startedAt"]
    context
  end

  step "a record naming another live process still stops the start", context do
    {path, holder} = recorded_live_mc(context)
    assert HalC2.HomeLock.acquire(path: path) == {:error, :held}
    kill_holder(holder)
    context
  end

  step "the home records an MC that is still alive", context do
    {path, holder} = recorded_live_mc(context)
    Map.merge(context, %{lock: path, holder: holder})
  end

  step "another MC is launched on that home", context do
    before = File.ls!(Path.dirname(context.lock))
    claimed = HalC2.HomeLock.acquire(path: context.lock)
    Map.merge(context, %{claimed: claimed, before_launch: before})
  end

  step "it is refused before it creates directories or opens state", context do
    assert context.claimed == {:error, :held}
    assert File.ls!(Path.dirname(context.lock)) == context.before_launch
    refute File.exists?(Path.join(Path.dirname(context.lock), "hal-c2.sqlite"))
    kill_holder(context.holder)
    context
  end

  step "an MC already serves the selected home", context do
    home = Mc.tmp_dir(context.mc, "served-home")
    {lock, holder} = recorded_live_mc(context, {:mc, home})
    # An MC that has recorded itself has made its store.
    assert HalC2.Auth.pairing_links(Path.join(Path.dirname(lock), "hal-c2.sqlite")) == []
    Map.merge(context, %{served_home: home, lock: lock, holder: holder})
  end

  # This checkout stands in for the worktree: the second MC starts from its Mix project
  # on the same home, as `mise run mc --home` does.
  step "the user tries to start another from a linked worktree", context do
    Map.put(context, :second_boot, HalC2.Test.OwnVm.boot(context.served_home))
  end

  # Run from anywhere, the command pairs with the MC the home's record names.
  step "the refusal gives the pairing command for the running MC's home", context do
    {output, status} = context.second_boot
    assert status == 73, output
    assert [_, line] = Regex.run(~r/run `([^`]+)`/, output), output
    assert ["cd", dir, "&&", "mix", "hal_c2.pair" | args] = OptionParser.split(line)
    assert dir == project_dir()
    assert args == ["--home-dir", context.served_home]

    lines =
      with_app_env([home: Application.get_env(:hal_c2, :home)], fn ->
        Mc.run_task(Mix.Tasks.HalC2.Pair, args)
      end)

    assert [link] = lines
    assert link =~ ~r{^http://127\.0\.0\.1:49997/pair#token=\S+$}
    kill_holder(context.holder)
    context
  end

  # --- an unreadable record ----------------------------------------------------------------

  step "a runtime record that is damaged", context do
    home = {:root, Mc.tmp_dir(context.mc, "damaged-runtime")}
    state = Paths.mc_dirs(home, System.get_env(), Paths.user_home()).state
    File.mkdir_p!(state)
    File.write!(Path.join(state, "server-runtime.json"), ~s({"version":1,"pid":))
    Map.put(context, :damaged_home, home)
  end

  step "a local tool reads it", context do
    result =
      try do
        {:found, HalC2.RuntimeRecord.running(context.damaged_home)}
      rescue
        error in HalC2.RuntimeRecord.Unreadable -> {:unreadable, Exception.message(error)}
      end

    Map.put(context, :record_read, result)
  end

  step "the tool is told the record is unreadable", context do
    assert {:unreadable, message} = context.record_read
    assert message =~ "server-runtime.json"
    assert message =~ "cannot be read"
    context
  end

  step "it is not told that no MC is running", context do
    refute context.record_read == {:found, nil}
    context
  end

  # --- desktop bootstrap edge cases -------------------------------------------------------

  step "nothing writes a bootstrap line to the MC's standard input", context do
    World.put_os_env("HAL_C2_BOOTSTRAP_STDIN", nil)
    Map.put(context, :pre_bootstrap_home, Application.get_env(:hal_c2, :home))
  end

  step "it starts from its own configuration without waiting on the desktop app", context do
    # Unset bootstrap flag returns immediately without reading stdin.
    assert :ok = HalC2.Desktop.configure()

    # Even with bootstrap mode enabled, an empty/closed stdin returns immediately without altering config.
    World.put_os_env("HAL_C2_BOOTSTRAP_STDIN", "1")
    {:ok, eof_stdin} = StringIO.open("")

    assert :ok =
             Task.async(fn ->
               Process.group_leader(self(), eof_stdin)
               HalC2.Desktop.configure()
             end)
             |> Task.await(2_000)

    assert Application.get_env(:hal_c2, :home) == context.pre_bootstrap_home

    assert {200, _, %{"environmentId" => _}} =
             Mc.request(context.mc, :get, "/.well-known/hal-c2/environment")

    context
  end

  step "it writes a line that is not a valid bootstrap", context do
    {:ok, stdin} = StringIO.open("{not valid json\n")

    error =
      Task.async(fn ->
        Process.group_leader(self(), stdin)

        try do
          HalC2.Desktop.configure()
          :ok
        rescue
          e -> {:raised, e}
        end
      end)
      |> Task.await(2_000)

    Map.put(context, :bootstrap_error, error)
  end

  step "the MC stops saying the bootstrap could not be decoded", context do
    assert {:raised, %JSON.DecodeError{}} = context.bootstrap_error
    context
  end

  # --- importing an earlier install's history ---------------------------------------------

  step "a consistent snapshot of a TypeScript server's database", context do
    source = Path.join(Mc.tmp_dir(context.mc, "ts"), "state.sqlite")

    events = [
      {"project", "project-1", "project.created",
       %{"projectId" => "project-1", "title" => "api"}},
      {"thread", "thread-1", "thread.created",
       %{"id" => "thread-1", "title" => "Fix login", "projectId" => "project-1"}},
      {"thread", "thread-2", "thread.created",
       %{"id" => "thread-2", "title" => "Add search", "projectId" => "project-1"}},
      {"thread", "thread-2", "thread.visited",
       %{"id" => "thread-2", "title" => "Add search v2", "projectId" => "project-1"}}
    ]

    write_ts_log(source, events)
    Map.merge(context, %{ts_source: source, ts_events: events})
  end

  step "an operator imports it into the MC's home", context do
    # The import runs offline, against a stopped MC's store.
    Mc.stop(context.mc)

    lines = World.mix_output(Mix.Tasks.HalC2.Import, :run, [[context.ts_source]])

    Map.merge(context, %{
      import_output: Enum.join(lines, "\n"),
      mc: Mc.start(context.mc.home)
    })
  end

  step "every thread stream is copied into the MC's store", context do
    store = HalC2.Store.home_path()

    for {stream, title} <- [{"thread-1", "Fix login"}, {"thread-2", "Add search v2"}] do
      state = HalC2.StreamState.load(store, stream)
      assert %{^stream => %{"title" => ^title}} = HalC2.StreamState.get(state, "thread")
    end

    context
  end

  step "the import reports how many streams and events it moved", context do
    assert context.import_output =~ "Imported 3 streams"
    assert context.import_output =~ ~r/events:\s+4 -> \d+/
    context
  end

  step "an operator runs the import with no source", context do
    error = assert_raise Mix.Error, fn -> Mix.Tasks.HalC2.Import.run([]) end
    Map.put(context, :refusal, error.message)
  end

  step "it refuses with the expected usage", context do
    assert context.refusal == "usage: mix hal_c2.import PATH/TO/state.sqlite"
    context
  end

  # --- cluster boot -----------------------------------------------------------------------

  step "the release starts", context do
    home = Mc.tmp_dir(context.mc, "release")
    context |> Map.put(:release_home, home) |> Map.put(:release_env, release_env(home))
  end

  step "it boots with TLS distribution whose options are in the MC's data directory",
       context do
    # The MC names itself and writes the options when it starts (`HalC2.Cluster`).
    optfile = Path.join([context.release_home, "data", "cluster", "ssl_dist.conf"])
    env = context.release_env
    assert env["RELEASE_DISTRIBUTION"] == "none"
    assert env["RELEASE_COOKIE"] == "hal_c2"
    assert env["ELIXIR_ERL_OPTIONS"] =~ "-proto_dist inet_tls -ssl_dist_optfile #{optfile}"
    context
  end

  step "asking the release for named distribution leaves the cluster flags out", context do
    env = release_env(context.release_home, "sname")
    assert env["RELEASE_DISTRIBUTION"] == "sname"
    refute env["ELIXIR_ERL_OPTIONS"] =~ "-proto_dist"
    context
  end

  # --- helpers ----------------------------------------------------------------------------

  # --- launch helpers ------------------------------------------------------------------------

  # The launcher's environment so far: a short PATH, a scratch HOME, and a login shell
  # that changes nothing until a step gives it a startup.
  defp launch(context) do
    context[:launch] ||
      %{
        env: %{
          "PATH" => "/usr/bin:/bin",
          "HOME" => Mc.tmp_dir(context.mc, "home"),
          "SHELL" => login_shell(context, ":")
        },
        opts: []
      }
  end

  defp update_launch(context, fun, extra \\ []) do
    context |> Map.put(:launch, fun.(launch(context))) |> Map.merge(Map.new(extra))
  end

  defp with_login_shell(context, startup) do
    shell = login_shell(context, startup)
    update_launch(context, &put_in(&1.env["SHELL"], shell))
  end

  # A login shell whose startup is `startup`, then runs the command it is given with
  # `-ilc`, as sh, bash and zsh do.
  defp login_shell(context, startup) do
    path = Path.join(Mc.tmp_dir(context.mc, "shell"), "login-shell")
    File.write!(path, "#!/bin/sh\n" <> startup <> "\nexec /bin/sh -c \"$2\"\n")
    File.chmod!(path, 0o755)
    path
  end

  # A folder only the login shell's PATH names, with an agent and an editor in it.
  defp login_tools(context) do
    dir = Mc.tmp_dir(context.mc, "login-tools")
    tool(dir, "hal-c2-test-agent", "echo agent")
    tool(dir, "hal-c2-test-editor", "echo editor")
    dir
  end

  defp login_path_shell(context) do
    tools = login_tools(context)

    context
    |> with_login_shell(~s(export PATH="#{tools}:/usr/bin:/bin"))
    |> Map.put(:login_tools, tools)
  end

  defp tool(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
  end

  defp search_path(env), do: String.split(env["PATH"] || "", ":")

  # A Windows launch: `Path` is the folder of the fake programs, then `rest`.
  defp windows_launch(context, rest) do
    World.put_app_env(:os_type, {:win32, :nt})
    bin = Mc.tmp_dir(context.mc, "windows-bin")

    env = %{
      "Path" => "#{bin};#{rest}",
      "SystemRoot" => "C:\\Windows",
      "USERPROFILE" => "C:\\Users\\ada",
      "APPDATA" => "C:\\Users\\ada\\AppData\\Roaming",
      "LOCALAPPDATA" => "C:\\Users\\ada\\AppData\\Local"
    }

    Map.merge(context, %{launch: %{env: env, opts: []}, windows_bin: bin})
  end

  # A `pwsh.exe` that prints `settings` as the MC's probe frames them.
  defp windows_settings(context, settings) do
    output = Path.join(context.windows_bin, "settings")

    File.write!(
      output,
      "__HAL_C2_LOGIN_ENV_START__\n" <>
        Enum.map_join(settings, fn {name, value} -> "#{name}=#{value}\0" end) <>
        "__HAL_C2_LOGIN_ENV_END__"
    )

    tool(context.windows_bin, "pwsh.exe", "exec cat '#{output}'")
    context
  end

  defp usual_folders do
    [
      "C:\\Users\\ada\\AppData\\Roaming\\npm",
      "C:\\Users\\ada\\AppData\\Local\\Programs\\nodejs",
      "C:\\Users\\ada\\AppData\\Local\\Volta\\bin",
      "C:\\Users\\ada\\AppData\\Local\\pnpm",
      "C:\\Users\\ada\\.local\\bin",
      "C:\\Users\\ada\\.bun\\bin",
      "C:\\Users\\ada\\scoop\\shims"
    ]
  end

  # Gone, a zombie, or with SIGKILL pending: it runs nothing more.
  defp killed?(pid) do
    case File.read("/proc/#{pid}/status") do
      {:error, _} ->
        true

      {:ok, status} ->
        fields =
          for line <- String.split(status, "\n"),
              [name, value] <- [String.split(line, ":", parts: 2)],
              into: %{},
              do: {name, String.trim(value)}

        String.starts_with?(fields["State"] || "", ["Z", "X"]) or
          Enum.any?(["SigPnd", "ShdPnd"], fn name ->
            Bitwise.band(String.to_integer(fields[name] || "0", 16), 0x100) != 0
          end)
    end
  end

  defp claim_launch do
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase({HalC2.Service, :launch}) end)
    HalC2.Service.claim_launch()
  end

  defp launch_waits?(env), do: "1" in [env["HAL_C2_SERVICE"], env["HAL_C2_WAIT_FOR_HOME"]]

  defp rewrite_record do
    ExUnit.Callbacks.stop_supervised!(HalC2.RuntimeRecord)
    ExUnit.Callbacks.start_supervised!(HalC2.RuntimeRecord)
  end

  defp read_record, do: HalC2.RuntimeRecord.path() |> File.read!() |> JSON.decode!()

  # Another home whose MC is an OS process of its own holding the lock (`hold_lock/1`)
  # and named by the home's runtime record.
  defp recorded_live_mc(context, home \\ nil) do
    home = home || {:root, Mc.tmp_dir(context.mc, "recorded-home")}
    dirs = Paths.mc_dirs(home, %{}, Paths.user_home())
    File.mkdir_p!(dirs.data)
    File.mkdir_p!(dirs.state)
    path = HalC2.HomeLock.path(dirs.data)
    holder = hold_lock(path)
    {:os_pid, pid} = Port.info(holder, :os_pid)

    record = %{
      "version" => 1,
      "pid" => pid,
      "port" => 49_997,
      "origin" => "http://127.0.0.1:49997",
      "startedAt" => World.iso_from_now(-60)
    }

    File.write!(Path.join(dirs.state, "server-runtime.json"), JSON.encode!(record) <> "\n")
    assert HalC2.RuntimeRecord.running(home)["pid"] == pid
    {path, holder}
  end

  defp project_dir, do: Path.dirname(Mix.Project.project_file())

  # The `:hal_c2` config an MC boots with in `env`, from the current process environment.
  defp boot_config(env) do
    config = Path.join(project_dir(), "config")
    base = Config.Reader.read!(Path.join(config, "config.exs"), env: env, target: :host)
    runtime = Config.Reader.read!(Path.join(config, "runtime.exs"), env: env, target: :host)
    Config.Reader.merge(base, runtime)[:hal_c2]
  end

  # Every variable that names the MC's home, now and from before the rename.
  @home_env ~w(HAL_C2_MC_HOME HAL_C2_HOME T3_HOME T3CODE_HOME XDG_DATA_HOME)

  defp clear_home_env, do: for(name <- @home_env, do: World.put_os_env(name, nil))

  defp fake_release(context, version),
    do: SingleFile.release(Mc.tmp_dir(context.mc, "rel"), version, starts_log(context))

  defp starts_log(context), do: Path.join(context.mc.home, "starts.log")
  defp starts(context), do: context |> starts_log() |> SingleFile.runs()

  # The single-file MC of `version`, and the MC home it runs in (HAL_C2_MC_HOME).
  defp single_file(context, version) do
    home = context[:single_home] || Mc.tmp_dir(context.mc, "mc-home")
    log = starts_log(context)

    %{
      single: SingleFile.build(Mc.tmp_dir(context.mc, "single"), version, log),
      single_home: home,
      release_root: SingleFile.root(home),
      starts: log
    }
  end

  defp run_single(context, single, args) do
    {out, status} = SingleFile.run(single, context.single_home, args)
    assert status == 0, out
    context
  end

  # What rel/env.sh.eex exports, sourced the way the release script does, with
  # `mc_home` as the MC's root (HAL_C2_MC_HOME).
  defp release_env(mc_home, distribution \\ nil) do
    script = Path.join(project_dir(), "rel/env.sh.eex")

    {out, 0} =
      System.cmd(
        "sh",
        [
          "-c",
          ~s(. "$0"; printf '%s\\n' "$RELEASE_DISTRIBUTION" "${ELIXIR_ERL_OPTIONS:-}" "${RELEASE_COOKIE:-}"),
          script
        ],
        env:
          [
            {"HAL_C2_MC_HOME", mc_home},
            {"RELEASE_ROOT", Path.join(project_dir(), "rel/overlays")},
            {"RELEASE_DISTRIBUTION", distribution},
            {"ELIXIR_ERL_OPTIONS", nil},
            {"RELEASE_COOKIE", nil}
          ] ++ for(name <- @home_env -- ["HAL_C2_MC_HOME"], do: {name, nil})
      )

    [dist, opts, cookie] = String.split(out, "\n") |> Enum.take(3)
    %{"RELEASE_DISTRIBUTION" => dist, "ELIXIR_ERL_OPTIONS" => opts, "RELEASE_COOKIE" => cookie}
  end

  # `{ip, port}` of the listener `HalC2.Web` would start under `boot`.
  defp listener(boot) do
    %{start: {Bandit, :start_link, [opts]}} =
      with_app_env(
        [port: boot[:port], port_configured: boot[:port_configured], host: boot[:host]],
        fn -> HalC2.Web.child_spec([]) end
      )

    {opts[:ip], opts[:port]}
  end

  # Runs `fun` with `:hal_c2` env keys set (nil unsets), then puts them back.
  defp with_app_env(pairs, fun) do
    previous = for {key, _} <- pairs, do: {key, Application.fetch_env(:hal_c2, key)}

    for {key, value} <- pairs,
        do:
          if(value == nil,
            do: Application.delete_env(:hal_c2, key),
            else: Application.put_env(:hal_c2, key, value)
          )

    try do
      fun.()
    after
      for {key, old} <- previous do
        case old do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end
  end

  # An up, non-loopback IPv4 address of this machine.
  defp lan_address do
    {:ok, interfaces} = :inet.getifaddrs()

    Enum.find_value(interfaces, fn {_name, opts} ->
      flags = opts[:flags] || []

      if :up in flags and :loopback not in flags,
        do:
          Enum.find_value(opts, fn
            {:addr, {_, _, _, _} = ip} -> ip
            _ -> nil
          end)
    end)
  end

  defp lan_request(context, method, path, form \\ nil) do
    {:ok, _} = Application.ensure_all_started(:inets)
    url = ~c"http://#{context.lan_host}:#{context.mc.port}#{path}"

    request =
      if form,
        do: {url, [], ~c"application/x-www-form-urlencoded", form},
        else: {url, []}

    case :httpc.request(method, request, [], body_format: :binary) do
      {:ok, {{_, status, _}, headers, body}} -> {:ok, {{status, body}, headers}}
      other -> other
    end
  end

  # Starts the MC as the desktop app does: `bootstrap` (and the port, host and token)
  # on standard input, then the MC on the home it names.
  defp desktop_bootstrap(context, bootstrap) do
    World.put_os_env("HAL_C2_BOOTSTRAP_STDIN", "1")

    # Restored after the scenario; a key that was unset stays unset.
    for key <- [:home, :port, :host, :desktop_token] do
      previous = Application.fetch_env(:hal_c2, key)
      World.put_app_env(key, nil)
      with {:ok, value} <- previous, do: Application.put_env(:hal_c2, key, value)
      if previous == :error, do: Application.delete_env(:hal_c2, key)
    end

    Application.put_env(:hal_c2, :home, Storage.release_spec())
    line = JSON.encode!(Map.merge(%{"desktopBootstrapToken" => "desktop-token"}, bootstrap))
    {:ok, stdin} = StringIO.open(line <> "\n")

    :ok =
      Task.async(fn ->
        Process.group_leader(self(), stdin)
        HalC2.Desktop.configure()
      end)
      |> Task.await()

    put_in(context, [:mc, :spec], Application.get_env(:hal_c2, :home))
  end

  # Where a feature's directory is: a quoted path, or `the checkout's "..."`.
  defp where(context, "the checkout's \"" <> rest),
    do: Path.join(context.checkout, String.trim_trailing(rest, "\""))

  defp where(context, "\"" <> rest), do: Storage.path(context, String.trim_trailing(rest, "\""))

  # A Linux user with the service manager stand-ins, no service installed yet.
  defp service_user(context) do
    Mc.release(context.mc, service: false)
    user_home = Mc.tmp_dir(context.mc, "user-home")
    World.put_app_env(:service_user_home, user_home)
    World.put_app_env(:service_platform, {:unix, :linux})
    for name <- ~w(HAL_C2_MC_HOME HAL_C2_HOME), do: World.put_os_env(name, nil)
    {context, Storage.service_manager(context)}
  end

  defp calls(context),
    do: context.service_tools |> File.read!() |> String.split("\n", trim: true)

  # An earlier install's event table (orchestration_events).
  defp write_ts_log(path, events) do
    {:ok, db} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(db, """
      CREATE TABLE orchestration_events (
        sequence INTEGER PRIMARY KEY AUTOINCREMENT, aggregate_kind TEXT, stream_id TEXT,
        event_type TEXT, payload_json TEXT, occurred_at TEXT, application_event_version INTEGER)
      """)

    {:ok, stmt} =
      Sqlite3.prepare(
        db,
        "INSERT INTO orchestration_events (aggregate_kind, stream_id, event_type, payload_json, occurred_at, application_event_version) VALUES (?1, ?2, ?3, ?4, ?5, ?6)"
      )

    for {agg, stream, type, payload} <- events do
      :ok =
        Sqlite3.bind(stmt, [
          agg,
          stream,
          type,
          JSON.encode!(payload),
          "2026-09-01T12:00:00.000Z",
          if(agg == "project", do: nil, else: 2)
        ])

      :done = Sqlite3.step(db, stmt)
    end

    Sqlite3.release(db, stmt)
    Sqlite3.close(db)
  end
end
