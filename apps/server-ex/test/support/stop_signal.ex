defmodule HalC2.Test.StopSignal do
  @moduledoc """
  How a test run ends.

  A run stopped by SIGTERM ends 143, not 0. The BEAM takes SIGTERM as a clean
  shutdown, so a run stopped part way (a `timeout`, or a memory-capped scope systemd
  stops once the kernel killed a process in it, as it did a Maude) left no summary
  and read as passed.

  A run's halt is bounded. `halt` waits for every port to flush its output, and by
  default waits forever: two sockets of the run, each holding output the other no
  longer reads (a stalled preview forward and its dev server, hal-c2#2621), kept a
  finished run from exiting until CI's job timeout killed it with its log
  (hal-c2#2675). Once the halt has begun the VM no longer takes SIGTERM, so a
  `timeout` around the run cannot end it either. Past the flush bound the run ends
  255.
  """

  @flush_timeout 10_000

  @doc "Called first in each test_helper.exs."
  def fail_run(flush_timeout \\ @flush_timeout) do
    {:ok, _} =
      System.trap_signal(:sigterm, fn ->
        IO.puts(:stderr, "\nStopped by SIGTERM before the run finished.")
        :erlang.halt(143, flush_timeout: flush_timeout)
      end)

    # Deferred to a later round of exit hooks, so it halts after every hook registered
    # before it too (`mix test --listen-on-stdin` registers its restart before this
    # runs), with the status they settled on. The CLI flushes Logger only after its
    # hooks, so this flushes it first.
    System.at_exit(fn _ ->
      System.at_exit(fn status ->
        flush_logger(flush_timeout)
        :erlang.halt(status, flush_timeout: flush_timeout)
      end)
    end)
  end

  # Unlinked, so a flush that crashes cannot take the hook down before its halt.
  defp flush_logger(timeout) do
    {pid, ref} = spawn_monitor(&Logger.flush/0)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      timeout ->
        Process.exit(pid, :kill)
        :ok
    end
  end
end
