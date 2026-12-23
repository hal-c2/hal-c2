defmodule HalC2.QrCodeTest do
  use ExUnit.Case, async: true

  alias HalC2.QrCode
  alias HalC2.Test.QrReader

  @link "http://192.168.1.20:3780/pair#token=K7QX2MRP9TWC"

  # `@link` by another encoder, libqrencode 4.1.1: `qrencode -8 -l L -t ASCII -m 0`.
  @golden """
  #######.#..##.##....#.#######
  #.....#..##...#.#.##..#.....#
  #.###.#...#.####..#.#.#.###.#
  #.###.#.....####.##...#.###.#
  #.###.#..#.#.....#.##.#.###.#
  #.....#...#.###.###.#.#.....#
  #######.#.#.#.#.#.#.#.#######
  ........#.##.#.##.#.#........
  ##.##.#..######.#####.#.....#
  .#..##..##..#..#.#####..#.##.
  #.##..#.#.##..###...#...#.#..
  ..#.....###.#.#..#.#...##...#
  #..##.##.#.###.##....##.....#
  ##.#.#..#......##...###.##.##
  #...####.#...#.#..##.#...##.#
  .........#.#..###.#.#.##..#.#
  .##.#.###.##.##......#.#.....
  ##..##.#.###..##.###...#####.
  ##.##.#.##.##.##.####..#....#
  ##.#....#.#..####...#.#.###..
  ####..###.#..##.##.#########.
  ........##...###.####...##...
  #######....#...#.####.#.##...
  #.....#..####.#..#..#...#...#
  #.###.#.##...#.#...######..##
  #.###.#.#..###.##..#...#.####
  #.###.#..##.#..#.##.#...#..##
  #.....#.##..#.###.#...###.#.#
  #######.#..#...#..#.#..#.#...
  """

  defp golden do
    lines = String.split(@golden, "\n", trim: true)

    modules =
      for {line, y} <- Enum.with_index(lines),
          {cell, x} <- Enum.with_index(String.graphemes(line)),
          into: %{},
          do: {{x, y}, if(cell == "#", do: 1, else: 0)}

    {length(lines), modules}
  end

  test "a link is the code another encoder makes of it, module for module" do
    {size, modules} = golden()
    assert {:ok, ^size, ^modules} = QrCode.encode(@link)
  end

  test "the scenarios' reader reads another encoder's code" do
    {size, modules} = golden()
    assert QrReader.text(modules, size) == @link
  end

  test "the reader sees no code without its three finder patterns" do
    {size, modules} = golden()

    for {x, y} <- [{3, 3}, {size - 1, 0}, {0, size - 4}, {7, 7}] do
      damaged = Map.update!(modules, {x, y}, &(1 - &1))
      assert_raise RuntimeError, ~r/no finder pattern/, fn -> QrReader.text(damaged, size) end
    end
  end

  # What `qrencode` makes of the first `length` bytes of the text below, as above, its
  # doubled columns halved: the sides, and the SHA-256 of the rows. They cover several error
  # correction blocks, blocks of two lengths, the version's own bits (from 7 on), the longer
  # length field (from 10 on) and the largest code, none of which the reader above takes.
  # Lengths where the two weigh the masks alike: for some (60, 230) they pick another one,
  # and every mask reads.
  @sums %{
    134 => {41, "e2b6a44337bd241fd17685e8ec3ea04df81f71db5b9d1972ea3e7f5977be9985"},
    135 => {45, "6e730350b3fca8fb07940e7cd6b7c149aa57eb0924e5084343bd094e7ee857af"},
    154 => {45, "083473d3b7b31f252f9983076eabf4ac8fae41572c8d57524232fcbfe336c200"},
    271 => {57, "65f2f98cd668156f61326a5afc852eb8df3174fd8713ae57914af07971a57519"},
    500 => {77, "68e11b172e53d1708bebf14dd20eb0f38764c4446e88826fbc04c986e9583950"},
    1000 => {105, "8009fd4223480b4a624c0b98838a6b61918573f4a0862cc4d2c4c1e2d2bd1bb8"},
    2953 => {177, "9eea79c6354f224f9efd2e03e0dfc70787175fc539262377100b15bf14c7ee1b"}
  }

  test "longer texts are the codes another encoder makes of them, up to the largest" do
    text = String.duplicate("The quick brown fox: 0123456789/", 100)

    for {length, {size, sum}} <- @sums do
      assert {:ok, ^size, modules} = QrCode.encode(binary_part(text, 0, length))

      rows =
        Enum.map_join(0..(size - 1), "\n", fn y ->
          for x <- 0..(size - 1), into: "", do: if(modules[{x, y}] == 1, do: "#", else: " ")
        end)

      assert Base.encode16(:crypto.hash(:sha256, rows), case: :lower) == sum, "#{length} bytes"
    end
  end

  # A code of version 5 is the largest the reader takes.
  test "drawn in half blocks, black on white with a light border, it reads back" do
    for length <- [1, 17, 18, 53, 78, 106] do
      text = String.duplicate("k7é-", 40) |> binary_part(0, length)
      assert {:ok, columns, drawn} = QrCode.draw(text)
      assert QrReader.read(drawn) == text

      lines = String.split(drawn, "\n")
      assert length(lines) == div(columns + 1, 2)

      for line <- lines do
        assert line |> String.replace(~r/\e\[[0-9;]*m/, "") |> String.length() == columns
      end
    end
  end

  test "the largest code is 177 modules a side, and more than it holds is refused" do
    assert {:ok, 177, _modules} = QrCode.encode(String.duplicate("a", 2953))
    assert {:error, :too_long} = QrCode.encode(String.duplicate("a", 2954))
  end
end
