defmodule HalC2.Steps.Plugins.BundledPackages do
  @moduledoc """
  Steps for `features/plugins/bundled-packages.feature`: a package the MC
  ships (`HalC2.Plugins.Bundled.package_dirs/0`, here a directory under the
  MC's home named by the `:bundled_packages_dir` setting), its default
  state, its replacement by a newer package in the plugins directory, the
  install task's handling of it, and the migration that takes a core feature's settings over.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  step "the MC ships the bundled package {string}", %{args: [id]} = context do
    ship(context, id, %{})
  end

  step "the MC ships the bundled package {string} at version {string}",
       %{args: [id, version]} = context do
    ship(context, id, %{"version" => version})
  end

  step "the MC ships the bundled package {string} which is on by default and asks for nothing",
       %{args: [id]} = context do
    ship(context, id, %{
      "defaultEnabled" => true,
      "settings" => [
        %{"key" => "color", "label" => "Colour", "type" => "text", "default" => "blue"}
      ]
    })
  end

  step "the plugins directory contains the package {string} which is on by default and asks for nothing",
       %{args: [id]} = context do
    context = Fixtures.ensure(context)

    write(
      Path.join([context.mc.home, "plugins", id]),
      manifest(id, %{"defaultEnabled" => true})
    )

    Fixtures.rescan(context)
  end

  step "the user sets the clock's colour to {string}", %{args: [color]} = context do
    {_, context} =
      World.call!(context, "plugins.saveSettings", %{
        "id" => context.plugin,
        "settings" => %{"color" => color}
      })

    context
  end

  step "the MC ships the bundled package {string} which is not on by default",
       %{args: [id]} = context do
    ship(context, id, %{})
  end

  step "the MC ships the bundled package {string} which is on by default and asks to read threads",
       %{args: [id]} = context do
    ship(context, id, %{
      "defaultEnabled" => true,
      "permissions" => [permission("threads:read")]
    })
  end

  step "the MC ships the bundled package {string} which takes over the old setting {string} and asks to read threads",
       %{args: [id, key]} = context do
    ship(context, id, migration(key, ["threads:read"]))
  end

  step "the MC ships the bundled package {string} which takes over the old setting {string} and asks to read threads and start threads",
       %{args: [id, key]} = context do
    ship(context, id, migration(key, ["threads:read", "threads:create"]))
  end

  step "the plugins directory contains the package {string} which takes over the old setting {string}",
       %{args: [id, key]} = context do
    context = Fixtures.ensure(context)

    write(
      Path.join([context.mc.home, "plugins", id]),
      manifest(id, migration(key, ["threads:read"]))
    )

    Fixtures.rescan(context)
  end

  step "the settings have {string} on and the clock's colour", %{args: [key]} = context do
    seed(%{key => true, "clockColor" => "red"})
    context
  end

  step "the settings have {string} off", %{args: [key]} = context do
    seed(%{key => false, "clockColor" => "red"})
    context
  end

  step "the MC has started", context do
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  step "the plugins directory gains the package {string} at version {string} and the MC rescans",
       %{args: [id, version]} = context do
    write(Path.join([context.mc.home, "plugins", id]), manifest(id, %{"version" => version}))
    Fixtures.rescan(context)
  end

  step "the plugins directory contains the package {string} at version {string}",
       %{args: [id, version]} = context do
    context = Fixtures.ensure(context)
    write(Path.join([context.mc.home, "plugins", id]), manifest(id, %{"version" => version}))
    Fixtures.rescan(context)
  end

  step "the package {string} is removed from the plugins directory and the MC rescans",
       %{args: [id]} = context do
    File.rm_rf!(Path.join([context.mc.home, "plugins", id]))
    Fixtures.rescan(context)
  end

  step "the MC is updated to ship {string} at version {string} and rescans",
       %{args: [id, version]} = context do
    root = Application.fetch_env!(:hal_c2, :bundled_packages_dir)
    write(Path.join(root, id), manifest(id, %{"version" => version}))
    Fixtures.rescan(context)
  end

  step "a developer installs {string} from a checkout that has it", %{args: [id]} = context do
    Map.put(context, :printed, install(context, id, []))
  end

  step "a developer installs {string} into the installed MC from a checkout that has it",
       %{args: [id]} = context do
    Map.put(context, :printed, install(context, id, ["--release"]))
  end

  step "{string} says it replaces the bundled version {string}",
       %{args: [id, version]} = context do
    assert %{"replacesBundled" => ^version, "passedOver" => nil} = Fixtures.entry(id)
    context
  end

  step "{string} says its copy at version {string} in the plugins directory was passed over as not newer",
       %{args: [id, version]} = context do
    assert %{"passedOver" => %{"version" => ^version, "reason" => reason}} = Fixtures.entry(id)
    assert reason =~ "not newer"
    context
  end

  step "the install says the MC runs {string} from its checkout", %{args: [id]} = context do
    assert Enum.any?(context.printed, &(&1 =~ "#{id} ships with the MC" and &1 =~ "checkout"))
    context
  end

  step "the install refuses, saying {string} ships with the MC", %{args: [id]} = context do
    assert {:error, message} = context.printed
    assert message =~ "#{id} ship"
    context
  end

  step "the user turns {string} on accepting what it asks for", %{args: [id]} = context do
    accepted = Enum.map(Fixtures.entry(id)["permissions"], & &1["id"])

    {_, context} =
      World.call!(context, "plugins.enable", %{"id" => id, "acceptPermissions" => accepted})

    Map.put(context, :plugin, id)
  end

  step "{string} is listed as bundled", %{args: [id]} = context do
    assert %{"source" => "bundled", "bundled" => true} = Fixtures.entry(id)
    Map.put(context, :plugin, id)
  end

  step "{string} is not in the MC's plugins directory", %{args: [id]} = context do
    refute File.dir?(Path.join([context.mc.home, "plugins", id]))
    context
  end

  step "{string} is listed at version {string} as a package, not bundled",
       %{args: [id, version]} = context do
    assert %{"version" => ^version, "source" => "package", "bundled" => false} =
             Fixtures.entry(id)

    context
  end

  step "{string} is listed at version {string} as bundled",
       %{args: [id, version]} = context do
    assert %{"version" => ^version, "source" => "bundled", "bundled" => true} =
             Fixtures.entry(id)

    context
  end

  step "{string} waits for approval of what it asks for", %{args: [id]} = context do
    assert %{"status" => "awaitingConsent", "enabled" => true} = Fixtures.entry(id)
    context
  end

  step "{string} waits for approval to start threads", %{args: [id]} = context do
    assert %{"status" => "awaitingConsent", "permissions" => permissions} = Fixtures.entry(id)
    assert [%{"id" => "threads:create"}] = Enum.reject(permissions, & &1["granted"])
    context
  end

  step "{string} is running and can read threads", %{args: [id]} = context do
    assert %{"status" => "running"} = Fixtures.entry(id)
    assert "threads:read" in HalC2.Plugins.granted(id)
    Map.put(context, :plugin, id)
  end

  step "{string} can read threads", %{args: [id]} = context do
    scanned()
    assert "threads:read" in HalC2.Plugins.granted(id)
    context
  end

  step "{string} was granted nothing", %{args: [id]} = context do
    scanned()
    assert HalC2.Plugins.granted(id) == []
    context
  end

  step "{string} stays disabled when the MC restarts", %{args: [id]} = context do
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    assert %{"enabled" => false, "status" => "disabled"} = Fixtures.entry(id)
    context
  end

  step "the colour is a setting of {string}", %{args: [id]} = context do
    scanned()
    assert get_in(HalC2.Settings.settings(), ["plugins", id, "settings", "color"]) == "red"
    context
  end

  step "the settings no longer hold {string} or the clock's colour", %{args: [key]} = context do
    scanned()
    settings = HalC2.Settings.settings()
    refute Map.has_key?(settings, key)
    refute Map.has_key?(settings, "clockColor")
    context
  end

  step "the settings still hold {string}", %{args: [key]} = context do
    scanned()
    assert Map.has_key?(HalC2.Settings.settings(), key)
    context
  end

  # A bundled package of UI parts only, under a root of its own in the MC's
  # home, named to the host as tests name the bundled modules.
  defp ship(context, id, overrides) do
    root = Path.join(context.mc.home, "bundled")

    if context[:bundled_env] != true do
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
    end

    packages = Enum.uniq((Application.get_env(:hal_c2, :bundled_packages) || []) ++ [id])
    Application.put_env(:hal_c2, :bundled_packages, packages)

    write(Path.join(root, id), manifest(id, overrides))
    context |> Fixtures.ensure() |> Map.put(:bundled_env, true) |> Map.put(:plugin, id)
  end

  # `mix hal_c2.plugins.install` from a checkout of its own that has the package.
  defp install(context, id, args) do
    root = Mc.tmp_dir(context.mc, "checkout")
    write(Path.join([root, "plugins", id]), manifest(id, %{}))
    Application.put_env(:hal_c2, :plugins_install_checkout, root)
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :plugins_install_checkout) end)
    Mc.run_task(Mix.Tasks.HalC2.Plugins.Install, [id | args])
  end

  defp migration(key, permissions) do
    %{
      # The core feature was on by default, so its plugin is too: a user who
      # turned the feature off must not get it back through the default.
      "defaultEnabled" => true,
      "permissions" => Enum.map(permissions, &permission/1),
      "settings" => [
        %{"key" => "color", "label" => "Colour", "type" => "text", "default" => "blue"}
      ],
      "migration" => %{
        "fromSettingsKeys" => [key],
        "moveSettings" => %{"clockColor" => "color"},
        "grantPermissions" => ["threads:read"]
      }
    }
  end

  defp manifest(id, overrides) do
    Map.merge(
      %{
        "id" => id,
        "name" => "Clock",
        "version" => "1.0.0",
        "apiVersion" => 1,
        "description" => "Tells the time.",
        "contributes" => %{
          "pages" => [%{"id" => "clock", "title" => "Clock", "qml" => "ui/Clock.qml"}]
        }
      },
      overrides
    )
  end

  defp permission(id), do: %{"id" => id, "reason" => "The clock needs it (#{id})."}

  defp write(dir, manifest) do
    File.rm_rf!(dir)
    File.mkdir_p!(Path.join(dir, "ui"))
    File.write!(Path.join(dir, "plugin.json"), JSON.encode!(manifest))
    File.write!(Path.join([dir, "ui/Clock.qml"]), "import QtQuick\nItem {}\n")
  end

  # `HalC2.Plugins.granted/1` and `HalC2.Settings.settings/0` read the
  # settings document directly, skipping the plugins server. Its first scan
  # (and with it the migration) runs in `handle_continue`, after "the MC
  # starts" (a restart) has already returned, so a direct read can beat it
  # and see nothing granted yet. Wait for that scan as `Fixtures.ensure/1`
  # does; steps that list first (`Fixtures.entry/1`, a call) need no wait.
  defp scanned do
    # The drain waits for a scan that can compile packages, which under load
    # outlasts the default deadline: it only stops a scan that never finishes.
    if Process.whereis(HalC2.Plugins), do: :sys.get_state(HalC2.Plugins, 60_000)
    :ok
  end

  defp seed(old) do
    Mc.ensure(HalC2.Settings)
    {:ok, _} = HalC2.Settings.update(fn settings -> Map.merge(settings, old) end)
  end
end
