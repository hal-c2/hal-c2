defmodule HalC2.Pair do
  @moduledoc """
  `mix hal_c2.pair` and `bin/hal-c2-service pair`: mints a pairing token (valid 5
  minutes, single use) and prints the URL a client opens or pastes to pair with this
  MC.

      pair [BASE_URL] [--ttl 1h] [--label "Ana's phone"] [--json]
      pair --tailscale [--tailscale-serve-port PORT]
      pair --release [BASE_URL | --tailscale]

  `BASE_URL` is an http or https address with a host and no credentials, query or
  fragment, and defaults to the MC's own address (`HalC2.Web.base_url/0`), such as
  `http://127.0.0.1:3790` for the installed MC (`:3780` for one run from a checkout), or
  the LAN or tailnet address it was bound to.

  The link lasts five minutes unless `--ttl` gives another life (`90s`, `30m`, `1h`, `2d`);
  `--label` names it in Settings › Connections. The readable output is the link, then
  when it expires as an ISO 8601 time; `--json` prints only a JSON document with the
  link's `id`, `label`, `token`, `scopes` and `expiresAt`.

  From a checkout with no HAL-C2 home configured it pairs with the MC that is running,
  whether that is the installed one or a development one (`HalC2.RuntimeRecord.locate/2`).
  When both run, that is the one of the profile the command was run from, so a checkout
  pairs with its own; `--release` pairs with the installed MC instead. The installed
  MC's own command (`hal-c2-service pair`) is always the installed profile's: it never
  pairs with a development MC, and fails when the installed one is not running. An
  installed MC started with `HAL_C2_HOME` or `HAL_C2_MC_HOME` is paired with by the
  same variables on this command, from a checkout too, though a checkout's own MC
  ignores `HAL_C2_HOME` (config/runtime.exs).

  `--tailscale` publishes the MC over Tailscale Serve HTTPS (port 443 unless
  `--tailscale-serve-port` names another, 1 to 65535) and pairs through the machine's
  tailnet name; it takes no BASE_URL. The mapping stays in tailscaled across restarts; a port that already serves
  something else is left alone.

  Runs in a release (`eval`), where Mix does not exist: the Mix task only prints.
  """

  @doc "Runs the command and prints its outcome; exits 1 on failure."
  def main(args) do
    case command(args) do
      {:ok, lines} ->
        Enum.each(lines, &IO.puts/1)

      {:error, message} ->
        IO.puts(:stderr, message)
        System.halt(1)
    end
  end

  @doc "The command as `{:ok, lines}` (the link first) or `{:error, message}`."
  def command(args) do
    with {:ok, args} <- HalC2.Paths.take_home_flags(args), do: pair(args)
  end

  defp pair(args) do
    # Only what the store and the Tailscale check need (`:ssl` so an https
    # identity probe can succeed from a release `eval`). Starting `:hal_c2`
    # itself would bind the MC's port inside this `eval`.
    {:ok, _} = Application.ensure_all_started([:exqlite, :inets, :ssl])

    {opts, rest, invalid} =
      OptionParser.parse(args,
        strict: [
          release: :boolean,
          tailscale: :boolean,
          tailscale_serve_port: :integer,
          ttl: :string,
          label: :string,
          json: :boolean
        ]
      )

    with :ok <- check_options(invalid, rest, opts),
         {:ok, located} <- locate(opts[:release]) do
      # The located MC's store takes the token. The app env is left alone, so a caller
      # in a running MC keeps its own home.
      {home, running} = located || {Application.get_env(:hal_c2, :home), nil}
      port = (running && running["port"]) || Application.get_env(:hal_c2, :port, 3780)
      serve_port = opts[:tailscale_serve_port] || HalC2.TailscaleServe.default_port()

      dirs = HalC2.Paths.mc_dirs(home, System.get_env(), HalC2.Paths.user_home())

      with {:ok, base} <- base(opts[:tailscale], port, serve_port, rest, running, dirs),
           {:ok, minted} <- mint_for(opts, serve_port, dirs, running) do
        # The token rides in the fragment, which a browser never sends: the address a
        # server, proxy or log sees holds no credential (`HalC2.Web.Router`'s `/pair`).
        link = "#{String.trim_trailing(base, "/")}/pair#token=#{minted["credential"]}"

        cond do
          opts[:json] ->
            {:ok, [JSON.encode!(listing(minted))]}

          opts[:tailscale] ->
            {:ok,
             [
               link,
               "Expires #{minted["expiresAt"]}",
               "Tailscale Serve maps #{base} to this MC and keeps it across restarts. Remove it with `tailscale serve --https=#{serve_port} off`."
             ]}

          true ->
            {:ok, [link, "Expires #{minted["expiresAt"]}"]}
        end
      end
    end
  end

  # A store that cannot be made or opened (locked, corrupt, unwritable) is a
  # one-line refusal like every other failure of this command, not a stack
  # trace out of a release `eval` — after a `--tailscale` publish it would
  # also leave the Serve mapping behind unexplained.
  # A `--tailscale` mint failure happens after `publish/3` made or reused the
  # Serve mapping (it does not say which): the refusal names the mapping and
  # how to undo it, without claiming this call made it.
  defp mint_for(opts, serve_port, dirs, running) do
    tailscale = opts[:tailscale]

    case mint(opts, dirs, running) do
      {:error, message} when tailscale ->
        {:error,
         message <>
           " Tailscale Serve on HTTPS port #{serve_port} maps to this MC and stays published; remove it with `tailscale serve --https=#{serve_port} off` if you do not want it."}

      result ->
        result
    end
  end

  defp listing(minted) do
    %{
      "id" => minted["id"],
      "label" => minted["label"],
      "token" => minted["credential"],
      "scopes" => minted["scopes"],
      "expiresAt" => minted["expiresAt"]
    }
  end

  defp mint(opts, dirs, running) do
    with {:ok, ttl_ms} <- ttl(opts[:ttl]) do
      # Minting ahead of a first start: the store's directory may not be there yet.
      if running == nil, do: HalC2.Paths.ensure!(dirs)

      {:ok,
       HalC2.Auth.mint_pairing_link(Path.join(dirs.data, "hal-c2.sqlite"),
         ttl_ms: ttl_ms,
         label: opts[:label]
       )}
    end
  rescue
    error ->
      {:error, "Could not create a pairing token in #{dirs.data}: #{Exception.message(error)}"}
  end

  # `90s`, `30m`, `1h`, `2d`: how long the link lasts.
  defp ttl(nil), do: {:ok, nil}

  defp ttl(text) do
    case Regex.run(~r/^(\d{1,6})([smhd])$/, text) do
      [_, count, unit] when count != "" ->
        case String.to_integer(count) do
          0 -> ttl_error(text)
          n -> {:ok, n * %{"s" => 1, "m" => 60, "h" => 3600, "d" => 86_400}[unit] * 1000}
        end

      _ ->
        ttl_error(text)
    end
  end

  defp ttl_error(text),
    do:
      {:error,
       "`--ttl` is a count and a unit, such as 90s, 30m, 1h or 2d, not #{printable(text)}"}

  @doc """
  What to run to pair a client with this MC, for a message that tells the operator:
  the release's command when this MC is one, the Mix task from a checkout.
  """
  def command_name,
    do: if(HalC2.Upgrade.release_root(), do: "hal-c2-service pair", else: "mix hal_c2.pair")

  @doc """
  The line that pairs a client with the MC of `home`, ready to paste into a terminal: the
  release's own program by its path, or the Mix task from this checkout, with the flags
  that name `home` (`HalC2.Paths.home_args/1`). The flags matter from another checkout
  or worktree, whose Mix task would otherwise pair with its own home (upstream #31543).
  """
  def command_line(home) do
    program =
      case HalC2.Upgrade.release_root() do
        nil -> "cd #{shell_word(File.cwd!())} && mix hal_c2.pair"
        root -> shell_word(Path.join([root, "bin", "hal-c2-service"])) <> " pair"
      end

    Enum.join([program | Enum.map(HalC2.Paths.home_args(home), &shell_word/1)], " ")
  end

  # The link is the address with `/pair#token=` after it, so an address with its own query or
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
  defp base_url?(url) do
    case URI.new(url) do
      {:ok,
       %URI{scheme: scheme, host: host, port: port, userinfo: nil, query: nil, fragment: nil}}
      when scheme in ["http", "https"] and host not in [nil, ""] and port in 1..65_535 ->
        host_ok?(host) and
          not String.match?(url, ~r/\s/u) and
          not String.match?(url, ~r/%(?![0-9A-Fa-f]{2})/) and
          not String.match?(url, ~r{://[^/?#]*:(?:$|[/?#])})

      _ ->
        false
    end
  rescue
    # Not UTF-8 (reachable from an Elixir caller, if not a terminal): an
    # address this command refuses, not a crash.
    ArgumentError -> false
    FunctionClauseError -> false
  end

  defp host_ok?(host) do
    String.match?(host, ~r/^[A-Za-z0-9.\-]+$/) or
      match?({:ok, _}, :inet.parse_address(String.to_charlist(host)))
  end

  # A refused address is echoed rebuilt from its parsed form, without its
  # credentials, query or fragment (a pasted pairing link carries a live token
  # in those): the message lands in logs and script output. An address with no
  # parseable authority — scheme-less credentials, say — is not echoed at all,
  # as the raw text is exactly what must not be printed.
  defp redacted(url) do
    case URI.new(url) do
      {:ok, %URI{host: host} = uri} when is_binary(host) and host != "" ->
        URI.to_string(%{uri | userinfo: uri.userinfo && "redacted", query: nil, fragment: nil})

      _ ->
        "(withheld)"
    end
  rescue
    ArgumentError -> "(withheld)"
    FunctionClauseError -> "(withheld)"
  end

  defp check_options([], [_, _ | _], _opts),
    do: {:error, "`#{command_name()}` takes at most one BASE_URL"}

  defp check_options([], rest, opts) do
    port = opts[:tailscale_serve_port]

    cond do
      rest != [] and opts[:tailscale] ->
        {:error,
         "`#{command_name()} --tailscale` pairs through the tailnet name; it takes no BASE_URL"}

      match?([_], rest) and not base_url?(hd(rest)) ->
        {:error,
         "BASE_URL must be an http or https address with a host, a port from 1 to 65535 if any, and no credentials, spaces, query or fragment, such as http://127.0.0.1:3780, not #{redacted(hd(rest))}"}

      port && !opts[:tailscale] ->
        {:error, "`--tailscale-serve-port` only applies with `--tailscale`"}

      port && port not in 1..65_535 ->
        {:error, "`--tailscale-serve-port` must be a port from 1 to 65535, not #{port}"}

      true ->
        :ok
    end
  end

  defp check_options(invalid, _rest, _opts) do
    options =
      Enum.map_join(invalid, ", ", fn
        {option, nil} -> printable(option)
        {option, value} -> "#{printable(option)}=#{printable(value)}"
      end)

    {:error, "Not an option of `#{command_name()}`, or given a bad value: #{options}"}
  end

  # Error text is where untrusted paste-ins get reflected, so it is
  # printable-only everywhere, the way `redacted/1` keeps refused addresses
  # from echoing credentials or raw escapes.
  defp printable(text), do: String.replace(text, ~r/[^\x20-\x7E]/, "?")

  # With no home configured, a checkout pairs with the MC that is running, in the
  # installed profile or the development one: its store takes the token and its
  # address goes in the link. `--release` names the installed one outright, and a release
  # is the installed profile, so its own command never looks at a development MC. A
  # chosen home (`HAL_C2_HOME`, `HAL_C2_MC_HOME`) is one MC's own: the release and
  # `--release` pair with the MC of that home, and fail when it is not running rather than
  # mint into a store nothing serves.
  defp locate(release) do
    home = Application.get_env(:hal_c2, :home)
    installed = installed_home(home)

    if release == true or HalC2.Upgrade.release_root() do
      installed(installed)
    else
      # Deliberate asymmetry with `installed/1`: the checkout path trusts a
      # located record on pid liveness alone, because minting ahead of a
      # first start (no record at all) is a supported use here — a merely
      # dead origin is recoverable by starting that MC, and no token is
      # printed at a *checked* wrong origin. The release/`--release` path
      # instead must never pair with the wrong MC, so it identity-probes.
      {:ok, HalC2.RuntimeRecord.locate(home, installed)}
    end
  rescue
    # Unknown is not "not running": minting into a store that may be served by a
    # different MC than the one a tool would then reach.
    error in HalC2.RuntimeRecord.Unreadable -> {:error, Exception.message(error)}
  end

  # The home the installed MC runs with in this environment: the `:home` a release or
  # `HAL_C2_MC_HOME` gave this command, else a `HAL_C2_HOME` root, which config/runtime.exs
  # applies to a release only, so a checkout's `:dev` does not carry it.
  defp installed_home(home) when home not in [nil, :dev], do: home

  defp installed_home(_home) do
    root = System.get_env("HAL_C2_HOME")
    if root && HalC2.Paths.root?(root, :root, HalC2.Paths.user_home()), do: {:root, root}
  end

  defp installed(home) do
    case HalC2.RuntimeRecord.running(home) do
      nil ->
        {:error, not_running(home)}

      record ->
        # Pid liveness alone blesses a stale record whose pid was recycled:
        # the record's origin must also answer as an MC before a token is
        # minted into a link nothing HAL-C2 serves.
        if HalC2.TailscaleServe.environment_id_at(record["origin"]),
          do: {:ok, {home, record}},
          else: {:error, not_running(home)}
    end
  end

  # "Leave --release out" only helps when no home was chosen: a chosen home is one MC's
  # own, and a checkout's other MC is not it.
  defp not_running(nil) do
    if HalC2.Upgrade.release_root(),
      do: "The installed MC is not running. Start it, then run `#{command_name()}` again.",
      else:
        "The installed MC is not running. Start it, or leave --release out to pair with the MC this checkout runs."
  end

  # The command to start is the one that names the same home, so following it pairs
  # with what it starts (upstream #30689: one that used the default home failed the
  # same way).
  defp not_running({kind, dir}) when kind in [:root, :mc] do
    var = if kind == :root, do: "HAL_C2_HOME", else: "HAL_C2_MC_HOME"

    "No running server was found for the HAL-C2 home #{printable(dir)}. " <>
      "Start one with `#{var}=#{shell_word(dir)} hal-c2-service`, " <>
      "then run `#{command_name()}` again."
  end

  defp not_running(_home),
    do:
      "The installed MC is not running at the home HAL_C2_HOME or HAL_C2_MC_HOME names. Start it, then run `#{command_name()}` again."

  @doc """
  A path or link as one shell word that names the same bytes, for a command the user is
  shown: quoted as it is while it prints as it is, else `$'...'` with every other byte
  escaped, so a control or format character in a home neither reaches the terminal nor
  names another directory (as `printable/1`'s `?` would).
  """
  def shell_word(text) do
    cond do
      text =~ ~r{\A[A-Za-z0-9_@%+=:,./-]+\z} ->
        text

      String.valid?(text) and not (text =~ ~r/\p{C}/u) ->
        "'" <> String.replace(text, "'", "'\\''") <> "'"

      true ->
        "$'" <> for(<<byte <- text>>, into: "", do: escaped(byte)) <> "'"
    end
  end

  defp escaped(byte) when byte in 0x20..0x7E and byte not in [?', ?\\], do: <<byte>>
  defp escaped(byte), do: "\\x" <> Base.encode16(<<byte>>, case: :lower)

  defp base(true, port, serve_port, _rest, running, dirs),
    do: HalC2.TailscaleServe.publish(port, serve_port, located_id(dirs, running), command_name())

  defp base(_, port, _serve_port, rest, running, _dirs),
    do: {:ok, List.first(rest) || reachable_origin(port, running)}

  # The address a device reaches the paired MC at when none was named. An MC
  # listening on every interface records a loopback origin no other device can
  # use, so the machine's network address serves instead.
  defp reachable_origin(port, running) do
    # A running MC's record names its bind only when one was set (the default is
    # loopback); this tool's own setting describes no other MC.
    bind = if running, do: running["host"], else: Application.get_env(:hal_c2, :host)
    ip = bind in ["0.0.0.0", "::"] && HalC2.Web.network_ip(HalC2.Web.interfaces())

    if ip,
      do: "http://#{ip}:#{port}",
      else: (running && running["origin"]) || HalC2.Web.base_url()
  end

  # The located MC's environment id, for the Tailscale Serve check: read from its
  # home, or asked of the MC itself at its recorded origin. Never
  # `HalC2.Environment.id/0`: that is the *caller's* home's identity (and makes
  # and caches it), which is another MC when pairing across profiles — the check
  # would then bless a mapping that fronts the caller's MC and refuse the located
  # one's own. Nil only when no MC was located: the MC being paired is then this
  # command's own home, whose identity is the caller's to name. A located MC
  # whose id can be neither read nor asked for matches nothing (""), so an
  # existing mapping to it under another address is refused, not blessed against
  # the wrong identity.
  defp located_id(dirs, running) do
    file_id =
      case File.read(Path.join(dirs.data, "environment-id")) do
        {:ok, id} -> String.trim(id)
        _ -> ""
      end

    cond do
      file_id != "" -> file_id
      running == nil -> nil
      true -> HalC2.TailscaleServe.environment_id_at(running["origin"]) || ""
    end
  end
end
