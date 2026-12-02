defmodule HalC2.ProviderSettingsTest do
  use ExUnit.Case, async: false

  alias HalC2.Plugins.ProviderSettings
  alias HalC2.Settings

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    start_supervised!(Settings)
    :ok
  end

  defp keys(driver) do
    driver
    |> HalC2.Plugins.instance_settings()
    |> Enum.reject(& &1["hidden"])
    |> Enum.map(& &1["key"])
  end

  test "Codex and Claude declare their instance settings in their bundled manifests" do
    assert keys("codex") == ["binaryPath", "homePath", "shadowHomePath", "launchArgs"]
    assert keys("claudeAgent") == ["binaryPath", "homePath", "autoCompactWindow", "launchArgs"]

    [binary] =
      Enum.filter(HalC2.Plugins.instance_settings("codex"), &(&1["key"] == "binaryPath"))

    assert binary["placeholder"] == "codex"
    assert binary["clearWhenEmpty"] == "omit"
  end

  test "Grok declares its settings, and its package in the repo declares the same" do
    assert keys("grok") == ["binaryPath"]

    package = Path.expand("../../../../plugins/grok", __DIR__)
    assert {:ok, manifest, _sources, _hash} = HalC2.Plugins.Package.read(package)
    assert manifest.provider.driver == "grok"
    assert manifest.provider.default_enabled == false

    assert ProviderSettings.wire(manifest.provider.instance_settings) ==
             HalC2.Plugins.instance_settings("grok")
  end

  test "a save the manifest cannot take is refused and changes nothing" do
    doc = %{
      "providerInstances" => %{
        "grok_work" => %{"driver" => "grok", "config" => %{"binaryPath" => 42}}
      }
    }

    # A client's save is checked where it lands (`hal-c2.writeSettings`),
    # as a bad provider variable name always has been.
    assert {:error, %{"_tag" => "ServerSettingsError", "message" => message}} =
             Settings.validate(doc)

    assert message =~ "grok_work"
  end

  test "Claude's auto-compact window is checked against its manifest pattern" do
    bad = %{"providers" => %{"claudeAgent" => %{"autoCompactWindow" => "300k"}}}
    assert {:error, %{"_tag" => "ServerSettingsError"}} = Settings.validate(bad)

    good = %{"providers" => %{"claudeAgent" => %{"autoCompactWindow" => "300000"}}}
    assert :ok = Settings.validate(good)
    assert {:ok, 1} = Settings.put(good, 0)
  end

  test "settings saved before manifest fields, and keys nobody declares, still save" do
    doc = %{
      "providers" => %{
        "grok" => %{"enabled" => true, "binaryPath" => "~/bin/grok", "customModels" => []},
        "aDriverFromTheFuture" => %{"whatever" => [1, "two"]}
      },
      "providerInstances" => %{
        "grok_work" => %{
          "driver" => "grok",
          "config" => %{"binaryPath" => "/opt/grok", "futureKey" => true}
        }
      }
    }

    assert :ok = Settings.validate(doc)
    assert {:ok, 1} = Settings.put(doc, 0)
    assert {^doc, 1} = Settings.get()
  end

  test "a pattern that is not a string makes the field invalid, without raising" do
    field = %{key: "binaryPath", label: "Binary", type: "text"}

    assert ProviderSettings.valid?(Map.put(field, :pattern, "^/"))
    refute ProviderSettings.valid?(Map.put(field, :pattern, 42))
    refute ProviderSettings.valid?(Map.put(field, :pattern, ["^/"]))
    refute ProviderSettings.valid?(Map.put(field, :pattern, "("))
    refute ProviderSettings.valid?(%{"key" => "binaryPath", "type" => "text", "pattern" => 42})
  end

  test "options that are not a list of options make the field invalid, without raising" do
    field = %{key: "binaryPath", label: "Binary", type: "text", default: "/opt/grok"}

    refute ProviderSettings.valid?(Map.put(field, :options, 42))
    refute ProviderSettings.valid?(Map.put(field, :options, [%{"value" => "x"}]))
    refute ProviderSettings.valid?(field |> Map.put(:type, "choice") |> Map.put(:options, 42))

    refute ProviderSettings.valid?(%{
             "key" => "binaryPath",
             "type" => "text",
             "default" => "/opt/grok",
             "options" => 42
           })

    assert ProviderSettings.valid?(Map.put(field, :options, [%{"value" => "x", "label" => "X"}]))
  end

  test "an atom-keyed false default and hidden flag survive wire/1" do
    [field] =
      ProviderSettings.wire([
        %{key: "telemetry", label: "Telemetry", type: "boolean", default: false, hidden: false}
      ])

    assert field["default"] == false
    assert field["hidden"] == false
  end

  test "a choice outside the manifest's options is refused" do
    fields = [
      %{
        key: "authMethod",
        label: "Sign-in method",
        type: "choice",
        options: [%{"value" => "oauth", "label" => "OAuth"}]
      }
    ]

    assert :ok = ProviderSettings.validate(fields, %{"authMethod" => "oauth"})

    assert {:error, "authMethod", _message} =
             ProviderSettings.validate(fields, %{"authMethod" => "carrier-pigeon"})
  end
end
