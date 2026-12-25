defmodule HalC2.PullRequests.ShellMergeTest do
  use ExUnit.Case, async: true

  alias HalC2.PullRequests.ShellMerge

  test "every spelling of a merge or a close counts" do
    for command <- [
          "gh pr merge",
          "gh pr merge 5 --squash --delete-branch",
          "gh pr close 5",
          "gh pr -R acme/shop merge 5",
          "gh pr --repo=acme/shop close 5",
          "cd shop && gh pr merge 5",
          "/usr/bin/gh pr merge 5",
          "bash -lc 'gh pr merge 5'",
          "glab mr merge 7",
          "glab mr accept 7",
          "glab mr -R acme/shop merge 7",
          "glab mr close 7",
          "tea pulls merge 7",
          "tea pull merge 7",
          "tea pr merge 7",
          "tea pr m 7",
          "tea pull close 7"
        ] do
      assert ShellMerge.command?(command), command
    end
  end

  test "other commands do not" do
    for command <- [
          "gh pr view 5",
          "gh pr create --title merge",
          "gh pr checks 5 --watch",
          "gh issue close 5",
          "glab mr view 7",
          "glab issue close 7",
          "tea pulls 7",
          "tea issues close 7",
          "git merge main",
          "steagh pr merge",
          "",
          nil,
          %{"command" => "gh pr merge 5"}
        ] do
      refute ShellMerge.command?(command), inspect(command)
    end
  end

  test "a long command is read without delay" do
    long = String.duplicate("gh pr ", 50_000)
    {micros, false} = :timer.tc(fn -> ShellMerge.command?(long) end)
    assert micros < 1_000_000
  end
end
