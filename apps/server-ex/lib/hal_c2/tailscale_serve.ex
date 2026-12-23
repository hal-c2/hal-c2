defmodule HalC2.TailscaleServe do
  @moduledoc """
  Publishes this MC over Tailscale Serve HTTPS for `pair --tailscale` (`HalC2.Pair`): the
  machine's MagicDNS name fronts the address the MC listens on, and tailscaled keeps the
  mapping across MC restarts.

  An address is only handed out once it has answered over HTTPS with the published MC's
  own descriptor (`probe/3`). Tailscale gets the name's certificate while the first
  connection waits, so that may take a while: `probe_seconds/0` at most.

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
      case probe(machine, port, expected) do
        :ok ->
          {:ok, base_url(machine.name, port)}

        {:error, reason} ->
          kept = if claim == :made, do: take_down(port), else: ""
          {:error, unanswered(base_url(machine.name, port), reason) <> kept}
      end
    end
  end

  @doc "`https://<name>`, with the port unless it is 443."
  def base_url(name, @default_port), do: "https://#{name}"
  def base_url(name, port), do: "https://#{name}:#{port}"

  @doc "This machine's MagicDNS name, `{:ok, name}` or `{:error, message}`."
  def magic_dns_name, do: with({:ok, self} <- self_status(), do: {:ok, dns_name(self)})

  # The machine as a published address needs it: its name, and its own tailnet address,
  # which reaches Serve even where the machine does not use MagicDNS itself.
  defp machine do
    with {:ok, self} <- self_status(),
         :ok <- https_on(self),
         do: {:ok, %{name: dns_name(self), ip: List.first(self["TailscaleIPs"] || [])}}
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

  defp self_status do
    case status() do
      {:ok, %{"Self" => %{"DNSName" => dns} = self}}
      when is_binary(dns) and dns not in ["", "."] ->
        {:ok, self}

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
      nil -> serve(port, target)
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
  `:httpc`, `http` with a `:timeout` of 2 s unless it names one.
  """
  @spec descriptor_at(String.t() | nil, list, keyword) ::
          {:ok, map} | {:error, :not_an_mc | {:unreachable, term}}
  def descriptor_at(url, headers \\ [], http \\ [])

  def descriptor_at(url, headers, http) when is_binary(url) do
    request = {String.to_charlist(url <> "/.well-known/hal-c2/environment"), headers}
    http = Keyword.merge([timeout: 2_000, autoredirect: false], http)

    case :httpc.request(:get, request, http, [body_format: :binary], http_client()) do
      {:ok, {{_, 200, _}, _, body}} ->
        with {:ok, %{} = descriptor} <- JSON.decode(body),
             do: {:ok, descriptor},
             else: (_ -> {:error, :not_an_mc})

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
  # answers, as Serve may still be starting or waiting for the certificate.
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
    probe_until(ask, expected, now() + probe_ms())
  end

  defp probe_until(ask, expected, deadline) do
    case ask.(max(deadline - now(), 1)) do
      {:ok, %{"environmentId" => ^expected}} when expected != "" ->
        :ok

      {:error, {:unreachable, reason}} ->
        if now() + @probe_again_ms < deadline do
          Process.sleep(@probe_again_ms)
          probe_until(ask, expected, deadline)
        else
          {:error,
           "nothing answered there within #{probe_seconds()} seconds (#{said(reason)}). A tailnet name's first certificate can take longer; try again in a minute."}
        end

      _ ->
        {:error, "what answers there is not this MC."}
    end
  end

  defp said({:failed_connect, tried}), do: tried |> List.last() |> elem(2) |> said()
  defp said({:tls_alert, {alert, _}}), do: "TLS #{alert}"

  defp said(reason) when reason in [:econnrefused, :ehostunreach, :enetunreach, :nxdomain],
    do: to_string(:inet.format_error(reason))

  defp said(reason), do: inspect(reason)

  defp now, do: System.monotonic_time(:millisecond)

  defp unanswered(base, reason),
    do: "This MC cannot be reached over Tailscale at #{base}: #{reason}"

  # `--set-path=/` takes down the MC's own handler alone: without it `off` drops every
  # path served on the port.
  defp take_down(port) do
    args = ["serve", "--https=#{port}", "--set-path=/", "off"]

    case cmd(args, timeout: serve_timeout(), output: :truncate) do
      {:ok, %{code: 0}} -> ""
      _ -> " It is still published; remove it with `tailscale #{Enum.join(args, " ")}`."
    end
  end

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
  defp serve(port, target) do
    args = ["serve", "--bg", "--https=#{port}", target]

    failed =
      "Tailscale could not publish this MC on HTTPS port #{port}. Run `tailscale #{Enum.join(args, " ")}` by hand to see why.\n"

    case cmd(args, timeout: serve_timeout(), output: :truncate) do
      {:ok, %{code: 0}} -> {:ok, :made}
      {:ok, %{stdout: out, stderr: err}} -> {:error, failed <> out <> err}
      {:error, {_reason, message}} -> {:error, failed <> message}
    end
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
