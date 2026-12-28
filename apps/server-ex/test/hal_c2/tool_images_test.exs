defmodule HalC2.ToolImagesTest do
  use ExUnit.Case, async: false

  alias HalC2.Orchestration.ToolImages

  @moduletag :tmp_dir
  @png <<137, 80, 78, 71, 13, 10, 26, 10, 1, 2, 3>>

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:hal_c2, :home),
        else: Application.put_env(:hal_c2, :home, previous)
    end)
  end

  defp image, do: %{"type" => "image", "mimeType" => "image/png", "data" => Base.encode64(@png)}

  defp text(text), do: %{"type" => "text", "text" => text}
  defp bytes(%{"id" => _} = saved), do: File.read!(HalC2.Attachments.path(saved))

  # Regression: a tool that returned `structuredContent` beside image blocks shows
  # the structured output, and its images were dropped unsaved.
  test "saves the images of a tool's content beside its structured output" do
    fields = %{"toolName" => "shop.chart", "input" => %{}, "output" => %{"hits" => 1}}
    stored = ToolImages.store(fields, [text("1 hit"), image()], "th-1")

    assert %{"output" => %{"hits" => 1}, "attachments" => [%{"type" => "image"} = saved]} = stored
    assert bytes(saved) == @png
    refute JSON.encode!(stored) =~ Base.encode64(@png)
  end

  # Regression: the wire leaves a tool's output out, so an image kept in it never
  # reached a client.
  test "images leave an output that is the content list, and reach the client" do
    content = [text("Two pages."), image(), image()]
    stored = ToolImages.store(%{"type" => "dynamic_tool", "output" => content}, content, "th-1")

    assert stored["output"] == [text("Two pages.")]
    assert [_, _] = sent = HalC2.Web.Wire.entity("turn-item", stored)["attachments"]
    assert Enum.map(sent, & &1["name"]) == ["tool-image-1", "tool-image-2"]
    assert Enum.map(sent, &bytes/1) == [@png, @png]
  end

  test "saves an image as Claude and Codex's own tools hand it over" do
    data = Base.encode64(@png)
    source = %{"type" => "base64", "media_type" => "image/png", "data" => data}

    blocks = [
      %{"type" => "image", "source" => source},
      %{"type" => "inputImage", "imageUrl" => "data:image/png;base64," <> data},
      # Neither holds an image's data.
      %{"type" => "image", "source" => %{"type" => "url", "url" => "https://example.com/a.png"}},
      %{"type" => "inputImage", "imageUrl" => "https://example.com/a.png"}
    ]

    assert %{"attachments" => [_, _] = saved} = ToolImages.store(%{}, blocks, "th-1")
    assert Enum.map(saved, &bytes/1) == [@png, @png]
  end

  test "a result without images is as it was" do
    fields = %{"output" => "ok"}

    for content <- [nil, "ok", [], [text("ok")]],
        do: assert(ToolImages.store(fields, content, "th-1") == fields)
  end

  # Regression: an attachments directory that cannot be written raised inside the
  # Codex notification handler and took the thread's runtime down.
  test "an image that cannot be written is an error block, not a crash" do
    # A file where the attachments directory belongs: it can be neither made nor written.
    File.mkdir_p!(Path.dirname(HalC2.Attachments.dir()))
    File.write!(HalC2.Attachments.dir(), "in the way")

    fields = %{"toolName" => "shop.chart", "input" => %{}, "output" => [image()]}
    stored = ToolImages.store(fields, fields["output"], "th-1")

    assert %{"output" => [%{"type" => "image", "error" => message} = block]} = stored
    refute is_map_key(stored, "attachments")
    assert is_binary(message)
    refute Map.has_key?(block, "data")
  end
end
