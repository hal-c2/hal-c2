defmodule HalC2.Test.Fifo do
  @moduledoc """
  Reads a fifo in a test without leaving a blocked `cat` behind (hal-c2/hal-c2#2220).

  A bare `System.cmd("cat", [fifo])` blocks in `open()` until a writer comes, and
  outlives the test when none does.
  """

  import ExUnit.Assertions, only: [flunk: 1]

  @doc """
  What a writer wrote to `fifo` before closing it. When no writer has come within
  `timeout` ms, opens the fifo itself so the `cat` sees a writer come and go and exits,
  then fails the test.
  """
  def read!(fifo, timeout \\ 30_000) do
    reader = Task.async(fn -> System.cmd("cat", [fifo], stderr_to_stdout: true) end)

    case Task.yield(reader, timeout) do
      {:ok, {out, 0}} ->
        out

      {:ok, {out, code}} ->
        flunk("cat #{fifo} exited #{code}: #{out}")

      nil ->
        # Opening it read-write never blocks, with or without a reader on the other end.
        {:ok, fd} = :file.open(fifo, [:read, :write, :raw])
        :ok = :file.close(fd)
        Task.yield(reader, 5_000) || Task.shutdown(reader, :brutal_kill)
        flunk("nothing wrote to #{fifo} within #{timeout} ms")
    end
  end
end
