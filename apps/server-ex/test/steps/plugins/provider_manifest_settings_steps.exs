defmodule HalC2.Steps.Plugins.ProviderManifestSettings do
  @moduledoc "Steps for `features/plugins/provider-manifest-settings.feature`."
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.{Fixtures, Turns}
  alias HalC2.Test.Mc.World

  @fields [
    %{
      key: "binaryPath",
      label: "Binary path",
      type: "text",
      description: "Path to the Acme binary.",
      placeholder: "acme",
      clear_when_empty: "omit",
      order: 0
    },
    %{key: "apiKey", label: "API key", type: "secret", order: 1},
    %{
      key: "authMethod",
      label: "Sign-in method",
      type: "choice",
      order: 2,
      options: [
        %{"value" => "oauth", "label" => "OAuth"},
        %{"value" => "api-key", "label" => "API key"}
      ]
    }
  ]

  step "the provider plugin {string} declares a binary path with a placeholder, a secret API key, and a sign-in method choice",
       %{args: [id]} = context do
    context
    |> Turns.providers()
    |> Fixtures.install(id, Fixtures.provider(id, instance_settings: @fields))
    |> Fixtures.enable(id)
  end

  step "the instance settings shown for {string} carry the placeholder, the secret, the choices and their order",
       %{args: [_id]} = context do
    assert [
             %{
               "key" => "binaryPath",
               "label" => "Binary path",
               "type" => "text",
               "placeholder" => "acme",
               "clearWhenEmpty" => "omit",
               "order" => 0
             },
             %{"key" => "apiKey", "type" => "secret", "secret" => true, "order" => 1},
             %{
               "key" => "authMethod",
               "type" => "choice",
               "order" => 2,
               "options" => [
                 %{"value" => "oauth", "label" => "OAuth"},
                 %{"value" => "api-key", "label" => "API key"}
               ]
             }
           ] = context.plugin_entry["provider"]["instanceSettings"]

    context
  end

  # A save as a client makes it: read the document, write it back with the
  # instance in it. The reply and the settings from before are kept.
  defp save_instance(context, id, config) do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    instance = %{"driver" => id, "enabled" => true, "config" => config}
    instances = Map.put(settings["providerInstances"] || %{}, "#{id}_work", instance)

    {reply, context} =
      World.call(context, "hal-c2.writeSettings", %{
        "settings" => Map.put(settings, "providerInstances", instances),
        "version" => version
      })

    context
    |> Map.put(:reply, reply)
    |> Map.put(:settings_before, settings)
  end

  step "the user saves an {string} instance whose sign-in method is not one of the choices",
       %{args: [id]} = context do
    save_instance(context, id, %{"authMethod" => "carrier-pigeon"})
  end

  step "the user saves an {string} instance whose binary path is a number",
       %{args: [id]} = context do
    save_instance(context, id, %{"binaryPath" => 42})
  end

  step "the user saves an {string} instance with a setting from a newer plugin version",
       %{args: [id]} = context do
    save_instance(context, id, %{"binaryPath" => "acme", "fromTheFuture" => %{"x" => [1, true]}})
  end

  step "an {string} instance was saved before the manifest offered its sign-in methods, with one it does not offer",
       %{args: [id]} = context do
    instance = %{
      "driver" => id,
      "enabled" => true,
      "config" => %{"authMethod" => "carrier-pigeon"}
    }

    {:ok, _version} =
      HalC2.Settings.update(
        &put_in(&1, [Access.key("providerInstances", %{}), "#{id}_work"], instance)
      )

    context
  end

  step "the user changes an unrelated setting", context do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    {reply, context} =
      World.call(context, "hal-c2.writeSettings", %{
        "settings" => Map.put(settings, "enableAssistantStreaming", false),
        "version" => version
      })

    Map.put(context, :reply, reply)
  end

  step "the held sign-in method is still in the saved settings", context do
    {%{"settings" => settings}, context} = World.call!(context, "hal-c2.readSettings")

    assert get_in(settings, ["providerInstances", "acme_work", "config", "authMethod"]) ==
             "carrier-pigeon"

    assert settings["enableAssistantStreaming"] == false
    context
  end

  step "the save is refused naming the setting", context do
    assert {:error, message, %{"_tag" => "ServerSettingsError"}} = context.reply
    assert message =~ "cannot take"
    context
  end

  step "the save succeeds", context do
    assert {:ok, _result} = context.reply
    context
  end

  step "the saved settings are as they were", context do
    {%{"settings" => settings}, context} = World.call!(context, "hal-c2.readSettings")
    assert settings == context.settings_before
    context
  end

  step "the newer setting is still in the saved settings", context do
    {%{"settings" => settings}, context} = World.call!(context, "hal-c2.readSettings")

    assert get_in(settings, ["providerInstances", "acme_work", "config", "fromTheFuture"]) ==
             %{"x" => [1, true]}

    context
  end

  step "settings saved with a Grok binary path and a Claude auto-compact window", context do
    context = Fixtures.ensure(context)

    doc = %{
      "providers" => %{
        "grok" => %{"enabled" => true, "binaryPath" => "~/bin/grok"},
        "claudeAgent" => %{"autoCompactWindow" => "300000"}
      }
    }

    {%{"version" => version}, context} = World.call!(context, "hal-c2.readSettings")

    {_, context} =
      World.call!(context, "hal-c2.writeSettings", %{"settings" => doc, "version" => version})

    context
  end

  step "the MC reads those settings", context do
    {%{"settings" => settings}, context} = World.call!(context, "hal-c2.readSettings")
    Map.put(context, :read_settings, settings)
  end

  step "the Grok binary path and the Claude auto-compact window are as saved", context do
    assert get_in(context.read_settings, ["providers", "grok", "binaryPath"]) == "~/bin/grok"

    assert get_in(context.read_settings, ["providers", "claudeAgent", "autoCompactWindow"]) ==
             "300000"

    context
  end

  step "the user opens the Providers settings", context do
    context = context |> Turns.providers() |> Fixtures.ensure()
    Map.put(context, :listed_providers, HalC2.Environment.providers())
  end

  defp listed_keys(context, driver) do
    context.listed_providers
    |> Enum.find(&(&1["driver"] == driver))
    |> Map.get("instanceSettings", [])
    |> Enum.reject(& &1["hidden"])
    |> Enum.map(& &1["key"])
  end

  step "Codex asks for its binary path, homes and launch arguments from its manifest", context do
    assert listed_keys(context, "codex") == [
             "binaryPath",
             "homePath",
             "shadowHomePath",
             "launchArgs"
           ]

    context
  end

  step "Claude asks for its binary path, home, auto-compact window, launch arguments and when to compact idle threads from its manifest",
       context do
    assert listed_keys(context, "claudeAgent") ==
             ["binaryPath", "homePath", "autoCompactWindow", "launchArgs", "idleCompaction"]

    context
  end

  step "the bundled plugin package {string}", %{args: [id]} = context do
    context = context |> Turns.providers() |> Fixtures.ensure()
    assert %{"source" => "bundled", "status" => "running"} = Fixtures.entry(id)
    context
  end

  step "Grok asks for its binary path from the {string} plugin's manifest",
       %{args: [id]} = context do
    assert listed_keys(context, "grok") == ["binaryPath"]

    assert [%{"key" => "binaryPath", "placeholder" => "grok"} | _] =
             Enum.reject(Fixtures.entry(id)["provider"]["instanceSettings"], & &1["hidden"])

    context
  end

  step "an MC with no {string} plugin", %{args: [id]} = context do
    bundled =
      Enum.reject(HalC2.Plugins.Bundled.modules(), &(&1.manifest()[:id] == id))

    Application.put_env(:hal_c2, :bundled_plugins, bundled)
    Application.put_env(:hal_c2, :bundled_packages, HalC2.Plugins.Bundled.packages() -- [id])

    ExUnit.Callbacks.on_exit(fn ->
      Application.delete_env(:hal_c2, :bundled_plugins)
      Application.delete_env(:hal_c2, :bundled_packages)
    end)

    context = context |> Turns.providers() |> Fixtures.ensure()
    assert Fixtures.entry(id) == nil
    context
  end

  step "Grok is not offered as a provider", context do
    refute Enum.any?(HalC2.Environment.providers(), &(&1["driver"] == "grok"))
    context
  end

  step "Claude and Codex are still offered", context do
    drivers = Enum.map(HalC2.Environment.providers(), & &1["driver"])
    assert "codex" in drivers and "claudeAgent" in drivers
    context
  end
end
