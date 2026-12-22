defmodule HalC2.WorktreeLocationTest do
  use ExUnit.Case, async: true

  alias HalC2.WorktreeLocation

  describe "resolve/1" do
    test "empty is the default folder" do
      assert WorktreeLocation.resolve("") == {:ok, WorktreeLocation.default()}
      assert WorktreeLocation.resolve(nil) == {:ok, WorktreeLocation.default()}
      assert WorktreeLocation.resolve("   ") == {:ok, WorktreeLocation.default()}
    end

    test "an absolute folder, or one under the user's home, is used as written" do
      assert WorktreeLocation.resolve("/mnt/external/wt/") == {:ok, "/mnt/external/wt"}

      assert WorktreeLocation.resolve("~/worktrees") ==
               {:ok, Path.join(System.user_home!(), "worktrees")}
    end

    test "a path this machine cannot use names the setting" do
      for setting <- ["D:\\worktrees", "worktrees", "./wt", "/", "~bob/wt"] do
        assert {:error, detail} = WorktreeLocation.resolve(setting)
        assert detail =~ ~s(The worktree location "#{setting}")
        assert detail =~ "Settings › Storage"
      end
    end
  end

  test "roots/1 holds the default, the location and the usable earlier ones" do
    roots =
      WorktreeLocation.roots(%{
        "worktreesDirectory" => "/mnt/b/wt",
        "previousWorktreesDirectories" => ["/mnt/a/wt", "D:\\wt", "/mnt/b/wt"]
      })

    assert roots == [WorktreeLocation.default(), "/mnt/b/wt", "/mnt/a/wt"]
    assert WorktreeLocation.roots(%{}) == [WorktreeLocation.default()]
  end

  describe "remember/2" do
    test "moving away from a location remembers it" do
      old = %{"worktreesDirectory" => "/mnt/a/wt"}

      assert WorktreeLocation.remember(%{"worktreesDirectory" => "/mnt/b/wt"}, old) ==
               %{
                 "worktreesDirectory" => "/mnt/b/wt",
                 "previousWorktreesDirectories" => ["/mnt/a/wt"]
               }
    end

    test "a document that left the list out keeps the one saved" do
      old = %{"worktreesDirectory" => "/b", "previousWorktreesDirectories" => ["/a"]}

      assert WorktreeLocation.remember(%{"worktreesDirectory" => "/b"}, old)[
               "previousWorktreesDirectories"
             ] == ["/a"]
    end

    test "going back to an earlier location takes it off the list" do
      old = %{"worktreesDirectory" => "/b", "previousWorktreesDirectories" => ["/a"]}

      assert WorktreeLocation.remember(%{"worktreesDirectory" => "/a"}, old)[
               "previousWorktreesDirectories"
             ] == ["/b"]
    end

    test "a document that never set a location is left alone" do
      assert WorktreeLocation.remember(%{"x" => 1}, %{}) == %{"x" => 1}
    end
  end
end
