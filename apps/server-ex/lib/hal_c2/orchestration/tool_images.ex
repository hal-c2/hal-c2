defmodule HalC2.Orchestration.ToolImages do
  @moduledoc """
  Images a tool call returns: a Codex dynamic tool's `inputImage` with a base64
  `data:` URL, an MCP tool's `image` content block (Codex, Pi, and ACP agents such as
  OpenCode), or Claude's `image` block with its `source`. Each is saved as one of
  the thread's attachments (`HalC2.Attachments.persist/1`) and listed in the call's
  `"attachments"`, as a pasted image is on a user message, so the image is shown with
  the tool call (pingdotgg/t3code#23284) and its base64 text never reaches the log or
  the clients. The call's `"output"` stays off the wire (`HalC2.Web.Wire`), so an image
  named only there would not be shown.
  """

  @data_url ~r/\Adata:(image\/[a-z0-9.+-]+);base64,([A-Za-z0-9+\/=]+)\z/i

  @doc """
  A tool call's `fields` with the images among `blocks`, the content of its result, saved
  as its `"attachments"`. An `"output"` that is that content keeps its other blocks, and
  for an image that could not be saved, why.
  """
  @spec store(map, term, String.t()) :: map
  def store(fields, blocks, thread_id) when is_list(blocks) do
    {rest, {images, _count}} =
      Enum.flat_map_reduce(blocks, {[], 0}, fn block, {images, count} ->
        case data_url(block) do
          nil -> {[block], {images, count}}
          url -> save(url, thread_id, images, count + 1)
        end
      end)

    fields = if fields["output"] == blocks, do: %{fields | "output" => rest}, else: fields
    if images == [], do: fields, else: Map.put(fields, "attachments", Enum.reverse(images))
  end

  def store(fields, _blocks, _thread_id), do: fields

  defp save({mime, url}, thread_id, images, n) do
    attachment = %{"dataUrl" => url, "mimeType" => mime, "name" => "tool-image-#{n}"}

    case HalC2.Attachments.persist(%{"threadId" => thread_id, "attachments" => [attachment]}) do
      {:ok, %{"attachments" => [saved]}} ->
        {[], {[saved | images], n}}

      # An image that cannot be saved (too large, say) is named without its data.
      {:error, %{"message" => message}} ->
        {[%{"type" => "image", "mimeType" => mime, "error" => message}], {images, n}}
    end
  end

  # The type and `data:` URL of an image block that holds its data, else nil.
  defp data_url(%{"type" => "inputImage", "imageUrl" => url}) when is_binary(url) do
    case Regex.run(@data_url, url) do
      [_, mime, _data] -> {String.downcase(mime), url}
      _ -> nil
    end
  end

  defp data_url(%{"type" => "image", "data" => data, "mimeType" => mime})
       when is_binary(data) and is_binary(mime),
       do: {mime, "data:#{mime};base64,#{data}"}

  defp data_url(%{
         "type" => "image",
         "source" => %{"type" => "base64", "media_type" => mime, "data" => data}
       }),
       do: data_url(%{"type" => "image", "mimeType" => mime, "data" => data})

  defp data_url(_block), do: nil
end
