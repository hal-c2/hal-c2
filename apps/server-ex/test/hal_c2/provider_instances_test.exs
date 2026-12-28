defmodule HalC2.ProviderInstancesTest do
  # Instances whose settings cannot run, and what the older per-provider settings give one
  # (`HalC2.Settings.config_problem/2`, `HalC2.Environment.providers/0`), and the secrets
  # of an instance whose variables repeat a name (`HalC2.ProviderSecrets`).
  use ExUnit.Case, async: false
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.{Environment, ModelRefresh, ProviderSecrets, Redact, Settings}
  alias HalC2.Codex.Provider

  defmodule Sealer do
    # A provider plugin whose secret setting has to match a pattern.
    def manifest do
      phrase = %{key: "phrase", label: "Pass phrase", type: "secret", pattern: "^open-"}
      %{id: "sealer", provider: %{driver: "sealer", instance_settings: [phrase]}}
    end
  end

  @moduletag :tmp_dir
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)
  @fake_claude Path.expand("../support/fake_claude.py", __DIR__)

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :codex_command, ["python3", @fake_codex])
    Application.put_env(:hal_c2, :claude_command, ["python3", @fake_claude])
    HalC2.Test.Mc.World.reset_provider_caches()

    on_exit(fn ->
      Application.delete_env(:hal_c2, :codex_command)
      Application.delete_env(:hal_c2, :claude_command)
      HalC2.Test.Mc.World.reset_provider_caches()
    end)

    start_supervised!(Settings)
    :ok
  end

  defp put(settings), do: {:ok, _} = Settings.update(&Map.merge(&1, settings))
  defp instance(id, entry), do: put(%{"providerInstances" => %{id => entry}})
  defp listed(id), do: Enum.find(Environment.providers(), &(&1["instanceId"] == id))

  describe "an instance's configuration" do
    test "says which setting is wrong, not its value" do
      instance("work", %{"driver" => "codex", "config" => %{"binaryPath" => 424_242}})
      reason = Settings.config_problem("work")
      assert reason =~ ~s(the setting "Binary path")
      refute reason =~ "424242"

      assert %{
               "availability" => "unavailable",
               "status" => "error",
               "message" => ^reason,
               "unavailableReason" => ^reason
             } = listed("work")

      assert Settings.config_problem("codex") == nil
      assert %{"availability" => "available"} = listed("codex")
    end

    test "is fine with a setting left empty, and with one this version does not know" do
      config = %{"binaryPath" => " ", "homePath" => nil, "fromLater" => %{"a" => [1]}}
      instance("work", %{"driver" => "codex", "config" => config})
      assert Settings.config_problem("work") == nil

      # Nor is one of a driver this version does not have.
      instance("later", %{"driver" => "later", "config" => %{"binaryPath" => 1}})
      assert Settings.config_problem("later") == nil
      assert Settings.settings()["providerInstances"]["later"]["config"] == %{"binaryPath" => 1}
    end

    test "of a built-in instance is also what the older settings of its driver say" do
      put(%{"providers" => %{"codex" => %{"binaryPath" => 1}}})
      assert Settings.config_problem("codex") =~ "Binary path"

      # The entry's own value stands in for it.
      instance("codex", %{"driver" => "codex", "config" => %{"binaryPath" => "/bin/codex"}})
      assert Settings.config_problem("codex") == nil
    end

    test "that is not a set of settings leaves every other instance listed" do
      drivers = ~w(codex claudeAgent grok cursor opencode antigravity pi)

      put(%{
        "providerInstances" =>
          Map.new(drivers, &{"#{&1}-bad", %{"driver" => &1, "config" => "oops"}})
      })

      for driver <- drivers do
        assert %{"availability" => "unavailable", "unavailableReason" => reason} =
                 listed("#{driver}-bad")

        assert reason =~ "not a set of settings"
      end

      assert %{"availability" => "available"} = listed("codex")
      assert %{"availability" => "available"} = listed("claudeAgent")
    end

    test "that is not a set of settings is refused when a client saves it, kept when it was there" do
      bad = %{"driver" => "codex", "config" => "oops"}

      assert {:error, %{"providerInstanceId" => "work", "message" => message}} =
               Settings.validate(%{"providerInstances" => %{"work" => bad}})

      assert message =~ "not a set of settings"

      instance("work", bad)
      others = %{"work" => bad, "home" => %{"driver" => "codex"}}
      assert Settings.validate(%{"providerInstances" => others}) == :ok
    end

    test "that is wrong is said of a disabled instance without turning it on" do
      instance("work", %{"driver" => "codex", "enabled" => false, "config" => "oops"})

      assert %{"enabled" => false, "status" => "disabled", "availability" => "unavailable"} =
               listed("work")
    end
  end

  describe "a secret setting that has to match a pattern" do
    setup do
      bundled = Application.fetch_env(:hal_c2, :bundled_plugins)
      modules = HalC2.Plugins.Bundled.modules() ++ [__MODULE__.Sealer]
      Application.put_env(:hal_c2, :bundled_plugins, modules)

      on_exit(fn ->
        case bundled do
          {:ok, modules} -> Application.put_env(:hal_c2, :bundled_plugins, modules)
          :error -> Application.delete_env(:hal_c2, :bundled_plugins)
        end
      end)
    end

    defp sealer(id, phrase),
      do: instance(id, %{"driver" => "sealer", "config" => %{"phrase" => phrase}})

    defp secret_files(dir), do: Path.wildcard(Path.join(dir, "**/secrets/provider-setting-*"))

    # How many of the secret files `fun` reads, and what it returns.
    defp secret_reads(fun) do
      test = self()
      ref = make_ref()

      hook = fn
        state, {:in, {:"$gen_call", {^test, _}, {:read_file, path}}}, _ ->
          if IO.chardata_to_string(path) =~ "provider-setting-", do: send(test, ref)
          state

        state, _, _ ->
          state
      end

      :ok = :sys.install(:file_server_2, {ref, hook, []})

      try do
        {fun.(), length(received(ref))}
      after
        :sys.remove(:file_server_2, ref)
      end
    end

    defp received(ref) do
      receive do
        ^ref -> [ref | received(ref)]
      after
        0 -> []
      end
    end

    test "is judged by the value stored, not by what stands for it" do
      sealer("work", "open-1")
      assert Settings.settings()["providerInstances"]["work"]["config"]["phrase"] == "••••••"
      assert Settings.config_problem("work") == nil

      sealer("work", "shut-1")
      reason = Settings.config_problem("work")
      assert reason =~ ~s(the setting "Pass phrase")
      refute reason =~ "shut-1"
      refute reason =~ "••••••"
    end

    test "is judged where it is kept, the instance's own before its driver's" do
      put(%{"providers" => %{"sealer" => %{"phrase" => "open-1"}}})
      assert Settings.config_problem("sealer") == nil

      sealer("sealer", "shut-1")
      assert Settings.config_problem("sealer") =~ "Pass phrase"

      put(%{"providers" => %{"sealer" => %{"phrase" => "shut-1"}}})
      sealer("sealer", "open-1")
      assert Settings.config_problem("sealer") == nil

      instance("sealer", %{"driver" => "sealer"})
      assert Settings.config_problem("sealer") =~ "Pass phrase"
    end

    test "is not called wrong when it cannot be read", %{tmp_dir: dir} do
      sealer("work", "open-1")
      assert [file] = secret_files(dir)
      File.chmod!(file, 0o000)
      assert Settings.config_problem("work") == nil
      File.rm!(file)
      assert Settings.config_problem("work") == nil
    end

    test "may name a secret provider instead" do
      sealer("work", %{"provider" => "vault", "reference" => "op://vault/item/field"})
      assert Settings.config_problem("work") == nil
    end

    test "is read once, and no other secret is" do
      sealer("work", "open-1")
      assert {nil, 1} = secret_reads(fn -> Settings.config_problem("work") end)

      # Antigravity's key has no pattern to be judged by.
      instance("agy", %{"driver" => "antigravity", "config" => %{"apiKey" => "some-key"}})
      assert Settings.settings()["providerInstances"]["agy"]["config"]["apiKey"] == "••••••"
      assert {nil, 0} = secret_reads(fn -> Settings.config_problem("agy") end)
    end
  end

  test "a built-in instance's own switch wins over the older one of its driver" do
    put(%{"providers" => %{"codex" => %{"enabled" => false}}})
    refute Settings.instance_enabled?("codex", "codex")

    instance("codex", %{"driver" => "codex"})
    refute Settings.instance_enabled?("codex", "codex")

    instance("codex", %{"driver" => "codex", "enabled" => true})
    assert Settings.instance_enabled?("codex", "codex")
    assert %{"enabled" => true} = listed("codex")
  end

  test "a reason that quotes one of the instance's secrets is shown without it" do
    instance("work", %{
      "driver" => "codex",
      "environment" => [
        %{"name" => "WORK_KEY", "value" => "plain-looking words", "sensitive" => true},
        %{"name" => "REGION", "value" => "north", "sensitive" => false}
      ]
    })

    Provider.record_check("work", %{
      "installed" => true,
      "message" => "refused plain-looking words in north"
    })

    assert %{"status" => "error", "message" => message} = listed("work")
    assert message =~ "refused"
    assert message =~ "north"
    refute message =~ "plain-looking"
  end

  # A registry agent whose check failed may still run: a warning, not an error.
  test "a warning that quotes one of the instance's secrets is shown without it",
       %{tmp_dir: dir} do
    agent = Path.join(dir, "agent")

    File.write!(agent, """
    #!/usr/bin/env python3
    import json, os, sys
    request = json.loads(sys.stdin.readline())
    said = "refused " + os.environ["WORK_KEY"] + " in north"
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "error": {"code": -32603, "message": said}}), flush=True)
    """)

    File.chmod!(agent, 0o755)
    Application.put_env(:hal_c2, :acp_commands, %{"work" => [agent]})
    build = %{HalC2.Acp.Catalog.platform() => %{"archive" => "", "cmd" => "./agent"}}
    listed = %{"id" => "agent", "version" => "1.0.0", "distribution" => %{"binary" => build}}
    index = {System.system_time(:millisecond), [Map.put(listed, "name", "Agent")]}
    :persistent_term.put({HalC2.Acp.Catalog, :index}, index)

    on_exit(fn ->
      HalC2.Acp.forget("work")
      Application.delete_env(:hal_c2, :acp_commands)
      :persistent_term.erase({HalC2.Acp.Catalog, :index})
    end)

    instance("work", %{
      "driver" => "acpRegistry",
      "config" => %{"agentId" => "agent"},
      "environment" => [
        %{"name" => "WORK_KEY", "value" => "plain-looking words", "sensitive" => true}
      ]
    })

    :ok = HalC2.Acp.reload("work")
    assert %{"status" => "warning", "message" => message} = listed("work")
    assert message =~ "refused"
    assert message =~ "north"
    refute message =~ "plain-looking"
  end

  test "secret values are taken out of a text whole, a longer one before one it holds" do
    text = Redact.values("said abc-long and abc", ["abc", "", " ", "abc-long"])
    refute text =~ "abc"
    refute text =~ "-long"
    assert text =~ "said "
    assert Redact.values("nothing here", [""]) == "nothing here"
  end

  describe "a Codex instance whose settings change" do
    setup %{tmp_dir: dir} do
      codex = fn version ->
        path = Path.join(dir, "codex-#{version}")

        File.write!(path, """
        #!/bin/sh
        if [ "$1" = "--version" ]; then echo "codex-cli #{version}"; exit 0; fi
        exec python3 -u #{sh(@fake_codex)} "$@"
        """)

        File.chmod!(path, 0o755)
        %{"driver" => "codex", "config" => %{"binaryPath" => path}}
      end

      %{codex: codex}
    end

    test "is outdated until it is checked again", %{codex: codex} do
      assert Enum.sort(Provider.outdated()) == ["codex"]
      Provider.load()
      assert Provider.outdated() == []

      instance("work", codex.("1.0.0"))
      assert Provider.outdated() == ["work"]
      Provider.load(["work"])
      assert Provider.outdated() == []

      # A name does not change what runs; a variable does.
      instance("work", Map.put(codex.("1.0.0"), "displayName", "Work"))
      assert Provider.outdated() == []
      environment = [%{"name" => "REGION", "value" => "north"}]
      instance("work", Map.put(codex.("1.0.0"), "environment", environment))
      assert Provider.outdated() == ["work"]

      # Off, nothing runs it, unless a project turned it on.
      off = Map.put(codex.("2.0.0"), "enabled", false)
      instance("work", off)
      assert Provider.outdated() == []
      on = %{"p" => %{"providerInstances" => %{"work" => %{"enabled" => true}}}}
      put(%{"projectSettingsOverrides" => on})
      assert Provider.outdated() == ["work"]
    end

    test "is checked once the settings are applied, and clients are told", %{codex: codex} do
      Provider.load()
      start_supervised!({ModelRefresh, interval: 900_000, retry: 60_000})
      :ok = Settings.watch(self())
      instance("work", codex.("1.0.0"))
      assert_receive {:hal_c2_providers_changed, _}, 30_000
      assert Provider.check_state("work") == :ok
      assert %{"status" => "ready", "version" => "1.0.0"} = listed("work")
    end
  end

  test "the periodic check starts no Codex or Claude that is off, unless a project has it on",
       %{tmp_dir: dir} do
    starts = Path.join(dir, "starts")

    for {id, driver, fake} <- [
          {"work", "codex", @fake_codex},
          {"home", "claudeAgent", @fake_claude}
        ] do
      path = Path.join(dir, id)

      File.write!(path, """
      #!/bin/sh
      if [ "$1" = "--version" ]; then echo "codex-cli 9.0.0"; exit 0; fi
      echo #{sh(id)} >> #{sh(starts)}
      exec python3 -u #{sh(fake)} "$@"
      """)

      File.chmod!(path, 0o755)
      entry = %{"driver" => driver, "enabled" => false, "config" => %{"binaryPath" => path}}
      {:ok, _} = Settings.update(&put_in(&1, [Access.key("providerInstances", %{}), id], entry))
    end

    test = self()
    handler = "periodic-check-#{inspect(test)}"
    event = [:hal_c2, :model_refresh, :read]
    :telemetry.attach(handler, event, fn _, _, read, _ -> send(test, {:read, read}) end, nil)
    on_exit(fn -> :telemetry.detach(handler) end)

    pid =
      start_supervised!(
        {ModelRefresh, interval: 900_000, retry: 900_000, sign_ins: fn -> :ok end}
      )

    check = fn ->
      :sys.replace_state(pid, &%{&1 | full_at: System.monotonic_time(:millisecond)})
      send(pid, :tick)
      assert_receive {:read, %{action: :full}}, 60_000

      with {:ok, log} <- File.read(starts),
           do: log |> String.split() |> Enum.uniq() |> Enum.sort()
    end

    switch = fn on? ->
      {:ok, _} = Settings.update(&put_in(&1, ["providerInstances", "work", "enabled"], on?))
    end

    switch.(true)
    Provider.load("work")
    File.rm!(starts)
    switch.(false)
    assert check.() == {:error, :enoent}

    # It was checked before it was turned off, which says nothing by now.
    on = %{
      "p" => %{
        "providerInstances" => %{"work" => %{"enabled" => true}, "home" => %{"enabled" => true}}
      }
    }

    put(%{"projectSettingsOverrides" => on})
    assert "work" in Provider.outdated()
    assert check.() == ["home", "work"]
    refute "work" in Provider.outdated()
  end

  describe "a variable that is there twice" do
    @secret %{"name" => "FOO", "value" => "secret-value", "sensitive" => true}
    @empty %{"name" => "FOO", "value" => "", "sensitive" => true}

    defp rows(rows) do
      instance("codex", %{"driver" => "codex", "environment" => rows})
      Settings.settings()["providerInstances"]["codex"]["environment"]
    end

    test "keeps the secret one row has, wherever the empty one is" do
      for order <- [&Function.identity/1, &Enum.reverse/1] do
        [kept] = rows([@secret])
        assert %{"value" => "", "valueRedacted" => true} = kept
        shown = rows(order.([kept, @empty]))
        assert ProviderSecrets.value("codex", "FOO") == "secret-value"
        assert Settings.instance_env("codex")["FOO"] == "secret-value"

        # Saved again as the client was shown it.
        rows(shown)
        assert ProviderSecrets.value("codex", "FOO") == "secret-value"

        rows([@empty])
        assert ProviderSecrets.value("codex", "FOO") == ""
      end
    end

    test "with a new value in one row takes it" do
      [kept] = rows([@secret])
      rows([kept, %{@secret | "value" => "newer"}])
      assert Settings.instance_env("codex")["FOO"] == "newer"
    end

    test "forgets the secret once no row keeps it" do
      [_] = rows([@secret])
      rows([@empty, @empty])
      assert ProviderSecrets.value("codex", "FOO") == ""
    end
  end
end
