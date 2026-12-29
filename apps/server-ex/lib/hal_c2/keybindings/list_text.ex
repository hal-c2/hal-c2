defmodule HalC2.Keybindings.ListText do
  @moduledoc """
  The text of a JSON list the user writes by hand (keybindings.json), changed entry by
  entry: an entry that stays keeps every byte it was written with, and so does the space
  around it.
  """

  @doc """
  `text`, a JSON list, changed to hold `entries`. The entries it already has in that order
  stay as they are; one that moves keeps its own text, and a new one is written as compact
  JSON, set apart from the one before it as the last entry of `text` is.
  """
  @spec put(String.t(), [term]) :: String.t()
  def put(text, entries) do
    {open, items, close} = split(text)

    first =
      case items do
        [{_value, gap, _raw} | _] -> gap
        [] -> ""
      end

    apart =
      case Enum.drop(items, 1) do
        [] -> "," <> first
        rest -> rest |> List.last() |> elem(1)
      end

    # Only what stands first goes without a comma, and the first entry can come to stand later.
    items =
      with [{value, _gap, raw} | rest] <- items, do: [{value, apart, raw} | rest]

    {pieces, _left} =
      Enum.map_reduce(entries, items, fn entry, left ->
        case Enum.drop_while(left, fn {value, _gap, _raw} -> value !== entry end) do
          [{_value, gap, raw} | left] -> {{gap, raw}, left}
          [] -> {{apart, moved(items, entry) || JSON.encode!(entry)}, left}
        end
      end)

    listed =
      pieces
      |> Enum.with_index()
      |> Enum.map(fn {{gap, raw}, at} -> [if(at == 0, do: first, else: gap), raw] end)

    IO.iodata_to_binary([open, listed, close])
  end

  defp moved(items, entry),
    do: Enum.find_value(items, fn {value, _gap, raw} -> if value === entry, do: raw end)

  # `text` up to its entries, each entry with what sets it apart from the one before (for the
  # first, from the bracket) and its own text, and what follows the last one.
  defp split(text) do
    [before, rest] = :binary.split(text, "[")
    {items, close} = items(rest, [])
    {before <> "[", items, close}
  end

  defp items(text, items) do
    [gap] = Regex.run(~r/\A[\s,]*/, text)
    rest = cut(text, gap)

    case rest do
      "]" <> _ ->
        {Enum.reverse(items), text}

      _ ->
        {value, _acc, left} = JSON.decode(rest, nil, [])
        raw = binary_part(rest, 0, byte_size(rest) - byte_size(left))
        items(left, [{value, gap, raw} | items])
    end
  end

  defp cut(text, start),
    do: binary_part(text, byte_size(start), byte_size(text) - byte_size(start))
end
