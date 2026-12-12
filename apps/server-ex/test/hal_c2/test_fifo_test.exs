defmodule HalC2.Test.FifoTest do
  # The test helper that reads fifos must not leave a `cat` behind (hal-c2/hal-c2#2220).
  use ExUnit.Case, async: true

  alias HalC2.Test.Fifo

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    fifo = Path.join(dir, "pipe")
    {_, 0} = System.cmd("mkfifo", [fifo])
    %{fifo: fifo}
  end

  test "returns what a writer wrote", %{fifo: fifo} do
    # Raw: a fifo's open waits for a reader, and outside the file server it holds
    # nothing the reader needs.
    writer = Task.async(fn -> File.write!(fifo, "started\n", [:raw]) end)
    assert Fifo.read!(fifo) == "started\n"
    Task.await(writer)
  end

  test "fails when nothing writes, and leaves no reader on the fifo", %{fifo: fifo} do
    assert_raise ExUnit.AssertionError, ~r/nothing wrote/, fn -> Fifo.read!(fifo, 200) end
    # Opening for writing without blocking fails with ENXIO while no reader has it open.
    open =
      "import os, sys\ntry: os.open(sys.argv[1], os.O_WRONLY | os.O_NONBLOCK)\n" <>
        "except OSError as e: print(e.errno)"

    assert {"6\n", 0} = System.cmd("python3", ["-c", open, fifo])
  end
end
