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

  test "a provider says whether it goes on with a stopped turn, by the version it runs" do
    assert codex()["resumesStoppedTurns"] == true

    resumes? = &HalC2.Orchestration.Entities.resumes?/2
    assert resumes?.("claudeAgent", "2.1.241")
    assert resumes?.("opencode", "1.19.0")
    assert resumes?.("opencode", nil)
    refute resumes?.("opencode", "2.2.0")
    refute resumes?.("grok", "1.0.0")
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

  test "a custom model with a built-in's id gives it its name, unless it has none" do
    HalC2.Codex.Provider.load()
    assert [%{"slug" => slug, "name" => own} = built_in | _] = codex()["models"]

    named = fn custom ->
      {:ok, _} =
        HalC2.Settings.update(
          &Map.put(&1, "providers", %{"codex" => %{"customModels" => custom}})
        )

      assert [model] = Enum.filter(codex()["models"], &(&1["slug"] == slug))
      assert Map.delete(model, "name") == Map.delete(built_in, "name")
      model["name"]
    end

    assert named.([%{"slug" => " #{slug} ", "name" => " Team GPT "}]) == "Team GPT"
    assert named.([slug, %{"slug" => slug, "name" => " "}]) == own
    assert named.([%{"slug" => slug, "name" => slug}]) == own
    assert named.([]) == own
  end

  test "without the plugin host, the bundled plugins' providers are offered", %{tmp_dir: dir} do
    with_grok_installed(dir)
    drivers = Enum.map(HalC2.Environment.providers(), & &1["driver"])

    assert "codex" in drivers
    assert "grok" in drivers
  end

  test "the providers follow each other in one order, each one's instances by name", %{
    tmp_dir: dir
  } do
    agent = Path.join(dir, "agent")
    File.write!(agent, "#!/bin/sh\nexit 1\n")
    File.chmod!(agent, 0o755)
    ids = ~w(cursor grok opencode antigravity)
    Application.put_env(:hal_c2, :acp_commands, Map.new(ids ++ ["grok-b"], &{&1, [agent]}))
    on_exit(fn -> Application.delete_env(:hal_c2, :acp_commands) end)

    {:ok, _} =
      HalC2.Settings.update(fn settings ->
        Map.put(settings, "providerInstances", %{
          "b" => %{"driver" => "codex"},
          "a" => %{"driver" => "claudeAgent"},
          "grok-b" => %{"driver" => "grok"}
        })
      end)

    listed = Enum.map(HalC2.Environment.providers(), & &1["instanceId"])

    assert listed -- ["pi", "muse"] ==
             ~w(codex b claudeAgent a cursor grok grok-b opencode antigravity)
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

  # Upstream #33426: a model the provider added since its list was read was refused.
  describe "a target's model that its provider does not list" do
    setup %{tmp_dir: dir} do
      on_exit(fn -> HalC2.Acp.drop("muse") end)
      binary = Path.join(dir, "muse")

      File.write!(binary, """
      #!/bin/sh
      export FAKE_DIR=#{sh(dir)}
      exec python3 -u #{sh(Path.expand("../support/fake_muse_msp.py", __DIR__))} "$@"
      """)

      File.chmod!(binary, 0o755)
      muse(dir, ["one"])

      {:ok, _} =
        HalC2.Settings.update(
          &Map.put(&1, "providers", %{"muse" => %{"enabled" => true, "binaryPath" => binary}})
        )

      HalC2.Acp.reload("muse")
      assert offered() == ["one"]
      %{reads: reads(dir)}
    end

    test "is found by one more read, however many targets name it", %{tmp_dir: dir, reads: reads} do
      muse(dir, ["one", "two", "three"])

      targets = [
        target("one"),
        target("two"),
        nil,
        %{"driverKind" => "muse", "model" => "three"},
        %{"model" => "two"}
      ]

      assert targets |> for_targets() |> models() == ["one", "two", "three"]
      assert reads(dir) == reads + 1

      # Listed now, so naming it again reads nothing.
      for_targets(targets)
      assert reads(dir) == reads + 1
    end

    test "is not looked for when none is named", %{tmp_dir: dir, reads: reads} do
      muse(dir, ["one", "two"])
      assert [target("one"), nil, target(nil)] |> for_targets() |> models() == ["one"]
      assert reads(dir) == reads
    end

    test "is refused in the same words when the read finds it neither", %{
      tmp_dir: dir,
      reads: reads
    } do
      providers = for_targets([target("nine"), target("ten")])
      assert reads(dir) == reads + 1

      assert {:error, "model_unavailable",
              "Model nine is not advertised by provider muse. Advertised models: one."} =
               HalC2.Orchestration.Delegation.model_advertised(
                 Enum.find(providers, &(&1["instanceId"] == "muse"))["models"],
                 "muse",
                 "nine"
               )
    end

    test "leaves a provider whose read fails ready, with the models it had", %{tmp_dir: dir} do
      muse(dir, ["one", "two"], %{"modelListExit" => true})
      assert [target("two")] |> for_targets() |> models() == ["one"]
      assert status("muse") == "ready"
    end

    test "is read for by calls at once together", %{tmp_dir: dir, reads: reads} do
      muse(dir, ["one", "two"], %{"modelListHeld" => true})
      first = Task.async(fn -> for_targets([target("two")]) end)
      reader = await_reader()
      second = Task.async(fn -> for_targets([target("two")]) end)
      await_monitors(reader, 2)
      muse(dir, ["one", "two"])

      for call <- [first, second],
          do: assert(call |> Task.await(:infinity) |> models() == ["one", "two"])

      assert reads(dir) == reads + 1
    end

    test "holds the call up no longer than the limit, and the read goes on", %{tmp_dir: dir} do
      Application.put_env(:hal_c2, :model_reread_ms, 1)
      on_exit(fn -> Application.delete_env(:hal_c2, :model_reread_ms) end)
      muse(dir, ["one", "two"], %{"modelListHeld" => true})

      assert [target("two")] |> for_targets() |> models() == ["one"]

      ref = Process.monitor(reader())
      muse(dir, ["one", "two"])
      assert_receive {:DOWN, ^ref, _, _, _}, HalC2.Test.Wait.ms()
      assert offered() == ["one", "two"]
      # Nothing of the read reaches the caller afterwards.
      assert Process.info(self(), :messages) == {:messages, []}
    end

    test "is not looked for in a provider that is off", %{tmp_dir: dir, reads: reads} do
      {:ok, _} = HalC2.Settings.update(&put_in(&1, ["providers", "muse", "enabled"], false))
      for_targets([target("two"), %{"driverKind" => "muse", "model" => "two"}])
      assert reads(dir) == reads
    end

    defp target(model), do: %{"providerInstanceId" => "muse", "model" => model}
    defp for_targets(targets), do: HalC2.Environment.providers_for_targets(nil, targets, "muse")

    defp models(providers) do
      for model <- Enum.find(providers, &(&1["instanceId"] == "muse"))["models"],
          do: model["slug"]
    end

    defp offered, do: models(HalC2.Environment.providers())

    defp muse(dir, models, extra \\ %{}) do
      models =
        for id <- models,
            do: %{"modelId" => id, "providerId" => "meta", "displayLabel" => id}

      # Replaced in one step: a fake that waits reads it again and again.
      path = Path.join(dir, "config.json")
      File.write!(path <> ".new", JSON.encode!(Map.put(extra, "models", models)))
      File.rename!(path <> ".new", path)
    end

    defp reads(dir) do
      dir
      |> Path.join("log.jsonl")
      |> File.read!()
      |> String.split("model/list")
      |> length()
      |> Kernel.-(1)
    end

    defp reader, do: :persistent_term.get({HalC2.Environment, :model_read, "muse"}, nil)

    defp await_reader do
      pid = reader()
      if pid && Process.alive?(pid), do: pid, else: again(&await_reader/0)
    end

    defp await_monitors(pid, count) do
      case Process.info(pid, :monitored_by) do
        {_, by} when length(by) < count -> again(fn -> await_monitors(pid, count) end)
        _ -> :ok
      end
    end

    defp again(fun) do
      Process.sleep(5)
      fun.()
    end
  end
end
