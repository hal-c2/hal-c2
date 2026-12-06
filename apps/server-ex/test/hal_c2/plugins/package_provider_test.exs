defmodule HalC2.Plugins.PackageProviderTest do
  use ExUnit.Case, async: true

  alias HalC2.Plugins.Package

  @moduletag :tmp_dir

  defp write(dir, fields, provider \\ %{}) do
    dir = Path.join(dir, "keyed")
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "plugin.json"),
      JSON.encode!(%{
        "id" => "keyed",
        "name" => "Keyed",
        "version" => "1",
        "description" => "A provider with a key.",
        "apiVersion" => 1,
        "settings" => fields,
        "provider" =>
          Map.merge(
            %{"driver" => "keyed", "name" => "Keyed", "instanceSettings" => fields},
            provider
          )
      })
    )

    dir
  end

  test "a provider declaring one instance setting key twice is refused", %{tmp_dir: tmp} do
    dir =
      write(tmp, [], %{
        "instanceSettings" => [
          %{"key" => "mode", "type" => "text"},
          %{"key" => "mode", "type" => "boolean"}
        ]
      })

    assert {:error, message, _hash} = Package.read(dir)
    assert message =~ "provider.instanceSettings[1].key must differ"
  end

  test "a provider driver must be a slug an instance can name", %{tmp_dir: tmp} do
    for driver <- ["two words", "9lives", "dots.in.it", String.duplicate("a", 65)] do
      assert {:error, message, _hash} = Package.read(write(tmp, [], %{"driver" => driver}))
      assert message =~ "provider.driver must be letters"
    end

    for driver <- ["keyed", "claudeAgent", "my_driver-2", String.duplicate("a", 64)] do
      assert {:ok, manifest, _sources, _hash} =
               Package.read(write(tmp, [], %{"driver" => driver}))

      assert manifest.provider.driver == driver
    end
  end

  test "a visible list or object instance setting is refused, a hidden one kept", %{
    tmp_dir: tmp
  } do
    for type <- ["list", "object"] do
      field = %{"key" => "models", "type" => type}

      assert {:error, message, _hash} =
               Package.read(write(tmp, [], %{"instanceSettings" => [field]}))

      assert message =~ "provider instance setting HAL-C2 cannot show"

      assert {:ok, manifest, _sources, _hash} =
               Package.read(
                 write(tmp, [], %{"instanceSettings" => [Map.put(field, "hidden", true)]})
               )

      assert [%{key: "models", hidden: true}] = manifest.provider.instance_settings
    end
  end

  test "a field flagged secret is masked like a secret-typed one, in either list", %{tmp_dir: tmp} do
    dir =
      write(tmp, [
        %{"key" => "token", "type" => "text", "secret" => true},
        %{"key" => "apiKey", "type" => "secret"},
        %{"key" => "binaryPath", "type" => "text"}
      ])

    assert {:ok, manifest, _sources, _hash} = Package.read(dir)

    expected = %{"token" => true, "apiKey" => true, "binaryPath" => false}
    assert Map.new(manifest.provider.instance_settings, &{&1.key, &1.secret}) == expected
    assert Map.new(manifest.settings, &{&1.key, &1.secret}) == expected
  end
end
