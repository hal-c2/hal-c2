defmodule HalC2.PluginsHostProvidersTest do
  use ExUnit.Case, async: false

  alias HalC2.Plugins.Host

  @moduletag :tmp_dir
  @moduletag capture_log: true
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)
  @fake_claude Path.expand("../support/fake_claude.py", __DIR__)

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :settings_check_ms, nil)
    Application.put_env(:hal_c2, :codex_command, ["python3", @fake_codex])
    Application.put_env(:hal_c2, :claude_command, ["python3", @fake_claude])

    Application.put_env(:hal_c2, :bundled_plugins, [
      HalC2.Plugins.Bundled.Codex,
      HalC2.Plugins.Bundled.Claude
    ])

    on_exit(fn ->
      for key <- [:codex_command, :claude_command, :bundled_plugins],
          do: Application.delete_env(:hal_c2, key)
    end)

    start_supervised!(HalC2.Settings)

    {:ok, _} =
      HalC2.Settings.update(fn settings ->
        Map.put(settings, "providerInstances", %{
          "claude-work" => %{
            "driver" => "claudeAgent",
            "displayName" => "Claude at work",
            "environment" => [
              %{"name" => "ANTHROPIC_API_KEY", "value" => "sk-ant-secret", "sensitive" => true}
            ]
          }
        })
      end)

    start_supervised!(HalC2.Plugins)
    # A call behind the host's first scan: the bundled plugins are running.
    _ = :sys.get_state(HalC2.Plugins, 60_000)
    :ok
  end

  defp listed do
    {:ok, providers} = Host.providers("probe")
    Map.new(providers, &{&1["instanceId"], &1})
  end

  test "the providers of the last run stay listed while a restarted host rescans" do
    assert %{"codex" => _, "claudeAgent" => _} = listed()

    :ok = Supervisor.terminate_child(HalC2.Plugins.Supervisor, HalC2.Plugins)

    # The host is down and nothing has rescanned yet: its registrations are
    # held by the heir, so a reader still sees the agents that were there.
    drivers = HalC2.Plugins.providers() |> Enum.map(& &1["driver"]) |> MapSet.new()
    assert "codex" in drivers
    assert "claudeAgent" in drivers

    {:ok, _} = Supervisor.restart_child(HalC2.Plugins.Supervisor, HalC2.Plugins)
    _ = HalC2.Plugins.installed()
    assert %{"codex" => _, "claudeAgent" => _} = listed()
  end

  test "a user-named instance says which driver runs it, by the name the user gave it" do
    assert %{
             "codex" => %{"driverKind" => "codex"},
             "claudeAgent" => %{"driverKind" => "claudeAgent"},
             "claude-work" => %{"driverKind" => "claudeAgent", "name" => "Claude at work"}
           } = listed()
  end

  # The code-review settings warn when the picked agent's reviews would fail closed.
  test "an instance says whether its agent can review in a sandbox" do
    assert %{
             "codex" => %{"sandboxable" => true},
             "claude-work" => %{"sandboxable" => true}
           } = listed()
  end

  # Settings → Code review says before a review fails when a sandbox has no way to the
  # agent's model. With the CLIProxyAPI plugin's instance there it is named instead (the
  # plugin runs in the code-review feature's scenario of it).
  test "an instance says why a sandboxed review on it would fail for want of a key" do
    keys = for key <- ~w(ANTHROPIC_API_KEY OPENAI_API_KEY), do: {key, System.get_env(key)}
    for {key, _} <- keys, do: System.delete_env(key)

    on_exit(fn ->
      for {key, value} <- keys, value != nil, do: System.put_env(key, value)
    end)

    assert %{
             "claude-work" => %{"sandboxRefusal" => nil},
             "claudeAgent" => %{"sandboxRefusal" => bare}
           } =
             listed()

    assert bare =~ "needs ANTHROPIC_API_KEY for Claude"
    assert bare =~ "which the CLIProxyAPI plugin adds"

    assert listed()["codex"]["sandboxRefusal"] =~ "needs OPENAI_API_KEY for Codex"
  end

  test "each instance carries its provider status in the snapshot's vocabulary" do
    for {_, entry} <- listed() do
      assert is_boolean(entry["enabled"])
      assert is_boolean(entry["installed"])
      assert entry["status"] in ~w(ready warning error disabled)
      assert entry["availability"] in ~w(available unavailable)
      assert entry["auth"]["status"] in ~w(authenticated unauthenticated unknown)
      assert Map.keys(entry["auth"]) == ["status"]
    end

    assert %{"enabled" => true, "installed" => true, "availability" => "available"} =
             listed()["claude-work"]
  end

  # A restarted host keeps the last run's provider rows until its rescan
  # replaces them: the providers table is heir-held and claimed in `init/1`.
  # Acme's process holds its second start, so the new run is still rescanning
  # (its `sync/1` has not run) when the rows are read: what answers then can
  # only be the previous run's rows, claimed from the heir. Killing only the
  # server leaves the heir, and the table it holds, under `rest_for_one`.
  test "a restarted host still lists a plugin provider while it rescans" do
    acme_provider()
    HalC2.Plugins.handle("rescan", %{})

    assert {:ok, _} =
             HalC2.Plugins.handle("enable", %{"id" => "acme", "acceptPermissions" => []})

    assert %{"driver" => "acme"} =
             HalC2.Plugins.providers() |> Enum.find(&(&1["instanceId"] == "acme"))

    on_exit(fn -> :persistent_term.erase(:hal_c2_plugins_host_providers_test_hold) end)
    :persistent_term.put(:hal_c2_plugins_host_providers_test_hold, self())

    old = Process.whereis(HalC2.Plugins)
    ref = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^ref, :process, ^old, :killed}, 5_000

    # The new run has claimed its tables and is held starting Acme, before its
    # first scan writes any provider rows of its own.
    assert_receive {:acme_starting, worker}, 30_000
    restarted = Process.whereis(HalC2.Plugins)
    assert is_pid(restarted) and restarted != old
    assert :ets.info(HalC2.Plugins.Providers, :owner) == restarted

    assert %{"driver" => "acme"} =
             HalC2.Plugins.providers() |> Enum.find(&(&1["instanceId"] == "acme"))

    send(worker, :release_acme)
    _ = :sys.get_state(HalC2.Plugins, 60_000)

    assert %{"driver" => "acme"} =
             HalC2.Plugins.providers() |> Enum.find(&(&1["instanceId"] == "acme"))
  end

  test "a provider plugin that does not start is listed with why, until it starts" do
    {:ok, _} =
      HalC2.Settings.update(
        &put_in(&1, ["providerInstances", "acme-work"], %{
          "driver" => "acme",
          "displayName" => "Acme at work"
        })
      )

    entries = fn ->
      for %{"driver" => "acme"} = entry <- HalC2.Plugins.providers(),
          into: %{},
          do: {entry["instanceId"], entry}
    end

    before = Map.delete(listed(), "acme-work")
    acme_provider(~s|raise "no licence"|)
    HalC2.Plugins.handle("rescan", %{})
    :ok = HalC2.Settings.watch(self())
    HalC2.Plugins.handle("enable", %{"id" => "acme", "acceptPermissions" => []})

    # Nothing about it is in the settings a client could have been told of.
    assert_receive {:hal_c2_providers_changed, _}, 5_000

    for {_id, entry} <- entries.() do
      assert %{"availability" => "unavailable", "enabled" => true} = entry
      assert entry["unavailableReason"] =~ "could not start"
      assert entry["unavailableReason"] =~ "no licence"
    end

    assert Map.keys(entries.()) == ["acme", "acme-work"]
    assert Map.take(listed(), Map.keys(before)) == before

    acme_provider()
    HalC2.Plugins.handle("rescan", %{})
    HalC2.Plugins.handle("restart", %{"id" => "acme"})
    assert %{"acme" => %{"availability" => "available"}} = entries.()
  end

  test "a provider plugin that cannot say its providers leaves the others listed" do
    before = listed()
    acme_provider("{:ok, settings}", ~s|def providers(_settings), do: raise "list broke"|)
    HalC2.Plugins.handle("rescan", %{})
    HalC2.Plugins.handle("enable", %{"id" => "acme", "acceptPermissions" => []})

    assert %{"availability" => "unavailable", "unavailableReason" => reason} =
             HalC2.Plugins.providers() |> Enum.find(&(&1["instanceId"] == "acme"))

    assert reason =~ "list broke"
    assert Map.take(listed(), Map.keys(before)) == before
  end

  # A provider from a package is not there when settings are first read, so what only its
  # description calls a secret is moved into the secret store once it is.
  test "a provider that comes later has its secret settings sealed", %{tmp_dir: dir} do
    config = %{"phrase" => "open sesame", "region" => "eu"}
    instance = %{"driver" => "acme", "config" => config}

    {:ok, _} =
      HalC2.Settings.update(&put_in(&1, ["providerInstances", "acme-work"], instance))

    shown = fn -> HalC2.Settings.settings()["providerInstances"]["acme-work"]["config"] end
    assert shown.() == config

    acme_provider(
      "{:ok, settings}",
      "",
      ~s([%{key: "phrase", type: "secret"}, %{key: "region", type: "text"}])
    )

    HalC2.Plugins.handle("rescan", %{})

    assert {:ok, _} =
             HalC2.Plugins.handle("enable", %{"id" => "acme", "acceptPermissions" => []})

    # A call behind what the host told the settings.
    _ = :sys.get_state(HalC2.Settings)
    assert shown.() == %{config | "phrase" => "••••••"}
    refute File.read!(Path.join(dir, "settings.json")) =~ "sesame"
    assert HalC2.Settings.instance_setting("acme-work", "phrase") == "open sesame"
  end

  test "an instance whose sealed setting matches the plugin's pattern is available" do
    acme_provider(
      "{:ok, settings}",
      "",
      ~S([%{key: "phrase", label: "Pass phrase", type: "secret", pattern: "^open"}])
    )

    HalC2.Plugins.handle("rescan", %{})

    assert {:ok, _} =
             HalC2.Plugins.handle("enable", %{"id" => "acme", "acceptPermissions" => []})

    save = fn phrase ->
      instance = %{"driver" => "acme", "config" => %{"phrase" => phrase}}
      {:ok, _} = HalC2.Settings.update(&put_in(&1, ["providerInstances", "acme-work"], instance))
      config = HalC2.Settings.settings()["providerInstances"]["acme-work"]["config"]
      assert config == %{"phrase" => "••••••"}
      Enum.find(HalC2.Environment.providers(), &(&1["instanceId"] == "acme-work"))
    end

    assert %{"availability" => "available"} = save.("open sesame")

    assert %{"availability" => "unavailable", "unavailableReason" => reason} =
             save.("shut sesame")

    assert reason =~ "Pass phrase"
    refute reason =~ "sesame"
  end

  test "why a provider plugin does not work never quotes a secret of its instances" do
    variable = &%{"name" => &1, "value" => &2, "sensitive" => &3}

    instance = %{
      "driver" => "acme",
      # `apiKey` is sealed by its name; only the plugin's own description names `phrase`.
      "config" => %{"apiKey" => "acme-key", "phrase" => "open sesame", "region" => "eu-1"},
      "environment" => [
        variable.("ACME_LOGIN", "acme-login", true),
        variable.("ACME_STAGE", "staging", false)
      ]
    }

    {:ok, _} =
      HalC2.Settings.update(fn settings ->
        settings
        |> put_in(["providerInstances", "acme-work"], instance)
        |> put_in([Access.key("providers", %{}), "acme"], %{"password" => "acme-password"})
      end)

    said = "tried acme-key, open sesame, acme-login and acme-password in eu-1 for staging"

    reason = fn ->
      HalC2.Plugins.handle("rescan", %{})
      HalC2.Plugins.handle("enable", %{"id" => "acme", "acceptPermissions" => []})
      HalC2.Plugins.handle("restart", %{"id" => "acme"})

      assert %{"availability" => "unavailable", "unavailableReason" => reason} =
               HalC2.Plugins.providers() |> Enum.find(&(&1["instanceId"] == "acme-work"))

      reason
    end

    fields = ~s([%{key: "phrase", type: "secret"}, %{key: "region", type: "text"}])

    for {init, more} <- [
          {~s|raise "#{said}"|, ""},
          {"{:ok, settings}", ~s|def providers(_settings), do: raise "#{said}"|}
        ] do
      acme_provider(init, more, fields)
      shown = reason.()

      for secret <- ["acme-key", "open sesame", "acme-login", "acme-password"],
          do: refute(shown =~ secret)

      assert shown =~ "in eu-1 for staging"
    end
  end

  test "an instance's environment and settings are not shown" do
    entries = listed()
    encoded = JSON.encode!(entries)

    refute encoded =~ "sk-ant-secret"
    # A sandbox's refusal names the variable a key goes in, never the instance's own.
    refute JSON.encode!(
             Map.new(entries, fn {id, entry} -> {id, Map.delete(entry, "sandboxRefusal")} end)
           ) =~
             "ANTHROPIC_API_KEY"

    for {_, entry} <- entries do
      assert Map.keys(entry) --
               ~w(instanceId name driverKind enabled installed status availability auth sandboxable agentSandboxable sandboxRefusal models) ==
               []
    end
  end

  # A project command whose description is not UTF-8 used to fail the whole list,
  # and with it every picker and `orchestrator_capabilities` call.
  test "text that is not UTF-8 in one entry is repaired, not fatal to the list", %{tmp_dir: dir} do
    cwd = Path.join(dir, "project")
    File.mkdir_p!(Path.join([cwd, ".claude", "commands"]))
    File.write!(Path.join([cwd, ".claude", "commands", "broken.md"]), <<"cut ", 0xE3, 2, "\n">>)
    on_exit(fn -> :persistent_term.erase({HalC2.Claude.Provider, :workspaces}) end)

    :ok = HalC2.Claude.Provider.refresh_workspace("claudeAgent", cwd)

    claude = Enum.find(HalC2.Plugins.providers(), &(&1["instanceId"] == "claudeAgent"))
    [snapshot] = Enum.filter(claude["workspaceSnapshots"], &(&1["cwd"] == cwd))
    broken = Enum.find(snapshot["slashCommands"], &(&1["name"] == "broken"))

    assert broken["description"] == "cut \uFFFD\u0002"
    # Claude's own commands still come with the project's.
    assert Enum.any?(snapshot["slashCommands"], &(&1["name"] == "compact"))
  end

  defp plugins_dir, do: Path.join(HalC2.Paths.data_dir(), "plugins")

  # A provider plugin of the user's own (not a bundled one), as a file in the
  # plugins directory. Its process holds a start the test armed through
  # `:persistent_term`, once, until the test releases it, and then starts as `init` says.
  defp acme_provider(init \\ "{:ok, settings}", more \\ "", instance_settings \\ "[]") do
    File.mkdir_p!(plugins_dir())

    File.write!(Path.join(plugins_dir(), "acme.ex"), """
    defmodule HalC2PluginsHostProvidersTest.Acme do
      @behaviour HalC2.Plugins.ProviderAdapter
      use GenServer

      def manifest do
        %{
          id: "acme",
          name: "Acme",
          version: "1.0.0",
          api_version: 1,
          settings: [],
          provider: %{
            driver: "acme",
            name: "Acme",
            capabilities: [],
            models: [%{slug: "acme-1", name: "Acme One"}],
            instance_settings: #{instance_settings}
          }
        }
      end

      def start_link(settings), do: GenServer.start_link(__MODULE__, settings)

      def start_turn(_thread_id, _turn), do: :ok
      #{more}

      def init(settings) do
        case :persistent_term.get(:hal_c2_plugins_host_providers_test_hold, nil) do
          nil ->
            #{init}

          test ->
            :persistent_term.erase(:hal_c2_plugins_host_providers_test_hold)
            send(test, {:acme_starting, self()})

            receive do
              :release_acme -> {:ok, settings}
            end
        end
      end
    end
    """)
  end
end
