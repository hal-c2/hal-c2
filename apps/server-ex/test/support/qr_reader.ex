defmodule HalC2.Test.QrReader do
  @moduledoc """
  Reads back a QR code drawn in half blocks (`HalC2.QrCode.draw/1`), as a camera pointed at
  the terminal does: the text of a code of version 1 to 5 at level L, where one block holds
  it all. Like a camera it needs the three finder patterns to see a code at all, and it
  corrects no errors. `qr_code_test.exs` checks it on a code another encoder made.
  """
  import Bitwise

  # Black on white whatever the terminal's own colours are.
  @colours "\e[38;5;16;48;5;231m"
  @quiet 4

  @doc "The text of `drawn`, which must have its colours and its light border."
  def read(drawn) do
    lines = String.split(drawn, "\n")

    true =
      Enum.all?(lines, &(String.starts_with?(&1, @colours) and String.ends_with?(&1, "\e[0m")))

    rows =
      Enum.flat_map(lines, fn line ->
        cells =
          line
          |> String.replace(~r/\e\[[0-9;]*m/, "")
          |> String.graphemes()
          |> Enum.map(
            &Map.fetch!(%{"█" => {1, 1}, "▀" => {1, 0}, "▄" => {0, 1}, " " => {0, 0}}, &1)
          )

        [Enum.map(cells, &elem(&1, 0)), Enum.map(cells, &elem(&1, 1))]
      end)

    size = length(hd(rows)) - 2 * @quiet

    modules =
      for {row, y} <- Enum.with_index(rows, -@quiet),
          {dark, x} <- Enum.with_index(row, -@quiet),
          into: %{},
          do: {{x, y}, dark}

    inside = 0..(size - 1)
    border = for {{x, y}, dark} <- modules, x not in inside or y not in inside, do: dark
    0 = Enum.sum(border)
    text(modules, size)
  end

  @doc "The text of a code given as a map of `{x, y}` to 1 (dark) or 0, `size` a side."
  def text(modules, size) do
    finders!(modules, size)
    mask = bxor(modules[{2, 8}] <<< 2 ||| modules[{3, 8}] <<< 1 ||| modules[{4, 8}], 0b101)

    bits =
      for {right, n} <- Enum.with_index(columns(size)),
          row <- 0..(size - 1),
          y = if(rem(n, 2) == 0, do: size - 1 - row, else: row),
          x <- [right, right - 1],
          not function?(x, y, size),
          into: <<>>,
          do: <<bxor(modules[{x, y}], if(masked?(mask, x, y), do: 1, else: 0))::1>>

    # Byte mode, an eight-bit length, then the text.
    <<4::4, length, text::binary-size(length), _::bitstring>> = bits
    text
  end

  # A dark ring around a dark middle, with a light ring between and a light edge.
  defp finders!(modules, size) do
    for {cx, cy} <- [{3, 3}, {size - 4, 3}, {3, size - 4}], dx <- -4..4, dy <- -4..4 do
      dark = if max(abs(dx), abs(dy)) in [2, 4], do: 0, else: 1

      if Map.get(modules, {cx + dx, cy + dy}, 0) != dark,
        do: raise("no finder pattern at #{cx}, #{cy}")
    end
  end

  # The right-hand column of each pair, skipping the timing column.
  defp columns(size), do: for(x <- (size - 1)..1//-2, do: if(x <= 6, do: x - 1, else: x))

  defp function?(x, y, size) do
    (x < 9 and y < 9) or (x >= size - 8 and y < 9) or (x < 9 and y >= size - 8) or
      x == 6 or y == 6 or
      (size > 21 and abs(x - (size - 7)) <= 2 and abs(y - (size - 7)) <= 2)
  end

  defp masked?(0, x, y), do: rem(x + y, 2) == 0
  defp masked?(1, _x, y), do: rem(y, 2) == 0
  defp masked?(2, x, _y), do: rem(x, 3) == 0
  defp masked?(3, x, y), do: rem(x + y, 3) == 0
  defp masked?(4, x, y), do: rem(div(x, 3) + div(y, 2), 2) == 0
  defp masked?(5, x, y), do: rem(x * y, 2) + rem(x * y, 3) == 0
  defp masked?(6, x, y), do: rem(rem(x * y, 2) + rem(x * y, 3), 2) == 0
  defp masked?(7, x, y), do: rem(rem(x + y, 2) + rem(x * y, 3), 2) == 0
end
