defmodule HalC2.PullRequests.AzureTest do
  use ExUnit.Case, async: true

  alias HalC2.PullRequests.Azure

  describe "decode_cursor/1" do
    test "reads the iteration and file index the diff hands out" do
      assert Azure.decode_cursor("1:0") == {1, 0}
      assert Azure.decode_cursor("3:300") == {3, 300}
      assert Azure.decode_cursor("999999999:999999999") == {999_999_999, 999_999_999}
    end

    test "rejects anything else, so the diff starts from the top" do
      for cursor <- [
            nil,
            42,
            "",
            "0:5",
            "1",
            "1:",
            ":5",
            "1:-1",
            "-1:5",
            "01:5",
            "1:05",
            "1:5:7",
            " 1:5",
            "1:5\n",
            "1000000000:0",
            "1:1000000000",
            "Y3Vyc29yOnYyOpHOAAAB"
          ] do
        assert Azure.decode_cursor(cursor) == nil, inspect(cursor)
      end
    end
  end
end
