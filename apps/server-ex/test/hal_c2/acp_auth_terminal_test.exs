defmodule HalC2.Acp.AuthTerminalTest do
  use ExUnit.Case, async: true

  alias HalC2.Acp.Auth

  test "login output is counted as clients count it, and split characters wait" do
    box = "╭─╮"
    # Box drawing is 3 bytes a character in UTF-8, 1 unit in UTF-16.
    assert Auth.utf16_length("\e[?25l" <> box) == 9
    assert Auth.utf16_length("😀") == 2

    <<first::binary-size(4), rest::binary>> = "ab" <> box
    assert Auth.complete_utf8(first) == {"ab", <<0xE2, 0x95>>}
    assert Auth.complete_utf8(<<0xE2, 0x95>> <> rest) == {box, ""}
    assert Auth.complete_utf8("plain") == {"plain", ""}
  end

  test "what is kept of the output ends it, whole characters only" do
    assert Auth.recent("abc", 3) == "abc"
    assert Auth.recent("abcd", 3) == "bcd"
    # 9 bytes in UTF-8, 3 as clients count.
    assert Auth.recent("╭─╮", 3) == "╭─╮"
    assert Auth.recent("a╭─╮", 3) == "╭─╮"
    # An emoji counts as two, and is left out rather than halved.
    assert Auth.recent("a😀b", 3) == "😀b"
    assert Auth.recent("a😀b", 2) == "b"
  end
end
