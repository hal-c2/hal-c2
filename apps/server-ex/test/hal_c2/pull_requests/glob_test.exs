defmodule HalC2.PullRequests.GlobTest do
  use ExUnit.Case, async: true

  alias HalC2.PullRequests.Glob

  test "a star matches any run, slashes included, and a question mark one character" do
    assert Glob.match("ci/*", "ci/build")
    assert Glob.match("*", "ci/build/linux")
    assert Glob.match("ci/**", "ci/build/linux")
    assert Glob.match("build (?)", "build (1)")
    assert Glob.match("lint", "lint")
    assert Glob.match("*", "")
    refute Glob.match("ci/*", "lint")
    refute Glob.match("build (?)", "build (10)")
    refute Glob.match("lint", "lint ")
  end

  test "brackets, braces and escapes are not evaluated" do
    for pattern <- ["build-[ab]", "{lint,test}", "a\\*"],
        do: assert(Glob.match(pattern, "anything") == :unevaluable)
  end

  # A backtracking match tries every placing of the stars: some 200^12 here.
  test "many stars against a long name end at once" do
    name = String.duplicate("a", 200)
    refute Glob.match(String.duplicate("*a", 12) <> "*b", name)
    assert Glob.match(String.duplicate("*a", 12) <> "*", name)
  end
end
