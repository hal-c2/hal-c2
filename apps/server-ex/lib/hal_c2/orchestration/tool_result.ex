defmodule HalC2.Orchestration.ToolResult do
  @moduledoc """
  What a tool call returned, as the text a client is sent when it asks for it
  (`orchestration.getCommandOutput`), at most `limit/0` bytes of it. Its images are the
  call's attachments.

  Text keeps its end, as a command's output does. A structured result is one JSON value,
  which a cut anywhere would break, so it is made smaller before it is encoded: it keeps
  what comes first, and wherever something was left out it says so.
  """

  alias HalC2.Orchestration.CommandTail

  @limit 256 * 1024
  # What a list or an object sets aside for its brackets and for saying what it left out.
  @reserve 64

  def limit, do: @limit

  @doc "The text of a tool call's `output`: its text blocks, or a structured result as JSON."
  @spec text(term) :: String.t()
  def text(nil), do: ""
  def text(text) when is_binary(text), do: CommandTail.cut(text, @limit)

  def text([%{"type" => _} | _] = blocks) do
    texts = for %{"text" => text} when is_binary(text) <- blocks, do: text
    texts |> Enum.join("\n") |> CommandTail.cut(@limit)
  end

  def text(result) do
    json = JSON.encode!(result)

    if byte_size(json) <= @limit do
      json
    else
      {smaller, _left} = shrink(result, @limit)
      JSON.encode!(smaller)
    end
  end

  # `value` made to fit in `left` bytes of JSON, and how many of them it leaves.
  defp shrink(list, left) when is_list(list) do
    {items, omitted, left} = take(list, left - @reserve, &shrink/2)
    {if(omitted == 0, do: items, else: items ++ [omitted(omitted)]), unreserved(left, omitted)}
  end

  defp shrink(map, left) when is_map(map) do
    {entries, omitted, left} =
      take(Map.to_list(map), left - @reserve, fn {key, value}, left ->
        {value, left} = shrink(value, left - size(key))
        {{key, value}, left}
      end)

    entries = if omitted == 0, do: entries, else: [{"…", omitted(omitted)} | entries]
    {Map.new(entries), unreserved(left, omitted)}
  end

  defp shrink(text, left) when is_binary(text) do
    size = size(text)
    if size <= left, do: {text, left - size}, else: {shorten(text, left - @reserve), 0}
  end

  defp shrink(value, left), do: {value, left - size(value)}

  # One that left nothing out used only two of the bytes it set aside, its brackets.
  defp unreserved(left, 0), do: left + @reserve - 2
  defp unreserved(left, _omitted), do: left

  # The first of `items` that fit, how many did not, and the bytes left.
  defp take(items, left, shrink, taken \\ [])
  defp take([], left, _shrink, taken), do: {Enum.reverse(taken), 0, left}

  defp take([item | rest] = items, left, shrink, taken) do
    # A comma or a colon goes with each.
    if left > @reserve and key_size(item) < left - @reserve do
      {item, left} = shrink.(item, left - 2)
      take(rest, left, shrink, [item | taken])
    else
      {Enum.reverse(taken), length(items), 0}
    end
  end

  defp key_size({key, _value}), do: size(key)
  defp key_size(_item), do: 0

  # The start of a text that is too long for `room` bytes of JSON, of whole characters.
  # A character may take several bytes more there than in the text, so it tries less and
  # less of the text.
  defp shorten(text, room), do: shorten(text, room, min(max(room, 0), byte_size(text)))

  defp shorten(text, room, bytes) do
    start = binary_part(text, 0, bytes)
    start = binary_part(start, 0, bytes - CommandTail.unfinished_character(start))

    if start == "" or size(start) <= room,
      do: start <> "… (#{byte_size(text) - byte_size(start)} more bytes)",
      else: shorten(text, room, div(bytes, 2))
  end

  defp omitted(count), do: "… (#{count} more)"
  defp size(value), do: value |> JSON.encode!() |> byte_size()
end
