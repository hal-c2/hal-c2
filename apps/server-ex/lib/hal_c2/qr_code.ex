defmodule HalC2.QrCode do
  @moduledoc """
  A link as a QR code drawn in a terminal, for `HalC2.Pair`. The smallest code that holds
  the text's bytes (ISO/IEC 18004: byte mode, error correction level L, versions 1 to 40).

  Encoding only, and written here because nothing in the release's dependencies does it.
  """
  import Bitwise

  # Per version from 1, at level L: error correction bytes a block, and blocks.
  @ecc {7, 10, 15, 20, 26, 18, 20, 24, 30, 18, 20, 24, 26, 30, 22, 24, 28, 30, 28, 28, 28, 28, 30,
        30, 26, 28, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30}
  @blocks {1, 1, 1, 1, 1, 2, 2, 2, 2, 4, 4, 4, 4, 4, 6, 6, 6, 6, 7, 8, 8, 9, 9, 10, 12, 12, 12,
           13, 14, 15, 16, 17, 18, 19, 19, 20, 21, 22, 24, 25}

  # The light border a reader needs around the code, in modules.
  @quiet 4

  # Black on white by number, not the theme's own black and white: a reader wants dark on
  # light whatever the terminal's colours are.
  @colours "\e[38;5;16;48;5;231m"

  @doc """
  `text` drawn two modules to a character with half blocks: `{:ok, columns, drawn}`, or
  `{:error, :too_long}` past the 2953 bytes the largest code holds.
  """
  @spec draw(String.t()) :: {:ok, pos_integer, String.t()} | {:error, :too_long}
  def draw(text) do
    with {:ok, size, dark} <- encode(text) do
      range = -@quiet..(size + @quiet - 1)

      lines =
        for y <- Enum.take_every(range, 2) do
          row = for x <- range, into: "", do: half(dark[{x, y}], dark[{x, y + 1}])
          [@colours, row, "\e[0m"]
        end

      {:ok, Range.size(range), lines |> Enum.intersperse("\n") |> IO.iodata_to_binary()}
    end
  end

  defp half(1, 1), do: "█"
  defp half(1, _), do: "▀"
  defp half(_, 1), do: "▄"
  defp half(_, _), do: " "

  @doc """
  The code itself: `{:ok, size, modules}`, `size` modules a side and `modules` a map of
  `{x, y}` to 1 (dark) or 0.
  """
  def encode(text) do
    case Enum.find(1..40, &(byte_size(text) <= capacity(&1))) do
      nil ->
        {:error, :too_long}

      version ->
        size = version * 4 + 17
        fixed = fixed(version, size)
        data = place(codewords(text, version), fixed, size)

        modules =
          0..7
          |> Enum.map(fn mask -> masked(data, fixed, mask, size) end)
          |> Enum.min_by(&penalty(&1, size))

        {:ok, size, modules}
    end
  end

  # --- bytes ---------------------------------------------------------------------------

  defp capacity(version), do: data_bytes(version) - if(version < 10, do: 2, else: 3)

  defp data_bytes(version),
    do: div(raw_bits(version), 8) - elem(@ecc, version - 1) * elem(@blocks, version - 1)

  # The modules left for data once the fixed patterns are drawn.
  defp raw_bits(version) do
    all = (16 * version + 128) * version + 64
    aligned = div(version, 7) + 2

    cond do
      version == 1 -> all
      version < 7 -> all - ((25 * aligned - 10) * aligned - 55)
      true -> all - ((25 * aligned - 10) * aligned - 55) - 36
    end
  end

  # Mode, length, text and padding, cut into blocks that each get their error correction,
  # then a byte of each block in turn.
  defp codewords(text, version) do
    total = data_bytes(version)
    count = if version < 10, do: 8, else: 16
    bits = <<4::4, byte_size(text)::size(count), text::binary, 0::4>>
    padding = Stream.cycle([0xEC, 0x11]) |> Enum.take(total - byte_size(bits))
    data = :binary.bin_to_list(bits) ++ padding

    count = elem(@blocks, version - 1)
    ecc = elem(@ecc, version - 1)
    short = count - rem(total, count)
    divisor = divisor(ecc)

    {blocks, []} =
      Enum.map_reduce(1..count, data, fn n, rest ->
        Enum.split(rest, div(total, count) + if(n > short, do: 1, else: 0))
      end)

    interleave(blocks) ++ interleave(Enum.map(blocks, &remainder(&1, divisor)))
  end

  defp interleave(blocks) do
    case Enum.reject(blocks, &(&1 == [])) do
      [] -> []
      blocks -> Enum.map(blocks, &hd/1) ++ interleave(Enum.map(blocks, &tl/1))
    end
  end

  # Reed-Solomon over GF(2^8) with 0x11D: the product of (x - 2^i), highest term dropped.
  defp divisor(degree) do
    start = List.duplicate(0, degree - 1) ++ [1]

    {divisor, _root} =
      Enum.reduce(1..degree, {start, 1}, fn _, {terms, root} ->
        next = tl(terms) ++ [0]
        {Enum.zip_with(terms, next, &bxor(times(&1, root), &2)), times(root, 2)}
      end)

    divisor
  end

  defp remainder(block, divisor) do
    Enum.reduce(block, Enum.map(divisor, fn _ -> 0 end), fn byte, [first | rest] ->
      factor = bxor(byte, first)
      Enum.zip_with(rest ++ [0], divisor, &bxor(&1, times(&2, factor)))
    end)
  end

  defp times(a, b) do
    Enum.reduce(7..0//-1, 0, fn i, z ->
      z |> bsl(1) |> bxor((z >>> 7) * 0x11D) |> bxor((b >>> i &&& 1) * a)
    end)
  end

  # --- modules -------------------------------------------------------------------------

  # Every module the data does not use; the format's are placeholders until a mask is chosen.
  defp fixed(version, size) do
    last = size - 1
    timing = for i <- 0..last, at <- [{i, 6}, {6, i}], into: %{}, do: {at, 1 - rem(i, 2)}

    finders =
      for {cx, cy} <- [{3, 3}, {size - 4, 3}, {3, size - 4}],
          dx <- -4..4,
          dy <- -4..4,
          (x = cx + dx) in 0..last,
          (y = cy + dy) in 0..last,
          into: %{},
          do: {{x, y}, if(max(abs(dx), abs(dy)) in [2, 4], do: 0, else: 1)}

    centres = centres(version, size)
    corners = [{6, 6}, {6, size - 7}, {size - 7, 6}]

    alignment =
      for cx <- centres,
          cy <- centres,
          {cx, cy} not in corners,
          dx <- -2..2,
          dy <- -2..2,
          into: %{},
          do: {{cx + dx, cy + dy}, if(max(abs(dx), abs(dy)) == 1, do: 0, else: 1)}

    [timing, finders, alignment, version(version, size), format(0, size)]
    |> Enum.reduce(&Map.merge(&2, &1))
  end

  defp centres(1, _size), do: []

  defp centres(version, size) do
    count = div(version, 7) + 2

    step =
      if version == 32, do: 26, else: div(version * 4 + count * 2 + 1, count * 2 - 2) * 2

    [6 | for(i <- 0..(count - 2), do: size - 7 - i * step)]
  end

  defp version(version, _size) when version < 7, do: %{}

  defp version(version, size) do
    bits = version <<< 12 ||| check(version, 12, 0x1F25)

    for i <- 0..17, a = size - 11 + rem(i, 3), b = div(i, 3), at <- [{a, b}, {b, a}], into: %{} do
      {at, bits >>> i &&& 1}
    end
  end

  # Level L is 01. Twice over: around the first finder, and beside the other two.
  defp format(mask, size) do
    value = 1 <<< 3 ||| mask
    bits = bxor(value <<< 10 ||| check(value, 10, 0x537), 0x5412)

    first =
      for(i <- 0..5, do: {8, i}) ++
        [{8, 7}, {8, 8}, {7, 8}] ++ for(i <- 9..14, do: {14 - i, 8})

    second = for(i <- 0..7, do: {size - 1 - i, 8}) ++ for(i <- 8..14, do: {8, size - 15 + i})

    for places <- [first, second], {at, i} <- Enum.with_index(places), into: %{} do
      {at, bits >>> i &&& 1}
    end
    |> Map.put({8, size - 8}, 1)
  end

  # The remainder of `value` shifted by `degree`, by the polynomial `by`.
  defp check(value, degree, by) do
    Enum.reduce(1..degree, value, fn _, r -> bxor(r <<< 1, (r >>> (degree - 1)) * by) end)
  end

  # Two columns at a time from the right, up and down in turn, past the timing column. The
  # few modules left over stay light.
  defp place(codewords, fixed, size) do
    bits = for byte <- codewords, i <- 7..0//-1, do: byte >>> i &&& 1
    rights = Enum.map((size - 1)..1//-2, &if(&1 <= 6, do: &1 - 1, else: &1))

    free =
      for {right, n} <- Enum.with_index(rights),
          row <- 0..(size - 1),
          y = if(rem(n, 2) == 0, do: size - 1 - row, else: row),
          x <- [right, right - 1],
          not is_map_key(fixed, {x, y}),
          do: {x, y}

    Enum.zip(free, bits ++ List.duplicate(0, length(free) - length(bits)))
  end

  defp masked(data, fixed, mask, size) do
    data = for {{x, y} = at, bit} <- data, into: %{}, do: {at, bxor(bit, mask(mask, x, y))}
    fixed |> Map.merge(data) |> Map.merge(format(mask, size))
  end

  defp mask(mask, x, y) do
    value =
      case mask do
        0 -> rem(x + y, 2)
        1 -> rem(y, 2)
        2 -> rem(x, 3)
        3 -> rem(x + y, 3)
        4 -> rem(div(x, 3) + div(y, 2), 2)
        5 -> rem(x * y, 2) + rem(x * y, 3)
        6 -> rem(rem(x * y, 2) + rem(x * y, 3), 2)
        7 -> rem(rem(x + y, 2) + rem(x * y, 3), 2)
      end

    if value == 0, do: 1, else: 0
  end

  # How hard a mask makes the code to read: long runs, blocks of one colour, shapes like a
  # finder's, and too much of one colour. Any mask reads; the least penalty reads best.
  defp penalty(modules, size) do
    range = 0..(size - 1)
    rows = for y <- range, do: for(x <- range, do: modules[{x, y}])
    columns = for x <- range, do: for(y <- range, do: modules[{x, y}])

    lines =
      for line <- rows ++ columns, reduce: 0 do
        sum -> sum + runs(line) + finderlike(IO.iodata_to_binary(Enum.map(line, &(&1 + ?0))))
      end

    blocks =
      for {a, b} <- Enum.zip(rows, tl(rows)),
          [{c, c}, {c, c}] <- Enum.chunk_every(Enum.zip(a, b), 2, 1, :discard),
          reduce: 0,
          do: (sum -> sum + 3)

    dark = rows |> List.flatten() |> Enum.sum()
    lines + blocks + div(abs(dark * 20 - size * size * 10), size * size) * 10
  end

  defp runs(line) do
    for run <- Enum.chunk_by(line, & &1), (n = length(run)) >= 5, reduce: 0 do
      sum -> sum + n - 2
    end
  end

  defp finderlike(line) do
    line = "0000" <> line <> "0000"
    40 * (count(line, "00001011101") + count(line, "10111010000"))
  end

  defp count(line, pattern), do: line |> :binary.matches(pattern) |> length()
end
