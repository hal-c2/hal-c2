defmodule HalC2.Test.JsonlTest do
  use ExUnit.Case, async: true

  alias HalC2.Test.Jsonl

  test "a last line without a newline is one the fake is still writing, so it is left out" do
    assert Jsonl.lines("a\nb") == ["a"]
    assert Jsonl.decode(~s({"n": 1}\n{"recv": {"message": "plain m004", "ty)) == [%{"n" => 1}]
  end

  test "every line ended by a newline counts" do
    assert Jsonl.lines("a\nb\n") == ["a", "b"]
    assert Jsonl.decode(~s({"n": 1}\n{"n": 2}\n)) == [%{"n" => 1}, %{"n" => 2}]
  end

  test "an empty log and blank lines read as nothing" do
    assert Jsonl.lines("") == []
    assert Jsonl.lines("\n") == []
    assert Jsonl.lines("a\n\nb\n") == ["a", "b"]
  end
end
