defmodule HalC2.Vcs.UntrackedFailuresTest do
  use ExUnit.Case, async: false

  alias HalC2.Vcs.UntrackedFailures

  setup do
    start_supervised!(UntrackedFailures)
    :ok
  end

  test "past 256 checkouts the one soonest to retry is forgotten" do
    # The first checkout failed twice, so it waits longest; the second is the soonest.
    UntrackedFailures.failed("/c/0", ["a/"], [], 0)
    UntrackedFailures.failed("/c/0", ["a/"], [], 0)
    for n <- 1..256, do: UntrackedFailures.failed("/c/#{n}", ["a/"], [], n)

    assert UntrackedFailures.held("/c/0", 257) == {["a/"], []}
    assert UntrackedFailures.held("/c/1", 257) == nil
    assert UntrackedFailures.held("/c/2", 257) == {["a/"], []}
    assert UntrackedFailures.held("/c/256", 257) == {["a/"], []}
  end

  test "a checkout with nothing remembered reads without the server" do
    pid = GenServer.whereis(UntrackedFailures)
    :erlang.trace(pid, true, [:receive])

    assert UntrackedFailures.held("/c/x", 0) == nil
    assert UntrackedFailures.listed("/c/x") == :ok

    # The server's first message since tracing began is this one, so the reads sent none.
    :sys.get_state(pid)
    assert_receive {:trace, ^pid, :receive, first}
    assert {:system, _from, :get_state} = first
  end
end
