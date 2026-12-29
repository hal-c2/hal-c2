defmodule HalC2.OneLineTest do
  use ExUnit.Case, async: true

  alias HalC2.OneLine

  test "line breaks, control and invisible characters become one space" do
    assert OneLine.text(" a\r\n\tb\u2028c\u202Ed\u200Be\e[31mf\0 ", 100) == "a b c d e f"
  end

  test "a title keeps its script and its emoji" do
    title = "नेपाल क्‍ष 👩‍💻 Ólafur"
    assert OneLine.text(title, 100) == title
  end

  test "text that is too long ends in an ellipsis" do
    assert OneLine.text("abcdef", 6) == "abcdef"
    assert OneLine.text("abcdefg", 6) == "abcde…"
  end

  test "bytes that are no text do not raise, and a long text is cut between characters" do
    assert OneLine.text(<<"a", 0xFF, "b">>, 10) == "a\uFFFDb"
    long = String.duplicate("é", 1_000_000)
    assert OneLine.text(long, 5) == "éééé…"
    assert String.valid?(OneLine.text("a" <> long, 7))
  end
end
