defmodule HalC2.Test.Fifo do
  @moduledoc """
  Reads a fifo in a test without leaving a blocked `cat` behind (hal-c2/hal-c2#2220).

  A bare `System.cmd("cat", [fifo])` blocks in `open()` until a writer comes, and
  outlives the test when none does: closing its port does not reach it there.
  """

  import ExUnit.Assertions, only: [flunk: 1]

  @doc """
  What a writer wrote to `fifo` before closing it. When the `cat` reading it has not
  finished within `timeout` ms, kills it, waits for it to exit, and fails the test.
  """
  def read!(fifo, timeout \\ 30_000) do
    port =
      Port.open({:spawn_executable, System.find_executable("cat")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: [fifo]
      ])

    # nil once the port has closed: `cat` is done, and its exit status is on its way.
    os_pid = with {:os_pid, pid} <- Port.info(port, :os_pid), do: pid

    case collect(port, System.monotonic_time(:millisecond) + timeout, []) do
      {out, 0} ->
        out

      {out, code} ->
        flunk("cat #{fifo} exited #{code}: #{out}")

      :timeout ->
        # The pid is this port's own, and it had not exited: no exit status came.
        if os_pid,
          do: System.cmd("kill", ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true)

        receive do
          {^port, {:exit_status, _}} -> :ok
        after
          5_000 -> flunk("cat #{fifo} (#{os_pid}) did not exit once killed")
        end

        flunk("nothing wrote to #{fifo} within #{timeout} ms")
    end
  end

  defp collect(port, deadline, out) do
    receive do
      {^port, {:data, data}} -> collect(port, deadline, [out | data])
      {^port, {:exit_status, code}} -> {IO.iodata_to_binary(out), code}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> :timeout
    end
  end
end
