defmodule HalC2.Steps.Settings.ProvidersPanel do
  @moduledoc """
  Steps for features/settings/providers-panel.feature: what the Providers settings
  page asks of an MC.

  The page is two sockets subscribed to the MC's config ("default", and "other"
  for a second client). The environment has an ACP agent "gemini", an
  `acpRegistry` instance of the registry agent "gemini-cli", run as the fake ACP
  agent (`test/support/fake_acp.py`) with a state file, so separate runs of it
  (probes, session and provider calls) show what it was asked. The ACP Registry is
  served from the MC's home: "gemini-cli" ships a binary for this machine.
  """
  use Cucumber.StepDefinition
  import HalC2.Test.Shell, only: [sh: 1]
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Steps.Settings.Updates
  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.CallTrace
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @fake_acp Path.expand("../../support/fake_acp.py", __DIR__)
  @fake_claude Path.expand("../../support/fake_claude.py", __DIR__)
  @instance "gemini"

  step "the user has opened the Providers settings for the environment {string}",
       %{args: [_label]} = context do
    # The machine's own Codex and Claude never run here; the Updates rule installs a fake.
    World.put_app_env(:codex_command, ["hal-c2-test-no-codex"])
    World.put_app_env(:claude_command, ["hal-c2-test-no-claude"])

    context = registry(context)
    state = Path.join(context.mc.home, "gemini-state.json")
    auth = Path.join(context.mc.home, "gemini-signed-in")
    File.write!(auth, "signed in")

    World.put_app_env(:acp_commands, %{@instance => ["python3", "-u", @fake_acp]})
    HalC2.Acp.forget(@instance)
    ExUnit.Callbacks.on_exit(fn -> HalC2.Acp.forget(@instance) end)

    context =
      World.update_settings(context, %{
        "providerInstances" => %{
          @instance => %{
            "driver" => "acpRegistry",
            "displayName" => "Gemini",
            "config" => %{"agentId" => "gemini-cli"},
            "environment" => [
              %{"name" => "FAKE_ACP_STATE", "value" => state},
              %{"name" => "FAKE_AUTH_FILE", "value" => auth}
            ]
          }
        }
      })

    # The MC read the agent when it was added.
    :ok = HalC2.Acp.reload(@instance)
    assert %{"models" => [_ | _]} = HalC2.Acp.entry(@instance)

    context
    |> World.put_client(Mc.config(World.client(context)))
    |> World.put_client("other", Mc.config(Mc.connect(context.mc)))
    |> Map.merge(%{acp_state: state, acp_auth: auth, acp_calls: length(calls(state))})
  end

  # --- refreshing ------------------------------------------------------------------------

  step "the MC reads each provider's installation, sign-in and models again", context do
    assert {:ok, %{"providers" => providers}} = context.reply
    assert %{"version" => "1.18.0", "models" => [_ | _]} = gemini(providers)
    # An agent that answers may still be signed out, so its sign-in is unknown until the
    # user signs in from here.
    assert %{"auth" => %{"status" => "unknown"}} = gemini(providers)

    # The agent was started again, initialized (installation and version) and
    # asked for a session (sign-in and models).
    assert ["initialize", "session/new" | _] =
             Enum.drop(calls(context.acp_state), context.acp_calls)

    # Its sign-in is read each time: signed out meanwhile, a refresh finds it so.
    File.rm!(context.acp_auth)

    {reply, context} =
      World.call_keeping(context, "server.refreshProviders", %{}, "default", 60_000)

    assert {:ok, %{"providers" => providers}} = reply
    assert %{"auth" => %{"status" => "unauthenticated"}} = gemini(providers)

    context
  end

  step "every connected client receives the new provider list", context do
    Enum.reduce(["default", "other"], context, fn name, context ->
      # A frame sent while the agent is still read lists no models yet.
      {_frame, client} =
        Mc.await(World.client(context, name), fn frame ->
          providers_frame?(frame) and match?(%{"models" => [_ | _]}, gemini(frame["providers"]))
        end)

      World.put_client(context, name, client)
    end)
  end

  # --- a check that ends after what it checked changed --------------------------------------

  # An added Codex instance the user calls "codex". Its Codex says it runs, and dies once the
  # scenario lets it go on.
  step "the user refreshed provider status and the {string} check is still running",
       %{args: ["codex"]} = context do
    context = World.fake_providers(context)
    [started, go] = fifos(context, ["codex-started", "codex-go"])

    old =
      codex(context, "old", "7.7.7", """
      echo started > #{sh(started)}
      read _ < #{sh(go)}
      echo "the old Codex broke" >&2
      exit 3
      """)

    context = save_codex(context, &Map.put(&1, "codex_added", codex_instance(context, old)))

    # Applied settings are checked, as on an MC that has been up a while.
    test = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:hal_c2, :model_refresh, :sign_ins],
      fn _event, _measurements, %{again: again}, _ -> send(test, {:settings_checked, again}) end,
      nil
    )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler) end)

    ExUnit.Callbacks.start_supervised!(
      {HalC2.ModelRefresh, interval: :timer.minutes(15), retry: :timer.minutes(1)}
    )

    context = refreshing(context, %{"refreshModels" => true})
    {"started\n", 0} = System.cmd("cat", [started])
    Map.put(context, :old_check, go)
  end

  step "the user changes its binary path before the check finishes", context do
    new = codex(context, "new", "8.8.8", "exec #{sh(context.fakes.codex)} \"$@\"")
    context = save_codex(context, &Map.put(&1, "codex_added", codex_instance(context, new)))
    settings_checked()
    assert %{"status" => "ready", "version" => "8.8.8"} = added(HalC2.Environment.providers())
    refreshed(context, context.old_check)
  end

  step ~r/^the user removes "codex" before the check finishes$/, context do
    context = save_codex(context, &Map.delete(&1, "codex_added"))
    settings_checked()
    refreshed(context, context.old_check)
  end

  step ~r/^"codex" shows the status read from the new binary path$/, context do
    for providers <- [context.providers, HalC2.Environment.providers()] do
      assert %{"status" => "ready", "version" => "8.8.8", "models" => [_ | _]} =
               entry = added(providers)

      refute Map.has_key?(entry, "message")
    end

    context
  end

  step ~r/^"codex" stays removed$/, context do
    assert added(context.providers) == nil
    assert added(HalC2.Environment.providers()) == nil
    # Nor is what the check found kept for an instance added under its name later.
    assert HalC2.Codex.Provider.check_state("codex_added") == :pending
    context
  end

  # On a Codex home of the scenario's own.
  defp codex_instance(context, binary) do
    config = %{"binaryPath" => binary, "homePath" => Path.join(context.mc.home, "codex-home")}
    %{"driver" => "codex", "displayName" => "codex", "config" => config}
  end

  defp added(providers), do: Enum.find(providers, &(&1["instanceId"] == "codex_added"))

  defp save_codex(context, fun) do
    Acp.write_settings(context, fn settings ->
      Map.update(settings, "providerInstances", fun.(%{}), fun)
    end)
  end

  defp settings_checked do
    assert_receive {:settings_checked, again}, 30_000
    if again, do: settings_checked(), else: :ok
  end

  # A Codex reporting `version` that runs `script` as its app-server.
  defp codex(context, name, version, script) do
    path = Path.join(context.mc.home, "codex-#{name}/codex")
    File.mkdir_p!(Path.dirname(path))

    File.write!(path, """
    #!/bin/sh
    if [ "$1" = "--version" ]; then echo #{sh("codex-cli #{version}")}; exit 0; fi
    #{script}
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp fifos(context, names) do
    for name <- names do
      path = Path.join(context.mc.home, name)
      {_, 0} = System.cmd("mkfifo", [path])
      ExUnit.Callbacks.on_exit(fn -> let_go(path) end)
      path
    end
  end

  # Whoever waits on the fifo goes on, now or when it comes to it.
  defp let_go(path),
    do: System.cmd("sh", ["-c", "test ! -p #{sh(path)} || echo go 1<>#{sh(path)}"])

  # A refresh the "other" client asked for, which is answered in `refreshed/2`.
  defp refreshing(context, input) do
    id = System.unique_integer([:positive])

    client =
      Mc.rpc(
        World.client(context, "other"),
        context.mc.environment,
        id,
        "server.refreshProviders",
        input
      )

    context |> World.put_client("other", client) |> Map.put(:refresh, id)
  end

  defp refreshed(context, go) do
    let_go(go)

    {%{"t" => "rpc.result", "result" => %{"providers" => providers}}, client} =
      Mc.await(World.client(context, "other"), Mc.reply?(context.refresh), 60_000)

    context |> World.put_client("other", client) |> Map.put(:providers, providers)
  end

  # The agent asks for a sign-in, and each run of it waits until the scenario lets it go on.
  step "an ACP Registry agent that needs sign-in checks its sign-in in the background",
       context do
    File.rm!(context.acp_auth)
    [started1, go1, started2, go2] = fifos(context, ~w(started-1 go-1 started-2 go-2))
    home = context.mc.home
    script = Path.join(home, "gemini-gated")

    File.write!(script, """
    #!/bin/sh
    n=1
    while ! mkdir #{sh(home)}/run-$n 2>/dev/null; do n=$((n+1)); done
    echo started > #{sh(home)}/started-$n
    read _ < #{sh(home)}/go-$n
    exec python3 -u #{sh(@fake_acp)} "$@"
    """)

    File.chmod!(script, 0o755)
    World.put_app_env(:acp_commands, %{@instance => [script]})
    CallTrace.calls({HalC2.Scratch, :dir, 1}, [["hal-c2-acp"]])
    HalC2.Acp.forget(@instance)
    # A listing has an agent nothing is known of checked.
    assert %{"message" => "Checking ACP authentication" <> _} = HalC2.Acp.entry(@instance)
    {"started\n", 0} = System.cmd("cat", [started1])
    assert_receive {:trace, check, :call, _}, 30_000
    ends = Process.monitor(check)
    Map.merge(context, %{background: go1, background_ends: ends, refresh: {started2, go2}})
  end

  step "the user refreshes provider status and that check ends before the refresh does",
       context do
    {started, go} = context.refresh
    context = refreshing(context, %{"instanceId" => @instance, "refreshModels" => true})
    {"started\n", 0} = System.cmd("cat", [started])
    let_go(context.background)
    ends = context.background_ends
    assert_receive {:DOWN, ^ends, :process, _, :normal}, 30_000
    refreshed(context, go)
  end

  step "the agent shows that it needs sign-in and offers to sign in", context do
    for providers <- [context.providers, HalC2.Environment.providers()] do
      assert %{
               "status" => "error",
               "auth" => %{"status" => "unauthenticated"},
               "setup" => %{"canAuthenticate" => true},
               "message" => "Sign in to use this agent."
             } = gemini(providers)
    end

    context
  end

  step "it is not shown as available while still checking", context do
    # The clients are told too, and nothing after that takes it back.
    {_, client} =
      Mc.await(World.client(context), fn frame ->
        providers_frame?(frame) and
          gemini(frame["providers"])["auth"]["status"] == "unauthenticated"
      end)

    for providers <- [context.providers, HalC2.Environment.providers()] do
      refute gemini(providers)["status"] == "ready"
      refute gemini(providers)["message"] =~ "Checking"
    end

    World.put_client(context, client)
  end

  # --- secret settings --------------------------------------------------------------------

  # Its name does not say it is a secret: only how the provider describes it does.
  step "a provider offers a setting that is entered like a password", context do
    describe_phrase(context)
  end

  step "the user saves a value for it", context do
    save_phrase(context, "open sesame")
  end

  step "its value is stored as a secret", context do
    assert HalC2.Settings.instance_setting("acme_work", "phrase") == "open sesame"
    holding = files_holding(context.mc.home, "open sesame")
    assert [file] = holding
    assert Path.basename(Path.dirname(file)) == "secrets"
    assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600
    context
  end

  step "the page shows it as a stored secret that a new value replaces", context do
    # What the page draws the field from: that it is a secret, and that one is stored.
    assert [%{"key" => "phrase", "secret" => true}] =
             Fixtures.entry("acme")["provider"]["instanceSettings"]

    {shown, context} = shown_phrase(context)
    assert shown == "••••••"

    # Saved again untouched it is kept.
    context = save_phrase(context, shown)
    assert HalC2.Settings.instance_setting("acme_work", "phrase") == "open sesame"

    context = save_phrase(context, "close sesame")
    assert HalC2.Settings.instance_setting("acme_work", "phrase") == "close sesame"
    assert [] = files_holding(context.mc.home, "open sesame")
    assert {"••••••", context} = shown_phrase(context)
    context
  end

  step "the user has saved a value for it", context do
    save_phrase(context, "open sesame")
  end

  step "the provider's plugin has been removed", context do
    context = Fixtures.remove(context, "acme")
    assert HalC2.Plugins.instance_settings("acme") == []
    context
  end

  step "the user replaces the value", context do
    save_phrase(context, "close sesame")
  end

  step "the new value is stored as a secret and the old one is forgotten", context do
    assert HalC2.Settings.instance_setting("acme_work", "phrase") == "close sesame"
    assert [file] = files_holding(context.mc.home, "close sesame")
    assert Path.basename(Path.dirname(file)) == "secrets"
    assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600
    assert [] = files_holding(context.mc.home, "open sesame")
    context
  end

  step "the page shows it as a stored secret", context do
    assert {"••••••", context} = shown_phrase(context)
    context
  end

  step "a provider setting was saved as plain text before anything said it is a secret",
       context do
    context = Fixtures.ensure(context)
    assert HalC2.Plugins.instance_settings("acme") == []
    instance = %{"driver" => "acme", "config" => %{"phrase" => "open sesame"}}
    World.update_settings(context, %{"providerInstances" => %{"acme_work" => instance}})
  end

  step "the MC cannot write to its secret store", context do
    # Only the save below stores it, not the MC trying again by itself.
    World.put_app_env(:seal_retry_ms, {3_600_000, 3_600_000})
    # What it holds is kept aside, and a file stands where its folder goes.
    File.mkdir_p!(secrets())
    File.rename!(secrets(), secrets() <> ".aside")
    File.write!(secrets(), "")
    context
  end

  step "a plugin says the setting is entered like a password", context do
    context = describe_phrase(context)
    # The MC has tried to store it, and could not.
    :sys.get_state(HalC2.Settings)
    assert [file] = files_holding(context.mc.home, "open sesame")
    assert Path.basename(file) == "settings.json"
    context
  end

  step "a client that connects now is not sent its value", context do
    client = Mc.sub(Mc.connect(context.mc), 1, %{"type" => "config", "mc" => "#{node()}"})

    {last, frames, _client} =
      Mc.ws_client().recv_until(client, &(&1["t"] == "config.usageLimitSources"), 30_000)

    refute inspect([last | frames], limit: :infinity, printable_limit: :infinity) =~ "sesame"

    assert [config] = for(%{"t" => "config", "config" => config} <- frames, do: config)
    assert %{"acme_work" => instance} = config["settings"]["providerInstances"]
    assert instance["config"]["phrase"] == "••••••"
    context
  end

  step "the MC can write to its secret store again", context do
    File.rm!(secrets())
    File.rename!(secrets() <> ".aside", secrets())
    context
  end

  step "the user saves the page as it is", context do
    {read, context} = World.call!(context, "hal-c2.readSettings")
    {reply, context} = World.call!(context, "hal-c2.writeSettings", read)
    refute inspect(reply, limit: :infinity, printable_limit: :infinity) =~ "sesame"
    context
  end

  step "nothing in the MC's secret store can be deleted", context do
    # Only the step below has the MC try again.
    World.put_app_env(:seal_retry_ms, {3_600_000, 3_600_000})
    read_only()
    context
  end

  step "the user clears the secret setting", context do
    save_phrase(context, "")
  end

  step "the provider no longer gets the old value", context do
    assert HalC2.Settings.instance_setting("acme_work", "phrase") == nil
    assert {"", context} = shown_phrase(context)
    context
  end

  step "the user turns the provider off", context do
    save_phrase(context, "", false)
  end

  step "the provider is saved as turned off", context do
    {%{"settings" => settings}, context} = World.call!(context, "hal-c2.readSettings")
    assert settings["providerInstances"]["acme_work"]["enabled"] == false
    {:ok, saved} = HalC2.Settings.saved()
    assert saved["providerInstances"]["acme_work"]["enabled"] == false
    context
  end

  step "the MC can delete from its secret store again", context do
    writable_again()
    context
  end

  step "nothing of the old value is left in the secret store", context do
    assert [] = files_holding(context.mc.home, "open sesame")
    assert [] = Path.wildcard(Path.join(secrets(), "provider-setting-*"))
    context
  end

  step "the MC's disk turns read-only during the next save", context do
    World.put_app_env(:seal_retry_ms, {3_600_000, 3_600_000})
    World.put_app_env(:host_tokens_hook, {__MODULE__, :turn_read_only, []})
    context
  end

  step "the user tries to replace the stored secret", context do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    settings =
      put_in(settings, ["providerInstances", "acme_work", "config", "phrase"], "close sesame")

    {reply, context} =
      World.call(context, "hal-c2.writeSettings", %{
        "settings" => settings,
        "version" => version
      })

    Map.put(context, :refused, reply)
  end

  step "the user is told the secret setting could not be saved", context do
    assert {:error, message, %{"_tag" => "ServerSettingsError"}} = context.refused
    assert message =~ "read-only file system"
    refute inspect(context.refused, limit: :infinity, printable_limit: :infinity) =~ "sesame"
    context
  end

  step "the MC's disk can be written again", context do
    World.put_app_env(:host_tokens_hook, nil)
    writable_again()
    context
  end

  step "the provider still gets the value saved before", context do
    assert HalC2.Settings.instance_setting("acme_work", "phrase") == "open sesame"
    assert {"••••••", context} = shown_phrase(context)
    assert [] = files_holding(context.mc.home, "close sesame")
    context
  end

  # The save's new secret is in the store by now, and the document not yet written.
  def turn_read_only(:stored) do
    read_only()
    raise File.Error, reason: :erofs, action: "write to file", path: "settings.json"
  end

  def turn_read_only(_stage), do: :ok

  # Nothing in the store can be made, moved or deleted. A folder where a secret is written
  # before it is moved into place keeps one from being stored.
  defp read_only do
    for file <- Path.wildcard(Path.join(secrets(), "provider-*.bin")),
        do: File.mkdir_p!(file <> ".tmp")

    File.chmod!(secrets(), 0o500)
  end

  # And the MC's next try at what it left there has come.
  defp writable_again do
    File.chmod!(secrets(), 0o700)
    for dir <- Path.wildcard(Path.join(secrets(), "*.tmp")), do: File.rmdir!(dir)
    send(HalC2.Settings, :seal_provider_settings)
    :sys.get_state(HalC2.Settings)
  end

  defp secrets, do: Path.join(HalC2.Paths.data_dir(), "secrets")

  defp describe_phrase(context) do
    fields = [%{key: "phrase", label: "Phrase", type: "text", secret: true}]

    context
    |> Fixtures.install("acme", Fixtures.provider("acme", instance_settings: fields))
    |> Fixtures.enable("acme")
  end

  # A save as a client makes it: the document it read, with the field in it. Every other
  # client is told of the save, and not of the value.
  defp save_phrase(context, phrase, enabled \\ true) do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    instance = %{"driver" => "acme", "enabled" => enabled, "config" => %{"phrase" => phrase}}
    settings = put_in(settings, ["providerInstances", "acme_work"], instance)

    {reply, context} =
      World.call!(context, "hal-c2.writeSettings", %{
        "settings" => settings,
        "version" => version
      })

    refute inspect(reply, limit: :infinity, printable_limit: :infinity) =~ "sesame"

    {frame, other} =
      Mc.await(World.client(context, "other"), fn frame ->
        get_in(frame, ["settings", "providerInstances", "acme_work"]) != nil
      end)

    refute inspect(frame, limit: :infinity, printable_limit: :infinity) =~ "sesame"
    World.put_client(context, "other", other)
  end

  defp shown_phrase(context) do
    {%{"settings" => settings}, context} = World.call!(context, "hal-c2.readSettings")
    {get_in(settings, ["providerInstances", "acme_work", "config", "phrase"]), context}
  end

  defp files_holding(home, text) do
    for file <- Path.wildcard(Path.join(home, "**"), match_dot: true),
        File.regular?(file),
        String.contains?(File.read!(file), text),
        do: file
  end

  # --- the ACP Registry ------------------------------------------------------------------

  step "the user searches the ACP Registry for {string}", %{args: [query]} = context do
    {reply, context} =
      HalC2.Test.AcpFixtures.with_runners(context, fn ->
        World.call(context, "server.searchAcpRegistry", %{"query" => query})
      end)

    listing =
      case reply do
        {:ok, %{"agents" => agents}} -> Enum.map(agents, & &1["id"])
        other -> flunk("the ACP Registry search did not succeed: #{inspect(other)}")
      end

    context |> Map.put(:reply, reply) |> Map.put(:listing, listing)
  end

  # Entered by hand: preparing the agent by its id still installs it, and an
  # instance added from it still runs (the fake ACP agent answers for it).
  step "{string} can still be entered by hand, and an instance already added from it keeps working",
       %{args: [agent]} = context do
    {{:ok, %{"agentId" => ^agent, "prepared" => true}}, context} =
      World.call(context, "server.prepareAcpRegistryAgent", %{"agentId" => agent})

    instance = "twin-#{agent}"
    commands = Application.get_env(:hal_c2, :acp_commands, %{})
    World.put_app_env(:acp_commands, Map.put(commands, instance, ["python3", "-u", @fake_acp]))
    HalC2.Acp.forget(instance)
    ExUnit.Callbacks.on_exit(fn -> HalC2.Acp.forget(instance) end)

    context =
      World.update_settings(context, %{
        "providerInstances" => %{
          instance => %{
            "driver" => "acpRegistry",
            "displayName" => agent,
            "config" => %{"agentId" => agent},
            "environment" => [
              %{"name" => "FAKE_ACP_STATE", "value" => context.acp_state},
              %{"name" => "FAKE_AUTH_FILE", "value" => context.acp_auth}
            ]
          }
        }
      })

    :ok = HalC2.Acp.reload(instance)
    assert %{"models" => [_ | _]} = HalC2.Acp.entry(instance)
    context
  end

  # "gemini-mac" has no build for this machine; "atlas" does not match.
  step "the compatible agents matching {string} are listed best first",
       %{args: [_query]} = context do
    assert {:ok, %{"agents" => agents}} = context.reply
    assert Enum.map(agents, & &1["id"]) == ["gemini-cli", "lite-gemini", "helper"]
    assert %{"distribution" => "binary", "integrity" => "sha256"} = hd(agents)
    context
  end

  step "the MC prepares the agent's current version for this machine", context do
    assert {:ok,
            %{
              "agentId" => "gemini-cli",
              "version" => "1.2.3",
              "distribution" => "binary",
              "prepared" => true
            }} = context.reply

    exe =
      Path.join([
        context.mc.home,
        "tools/gemini-cli/1.2.3",
        HalC2.Acp.Catalog.platform(),
        "bin/gemini"
      ])

    assert File.regular?(exe)
    context
  end

  step "a provider instance uses the registry agent {string}", %{args: [agent]} = context do
    {_, context} = World.call!(context, "server.prepareAcpRegistryAgent", %{"agentId" => agent})

    assert get_in(HalC2.Settings.settings(), ["providerInstances", @instance, "config", "agentId"]) ==
             agent

    Map.put(context, :agent, agent)
  end

  step "the MC is asked to uninstall {string}", %{args: [agent]} = context do
    {reply, context} =
      World.call(context, "server.uninstallAcpRegistryManagedBinary", %{"agentId" => agent})

    Map.put(context, :reply, reply)
  end

  step "the uninstall is refused", context do
    assert {:ok, %{"agentId" => agent, "removed" => false}} = context.reply
    assert File.dir?(Path.join([context.mc.home, "tools", agent]))
    context
  end

  # --- native sessions -------------------------------------------------------------------

  step "the agent {string} has a native session for the project {string}",
       %{args: [@instance, project]} = context do
    native_session(context, project, "old-1")
  end

  step "the agent {string} has a native session that was not imported",
       %{args: [@instance]} = context do
    native_session(context, "hal-c2", "old/2")
  end

  step "the user imports that session", context do
    import_session(context)
  end

  step "a native session was imported as a thread", context do
    context |> native_session("hal-c2", "old-1") |> import_session()
  end

  step ~r/^a thread continuing the session is created in "(?<project>[^"]+)"$/,
       %{args: [project]} = context do
    assert {:ok, %{"threadId" => thread_id, "imported" => true}} = context.reply
    project_id = World.project(context, project).id
    World.await_row(thread_id, &(&1["projectId"] == project_id))

    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))

    assert [%{"providerInstanceId" => @instance, "nativeThreadRef" => %{"nativeId" => "old-1"}}] =
             HalC2.StreamState.list(state, "provider-thread")

    assert %{"importedThreadId" => ^thread_id} = listed(context, "old-1")
    context
  end

  step "the user is told to delete the imported thread first", context do
    assert {:error, "Delete the imported HAL-C2 thread before deleting its native ACP session.",
            %{"_tag" => "AcpRegistryOperationError", "reason" => "session_delete_failed"}} =
             context.reply

    # A check of the agent deletes the session it opened itself, but never this one.
    refute context.acp_session["sessionId"] in state(context.acp_state)["deleted"]
    context
  end

  step "the user deletes it and confirms", context do
    {reply, context} = World.call(context, "server.deleteAcpRegistrySession", context.acp_session)
    Map.put(context, :reply, reply)
  end

  step "the session is deleted by the agent", context do
    assert {:ok, %{"deleted" => true}} = context.reply
    assert "old/2" in state(context.acp_state)["deleted"]
    assert listed(context, "old/2") == nil
    context
  end

  # --- model providers and sign-in -------------------------------------------------------

  step "the user sets the agent's model provider to {string} with an authorization header",
       %{args: [url]} = context do
    context = ensure_project(context, "hal-c2")

    input =
      Map.merge(panel_input(context), %{
        "providerId" => "openai",
        "apiType" => "openai",
        "baseUrl" => url,
        "headers" => %{"Authorization" => "Bearer test-token"}
      })

    {_, context} = World.call!(context, "server.setAcpRegistryProvider", input)
    Map.put(context, :base_url, url)
  end

  step "the agent uses that base URL", context do
    {current, context} = current_provider(context)
    assert current == %{"apiType" => "openai", "baseUrl" => context.base_url}
    assert state(context.acp_state)["headers"] == %{"Authorization" => "Bearer test-token"}
    context
  end

  step "the user disables that model provider", context do
    input = Map.put(panel_input(context), "providerId", "openai")
    {result, context} = World.call!(context, "server.disableAcpRegistryProvider", input)
    assert result == %{"disabled" => true}
    context
  end

  step "the agent no longer uses it", context do
    {current, context} = current_provider(context)
    assert current == nil
    context
  end

  step "the user logs out of the agent {string}", %{args: [@instance]} = context do
    {reply, context} =
      World.call(context, "server.logoutAcpRegistry", %{"instanceId" => @instance})

    Map.put(context, :reply, reply)
  end

  step "the agent is signed out and its status is read again", context do
    assert {:ok, %{"loggedOut" => true}} = context.reply
    refute File.exists?(context.acp_auth)

    {_frame, client} =
      Mc.await(
        World.client(context),
        &(providers_frame?(&1) and
            gemini(&1["providers"])["auth"]["status"] == "unauthenticated"),
        5_000
      )

    World.put_client(context, client)
  end

  # --- updates ---------------------------------------------------------------------------

  step ~r/^"Codex" has an update available$/, context do
    context = context |> Updates.install("Codex", "a global npm install") |> Updates.check()
    assert Updates.advisory(context, "Codex")["status"] == "behind_latest"
    context
  end

  # `the user updates "Codex"` is the common `the user updates {string}` step.

  step "the MC runs the Codex updater", context do
    prefix = Path.join(context.mc.home, "npm")
    assert {:ok, %{"providers" => providers}} = context.reply

    assert File.read!(Path.join(prefix, "npm.log")) =~
             "install -g --prefix #{prefix} @openai/codex@latest"

    Map.put(context, :providers, providers)
  end

  step "the provider list is reported again", context do
    assert Updates.advisory(context, "Codex")["currentVersion"] == "9.9.9"

    {_frame, client} =
      Mc.await(
        World.client(context),
        &(providers_frame?(&1) and codex_version(&1["providers"]) == "9.9.9")
      )

    World.put_client(context, client)
  end

  # npm holds Codex's update until the scenario lets it go on. The page asked for it, and
  # what it saves next goes over the same socket.
  step ~r/^"Codex" is currently running a provider update$/, context do
    # Claude is installed too: the page lists a provider only where its CLI is.
    World.put_app_env(:claude_command, ["python3", "-u", @fake_claude])
    context = context |> Updates.install("Codex", "a global npm install") |> Updates.check()
    npm = Path.join([context.mc.home, "npm", "bin", "npm"])
    hold = Path.join(context.mc.home, "codex-update.hold")
    {_, 0} = System.cmd("mkfifo", [hold])
    ExUnit.Callbacks.on_exit(fn -> System.cmd("sh", ["-c", "echo go 1<>#{sh(hold)}"]) end)
    "#!/bin/sh\n" <> script = File.read!(npm)
    File.write!(npm, "#!/bin/sh\nread -r _ < #{sh(hold)}\n" <> script)

    id = System.unique_integer([:positive])
    environment = context.mc.environment
    update = %{"provider" => "codex"}
    client = Mc.rpc(World.client(context), environment, id, "server.updateProvider", update)
    context = World.put_client(context, client)
    {_, context} = provider_list(context, &(codex_update(&1) == "running"))
    Map.merge(context, %{codex_update: id, hold: hold})
  end

  step ~r/^the user disables "Claude" or saves a setting on "Claude"$/, context do
    for {key, value} <- [{"enabled", false}, {"autoCompactWindow", "300000"}], reduce: context do
      context ->
        {read, context} = World.call!(context, "hal-c2.readSettings")
        path = [Access.key("providers", %{}), Access.key("claudeAgent", %{}), key]
        settings = put_in(read["settings"], path, value)
        write = %{"settings" => settings, "version" => read["version"]}
        {_, context} = World.call!(context, "hal-c2.writeSettings", write)
        assert HalC2.Settings.settings()["providers"]["claudeAgent"][key] == value
        assert codex_update(HalC2.Environment.providers()) == "running"
        context
    end
  end

  step ~r/^the change saves immediately without waiting for the "Codex" update to finish$/,
       context do
    # The other client has Claude switched off while Codex still updates.
    {providers, context} = provider_list(context, &(claude(&1)["enabled"] == false))
    assert codex_update(providers) == "running"

    spawn(fn -> System.cmd("sh", ["-c", "echo go > #{sh(context.hold)}"]) end)
    id = context.codex_update
    {reply, client} = Mc.await(World.client(context), &(&1["id"] == id and &1["t"] =~ "rpc."))
    assert %{"t" => "rpc.result", "result" => %{"providers" => providers}} = reply
    assert codex_version(providers) == "9.9.9"

    # The update's end took none of it back.
    assert %{"enabled" => false, "autoCompactWindow" => "300000"} =
             HalC2.Settings.settings()["providers"]["claudeAgent"]

    assert claude(providers)["enabled"] == false
    World.put_client(context, client)
  end

  # The first provider list the other client is sent that `fun` accepts.
  defp provider_list(context, fun) do
    {frame, client} =
      Mc.await(World.client(context, "other"), &(providers_frame?(&1) and fun.(&1["providers"])))

    {frame["providers"], World.put_client(context, "other", client)}
  end

  defp claude(providers), do: Enum.find(providers, &(&1["instanceId"] == "claudeAgent"))

  defp codex_update(providers) do
    codex = Enum.find(providers, &(&1["instanceId"] == "codex"))
    codex["updateState"]["status"]
  end

  # --- what a running update says ---------------------------------------------------------

  # The MC's half of a running update's progress is its `updateState.message`; the
  # clients draw it behind "Updating · ", which these steps take off again.
  @drawn "Updating · "

  step ~r/^"Claude" is behind its latest release$/, context do
    context = context |> Updates.install("Claude", "its own updater") |> Updates.check()
    assert Updates.advisory(context, "Claude")["status"] == "behind_latest"

    # Its installer prints the line a real one would, and every line it draws is handed
    # on, so each step of the update shows.
    World.put_app_env(:provider_update_progress_ms, 0)

    context
    |> Updates.updater_prints("printf 'Downloading 2.1.293... 66%%'\nprintf '\\n'\n")
    |> watch_messages()
  end

  step ~r/^a provider updater redraws a coloured progress bar many times a second$/, context do
    context = context |> Updates.install("Claude", "its own updater") |> Updates.check()

    # Three seconds of frames, each coloured and longer than a message may be.
    context
    |> Map.put(:update_provider, "claudeAgent")
    |> Updates.updater_prints("""
    pad=$(printf 'x%.0s' $(seq 240))
    i=0
    while [ $i -lt 30 ]; do
      printf '\\r\\033[32mDownloading 2.1.293... %s%% %s\\033[0m' "$i" "$pad"
      i=$((i + 1))
      sleep 0.1
    done
    printf '\\n'
    """)
    |> watch_messages()
  end

  step ~r/^a provider updater redraws "Upgrading" with a spinner by moving back to the start of the line$/,
       context do
    context = context |> Updates.install("Claude", "its own updater") |> Updates.check()
    World.put_app_env(:provider_update_progress_ms, 0)

    context
    |> Map.put(:update_provider, "claudeAgent")
    |> Updates.updater_prints("""
    for frame in ⠋ ⠙ ⠹ ⠸ ⠼; do
      printf '\\rUpgrading %s' "$frame"
      sleep 0.05
    done
    printf '\\n'
    """)
    |> watch_messages()
  end

  step ~r/^"Claude" shows "(?<message>[^"]+)"$/, %{args: [shown]} = context do
    assert {:ok, _reply} = context.reply
    shows(context, shown)
  end

  step ~r/^then "(?<message>[^"]+)"$/, %{args: [shown]} = context do
    shows(context, shown)
  end

  step ~r/^then the updater's latest line, such as "(?<line>[^"]+)"$/,
       %{args: [shown]} = context do
    shows(context, shown)
  end

  step "clients are sent its newest line at most once a second", context do
    assert {:ok, _reply} = context.reply
    context = read_messages(context)

    drawn =
      for {at, message} <- context.update_messages, message =~ "Downloading", do: {at, message}

    # Far fewer lines than the 30 frames the installer drew, and a second between each.
    assert length(drawn) in 2..10, "#{length(drawn)} of the installer's lines were handed on"

    # All but the last: the line the installer finished on is always handed on, however
    # recently the one before it went, so the user is left looking at where it got to.
    for [{before, _}, {at, _}] <- drawn |> Enum.drop(-1) |> Enum.chunk_every(2, 1, :discard),
        do: assert(at - before >= 1_000, "two lines went #{at - before}ms apart")

    Map.put(context, :drawn_lines, for({_at, line} <- drawn, do: line))
  end

  step "the line has no colour codes and is cut to 200 characters", context do
    for line <- context.drawn_lines do
      # The installer's own text and nothing else: no part of what it coloured the line
      # with is left at either end of it, and no character a terminal acts on.
      assert line =~ ~r/^Downloading 2\.1\.293\.\.\. \d+% x+$/
      refute line =~ ~r/[\x00-\x1f\x7f]/
      assert String.length(line) <= 200
    end

    assert Enum.any?(context.drawn_lines, &(String.length(&1) == 200)),
           "none of #{inspect(context.drawn_lines)} was cut"

    context
  end

  step ~r/^the update shows only the latest frame, such as "(?<frame>[^"]+)"$/, context do
    assert {:ok, _reply} = context.reply
    context = read_messages(context)
    frames = for {_at, message} <- context.update_messages, message =~ "Upgrading", do: message

    # Upstream #26823: every frame joined into one long line. Each is one frame, or the
    # beginning of one a read was cut in the middle of, and the last is where it got to.
    for frame <- frames, do: assert(frame =~ ~r/^Upgrading( .)?$/u)
    assert List.last(frames) == "Upgrading ⠼"
    context
  end

  # --- helpers ---------------------------------------------------------------------------

  # The ACP Registry, served from the MC's home: "gemini-cli" with a binary for
  # this machine (a script running the fake agent), agents that match "gemini" less
  # well, one without a build for this machine, and one that does not match.
  defp registry(context) do
    served = Mc.tmp_dir(context.mc, "registry")
    script = Path.join(served, "gemini")
    File.write!(script, "#!/bin/sh\nexec python3 -u #{sh(@fake_acp)} \"$@\"\n")
    File.chmod!(script, 0o755)
    archive = Path.join(served, "gemini.tar.gz")

    :ok =
      :erl_tar.create(to_charlist(archive), [{~c"bin/gemini", to_charlist(script)}], [:compressed])

    sha = :crypto.hash(:sha256, File.read!(archive)) |> Base.encode16(case: :lower)

    server =
      Mc.ensure(
        Supervisor.child_spec(
          {Bandit, plug: {Plug.Static, at: "/", from: served}, port: 0, ip: :loopback},
          id: :acp_registry
        )
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    base = "http://127.0.0.1:#{port}"
    here = HalC2.Acp.Catalog.platform()
    elsewhere = Enum.find(["windows-aarch64", "darwin-x86_64"], &(&1 != here))

    binary = fn platform ->
      %{
        "binary" => %{
          platform => %{
            "archive" => "#{base}/gemini.tar.gz",
            "cmd" => "./bin/gemini",
            "sha256" => sha
          }
        }
      }
    end

    agent = fn id, name, description, distribution ->
      %{
        "id" => id,
        "name" => name,
        "version" => "1.2.3",
        "description" => description,
        "authors" => ["Tests"],
        "distribution" => distribution
      }
    end

    File.write!(
      Path.join(served, "registry.json"),
      JSON.encode!(%{
        "version" => "1.0.0",
        "agents" => [
          agent.("helper", "Helper", "Works with Gemini models", %{
            "npx" => %{"package" => "helper@1.2.3"}
          }),
          agent.("gemini-mac", "Gemini Mac", "Gemini on another machine", binary.(elsewhere)),
          agent.("lite-gemini", "Lite Gemini", "A smaller agent", %{
            "uvx" => %{"package" => "lite-gemini==1.2.3"}
          }),
          agent.("gemini-cli", "Gemini CLI", "Google's agent", binary.(here)),
          agent.("atlas", "Atlas", "Maps", binary.(here)),
          # Twins of providers HAL-C2 carries itself: search must not offer
          # them, but each still installs by id (the same fake binary).
          agent.("codex-acp", "Codex ACP", "Codex as an ACP agent", binary.(here)),
          agent.("claude-acp", "Claude ACP", "Claude as an ACP agent", binary.(here)),
          agent.("cursor", "Cursor", "Cursor as an ACP agent", binary.(here)),
          agent.("grok-build", "Grok Build", "Grok as an ACP agent", binary.(here)),
          agent.("opencode", "OpenCode", "OpenCode as an ACP agent", binary.(here)),
          agent.("opencode-v2", "OpenCode V2", "OpenCode as an ACP agent", binary.(here)),
          agent.("pi-acp", "Pi ACP", "Pi as an ACP agent", binary.(here)),
          agent.("antigravity-acp", "Antigravity ACP", "A Gemini ACP agent", binary.(here))
        ]
      })
    )

    World.put_app_env(:acp_registry_url, "#{base}/registry.json")
    :persistent_term.erase({HalC2.Acp.Catalog, :index})
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase({HalC2.Acp.Catalog, :index}) end)
    context
  end

  defp native_session(context, project, session_id) do
    context = ensure_project(context, project)
    context = Map.put(context, :acp_project, project)
    session = listed(context, session_id)
    assert %{"importedThreadId" => nil} = session

    Map.put(
      context,
      :acp_session,
      Map.merge(panel_input(context), %{"sessionId" => session_id, "title" => session["title"]})
    )
  end

  # The thread the import wrote is awaited in the read model, where the MC checks
  # for it before deleting a session.
  defp import_session(context) do
    {reply, context} =
      World.call(context, "server.importAcpRegistrySession", context.acp_session)

    with {:ok, %{"threadId" => thread_id}} <- reply, do: World.await_row(thread_id, & &1)
    Map.put(context, :reply, reply)
  end

  # The agent's session `session_id` for the scenario's project, or nil.
  defp listed(context, session_id) do
    {result, _} = World.call!(context, "server.listAcpRegistrySessions", panel_input(context))
    Enum.find(result["sessions"], &(&1["sessionId"] == session_id))
  end

  defp current_provider(context) do
    {result, context} =
      World.call!(context, "server.listAcpRegistryProviders", panel_input(context))

    assert [%{"providerId" => "openai", "current" => current}] = result["providers"]
    {current, context}
  end

  defp ensure_project(context, title) do
    context = Map.put(context, :acp_project, title)
    if context.projects[title], do: context, else: World.create_project(context, title)
  end

  defp panel_input(context),
    do: %{
      "instanceId" => @instance,
      "projectId" => World.project(context, context.acp_project).id
    }

  defp providers_frame?(frame), do: frame["t"] == "config.providers"

  defp gemini(providers), do: Enum.find(providers, &(&1["instanceId"] == @instance))

  defp codex_version(providers),
    do: Enum.find_value(providers, &(&1["instanceId"] == "codex" && &1["version"]))

  # The next message the MC wrote, which the clients draw behind "Updating · ".
  defp shows(context, shown) do
    expected = String.replace_prefix(shown, @drawn, "")
    {message, context} = next_message(read_messages(context), expected)
    assert message == expected
    context
  end

  # The messages of the update that ran, in the order the MC wrote them, each with when
  # it was taken from the installer's output. They are read from the update's own
  # receipts: the provider list clients are sent gathers changes 200ms at a time
  # (`HalC2.Settings.notify_providers/0`), so it would miss the ones in between.
  defp watch_messages(context) do
    id = {__MODULE__, :update_messages, make_ref()}
    events = for name <- [:state, :progress], do: [:hal_c2, :provider_updates, name]

    :ok =
      :telemetry.attach_many(
        id,
        events,
        fn
          [_, _, :progress], %{at: at}, %{message: message}, pid ->
            send(pid, {:update_message, at, message})

          _event, _measurements, %{status: "running", message: message}, pid ->
            send(pid, {:update_message, System.monotonic_time(:millisecond), message})

          _event, _measurements, _metadata, _pid ->
            :ok
        end,
        self()
      )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(id) end)
    context
  end

  defp read_messages(context), do: Map.put_new_lazy(context, :update_messages, fn -> read([]) end)

  defp read(messages) do
    receive do
      {:update_message, at, message} -> read([{at, message} | messages])
    after
      0 -> Enum.reverse(messages)
    end
  end

  # The next message, past the beginnings of `drawn` that a read cut in the middle of the
  # installer's line leaves (`HalC2.ProviderUpdates.Progress`).
  defp next_message(context, drawn) do
    case context.update_messages do
      [{_at, ^drawn} | rest] ->
        {drawn, Map.put(context, :update_messages, rest)}

      [{_at, message} | rest] ->
        context = Map.put(context, :update_messages, rest)

        if String.starts_with?(drawn, message),
          do: next_message(context, drawn),
          else: {message, context}

      [] ->
        flunk("the update wrote nothing more, expecting #{inspect(drawn)}")
    end
  end

  defp state(path), do: path |> File.read!() |> JSON.decode!()
  defp calls(path), do: if(File.exists?(path), do: state(path)["calls"], else: [])
end
