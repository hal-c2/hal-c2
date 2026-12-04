defmodule HalC2.Plugins.SnapShotTest do
  use ExUnit.Case, async: false

  alias HalC2.Plugins

  @moduletag :tmp_dir
  @moduletag capture_log: true

  # The repository's own packages, so the shipped plugins/snapshot is what runs.
  @packages Path.expand("../../../../../plugins", __DIR__)
  @keys [:bundled_plugins, :bundled_packages, :bundled_packages_dir]

  setup %{tmp_dir: dir} do
    saved = Map.new(@keys, &{&1, Application.fetch_env(:hal_c2, &1)})

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end

      :code.purge(HalC2Plugins.SnapShot)
      :code.delete(HalC2Plugins.SnapShot)
    end)

    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :settings_check_ms, nil)
    Application.put_env(:hal_c2, :bundled_plugins, [])
    Application.put_env(:hal_c2, :bundled_packages, ["snapshot"])
    Application.put_env(:hal_c2, :bundled_packages_dir, @packages)
    start_supervised!(HalC2.Settings)
    :ok
  end

  test "snapshot ships bundled, off by default, with its global shortcut and attach-to-draft" do
    start_supervised!(Plugins)

    assert %{"source" => "bundled", "bundled" => true, "status" => "disabled"} = entry()
    assert HalC2.Plugins.Bundled.packages() |> Enum.member?("snapshot")

    assert %{
             "globalShortcuts" => [%{"id" => "capture", "action" => "capture"}],
             "attachToDraft" => true
           } = entry()["contributes"]
  end

  test "a user who had Snap Shot on gets the plugin on, granted only what it exercised" do
    seed(%{
      "snapShotEnabled" => true,
      "snapShotIncludeAccessibility" => false,
      "snapShotShortcut" => %{"kind" => "modifier-pair", "modifier" => "meta"},
      "snapShotPlaySound" => false,
      "snapShotSound" => "camera-shutter",
      "snapShotFlash" => false,
      "snapShotAnimations" => false
    })

    start_supervised!(Plugins)

    assert %{"status" => "running"} = entry()
    assert Plugins.granted("snapshot") == ["globalShortcuts", "drafts:attach"]

    assert stored() == %{
             "enabled" => true,
             "includeAccessibility" => false,
             "shortcut" => %{"kind" => "modifier-pair", "modifier" => "meta"},
             "playSound" => false,
             "sound" => "camera-shutter",
             "flash" => false,
             "animations" => false
           }

    settings = HalC2.Settings.settings()
    refute Map.has_key?(settings, "snapShotEnabled")
    refute Map.has_key?(settings, "snapShotShortcut")
  end

  test "a user who had Snap Shot off gets the plugin off, granted nothing" do
    seed(%{"snapShotEnabled" => false, "snapShotSound" => "camera-shutter"})
    start_supervised!(Plugins)

    assert %{"status" => "disabled"} = entry()
    assert Plugins.granted("snapshot") == []
    assert stored()["sound"] == "camera-shutter"
    refute Map.has_key?(HalC2.Settings.settings(), "snapShotEnabled")
  end

  test "settings the plugin cannot use are refused with its message" do
    start_supervised!(Plugins)

    assert {:ok, _} =
             Plugins.handle("enable", %{
               "id" => "snapshot",
               "acceptPermissions" => ["globalShortcuts", "drafts:attach"]
             })

    assert {:error, %{"message" => message}} =
             Plugins.handle("saveSettings", %{
               "id" => "snapshot",
               "settings" => %{"shortcut" => %{"kind" => "modifier-pair", "modifier" => "hyper"}}
             })

    assert message =~ "Shortcut is"
  end

  test "a take-over fills only what nothing was saved to, and each save moves the revision on" do
    start_supervised!(Plugins)
    assert %{"settingsRevision" => 0} = entry()

    assert {:ok, %{"settingsRevision" => 1}} =
             Plugins.handle("saveSettings", %{
               "id" => "snapshot",
               "settings" => %{"flash" => false}
             })

    # Another client saved the flash after the take-over read the document: it stays.
    assert {:ok,
            %{
              "settingsRevision" => 2,
              "settings" => %{"flash" => false, "sound" => "camera-shutter"}
            }} =
             Plugins.handle("saveSettings", %{
               "id" => "snapshot",
               "settings" => %{"flash" => true, "sound" => "camera-shutter"},
               "fillMissing" => true
             })

    assert stored() == %{"flash" => false, "sound" => "camera-shutter"}
    assert %{"settingsRevision" => 2} = entry()

    # A refused save changes nothing, the revision neither.
    assert {:error, _} =
             Plugins.handle("saveSettings", %{"id" => "snapshot", "settings" => %{"flash" => "x"}})

    assert %{"settingsRevision" => 2} = entry()
  end

  defp seed(old) do
    {:ok, _} = HalC2.Settings.update(fn settings -> Map.merge(settings, old) end)
  end

  defp entry do
    {:ok, %{"plugins" => plugins}} = Plugins.handle("list", %{})
    Enum.find(plugins, &(&1["id"] == "snapshot"))
  end

  defp stored, do: get_in(HalC2.Settings.settings(), ["plugins", "snapshot", "settings"]) || %{}
end
