defmodule HalC2.TailscaleServe do
  @moduledoc """
  Publishes this MC over Tailscale Serve HTTPS for `pair --tailscale` (`HalC2.Pair`): the
  machine's MagicDNS name fronts the address the MC listens on, and tailscaled keeps the
  mapping across MC restarts.

  An address is only handed out once it has answered over HTTPS with the published MC's
  own descriptor (`probe/3`). Tailscale gets the name's certificate while the first
  connection waits, so that may take a while: `probe_seconds/0` at most. Only where
  tailscaled runs without a network interface of its own (userspace networking) is the
  address handed out unasked: that machine has no route to it, though others do.

  A mapping already on the HTTPS port is reused only when it is the listener being
  published or a loopback alias of it (same port, another loopback host) answering with
  this environment's id, and never replaced or taken down otherwise.
  The id is public at the well-known endpoint, so it is a sanity check, not
  proof; the loopback-same-port shape is what the reuse trusts.

  The `tailscale` executable comes from `config :hal_c2, tailscale_command: [...]`. A
  status question to it has `:tailscale_timeout_ms` (4 s) to answer, under cluster
  discovery's five seconds a strategy (`HalC2.Cluster.Discovery`), and is stopped past
  that, even when it ignores SIGTERM (`HalC2.Command`). `tailscale serve` has
  `:tailscale_serve_timeout_ms` (10 s).
  """

  @default_port 443
  @timeout_ms 4_000
  @serve_timeout_ms 10_000
  @probe_ms 30_000
  @probe_again_ms 500
  @probe_last_ms 2_000
  @alias_ms 2_000
  # A status document grows with the tailnet (a very large one is some MiB); the cap only
  # bounds memory against a runaway program, well past the runner's 8 MiB default.
  @max_status_bytes 64 * 1024 * 1024

  def default_port, do: @default_port

  @doc """
  Maps HTTPS `serve_port` on the tailnet to `origin`, the `http://address:port` an MC
  listens at (`HalC2.RuntimeRecord.origin/2`); `{:ok, base_url}` once that address
  answers as the MC, or `{:error, message}`. A mapping made here that does not answer is
  taken down again. `expected_id` is the environment id of the MC being
  published, which whatever answers must give; nil means this process's own MC
  (`HalC2.Environment.id/0`). A caller publishing *another* MC (a cross-profile `pair`)
  must pass that MC's id: this process's identity is its own home's, not the published
  one's. An id of "" (an MC whose id could not be read) matches nothing.
  `command_name` is the caller's CLI when it has one, named in the hint for a
  taken port; nil (an RPC caller) gets the hint without a CLI flag.
  """
  @spec publish(String.t(), pos_integer, String.t() | nil, String.t() | nil) ::
          {:ok, String.t()} | {:error, String.t()}
  def publish(origin, serve_port \\ @default_port, expected_id \\ nil, command_name \\ nil) do
    with {:ok, machine} <- machine(),
         {:taken, message} <- publish_on(machine, serve_port, origin, expected_id, command_name),
         do: {:error, message}
  end

  @doc """
  As `publish/2` on the default port, or on `origin`'s own port number when something else
  holds the default: for a caller with no port to ask its user for, so that two MCs
  on one machine are both reachable.
  """
  @spec publish_free(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def publish_free(origin) do
    with {:error, :taken} <- publish_default(origin),
         do: publish(origin, URI.parse(origin).port)
  end

  defp publish_default(origin) do
    with {:ok, machine} <- machine(),
         {:taken, _message} <- publish_on(machine, @default_port, origin, nil, nil),
         do: {:error, :taken}
  end

  defp publish_on(machine, port, origin, expected_id, command_name) do
    expected = expected_id || HalC2.Environment.id()

    with {:ok, claim} <- claim(machine.name, port, origin, expected, command_name) do
      base = base_url(machine.name, port)

      case if(machine.reaches_itself, do: probe(machine, port, expected), else: :ok) do
        :ok ->
          {:ok, base}

        {:error, reason} ->
          {:error,
           "This MC cannot be reached over Tailscale at #{base}: #{reason}" <> left(claim, port)}
      end
    end
  end

  @doc "`https://<name>`, with the port unless it is 443."
  def base_url(name, @default_port), do: "https://#{name}"
  def base_url(name, port), do: "https://#{name}:#{port}"

  @doc """
  The MagicDNS name others reach this machine by, `{:ok, name}` or `{:error, message}`.
  A stopped or signed-out Tailscale still says the name, which then leads nowhere; one too
  old to say whether it runs is taken to. A caller that has read `status/0` passes it on.
  """
  def magic_dns_name(status \\ status()) do
    case named_status(status) do
      {:ok, %{"BackendState" => state}} when state != "Running" ->
        {:error, "Tailscale is not running on this machine. Run `tailscale up`."}

      {:ok, %{"Self" => self}} ->
        {:ok, dns_name(self)}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  The longest `publish_free/1` takes, in milliseconds, for a caller that waits on it: the
  first port's checks, then all of the second's.
  """
  def longest_ms do
    checks = 2 * timeout() + @alias_ms
    # `serve`, what it left behind when it hung, the probe, and taking the mapping down.
    made = serve_timeout() + timeout() + probe_ms() + @probe_last_ms + serve_timeout()
    2 * checks + made
  end

  # The machine as a published address needs it: its name, and its own tailnet address,
  # which reaches Serve even where the machine does not use MagicDNS itself. `TUN` is false
  # under userspace networking; a daemon too old to say is asked to reach itself.
  defp machine do
    with {:ok, %{"Self" => self} = status} <- named_status(status()),
         :ok <- https_on(self) do
      {:ok,
       %{
         name: dns_name(self),
         ip: List.first(self["TailscaleIPs"] || []),
         reaches_itself: status["TUN"] != false
       }}
    end
  end

  # With HTTPS certificates off, `tailscale serve --https` waits for someone to turn them
  # on. The daemon lists what the tailnet allows this machine, `https` among it; one too
  # old to list anything is left to try.
  defp https_on(%{"CapMap" => %{} = allowed}) when not is_map_key(allowed, "https"),
    do:
      {:error,
       "HTTPS is off for this tailnet, so Tailscale Serve cannot publish the MC. Turn on HTTPS Certificates in the DNS settings of the Tailscale admin console (https://login.tailscale.com/admin/dns), then try again."}

  defp https_on(_self), do: :ok

  defp dns_name(self), do: String.trim_trailing(self["DNSName"], ".")

  # The daemon's status, once it has this machine's name.
  defp named_status(read) do
    case read do
      {:ok, %{"Self" => %{"DNSName" => dns}} = status}
      when is_binary(dns) and dns not in ["", "."] ->
        {:ok, status}

      {:ok, _} ->
        {:error, "This machine has no MagicDNS name. Run `tailscale up` and enable MagicDNS."}

      {:error, :timed_out} ->
        {:error, timed_out("status")}

      {:error, :too_large} ->
        {:error, too_large("status")}

      :error ->
        {:error, "Could not talk to Tailscale. Is tailscaled running? Try `tailscale status`."}
    end
  end

  @doc """
  The local daemon's `tailscale status --json`: `{:ok, status}`, `{:error, :timed_out}`
  when it did not answer in time, `{:error, :too_large}` when its output passed
  `:tailscale_max_bytes`, or `:error` when Tailscale is absent, down or answered
  with something else.
  """
  @spec status() :: {:ok, term} | {:error, :timed_out | :too_large} | :error
  def status, do: run(["status", "--json"])

  @doc """
  Whether Tailscale answers SSH on this machine itself, with no SSH server. Its status does
  not say, and `tailscale down` leaves the setting on.
  """
  @spec ssh?() :: boolean
  def ssh? do
    case run(["debug", "prefs"]) do
      {:ok, %{"RunSSH" => true} = prefs} -> prefs["WantRunning"] != false
      _ -> false
    end
  end

  defp timed_out(what),
    do:
      "The Tailscale check timed out: `tailscale #{what}` did not answer within #{timeout()} ms. Is tailscaled stuck? Try `tailscale #{what}`."

  defp too_large(what),
    do:
      "The output of `tailscale #{what}` was too large to read (more than #{max_bytes()} bytes). Try `tailscale #{what}` to see why."

  # `{:ok, :made}` for a mapping made here, `{:ok, :found}` for one that was there.
  defp claim(name, port, target, expected, command_name) do
    case mapping(name, port) do
      {:error, _} = error -> error
      nil -> serve(name, port, target)
      ^target -> {:ok, :found}
      other -> check_existing(other, target, port, expected, command_name)
    end
  end

  @doc """
  The environment id an MC at `url` answers with at its well-known identity
  endpoint: a non-empty id, or nil when it answers with none (or not at all).
  The check of whose token a mapping or a link is minted for (`check_existing/5`,
  `HalC2.Pair`'s located id).
  """
  @spec environment_id_at(String.t() | nil) :: String.t() | nil
  def environment_id_at(url) do
    case descriptor_at(url) do
      {:ok, %{"environmentId" => id}} when is_binary(id) and id != "" -> id
      _ -> nil
    end
  end

  @doc """
  What answers for an MC at `url`: `{:ok, descriptor}`, `{:error, :not_an_mc}` when
  something else does, or `{:error, {:unreachable, reason}}`. `headers` and `http` go to
  `:httpc`, `http` with a `:timeout` of #{@alias_ms} ms unless it names one.
  """
  @spec descriptor_at(String.t() | nil, list, keyword) ::
          {:ok, map} | {:error, :not_an_mc | {:unreachable, term}}
  def descriptor_at(url, headers \\ [], http \\ [])

  def descriptor_at(url, headers, http) when is_binary(url) do
    request = {String.to_charlist(url <> "/.well-known/hal-c2/environment"), headers}
    # Left to itself, :httpc waits out a 503's Retry-After, which is past the timeout.
    http = Keyword.merge([timeout: @alias_ms, autoredirect: false, autoretry: 0], http)

    case :httpc.request(:get, request, http, [body_format: :binary], http_client()) do
      {:ok, {{_, 200, _}, _, body}} ->
        with {:ok, %{} = descriptor} <- JSON.decode(body),
             do: {:ok, descriptor},
             else: (_ -> {:error, :not_an_mc})

      # An MC whose store is migrating (`HalC2.Web.Starting`), or a proxy with none behind it.
      {:ok, {{_, 503, _}, _, _}} ->
        {:error, {:unreachable, :starting}}

      {:ok, _} ->
        {:error, :not_an_mc}

      {:error, reason} ->
        {:error, {:unreachable, reason}}
    end
  end

  def descriptor_at(_url, _headers, _http), do: {:error, {:unreachable, :no_address}}

  # A client profile that also reaches an MC bound to IPv6 only; the default does not.
  defp http_client do
    case :inets.start(:httpc, profile: __MODULE__) do
      {:ok, _} -> :ok = :httpc.set_options([ipfamily: :inet6fb4], __MODULE__)
      {:error, {:already_started, _}} -> :ok
    end

    __MODULE__
  end

  @doc "How long, in seconds, a published address has to answer."
  def probe_seconds, do: ceil(probe_ms() / 1_000)

  defp probe_ms, do: Keyword.get(stand_in(), :ms, @probe_ms)

  # Tests answer for the tailnet themselves (`HalC2.Test.TailnetFront`).
  defp stand_in, do: Application.get_env(:hal_c2, :tailscale_probe, [])

  # Whether the published address answers as the MC, as a device on the tailnet asks it:
  # by the name's own certificate. Asked again until the time is up only while nothing
  # answers, as Serve may still be starting or waiting for the certificate. The last word is
  # a connection of its own: one that hung since before the certificate came says nothing
  # of the address now, which someone else may have been given meanwhile.
  defp probe(machine, port, expected) do
    "https://" <> host = base_url(machine.name, port)
    {address, port} = stand_in()[:connect] || {machine.ip || machine.name, port}
    address = if String.contains?(address, ":"), do: "[#{address}]", else: address
    headers = [{~c"host", String.to_charlist(host)}, {~c"connection", ~c"close"}]

    ssl = [
      verify: :verify_peer,
      cacerts: stand_in()[:cacerts] || :public_key.cacerts_get(),
      server_name_indication: String.to_charlist(machine.name),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    ask = &descriptor_at("https://#{address}:#{port}", headers, timeout: &1, ssl: ssl)

    with {:error, {:unreachable, _}} <- probe_until(ask, expected, now() + probe_ms()),
         {:error, {:unreachable, reason}} <- ask_once(ask, expected, @probe_last_ms) do
      {:error,
       "nothing answered there within #{probe_seconds()} seconds (#{said(reason)}). A tailnet name's first certificate can take longer; try again in a minute."}
    else
      {:error, :not_this_mc} -> {:error, "what answers there is not this MC."}
      :ok -> :ok
    end
  end

  defp probe_until(ask, expected, deadline) do
    with {:error, {:unreachable, _}} = unreachable <-
           ask_once(ask, expected, max(deadline - now(), 1)) do
      if now() + @probe_again_ms < deadline do
        Process.sleep(@probe_again_ms)
        probe_until(ask, expected, deadline)
      else
        unreachable
      end
    end
  end

  defp ask_once(ask, expected, ms) do
    case ask.(ms) do
      {:ok, %{"environmentId" => ^expected}} when expected != "" -> :ok
      {:error, {:unreachable, _}} = unreachable -> unreachable
      _ -> {:error, :not_this_mc}
    end
  end

  defp said({:failed_connect, tried}), do: tried |> List.last() |> elem(2) |> said()
  defp said({:tls_alert, {alert, _}}), do: "TLS #{alert}"

  defp said(reason) when reason in [:econnrefused, :ehostunreach, :enetunreach, :nxdomain],
    do: to_string(:inet.format_error(reason))

  defp said(:starting), do: "it is not ready yet"
  defp said(reason), do: inspect(reason)

  defp now, do: System.monotonic_time(:millisecond)

  # What becomes of a mapping that does not answer, for the end of the message: one made
  # here is taken down, and one that was there is its owner's to remove.
  defp left(:made, port) do
    case cmd(off(port), timeout: serve_timeout(), output: :truncate) do
      {:ok, %{code: 0}} -> ""
      _ -> " It is still published; remove it with `#{shown(off(port))}`."
    end
  end

  defp left(:found, port),
    do:
      " Tailscale Serve already had this mapping; remove it with `#{shown(off(port))}` if you do not want it."

  # `--set-path=/` takes down the MC's own handler alone: without it `off` drops every
  # path served on the port.
  defp off(port), do: ["serve", "--https=#{port}", "--set-path=/", "off"]

  defp shown(args), do: "tailscale " <> Enum.join(args, " ")

  # Another target on the port: fine only if it is this very listener reached
  # under another loopback host, answering with the published environment's
  # id. Anything else — a non-loopback target, another port, a forwarder — is
  # refused without trusting its self-reported id: that id is served
  # unauthenticated, so a match is a sanity check, not proof of whose mapping
  # it is. An expected id of "" (a located MC whose id could be neither read
  # nor asked for) matches nothing — notably not a target in the same degraded
  # state answering "": the mapping is refused, not blessed.
  # Neither branch probed its target, so it may front anything at all: the
  # message does not claim a HAL-C2 server.
  defp unverified(port, command_name),
    do:
      "Tailscale Serve on HTTPS port #{port} already fronts something whose identity could not be verified as this one. #{port_hint(command_name)}"

  defp check_existing(other, target, port, expected, command_name) do
    cond do
      not loopback_alias?(other, target) ->
        # Not probed (its self-reported id is not trusted), so do not claim
        # it fronts a different server: it may front this very MC under a
        # non-loopback address, or nothing HAL-C2 at all.
        {:taken, unverified(port, command_name)}

      expected == "" ->
        {:taken, unverified(port, command_name)}

      true ->
        case environment_id_at(other) do
          ^expected ->
            {:ok, :found}

          nil ->
            occupied(port, command_name)

          _ ->
            {:taken,
             "Tailscale Serve on HTTPS port #{port} already fronts a different HAL-C2 server. #{port_hint(command_name)}"}
        end
    end
  end

  # The MC must listen on loopback itself: an MC bound to one other address is not what
  # answers on the same port of 127.0.0.1.
  defp loopback_alias?(other, target) do
    with %URI{host: host, port: port} when is_binary(host) <- URI.parse(other),
         %URI{host: own, port: ^port} <- URI.parse(target) do
      loopback_host?(host) and loopback_host?(own)
    else
      _ -> false
    end
  end

  defp loopback_host?("localhost"), do: true

  defp loopback_host?(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, {127, _, _, _}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      _ -> false
    end
  end

  defp occupied(port, command_name),
    do:
      {:taken,
       "HTTPS port #{port} on the tailnet already serves something that is not a HAL-C2 server. #{port_hint(command_name)}"}

  defp port_hint(nil), do: "Publish this one on another Tailscale Serve port."

  defp port_hint(command_name),
    do: "Pass --tailscale-serve-port to `#{command_name}` to publish this one on another port."

  # What Serve maps the port's root to: a target, nil when free, or an error. A root that
  # serves files or text is a target nothing matches, so it is left alone.
  defp mapping(name, port) do
    case run(["serve", "status", "--json"]) do
      {:ok, %{"Web" => %{} = web}} ->
        case get_in(web, ["#{name}:#{port}", "Handlers", "/"]) do
          nil -> nil
          handler -> handler["Proxy"] || ""
        end

      {:ok, _} ->
        nil

      {:error, :timed_out} ->
        {:error, timed_out("serve status")}

      {:error, :too_large} ->
        {:error, too_large("serve status")}

      :error ->
        {:error,
         "Could not read what Tailscale Serve already publishes. Try `tailscale serve status`."}
    end
  end

  # Its summary is read to the end but not kept past the limit: only a failure's is shown.
  # One stopped for taking too long may have made the mapping first, which then stands or
  # is taken down as any other made here.
  defp serve(name, port, target) do
    args = ["serve", "--bg", "--https=#{port}", target]

    failed =
      "Tailscale could not publish this MC on HTTPS port #{port}. Run `#{shown(args)}` by hand to see why.\n"

    case cmd(args, timeout: serve_timeout(), output: :truncate) do
      {:ok, %{code: 0}} ->
        {:ok, :made}

      {:ok, %{stdout: out, stderr: err}} ->
        {:error, loopback_only(target, out <> err) || failed <> out <> err}

      {:error, {reason, message}} ->
        if reason == :timed_out and mapping(name, port) == target,
          do: {:ok, :made},
          else: {:error, failed <> message}
    end
  end

  # Tailscale's macOS apps, and a tailscaled that cannot mark its own traffic, proxy to
  # loopback alone, and say so without naming what to do.
  defp loopback_only(target, said) do
    host = URI.parse(target).host

    if said =~ ~r/support connecting to remote destinations/i and not loopback_host?(host),
      do:
        "Tailscale on this machine can only publish an MC that listens on loopback, and this one is bound to #{host}. " <>
          "Start it with HAL_C2_MC_HOST=127.0.0.1 (this machine and Tailscale only) or HAL_C2_MC_HOST=0.0.0.0 (every network too), then try again."
  end

  defp serve_timeout,
    do: Application.get_env(:hal_c2, :tailscale_serve_timeout_ms, @serve_timeout_ms)

  defp run(args) do
    case cmd(args, timeout: timeout(), max_bytes: max_bytes()) do
      {:ok, %{code: 0, stdout: json}} ->
        case JSON.decode(json) do
          {:ok, decoded} -> {:ok, decoded}
          _ -> :error
        end

      {:error, {:timed_out, _}} ->
        {:error, :timed_out}

      {:error, {:output_limit, _}} ->
        {:error, :too_large}

      _ ->
        :error
    end
  end

  defp cmd(args, opts) do
    [exe | pre] = Application.get_env(:hal_c2, :tailscale_command, ["tailscale"])
    HalC2.Command.run(exe, pre ++ args, opts)
  end

  defp max_bytes, do: Application.get_env(:hal_c2, :tailscale_max_bytes, @max_status_bytes)

  defp timeout, do: Application.get_env(:hal_c2, :tailscale_timeout_ms, @timeout_ms)
end
