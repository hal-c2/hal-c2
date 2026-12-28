defmodule HalC2.Steps.Connections.ConnectionModes do
  @moduledoc """
  Steps for `features/connections/connection-modes.feature`: where the MC
  listens (loopback, a LAN host from `HAL_C2_MC_HOST`) and pairing over Tailscale Serve
  HTTPS with `mix hal_c2.pair --tailscale`, against `test/support/fake_tailscale.py` (through `HalC2.Test.FakeTailscale`).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.Settings.Updates
  alias HalC2.Test.FakeHttp
  alias HalC2.Test.ForeignMc
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Test.TailnetFront

  @tailnet_name "box.tail5e3a.ts.net"

  # --- the listening address ---------------------------------------------------------

  # Another machine dials this one's LAN address.
  step "a client on another machine tries to connect", context do
    reply = :gen_tcp.connect(String.to_charlist(Mc.lan_address()), context.mc.port, [], 1_000)
    Map.put(context, :dial, reply)
  end

  step "the connection is refused", context do
    assert context.dial == {:error, :econnrefused}
    context
  end

  step "a client on the MC's machine connects to the loopback address", context do
    World.put_client(context, Mc.connect(context.mc))
  end

  step "it reaches the MC", context do
    client = HalC2.Test.WsClient.send_json(World.client(context), %{"t" => "ping"})
    {%{"t" => "pong"}, client} = HalC2.Test.WsClient.recv(client, 1_000)
    World.put_client(context, client)
  end

  step "an operator starts the MC with a LAN host", context do
    host = Mc.lan_address()
    System.put_env("HAL_C2_MC_HOST", host)

    ExUnit.Callbacks.on_exit(fn ->
      System.delete_env("HAL_C2_MC_HOST")
      Application.delete_env(:hal_c2, :host)
    end)

    # As a release boots: runtime config reads the environment.
    config = Config.Reader.read!(Path.expand("config/runtime.exs"), env: :test)
    Application.put_env(:hal_c2, :host, get_in(config, [:hal_c2, :host]))

    context
    |> Map.merge(%{mc: Mc.restart(context.mc), clients: %{}})
    |> Map.put(:lan_base, "http://#{host}:#{context.mc.port}")
  end

  step "clients on the LAN can pair with it", context do
    assert [link] = Mc.run_task(Mix.Tasks.HalC2.Pair, [context.lan_base])
    token = token_after(link, "#{context.lan_base}/pair#token=")

    assert {200, %{"access_token" => access}} = Mc.pair_http(context.lan_base, token)

    assert {200, %{"authenticated" => true}} =
             Mc.http(context.lan_base, :get, "/api/auth/session", bearer: access)

    context
  end

  # --- addresses a Windows MC advertises ---------------------------------------------

  # Host-only adapters are renamed by their users, so only their hardware addresses
  # (VirtualBox 0A:00:27, VMware 00:50:56) say what they are.
  @host_only_ips ["192.168.56.1", "192.168.88.1"]
  @lan_ip "192.168.1.20"
  @tailnet_ip "100.101.102.103"

  step "an MC on Windows listens on every address", context do
    World.put_app_env(:os_type, {:win32, :nt})
    World.put_app_env(:host, "0.0.0.0")
    context
  end

  step "the machine has a VirtualBox and a VMware host-only adapter under renamed connection names",
       context do
    World.put_app_env(:interfaces, {:ok, adapters(host_only: true, lan: true)})
    context
  end

  step "the MC reports the addresses it can be reached on", context do
    {:ok, %{"address" => lan}} = HalC2.Web.address(%{})

    # Without the LAN, what is left is the tailnet: the host-only adapters stay out.
    World.put_app_env(:interfaces, {:ok, adapters(host_only: true, lan: false)})
    {:ok, %{"address" => tailnet}} = HalC2.Web.address(%{})

    World.put_app_env(:host, "192.168.56.1")
    {:ok, %{"address" => bound}} = HalC2.Web.address(%{})
    Map.put(context, :reported, %{lan: lan, tailnet: tailnet, bound: bound})
  end

  step "the host-only adapters' addresses are not advertised", context do
    for ip <- @host_only_ips,
        address <- [context.reported.lan, context.reported.tailnet],
        do: refute(address =~ ip)

    context
  end

  step "its LAN and tailnet addresses still are", context do
    assert context.reported.lan == "http://#{@lan_ip}:#{context.mc.port}"
    assert context.reported.tailnet == "http://#{@tailnet_ip}:#{context.mc.port}"
    context
  end

  step "an MC bound explicitly to a host-only address still advertises it", context do
    assert context.reported.bound == "http://192.168.56.1:#{context.mc.port}"
    context
  end

  defp adapters(host_only: host_only, lan: lan) do
    up = [:up, :running]

    host_only_adapters =
      if host_only,
        do: [
          {~c"Ethernet 3",
           [flags: up, hwaddr: [0x0A, 0x00, 0x27, 0, 0, 0x0C], addr: {192, 168, 56, 1}]},
          {~c"Ethernet 4",
           [flags: up, hwaddr: [0x00, 0x50, 0x56, 0xC0, 0, 8], addr: {192, 168, 88, 1}]}
        ],
        else: []

    lan_adapter =
      if lan,
        do: [
          {~c"Ethernet",
           [flags: up, hwaddr: [0x3C, 0x52, 0x82, 1, 2, 3], addr: {192, 168, 1, 20}]}
        ],
        else: []

    host_only_adapters ++
      lan_adapter ++
      [{~c"Tailscale", [flags: up, hwaddr: [0, 0, 0, 0, 0, 0], addr: {100, 101, 102, 103}]}]
  end

  # --- the addresses this machine has ------------------------------------------------

  @lan_adapter {~c"wlan0", [flags: [:up, :running], addr: {192, 168, 1, 20}]}

  step "network access is on", context do
    World.put_app_env(:host, "0.0.0.0")
    World.put_app_env(:interfaces, {:ok, [@lan_adapter]})
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    assert {:ok, %{"address" => "http://192.168.1.20:" <> _}} = HalC2.Web.address()
    Map.put(context, :running, running())
  end

  step "the MC's machine moves to another network and gets a new LAN address", context do
    World.put_app_env(
      :interfaces,
      {:ok, [{~c"wlan0", [flags: [:up, :running], addr: {10, 0, 3, 114}]}]}
    )

    context
  end

  step "the user creates a pairing link for the local network", context do
    payload = %{"label" => "Phone", "scopes" => HalC2.Auth.standard_scopes()}
    {link, context} = World.call!(context, "hal-c2.createPairingLink", payload)
    assert [printed | _] = Mc.run_task(Mix.Tasks.HalC2.Pair, [])
    Map.merge(context, %{link: link, printed: printed})
  end

  step "the link and the reachable address name the new LAN address", context do
    new = "http://10.0.3.114:#{context.mc.port}"
    assert %{"address" => ^new, "localOnly" => false} = context.link
    token = token_after(context.printed, new <> "/pair#token=")
    assert {200, _} = Mc.pair_http(context.mc, token)

    {endpoints, context} = endpoints(context)
    assert endpoints == [%{"kind" => "lan", "httpBaseUrl" => new <> "/"}]
    context
  end

  step "the MC is not restarted", context do
    assert running() == context.running
    context
  end

  step "a Linux host has a LAN bridge and systemd container interfaces named {string}, {string} and {string}",
       %{args: names} = context do
    # The containers' addresses come first and would outrank the bridge's.
    containers =
      for {name, n} <- Enum.with_index(names),
          do: {to_charlist(name), [flags: [:up, :running], addr: {192, 168, n, 1}]}

    bridge = {~c"br0", [flags: [:up, :running], addr: {10, 0, 0, 5}]}
    World.put_app_env(:os_type, {:unix, :linux})
    World.put_app_env(:host, "0.0.0.0")
    World.put_app_env(:interfaces, {:ok, containers ++ [bridge]})
    context
  end

  step "the MC advertises its LAN addresses", context do
    {:ok, %{"address" => address}} = HalC2.Web.address()
    {endpoints, context} = endpoints(context)
    Map.merge(context, %{address: address, endpoints: endpoints})
  end

  step "the bridge address appears and the container addresses are absent", context do
    bridge = "http://10.0.0.5:#{context.mc.port}"
    assert context.address == bridge
    assert context.endpoints == [%{"kind" => "lan", "httpBaseUrl" => bridge <> "/"}]
    context
  end

  step "an MC bound to a LAN address and a tailnet address", context do
    tailnet = {~c"tailscale0", [flags: [:up, :running], addr: {100, 101, 102, 103}]}
    World.put_app_env(:host, "0.0.0.0")
    World.put_app_env(:interfaces, {:ok, [tailnet, @lan_adapter]})
    Map.put(context, :mc, Mc.restart(context.mc))
  end

  step "a client paired over only one of them", context do
    base = "http://192.168.1.20:#{context.mc.port}"
    assert [link | _] = Mc.run_task(Mix.Tasks.HalC2.Pair, [base])

    # No machine has that address here; the token is what the client brings.
    assert {200, %{"access_token" => access}} =
             Mc.pair_http(context.mc, token_after(link, base <> "/pair#token="))

    Map.put(context, :access, access)
  end

  step "the client's session is ready", context do
    World.put_client(%{context | clients: %{}}, Mc.connect_as(context.mc, context.access))
  end

  step ~r/^the MC's machine has the address "(?<ip>[^"]+)" on (?<interface>Tailscale's network interface|a Cloudflare WARP or other VPN interface)$/,
       %{args: [ip, interface]} = context do
    name = if interface =~ "WARP", do: ~c"CloudflareWARP", else: ~c"tailscale0"
    {:ok, ip} = :inet.parse_address(to_charlist(ip))
    World.put_app_env(:host, "0.0.0.0")
    World.put_app_env(:interfaces, {:ok, [{name, [flags: [:up, :running], addr: ip]}]})
    context
  end

  # As a client's session hears it, in the MC's configuration.
  step "the MC reports the addresses it is bound to", context do
    {endpoints, context} = endpoints(context)

    if context[:access] do
      assert endpoints == [
               %{"kind" => "lan", "httpBaseUrl" => "http://192.168.1.20:#{context.mc.port}/"},
               %{
                 "kind" => "tailnet",
                 "httpBaseUrl" => "http://100.101.102.103:#{context.mc.port}/"
               }
             ]
    end

    Map.put(context, :endpoints, endpoints)
  end

  # Saving a route is each client's own work (`@backlog-<surface>`). The MC's part is that
  # a client can: an address it does not have yet, of a kind it can rank.
  step "the client saves the new ones as routes marked as found automatically, ranked by kind",
       context do
    paired = "http://192.168.1.20:#{context.mc.port}/"
    new = Enum.reject(context.endpoints, &(&1["httpBaseUrl"] == paired))
    assert [%{"kind" => "tailnet", "httpBaseUrl" => url}] = new
    assert HalC2.Web.link_base?(url, path: :root)
    context
  end

  step "a loopback-only MC reports none", context do
    World.put_app_env(:host, "127.0.0.1")
    {endpoints, context} = endpoints(context)
    assert endpoints == []
    context
  end

  step ~r/^"(?<ip>[^"]+)" is reported as (?<kind>a tailnet address|a local network address)$/,
       %{args: [ip, kind]} = context do
    kind = if kind =~ "tailnet", do: "tailnet", else: "lan"

    assert context.endpoints == [
             %{"kind" => kind, "httpBaseUrl" => "http://#{ip}:#{context.mc.port}/"}
           ]

    context
  end

  # The MC's configuration as the client's socket gets it.
  defp endpoints(context) do
    Mc.ensure(HalC2.Settings)
    id = System.unique_integer([:positive])

    client =
      context
      |> World.client()
      |> Mc.sub(id, %{"type" => "config", "environment" => context.mc.environment})

    {frame, client} = Mc.await(client, &(&1["t"] == "config" and &1["id"] == id))
    {Map.fetch!(frame["config"], "directEndpoints"), World.put_client(context, client)}
  end

  defp running do
    record = JSON.decode!(File.read!(HalC2.RuntimeRecord.path()))
    {Process.whereis(HalC2.Store), Process.whereis(HalC2.Web.Listener), record["startedAt"]}
  end

  # --- an MC on its way up, for someone who connects over SSH ------------------------

  # Over SSH a user runs the installed MC's own pairing command on the host. What it waits
  # for comes up from the hook that hears it say so: no sooner, and with nothing timed.

  step "the remote boot service is starting the MC but it cannot accept connections yet",
       context do
    Mc.stop(context.mc)
    # The service's MC has the home's lock before it opens a file or its listener.
    service = ForeignMc.start(context.mc.home, context.mc.store)
    Map.merge(context, %{clients: %{}, service: service, coming_up: fn -> :ok end})
  end

  step "the user connects over SSH", context do
    connect_over_ssh(context)
  end

  step "the desktop waits for that MC without launching another", context do
    assert context.waited_for =~ "Waiting for the MC on #{context.mc.home} to start"
    assert_joined(context)
    # The service's process still has the home, and this command never took it.
    lock = HalC2.HomeLock.path(context.mc.home)
    assert HalC2.HomeLock.taken?(lock)
    refute HalC2.HomeLock.held?(lock)
    ForeignMc.stop(context.service)
    context
  end

  step "a remote desktop has stopped its MC to install an update", context do
    Mc.ensure(HalC2.Settings)

    ready = %{
      "version" => 1,
      "type" => "desktopUpdateStatus",
      "state" => %{
        "enabled" => true,
        "status" => "downloaded",
        "currentVersion" => "1.2.3",
        "downloadedVersion" => "1.2.4"
      },
      "outcome" => "ready-to-install"
    }

    context = context |> Updates.desktop_plays([{:run, ready}]) |> Updates.ask()
    {_request, context} = Updates.control(context, "commitDesktopUpdate")
    Mc.stop(context.mc)
    test = self()
    lock = HalC2.HomeLock.path(context.mc.home)

    # The updated MC takes the home first, as every start does.
    take_home = fn -> send(test, {:home, HalC2.HomeLock.with_lock(lock, fn -> :free end)}) end
    Map.merge(context, %{clients: %{}, coming_up: take_home})
  end

  step "the SSH client reconnects during the restart", context do
    connect_over_ssh(context)
  end

  step "it joins the updated MC without claiming its home for a second server", context do
    assert context.waited_for =~ "Waiting for the HAL-C2 desktop app to install its update"
    assert_received {:home, :free}
    assert_joined(context)
    context
  end

  defp connect_over_ssh(context) do
    World.put_env("RELEASE_ROOT", Mc.tmp_dir(context.mc, "release"))
    test = self()

    World.put_app_env(:pair_waiting, fn text ->
      context.coming_up.()
      send(test, {:waited_for, text, Mc.restart(context.mc)})
    end)

    printed = Mc.run_task(Mix.Tasks.HalC2.Pair, [])
    assert_received {:waited_for, text, mc}, "it did not wait: #{inspect(printed)}"
    refute_received {:waited_for, _, _}
    Map.merge(context, %{mc: mc, waited_for: text, printed: printed})
  end

  # The link is the MC's that came up, and works there.
  defp assert_joined(context) do
    assert [link | _] = context.printed
    token = token_after(link, "http://127.0.0.1:#{context.mc.port}/pair#token=")
    assert {200, %{"access_token" => access}} = Mc.pair_http(context.mc, token)

    assert {200, %{"authenticated" => true}} =
             Mc.http(context.mc, :get, "/api/auth/session", bearer: access)
  end

  # --- Tailscale Serve ---------------------------------------------------------------

  step "the MC's machine is on a tailnet", context do
    on_tailnet(context)
  end

  step "an operator asks for a Tailscale pairing link", context do
    assert [link | _notes] = Mc.run_task(Mix.Tasks.HalC2.Pair, ["--tailscale"])
    Map.put(context, :printed, link)
  end

  step "the MC is served at its tailnet HTTPS name", context do
    assert served(context)["#{@tailnet_name}:443"] == "http://127.0.0.1:#{context.mc.port}"
    assert reaches?(context, "#{@tailnet_name}:443")
    context
  end

  step "the printed link uses that name", context do
    token = token_after(context.printed, "https://#{@tailnet_name}/pair#token=")
    # Through the mapping, as a phone on the tailnet would.
    assert {200, _} = Mc.pair_http(served(context)["#{@tailnet_name}:443"], token)
    context
  end

  step "an operator created a Tailscale pairing link", context do
    context = on_tailnet(context)
    assert [_link | _] = Mc.run_task(Mix.Tasks.HalC2.Pair, ["--tailscale"])
    context
  end

  step "the tailnet HTTPS name still reaches it", context do
    assert reaches?(context, "#{@tailnet_name}:443")
    # Pairing again reuses the mapping.
    assert [link | _] = Mc.run_task(Mix.Tasks.HalC2.Pair, ["--tailscale"])
    token_after(link, "https://#{@tailnet_name}/pair#token=")

    context
  end

  step "the default tailnet HTTPS port is in use", context do
    # Something that is not this MC: a port nothing answers on.
    {:ok, socket} = :gen_tcp.listen(0, [])
    {:ok, other} = :inet.port(socket)
    :gen_tcp.close(socket)

    context = on_tailnet(context, %{"#{@tailnet_name}:443" => "http://127.0.0.1:#{other}"})
    Map.put(context, :other_target, "http://127.0.0.1:#{other}")
  end

  step "an operator asks for a Tailscale pairing link on another port", context do
    assert {:error, message} = Mc.run_task(Mix.Tasks.HalC2.Pair, ["--tailscale"])
    assert message =~ "Pass --tailscale-serve-port"

    assert [link | _] =
             Mc.run_task(Mix.Tasks.HalC2.Pair, ["--tailscale", "--tailscale-serve-port", "8443"])

    Map.put(context, :printed, link)
  end

  step "the MC was started from an installed release", context do
    World.put_env("RELEASE_ROOT", Mc.tmp_dir(context.mc, "release"))
    context
  end

  step "an operator asks for a Tailscale pairing link on the taken port", context do
    assert {:error, message} = Mc.run_task(Mix.Tasks.HalC2.Pair, ["--tailscale"])
    Map.put(context, :refusal, message)
  end

  step "the refusal tells them to run {string}", %{args: [command]} = context do
    assert context.refusal =~ "to `#{command}`"
    refute context.refusal =~ "mix hal_c2.pair"
    context
  end

  step "the link uses that port", context do
    token_after(context.printed, "https://#{@tailnet_name}:8443/pair#token=")
    assert served(context)["#{@tailnet_name}:8443"] == "http://127.0.0.1:#{context.mc.port}"
    assert served(context)["#{@tailnet_name}:443"] == context.other_target
    assert reaches?(context, "#{@tailnet_name}:8443")
    context
  end

  step "the tailnet reports HTTPS certificates are disabled in Tailscale status", context do
    on_tailnet(context, %{}, %{"self" => %{"CapMap" => %{"funnel" => nil}}})
  end

  step "the MC attempts to configure Tailscale Serve", context do
    configure_serve(context)
  end

  step "setup fails with an error explaining that HTTPS certificates must be enabled on the tailnet",
       context do
    for message <- context.refusals do
      assert message =~ "HTTPS is off for this tailnet"
      assert message =~ "Turn on HTTPS Certificates"
    end

    context
  end

  step ~r/^it does not invoke "tailscale serve --bg" or report Serve as configured$/, context do
    assert "status --json" in calls(context)
    refute Enum.any?(calls(context), &(&1 =~ "--bg"))
    assert served(context) == %{}
    context
  end

  step "another live local app already holds the Tailscale Serve root on the target HTTPS port",
       context do
    {app, log} = FakeHttp.start(%{"/" => {200, %{"app" => "photos"}}})
    context = on_tailnet(context, %{"#{@tailnet_name}:443" => app})
    Map.merge(context, %{app: app, app_log: log})
  end

  step "the host's MagicDNS name cannot be reached or resolved from the machine", context do
    World.put_app_env(:tailscale_probe, connect: {"127.0.0.1", 1}, ms: 100)
    context
  end

  step "an operator asks for a Tailscale pairing link on that port", context do
    assert {:error, message} =
             Mc.run_task(Mix.Tasks.HalC2.Pair, ["--tailscale", "--tailscale-serve-port", "443"])

    Map.put(context, :refusal, message)
  end

  step "pairing reads Tailscale Serve status and refuses without overwriting the existing route",
       context do
    assert context.refusal =~ "Tailscale Serve on HTTPS port 443 already fronts something"
    assert "serve status --json" in calls(context)
    # Neither made nor taken down: only questions were asked.
    assert Enum.uniq(calls(context)) -- ["status --json", "serve status --json"] == []
    assert served(context) == %{"#{@tailnet_name}:443" => context.app}
    assert {200, %{"app" => "photos"}} = Mc.http(context.app, :get, "/")
    context
  end

  step "the error suggests picking another Serve port", context do
    assert context.refusal =~ "Pass --tailscale-serve-port to `mix hal_c2.pair`"
    context
  end

  step "the MC is bound to a specific non-loopback address that Tailscale Serve refuses to proxy",
       context do
    host = Mc.lan_address()
    World.put_app_env(:host, host)
    # The test's own client dials loopback, where this MC does not listen.
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    context |> on_tailnet(%{}, %{"loopback_only" => true}) |> Map.put(:bound, host)
  end

  # The MC's own start configures no Serve: pairing does, from the command line and from
  # Settings.
  step "Tailscale Serve is configured at startup or through Tailscale pairing", context do
    assert {:error, printed} = Mc.run_task(Mix.Tasks.HalC2.Pair, ["--tailscale"])

    assert {:error, answered} =
             HalC2.Rpc.handle(
               "hal-c2.createPairingLink",
               %{"tailscale" => true, "scopes" => HalC2.Auth.standard_scopes()},
               HalC2.Auth.standard_scopes()
             )

    Map.put(context, :refusals, [printed, answered])
  end

  step "the warning or error names the refused bind address and advises binding {string} or {string}",
       %{args: [loopback, every]} = context do
    for message <- context.refusals do
      assert message =~ "bound to #{context.bound}."
      assert message =~ "HAL_C2_MC_HOST=#{loopback}"
      assert message =~ "HAL_C2_MC_HOST=#{every}"
    end

    assert Enum.any?(calls(context), &(&1 =~ "--bg"))
    assert served(context) == %{}
    context
  end

  # The other MC has this one's port on another loopback address, the one shape of
  # mapping whose descriptor is asked for.
  step "Tailscale Serve on port 8443 proxies to a different MC's environment", context do
    {:ok, id} = Agent.start_link(fn -> "another-environment" end)
    descriptor = fn _conn -> {200, %{"environmentId" => Agent.get(id, & &1)}} end

    {_base, log} =
      FakeHttp.start(%{"/.well-known/hal-c2/environment" => descriptor},
        ip: {127, 0, 0, 2},
        port: context.mc.port
      )

    foreign = "http://127.0.0.2:#{context.mc.port}"
    context = on_tailnet(context, %{"#{@tailnet_name}:8443" => foreign})
    Map.merge(context, %{foreign: foreign, foreign_id: id, foreign_log: log})
  end

  step "this desktop or MC checks whether its Tailscale HTTPS endpoint is available", context do
    Map.put(context, :printed, pair_on_8443())
  end

  step "it compares the served descriptor's environment ID against its own environment ID",
       context do
    assert [%{"path" => "/.well-known/hal-c2/environment"}] =
             FakeHttp.requests(context.foreign_log)

    assert {:error, message} = context.printed
    assert message =~ "HTTPS port 8443 already fronts a different HAL-C2 server"

    # The id alone decides: the same route is this MC's once it answers with its id.
    Agent.update(context.foreign_id, fn _ -> context.mc.environment end)
    assert ["https://#{@tailnet_name}:8443/pair#token=" <> _ | _] = pair_on_8443()
    Agent.update(context.foreign_id, fn _ -> "another-environment" end)
    context
  end

  step "reports Tailscale HTTPS unavailable and omits the foreign URL from pairing links",
       context do
    assert {:error, _} = pair_on_8443()
    assert served(context) == %{"#{@tailnet_name}:8443" => context.foreign}
    assert [link | _] = Mc.run_task(Mix.Tasks.HalC2.Pair, [])
    token_after(link, "http://127.0.0.1:#{context.mc.port}/pair#token=")
    context
  end

  defp pair_on_8443,
    do: Mc.run_task(Mix.Tasks.HalC2.Pair, ["--tailscale", "--tailscale-serve-port", "8443"])

  # Both ways a user has: the pairing command, and Settings › Connections.
  defp configure_serve(context) do
    assert {:error, printed} = Mc.run_task(Mix.Tasks.HalC2.Pair, ["--tailscale"])
    payload = %{"tailscale" => true, "scopes" => HalC2.Auth.standard_scopes()}

    {{:error, answered, _detail}, context} =
      World.call(context, "hal-c2.createPairingLink", payload)

    Map.put(context, :refusals, [printed, answered])
  end

  # --- helpers -----------------------------------------------------------------------

  defp token_after(link, prefix) do
    assert String.starts_with?(link, prefix), "#{link} does not start with #{prefix}"
    String.replace_prefix(link, prefix, "")
  end

  # Points `tailscale` at the fake with this machine on a tailnet, `serve` mappings and
  # what else `fake_tailscale.py` takes.
  defp on_tailnet(context, serve \\ %{}, extra \\ %{}) do
    machine = Map.merge(%{"TailscaleIPs" => ["100.64.0.7"]}, extra["self"] || %{})
    dir = Mc.tmp_dir(context.mc, "tailscale")
    state = Map.merge(extra, %{"self" => machine, "serve" => serve})
    Map.put(context, :tailscale_state, TailnetFront.join(dir, @tailnet_name, state))
  end

  # What `tailscale` was called with, a call a line.
  defp calls(context),
    do: String.split(File.read!(context.tailscale_state <> ".calls"), "\n", trim: true)

  defp served(context),
    do: context.tailscale_state |> File.read!() |> JSON.decode!() |> Map.fetch!("serve")

  # The mapping's local target answers as this environment.
  defp reaches?(context, host) do
    target = Map.fetch!(served(context), host)
    environment = context.mc.environment

    match?(
      {200, %{"environmentId" => ^environment}},
      Mc.http(target, :get, "/.well-known/hal-c2/environment")
    )
  end
end
