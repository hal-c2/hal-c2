defmodule HalC2.Plugins.ZipTest do
  use ExUnit.Case, async: true

  alias HalC2.Plugins.Zip
  alias HalC2.Test.PluginZips

  @moduletag :tmp_dir

  @manifest JSON.encode!(%{
              "id" => "demo",
              "name" => "Demo",
              "version" => "1.0.0",
              "apiVersion" => 1,
              "description" => "A package in a zip."
            })

  defp files, do: %{"demo/plugin.json" => @manifest, "demo/ui/Main.qml" => "Item {}\n"}

  defp unpack(zip, dir), do: Zip.unpack(zip, Path.join(dir, "into"))

  # Whatever `unpack/2` refused, it wrote nothing outside `into`.
  defp only_into(dir), do: File.ls!(dir) -- ["into"]

  test "a zip of one package unpacks to its folder", %{tmp_dir: dir} do
    zip = PluginZips.zip(Map.put(files(), "__MACOSX/demo/._plugin.json", "junk"))
    assert {:ok, package} = unpack(zip, dir)
    assert package == Path.join([dir, "into", "demo"])
    assert File.read!(Path.join(package, "ui/Main.qml")) == "Item {}\n"
    refute File.exists?(Path.join([dir, "into", "__MACOSX"]))
  end

  test "an entry that climbs out of the folder is refused before anything is written",
       %{tmp_dir: dir} do
    zip = PluginZips.zip(Map.put(files(), "demo/../../escaped.txt", "out"))

    assert {:error, "demo/../../escaped.txt lies outside the package's folder."} =
             unpack(zip, dir)

    refute File.exists?(Path.join(dir, "into"))
    assert only_into(dir) == []
  end

  test "an absolute entry is refused", %{tmp_dir: dir} do
    # `:zip.create/3` strips a leading slash, so the name is set in the zip's bytes.
    zip =
      files()
      |> Map.put("Xhal-c2-zip-test-escaped.txt", "out")
      |> PluginZips.zip()
      |> :binary.replace("Xhal-c2-zip-test-escaped.txt", "/hal-c2-zip-test-escaped.txt", [:global])

    assert {:error, "/hal-c2-zip-test-escaped.txt lies outside the package's folder."} =
             unpack(zip, dir)

    refute File.exists?("/hal-c2-zip-test-escaped.txt")
    refute File.exists?(Path.join(dir, "into"))
  end

  test "a Windows path is refused", %{tmp_dir: dir} do
    zip = PluginZips.zip(Map.put(files(), "demo\\..\\..\\escaped.txt", "out"))

    assert {:error, "demo\\..\\..\\escaped.txt lies outside the package's folder."} =
             unpack(zip, dir)
  end

  test "a symbolic link is refused, wherever it points", %{tmp_dir: dir} do
    for target <- ["../../../etc/passwd", "ui/Main.qml"] do
      zip = PluginZips.zip(files(), %{"demo/link.txt" => target})

      assert {:error, "demo/link.txt is a link. A plugin zip holds files only."} =
               unpack(zip, dir)

      refute File.exists?(Path.join(dir, "into"))
    end
  end

  test "a file beside the folder is refused", %{tmp_dir: dir} do
    zip = PluginZips.zip(Map.put(files(), "README.md", "hi"))
    assert {:error, "README.md lies outside the package's folder."} = unpack(zip, dir)
  end

  test "two packages in one zip are refused", %{tmp_dir: dir} do
    zip = PluginZips.zip(Map.put(files(), "other/plugin.json", @manifest))
    assert {:error, "The zip holds demo, other: one package per zip."} = unpack(zip, dir)
  end

  test "a folder without plugin.json is refused", %{tmp_dir: dir} do
    zip = PluginZips.zip(Map.delete(files(), "demo/plugin.json"))
    assert {:error, "demo has no plugin.json."} = unpack(zip, dir)
  end

  test "a plugin.json that does not parse or names another id is refused", %{tmp_dir: dir} do
    zip = PluginZips.zip(Map.put(files(), "demo/plugin.json", "{\"id\": "))
    assert {:error, message} = unpack(zip, dir)
    assert message =~ "plugin.json"

    File.rm_rf!(Path.join(dir, "into"))

    zip =
      PluginZips.zip(
        Map.put(files(), "demo/plugin.json", String.replace(@manifest, "demo", "other"))
      )

    assert {:error, message} = unpack(zip, dir)
    assert message =~ "other"
  end

  test "what is not a zip, or an empty one, is refused", %{tmp_dir: dir} do
    assert {:error, "The file is not a zip."} = unpack("not a zip", dir)
    assert {:error, "The zip is empty."} = unpack(PluginZips.zip(%{}), dir)
  end

  test "a download is over https, or plain http to this machine only" do
    assert {:error, "A plugin is downloaded over https."} =
             Zip.download("http://192.0.2.10/demo.zip")

    assert {:error, "A plugin is downloaded over https."} = Zip.download("file:///etc/passwd")
  end
end
