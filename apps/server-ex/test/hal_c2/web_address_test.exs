defmodule HalC2.WebAddressTest do
  use ExUnit.Case, async: false

  alias HalC2.Test.Mc.World
  alias HalC2.Web

  defp up(ip), do: {"if", [flags: [:up, :running], addr: ip]}

  describe "an address a link can be built on" do
    test "is http or https with a host, and a port and trailing slash if any" do
      for url <- [
            "http://box",
            "http://box:3780/",
            "HTTPS://Box.Tail5e3a.TS.net",
            "http://192.168.1.20:3780",
            "http://[::1]:3780",
            "https://[fd7a:115c::1]/"
          ] do
        assert Web.link_base?(url), url
        assert Web.link_base?(url, path: :root), url
      end
    end

    test "is nothing a link cannot be built on" do
      for url <- [
            "",
            "box",
            "box:3780",
            "//box:3780",
            "ftp://box",
            "ws://box:3780",
            "http://",
            "http://:3780",
            "http://box:0",
            "http://box:70000",
            "http://box:",
            "http://ana@box",
            "http://ana:secret@box",
            "http://box/?",
            "http://box?a=1",
            "http://box/#",
            "http://box#top",
            " http://box",
            "http://box:3780 ",
            "http://my box",
            <<"http://", 0xFF>>
          ] do
        refute Web.link_base?(url), inspect(url)
        refute Web.link_base?(url, path: :root), inspect(url)
      end
    end

    test "may have a path unless only the scheme, host and port are kept" do
      for url <- ["http://box/hal-c2", "http://box:3780//", "http://box/%2F"] do
        assert Web.link_base?(url), url
        refute Web.link_base?(url, path: :root), url
      end
    end
  end

  describe "the network address of an MC listening on every interface" do
    test "a home or office network comes before the rest of the private ranges, and those before anything else" do
      assert Web.network_ip({:ok, [up({100, 64, 0, 1}), up({192, 168, 1, 20})]}) == "192.168.1.20"
      assert Web.network_ip({:ok, [up({172, 17, 0, 1}), up({10, 0, 0, 5})]}) == "10.0.0.5"
      assert Web.network_ip({:ok, [up({100, 64, 0, 1}), up({172, 17, 0, 1})]}) == "172.17.0.1"
      assert Web.network_ip({:ok, [up({100, 64, 0, 1})]}) == "100.64.0.1"
    end

    # Found on a machine running Compose: a bridge's 192.168 address outranked the Wi-Fi's 10.
    test "a bridge for this machine's containers and VMs does not count" do
      bridges =
        for name <-
              ~w(docker0 br-e0f16321754d virbr0 flannel.1 kube-bridge cilium_host incusbr0 mpqemubr0),
            do: {~c"#{name}", [flags: [:up, :running], addr: {192, 168, 144, 1}]}

      assert Web.network_ip(
               {:ok, bridges ++ [{~c"wlan0", [flags: [:up, :running], addr: {10, 0, 3, 114}]}]}
             ) == "10.0.3.114"

      assert Web.network_ip({:ok, bridges}) == nil

      assert Web.network_ip({:ok, [{~c"br0", [flags: [:up, :running], addr: {192, 168, 1, 20}]}]}) ==
               "192.168.1.20"
    end

    test "loopback, link-local, IPv6 and interfaces that are down do not count" do
      assert Web.network_ip({:ok, [up({127, 0, 0, 1}), up({169, 254, 0, 1})]}) == nil
      assert Web.network_ip({:ok, [up({0, 0, 0, 0, 0, 0, 0, 1})]}) == nil
      assert Web.network_ip({:ok, [{"if", [flags: [], addr: {192, 168, 1, 20}]}]}) == nil
      assert Web.network_ip({:error, :enotsup}) == nil
    end

    # An unplugged port with a static address is up, and would outrank the Wi-Fi that works.
    test "an interface with no carrier does not count" do
      unplugged = {~c"eth0", [flags: [:up], addr: {192, 168, 1, 20}]}
      wifi = {~c"wlan0", [flags: [:up, :running], addr: {10, 0, 3, 114}]}
      assert Web.network_ip({:ok, [unplugged, wifi]}) == "10.0.3.114"
    end
  end

  describe "host-only adapters of VirtualBox and VMware" do
    @host_only {~c"Ethernet 3",
                [
                  flags: [:up, :running],
                  hwaddr: [0x0A, 0, 0x27, 0, 0, 1],
                  addr: {192, 168, 56, 1}
                ]}
    @real {~c"Ethernet",
           [flags: [:up, :running], hwaddr: [0x3C, 0x52, 0x82, 1, 2, 3], addr: {10, 0, 3, 114}]}

    setup do
      previous = Application.fetch_env(:hal_c2, :os_type)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:hal_c2, :os_type, value)
          :error -> Application.delete_env(:hal_c2, :os_type)
        end
      end)
    end

    test "do not count on Windows, whatever their connection is called" do
      Application.put_env(:hal_c2, :os_type, {:win32, :nt})
      assert Web.network_ip({:ok, [@host_only, @real]}) == "10.0.3.114"
    end

    test "are all a Windows guest has, and then they are its network" do
      Application.put_env(:hal_c2, :os_type, {:win32, :nt})
      assert Web.network_ip({:ok, [@host_only]}) == "192.168.56.1"
    end

    test "are a Linux guest's own network card" do
      Application.put_env(:hal_c2, :os_type, {:unix, :linux})
      assert Web.network_ip({:ok, [@host_only, @real]}) == "192.168.56.1"
    end
  end

  describe "systemd's container interfaces" do
    test "do not count on Linux, and are any connection's name elsewhere" do
      container = {~c"ve-app", [flags: [:up, :running], addr: {192, 168, 5, 1}]}
      interfaces = {:ok, [container, up({10, 0, 0, 5})]}

      World.put_app_env(:os_type, {:unix, :linux})
      assert Web.network_ip(interfaces) == "10.0.0.5"

      World.put_app_env(:os_type, {:win32, :nt})
      assert Web.network_ip(interfaces) == "192.168.5.1"
    end
  end

  describe "the addresses reported to a connected client" do
    defp reported(host, interfaces) do
      # Other tests leave it 0, which no link can have.
      World.put_app_env(:port, 3780)
      World.put_app_env(:host, host)
      World.put_app_env(:interfaces, {:ok, interfaces})
      World.put_app_env(:os_type, {:unix, :linux})

      for %{"kind" => kind, "httpBaseUrl" => url} <- Web.direct_endpoints() do
        assert Web.link_base?(url, path: :root)
        {kind, URI.parse(url).host}
      end
    end

    defp on(name, ips),
      do: {to_charlist(name), [flags: [:up, :running]] ++ Enum.map(ips, &{:addr, &1})}

    @tailscale_ipv6 {0xFD7A, 0x115C, 0xA1E0, 0, 0, 0, 0, 1}

    test "are all it listens on, by the interface each is on" do
      interfaces = [
        on("lo", [{127, 0, 0, 1}]),
        on("tailscale0", [{100, 101, 102, 103}, @tailscale_ipv6]),
        on("CloudflareWARP", [{100, 96, 0, 1}]),
        # macOS names every VPN's interface alike.
        on("utun4", [{100, 70, 0, 1}, @tailscale_ipv6]),
        on("utun5", [{100, 71, 0, 1}, {0xFD00, 0, 0, 0, 0, 0, 0, 1}]),
        on("docker0", [{172, 17, 0, 1}]),
        on("eth0", [{192, 168, 1, 20}])
      ]

      assert [{"lan", "192.168.1.20"} | rest] = reported("0.0.0.0", interfaces)

      assert Enum.sort(rest) == [
               {"lan", "100.71.0.1"},
               {"lan", "100.96.0.1"},
               {"tailnet", "100.101.102.103"},
               {"tailnet", "100.70.0.1"}
             ]
    end

    test "are the one it is bound to, or none where only this machine reaches it" do
      interfaces = [on("eth0", [{192, 168, 1, 20}]), on("tailscale0", [@tailscale_ipv6])]

      assert reported("192.168.1.20", interfaces) == [{"lan", "192.168.1.20"}]
      assert reported("fd7a:115c:a1e0::1", interfaces) == [{"tailnet", "fd7a:115c:a1e0::1"}]
      for host <- ["127.0.0.1", "::1", "localhost"], do: assert(reported(host, interfaces) == [])
    end

    # A client would send its credential there over plain HTTP.
    test "leave out public addresses and host names" do
      interfaces = [on("eth0", [{203, 0, 113, 7}, {100, 128, 0, 1}, {172, 32, 0, 1}])]

      for host <- ["0.0.0.0", "203.0.113.7", "box.example"],
          do: assert(reported(host, interfaces) == [])
    end
  end

  describe "the address of an MC listening on every interface" do
    setup do
      previous = Application.get_env(:hal_c2, :host)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:hal_c2, :host, previous),
          else: Application.delete_env(:hal_c2, :host)
      end)

      Application.put_env(:hal_c2, :host, "0.0.0.0")
      :ok
    end

    test "is this machine's network address, or localhost when it has none" do
      {:ok, %{"address" => address}} = Web.address(%{})
      ip = Web.network_ip(:inet.getifaddrs())
      assert address == "http://#{ip || "localhost"}:#{Web.port()}"
    end
  end
end
