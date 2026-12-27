defmodule HalC2.YamlBlocks do
  @moduledoc """
  YAML block scalars (`key: >` and `key: |` with the text indented on the lines after),
  for the readers of skill and agent file headers: each reads its header line by line and
  has its own idea of what a line may hold, but the text of a block is the same to all.
  """

  # The key, `|` or `>`, and how deep the text is indented and how its end is kept, in
  # either order.
  @header ~r/^( *)([^\s#:][^:]*):[ \t]+([|>])(?:([+-])?([1-9])?|([1-9])([+-]))[ \t]*(?:[ \t]#.*)?$/

  @doc """
  `lines` with each block scalar in them taken together: `{indent, key, text}` where the
  key's line and its text stood, `indent` being the spaces before the key. Every other line
  comes back as it is.
  """
  @spec collect([String.t()]) :: [String.t() | {non_neg_integer, String.t(), String.t()}]
  def collect([]), do: []

  def collect([line | rest]) do
    case Regex.run(@header, String.trim_trailing(line)) do
      [_, before, key, style | how] ->
        indent = byte_size(before)
        {block, rest} = Enum.split_while(rest, &(blank?(&1) or spaces(&1) > indent))
        how = Enum.join(how)
        [{indent, String.trim(key), text(block, indent, style, how)} | collect(rest)]

      nil ->
        [line | collect(rest)]
    end
  end

  defp text(block, indent, style, how) do
    depth =
      case Regex.run(~r/\d/, how) do
        [digit] -> indent + String.to_integer(digit)
        nil -> depth(block)
      end

    # The spaces of an empty line past the text's own indentation are text.
    lines = Enum.map(block, &unindent(&1, depth))
    {ending, lines} = lines |> Enum.reverse() |> Enum.split_while(&(&1 == ""))
    text = lines |> Enum.reverse() |> join(style)

    cond do
      how =~ "+" -> text <> String.duplicate("\n", length(ending) + min(length(lines), 1))
      how =~ "-" or text == "" -> text
      true -> text <> "\n"
    end
  end

  # As deep as the first line that is not empty, or with none, as the deepest.
  defp depth(block) do
    case Enum.find(block, &(not blank?(&1))) do
      nil -> block |> Enum.map(&spaces/1) |> Enum.max(fn -> 0 end)
      line -> spaces(line)
    end
  end

  defp join(lines, "|"), do: Enum.join(lines, "\n")

  # A folded text's line ends are spaces, except around an empty line or one indented further.
  defp join(lines, ">") do
    {text, _last, _empty} =
      Enum.reduce(lines, {[], nil, 0}, fn
        "", {text, last, empty} ->
          {text, last, empty + 1}

        line, {text, last, empty} ->
          between =
            cond do
              last == nil -> String.duplicate("\n", empty)
              further?(last) or further?(line) -> String.duplicate("\n", empty + 1)
              empty > 0 -> String.duplicate("\n", empty)
              true -> " "
            end

          {[text, between, line], line, 0}
      end)

    IO.iodata_to_binary(text)
  end

  defp further?(line), do: String.starts_with?(line, [" ", "\t"])
  defp blank?(line), do: String.trim(line) == ""
  defp spaces(line), do: byte_size(line) - byte_size(String.trim_leading(line, " "))

  defp unindent(line, depth) do
    cut = min(depth, spaces(line))
    line |> binary_part(cut, byte_size(line) - cut) |> String.trim_trailing("\r")
  end
end
