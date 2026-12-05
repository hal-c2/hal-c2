defmodule HalC2.Steps.Plugins.Devices do
  @moduledoc """
  Steps for `features/plugins/devices.feature`: the real package in the
  repository's `plugins/devices`, shipped as a bundled package under a root
  of its own in the MC's home (as the bundled-packages steps ship theirs),
  its upgrade migration from the old top-level device settings, and agent
  access following the plugin's own settings and switch.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Test.Mc

  @package Path.expand("../../../../../plugins/devices", __DIR__)
  @old ~w(enableDeviceSupport enableAgentDeviceAccess deviceOnboardingCompleted deviceHosts)

  step "the MC ships the bundled Devices plugin", context do
    root = Path.join(context.mc.home, "bundled")

    if context[:devices_bundled] != true do
      saved =
        Map.new([:bundled_packages, :bundled_packages_dir, :bundled_plugins], fn key ->
          {key, Application.fetch_env(:hal_c2, key)}
        end)

      ExUnit.Callbacks.on_exit(fn ->
        for {key, value} <- saved do
          case value do
            {:ok, value} -> Application.put_env(:hal_c2, key, value)
            :error -> Application.delete_env(:hal_c2, key)
          end
        end
      end)

      Application.put_env(:hal_c2, :bundled_plugins, [])
      Application.put_env(:hal_c2, :bundled_packages_dir, root)
      Application.put_env(:hal_c2, :bundled_packages, ["devices"])
    end

    dir = Path.join(root, "devices")
    File.mkdir_p!(root)
    File.rm_rf!(dir)
    File.cp_r!(@package, dir)
    context |> Fixtures.ensure() |> Map.put(:devices_bundled, true) |> Map.put(:plugin, "devices")
  end

  step "the old device settings have support on and the panel setup done", context do
    seed(%{"enableDeviceSupport" => true, "deviceOnboardingCompleted" => true})
    context
  end

  step "the old device settings have support and agent access on", context do
    seed(%{"enableDeviceSupport" => true, "enableAgentDeviceAccess" => true})
    context
  end

  step "the old device settings have support off", context do
    seed(%{"enableDeviceSupport" => false})
    context
  end

  step "no device tools are installed or started", context do
    refute File.exists?(Path.join(context.mc.home, "tools"))
    Mc.ensure(HalC2.Devices)
    assert HalC2.Devices.hub_origin() == nil
    context
  end

  step "the Devices plugin's settings hold the hub on and the panel setup done", context do
    scanned()
    own = get_in(HalC2.Settings.settings(), ["plugins", "devices", "settings"]) || %{}
    assert own["enabled"] == true
    assert own["onboardingCompleted"] == true
    context
  end

  step "the Devices plugin's settings hold agent access on", context do
    scanned()
    own = get_in(HalC2.Settings.settings(), ["plugins", "devices", "settings"]) || %{}
    assert own["agentAccessEnabled"] == true
    context
  end

  step "{string} is running and can offer tools to agents", %{args: [id]} = context do
    assert %{"status" => "running"} = Fixtures.entry(id)
    assert "agentTools" in HalC2.Plugins.granted(id)
    assert HalC2.Devices.agent_access?(HalC2.Settings.settings())
    Map.put(context, :plugin, id)
  end

  step "the settings no longer hold the old device keys", context do
    scanned()
    settings = HalC2.Settings.settings()
    for key <- @old, do: refute(Map.has_key?(settings, key), "settings still hold #{key}")
    context
  end

  step "the Devices plugin's agent access is on", context do
    {:ok, _} =
      HalC2.Settings.update(fn settings ->
        plugin = get_in(settings, ["plugins", "devices"]) || %{}
        own = Map.put(plugin["settings"] || %{}, "agentAccessEnabled", true)

        Map.put(
          settings,
          "plugins",
          Map.put(settings["plugins"] || %{}, "devices", Map.put(plugin, "settings", own))
        )
      end)

    assert HalC2.Devices.agent_access?(HalC2.Settings.settings())
    context
  end

  step "agents have no device access", context do
    scanned()
    refute HalC2.Devices.agent_access?(HalC2.Settings.settings())
    context
  end

  # Reads of the settings document skip the plugins server, whose first scan
  # (and with it the migration) runs after a restart returns; wait for it.
  defp scanned do
    if Process.whereis(HalC2.Plugins), do: :sys.get_state(HalC2.Plugins, 60_000)
    :ok
  end

  defp seed(old) do
    Mc.ensure(HalC2.Settings)
    {:ok, _} = HalC2.Settings.update(fn settings -> Map.merge(settings, old) end)
  end
end
