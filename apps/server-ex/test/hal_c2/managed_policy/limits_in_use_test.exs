defmodule HalC2.ManagedPolicy.LimitsInUseTest do
  # Where a policy's limits hold outside a thread's turn (`HalC2.OrchestrationModeCapTest`):
  # the providers a client is shown, how one is started, and the images one makes.
  use ExUnit.Case, async: false

  alias HalC2.ManagedPolicy
  alias HalC2.Space.ImageGeneration
  alias HalC2.Test.{Env, Policy}

  @moduletag :tmp_dir
  @fake_codex Path.expand("../../support/fake_codex.py", __DIR__)

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :codex_command, ["python3", @fake_codex])
    # The program that would make the image notes that it ran.
    program = Path.join(dir, "agent")
    File.write!(program, "#!/bin/sh\n: > '#{program}.ran'\nexit 1\n")
    File.chmod!(program, 0o755)
    previous = Application.get_env(:hal_c2, :acp_commands)
    Application.put_env(:hal_c2, :text_codex_command, program)
    Application.put_env(:hal_c2, :acp_commands, %{"grok" => [program]})

    on_exit(fn ->
      Application.delete_env(:hal_c2, :codex_command)
      Application.delete_env(:hal_c2, :text_codex_command)

      if previous,
        do: Application.put_env(:hal_c2, :acp_commands, previous),
        else: Application.delete_env(:hal_c2, :acp_commands)
    end)

    # A Codex that failed another test's check makes no images.
    HalC2.Codex.Provider.record_check("codex", nil)
    start_supervised!(HalC2.Settings)

    {:ok, _} =
      HalC2.Settings.update(&Map.put(&1, "providers", %{"grok" => %{"enabled" => true}}))

    %{ran: program <> ".ran"}
  end

  test "a provider the policy leaves out is shown as off, with who says so", %{tmp_dir: dir} do
    provider = fn -> Enum.find(HalC2.Environment.providers(), &(&1["instanceId"] == "codex")) end
    assert provider.()["enabled"]
    assert HalC2.Acp.enabled?("grok")

    limit(dir, %{"providers" => %{"allowedDrivers" => ["claudeAgent"]}})

    assert %{"enabled" => false, "status" => "disabled", "message" => message} = provider.()
    assert message == "Acme's policy does not allow the Codex provider."
    refute HalC2.Acp.enabled?("grok")
  end

  test "a program or arguments from the MC's environment do not go around the policy", %{
    tmp_dir: dir
  } do
    Env.put_system("HAL_C2_CODEX_LAUNCH_ARGS", "-c a=1")
    assert HalC2.Codex.Provider.launch_args("codex") == {:ok, ["-c", "a=1"]}

    # Cursor's credentials are looked for in the user's home.
    Env.put_system("HOME", dir)
    Env.put_system("HAL_C2_NODE_COMMAND", "/opt/mine")
    assert {:ok, ["/opt/mine" | _], _env} = HalC2.Acp.command("cursor")

    limit(dir, %{"maxRuntimeMode" => "auto"})
    assert HalC2.Codex.Provider.launch_args("codex") == {:ok, []}
    assert {:ok, ["node" | _], _env} = HalC2.Acp.command("cursor")
  end

  test "no image is made with more permission than the policy allows", %{tmp_dir: dir, ran: ran} do
    for {mode, refused} <- [
          {"approval-required", ~w(codex grok)},
          {"auto-accept-edits", ~w(grok)},
          {"auto", ~w(grok)}
        ] do
      limit(dir, %{"maxRuntimeMode" => mode})
      listed = Map.new(ImageGeneration.providers()["providers"], &{&1["instanceId"], &1})

      for id <- refused do
        assert %{"status" => "unavailable", "message" => message} = listed[id]
        assert message =~ "#{id} cannot generate images here. Acme limits threads to "

        assert ImageGeneration.generate("A boat", %{"instanceId" => id}) ==
                 {:error, :unavailable, message}
      end

      for id <- ~w(codex grok) -- refused, do: assert(listed[id]["status"] == "ready")
    end

    # Nor when the user leaves the provider to the MC.
    limit(dir, %{"maxRuntimeMode" => "approval-required"})
    assert ImageGeneration.providers()["selection"] == nil
    assert {:error, :unavailable, _} = ImageGeneration.generate("A boat", nil)
    refute File.exists?(ran)

    limit(dir, %{"maxRuntimeMode" => "full-access"})
    assert {:error, :failed, _} = ImageGeneration.generate("A boat", %{"instanceId" => "grok"})
    assert File.exists?(ran)
  end

  test "what a policy turns off names the organization, and is told to clients", %{tmp_dir: dir} do
    switches = %{
      "webhookTasks" => "webhook tasks",
      "browserCookieImport" => "importing browser cookies",
      "telemetry" => "exporting traces"
    }

    for {switch, name} <- switches do
      assert ManagedPolicy.Limits.switched_off(switch) == nil
      limit(dir, %{switch => true})
      assert ManagedPolicy.Limits.switched_off(switch) == nil

      limit(dir, %{switch => false})
      said = "Acme's policy does not allow #{name}."
      assert ManagedPolicy.Limits.switched_off(switch) == said
      assert ManagedPolicy.summary()["limits"] == %{switch => false}

      for other <- Map.keys(switches) -- [switch],
          do: assert(ManagedPolicy.Limits.switched_off(other) == nil)

      Policy.remove()
      assert ManagedPolicy.load() == :ok
    end
  end

  test "HAL-C2 updates as the policy says, whoever asks", %{tmp_dir: dir} do
    alias HalC2.Upgrade
    target = "99.0.0"
    nightly = "99.0.0-nightly.20261229.1"
    # A release, with nowhere to fetch a version from.
    Env.put_system("RELEASE_ROOT", dir)
    Env.put_system("HAL_C2_DESKTOP_HOST", "0")
    Env.put_system("HAL_C2_UPGRADE_URL", "http://127.0.0.1:1/{version}")
    bundle = Path.join(dir, "bundle.tar.gz")
    File.write!(bundle, "no bundle")
    capabilities = fn -> HalC2.Environment.descriptor()["capabilities"] end
    asked = &elem(Upgrade.update(%{"targetVersion" => &1}), 1)["reason"]
    given = &elem(Upgrade.update_from(bundle, &1), 1)["reason"]

    assert Upgrade.capability() == "hot-upgrade"
    # There is no updater in this test: what is let through finds none.
    assert asked.(target) == "This MC cannot update itself."
    assert asked.(nightly) == "This MC cannot update itself."

    limit(dir, %{"updates" => %{"mode" => "auto", "allowNightly" => false}})
    stable = "Acme manages HAL-C2 updates. Only stable releases can be installed."
    assert Upgrade.capability() == "hot-upgrade"
    assert asked.(target) == "This MC cannot update itself."
    assert asked.(nightly) == stable
    assert given.(nightly) == stable

    limit(dir, %{"updates" => %{"mode" => "off"}})
    off = "Acme manages HAL-C2 updates."
    for ask <- [asked, given], version <- [target, nightly], do: assert(ask.(version) == off)
    assert Upgrade.capability() == nil
    refute Map.has_key?(capabilities.(), "serverSelfUpdate")

    # Nor is the desktop app that started the MC asked, though it can install updates.
    Env.put_system("HAL_C2_DESKTOP_HOST", "1")
    on_exit(fn -> :persistent_term.erase({HalC2.DesktopUpdate, :installs}) end)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.DesktopUpdate)
    HalC2.DesktopUpdate.report(%{"state" => %{"enabled" => true}})
    assert %{} = HalC2.DesktopUpdate.latest()
    assert HalC2.DesktopUpdate.installs?()
    assert asked.(target) == off
    refute Map.has_key?(capabilities.(), "desktopAppUpdate")
    limit(dir, %{"updates" => %{"mode" => "auto"}})
    assert capabilities.()["desktopAppUpdate"] == true
  end

  test "no plugin's flow node that exports traces runs where the policy turns telemetry off", %{
    tmp_dir: dir
  } do
    defmodule Exports do
      def run(_inputs, _config, _ctx), do: {:ok, %{"ran" => true}}
    end

    :ets.new(HalC2.Plugins.NodeTypes, [:named_table, :public])
    entry = &%{plugin_id: "p", module: Exports, pure: nil, spec: %{"permissions" => &1}}
    :ets.insert(HalC2.Plugins.NodeTypes, {"p.export", entry.(["observability:export"])})
    :ets.insert(HalC2.Plugins.NodeTypes, {"p.other", entry.([])})
    run = &HalC2.Plugins.run_node(&1, %{}, %{}, %{})
    assert run.("p.export") == {:ok, %{"ran" => true}}

    limit(dir, %{"telemetry" => false})
    assert run.("p.export") == {:error, "Acme's policy does not allow exporting traces."}
    assert run.("p.other") == {:ok, %{"ran" => true}}
  end

  defp limit(dir, limits) do
    Policy.deploy(dir, Policy.document(%{}, %{"limits" => limits}))
    assert ManagedPolicy.load() == :ok
  end
end
