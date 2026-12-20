defmodule HalC2.Steps.Connections.ConnectionModes do
  @moduledoc """
  Steps for `features/connections/connection-modes.feature`: where the MC
  listens (loopback, a LAN host from `HAL_C2_MC_HOST`) and pairing over Tailscale Serve
  HTTPS with `mix hal_c2.pair --tailscale`, against `test/support/fake_tailscale.py` (through `HalC2.Test.FakeTailscale`).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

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
    assert [link, _expires] = Mc.run_task(Mix.Tasks.HalC2.Pair, [context.lan_base])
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

  # --- helpers -----------------------------------------------------------------------

  defp token_after(link, prefix) do
    assert String.starts_with?(link, prefix), "#{link} does not start with #{prefix}"
    String.replace_prefix(link, prefix, "")
  end

  # Points `tailscale` at the fake with this machine on a tailnet and `serve` mappings.
  defp on_tailnet(context, serve \\ %{}) do
    state = Path.join(Mc.tmp_dir(context.mc, "tailscale"), "state.json")

    File.write!(
      state,
      JSON.encode!(%{
        "self" => %{"DNSName" => @tailnet_name <> ".", "TailscaleIPs" => ["100.64.0.7"]},
        "peers" => %{},
        "serve" => serve
      })
    )

    Application.put_env(:hal_c2, :tailscale_command, HalC2.Test.FakeTailscale.command(state))

    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :tailscale_command) end)
    Map.put(context, :tailscale_state, state)
  end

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
