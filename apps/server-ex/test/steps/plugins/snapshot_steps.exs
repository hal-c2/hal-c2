defmodule HalC2.Steps.Plugins.SnapShot do
  @moduledoc """
  Steps for `features/plugins/snapshot.feature` and the MC scenarios of
  `features/plugins/global-shortcuts.feature`: the repository's own
  `plugins/snapshot` shipped as a bundled package (copied under a root of
  its own in the MC's home, as the bundled-packages steps ship theirs),
  its migration from the old `snapShot*` settings, and the shortcut
  settings it refuses.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @source Path.expand("../../../../../plugins/snapshot", __DIR__)
  @old %{
    "snapShotEnabled" => true,
    "snapShotIncludeAccessibility" => false,
    "snapShotShortcut" => %{"kind" => "modifier-pair", "modifier" => "meta"},
    "snapShotPlaySound" => false,
    "snapShotSound" => "camera-shutter",
    "snapShotFlash" => false,
    "snapShotAnimations" => false
  }

  step "the MC ships the bundled snapshot plugin", context do
    root = Path.join(context.mc.home, "bundled")

    if context[:snapshot_env] != true do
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

        :code.purge(HalC2Plugins.SnapShot)
        :code.delete(HalC2Plugins.SnapShot)
      end)

      Application.put_env(:hal_c2, :bundled_plugins, [])
      Application.put_env(:hal_c2, :bundled_packages, ["snapshot"])
      Application.put_env(:hal_c2, :bundled_packages_dir, root)
    end

    File.rm_rf!(Path.join(root, "snapshot"))
    File.mkdir_p!(root)
    File.cp_r!(@source, Path.join(root, "snapshot"))

    context |> Fixtures.ensure() |> Map.put(:snapshot_env, true) |> Map.put(:plugin, "snapshot")
  end

  step "the settings have Snap Shot on with its shortcut and cues", context do
    seed(@old)
    context
  end

  step "the settings have Snap Shot off", context do
    seed(%{"snapShotEnabled" => false, "snapShotSound" => "camera-shutter"})
    context
  end

  step "the user saves a modifier pair Snap Shot does not know", context do
    {result, context} =
      World.call(context, "plugins.saveSettings", %{
        "id" => "snapshot",
        "settings" => %{"shortcut" => %{"kind" => "modifier-pair", "modifier" => "hyper"}}
      })

    Map.put(context, :snapshot_save, result)
  end

  step "the save is refused with Snap Shot's message", context do
    assert {:error, message, %{"_tag" => "PluginSettingsInvalid"}} = context.snapshot_save
    assert message =~ "Shortcut is"
    context
  end

  step "{string} is running and may hold its shortcut and attach to a draft",
       %{args: [id]} = context do
    assert %{"status" => "running"} = Fixtures.entry(id)
    scanned()
    assert HalC2.Plugins.granted(id) == ["globalShortcuts", "drafts:attach"]
    context
  end

  step "it contributes the global shortcut {string} and may attach to a draft",
       %{args: [id]} = context do
    assert %{
             "globalShortcuts" => [%{"id" => ^id, "action" => "capture"}],
             "attachToDraft" => true
           } =
             Fixtures.entry("snapshot")["contributes"]

    context
  end

  step "its shortcut and cues are settings of {string}", %{args: [id]} = context do
    scanned()
    settings = get_in(HalC2.Settings.settings(), ["plugins", id, "settings"]) || %{}

    assert settings == %{
             "enabled" => true,
             "includeAccessibility" => false,
             "shortcut" => %{"kind" => "modifier-pair", "modifier" => "meta"},
             "playSound" => false,
             "sound" => "camera-shutter",
             "flash" => false,
             "animations" => false
           }

    context
  end

  step "the settings no longer hold the old Snap Shot keys", context do
    scanned()
    settings = HalC2.Settings.settings()
    for key <- Map.keys(@old), do: refute(Map.has_key?(settings, key))
    context
  end

  defp scanned do
    if Process.whereis(HalC2.Plugins), do: :sys.get_state(HalC2.Plugins, 60_000)
    :ok
  end

  defp seed(old) do
    Mc.ensure(HalC2.Settings)
    {:ok, _} = HalC2.Settings.update(fn settings -> Map.merge(settings, old) end)
  end
end
