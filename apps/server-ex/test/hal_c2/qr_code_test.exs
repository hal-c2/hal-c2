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
