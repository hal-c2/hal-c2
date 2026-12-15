defmodule HalC2.Test.MemoryWatchTest do
  use ExUnit.Case, async: true

  alias HalC2.Test.MemoryWatch

  test "the report names the process whose mailbox grows" do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    for n <- 1..5_000, do: send(pid, {:piled, n})

    report = MemoryWatch.report(:erlang.memory(:total))

    [_, mailboxes] = String.split(report, "Longest mailboxes:")
    assert mailboxes =~ "#{inspect(pid)} memory="
    assert mailboxes =~ "queue=5000"
  end

  test "a run reports once it reaches its mark, then waits for the next mark past where it is" do
    assert MemoryWatch.passed({2048, 1024}, 2047) == nil
    assert MemoryWatch.passed({2048, 1024}, 2048) == 3072
    assert MemoryWatch.passed({2048, 1024}, 5000) == 5120
    assert MemoryWatch.passed({5120, 1024}, 5000) == nil
  end
end
