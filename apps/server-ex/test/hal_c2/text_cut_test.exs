defmodule HalC2.TextCutTest do
  use ExUnit.Case, async: true

  alias HalC2.TextCut

  # A woman, a joiner and a laptop: 11 bytes, one character.
  @coder "👩‍💻"

  test "leaves a text that fits alone" do
    assert TextCut.bytes("short", 5) == "short"
    assert TextCut.bytes("", 0) == ""
  end

  test "cuts before a character that does not fit whole" do
    assert TextCut.bytes("ééé", 3) == "é"
    assert TextCut.bytes("ab👍", 5) == "ab"
  end

  test "cuts before a joined emoji, wherever in it the limit falls" do
    for bytes <- 3..13, do: assert(TextCut.bytes("abc" <> @coder <> "d", bytes) == "abc")
    assert TextCut.bytes("abc" <> @coder <> "d", 14) == "abc" <> @coder
  end

  test "keeps an accent with its letter, and a flag whole" do
    assert TextCut.bytes("ae\u0301", 2) == "a"
    assert TextCut.bytes("a🇮🇸", 6) == "a"
  end

  test "takes what fits of a single character larger than the limit" do
    stacked = "e" <> String.duplicate("\u0301", 10)
    assert TextCut.bytes(stacked, 4) == "e\u0301"
    assert TextCut.bytes(stacked, 1) == "e"
  end
end
