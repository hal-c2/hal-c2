defmodule HalC2.PullRequests.AzureTest do
  use ExUnit.Case, async: true

  alias HalC2.PullRequests.Azure

  describe "decode_cursor/1" do
    test "reads the iteration, file index and pull request tag the diff hands out" do
      assert Azure.decode_cursor("1:1:0a1b2c3d") == {1, 1, "0a1b2c3d"}
      assert Azure.decode_cursor("3:300:ffffffff") == {3, 300, "ffffffff"}

      assert Azure.decode_cursor("999999999:999999999:00000000") ==
               {999_999_999, 999_999_999, "00000000"}
    end

    test "rejects anything else, so the diff starts from the top" do
      for cursor <- [
            nil,
            42,
            "",
            "1:5",
            "1:0:0a1b2c3d",
            "0:5:0a1b2c3d",
            "1:5:0A1B2C3D",
            "1:5:0a1b2c3",
            "1:5:0a1b2c3d4",
            "1:5:",
            "1::0a1b2c3d",
            ":5:0a1b2c3d",
            "01:5:0a1b2c3d",
            "1:05:0a1b2c3d",
            " 1:5:0a1b2c3d",
            "1:5:0a1b2c3d\n",
            "1000000000:1:0a1b2c3d",
            "1:1000000000:0a1b2c3d",
            "Y3Vyc29yOnYyOpHOAAAB"
          ] do
        assert Azure.decode_cursor(cursor) == nil, inspect(cursor)
      end
    end
  end
end
