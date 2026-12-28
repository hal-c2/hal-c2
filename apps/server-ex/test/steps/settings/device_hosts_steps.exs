defmodule HalC2.Steps.Settings.DeviceHosts do
  @moduledoc """
  SSH device hosts on an MC: `device.testHost` and `device.list` report them
  unavailable with the reason to add that machine as a cluster MC instead.
  Hosts are `%{"id", "label", "target"}` configs kept under `context.device_hosts`.

  Expo is a `HalC2.Test.FakeHttp` that names the account after the credential it is sent,
  and the machine's `eas login` one in a home of the scenario's. A Simlock pool's gateway
  is a `HalC2.Test.FakeSimlock`: `gateway/2` stands it in for the address a step names.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.SecretResolver
  alias HalC2.Test.{FakeHttp, FakeOp, FakeSimlock, Mc}
  alias HalC2.Test.Mc.World

  # The host "Cloud iPhone", the pool, and the tokens each may use.
  @eas "cloud-iphone"
  @pool "pool"
  @saved_token "expo-saved-token"
  @env_token "expo-env-token"
  @login "expo-login-session"
  @pool_token "simlock-pool-token"
  @machine_token "simlock-machine-token"
  @agent %{"name" => "cups", "role" => "agent"}

  step "the user has opened the Integrations settings for the environment {string}",
       %{args: [_environment]} = context do
    context = World.fake_device_tools(context)
    Mc.ensure(HalC2.Devices)

    context
    |> World.put_client("default", World.client(context))
    |> Map.put(:device_hosts, %{})
  end

  step "a device host {string} with the SSH target {string}",
       %{args: [label, target]} = context do
    put_host(context, label, target)
  end

  step "the settings list a device host {string}", %{args: [label]} = context do
    context = put_host(context, label, World.slug(label))
    World.update_settings(context, %{"deviceHosts" => Map.values(context.device_hosts)})
  end

  step "{string} is listed as unavailable", %{args: [label]} = context do
    context = put_host(context, label, World.slug(label))
    context = World.update_settings(context, %{"deviceHosts" => Map.values(context.device_hosts)})
    {reply, context} = World.call(context, "device.list", %{})
    assert_unavailable(reply, context.device_hosts[label])
    context
  end

  step "the MC tests the connection to {string}", %{args: [label]} = context do
    {reply, context} = World.call(context, "device.testHost", context.device_hosts[label])
    Map.put(context, :reply, reply)
  end

  step "{string} is reported unavailable", %{args: [label]} = context do
    id = context.device_hosts[label]["id"]
    assert {:error, _, %{"_tag" => "DeviceHostUnavailableError", "hostId" => ^id}} = context.reply
    context
  end

  step "the reason says to run HAL-C2 on {string} and add it to this cluster as an MC",
       %{args: [target]} = context do
    {:error, _, %{"reason" => reason}} = context.reply
    assert reason =~ "Run HAL-C2 on #{target} and add it to this cluster as an MC"
    context
  end

  step "the MC lists devices", context do
    {reply, context} = World.call(context, "device.list", %{})
    Map.put(context, :reply, reply)
  end

  step "{string} is listed as unavailable with the same reason", %{args: [label]} = context do
    config = context.device_hosts[label]

    {{:error, _, %{"reason" => reason}}, context} =
      World.call(context, "device.testHost", config)

    assert_unavailable(context.reply, config, reason)
    context
  end

  step "the user retries {string}", %{args: [label]} = context do
    id = context.device_hosts[label]["id"]
    {reply, context} = World.call(context, "device.list", %{"retryHostId" => id})
    Map.put(context, :reply, reply)
  end

  step "{string} is still unavailable", %{args: [label]} = context do
    assert_unavailable(context.reply, context.device_hosts[label])
    context
  end

  # --- EAS Simulator hosts --------------------------------------------------------------

  step ~s(a token saved for the host, EXPO_TOKEN and an "eas login" session), context do
    context = expo(context)
    save_eas(%{"value" => @saved_token})
    fallbacks()
    context
  end

  step ~r/^EXPO_TOKEN and an "eas login" session(?: are available)?$/, context do
    context = expo(context)
    fallbacks()
    context
  end

  step ~s(only an "eas login" session), context do
    context = expo(context)
    eas_login()
    context
  end

  step "EXPO_TOKEN holds a token with a newline in it", context do
    context = expo(context)
    World.put_env("EXPO_TOKEN", "expo-first-half\nexpo-second-half")
    context
  end

  step "the MC signs in to Expo for the EAS Simulator host", context do
    {reply, context} = check_account(context)
    Map.put(context, :reply, reply)
  end

  step ~r/^it uses (?<used>the saved token|EXPO_TOKEN|the "eas login" session)$/,
       %{args: [used]} = context do
    {source, credential} =
      Map.fetch!(
        %{
          "the saved token" => {"settings", @saved_token},
          "EXPO_TOKEN" => {"env", @env_token},
          ~s(the "eas login" session) => {"eas-login", @login}
        },
        used
      )

    # Expo names the account after the credential it was sent.
    assert {:ok, %{"credentialSource" => ^source, "signedInAs" => signed_in}} = context.reply
    assert signed_in == account(credential)
    context
  end

  step "the EAS Simulator host has a saved access token", context do
    context = expo(context)
    save_eas(%{"value" => @saved_token})
    context
  end

  step "the token is redacted", context do
    {got, context} = World.call!(context, "server.getSettings")
    {config, context} = subscribed_settings(context)

    for view <- [context.settings, got, config] do
      host = view["easDeviceHosts"][@eas]
      assert %{"label" => "Cloud iPhone", "accessToken" => %{"valueRedacted" => true}} = host
    end

    # Nor in anything else the MC sends of a host, or keeps beside it.
    {devices, context} = World.call(context, "device.list", %{"inspectOnly" => true})
    {checked, context} = check_account(context)
    assert {:ok, %{"credentialSource" => "settings"}} = checked
    file = File.read!(Path.join(HalC2.Paths.config_dir(), "settings.json"))

    for shape <- [context.settings, got, config, devices, checked, file],
        do: refute(inspect(shape, limit: :infinity, printable_limit: :infinity) =~ @saved_token)

    context
  end

  step "saving the redacted value back keeps the saved token", context do
    settings = put_in(context.settings, ["easDeviceHosts", @eas, "maxSessionMinutes"], 45)

    {_, context} =
      World.call!(context, "hal-c2.writeSettings", %{
        "settings" => settings,
        "version" => context.version
      })

    assert HalC2.Settings.settings()["easDeviceHosts"][@eas]["maxSessionMinutes"] == 45
    {reply, context} = check_account(context)
    assert {:ok, %{"signedInAs" => signed_in}} = reply
    assert signed_in == account(@saved_token)
    context
  end

  step "the sign-in is refused naming EXPO_TOKEN", context do
    assert {:error, _, %{"_tag" => "DeviceEasAccountError", "reason" => reason}} = context.reply
    assert reason =~ "EXPO_TOKEN is not a usable Expo credential"
    assert FakeHttp.requests(context.expo) == []
    context
  end

  step "the token is not shown", context do
    refute inspect(context.reply) =~ ~r/expo-(first|second)-half/
    context
  end

  step ~r/^the user points the access token of "Cloud iPhone" at "(?<ref>[^"]+)" in "Work"$/,
       %{args: [reference]} = context do
    context = expo(context)
    FakeOp.hold(context.op, reference, "expo-first-secret")
    save_eas(%{"secret" => ref(reference)})
    SecretResolver.await_idle()

    Map.merge(context, %{
      ref: ref(reference),
      value: "expo-first-secret",
      stored: & &1["easDeviceHosts"][@eas]["accessToken"]["secret"]
    })
  end

  step "the Expo account check reads the token through the reference", context do
    {reply, context} = check_account(context)
    assert {:ok, %{"credentialSource" => "settings", "signedInAs" => signed_in}} = reply
    assert signed_in == account(context.value)
    context
  end

  step "refreshing secrets reads the token again", context do
    FakeOp.hold(context.op, context.ref["reference"], "expo-second-secret")
    context = World.fake_providers(context)

    {reply, context} =
      World.call_keeping(
        context,
        "server.refreshProviders",
        %{"reloadSecrets" => true},
        "default",
        60_000
      )

    assert {:ok, _} = reply
    SecretResolver.await_idle()
    {reply, context} = check_account(context)
    assert {:ok, %{"signedInAs" => signed_in}} = reply
    assert signed_in == account("expo-second-secret")
    context
  end

  step ~s(the access token of "Cloud iPhone" is a reference to "Work", which cannot be read),
       context do
    context = context |> expo() |> work()
    FakeOp.lock(context.op)
    save_eas(%{"secret" => ref("op://vault/expo/token")})
    SecretResolver.await_idle()
    context
  end

  step "the sign-in fails saying the token could not be read from the secret provider", context do
    assert {:error, _, %{"_tag" => "DeviceEasAccountError", "reason" => reason}} = context.reply
    assert reason =~ ~s(Could not read the credential from the secret provider "Work")
    context
  end

  step ~s(neither EXPO_TOKEN nor the "eas login" session is used), context do
    assert FakeHttp.requests(context.expo) == []
    context
  end

  # --- Simlock pools --------------------------------------------------------------------

  step ~r/^the machine's agent-device settings name the gateway "(?<url>[^"]+)" with a token$/,
       %{args: [url]} = context do
    context = gateway(context, url, %{@machine_token => @agent})
    machine_gateway(context.gateways[origin(url)])
    context
  end

  step "the Simlock pool on that environment has no token saved", context do
    Map.put(context, :pool, %{})
  end

  step ~r/^the pool's URL is "(?<url>[^"]+)"$/, %{args: [url]} = context do
    context =
      if context.gateways[origin(url)],
        do: context,
        else: gateway(context, url, %{@machine_token => @agent})

    save_pool(context, origin(url), context.pool)
    {reply, context} = open_pool(context, "t1")
    Map.merge(context, %{reply: reply, at: origin(url)})
  end

  step "the MC leases with the machine's token, which never leaves it", context do
    assert {:ok, %{"deviceId" => "lease-1"}} = context.reply
    assert tokens_sent(context.gateways[context.at]) == [@machine_token]
    {settings, context} = World.call!(context, "hal-c2.readSettings")
    {devices, context} = World.call(context, "device.list", %{})

    for shape <- [settings, devices, context.reply],
        do: refute(inspect(shape, limit: :infinity) =~ @machine_token)

    context
  end

  step "the MC asks for a token for the pool", context do
    assert reason(context.reply) =~ "Add an agent token for Lab pool in Settings."
    assert FakeSimlock.requests(context.gateways[context.at]) == []
    context
  end

  step ~r/^the user points the Simlock pool's agent token for "Build box" at "(?<ref>[^"]+)" in "Work"$/,
       %{args: [reference]} = context do
    context = gateway(context, "https://pool.example", %{"simlock-first-secret" => @agent})
    FakeOp.hold(context.op, reference, "simlock-first-secret")
    save_pool(context, "pool.example", %{"agentToken" => %{"secret" => ref(reference)}})
    SecretResolver.await_idle()

    Map.merge(context, %{
      ref: ref(reference),
      value: "simlock-first-secret",
      stored: & &1["simlockDeviceHosts"][@pool]["agentToken"]["secret"]
    })
  end

  step "the token is checked against the gateway through the reference", context do
    {reply, context} = World.call(context, "device.simlockIdentity", %{"hostId" => @pool})
    assert {:ok, %{"signedInAs" => "cups", "tokenSource" => "settings"}} = reply
    assert tokens_sent(context.gateways["pool.example"]) == ["simlock-first-secret"]
    context
  end

  step "a rotated token in 1Password is used on the next lease without a restart", context do
    pool = context.gateways["pool.example"]
    FakeSimlock.tokens(pool, %{"simlock-second-secret" => @agent})
    FakeOp.hold(context.op, context.ref["reference"], "simlock-second-secret")
    {reply, context} = open_pool(context, "t1")
    assert {:ok, %{"deviceId" => "lease-1"}} = reply
    assert List.last(FakeSimlock.requests(pool)).token == "simlock-second-secret"
    context
  end

  # A device is leased while the pool's reference can be read; the pool then names another
  # secret, which cannot, as after a vault was reorganised and locked.
  step ~s(the Simlock pool's agent token is a reference to "Work", which cannot be read),
       context do
    context =
      context
      |> work()
      |> gateway("https://pool.example", %{@pool_token => @agent, @machine_token => @agent})

    FakeOp.hold(context.op, "op://vault/simlock/token", @pool_token)
    save_token(context, "op://vault/simlock/token")
    {{:ok, _}, context} = open_pool(context, "earlier")
    FakeOp.lock(context.op)
    save_token(context, "op://vault/simlock/moved")
    context
  end

  step "the machine's agent-device settings hold a token for the pool's gateway", context do
    machine_gateway(context.gateways["pool.example"])
    context
  end

  step "an agent asks to lease a device from the pool", context do
    {result, context} = agent(context, "device_open", %{"hostId" => "Lab pool"})
    Map.put(context, :agent_result, result)
  end

  step "the lease fails saying the credential could not be read from the secret provider",
       context do
    assert %{"isError" => true, "content" => [%{"text" => text}]} = context.agent_result
    assert text =~ "Could not read the credential from the secret provider"
    assert FakeSimlock.leases(context.gateways["pool.example"]) == ["lease-1"]
    context
  end

  step "the machine's token is not used", context do
    refute @machine_token in tokens_sent(context.gateways["pool.example"])
    context
  end

  step "a device leased before the secret became unreadable can still be released", context do
    {reply, context} = World.call(context, "device.close", %{"threadId" => "earlier"})
    assert {:ok, _} = reply
    returned(context, "lease-1")
  end

  step ~s(a Simlock pool has a token saved for "https://pool.example"), context do
    context =
      context
      |> gateway("https://pool.example", %{@pool_token => @agent})
      |> gateway("https://other.example", %{@pool_token => @agent})

    save_pool(context, "pool.example", %{"agentToken" => %{"value" => @pool_token}})
    {_, context} = World.call(context, "device.list", %{})
    assert tokens_sent(context.gateways["pool.example"]) == [@pool_token]
    context
  end

  # As a client saves it: the settings it read, with the URL changed.
  step ~r/^the user changes the pool's URL to "(?<url>[^"]+)"$/, %{args: [url]} = context do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    assert settings["simlockDeviceHosts"][@pool]["agentToken"] == %{"valueRedacted" => true}
    path = ["simlockDeviceHosts", @pool, "gatewayUrl"]
    settings = put_in(settings, path, context.gateways[origin(url)].url)

    {_, context} =
      World.call!(context, "hal-c2.writeSettings", %{"settings" => settings, "version" => version})

    context
  end

  step ~r/^the saved token is not sent to "(?<url>[^"]+)"$/, %{args: [url]} = context do
    other = context.gateways[origin(url)]
    # Everything that asks a gateway something.
    {_, context} = World.call(context, "device.list", %{"retryHostId" => @pool})
    {opened, context} = open_pool(context, "t1")

    {checked, context} = World.call(context, "device.simlockIdentity", %{"hostId" => @pool})

    {typed, context} =
      World.call(context, "device.simlockIdentity", %{
        "hostId" => @pool,
        "gatewayUrl" => other.url
      })

    for reply <- [opened, checked, typed], do: assert({:error, _, _} = reply)
    assert FakeSimlock.requests(other) == []
    context
  end

  step ~r/^the Simlock pool has iPhones but no Android devices$/, context do
    pool(context, %{})
  end

  step "the user looks at the pool's platforms", context do
    {{:ok, %{"simlockHosts" => [host]}}, context} = World.call(context, "device.list", %{})
    Map.put(context, :platforms, Map.new(host["platforms"], &{&1["platform"], &1}))
  end

  step "iOS reads as available", context do
    assert %{"available" => true} = context.platforms["ios"]
    context
  end

  step "Android reads {string}", %{args: [reason]} = context do
    assert %{"available" => false, "reason" => ^reason} = context.platforms["android"]
    context
  end

  @answers %{
    ~s(accepts as "cups") => %{"typed" => @agent},
    "refuses" => %{},
    "knows as a token without the agent role" => %{
      "typed" => %{"name" => "cups", "role" => "viewer"}
    }
  }

  step ~r/^the user enters a token the gateway (?<answer>.+)$/, %{args: [answer]} = context do
    {context, input} =
      case answer do
        "does not get" <> _ ->
          context = gateway(context, "https://pool.example", %{@machine_token => @agent})
          machine_gateway(context.gateways["pool.example"])
          {context, %{"gatewayUrl" => context.gateways["pool.example"].url}}

        "cannot be reached for" ->
          # Nothing listens on the discard port.
          {context, %{"gatewayUrl" => "http://127.0.0.1:9", "agentToken" => "typed"}}

        _ ->
          context = gateway(context, "https://pool.example", Map.fetch!(@answers, answer))
          url = context.gateways["pool.example"].url
          {context, %{"gatewayUrl" => url, "agentToken" => "typed"}}
      end

    {reply, context} = World.call(context, "device.simlockIdentity", input)
    Map.put(context, :reply, reply)
  end

  @shown %{
    "the gateway refused the token" => "The Simlock gateway refused the agent token",
    "the gateway could not be reached" => "could not be reached",
    "the token is not an agent token" => "That is a viewer token. Create one with --role agent."
  }

  # The words are the editor's; the MC answers whose token it is and where it came from, or
  # why it is no use.
  step ~r/^the editor says (?<shown>"Accepted as cups"|"Using this machine's agent-device token \(cups\)"|the gateway .+|the token is not an agent token)$/,
       %{args: [shown]} = context do
    case shown do
      ~s("Accepted as cups") ->
        assert {:ok, %{"signedInAs" => "cups", "tokenSource" => "entered"}} = context.reply

      ~s("Using this machine's) <> _ ->
        assert {:ok, %{"signedInAs" => "cups", "tokenSource" => "env"}} = context.reply

      _ ->
        assert {:error, _, %{"_tag" => "DeviceSimlockIdentityError", "reason" => reason}} =
                 context.reply

        assert reason =~ Map.fetch!(@shown, shown)
    end

    context
  end

  step "the pool's Android workers were reconnecting when the MC last listed its devices",
       context do
    context = pool(context, %{})
    {result, context} = agent(context, "device_list", %{})
    assert ["iPhone 17"] = pool_devices(result)
    context
  end

  step "an agent lists devices again once they are back", context do
    FakeSimlock.models(context.gateways["pool.example"], %{
      "ios" => %{"iPhone 17" => ["26.1"]},
      "android" => %{"Pixel 9" => ["16"]}
    })

    {result, context} = agent(context, "device_list", %{})
    Map.put(context, :agent_result, result)
  end

  step "the pool's Android devices are listed", context do
    assert "Pixel 9" in pool_devices(context.agent_result)
    context
  end

  step ~r/^the user opened a device from the Simlock pool with a lease age limit of (?<minutes>\d+) minutes$/,
       %{args: [minutes]} = context do
    clock = :atomics.new(1, [])
    World.put_app_env(:simlock_clock, fn -> :atomics.get(clock, 1) end)
    # Each renewal follows the last at once: the clock is what says how old the lease is.
    World.put_app_env(:simlock_renew_interval, 1)
    context = pool(context, %{"maxLeaseMinutes" => String.to_integer(minutes)})
    {{:ok, _}, context} = open_pool(context, "t1")
    Map.put(context, :clock, clock)
  end

  step "the device stays open", context do
    :atomics.put(context.clock, 1, 60 * 60_000 - 1)
    context
  end

  step "its lease is renewed while it is open", context do
    # Two, as one could be of before the clock moved.
    for _ <- 1..2, do: event(context, {:renewed, "lease-1"})
    assert FakeSimlock.leases(context.gateways["pool.example"]) == ["lease-1"]
    context
  end

  step ~r/^the lease is returned to the pool after (?<minutes>\d+) minutes$/,
       %{args: [minutes]} = context do
    :atomics.put(context.clock, 1, String.to_integer(minutes) * 60_000)
    returned(context, "lease-1")
  end

  step "a device is leased from the Simlock pool", context do
    context = pool(context, %{})
    {{:ok, %{"deviceId" => "lease-1"}}, context} = open_pool(context, "t1")
    context
  end

  step "the user closes the device", context do
    {reply, context} =
      World.call(context, "device.close", %{
        "threadId" => "t1",
        "hostId" => @pool,
        "deviceId" => "lease-1"
      })

    assert {:ok, _} = reply
    context
  end

  step "the user removes the Simlock pool", context do
    :ok = write_pools(%{@pool => nil})
    context
  end

  step "the lease is returned to the pool", context do
    returned(context, "lease-1")
  end

  step ~r/^the Simlock pool allows 2 devices and 2 are leased$/, context do
    context = pool(context, %{"maxLeases" => 2})
    {{:ok, _}, context} = open_pool(context, "t1")
    {{:ok, _}, context} = open_pool(context, "t2")
    context
  end

  step "another thread opens a device from the pool", context do
    {reply, context} = open_pool(context, "t3")
    Map.put(context, :reply, reply)
  end

  step "the user is told the pool's device limit is reached", context do
    assert reason(context.reply) =~ "device limit is reached: Lab pool is limited to 2 at once"
    assert length(FakeSimlock.leases(context.gateways["pool.example"])) == 2
    context
  end

  # --- helpers --------------------------------------------------------------------------

  # Expo's API, which signs each credential in as an account named after it.
  defp expo(%{expo: _} = context), do: context

  defp expo(context) do
    World.put_env("HOME", Mc.tmp_dir(context.mc, "home"))
    unset_env("EXPO_TOKEN")

    viewer = fn conn ->
      credential =
        case Map.new(conn.req_headers) do
          %{"authorization" => "Bearer " <> token} -> token
          %{"expo-session" => session} -> session
        end

      actor = %{"__typename" => "User", "username" => account(credential), "accounts" => []}
      {200, %{"data" => %{"meActor" => actor}}}
    end

    {url, log} = FakeHttp.start(%{"/graphql" => viewer})
    World.put_app_env(:expo_graphql_url, url <> "/graphql")
    save_eas(nil)
    Map.put(context, :expo, log)
  end

  # Not the credential itself, which nothing the MC sends may hold.
  defp account(credential), do: "account-#{:erlang.phash2(credential)}"

  defp fallbacks do
    World.put_env("EXPO_TOKEN", @env_token)
    eas_login()
  end

  defp eas_login do
    dir = Path.join(System.fetch_env!("HOME"), ".expo")
    File.mkdir_p!(dir)
    state = %{"auth" => %{"sessionSecret" => @login, "username" => "julius"}}
    File.write!(Path.join(dir, "state.json"), JSON.encode!(state))
  end

  defp save_eas(token) do
    host = %{"label" => "Cloud iPhone", "accessToken" => token}
    :ok = World.merge_settings(%{"easDeviceHosts" => %{@eas => host}})
  end

  defp check_account(context), do: World.call(context, "device.easAccount", %{"hostId" => @eas})

  defp subscribed_settings(context) do
    id = System.unique_integer([:positive])

    client =
      Mc.sub(World.client(context), id, %{"type" => "config", "mc" => Atom.to_string(node())})

    {frame, client} = Mc.await_config(client, id)
    {frame["config"]["settings"], World.put_client(context, client)}
  end

  # The 1Password provider "Work", where the scenario has not set it up in a step.
  defp work(context) do
    op = FakeOp.install(Mc.tmp_dir(context.mc, "op"))
    Mc.ensure(HalC2.SecretResolver)

    :ok =
      World.merge_settings(%{
        "secretProviders" => %{
          "work" => %{
            "kind" => "one_password",
            "label" => "Work",
            "config" => %{"account" => "team.1password.com"}
          }
        }
      })

    Map.put(context, :op, op)
  end

  defp ref(reference), do: %{"provider" => "work", "reference" => reference}

  # A gateway standing in for the one at `url`, taking `tokens`. The first takes this
  # machine's own agent-device settings away; a later one leaves what the scenario set.
  defp gateway(context, url, tokens) do
    if context[:gateways] == nil do
      unset_env("AGENT_DEVICE_DAEMON_BASE_URL")
      unset_env("AGENT_DEVICE_DAEMON_AUTH_TOKEN")
    end

    Mc.ensure(HalC2.Devices.Simlock)
    gateways = Map.put(context[:gateways] || %{}, origin(url), FakeSimlock.start(tokens: tokens))
    Map.put(context, :gateways, gateways)
  end

  defp origin(url), do: URI.parse(url).host

  # The gateway this machine's own agent-device is set to use.
  defp machine_gateway(%{url: url}) do
    World.put_env("AGENT_DEVICE_DAEMON_BASE_URL", url <> "/v1/agent-device")
    World.put_env("AGENT_DEVICE_DAEMON_AUTH_TOKEN", @machine_token)
  end

  # A pool at "https://pool.example" with a saved token the gateway takes.
  defp pool(context, fields) do
    context = gateway(context, "https://pool.example", %{@pool_token => @agent})
    fields = Map.put(fields, "agentToken", %{"value" => @pool_token})
    save_pool(context, "pool.example", fields)
    context
  end

  defp save_pool(context, at, fields) do
    url = context.gateways[at].url <> "/v1/agent-device"
    pool = Map.merge(%{"label" => "Lab pool", "gatewayUrl" => url}, fields)
    :ok = write_pools(%{@pool => pool})
  end

  # The save is over once the pools' server has it.
  defp write_pools(pools) do
    :ok =
      World.merge_settings(%{
        "enableDeviceSupport" => true,
        "enableAgentDeviceAccess" => true,
        "simlockDeviceHostsEnabled" => true,
        "simlockDeviceHosts" => pools
      })

    :sys.get_state(HalC2.Devices.Simlock)
    :ok
  end

  defp save_token(context, reference) do
    save_pool(context, "pool.example", %{"agentToken" => %{"secret" => ref(reference)}})
    SecretResolver.await_idle()
  end

  defp open_pool(context, thread) do
    World.call(context, "device.open", %{
      "threadId" => thread,
      "hostId" => @pool,
      "deviceId" => "simlock:ios:iPhone 17",
      "platform" => "ios"
    })
  end

  defp agent(context, name, arguments) do
    Mc.ensure(HalC2.Mcp)
    %{authorization: auth} = HalC2.Mcp.server("agent-thread", "codex")
    params = %{"name" => name, "arguments" => arguments}
    request = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => params}
    {200, %{"result" => result}} = HalC2.Mcp.handle(auth, JSON.encode!(request))
    {result, context}
  end

  defp pool_devices(%{"structuredContent" => %{"devices" => devices}}),
    do: for(%{"hostId" => @pool, "name" => name} <- devices, do: name)

  defp tokens_sent(gateway),
    do: gateway |> FakeSimlock.requests() |> Enum.map(& &1.token) |> Enum.uniq()

  defp reason({:error, _, %{"_tag" => "DeviceHostUnavailableError", "reason" => reason}}),
    do: reason

  defp returned(context, id) do
    event(context, {:returned, id})
    assert FakeSimlock.leases(context.gateways["pool.example"]) == []
    context
  end

  defp event(context, event) do
    url = context.gateways["pool.example"].url
    assert_receive {:simlock, ^url, ^event}, HalC2.Test.Wait.ms()
  end

  defp unset_env(name) do
    World.put_env(name, "")
    System.delete_env(name)
  end

  defp put_host(context, label, target) do
    host = %{"id" => World.slug(label), "label" => label, "target" => target}
    put_in(context, [:device_hosts, label], host)
  end

  # Every platform of the host is unavailable, for `reason` when given.
  defp assert_unavailable(reply, config, reason \\ nil) do
    assert {:ok, %{"hosts" => hosts}} = reply
    host = Enum.find(hosts, &(&1["id"] == config["id"]))
    assert %{"kind" => "ssh", "platforms" => [_ | _] = platforms} = host

    for platform <- platforms do
      assert %{"available" => false, "reason" => said} = platform
      assert said =~ "Run HAL-C2 on #{config["target"]}"
      if reason, do: assert(said == reason)
    end
  end
end
