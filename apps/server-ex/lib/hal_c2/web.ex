defmodule HalC2.Web do
  @moduledoc "Client-facing HTTP and WebSocket listener."

  alias HalC2.ManagedPolicy.Limits

  @doc "Bandit child spec for the configured port and host (loopback by default)."
  def child_spec(_opts) do
    port = listen_port()
    host = host() || "127.0.0.1"
    {:ok, ip} = :inet.parse_address(String.to_charlist(host))
    # The token file exists from boot, so local tools can read it before any client connects.
    _ = token()

    # `::` takes IPv4 too, as `0.0.0.0` would, even where IPv6 sockets default to
    # IPv6 only: clients and local tools then reach it at 127.0.0.1 everywhere, and no
    # other program can take that port there (`loopback_host/1`).
    transport = if host == "::", do: [transport_options: [ipv6_v6only: false]], else: []

    [
      plug: HalC2.Web.Entry,
      ip: ip,
      port: port,
      startup_log: false,
      thousand_island_options: [supervisor_options: [name: HalC2.Web.Listener]] ++ transport
    ]
    |> Bandit.child_spec()
    # A fixed id, so the listener can be stopped and started by name.
    |> Supervisor.child_spec(id: __MODULE__)
  end

  @doc """
  The address the MC is set to listen on, nil when none is (loopback). Where the machine's
  policy lets no other device connect, one others could reach becomes loopback.
  """
  @spec host() :: String.t() | nil
  def host do
    host = Application.get_env(:hal_c2, :host)

    if host == nil or loopback?(host) or Limits.remote_refusal() == nil,
      do: host,
      else: "127.0.0.1"
  end

  # An MC under WSL with no port configured steps over ports Windows listens on
  # (`HalC2.Wsl`), and says so in its port setting so that links made before the
  # listener is up name it too.
  defp listen_port do
    default = Application.get_env(:hal_c2, :port, 3780)

    if Application.get_env(:hal_c2, :port_configured, false) do
      default
    else
      port = HalC2.Wsl.serve_port(default)
      if port != default, do: Application.put_env(:hal_c2, :port, port)
      port
    end
  end

  @doc "The port the listener is bound to, which the OS picks when `:port` is 0."
  def port do
    case ThousandIsland.listener_info(HalC2.Web.Listener) do
      {:ok, {_ip, port}} -> port
      _ -> Application.get_env(:hal_c2, :port, 3780)
    end
  catch
    :exit, _ -> Application.get_env(:hal_c2, :port, 3780)
  end

  @doc """
  The URL clients reach the listener at: its bind host, or `localhost` when it
  listens on every interface.
  """
  def base_url(scheme \\ "http") do
    host =
      case host() || "127.0.0.1" do
        wildcard when wildcard in ["0.0.0.0", "::"] -> "localhost"
        host -> if String.contains?(host, ":"), do: "[#{host}]", else: host
      end

    "#{scheme}://#{host}:#{port()}"
  end

  @doc """
  Whether a link can be built on `url`, an address a user or client named: http or https
  with a host, a port from 1 to 65535 if any, and no user name, spaces, query or
  fragment. `path: :root` also refuses a path other than `/`, for a link whose reader
  keeps only the scheme, host and port.
  """
  # The link is the address with `/…#token=` after it, so an address with its own query or
  # fragment, without a scheme and host, with a space or a port no socket has, would mint
  # a token into a link nothing opens. Credentials would be printed in the link, and
  # `http://trusted@other-host` reads as the wrong destination.
  # `URI.new/1`, not `URI.parse/1`: parse lends `http://host:abc` the scheme's
  # default port and keeps illegal host characters and raw escapes, so each of
  # those would pass the checks below and mint a token into an unopenable link.
  # URI.new still lets an empty port (`http://host:`) through as the default,
  # so the raw authority is checked for a colon nothing follows. It is also
  # lenient about a bracketless-bracket host (`http://[::1]3780` parses with
  # host "::1]3780") and malformed percent-escapes (`http://host/%zz`), so
  # the host must be a hostname or an IP literal and every `%` must be
  # followed by two hex digits.
  @spec link_base?(String.t(), path: :any | :root) :: boolean
  def link_base?(url, opts \\ []) do
    case URI.new(url) do
      {:ok,
       %URI{scheme: scheme, host: host, port: port, userinfo: nil, query: nil, fragment: nil} =
           uri}
      when scheme in ["http", "https"] and host not in [nil, ""] and port in 1..65_535 ->
        (opts[:path] != :root or uri.path in [nil, "/"]) and
          host_ok?(host) and
          not String.match?(url, ~r/\s/u) and
          not String.match?(url, ~r/%(?![0-9A-Fa-f]{2})/) and
          not String.match?(url, ~r{://[^/?#]*:(?:$|[/?#])})

      _ ->
        false
    end
  rescue
    # Not UTF-8 (reachable from an Elixir caller, if not a terminal): an
    # address to refuse, not a crash.
    ArgumentError -> false
    FunctionClauseError -> false
  end

  defp host_ok?(host) do
    String.match?(host, ~r/^[A-Za-z0-9.\-]+$/) or
      match?({:ok, _}, :inet.parse_address(String.to_charlist(host)))
  end

  @doc """
  Where another device reaches this MC, for a link made here (a pairing link, a cluster
  invite): `{:ok, %{"address" => url, "localOnly" => boolean}}`. The address is
  `"baseUrl"` when the caller names one, else with `"tailscale" => true` this MC's
  Tailscale Serve name (published if need be, on the MC's own port number when
  something else holds HTTPS 443, `{:error, {:tailscale, message}}` when it cannot be),
  else the address the MC listens on, or a network address of this machine when it
  listens on every interface. `localOnly` says only this machine can reach it.
  """
  @spec address(map) :: {:ok, map} | {:error, {:tailscale, String.t()}}
  def address(input \\ %{})

  def address(%{"baseUrl" => base}) when is_binary(base) and base != "",
    do: {:ok, reached_at(String.trim_trailing(base, "/"))}

  def address(%{"tailscale" => true}) do
    origin = HalC2.RuntimeRecord.origin(host(), port())

    with nil <- Limits.remote_refusal(),
         {:ok, base} <- HalC2.TailscaleServe.publish_free(origin) do
      {:ok, reached_at(base)}
    else
      {:error, message} -> {:error, {:tailscale, message}}
      refusal -> {:error, {:tailscale, refusal}}
    end
  end

  # An MC listening on every interface is reached at the network address of this machine
  # that others most likely share.
  def address(_input) do
    if host() in ["0.0.0.0", "::"] do
      case network_ip(interfaces()) do
        nil -> {:ok, reached_at(base_url())}
        ip -> {:ok, reached_at("http://#{ip}:#{port()}")}
      end
    else
      {:ok, reached_at(base_url())}
    end
  end

  @doc """
  This machine's network interfaces, as `:inet.getifaddrs/0` answers. `config :hal_c2,
  interfaces:` stands in for them in tests.
  """
  def interfaces, do: Application.get_env(:hal_c2, :interfaces) || :inet.getifaddrs()

  @virtual_interfaces ~w(docker br- virbr veth vmnet vboxnet podman cni lxcbr lxdbr bridge
                         flannel kube- cilium incusbr mpqemubr)

  # MAC prefixes of VirtualBox (`0A:00:27`) and VMware (`00:50:56`, `00:0C:29`,
  # `00:05:69`) adapters. On Windows their connection names are the user's to change, so
  # the name filter above misses them; the hardware address stays.
  @virtual_macs [[0x0A, 0x00, 0x27], [0x00, 0x50, 0x56], [0x00, 0x0C, 0x29], [0x00, 0x05, 0x69]]

  # Only on Windows: a Linux guest's own network card carries these prefixes.
  defp host_only?(opts) do
    match?({:win32, _}, Application.get_env(:hal_c2, :os_type, :os.type())) and
      case Keyword.get(opts, :hwaddr) do
        [a, b, c | _] -> [a, b, c] in @virtual_macs
        _ -> false
      end
  end

  # systemd-nspawn's and NixOS's container ends. Only on Linux: a Windows connection may be
  # called anything.
  @container_interfaces ~w(ve- vb- vz-)

  defp virtual?(name) do
    String.starts_with?(name, @virtual_interfaces) or
      (String.starts_with?(name, @container_interfaces) and
         Application.get_env(:hal_c2, :os_type, :os.type()) == {:unix, :linux})
  end

  @doc """
  The IPv4 address of an interface that is up and running in `:inet.getifaddrs/0`'s answer, not
  loopback, link-local or a bridge or host-only adapter for this machine's containers and VMs,
  which nobody else can reach: a home or office network first, a tailnet or public address last.
  """
  def network_ip(interfaces) do
    case network_ips(interfaces) do
      [{ip, _opts} | _] -> List.to_string(:inet.ntoa(ip))
      [] -> nil
    end
  end

  # Every such address with its interface's name and options, the likeliest shared first.
  defp network_ips({:ok, interfaces}) do
    ips =
      for {name, opts} <- interfaces,
          name = to_string(name),
          not virtual?(name),
          flags = Keyword.get(opts, :flags, []),
          :up in flags and :running in flags,
          {:addr, {a, b, _, _} = ip} <- opts,
          a != 127 and {a, b} != {169, 254},
          do: {ip, {name, opts}}

    # A Windows machine that is itself a VirtualBox or VMware guest has only such
    # adapters: they are its network.
    ips =
      case Enum.reject(ips, fn {_ip, {_name, opts}} -> host_only?(opts) end) do
        [] -> ips
        reachable -> reachable
      end

    Enum.sort_by(ips, fn {ip, _} -> network_rank(ip) end)
  end

  defp network_ips(_), do: []

  @doc """
  The addresses this MC listens on that another device may reach it at, the likeliest first,
  as `ServerConfig.directEndpoints` has them: `%{"kind" => "lan" | "tailnet", "httpBaseUrl"
  => url}`. A client that paired over one of them learns the others here.

  None when it listens on loopback only. A public address or a host name is left out, as a
  client would send its credential there over plain HTTP.

  The interface makes an address a tailnet one, not its range: Tailscale shares 100.64.0.0/10
  with carrier NAT and other VPNs (Cloudflare WARP, Proton).
  """
  @spec direct_endpoints() :: [map]
  def direct_endpoints do
    host = host() || "127.0.0.1"
    {:ok, interfaces} = with {:error, _} <- interfaces(), do: {:ok, []}

    listening =
      if host in ["0.0.0.0", "::"],
        do: network_ips({:ok, interfaces}),
        else: bound(:inet.parse_address(to_charlist(host)), interfaces)

    for {ip, interface} <- listening, private?(ip) do
      address = List.to_string(:inet.ntoa(ip))
      address = if tuple_size(ip) == 8, do: "[#{address}]", else: address

      %{
        "kind" => if(tailscale?(interface), do: "tailnet", else: "lan"),
        "httpBaseUrl" => "http://#{address}:#{port()}/"
      }
    end
    |> Enum.uniq()
  end

  # The one address it is bound to, with the interface that has it.
  defp bound({:ok, ip}, interfaces) do
    interface =
      Enum.find_value(interfaces, {"", []}, fn {name, opts} ->
        if {:addr, ip} in opts, do: {to_string(name), opts}
      end)

    [{ip, interface}]
  end

  defp bound(_host_name, _interfaces), do: []

  defp private?({10, _, _, _}), do: true
  defp private?({172, b, _, _}), do: b in 16..31
  defp private?({192, 168, _, _}), do: true
  defp private?({100, b, _, _}), do: b in 64..127
  defp private?(ip), do: tailscale_ipv6?(ip)

  # Tailscale's interface goes by its name, or, on macOS where it is a `utun` like any
  # other VPN's, by the IPv6 address of Tailscale's own range it also has.
  defp tailscale?({name, opts}) do
    name |> String.downcase() |> String.starts_with?("tailscale") or
      Enum.any?(opts, &(match?({:addr, _}, &1) and tailscale_ipv6?(elem(&1, 1))))
  end

  defp tailscale_ipv6?({0xFD7A, 0x115C, 0xA1E0, _, _, _, _, _}), do: true
  defp tailscale_ipv6?(_ip), do: false

  defp network_rank({192, 168, _, _}), do: 0
  defp network_rank({10, _, _, _}), do: 1
  defp network_rank({172, b, _, _}) when b in 16..31, do: 2
  defp network_rank(_), do: 3

  defp reached_at(base),
    do: %{"address" => base, "localOnly" => loopback?(URI.parse(base).host)}

  # Whether only this machine reaches `host`: localhost, all of 127.0.0.0/8, or ::1.
  defp loopback?(nil), do: false

  defp loopback?(host) do
    host = host |> String.downcase() |> String.trim_leading("[") |> String.trim_trailing("]")

    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, {127, _, _, _}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      _ -> host == "localhost"
    end
  end

  @doc """
  Whether `ip` is this machine (127.0.0.0/8 or ::1): the only place the MC's
  access token, a file any local process of the user can read, may authenticate
  from. Remote clients pair into revocable sessions instead.
  """
  def loopback_ip?({127, _, _, _}), do: true
  def loopback_ip?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  # A dual-stack listener (`host: "::"`) reports IPv4 loopback in mapped form.
  def loopback_ip?({0, 0, 0, 0, 0, 0xFFFF, g, _}) when div(g, 256) == 127, do: true
  def loopback_ip?(_ip), do: false

  # Headers a reverse proxy adds; Tailscale Serve (`HalC2.TailscaleServe`) sends the
  # forwarded ones, and the tailnet identity for a user's device.
  @proxy_headers ~w(forwarded x-forwarded-for x-forwarded-host x-real-ip tailscale-user-login)

  @doc """
  Whether `conn` came from this machine and not through a proxy on it: Tailscale
  Serve connects from loopback on behalf of the tailnet, so a forwarded request is
  remote. Where the MC's access token may authenticate.
  """
  def local_request?(%{remote_ip: ip, req_headers: headers}),
    do: loopback_ip?(ip) and not Enum.any?(headers, fn {key, _} -> key in @proxy_headers end)

  @doc """
  Why the MC does not answer `conn`, or nil: where the machine's policy lets no other
  device connect, a request a proxy here passes on, by its headers or by the name it was
  sent to (a mapping Tailscale kept from before the policy reaches loopback too).
  """
  @spec remote_refusal(Plug.Conn.t()) :: String.t() | nil
  def remote_refusal(conn) do
    if not (local_request?(conn) and loopback?(conn.host)), do: Limits.remote_refusal()
  end

  @doc "Whether `token` is the MC's access token (once the listener has read it)."
  @spec access_token?(String.t()) :: boolean
  def access_token?(token) do
    case :persistent_term.get({__MODULE__, :token}, nil) do
      nil -> false
      expected -> Plug.Crypto.secure_compare(token, expected)
    end
  end

  @doc """
  The MC's access token, generated on first use and kept in the HAL-C2 home directory
  with owner-only permissions.
  """
  @spec token() :: String.t()
  def token do
    case :persistent_term.get({__MODULE__, :token}, nil) do
      nil ->
        path = token_path()

        saved =
          case File.read(path) do
            {:ok, token} -> String.trim(token)
            {:error, :enoent} -> ""
          end

        # An empty file is a write that was cut short; as the token it would let in
        # whoever sends none.
        token = if saved == "", do: new_token(path), else: saved

        HalC2.PersistentTerm.put({__MODULE__, :token}, token)
        token

      token ->
        token
    end
  end

  @doc """
  The loopback URL and access token of this home's MC, for a local tool to call it
  with: `{:ok, url, token}` once the listener there has proved it holds the token
  without being sent it (`prove/2`). `{:error, message}` when nothing there can
  (no MC runs, or another program holds the port), or when the MC listens where a local
  tool does not reach it (`loopback_host/1`): on a loopback port it leaves free, a
  squatter could relay the challenge to it. `listener` is the `{host, port}` the MC
  binds, the running one's by default (`running_listener/0`), so the tool reaches it
  whatever host and port the tool itself is configured with.
  """
  # sobelow_skip ["Traversal.FileModule"]
  # Reads only this home's token file, or a test's.
  def local_mc(listener \\ running_listener(), path \\ token_path()) do
    {host, port} = listener

    case loopback_host(host) do
      nil ->
        {:error,
         "The MC of #{HalC2.Paths.data_dir()} listens on #{host} only; " <>
           "local tools reach it at 127.0.0.1"}

      loopback ->
        base = "http://#{loopback}:#{port}"

        with {:ok, token} <- File.read(path),
             token = String.trim(token),
             :ok <- prove(base, token) do
          {:ok, base, token}
        else
          :predates ->
            {:error,
             "The MC at #{base} predates the proof local tools ask for before sending its " <>
               "token; restart it once on this build (`mise run mc`)"}

          _ ->
            {:error, "No MC of #{HalC2.Paths.data_dir()} answers at #{base}; is it running?"}
        end
    end
  end

  @doc """
  The `{host, port}` this home's running MC binds, as its runtime record names them
  (an MC started with `--host` or `--port`) while that MC runs, else the configured ones.
  The host is nil for the default, loopback.
  """
  def running_listener do
    # A record left by an MC that was killed names a dead process: it says nothing.
    case HalC2.RuntimeRecord.live(HalC2.RuntimeRecord.path()) do
      %{"port" => port} = record when is_integer(port) -> {record["host"], port}
      _ -> {host(), port()}
    end
  rescue
    HalC2.RuntimeRecord.Unreadable -> {host(), port()}
  end

  @doc """
  `:ok` when the listener at `base` proves it holds `token` by answering a fresh
  challenge with `proof/3` for the very address and port dialled, so the token can be
  sent there. A program at `base` that relays the challenge to, or redirects it to, an
  MC elsewhere gets that MC's proof for its own address, which does not match. The MC
  answers only from loopback, so it cannot be relayed through a LAN address either.
  `:predates` when the listener has no proof route (404), as an MC built before it
  answers: it gets no token this way until restarted on a build that has the route.
  `:error` otherwise.
  """
  def prove(base, token) do
    %URI{host: host, port: port} = URI.parse(base)
    challenge = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
    request = {~c"#{base}/.well-known/hal-c2/proof?challenge=#{challenge}", []}

    with {:ok, address} <- :inet.parse_address(String.to_charlist(host)),
         {:ok, _} <- Application.ensure_all_started(:inets),
         {:ok, {{_, 200, _}, _, reply}} <-
           :httpc.request(:get, request, [timeout: 5_000, autoredirect: false],
             body_format: :binary
           ),
         {:ok, %{"proof" => proof}} when is_binary(proof) <- JSON.decode(reply),
         true <- Plug.Crypto.secure_compare(proof, proof(token, challenge, {address, port})) do
      :ok
    else
      {:ok, {{_, 404, _}, _, _}} -> :predates
      _ -> :error
    end
  end

  @doc """
  Where a local tool reaches an MC bound to `host`: that host when it is an IPv4
  loopback address, `127.0.0.1` when it is a wildcard (which listens there too, `::`
  included, see `child_spec/1`) or unset, nil otherwise. The MC holds the address
  returned, so while it runs no other program listens there on its port. Nil for `::1`
  as well: the tools' HTTP client (httpc) dials IPv4 only.
  """
  def loopback_host(host) when host in [nil, "0.0.0.0", "::", "localhost"], do: "127.0.0.1"

  def loopback_host(host) when is_binary(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, {127, _, _, _}} -> host
      _ -> nil
    end
  end

  @doc """
  What `prove/2` expects the listener to answer to `challenge` on a connection
  to `{address, port}`, the listener's own end of it.
  """
  def proof(token, challenge, {address, port}) do
    address =
      with {0, 0, 0, 0, 0, 0xFFFF, g, h} <- address,
           do: :inet.ipv4_mapped_ipv6_address({0, 0, 0, 0, 0, 0xFFFF, g, h})

    endpoint = "#{:inet.ntoa(address)} #{port}"

    :crypto.mac(:hmac, :sha256, token, "hal-c2 local proof\n#{endpoint}\n" <> challenge)
    |> Base.url_encode64(padding: false)
  end

  defp new_token(path) do
    token = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
    HalC2.Paths.mkdir_private!(Path.dirname(path))
    :ok = HalC2.Paths.write_replace(path, token, 0o600)
    token
  end

  @doc "Where `token/0` keeps the access token, for local tools that read it."
  def token_path, do: Path.join(HalC2.Paths.data_dir(), "access-token")
end
