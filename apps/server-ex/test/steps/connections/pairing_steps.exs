defmodule HalC2.Steps.Connections.Pairing do
  @moduledoc """
  Steps for `features/connections/pairing.feature`: pairing links printed by
  `mix hal_c2.pair` on the host and minted by an administrator over HTTP or the socket,
  paired through `/oauth/token` as a client does, and the page a link opens in a browser.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Test.{FakeHttp, FakeTailscale, QrReader, TailnetFront}

  # hal_c2 eval EXPR ARGS...: applies this build's config as a release does
  # (`HalC2.Test.Storage.boot_config/2` under :prod), so the HAL_C2_* variables it inherits
  # give it its home, or is told a test MC's directory home (STAND_IN_HOME).
  @stand_in """
  #!/bin/sh
  [ "$1" = eval ] || exit 64
  expr="$2"
  shift 2
  exec elixir -pa "$STAND_IN_CODE" -e '
    config = System.fetch_env!("STAND_IN_CONFIG")
    read = &Config.Reader.read!(Path.join(config, &1), env: :prod, target: :host)
    Application.put_all_env(Config.Reader.merge(read.("config.exs"), read.("runtime.exs")))
    with home when home != nil <- System.get_env("STAND_IN_HOME"),
      do: Application.put_env(:hal_c2, :home, home)
  ' -e "$expr" -- "$@"
  """

  # --- printed on the host ---------------------------------------------------------

  step "an operator asks the MC for a pairing link with its LAN address", context do
    base = "http://#{Mc.lan_address()}:#{context.mc.port}"
    context |> Map.put(:base, base) |> Map.put(:printed, print_link(base))
  end

  step "an operator asks for a pairing link for {string}", %{args: [base]} = context do
    case Mc.run_task(Mix.Tasks.HalC2.Pair, [base]) do
      {:error, _} = refusal ->
        context |> Map.put(:base, base) |> Map.put(:refusal, refusal)

      [line] ->
        context |> Map.put(:base, base) |> Map.put(:printed, line)
    end
  end

  step "the command fails saying the address must start with http:// or https://", context do
    assert {:error, message} = context.refusal
    assert message =~ "must be an http or https address"
    context
  end

  step "an operator asks the MC for a pairing link without naming an address", context do
    assert [line] = Mc.run_task(Mix.Tasks.HalC2.Pair, [])
    Map.put(context, :printed, line)
  end

  step "the port is the one the MC actually listens on", context do
    assert URI.parse(context.printed).port == context.mc.port
    context
  end

  step "an operator asks for a pairing link with the option {string}",
       %{args: [option]} = context do
    Map.put(context, :refusal, Mc.run_task(Mix.Tasks.HalC2.Pair, [option]))
  end

  step "an operator asks for a pairing link with the arguments {string}",
       %{args: [arguments]} = context do
    Map.put(context, :refusal, Mc.run_task(Mix.Tasks.HalC2.Pair, String.split(arguments)))
  end

  step "an operator asks for a pairing link for the one address {string}",
       %{args: [address]} = context do
    Map.put(context, :refusal, Mc.run_task(Mix.Tasks.HalC2.Pair, [address]))
  end

  step "the command fails naming {string}", %{args: [option]} = context do
    assert {:error, message} = context.refusal
    assert message =~ option
    context
  end

  step "the command does not print {string}", %{args: [text]} = context do
    assert {:error, message} = context.refusal
    refute message =~ text
    context
  end

  # The real `bin/hal-c2-service` around a stand-in `bin/hal_c2` that evaluates what a
  # release would, with elixir over this build's code and the scenario's home.
  step "an operator runs {string} on the installed MC's command line",
       %{args: [line]} = context do
    root = Mc.tmp_dir(context.mc, "release")
    File.mkdir_p!(Path.join(root, "bin"))
    wrapper = Path.join([root, "bin", "hal-c2-service"])
    File.cp!(Path.expand("../../../rel/overlays/bin/hal-c2-service", __DIR__), wrapper)
    stand_in = Path.join([root, "bin", "hal_c2"])
    File.write!(stand_in, @stand_in)
    File.chmod!(stand_in, 0o755)

    [command | args] = String.split(line)

    # The scenario's home is passed on when it is a directory (the test MC's), a layout no
    # variable names; any other comes from the HAL_C2_* variables the command inherits.
    home =
      case Application.fetch_env!(:hal_c2, :home) do
        home when is_binary(home) -> [{"STAND_IN_HOME", home}]
        _ -> []
      end

    said = Path.join(root, "said")

    {out, status} =
      run(wrapper, [command | args], [
        {"SAID", said},
        {"STAND_IN_CODE", Path.join(Mix.Project.build_path(), "lib/*/ebin")},
        {"STAND_IN_CONFIG", Path.expand("../../../config", __DIR__)},
        {"RELEASE_ROOT", root} | home
      ])

    out = String.trim(out)

    # The positionals as `HalC2.Pair` parses them, so an option's value is not
    # taken for a BASE_URL.
    {_, positionals, _} =
      OptionParser.parse(args,
        strict: [release: :boolean, tailscale: :boolean, tailscale_serve_port: :integer]
      )

    case {status, positionals} do
      {0, [base | _]} ->
        context
        |> Map.put(:base, base)
        |> Map.put(:printed, link_line(out, File.read!(said)))
        |> Map.put(:pair_output, [out])

      {0, []} ->
        context
        |> Map.put(:base, "http://127.0.0.1:#{context.mc.port}")
        |> Map.put(:printed, link_line(out, File.read!(said)))
        |> Map.put(:pair_output, [out])

      {_, _} ->
        Map.put(context, :pair_output, {:error, String.trim(out <> File.read!(said))})
    end
  end

  # `System.cmd/3` that fails the scenario, and kills the command, when it has not exited
  # within a minute, so a stand-in that hangs fails the run instead of hanging it. What it
  # says on standard error goes to the file `SAID` in `env` names.
  defp run(executable, args, env) do
    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        args: ["-c", ~S(exec "$0" "$@" 2>"$SAID"), executable | args],
        env: Enum.map(env, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    collect(port, pid, [])
  end

  defp collect(port, pid, acc) do
    receive do
      {^port, {:data, data}} -> collect(port, pid, [acc, data])
      {^port, {:exit_status, status}} -> {IO.iodata_to_binary(acc), status}
    after
      60_000 ->
        System.cmd("kill", ["-KILL", Integer.to_string(pid)])
        flunk("#{inspect(Port.info(port, :name))} did not exit: #{IO.iodata_to_binary(acc)}")
    end
  end

  step "it prints the address with a one-time token", context do
    assert [_, token] =
             Regex.run(~r"^#{Regex.escape(context.base)}/pair#token=([\w-]+)$", context.printed)

    Map.put(context, :token, token)
  end

  step "the token grants standard scopes for five minutes", context do
    assert [link] = HalC2.Auth.pairing_links()
    assert link["scopes"] == HalC2.Auth.standard_scopes()
    {:ok, created, _} = DateTime.from_iso8601(link["createdAt"])
    {:ok, expires, _} = DateTime.from_iso8601(link["expiresAt"])
    assert DateTime.diff(expires, created) == 5 * 60

    assert {200, %{"scope" => scope}} = Mc.pair_http(context.mc, context.token)
    assert String.split(scope) == HalC2.Auth.standard_scopes()
    # One time only.
    assert {400, %{"error" => "invalid_grant"}} = Mc.pair_http(context.mc, context.token)
    context
  end

  step "the printed link starts with that address", context do
    assert String.starts_with?(context.printed, context.base <> "/pair#token=")
    token = String.replace_prefix(context.printed, context.base <> "/pair#token=", "")
    assert {200, %{"access_token" => _}} = Mc.pair_http(context.mc, token)
    context
  end

  # In a terminal a hundred columns wide, where the output is more than the link.
  step "an operator asks the MC for a pairing link", context do
    World.put_app_env(:pair_columns, 100)
    assert [line, expires | codes] = Mc.run_task(Mix.Tasks.HalC2.Pair, [])
    assert_expiry_line(expires)
    Map.merge(context, %{printed: line, printed_codes: codes})
  end

  step "the output holds the link, its token and a QR code of the link", context do
    assert [_base, token] = String.split(context.printed, "/pair#token=")
    assert ["Pairing code " <> ^token, drawn] = context.printed_codes
    assert QrReader.read(drawn) == context.printed
    assert {200, %{"access_token" => _}} = Mc.pair_http(context.mc, token)
    Map.put(context, :drawn, drawn)
  end

  step "the QR code is drawn in the terminal with block characters", context do
    lines = context.drawn |> String.replace(~r/\e\[[0-9;]*m/, "") |> String.split("\n")
    assert context.drawn =~ "█"
    assert Enum.all?(lines, &(&1 =~ ~r/\A[ █▀▄]+\z/u))
    # Whole lines of one width that fit the terminal.
    assert [width] = lines |> Enum.map(&String.length/1) |> Enum.uniq()
    assert width <= 100
    context
  end

  # What a browser, proxy or server log sees of the link stops before the "#".
  step "the printed link carries its token after a \"#\", not in the query", context do
    link = URI.parse(context.printed)
    assert link.query == nil
    assert link.path == "/pair"
    assert %{"token" => token} = URI.decode_query(link.fragment || "")
    refute String.split(context.printed, "#") |> hd() =~ token
    assert {200, %{"access_token" => _}} = Mc.pair_http(context.mc, token)
    context
  end

  # --- a code typed by hand ------------------------------------------------------------
  # The MC's codes are random, so the scenario's code stands for the one it issues: what the
  # user enters is the issued code written the way the scenario writes its own, letter case,
  # spaces and hyphens included.

  step "the MC issued the code {string}", %{args: [sample]} = context do
    issue_code(context, sample)
  end

  step "an operator printed the pairing code {string}", %{args: [sample]} = context do
    issue_code(context, sample)
  end

  step "the user enters {string}", %{args: [entered]} = context do
    enter_code(context, entered)
  end

  step "a device pairs with the code typed as {string}", %{args: [entered]} = context do
    enter_code(context, entered)
  end

  step "the device pairs", context do
    assert {200, %{"access_token" => _}} = context.entered_reply
    context
  end

  step "the device pairs using the issued code", context do
    assert {200, %{"scope" => scope}} = context.entered_reply
    assert String.split(scope) == HalC2.Auth.standard_scopes()
    # It was that code: spent, however it is written next.
    assert {400, %{"error" => "invalid_grant"}} = Mc.pair_http(context.mc, context.code)
    context
  end

  step "the code cannot be used again in either case", context do
    for code <- [context.code, String.downcase(context.code)] do
      assert {400, %{"error" => "invalid_grant"}} = Mc.pair_http(context.mc, code)
    end

    context
  end

  # --- minted by an administrator --------------------------------------------------

  step "an administrator's client", context do
    Map.put(context, :admin_access, Mc.pair(Mc.admin_scopes(), "Admin"))
  end

  step "it creates a pairing link labelled {string} with standard scopes",
       %{args: [label]} = context do
    create_link(context, label)
  end

  step "the MC returns the link's credential once", context do
    assert is_binary(context.link["credential"]) and context.link["credential"] != ""
    assert %{"id" => _} = listed = listed_link(context)
    refute Map.has_key?(listed, "credential")
    refute inspect(listed) =~ context.link["credential"]
    context
  end

  step "the link is listed under that label until it is used", context do
    assert listed_link(context)["label"] == context.link_label
    assert listed_link(context)["scopes"] == HalC2.Auth.standard_scopes()
    assert {200, _} = Mc.pair_http(context.mc, context.link["credential"])
    assert listed_link(context) == nil
    context
  end

  step "a listed pairing link", context do
    context =
      context
      |> Map.put(:admin_access, Mc.pair(Mc.admin_scopes(), "Admin"))
      |> create_link("Kitchen tablet")

    assert listed_link(context)
    context
  end

  step "a device pairs with it", context do
    assert {200, %{"access_token" => _}} =
             Mc.pair_http(context.mc, context.link["credential"], "Kitchen tablet")

    context
  end

  step "the link is no longer listed", context do
    assert listed_link(context) == nil
    context
  end

  step "the device is listed as a client", context do
    {200, clients} =
      Mc.http(context.mc, :get, "/api/auth/clients", bearer: context.admin_access)

    assert Enum.any?(clients, &(&1["client"]["label"] == "Kitchen tablet"))
    context
  end

  step "an administrator revokes it", context do
    assert {200, %{"revoked" => true}} =
             Mc.http(context.mc, :post, "/api/auth/pairing-links/revoke",
               bearer: context.admin_access,
               json: %{"id" => context.link["id"]}
             )

    assert listed_link(context) == nil
    context
  end

  step "pairing with it fails", context do
    assert {400, %{"error" => "invalid_grant"}} =
             Mc.pair_http(context.mc, context.link["credential"])

    context
  end

  # --- where a link's MC is reached ------------------------------------------------

  # The host the listener binds, which is what the MC says it is reached at.
  step "the MC listens on its LAN address", context do
    listen_on(Mc.lan_address())
    context
  end

  step "the MC listens on every network interface", context do
    listen_on("0.0.0.0")
    context
  end

  step("the MC listens on its own machine only", context, do: context)

  step "Tailscale names the MC's machine {string}", %{args: [name]} = context do
    on_tailnet(context, name)
  end

  step "Tailscale is not running on the MC's machine", context do
    World.put_app_env(:tailscale_command, ["false"])
    context
  end

  step "it asks the MC for a pairing link at the address it listens on", context do
    ask_for_link(context, %{})
  end

  step "it asks the MC for a pairing link at {string}", %{args: [base]} = context do
    ask_for_link(context, %{"baseUrl" => base})
  end

  step "it asks the MC for a pairing link over Tailscale", context do
    ask_for_link(context, %{"tailscale" => true})
  end

  step "the link comes with the MC's LAN address", context do
    assert {:ok, link} = context.asked
    assert link["address"] == "http://#{Mc.lan_address()}:#{context.mc.port}"
    context
  end

  step "the link comes with a network address of its machine", context do
    assert {:ok, link} = context.asked
    %{host: host, port: port} = URI.parse(link["address"])
    {:ok, ip} = :inet.parse_address(String.to_charlist(host))
    {:ok, interfaces} = :inet.getifaddrs()
    assert ip in for({_, opts} <- interfaces, {:addr, addr} <- opts, do: addr)
    refute match?({127, _, _, _}, ip)
    assert port == context.mc.port
    context
  end

  step "the link comes with the MC's loopback address", context do
    assert {:ok, link} = context.asked
    assert link["address"] == "http://127.0.0.1:#{context.mc.port}"
    context
  end

  step "the link comes with the address {string}", %{args: [address]} = context do
    assert {:ok, link} = context.asked
    assert link["address"] == address
    context
  end

  # Wherever it says it is reached, the link is this MC's: its credential pairs here.
  step "that address is one another device can reach", context do
    assert {:ok, %{"localOnly" => false, "credential" => credential}} = context.asked
    assert {200, %{"access_token" => _}} = Mc.pair_http(context.mc, credential)
    context
  end

  step "that address is reachable only on its own machine", context do
    assert {:ok, %{"localOnly" => true, "credential" => credential}} = context.asked
    assert {200, %{"access_token" => _}} = Mc.pair_http(context.mc, credential)
    context
  end

  step "Tailscale serves the MC over HTTPS at {string}", %{args: [name]} = context do
    served = context.tailscale_state |> File.read!() |> JSON.decode!() |> Map.fetch!("serve")
    assert served == %{"#{name}:443" => "http://127.0.0.1:#{context.mc.port}"}
    context
  end

  step "the client is told Tailscale could not be reached", context do
    assert {:error, message, _detail} = context.asked
    assert message =~ "Could not talk to Tailscale"
    context
  end

  step "no pairing link is listed", context do
    assert {200, []} =
             Mc.http(context.mc, :get, "/api/auth/pairing-links", bearer: context.admin_access)

    context
  end

  # --- published over Tailscale Serve ------------------------------------------------
  # The fake `tailscale` keeps what is served in a file, and `TailnetFront` answers at the
  # machine's tailnet name with whatever that file maps it to, as Serve does.

  @tailnet_name "box.tail5e3a.ts.net"

  # No machine here has the scenario's address, so one it does have stands for it.
  step "the MC is bound to a specific non-loopback host address such as {string}",
       %{args: [sample]} = context do
    host = Mc.lan_address()
    context |> bound_to(host) |> Map.put(:bound, {sample, host})
  end

  step "the MC listens only on {string}", %{args: [host]} = context do
    bound_to(context, host)
  end

  step "the tailscale serve command writes a large summary to standard output before exiting",
       context do
    # Past a pipe's own buffer and past what the MC keeps of a command's output.
    on_tailnet(context, @tailnet_name, %{"summary_bytes" => 10 * 1024 * 1024})
  end

  step "the tailnet has HTTPS certificates turned off", context do
    self = %{"CapMap" => %{"https://tailscale.com/cap/is-owner" => nil}}
    on_tailnet(context, @tailnet_name, %{"self" => self})
  end

  step "Tailscale Serve is configured for the MC's port", context do
    served = %{"#{@tailnet_name}:443" => "http://127.0.0.1:#{context.mc.port}"}
    context |> on_tailnet(@tailnet_name, %{"serve" => served}) |> Map.put(:served, served)
  end

  step "the Tailscale Serve command never finishes and ignores being asked to stop", context do
    hung = FakeTailscale.hung(Mc.tmp_dir(context.mc, "tailscale"), :serve)
    World.put_app_env(:tailscale_command, hung.command)
    World.put_app_env(:tailscale_serve_timeout_ms, 1_000)
    Map.put(context, :hung, hung)
  end

  step "the operator pairs over Tailscale Serve", context do
    pair_over_tailscale(context)
  end

  step "the user pairs through Tailscale", context do
    pair_over_tailscale(context)
  end

  # From Settings → Connections, as an administrator's client asks.
  step "the user makes a pairing link over Tailscale", context do
    context = if context[:hung], do: context, else: ensure_tailnet(context)

    context
    |> Map.put(:admin_access, Mc.pair(Mc.admin_scopes(), "Admin"))
    |> ask_for_link(%{"tailscale" => true})
  end

  step "Tailscale Serve forwards to {string} rather than {string}",
       %{args: [sample, loopback]} = context do
    assert {^sample, host} = context.bound
    assert host != loopback
    assert served(context) == %{"#{@tailnet_name}:443" => "http://#{host}:#{context.mc.port}"}
    assert [_link] = context.paired
    assert_reaches_mc(context)
  end

  step "the tailnet address reaches the MC", context do
    assert {:ok, %{"address" => address, "localOnly" => false}} = context.asked
    assert address == "https://#{@tailnet_name}"
    assert_reaches_mc(context)
  end

  step "setup drains standard output and completes without timing out", context do
    assert [link] = context.paired
    assert link =~ ~r{^https://#{Regex.escape(@tailnet_name)}/pair#token=\S+$}
    assert_reaches_mc(context)
  end

  step "the user is told HTTPS is off for the tailnet and to turn it on in the Tailscale admin DNS settings",
       context do
    assert {:error, message} = context.paired
    assert message =~ "HTTPS is off for this tailnet"

    assert message =~
             "Turn on HTTPS Certificates in the DNS settings of the Tailscale admin console"

    context
  end

  step "no Tailscale Serve is started", context do
    assert served(context) == nil
    assert HalC2.Auth.pairing_links() == []
    context
  end

  step "probing the Tailscale HTTPS address fails or returns something other than this MC's descriptor",
       context do
    answers = [
      nothing: nil,
      page: "<html>Sign in</html>",
      empty: "{}",
      # What another machine's MC, or another home's, answers there.
      other_mc: JSON.encode!(%{HalC2.Environment.descriptor() | "environmentId" => "another-mc"})
    ]

    paired =
      for {what, answer} <- answers do
        front = TailnetFront.start(context.tailscale_state, @tailnet_name, answer)
        # Port 1 of this machine: nothing listens there.
        front = if what == :nothing, do: [connect: {"127.0.0.1", 1}, ms: 100], else: front
        World.put_app_env(:tailscale_probe, front)
        {what, pair_over_tailscale(context).paired}
      end

    Map.put(context, :paired_by_answer, paired)
  end

  step "pairing does not advertise that Tailscale HTTPS address", context do
    assert length(context.paired_by_answer) == 4

    for {what, paired} <- context.paired_by_answer do
      assert {:error, message} = paired, "#{what} was advertised"
      assert message =~ "This MC cannot be reached over Tailscale at https://#{@tailnet_name}"
      refute message =~ "/pair#token="
    end

    assert HalC2.Auth.pairing_links() == []
    # The route was the user's own, so it stays.
    assert served(context) == context.served
    context
  end

  # The program is gone, not only given up on: the kernel closes what it held open.
  step "the command is killed shortly after its time runs out", context do
    assert [_pid] = FakeTailscale.await_gone(context.hung)
    context
  end

  step "the client is told Tailscale could not publish the MC", context do
    assert {:error, message, _detail} = context.asked
    assert message =~ "Tailscale could not publish this MC on HTTPS port 443"
    assert HalC2.Auth.pairing_links() == []
    context
  end

  # --- an MC of another protocol --------------------------------------------------------
  # Another release's MC: its descriptor over HTTP and the runtime record it wrote.

  step "the running MC speaks another protocol than the pairing command", context do
    context |> ensure_tailnet() |> other_protocol_mc("other release")
  end

  step "the pairing command and MC speak different protocols", context do
    # However these tests were started, the MC was started with `mix hal_c2.server`.
    World.put_os_env("MISE_TASK_NAME", nil)
    ensure_tailnet(context)
  end

  step "an operator asks for a pairing link", context do
    refusals =
      for args <- [[], ["--tailscale"], ["--json"]],
          do: Mc.run_task(Mix.Tasks.HalC2.Pair, args)

    Map.put(context, :refusals, refusals)
  end

  step "the command fails naming both protocols and the command that pairs with that MC",
       context do
    for refusal <- context.refusals do
      assert {:error, message} = refusal
      assert message =~ "speaks protocol 2, and this command protocol 3"
      assert message =~ "Pair with it by running `#{context.other_mc.command}`"
    end

    context
  end

  step "no token, database or tailnet setting is written", context do
    assert files(context.other_mc.home) == context.other_mc.files
    assert served(context) == nil
    # Nor anywhere else: this scenario's own MC has no link either.
    assert HalC2.Auth.pairing_links() == []
    context
  end

  # An MC that names its own command, and one from before MCs did.
  step "the operator requests a link for a custom home containing spaces", context do
    asked =
      for {folder, opts} <- [{"Ana's own MC", []}, {"Ana's older MC", [names_command: false]}] do
        %{other_mc: %{home: home}} = other_protocol_mc(context, folder, opts)
        {home, Mc.run_task(Mix.Tasks.HalC2.Pair, ["--home-dir", home])}
      end

    Map.put(context, :asked_by_home, asked)
  end

  step "the suggested command selects the same home as one quoted argument", context do
    for {home, refusal} <- context.asked_by_home do
      assert home =~ " " and home =~ "'"
      assert {:error, message} = refusal
      assert [_, line] = Regex.run(~r/`([^`]+)`/, message), message
      assert ["--home-dir", ^home] = pasted_arguments(context, line)
    end

    context
  end

  # --- the command an MC suggests ------------------------------------------------------

  step "an operator started an MC with its own HAL-C2 home and port", context do
    own_home(context, "Ana's own MC")
  end

  step "the MC says how to pair a client", context do
    [_url, hint] = World.mix_output(Mix.Tasks.HalC2.Server, :announce)
    assert [_, line] = Regex.run(~r/run `([^`]+)`/, hint), hint
    Map.put(context, :suggested, line)
  end

  step "the command it suggests names that home", context do
    assert ["--home-dir", home] = pasted_arguments(context, context.suggested)
    assert home == context.mc.home
    context
  end

  # Pasted into a shell that is somewhere else, on a machine whose default homes, the
  # installed one and a checkout's, each have an MC of their own running.
  step "running that command prints a pairing link for that MC, not another one on the machine",
       context do
    user = Mc.tmp_dir(context.mc, "user")

    for profile <- ~w(hal-c2 hal-c2-dev) do
      state = Path.join([user, "state", profile, "elixir"])
      File.mkdir_p!(state)
      write_record(state, %{"port" => 49_997, "origin" => "http://127.0.0.1:49997"})
    end

    {captured, said, status} = paste(context, context.suggested, user)
    assert status == 0, said

    assert [_, token] =
             Regex.run(~r{\Ahttp://127\.0\.0\.1:(?:\d+)/pair#token=(\S+)\n\z}, captured)

    assert URI.parse(captured).port == context.mc.port
    assert {200, %{"access_token" => _}} = Mc.pair_http(context.mc, token)
    context
  end

  # Upstream's command cleaned up as it started. The MC cleans up on an upload instead, so
  # the command has nothing to say about this file; what follows is that it says nothing.
  step "the MC's home holds an abandoned upload that is cleaned up when a command starts",
       context do
    context = own_home(context, "scripted MC")
    uploads = HalC2.Attachments.dir()
    File.mkdir_p!(uploads)
    abandoned = Path.join(uploads, "pending-#{HalC2.Environment.uuid4()}.part")
    File.write!(abandoned, "half a picture")
    File.touch!(abandoned, System.os_time(:second) - 7 * 24 * 60 * 60)
    context
  end

  step "an operator captures the standard output of asking for a pairing link", context do
    line = HalC2.Pair.command_line(Application.fetch_env!(:hal_c2, :home))
    Map.put(context, :captured, paste(context, line, Mc.tmp_dir(context.mc, "user")))
  end

  step "the captured text is only the pairing link", context do
    {captured, said, status} = context.captured
    assert status == 0, said
    assert captured =~ ~r{\Ahttp://127\.0\.0\.1:#{context.mc.port}/pair#token=[\w-]+\n\z}
    # The rest is on standard error, where a log may keep it: never the token.
    assert said =~ "Expires "
    [_, token] = String.split(String.trim(captured), "#token=")
    refute said =~ token
    context
  end

  # --- a credential of the desktop's own ----------------------------------------------------

  # The desktop app hands the MC it starts a credential; this one, in capitals, has a
  # pairing code's own form, which is what typed codes are folded to.
  @desktop_credential "k7qx2mrp9twd"

  step "the desktop app was started with a lowercase credential of its own", context do
    for key <- [:desktop_token, :desktop_token_expires_at], do: World.put_app_env(key, nil)
    :ok = HalC2.Desktop.apply_bootstrap(%{"desktopBootstrapToken" => @desktop_credential})
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  step "a device pairs with that credential in uppercase", context do
    reply = Mc.pair_http(context.mc, String.upcase(@desktop_credential))
    Map.put(context, :entered_reply, reply)
  end

  step "the pairing is refused", context do
    assert {400, %{"error" => "invalid_grant"}} = context.entered_reply
    # It was only the case: as the desktop app was given it, it pairs.
    assert {200, %{"access_token" => _}} = Mc.pair_http(context.mc, @desktop_credential)
    context
  end

  # --- opened in a browser -----------------------------------------------------------

  # A browser keeps the fragment, and so the token, to itself: the MC is asked for the path alone.
  step "a phone's browser opens a pairing link", context do
    url = ~c"http://127.0.0.1:#{context.mc.port}/pair"
    assert {:ok, {{_, 200, _}, headers, body}} = :httpc.request(:get, {url, []}, [], [])
    headers = Map.new(headers, fn {name, value} -> {to_string(name), to_string(value)} end)
    assert headers["content-type"] =~ "text/html"
    context |> Map.put(:page, :binary.list_to_bin(body)) |> Map.put(:page_headers, headers)
  end

  step "the page names the MC and offers to open the HAL-C2 app", context do
    label = Plug.HTML.html_escape(HalC2.Environment.descriptor()["label"])
    assert context.page =~ "HAL-C2 MC <b>#{label}</b>"
    assert context.page =~ ~r|<a id="open" hidden>Open in the HAL-C2 app</a>|
    context
  end

  step "it hands the app its own address as {string}", %{args: [link]} = context do
    assert [_, script] = Regex.run(~r|<script>(.*)</script>|s, context.page)

    assert script =~
             ~s|getElementById("open").href = "#{link}" + encodeURIComponent(location.href)|

    # Only for an address that carries a token; without one the page says so instead.
    assert script =~ "location.hash"
    assert context.page =~ ~r|<p id="missing" hidden>This address carries no pairing token|
    context
  end

  step "it says what to do when the app is not installed", context do
    assert context.page =~ "the HAL-C2 app is not installed on this device"
    assert context.page =~ "copy this page's full address and paste it"
    context
  end

  # A policy that names the script and the style by their hashes: the page's own run,
  # and nothing else does or is fetched. The address, token and all, goes to no one.
  step "nothing but the page's own script and style may load", context do
    assert [_, script] = Regex.run(~r|<script>(.*)</script>|s, context.page)
    assert [_, style] = Regex.run(~r|<style>(.*)</style>|s, context.page)
    hash = &Base.encode64(:crypto.hash(:sha256, &1))

    assert context.page_headers["content-security-policy"] ==
             "default-src 'none'; script-src 'sha256-#{hash.(script)}'; " <>
               "style-src 'sha256-#{hash.(style)}'; base-uri 'none'; form-action 'none'; " <>
               "frame-ancestors 'none'"

    assert context.page_headers["referrer-policy"] == "no-referrer"
    assert context.page_headers["cache-control"] == "no-store"
    # The markup itself names no address, inline style or handler.
    refute String.replace(context.page, script, "") =~ ~r/\b(src|href|style|on\w+)\s*=/i
    context
  end

  # --- helpers -----------------------------------------------------------------------
  # The bind, and the runtime record that names it, as an MC started with it writes it
  # (`mix hal_c2.pair` reads a running MC's bind from its record).
  defp listen_on(host) do
    World.put_app_env(:host, host)
    ExUnit.Callbacks.stop_supervised!(HalC2.RuntimeRecord)
    ExUnit.Callbacks.start_supervised!(HalC2.RuntimeRecord)
  end

  # The MC started again bound to `host`, as `HAL_C2_MC_HOST` has it.
  defp bound_to(context, host) do
    World.put_app_env(:host, host)
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  defp on_tailnet(context, name, state \\ %{}) do
    dir = Mc.tmp_dir(context.mc, "tailscale")
    Map.put(context, :tailscale_state, TailnetFront.join(dir, name, state))
  end

  defp ensure_tailnet(%{tailscale_state: _} = context), do: context
  defp ensure_tailnet(context), do: on_tailnet(context, @tailnet_name)

  defp pair_over_tailscale(context) do
    context = ensure_tailnet(context)
    Map.put(context, :paired, Mc.run_task(Mix.Tasks.HalC2.Pair, ["--tailscale"]))
  end

  # The scenario's MC started again on a home of its own that a flag names, on a new port.
  defp own_home(context, folder) do
    World.put_os_env("MISE_TASK_NAME", nil)
    home = Mc.tmp_dir(context.mc, folder)
    mc = Mc.restart(Map.merge(context.mc, %{home: home, spec: {:mc, home}, port: 0}))
    %{context | mc: mc, clients: %{}}
  end

  # The administrator's socket, at the host the MC is bound to when it is not loopback.
  defp connect_where_bound(context) do
    case Application.get_env(:hal_c2, :host) do
      "::1" = host ->
        {:ok, ticket, _} = HalC2.Auth.issue_ticket(context.admin_access)

        {:ok, client} =
          HalC2.Test.WsClient.connect(context.mc.port, "/ws?wsTicket=#{ticket}", host,
            inet6: true
          )

        client

      _ ->
        Mc.connect_as(context.mc, context.admin_access)
    end
  end

  # What Tailscale Serve publishes, or nil when it was never asked to.
  defp served(context),
    do: context.tailscale_state |> File.read!() |> JSON.decode!() |> Map.get("serve")

  # A device on the tailnet asks at the name, and this MC answers.
  defp assert_reaches_mc(context) do
    path = "/.well-known/hal-c2/environment"
    assert {200, body} = TailnetFront.get("https://#{@tailnet_name}", path)
    assert JSON.decode!(body)["environmentId"] == context.mc.environment
    context
  end

  # An MC on protocol 2 whose home is `folder`, which the command is told to use.
  defp other_protocol_mc(context, folder, opts \\ []) do
    home = Mc.tmp_dir(context.mc, folder)
    descriptor = %{"environmentId" => "other-release", "orchestrationProtocolVersion" => 2}
    {origin, _log} = FakeHttp.start(%{"/.well-known/hal-c2/environment" => {200, descriptor}})
    command = HalC2.Pair.command_line({:mc, home})
    record = %{"port" => URI.parse(origin).port, "origin" => origin}

    record =
      if Keyword.get(opts, :names_command, true),
        do: Map.put(record, "pairCommand", command),
        else: record

    state = Path.join(home, "state")
    File.mkdir_p!(state)
    write_record(state, record)
    World.put_app_env(:home, {:mc, home})
    Map.put(context, :other_mc, %{home: home, command: command, files: files(home)})
  end

  # The runtime record of an MC that runs: this VM's process stands for it.
  defp write_record(state, record) do
    record =
      Map.merge(record, %{
        "version" => 1,
        "pid" => String.to_integer(System.pid()),
        "startedAt" => World.iso_from_now(-60)
      })

    File.write!(Path.join(state, "server-runtime.json"), JSON.encode!(record) <> "\n")
  end

  # Every file under `dir` with its contents.
  defp files(dir) do
    for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
        do: {path, if(File.regular?(path), do: File.read!(path))}
  end

  # The arguments after the program's own when a user pastes `line` into a shell, by
  # programs of those names that write down what they were given.
  defp pasted_arguments(context, line) do
    bin = Mc.tmp_dir(context.mc, "bin")

    for name <- ~w(mix hal-c2-service) do
      path = Path.join(bin, name)
      File.write!(path, "#!/bin/sh\nprintf '%s\\0' \"$@\"\n")
      File.chmod!(path, 0o755)
    end

    env = [{"PATH", bin <> ":" <> System.get_env("PATH")}]
    {out, 0} = System.cmd("sh", ["-c", line], env: env)
    assert [command | args] = String.split(out, "\0", trim: true)
    assert command in ~w(hal_c2.pair pair)
    args
  end

  # Runs `line` in a shell of `user`'s in their own directory, with standard output
  # captured as `$(...)` captures it: `{output, what it said on standard error, status}`.
  defp paste(context, line, user) do
    said = Path.join(Mc.tmp_dir(context.mc, "said"), "stderr")

    xdg =
      for kind <- ~w(config data state cache),
          do: {"XDG_#{String.upcase(kind)}_HOME", Path.join(user, kind)}

    unset = for name <- ~w(HAL_C2_HOME HAL_C2_MC_HOME RELEASE_ROOT), do: {name, nil}

    # The user's own HOME, but this run's build and Mix.
    mix = [
      {"HOME", user},
      {"MIX_ENV", to_string(Mix.env())},
      {"MIX_HOME", Mix.Utils.mix_home()},
      {"HEX_HOME", System.get_env("HEX_HOME") || Path.expand("~/.hex")}
    ]

    # `line` is the script itself, as the user would paste it.
    {captured, status} =
      System.cmd("sh", ["-c", "eval \"$LINE\" 2>\"$SAID\""],
        cd: user,
        env: [{"LINE", line}, {"SAID", said}] ++ mix ++ xdg ++ unset
      )

    {captured, File.read!(said), status}
  end

  # `hal-c2.createPairingLink` over the administrator's socket, as Settings → Connections asks.
  defp ask_for_link(context, where) do
    client = connect_where_bound(context)
    payload = Map.merge(%{"label" => "Phone", "scopes" => HalC2.Auth.standard_scopes()}, where)

    {reply, _client} =
      Mc.call(client, context.mc.environment, "hal-c2.createPairingLink", payload)

    Map.put(context, :asked, reply)
  end

  defp print_link(base) do
    assert [line] = Mc.run_task(Mix.Tasks.HalC2.Pair, [base])
    line
  end

  # The link is the first line; the second says when it expires, as an ISO 8601 time.
  defp assert_expiry_line("Expires " <> iso), do: assert({:ok, _, 0} = DateTime.from_iso8601(iso))

  # The link a captured command printed: alone, as when it expires goes to standard error.
  defp link_line(out, said) do
    assert [link] = String.split(out, "\n", trim: true)
    assert_expiry_line(String.trim(said))
    link
  end

  defp issue_code(context, sample) do
    assert sample =~ ~r/\A[2-9A-HJ-NP-Z]{12}\z/, "#{sample} is not a pairing code"

    {:ok, %{"credential" => code}} =
      HalC2.Auth.create_pairing_link(%{"scopes" => HalC2.Auth.standard_scopes()})

    assert code =~ ~r/\A[2-9A-HJ-NP-Z]{12}\z/
    Map.merge(context, %{sample: sample, code: code})
  end

  # `entered` with each of the sample's characters replaced by the issued code's, in the
  # letter case the user typed it; every other character (a space, a hyphen) kept as is.
  defp enter_code(context, entered) do
    pairs = Enum.zip(String.graphemes(context.sample), String.graphemes(context.code))

    {typed, rest} =
      entered
      |> String.graphemes()
      |> Enum.map_reduce(pairs, fn
        char, pairs when char in [" ", "-"] -> {char, pairs}
        sample, [{sample, code} | rest] -> {code, rest}
        char, [{sample, code} | rest] -> {lower_of(char, sample, code, entered), rest}
        _char, [] -> flunk("#{entered} writes more than #{context.sample}")
      end)

    assert rest == [], "#{entered} does not write out #{context.sample}"
    typed = Enum.join(typed)
    Map.merge(context, %{typed: typed, entered_reply: Mc.pair_http(context.mc, typed)})
  end

  defp lower_of(char, sample, code, entered) do
    assert char == String.downcase(sample), "#{entered} does not write out the sample code"
    String.downcase(code)
  end

  defp create_link(context, label) do
    assert {200, link} =
             Mc.http(context.mc, :post, "/api/auth/pairing-token",
               bearer: context.admin_access,
               json: %{"label" => label, "scopes" => HalC2.Auth.standard_scopes()}
             )

    context |> Map.put(:link, link) |> Map.put(:link_label, label)
  end

  defp listed_link(context) do
    {200, links} =
      Mc.http(context.mc, :get, "/api/auth/pairing-links", bearer: context.admin_access)

    Enum.find(links, &(&1["id"] == context.link["id"]))
  end
end
