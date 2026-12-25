defmodule HalC2.SourceControl.RecentToolsTest do
  # Moves the scan's clock through app env.
  use ExUnit.Case, async: false

  alias HalC2.SourceControl.RecentTools

  @working %{"status" => "available", "auth" => %{"status" => "authenticated"}}

  setup do
    clock = :atomics.new(1, signed: true)
    Application.put_env(:hal_c2, :source_control_clock, fn -> :atomics.get(clock, 1) end)
    on_exit(fn -> Application.delete_env(:hal_c2, :source_control_clock) end)
    %{clock: clock}
  end

  test "a working tool is asked once in five seconds", %{clock: clock} do
    HalC2.Test.Mc.ensure(RecentTools)

    assert ask("gh", @working) == @working
    :atomics.put(clock, 1, 4_999)
    assert ask("gh", %{"status" => "missing"}) == @working
    assert_received {:asked, "gh"}
    refute_received {:asked, "gh"}

    :atomics.put(clock, 1, 5_000)
    assert ask("gh", %{"status" => "missing"}) == %{"status" => "missing"}
  end

  test "one that is missing, signed out or did not say is asked every time" do
    HalC2.Test.Mc.ensure(RecentTools)

    for tool <- [
          %{"status" => "missing"},
          %{"status" => "missing", "auth" => %{"status" => "unknown"}},
          %{"status" => "available", "auth" => %{"status" => "unauthenticated"}},
          %{"status" => "available", "auth" => %{"status" => "unknown"}}
        ] do
      assert ask("glab", tool) == tool
      assert ask("glab", @working) == @working
      :ets.delete(RecentTools, "glab")
    end

    # A version control system has no sign-in.
    assert ask("jj", %{"status" => "available"}) == %{"status" => "available"}
    assert ask("jj", @working) == %{"status" => "available"}
  end

  test "without the process every tool is asked every time" do
    assert :ets.whereis(RecentTools) == :undefined
    assert ask("gh", @working) == @working
    assert ask("gh", %{"status" => "missing"}) == %{"status" => "missing"}
  end

  defp ask(key, answer) do
    test = self()

    RecentTools.fetch(key, fn ->
      send(test, {:asked, key})
      answer
    end)
  end
end
