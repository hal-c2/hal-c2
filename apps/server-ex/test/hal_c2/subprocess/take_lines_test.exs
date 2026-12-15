defmodule HalC2.Subprocess.TakeLinesTest do
  use ExUnit.Case, async: true

  alias HalC2.Subprocess

  test "a line arriving in many reads is joined once whole" do
    {[], rest} = Subprocess.take_lines("", "ab", 10)
    {[], rest} = Subprocess.take_lines(rest, "cd", 10)
    assert {["abcde", "f"], "g"} = Subprocess.take_lines(rest, "e\nf\ng", 10)
  end

  test "the lines before one over the limit come out, then the split ends" do
    assert {["ok"], :too_long} = Subprocess.take_lines("", "ok\n0123456789x\nlater\n", 10)
  end

  test "an unfinished line over the limit ends the split before its end arrives" do
    {[], rest} = Subprocess.take_lines("", "012345", 10)
    assert {[], :too_long} = Subprocess.take_lines(rest, "6789x", 10)
  end
end
