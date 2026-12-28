defmodule HalC2.CommandScreenTest do
  use ExUnit.Case, async: true

  alias HalC2.Orchestration.CommandScreen

  defp plain(output),
    do: output |> CommandScreen.render() |> String.replace(~r/\e\[[\d;]*m/, "")

  test "output without control codes is left as it was printed" do
    for output <- ["", "a.txt\n", "one\n\n\ttwo  \n", ~s({"stdout":"界é"}\n)],
        do: assert(CommandScreen.render(output) == output)
  end

  test "a line redrawn after a carriage return shows its latest frame" do
    assert CommandScreen.render("[1/3]\r[2/3]\r[3/3] done\nnext") == "[3/3] done\nnext"
    assert CommandScreen.render("one\r\ntwo\r\n") == "one\ntwo\n"
    # What the shorter frame does not reach stays, as on a terminal, unless it is erased.
    assert CommandScreen.render("abcdef\rXY") == "XYcdef"
    assert CommandScreen.render("abcdef\r\e[KXY") == "XY"
    assert CommandScreen.render("ab\b\bc") == "cb"
  end

  test "several lines are redrawn in place when the cursor moves up" do
    frames =
      "layer a: 10%\nlayer b: 10%\n" <>
        "\e[2A\e[2Klayer a: 60%\n\e[2Klayer b: 40%\n" <>
        "\e[2A\e[2Klayer a: done\n\e[2Klayer b: done\n"

    assert CommandScreen.render(frames) == "layer a: done\nlayer b: done\n"
  end

  test "the cursor moves to where a terminal would put it" do
    for {output, expected} <- [
          {"a\nb\e[1;1HX", "X\nb"},
          {"a\nb\e[HX", "X\nb"},
          {"a\nb\e[9AX", "aX\nb"},
          {"a\nb\e[9BX", "a\nbX"},
          {"a\nb\e[FX", "X\nb"},
          {"a\nb\e[A\e[EX", "a\nX"},
          {"a\e[2CX", "a  X"},
          {"abc\e[9DX", "Xbc"},
          {"ab\e7cd\e8X", "abXd"},
          {"ab\e[scd\e[uX", "abXd"},
          {"a\nb\eMX", "aX\nb"}
        ],
        do: assert(CommandScreen.render(output) == expected, inspect(output))
  end

  test "erasing takes what it names" do
    for {output, expected} <- [
          {"abc\e[2D\e[K", "a"},
          {"abc\e[2D\e[1K", "  c"},
          {"abc\e[2KX", "   X"},
          {"a\nb\nc\e[1A\e[J", "a\nb"},
          {"a\nb\nc\e[1J", "\n\n "},
          {"a\nb\nc\e[2JX", "X"}
        ],
        do: assert(CommandScreen.render(output) == expected, inspect(output))
  end

  test "a clear of the scrollback leaves the last 64 lines" do
    lines = Enum.map_join(0..69, "\n", &"line #{&1}")
    assert CommandScreen.render(lines <> "\e[3J") == Enum.map_join(6..69, "\n", &"line #{&1}")
    # And the cursor cannot reach a line above them.
    assert CommandScreen.render(lines <> "\e[HX") == String.replace(lines, "line 6\n", "Xine 6\n")
  end

  test "characters are overwritten at terminal columns" do
    for {output, expected} <- [
          {"界éa\e[4GZ", "界éZ"},
          {"😀\e[1Gx", "x "},
          {"界a\e[3GZ", "界Z"},
          {"e\u0301a\e[2GZ", "e\u0301Z"},
          {"界a\bZ", "界Z"},
          {"界a\e[2GZ", " Za"},
          {"a界b\rXY", "XY b"},
          {"e\u0301a\rZ", "Za"},
          {"界a\e[2G\e[K", " "},
          {"界a\e[1G\e[1K", "  a"},
          {"\e[31m界\e[32ma\e[3GZ", "界Z"},
          {"e\e[31m\u0301a\e[1GZ", "Za"}
        ],
        do: assert(plain(output) == expected, inspect(output))
  end

  test "parameters and modes it does not support change nothing" do
    for code <- ~w(1.5A 1.5G 1$K 1$J >1A ?25l 1:2A 1:2K 1:2J 3K 4J 99K 99J),
        do: assert(CommandScreen.render("a\nb\nc\e[#{code}X") == "a\nb\ncX", code)
  end

  test "an escape sequence is hidden whole" do
    for code <- ["#8", "%G", " F", "-A", ".A", "(%5", "(B", "=", "]0;t\a", "]8;;u\e\\", "Pq\e\\"],
        do: assert(CommandScreen.render("a\e#{code}b") == "ab", inspect(code))

    # An unfinished one ends the text; a line or another escape ends one left open.
    for code <- ["", "[", "[3", "#", "]0;title"],
        do: assert(CommandScreen.render("a\e" <> code) == "a", inspect(code))

    assert CommandScreen.render("a\e#\n8b") == "a\n8b"
    assert CommandScreen.render("ok\e]0;title\nafter") == "ok\nafter"
    assert CommandScreen.render("ok\e]0;title\e\e[31mred") == "ok\e[0;31mred\e[0m"
    assert CommandScreen.render("a\x00\x07\x0B\x7F\u009Bb") == "ab"
  end

  test "colours and styles are kept, one line at a time" do
    assert CommandScreen.render("\e[1;31ma\nb\e[0mc") ==
             "\e[0;1;31ma\e[0m\n\e[0;1;31mb\e[0mc"

    for {codes, pen} <- [
          {"\e[1;31m\e[4:3m", "1;4;31"},
          {"\e[1;31;4m\e[4:0m", "1;31"},
          {"\e[1;31m\e[58;2;255;0;0m", "1;31"},
          {"\e[31m\e[58;5;1m", "31"},
          {"\e[4m\e[58:2::255:0:0m", "4"},
          {"\e[38:5:1:4m", "38;5;1"},
          {"\e[38:2::12:34:56m", "38;2;12;34;56"},
          {"\e[38:2:12:34:56m", "38;2;12;34;56"},
          {"\e[38;5;38;2m", "2;38;5;38"},
          {"\e[38;2:255:0:0;1m", "1;38;2;255;0;0"},
          {"\e[38;5:1;4m", "4;38;5;1"},
          {"\e[1;2;3;4;7;9m\e[22;23;24;27;29m\e[92;103m", "92;103"}
        ],
        do: assert(CommandScreen.render(codes <> "X") == "\e[0;#{pen}mX\e[0m", inspect(codes))

    assert CommandScreen.render("\e[31;42m\e[39;49mX") == "X"
  end

  test "bytes that are not text do not stop it" do
    assert CommandScreen.render("a\xFF\e[31m\xFF\e[0m") == "a\xFF\e[0;31m\xFF\e[0m"
  end
end
