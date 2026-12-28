defmodule HalC2.Acp.KimiSubagentImagesTest do
  # The images among the results of a Kimi subagent's tools, which reach the MC only
  # through the subagent's own record (`HalC2.Acp.Kimi.work/3`).
  use ExUnit.Case, async: false

  alias HalC2.Acp.Kimi
  alias HalC2.Orchestration.NativeSubagent
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @png <<137, 80, 78, 71, 13, 10, 26, 10, 1, 2, 3>>

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.create_thread("Survey")

    ids = %{
      thread: World.thread_id(context, "Survey"),
      run: "run-1",
      root_node: "node:root",
      provider_thread: nil,
      driver: "kimi"
    }

    blobs = Kimi.blobs(Path.join(dir, "session"), "sub-a1")
    File.mkdir_p!(blobs)
    {:ok, sub: NativeSubagent.start(ids, "task-1", %{"prompt" => "Look"}), blobs: blobs}
  end

  # The call a tool that returned `url` as an image leaves in the subagent's thread.
  defp call(sub, url, blobs) do
    called = %{"id" => "c1", "name" => "browser_capture", "arguments" => "{}"}

    returned = [
      %{"type" => "text", "text" => "The page."},
      %{"type" => "image_url", "imageUrl" => %{"url" => url}}
    ]

    [
      %{"role" => "assistant", "content" => [], "toolCalls" => [called]},
      %{"role" => "tool", "toolCallId" => "c1", "content" => returned}
    ]
    |> Enum.reduce(sub, &Kimi.work(&2, %{"message" => &1}, blobs))

    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(sub.child))
    [call] = Enum.filter(StreamState.list(state, "turn-item"), &(&1["type"] == "dynamic_tool"))
    call
  end

  test "an image in the record itself is one of the call's attachments", %{sub: sub, blobs: blobs} do
    call = call(sub, "data:image/png;base64," <> Base.encode64(@png), blobs)
    assert %{"output" => "The page.", "attachments" => [%{"id" => id}]} = call
    assert File.read!(HalC2.Attachments.path(%{"id" => id})) == @png
  end

  test "an image the record names by its hash is read from the agent's files", ctx do
    hash = Base.encode16(:crypto.hash(:sha256, @png), case: :lower)
    File.write!(Path.join(ctx.blobs, hash), @png)

    assert %{"attachments" => [%{"id" => id}]} =
             call(ctx.sub, "blobref:image/png;" <> hash, ctx.blobs)

    assert File.read!(HalC2.Attachments.path(%{"id" => id})) == @png
  end

  test "a name that is no hash, or whose file is gone, reads nothing", %{sub: sub, blobs: blobs} do
    File.write!(Path.join(Path.dirname(blobs), "secret"), @png)

    for ref <- ["blobref:image/png;../secret", "blobref:image/png;" <> String.duplicate("0", 64)] do
      call = call(sub, ref, blobs)
      assert call["output"] == "The page."
      refute is_map_key(call, "attachments")
    end
  end
end
