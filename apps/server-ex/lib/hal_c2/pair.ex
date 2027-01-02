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
  `--label` names it in Settings › Connections. `--json` prints only a JSON document with
  the link's `id`, `label`, `token`, `scopes` and `expiresAt`.

  On a terminal the output is the link, when it expires as an ISO 8601 time, its code to
  type and a QR code to scan. A script that captures standard output gets the link alone:
  the rest goes to standard error, without the two codes, since standard error often ends
  up in a log (`show/2`).

  An MC on another orchestration protocol is refused before anything is written, with the
  command that pairs with it: the one it left in its runtime record. So is one whose store
  this version would have to change first (`HalC2.StoreGuard`).

  From a checkout with no HAL-C2 home configured it pairs with the MC that is running,
  whether that is the installed one or a development one (`HalC2.RuntimeRecord.locate/2`).
  When both run, that is the one of the profile the command was run from, so a checkout
  pairs with its own; `--release` pairs with the installed MC instead. The installed
  MC's own command (`hal-c2-service pair`) is always the installed profile's: it never
  pairs with a development MC, and fails when the installed one is not running. One that
  is still starting, or that the desktop app stopped to install an update, is waited for
  (two minutes at most): someone who connects over SSH meanwhile gets that MC, and this
  command never starts one. An
  installed MC started with `HAL_C2_HOME` or `HAL_C2_MC_HOME` is paired with by the
  same variables on this command, from a checkout too, though a checkout's own MC
  ignores `HAL_C2_HOME` (config/runtime.exs).

  `--tailscale` publishes the MC over Tailscale Serve HTTPS (port 443 unless
  `--tailscale-serve-port` names another, 1 to 65535) and pairs through the machine's
  tailnet name; it takes no BASE_URL. The link is only made once that name answers as the
  MC (`HalC2.TailscaleServe`), so the MC must be running. The mapping stays in tailscaled
  across restarts; a port that already serves something else is left alone.

  Where the machine's policy lets no other device connect, it makes no link
  (`allowed/0`).

  Runs in a release (`eval`), where Mix does not exist: the Mix task only prints.
  """

  @doc "Runs the command and prints its outcome; exits 1 on failure."
  def main(args) do
    case logging_to_stderr(fn -> command(args) end) do
      {:ok, lines} ->
        for {device, text} <- show(lines, columns()), do: IO.puts(device, text)

      {:error, message} ->
        IO.puts(:stderr, message)
        System.halt(1)
    end
  end

  @doc "Runs `fun` with log lines kept off standard output, which belongs to the link."
  def logging_to_stderr(fun) do
    with {:ok, %{module: :logger_std_h, config: %{type: :standard_io}} = handler} <-
           :logger.get_handler_config(:default) do
      put_handler(%{handler | config: %{type: :standard_error}})

      try do
        fun.()
      after
        put_handler(%{handler | config: %{type: :standard_io}})
      end
    else
      _ -> fun.()
    end
  end

  @doc """
  Runs `fun` for output a script reads: log lines kept off standard output, and only
  errors logged at all (upstream #30898).
  """
  def logging_errors_only(fun) do
    level = Logger.level()
    Logger.configure(level: :error)

    try do
      logging_to_stderr(fun)
    after
      Logger.configure(level: level)
    end
  end

  # A handler's output cannot be changed while it is installed.
  defp put_handler(handler) do
    :ok = :logger.remove_handler(:default)
    :ok = :logger.add_handler(:default, :logger_std_h, handler)
  end

  @doc """
  The width of the terminal standard output is, or nil when it is none: a file, a pipe or
  a script's `$(...)`. `config :hal_c2, pair_columns:` stands in for it in tests.
  """
  def columns do
    case Application.get_env(:hal_c2, :pair_columns, :detect) do
      :detect ->
        with true <- :io.getopts()[:stdout] == true,
             {:ok, columns} <- :io.columns(),
             do: columns,
             else: (_ -> nil)

      columns ->
        columns
    end
  end

  @doc """
  What `lines` of `command/1` print as, `[{:stdio | :stderr, text}]`, on a terminal
  `columns` wide or, for nil, where standard output is captured.
  """
  def show([first | notes], nil), do: [{:stdio, first} | Enum.map(notes, &{:stderr, &1})]

  def show([first | _] = lines, columns) do
    # A JSON document may hold a link's text in its label, so it is told by how it starts.
    codes =
      case first do
        "{" <> _json ->
          []

        link ->
          [_base, token] = String.split(link, "/pair#token=")
          ["Pairing code #{token}", scannable(link, columns)]
      end

    Enum.map(lines ++ codes, &{:stdio, &1})
  end

  # A code wider than the window would wrap into something no camera reads.
  defp scannable(link, columns) do
    case HalC2.QrCode.draw(link) do
      {:ok, width, _drawn} when width > columns ->
        "The link's QR code is #{width} columns wide and this window #{columns}. Widen the window and run the command again to scan it."

      {:ok, _width, drawn} ->
        drawn

      {:error, :too_long} ->
        "The link is too long for a QR code."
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

    with :ok <- allowed(),
         :ok <- check_options(invalid, rest, opts),
         {:ok, located} <- locate(opts[:release]),
         :ok <- same_protocol(located),
         :ok <- running_to_publish(located, opts[:tailscale]) do
      # The located MC's store takes the token. The app env is left alone, so a caller
      # in a running MC keeps its own home.
      {home, running} = located || {Application.get_env(:hal_c2, :home), nil}
      port = (running && running["port"]) || Application.get_env(:hal_c2, :port, 3780)
      serve_port = opts[:tailscale_serve_port] || HalC2.TailscaleServe.default_port()

      dirs = HalC2.Paths.mc_dirs(home, System.get_env(), HalC2.Paths.user_home())

      with {:ok, base} <- base(opts[:tailscale], port, serve_port, rest, running, dirs),
           {:ok, minted} <- mint_for(opts, serve_port, dirs, home, running) do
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

  @doc """
  Whether a command beside the MC may hand out access to it, by the machine's policy as it
  is now: `:ok` or `{:error, message}`, one that cannot be read included.
  """
  @spec allowed() :: :ok | {:error, String.t()}
  def allowed do
    with {:ok, policy} <- HalC2.ManagedPolicy.read(),
         refusal when is_binary(refusal) <- HalC2.ManagedPolicy.Limits.remote_refusal(policy) do
      {:error, refusal}
    else
      nil -> :ok
      {:error, _message} = error -> error
    end
  end

  # An MC of another protocol may keep its tokens otherwise and pairs only clients of its
  # own, so nothing is minted for it. One that does not answer says nothing either way.
  defp same_protocol({home, %{"origin" => origin} = running}) do
    own = HalC2.Environment.protocol()

    case HalC2.TailscaleServe.descriptor_at(origin) do
      {:ok, %{"orchestrationProtocolVersion" => theirs}} when theirs != own ->
        {:error,
         "The MC at #{printable(origin)} speaks protocol #{inspect(theirs)}, and this command protocol #{own}. #{advice(running, home)}"}

      _ ->
        :ok
    end
  end

  defp same_protocol(nil), do: :ok

  # The MC knows how it was started. One from before MCs said so gets its own version's
  # command by name: this one would only be refused again.
  defp advice(running, home) do
    command = running["pairCommand"]

    if is_binary(command) and shown_as_is?(command) do
      "Pair with it by running `#{command}`."
    else
      program = if home == :dev, do: "mix hal_c2.pair", else: "hal-c2-service pair"
      args = Enum.map_join(HalC2.Paths.home_args(home), &(" " <> shell_word(&1)))
      "Pair with it from the HAL-C2 version it runs: `#{program}#{args}`."
    end
  end

  defp running_to_publish(nil, true),
    do:
      {:error,
       "No MC is running, so there is nothing to publish over Tailscale. Start it, then run `#{command_name()} --tailscale` again."}

  defp running_to_publish(_located, _tailscale), do: :ok

  # A store that cannot be made or opened (locked, corrupt, unwritable) is a
  # one-line refusal like every other failure of this command, not a stack
  # trace out of a release `eval` — after a `--tailscale` publish it would
  # also leave the Serve mapping behind unexplained.
  # A `--tailscale` mint failure happens after `publish/3` made or reused the
  # Serve mapping (it does not say which): the refusal names the mapping and
  # how to undo it, without claiming this call made it.
  defp mint_for(opts, serve_port, dirs, home, running) do
    tailscale = opts[:tailscale]

    case mint(opts, dirs, home, running) do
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

  defp mint(opts, dirs, home, running) do
    with {:ok, ttl_ms} <- ttl(opts[:ttl]) do
      # Minting ahead of a first start: the store's directory may not be there yet.
      if running == nil, do: HalC2.Paths.ensure!(dirs)

      store = Path.join(dirs.data, "hal-c2.sqlite")
      mint = fn -> HalC2.Auth.mint_pairing_link(store, ttl_ms: ttl_ms, label: opts[:label]) end

      case HalC2.StoreGuard.rows(store, &HalC2.Auth.ensure_schema/1, mint) do
        {:refused, message} when running == nil -> {:error, message}
        {:refused, message} -> {:error, "#{message} #{advice(running, home)}"}
        minted -> {:ok, minted}
      end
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
  release's own program by its path, or this checkout's Mix task (through mise when that
  started this MC, as the operator's shell may have no `mix`), with the flags
  that name `home` (`HalC2.Paths.home_args/1`). The flags matter from another checkout
  or worktree, whose Mix task would otherwise pair with its own home (upstream #31543).
  """
  def command_line(home) do
    program =
      case {HalC2.Upgrade.release_root(), System.get_env("MISE_TASK_NAME")} do
        {nil, "mc"} -> "mise run -C #{shell_word(File.cwd!())} mc:pair"
        {nil, _} -> "cd #{shell_word(File.cwd!())} && mix hal_c2.pair"
        {root, _} -> shell_word(Path.join([root, "bin", "hal-c2-service"])) <> " pair"
      end

    Enum.join([program | Enum.map(HalC2.Paths.home_args(home), &shell_word/1)], " ")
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

      match?([_], rest) and not HalC2.Web.link_base?(hd(rest)) ->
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

  # How long an MC on its way has to answer (`:pair_wait_ms`), and how often it is asked.
  @wait_ms :timer.minutes(2)
  @ask_again_ms 250

  defp installed(home) do
    wait = Application.get_env(:hal_c2, :pair_wait_ms, @wait_ms)
    installed(home, nil, wait, System.monotonic_time(:millisecond) + wait)
  end

  # `waiting` is what the operator was last told the wait is for.
  defp installed(home, waiting, wait, deadline) do
    record = answering(home)
    reason = if record == nil, do: on_its_way(home)

    cond do
      record ->
        {:ok, {home, record}}

      reason == nil ->
        {:error, not_running(home)}

      System.monotonic_time(:millisecond) >= deadline ->
        {:error,
         "Waited #{div(wait, 1_000)} seconds for #{reason}, and no MC answered. Run `#{command_name()}` again once it does."}

      true ->
        if reason != waiting, do: say_waiting("Waiting for #{reason}.")
        Process.sleep(@ask_again_ms)
        installed(home, reason, wait, deadline)
    end
  end

  # Pid liveness alone blesses a stale record whose pid was recycled: the record's origin
  # must also answer as an MC before a token is minted into a link nothing HAL-C2 serves.
  defp answering(home) do
    record = HalC2.RuntimeRecord.running(home)
    if record && HalC2.TailscaleServe.environment_id_at(record["origin"]), do: record
  end

  # What will bring an MC up on `home`, or nil when nothing will. An MC
  # holds its home's lock from before it opens a file to its end, so one that holds it and
  # does not answer is starting, or stopping, after which the lock is free.
  defp on_its_way(home) do
    data = HalC2.Paths.mc_dirs(home, System.get_env(), HalC2.Paths.user_home()).data

    cond do
      HalC2.DesktopUpdate.installing?(data) ->
        "the HAL-C2 desktop app to install its update and start the MC again"

      HalC2.HomeLock.taken?(HalC2.HomeLock.path(data)) ->
        "the MC on #{printable(data)} to start"

      true ->
        nil
    end
  end

  # Tests bring the MC up from here (`config :hal_c2, pair_waiting:`).
  defp say_waiting(text),
    do: Application.get_env(:hal_c2, :pair_waiting, &IO.puts(:stderr, &1)).(text)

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

      shown_as_is?(text) ->
        "'" <> String.replace(text, "'", "'\\''") <> "'"

      true ->
        "$'" <> for(<<byte <- text>>, into: "", do: escaped(byte)) <> "'"
    end
  end

  # Neither control nor format characters, which a terminal acts on.
  defp shown_as_is?(text), do: String.valid?(text) and not (text =~ ~r/\p{C}/u)

  defp escaped(byte) when byte in 0x20..0x7E and byte not in [?', ?\\], do: <<byte>>
  defp escaped(byte), do: "\\x" <> Base.encode16(<<byte>>, case: :lower)

  defp base(true, _port, serve_port, _rest, running, dirs) do
    IO.puts(
      :stderr,
      "Publishing the MC over Tailscale and checking that it answers. The first time, its HTTPS certificate can take up to #{HalC2.TailscaleServe.probe_seconds()} seconds."
    )

    id = located_id(dirs, running)
    HalC2.TailscaleServe.publish(running["origin"], serve_port, id, command_name())
  end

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
