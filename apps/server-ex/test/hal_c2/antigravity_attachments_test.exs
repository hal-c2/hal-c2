defmodule HalC2.AntigravityAttachmentsTest do
  # What Antigravity is sent of a message's files (upstream #13339, #28629).
  use ExUnit.Case, async: false

  alias HalC2.Acp.Antigravity

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    Application.put_env(:hal_c2, :home, tmp)
    File.mkdir_p!(HalC2.Attachments.dir())
    :ok
  end

  # A stored file of `size`, which takes no room on the disk.
  defp attached(name, mime, size) do
    id = "att-#{System.unique_integer([:positive])}"
    path = Path.join(HalC2.Attachments.dir(), id <> Path.extname(name))
    {:ok, file} = :file.open(path, [:write, :binary])
    {:ok, _} = :file.position(file, size)
    :ok = :file.truncate(file)
    :ok = :file.close(file)
    type = if String.starts_with?(mime, "image/"), do: "image", else: "file"
    %{type: type, id: id, name: name, mime_type: mime, path: path}
  end

  @mib 1024 * 1024

  test "an MP4 is linked where the session takes one, and else only named in the message" do
    video = attached("demo day.mp4", "video/mp4", 3 * @mib)

    assert Antigravity.attachment_blocks([video], true) ==
             {:ok,
              [
                %{
                  "type" => "resource_link",
                  "uri" => "file://" <> video.path,
                  "name" => "demo day.mp4",
                  "mimeType" => "video/mp4",
                  "size" => 3 * @mib
                }
              ]}

    assert Antigravity.attachment_blocks([video]) == {:ok, []}

    for {name, mime, size} <- [
          {"long.mp4", "video/mp4", 21 * @mib},
          {"clip.webm", "video/webm", @mib}
        ],
        do: assert(Antigravity.attachment_blocks([attached(name, mime, size)], true) == {:ok, []})
  end

  test "a link keeps the whole path of a file in a folder named with a # or a ?", %{tmp_dir: tmp} do
    Application.put_env(:hal_c2, :home, Path.join(tmp, "a #1?"))
    File.mkdir_p!(HalC2.Attachments.dir())
    video = attached("demo.mp4", "video/mp4", @mib)

    assert {:ok, [%{"uri" => uri}]} = Antigravity.attachment_blocks([video], true)
    assert %URI{path: path, query: nil, fragment: nil} = URI.parse(uri)
    assert URI.decode(path) == video.path
  end

  test "only files past the budget lose their own form, and an image is refused" do
    audio = for n <- 1..4, do: attached("clip-#{n}.mp3", "audio/mpeg", 15 * @mib)
    image = attached("photo.png", "image/png", 6 * @mib)

    assert {:ok, [_, _, _]} = Antigravity.attachment_blocks(audio)

    # A smaller file after one that did not fit still does.
    pdf = attached("doc.pdf", "application/pdf", @mib)
    assert {:ok, blocks} = Antigravity.attachment_blocks(audio ++ [pdf])
    assert Enum.map(blocks, & &1["type"]) == ~w(audio audio audio resource_link)

    assert Antigravity.attachment_blocks(audio ++ [image]) ==
             {:error,
              "Image 'photo.png' is too large. Antigravity accepts images up to 10 MiB " <>
                "and 50 MiB of native attachments per message."}
  end

  test "a video goes to a Gemini model of 1.4.5 or later" do
    models = [%{"slug" => "m1", "name" => "Gemini 3.8 Flash"}, %{"slug" => "m2", "name" => "GPT"}]

    assert Antigravity.takes_video?("1.4.5", "gemini-3.8-flash", nil)
    assert Antigravity.takes_video?("1.5.22", "m1", models)
    refute Antigravity.takes_video?("1.4.5", "m2", models)
    refute Antigravity.takes_video?("1.4.5", nil, models)
    refute Antigravity.takes_video?("1.4.4", "gemini-3.8-flash", models)
    refute Antigravity.takes_video?(nil, "gemini-3.8-flash", models)
  end
end
