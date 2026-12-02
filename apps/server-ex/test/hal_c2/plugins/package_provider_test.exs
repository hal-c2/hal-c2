defmodule HalC2.Plugins.PackageProviderTest do
  use ExUnit.Case, async: true

  alias HalC2.Plugins.Package

  @moduletag :tmp_dir

  defp write(dir, fields) do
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
        "provider" => %{"driver" => "keyed", "name" => "Keyed", "instanceSettings" => fields}
      })
    )

    dir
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
