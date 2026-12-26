defmodule HalC2.TextCut do
  @moduledoc """
  Cuts text to a size in bytes without cutting through a character. A cut inside a
  joined emoji leaves its joiner behind, or shows as another one.
  """

  @doc "The longest start of `text` in at most `bytes`, whole characters only."
  @spec bytes(String.t(), non_neg_integer) :: String.t()
  def bytes(text, bytes) when byte_size(text) <= bytes, do: text

  def bytes(text, bytes) do
    case whole(text, bytes, 0) do
      # One character larger than that (an endless run of accents): what fits of it, so
      # that a caller taking a text piece by piece gets to its end.
      0 -> text |> binary_part(0, bytes) |> valid()
      size -> binary_part(text, 0, size)
    end
  end

  defp whole(text, bytes, size) do
    case String.next_grapheme(text) do
      {character, rest} when size + byte_size(character) <= bytes ->
        whole(rest, bytes, size + byte_size(character))

      _ ->
        size
    end
  end

  defp valid(text) do
    if String.valid?(text),
      do: text,
      else: valid(binary_part(text, 0, byte_size(text) - 1))
  end
end
