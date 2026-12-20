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

      [line, expires] ->
        assert_expiry_line(expires)
        context |> Map.put(:base, base) |> Map.put(:printed, line)
    end
  end

  step "the command fails saying the address must start with http:// or https://", context do
    assert {:error, message} = context.refusal
    assert message =~ "must be an http or https address"
    context
  end

  step "an operator asks the MC for a pairing link without naming an address", context do
    assert [line, expires] = Mc.run_task(Mix.Tasks.HalC2.Pair, [])
    assert_expiry_line(expires)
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

    {out, status} =
      run(wrapper, [command | args], [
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
        |> Map.put(:printed, link_line(out))
        |> Map.put(:pair_output, [out])

      {0, []} ->
        context
        |> Map.put(:base, "http://127.0.0.1:#{context.mc.port}")
        |> Map.put(:printed, link_line(out))
        |> Map.put(:pair_output, [out])

      {_, _} ->
        Map.put(context, :pair_output, {:error, out})
    end
  end

  # `System.cmd/3` that fails the scenario, and kills the command, when it has not exited
  # within a minute, so a stand-in that hangs fails the run instead of hanging it.
  defp run(executable, args, env) do
    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: args,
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

  step "an operator asks the MC for a pairing link", context do
    assert [line, expires] = Mc.run_task(Mix.Tasks.HalC2.Pair, [])
    assert_expiry_line(expires)
    Map.put(context, :printed, line)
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
    state = Path.join(Mc.tmp_dir(context.mc, "tailscale"), "state.json")
    File.write!(state, JSON.encode!(%{"self" => %{"DNSName" => name <> "."}}))

    World.put_app_env(:tailscale_command, [
      "env",
      "FAKE_TAILSCALE_STATE=#{state}",
      Path.expand("test/support/fake_tailscale.py")
    ])

    Map.put(context, :tailscale_state, state)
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

  # `hal-c2.createPairingLink` over the administrator's socket, as Settings → Connections asks.
  defp ask_for_link(context, where) do
    client = Mc.connect_as(context.mc, context.admin_access)
    payload = Map.merge(%{"label" => "Phone", "scopes" => HalC2.Auth.standard_scopes()}, where)

    {reply, _client} =
      Mc.call(client, context.mc.environment, "hal-c2.createPairingLink", payload)

    Map.put(context, :asked, reply)
  end

  defp print_link(base) do
    assert [line, expires] = Mc.run_task(Mix.Tasks.HalC2.Pair, [base])
    assert_expiry_line(expires)
    line
  end

  # The link is the first line; the second says when it expires, as an ISO 8601 time.
  defp assert_expiry_line("Expires " <> iso), do: assert({:ok, _, 0} = DateTime.from_iso8601(iso))

  # The link of the command's output, which also says when it expires.
  defp link_line(out) do
    assert [link, expires] = String.split(out, "\n", trim: true)
    assert_expiry_line(expires)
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
