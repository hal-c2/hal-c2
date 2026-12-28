defmodule HalC2.OneLine do
  @moduledoc """
  What another program or a web page said, made safe to show beside HAL-C2's own words: one
  line, without control characters, no longer than asked.
  """

  # A character is four bytes at most; the rest is room for what `text/2` collapses.
  @bytes_per_character 8

  @doc """
  `text` on one line of at most `limit` characters. Line breaks, terminal colours, control
  and invisible formatting characters become spaces, and a run of them a single one. The joiners that
  scripts and emoji are written with stay.
  """
  def text(text, limit) when is_binary(text) do
    text = if String.valid?(text), do: text, else: String.replace_invalid(text)

    line =
      text
      |> head(limit * @bytes_per_character)
      |> String.replace(
        ~r/(?:\e\[[0-9;?]*[@-~]|[\p{Cc}\p{Z}\s]|(?![\x{200C}\x{200D}])\p{Cf})+/u,
        " "
      )
      |> String.trim()

    if String.length(line) > limit, do: String.slice(line, 0, limit - 1) <> "…", else: line
  end

  defp head(text, bytes) when byte_size(text) <= bytes, do: text
  defp head(text, bytes), do: text |> binary_part(0, bytes) |> String.replace_invalid("")
end
