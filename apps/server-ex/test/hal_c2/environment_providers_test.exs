defmodule HalC2.EnvironmentProvidersTest do
  use ExUnit.Case, async: false
  import HalC2.Test.Shell, only: [sh: 1]

  @moduletag :tmp_dir
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)
  @fake_claude Path.expand("../support/fake_claude.py", __DIR__)

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :codex_command, ["python3", @fake_codex])
    Application.put_env(:hal_c2, :claude_command, ["python3", @fake_claude])

    on_exit(fn ->
      Application.delete_env(:hal_c2, :codex_command)
      Application.delete_env(:hal_c2, :claude_command)
    end)

    start_supervised!(HalC2.Settings)
    :ok
  end

  # Grok is listed only where its command is found; a stub keeps that from depending
  # on whether this machine has Grok installed.
  defp with_grok_installed(dir) do
    grok = Path.join(dir, "grok")
    File.write!(grok, "#!/bin/sh\nexit 1\n")
    File.chmod!(grok, 0o755)

    {:ok, _} =
      HalC2.Settings.update(fn settings ->
        Map.put(settings, "providers", %{"grok" => %{"binaryPath" => grok}})
      end)
  end

  defp codex, do: Enum.find(HalC2.Environment.providers(), &(&1["instanceId"] == "codex"))

  test "the server config tells this machine's clock as it answers" do
    before = DateTime.utc_now(:millisecond)
    at = HalC2.Environment.server_config(:cached)["serverTime"]
    assert {:ok, time, 0} = DateTime.from_iso8601(at)
    assert DateTime.compare(time, before) != :lt
    assert DateTime.compare(time, DateTime.utc_now()) != :gt
  end

  test "a provider carries its instance's trimmed name and accent colour" do
    refute Map.has_key?(codex(), "displayName")

    {:ok, _} =
      HalC2.Settings.update(fn settings ->
        Map.put(settings, "providerInstances", %{
          "codex" => %{
            "driver" => "codex",
            "displayName" => "  Work Codex ",
            "accentColor" => "#ff8800"
          }
        })
      end)

    assert %{"displayName" => "Work Codex", "accentColor" => "#ff8800"} = codex()
  end

  test "without the plugin host, the bundled plugins' providers are offered", %{tmp_dir: dir} do
    with_grok_installed(dir)
    drivers = Enum.map(HalC2.Environment.providers(), & &1["driver"])

    assert "codex" in drivers
    assert "grok" in drivers
  end

  # Cursor, not Grok: a fallback that still hard-coded Grok out would pass a Grok-absent test.
  test "without the plugin host, a provider is not offered when its bundled plugin is absent", %{
    tmp_dir: dir
  } do
    with_grok_installed(dir)
    bundled = HalC2.Plugins.Bundled.modules() -- [HalC2.Plugins.Bundled.Cursor]
    Application.put_env(:hal_c2, :bundled_plugins, bundled)
    on_exit(fn -> Application.delete_env(:hal_c2, :bundled_plugins) end)

    drivers = Enum.map(HalC2.Environment.providers(), & &1["driver"])

    assert "codex" in drivers
    assert "grok" in drivers
    refute "cursor" in drivers
  end

  test "a blank name is left out" do
    {:ok, _} =
      HalC2.Settings.update(fn settings ->
        Map.put(settings, "providerInstances", %{
          "codex" => %{"driver" => "codex", "displayName" => "  "}
        })
      end)

    refute Map.has_key?(codex(), "displayName")
    refute Map.has_key?(codex(), "accentColor")
  end

  describe "the providers for an agent's targets" do
    # OpenCode, whose command was missing at its last probe and is there now, beside a
    # healthy Grok. Each logs the messages its agent reads.
    setup %{tmp_dir: dir} do
      on_exit(fn -> for id <- ~w(opencode grok), do: HalC2.Acp.forget(id) end)

      {:ok, _} =
        HalC2.Settings.update(fn settings ->
          Map.put(
            settings,
            "providers",
            Map.new(~w(opencode grok), fn id ->
              {id, %{"enabled" => true, "binaryPath" => Path.join(dir, id)}}
            end)
          )
        end)

      agent(dir, "grok")
      HalC2.Acp.reload("grok")
      HalC2.Acp.reload("opencode")
      agent(dir, "opencode")
      refute status("grok") == "error"
      assert status("opencode") == "error"
      %{grok: probes(dir, "grok")}
    end

    test "a failed one they name is probed once more, and no other", %{tmp_dir: dir, grok: grok} do
      targets = [%{"providerInstanceId" => "opencode"}, %{"driverKind" => "opencode"}, nil]
      providers = HalC2.Environment.providers_for_targets(nil, targets, "grok")

      assert Enum.find(providers, &(&1["instanceId"] == "opencode"))["status"] == "ready"
      assert probes(dir, "opencode") == 1

      # Healthy now, so naming it again probes nothing.
      HalC2.Environment.providers_for_targets(nil, targets, "grok")
      assert probes(dir, "opencode") == 1
      assert probes(dir, "grok") == grok
    end

    test "one they do not name, or that is switched off, is left alone", %{tmp_dir: dir} do
      HalC2.Environment.providers_for_targets(nil, [nil, %{"driverKind" => "grok"}], "grok")
      assert status("opencode") == "error"

      {:ok, _} =
        HalC2.Settings.update(&put_in(&1, ["providers", "opencode", "enabled"], false))

      HalC2.Environment.providers_for_targets(nil, [nil], "opencode")
      assert probes(dir, "opencode") == 0
    end

    defp status(id),
      do: Enum.find(HalC2.Environment.providers(), &(&1["instanceId"] == id))["status"]

    defp agent(dir, id) do
      File.write!(Path.join(dir, id), """
      #!/bin/sh
      if [ "$1" = --version ]; then echo 9.9.9; exit; fi
      export FAKE_ACP_TRACE=#{sh(Path.join(dir, id <> ".jsonl"))}
      exec python3 -u #{sh(Path.expand("../support/fake_acp.py", __DIR__))} "$@"
      """)

      File.chmod!(Path.join(dir, id), 0o755)
    end

    defp probes(dir, id) do
      case File.read(Path.join(dir, id <> ".jsonl")) do
        {:ok, log} -> length(String.split(log, "session/new")) - 1
        {:error, :enoent} -> 0
      end
    end
  end
end
