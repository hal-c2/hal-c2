defmodule HalC2.Devices.SimlockTest do
  @moduledoc """
  What the `features/settings/device-hosts.feature` scenarios leave to say of the pools:
  two of them at once, an MC that crashes, and where a pool's token may be found.
  """
  # Sets the OS environment and the MC's home.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import HalC2.Test.Env

  alias HalC2.{Devices, Mcp, Rpc, Settings}
  alias HalC2.Devices.Simlock
  alias HalC2.Test.{FakeSimlock, Mc}

  @moduletag :tmp_dir

  @token "simlock-pool-token"
  @fake Path.expand("../../support/fake_agent_device.mjs", __DIR__)

  setup %{tmp_dir: dir} do
    Mc.start(dir)
    root = Path.join([HalC2.Paths.cache_dir(), "tools", "agent-device", "0.21.12"])
    entry = Path.join(root, "node_modules/agent-device/bin/agent-device.mjs")
    File.mkdir_p!(Path.dirname(entry))
    File.cp!(@fake, entry)
    File.write!(Path.join(root, ".install-complete"), "0.21.12\n")
    for name <- ~w(BASE_URL AUTH_TOKEN), do: delete_system("AGENT_DEVICE_DAEMON_" <> name)
    for service <- [Settings, Devices, Simlock], do: Mc.ensure(service)

    gateways =
      Map.new(~w(east west), fn id ->
        {id, FakeSimlock.start(tokens: %{@token => %{"name" => "cups", "role" => "agent"}})}
      end)

    pools =
      Map.new(gateways, fn {id, gateway} ->
        {id, %{"label" => id, "gatewayUrl" => gateway.url, "agentToken" => %{"value" => @token}}}
      end)

    save(%{"simlockDeviceHosts" => pools})
    %{gateways: gateways}
  end

  test "two pools that name their leases alike each keep their own", %{gateways: gateways} do
    assert {:ok, %{"deviceId" => "lease-1"}} = open("t1", "east")
    assert {:ok, %{"deviceId" => "lease-1"}} = open("t2", "west")

    assert [{"east", "t1"}, {"west", "t2"}] =
             for(s <- Devices.state()["sessions"], do: {s["hostId"], s["threadId"]})

    assert {:ok, _} = Devices.close(%{"threadId" => "t1"})
    returned(gateways["east"], "lease-1")
    assert FakeSimlock.leases(gateways["west"]) == ["lease-1"]
    assert [%{"threadId" => "t2"}] = Devices.state()["sessions"]
  end

  test "threads that share a leased device return it when the last closes it", context do
    {:ok, _} = open("t1", "east")
    {:ok, _} = open("t2", "east", "lease-1")
    {:ok, _} = Devices.close(%{"threadId" => "t1"})
    :sys.get_state(Simlock)
    assert FakeSimlock.leases(context.gateways["east"]) == ["lease-1"]

    {:ok, _} = Devices.close(%{"threadId" => "t2"})
    returned(context.gateways["east"], "lease-1")
  end

  test "what a server that crashed had leased is returned by the next", context do
    {:ok, _} = open("t1", "east")
    pid = Process.whereis(Simlock)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    returned(context.gateways["east"], "lease-1")
  end

  test "an agent that names no device is given one of its own, not another thread's", context do
    {:ok, _} = open("t1", "east")
    Mc.ensure(Mcp)
    assert %{"structuredContent" => %{"device" => %{"id" => "lease-2"}}} = agent_open(%{})
    assert FakeSimlock.leases(context.gateways["east"]) == ["lease-1", "lease-2"]
    # Asked again, it has the one it opened.
    assert %{"structuredContent" => %{"device" => %{"id" => "lease-2"}}} = agent_open(%{})
  end

  test "a pool's token is in no state, log or client's view, and its folder goes with the lease",
       %{gateways: gateways} do
    log =
      capture_log(fn ->
        {:ok, session} = open("t1", "east")
        FakeSimlock.tokens(gateways["west"], %{})
        {:error, refused} = open("t2", "west")
        {:error, check} = Rpc.handle("device.simlockIdentity", %{"hostId" => "west"})
        {:ok, settings} = Rpc.handle("hal-c2.readSettings", %{})

        shapes = [
          session,
          refused,
          check,
          settings,
          Devices.state(),
          :sys.get_state(Simlock),
          :sys.get_state(Devices)
        ]

        for shape <- shapes, do: refute(inspect(shape, limit: :infinity) =~ @token)

        assert [file] = lease_files()
        assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600
        {:ok, _} = Devices.close(%{"threadId" => "t1"})
        returned(gateways["east"], "lease-1")
        stop_supervised!(Simlock)
        assert lease_files() == []
      end)

    refute log =~ @token
  end

  defp open(thread, pool, device \\ "simlock:ios:iPhone 17") do
    Rpc.handle("device.open", %{
      "threadId" => thread,
      "hostId" => pool,
      "deviceId" => device,
      "platform" => "ios"
    })
  end

  defp agent_open(arguments) do
    %{authorization: auth} = Mcp.server("agent-thread", "codex")

    params = %{
      "name" => "device_open",
      "arguments" => Map.merge(%{"hostId" => "east", "platform" => "ios"}, arguments)
    }

    request = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => params}
    {200, %{"result" => result}} = Mcp.handle(auth, JSON.encode!(request))
    result
  end

  defp save(changes) do
    {:ok, %{"settings" => settings, "version" => version}} =
      Rpc.handle("hal-c2.readSettings", %{})

    on = ~w(enableDeviceSupport enableAgentDeviceAccess simlockDeviceHostsEnabled)
    settings = settings |> Map.merge(Map.new(on, &{&1, true})) |> Map.merge(changes)

    {:ok, _} =
      Rpc.handle("hal-c2.writeSettings", %{"settings" => settings, "version" => version})
  end

  defp returned(%{url: url} = gateway, id) do
    assert_receive {:simlock, ^url, {:returned, ^id}}, HalC2.Test.Wait.ms()
    refute id in FakeSimlock.leases(gateway)
  end

  defp lease_files,
    do: Path.wildcard(Path.join([HalC2.Paths.data_dir(), "device/simlock/*/agent-device.json"]))
end
