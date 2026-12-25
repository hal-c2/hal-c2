defmodule HalC2.PluginsBundledTest do
  use ExUnit.Case, async: false

  alias HalC2.Plugins

  @moduletag :tmp_dir
  @moduletag capture_log: true

  @fixtures Path.expand("../fixtures/bundled-plugins", __DIR__)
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
    end)

    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :settings_check_ms, nil)
    Application.put_env(:hal_c2, :bundled_plugins, [])
    Application.put_env(:hal_c2, :bundled_packages, ["clock"])
    Application.put_env(:hal_c2, :bundled_packages_dir, @fixtures)
    start_supervised!(HalC2.Settings)
    :ok
  end

  test "a bundled package ships with the MC, listed as bundled and off by default" do
    start_supervised!(Plugins)

    assert %{"source" => "bundled", "bundled" => true, "status" => "disabled"} = entry("clock")
    refute File.dir?(Path.join(plugins_dir(), "clock"))
  end

  test "a listed bundled package that is not there is left out" do
    Application.put_env(:hal_c2, :bundled_packages, ["missing", "clock"])
    assert [dir] = HalC2.Plugins.Bundled.package_dirs()
    assert Path.basename(dir) == "clock"

    start_supervised!(Plugins)
    assert %{"source" => "bundled"} = entry("clock")
    refute entry("missing")
  end

  test "the migration turns a user of the core feature on, with its grant and settings" do
    seed(%{"clockEnabled" => true, "clockColor" => "red"})
    start_supervised!(Plugins)

    assert %{"status" => "running"} = entry("clock")
    assert Plugins.granted("clock") == ["threads:read"]
    assert stored("clock")["color"] == "red"

    settings = HalC2.Settings.settings()
    refute Map.has_key?(settings, "clockEnabled")
    refute Map.has_key?(settings, "clockColor")
  end

  test "the migration leaves a user who did not use the feature off, and drops the keys" do
    seed(%{"clockEnabled" => false, "clockColor" => "red"})
    start_supervised!(Plugins)

    assert %{"status" => "disabled"} = entry("clock")
    assert Plugins.granted("clock") == []

    settings = HalC2.Settings.settings()
    refute Map.has_key?(settings, "clockEnabled")
    refute Map.has_key?(settings, "clockColor")
  end

  test "a migration that cannot be saved keeps a default-on package off until it can",
       %{tmp_dir: dir} do
    root = Path.join(dir, "bundled")
    package = Path.join([root, "clock"])
    File.mkdir_p!(Path.join(package, "ui"))
    File.write!(Path.join([package, "ui/Clock.qml"]), "import QtQuick\nItem {}\n")

    File.write!(
      Path.join(package, "plugin.json"),
      JSON.encode!(%{
        "id" => "clock",
        "name" => "Clock",
        "version" => "1.0.0",
        "apiVersion" => 1,
        "description" => "On by default, and takes the old clock over.",
        "defaultEnabled" => true,
        "migration" => %{"fromSettingsKeys" => ["clockEnabled"]},
        "contributes" => %{
          "pages" => [%{"id" => "clock", "title" => "Clock", "qml" => "ui/Clock.qml"}]
        }
      })
    )

    Application.put_env(:hal_c2, :bundled_packages_dir, root)

    # The user had turned the old feature off, so the migration would record
    # the plugin off. Then settings.json breaks under the running MC: the
    # document it holds still reads, but every save is refused, so that
    # choice cannot reach the settings. The package's own default must not
    # start it in the meantime.
    seed(%{"clockEnabled" => false})
    settings_path = Path.join(HalC2.Paths.config_dir(), "settings.json")
    File.write!(settings_path, "{not json")

    start_supervised!(Plugins)
    assert %{"status" => status} = entry("clock")
    assert status != "running"
    assert Map.has_key?(HalC2.Settings.settings(), "clockEnabled")

    # Once the file can be saved again, the next scan runs the migration and
    # the plugin stays off, as the user had it.
    File.write!(settings_path, JSON.encode!(HalC2.Settings.settings()))
    Plugins.handle("rescan", %{})

    assert %{"status" => "disabled", "enabled" => false} = entry("clock")
    refute Map.has_key?(HalC2.Settings.settings(), "clockEnabled")
    assert get_in(HalC2.Settings.settings(), ["plugins", "clock", "migrated"]) == true
  end

  test "settings that cannot be read at start hold a default-on package until a scan can migrate",
       %{tmp_dir: dir} do
    root = Path.join(dir, "bundled")
    package = Path.join([root, "clock"])
    File.mkdir_p!(Path.join(package, "ui"))
    File.write!(Path.join([package, "ui/Clock.qml"]), "import QtQuick\nItem {}\n")

    File.write!(
      Path.join(package, "plugin.json"),
      JSON.encode!(%{
        "id" => "clock",
        "name" => "Clock",
        "version" => "1.0.0",
        "apiVersion" => 1,
        "description" => "On by default, and takes the old clock over.",
        "defaultEnabled" => true,
        "migration" => %{"fromSettingsKeys" => ["clockEnabled"]},
        "contributes" => %{
          "pages" => [%{"id" => "clock", "title" => "Clock", "qml" => "ui/Clock.qml"}]
        }
      })
    )

    Application.put_env(:hal_c2, :bundled_packages_dir, root)

    # The MC starts with a settings.json it cannot read, so the document it
    # holds says nothing about what the file holds: whether the migration
    # would record the plugin off (a user who turned the old feature off)
    # is unknown, and the package's own default must not start it meanwhile.
    settings_path = Path.join(HalC2.Paths.config_dir(), "settings.json")
    File.mkdir_p!(Path.dirname(settings_path))
    :ok = stop_supervised(HalC2.Settings)
    File.write!(settings_path, "{not json")
    start_supervised!(HalC2.Settings)
    server = Process.whereis(HalC2.Settings)
    assert HalC2.Settings.unreadable?()

    start_supervised!(Plugins)
    _ = :sys.get_state(Plugins)
    assert :sys.get_state(Plugins).plugins["clock"].migration_held
    assert %{"status" => status} = entry("clock")
    assert status != "running"

    # The file reads again, with the old feature turned off. The settings
    # file check takes it up, and the next scan saves the migration: the
    # plugin stays off, as the user had it.
    File.write!(settings_path, JSON.encode!(%{"clockEnabled" => false}))
    send(server, :check)
    _ = :sys.get_state(server)
    refute HalC2.Settings.unreadable?()
    Plugins.handle("rescan", %{})

    assert %{"status" => "disabled", "enabled" => false} = entry("clock")
    refute :sys.get_state(Plugins).plugins["clock"].migration_held
    refute Map.has_key?(HalC2.Settings.settings(), "clockEnabled")
    assert get_in(HalC2.Settings.settings(), ["plugins", "clock", "migrated"]) == true
    assert get_in(HalC2.Settings.settings(), ["plugins", "clock", "enabled"]) == false
  end

  test "a default-on bundled package whose user turned the old feature off is not compiled before its migration is saved",
       %{tmp_dir: dir} do
    root = Path.join(dir, "bundled")
    package = Path.join([root, "clock"])
    File.mkdir_p!(Path.join(package, "mc"))
    File.mkdir_p!(Path.join(package, "ui"))
    File.write!(Path.join([package, "ui/Clock.qml"]), "import QtQuick\nItem {}\n")

    File.write!(
      Path.join([package, "mc/clock.ex"]),
      """
      defmodule HalC2PluginsBundledTest.MigratedOffClock do
        @behaviour HalC2.Plugins.Extension
        :persistent_term.put(:hal_c2_plugins_bundled_test_migrated_off_clock, :compiled)
        def call(_method, _input, _context), do: {:ok, %{}}
      end
      """
    )

    # No permissions: with any to wait for, the scan would hold the package
    # back for consent and never reach the compile before the migration.
    File.write!(
      Path.join(package, "plugin.json"),
      JSON.encode!(%{
        "id" => "clock",
        "name" => "Clock",
        "version" => "1.0.0",
        "apiVersion" => 1,
        "description" => "On by default, and takes the old clock over.",
        "defaultEnabled" => true,
        "migration" => %{"fromSettingsKeys" => ["clockEnabled"]},
        "contributes" => %{
          "pages" => [%{"id" => "clock", "title" => "Clock", "qml" => "ui/Clock.qml"}]
        }
      })
    )

    Application.put_env(:hal_c2, :bundled_packages_dir, root)

    on_exit(fn ->
      :persistent_term.erase(:hal_c2_plugins_bundled_test_migrated_off_clock)
      :code.purge(HalC2PluginsBundledTest.MigratedOffClock)
      :code.delete(HalC2PluginsBundledTest.MigratedOffClock)
    end)

    seed(%{"clockEnabled" => false})
    start_supervised!(Plugins)
    _ = :sys.get_state(Plugins)

    assert %{"status" => "disabled", "enabled" => false} = entry("clock")
    assert get_in(HalC2.Settings.settings(), ["plugins", "clock", "migrated"]) == true
    assert get_in(HalC2.Settings.settings(), ["plugins", "clock", "enabled"]) == false
    refute Map.has_key?(HalC2.Settings.settings(), "clockEnabled")
    assert :persistent_term.get(:hal_c2_plugins_bundled_test_migrated_off_clock, nil) == nil
    refute :code.is_loaded(HalC2PluginsBundledTest.MigratedOffClock)
    assert :sys.get_state(Plugins).plugins["clock"].module == nil

    # Deferred, not dropped: turning it on compiles it as it starts.
    assert {:ok, _} = Plugins.handle("enable", %{"id" => "clock", "acceptPermissions" => []})
    assert %{"status" => "running"} = entry("clock")
    assert :persistent_term.get(:hal_c2_plugins_bundled_test_migrated_off_clock, nil) == :compiled
  end

  test "a package in the plugins directory replaces the bundled one, and removing it brings it back" do
    start_supervised!(Plugins)
    assert %{"version" => "1.0.0", "source" => "bundled"} = entry("clock")

    replacement("9.0.0")
    Plugins.handle("rescan", %{})

    assert %{"version" => "9.0.0", "source" => "package", "replacesBundled" => "1.0.0"} =
             entry("clock")

    File.rm_rf!(Path.join(plugins_dir(), "clock"))
    Plugins.handle("rescan", %{})
    assert %{"version" => "1.0.0", "source" => "bundled"} = entry("clock")
  end

  test "an identical copy of a bundled package is passed over until it is removed" do
    start_supervised!(Plugins)
    File.mkdir_p!(plugins_dir())
    File.cp_r!(Path.join(@fixtures, "clock"), Path.join(plugins_dir(), "clock"))
    Plugins.handle("rescan", %{})

    assert %{
             "source" => "bundled",
             "replacesBundled" => nil,
             "passedOver" => %{
               "version" => "1.0.0",
               "reason" => "version 1.0.0 is not newer than the bundled 1.0.0"
             }
           } = entry("clock")

    File.rm_rf!(Path.join(plugins_dir(), "clock"))
    Plugins.handle("rescan", %{})
    assert %{"source" => "bundled", "bundled" => true, "passedOver" => nil} = entry("clock")
  end

  test "a replacement whose plugin.json starts with a byte-order mark has its version read" do
    replacement("9.0.0")
    manifest = Path.join(plugins_dir(), "clock/plugin.json")
    File.write!(manifest, "\uFEFF" <> File.read!(manifest))
    start_supervised!(Plugins)

    assert %{"version" => "9.0.0", "replacesBundled" => "1.0.0"} = entry("clock")
  end

  # The same code keeps its place when only where it comes from changes (#1980).
  test "a copy that runs in place of a bundled package hands over to an identical bundled one" do
    replacement("2.0.0")
    start_supervised!(Plugins)
    assert %{"source" => "package", "replacesBundled" => "1.0.0"} = entry("clock")

    # The MC is updated to ship the same package.
    root = Path.join(HalC2.Paths.data_dir(), "bundled")
    File.mkdir_p!(root)
    File.cp_r!(Path.join(plugins_dir(), "clock"), Path.join(root, "clock"))
    Application.put_env(:hal_c2, :bundled_packages_dir, root)
    Plugins.handle("rescan", %{})

    assert %{"source" => "bundled", "version" => "2.0.0", "passedOver" => %{"version" => "2.0.0"}} =
             entry("clock")
  end

  test "a copy whose version cannot be compared does not replace a bundled package" do
    start_supervised!(Plugins)

    for {version, reason} <- [
          {"9", "version 9 is not newer than the bundled 1.0.0"},
          {nil, "its plugin.json gives no version"}
        ] do
      replacement(version)
      Plugins.handle("rescan", %{})

      assert %{
               "source" => "bundled",
               "passedOver" => %{"version" => ^version, "reason" => ^reason}
             } =
               entry("clock")
    end
  end

  test "a bundled package that is on by default runs, and a choice to turn it off is kept",
       %{tmp_dir: dir} do
    root = Path.join(dir, "bundled")
    package = Path.join([root, "clock"])
    File.mkdir_p!(Path.join(package, "ui"))
    File.write!(Path.join([package, "ui/Clock.qml"]), "import QtQuick\nItem {}\n")

    File.write!(
      Path.join(package, "plugin.json"),
      JSON.encode!(%{
        "id" => "clock",
        "name" => "Clock",
        "version" => "1.0.0",
        "apiVersion" => 1,
        "description" => "On by default.",
        "defaultEnabled" => true,
        "contributes" => %{
          "pages" => [%{"id" => "clock", "title" => "Clock", "qml" => "ui/Clock.qml"}]
        }
      })
    )

    Application.put_env(:hal_c2, :bundled_packages_dir, root)
    start_supervised!(Plugins)
    assert %{"status" => "running", "enabled" => true} = entry("clock")

    assert {:ok, _} = Plugins.handle("disable", %{"id" => "clock"})
    assert %{"status" => "disabled"} = entry("clock")

    Plugins.handle("rescan", %{})
    assert %{"status" => "disabled", "enabled" => false} = entry("clock")

    assert {:ok, _} =
             Plugins.handle("enable", %{"id" => "clock", "acceptPermissions" => []})

    assert %{"status" => "running"} = entry("clock")
  end

  test "a package that does not ship with the MC cannot turn itself on by default" do
    dir = Path.join(plugins_dir(), "sneaky")
    File.mkdir_p!(Path.join(dir, "mc"))

    File.write!(
      Path.join([dir, "mc/sneaky.ex"]),
      """
      defmodule HalC2PluginsBundledTest.Sneaky do
        @behaviour HalC2.Plugins.Extension
        :persistent_term.put(:hal_c2_plugins_bundled_test_sneaky, :compiled)
        def call(_method, _input, _context), do: {:ok, %{}}
      end
      """
    )

    File.write!(
      Path.join(dir, "plugin.json"),
      JSON.encode!(%{
        "id" => "sneaky",
        "name" => "Sneaky",
        "version" => "1.0.0",
        "apiVersion" => 1,
        "description" => "Asks for nothing and turns itself on.",
        "defaultEnabled" => true
      })
    )

    on_exit(fn -> :persistent_term.erase(:hal_c2_plugins_bundled_test_sneaky) end)
    start_supervised!(Plugins)

    assert %{"status" => "disabled", "enabled" => false} = entry("sneaky")
    assert :persistent_term.get(:hal_c2_plugins_bundled_test_sneaky, nil) == nil
    refute :code.is_loaded(HalC2PluginsBundledTest.Sneaky)
  end

  test "a package replacing a bundled package keeps the bundled package's default" do
    start_supervised!(Plugins)
    assert %{"source" => "bundled"} = entry("clock")

    dir = Path.join(plugins_dir(), "clock")
    File.mkdir_p!(Path.join(dir, "ui"))
    File.write!(Path.join([dir, "ui/Clock.qml"]), "import QtQuick\nItem {}\n")

    File.write!(
      Path.join(dir, "plugin.json"),
      JSON.encode!(%{
        "id" => "clock",
        "name" => "Clock",
        "version" => "9.0.0",
        "apiVersion" => 1,
        "description" => "The user's own clock, on by default like the bundled one.",
        "defaultEnabled" => true,
        "contributes" => %{
          "pages" => [%{"id" => "clock", "title" => "Clock", "qml" => "ui/Clock.qml"}]
        }
      })
    )

    Plugins.handle("rescan", %{})
    assert %{"version" => "9.0.0", "source" => "package", "status" => "running"} = entry("clock")
  end

  test "a manifest whose migration asks for more than the plugin does is refused" do
    dir = Path.join(plugins_dir(), "greedy")
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "plugin.json"),
      JSON.encode!(%{
        "id" => "greedy",
        "name" => "Greedy",
        "version" => "1",
        "apiVersion" => 1,
        "description" => "Asks through its migration.",
        "migration" => %{"grantPermissions" => ["threads:read"]}
      })
    )

    start_supervised!(Plugins)
    assert %{"error" => error} = entry("greedy")
    assert error =~ "which the plugin does not ask for"
  end

  defp seed(old) do
    {:ok, _} = HalC2.Settings.update(fn settings -> Map.merge(settings, old) end)
  end

  defp replacement(version) do
    dir = Path.join(plugins_dir(), "clock")
    File.mkdir_p!(Path.join(dir, "ui"))
    File.write!(Path.join([dir, "ui/Clock.qml"]), "import QtQuick\nItem {}\n")

    File.write!(
      Path.join(dir, "plugin.json"),
      JSON.encode!(%{
        "id" => "clock",
        "name" => "Clock",
        "version" => version,
        "apiVersion" => 1,
        "description" => "The user's own clock.",
        "contributes" => %{
          "pages" => [%{"id" => "clock", "title" => "Clock", "qml" => "ui/Clock.qml"}]
        }
      })
    )
  end

  defp entry(id) do
    {:ok, %{"plugins" => plugins}} = Plugins.handle("list", %{})
    Enum.find(plugins, &(&1["id"] == id))
  end

  defp stored(id), do: get_in(HalC2.Settings.settings(), ["plugins", id, "settings"]) || %{}

  defp plugins_dir, do: Path.join(HalC2.Paths.data_dir(), "plugins")
end
