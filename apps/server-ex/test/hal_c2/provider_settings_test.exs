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

    assert keys("claudeAgent") ==
             ["binaryPath", "homePath", "autoCompactWindow", "launchArgs", "idleCompaction"]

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
    assert {:ok, _} = Settings.put(good, elem(Settings.get(), 1))
  end

  test "a held value its pattern refuses holds no other change back, a new one is refused" do
    # Saved before the manifest declared its pattern; the runtime reads it as 300000.
    held = %{"providers" => %{"claudeAgent" => %{"autoCompactWindow" => "0300000"}}}
    assert {:ok, _} = Settings.put(held, elem(Settings.get(), 1))

    assert :ok = Settings.validate(Map.put(held, "enableAssistantStreaming", false))

    assert :ok =
             Settings.validate(
               put_in(held, ["providers", "claudeAgent", "binaryPath"], "/opt/claude")
             )

    assert {:error, %{"_tag" => "ServerSettingsError"}} =
             Settings.validate(
               put_in(held, ["providers", "claudeAgent", "autoCompactWindow"], "0400000")
             )

    # The same value is new to an instance that did not hold it.
    instance = %{"driver" => "claudeAgent", "config" => %{"autoCompactWindow" => "0300000"}}

    assert {:error, %{"_tag" => "ServerSettingsError", "message" => message}} =
             Settings.validate(Map.put(held, "providerInstances", %{"claude_work" => instance}))

    assert message =~ "claude_work"
  end

  test "an emptied persist field saves \"\" whatever its pattern" do
    fields = [
      %{
        key: "region",
        label: "Region",
        type: "text",
        pattern: "^prod$",
        clear_when_empty: "persist"
      }
    ]

    assert :ok = ProviderSettings.validate(fields, %{"region" => ""})
    assert :ok = ProviderSettings.validate(fields, %{"region" => "prod"})
    assert {:error, "region", _} = ProviderSettings.validate(fields, %{"region" => "dev"})

    omit = [Map.put(hd(fields), :clear_when_empty, "omit")]
    assert {:error, "region", _} = ProviderSettings.validate(omit, %{"region" => ""})
  end

  test "a secret field takes a secret reference, other fields do not" do
    ref = %{"provider" => "work", "reference" => "op://vault/item/field"}

    for field <- [
          %{key: "apiKey", label: "API key", type: "secret"},
          %{key: "token", label: "Token", type: "text", secret: true, pattern: "^tok-"}
        ] do
      assert :ok = ProviderSettings.validate([field], %{field.key => ref})
    end

    assert {:error, "region", _} =
             ProviderSettings.validate([%{key: "region", type: "text"}], %{"region" => ref})
  end

  test "what is wrong with a secret is said without showing it" do
    for field <- [
          %{key: "apiKey", label: "API key", type: "secret", pattern: "^key-"},
          %{key: "token", type: "text", secret: true, pattern: "^tok-"}
        ],
        value <- ["hunter2", ["hunter2"]] do
      assert {:error, key, message} = ProviderSettings.validate([field], %{field.key => value})
      assert key == field.key
      assert message =~ "cannot take that value"
      refute message =~ "hunter2"
    end
  end

  test "a setting is a secret by its description, else by its name" do
    fields = [%{"key" => "phrase", "secret" => true}, %{"key" => "authToken", "secret" => false}]
    assert ProviderSettings.secret?(fields, "phrase")
    refute ProviderSettings.secret?(fields, "authToken")
    assert ProviderSettings.secret?(fields, "apiKey")
    assert ProviderSettings.secret?([], "authToken")
    refute ProviderSettings.secret?([], "phrase")
  end

  test "an object field takes structured JSON, never text" do
    fields = [%{key: "customModels", label: "customModels", type: "object", hidden: true}]

    assert :ok = ProviderSettings.validate(fields, %{"customModels" => []})
    assert :ok = ProviderSettings.validate(fields, %{"customModels" => %{"a" => 1}})

    assert {:error, "customModels", _} =
             ProviderSettings.validate(fields, %{"customModels" => ~s({"a": 1})})
  end

  test "every bundled driver's instance settings are ones HAL-C2 can show and check" do
    for driver <- ~w(codex claudeAgent grok cursor opencode),
        field <- HalC2.Plugins.instance_settings(driver) do
      assert ProviderSettings.valid?(field), "#{driver}: #{inspect(field)}"
    end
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
    assert {:ok, _} = Settings.put(doc, elem(Settings.get(), 1))
    assert Settings.settings() == doc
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
