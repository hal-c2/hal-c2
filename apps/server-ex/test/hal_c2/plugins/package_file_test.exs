defmodule HalC2.Plugins.PackageFileTest do
  use ExUnit.Case, async: true

  alias HalC2.Plugins.Package

  @moduletag :tmp_dir

  test "a page in Ljós's API and its TypeScript are served as text", %{tmp_dir: dir} do
    files = %{
      "ui/Inbox.ljos" => "import Ljos.Ui\nItem {}\n",
      "ui/Inbox.qml" => "import QtQuick\nItem {}\n",
      "ui/store.lts" => "export const n: int = 1\n",
      "ui/util.ts" => "export const n: number = 1\n"
    }

    for {path, content} <- files do
      File.mkdir_p!(Path.join(dir, Path.dirname(path)))
      File.write!(Path.join(dir, path), content)
    end

    for {path, content} <- files do
      assert {:ok, %{"encoding" => "utf8", "content" => ^content, "path" => ^path}} =
               Package.file(dir, path, "r1")
    end
  end

  test "a file of another kind is served as base64", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "icon.png"), <<137, 80, 78, 71>>)

    assert {:ok, %{"encoding" => "base64", "content" => content}} =
             Package.file(dir, "icon.png", "r1")

    assert Base.decode64!(content) == <<137, 80, 78, 71>>
  end
end
