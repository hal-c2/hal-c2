defmodule HalC2.Test.GoneAtSendTest do
  use ExUnit.Case, async: true

  alias HalC2.Test.GoneAtSend

  # Less than the helper waits for a program to end: a failed signal is told at once.
  @soon_ms 20_000

  # Stands for a runtime, or the connection to a program that runs on.
  defmodule Healthy do
    use GenServer

    def init(nil), do: {:ok, nil}
    def handle_call(_call, _from, nil), do: {:reply, :answered, nil}
    def handle_info(_message, nil), do: {:noreply, nil}
  end

  # hal-c2#4156: the message went on to a healthy program, and the test passed.
  describe "a program that cannot be ended fails the test" do
    setup do
      # What ends a test that does not trap exits is a message here.
      Process.flag(:trap_exit, true)
      os_pid = gone()

      %{
        os_pid: os_pid,
        # Signal 0 reaches nobody, even if the pid is another program's by now.
        finish: GoneAtSend.finish(os_pid, "0"),
        conn: start_supervised!(%{id: :conn, start: {GenServer, :start_link, [Healthy, nil]}}),
        runtime:
          start_supervised!(%{id: :runtime, start: {GenServer, :start_link, [Healthy, nil]}})
      }
    end

    test "as its connection writes the call", %{conn: conn} = context do
      GoneAtSend.at_write(conn, "turn/start", context.finish)
      assert GenServer.call(conn, {:call, "turn/start", %{}}, @soon_ms) == :answered
      assert_failed(context.os_pid)
    end

    test "as the runtime takes up the turn", %{conn: conn, runtime: runtime} = context do
      GoneAtSend.before_call(runtime, conn, context.finish)
      assert GenServer.call(runtime, {:take_turn, %{}}, @soon_ms) == :answered
      assert_failed(context.os_pid)
    end

    test "once the call before is answered", %{conn: conn, runtime: runtime} = context do
      GoneAtSend.after_answer(runtime, conn, "config/read", context.finish)
      GenServer.call(conn, {:call, "config/read", %{}})
      send(conn, {:subprocess_lines, self(), [~s({"id":1,"result":{}})]})
      assert_failed(context.os_pid)

      # Neither is held any longer.
      assert GenServer.call(conn, :next, @soon_ms) == :answered
      assert GenServer.call(runtime, :next, @soon_ms) == :answered
    end

    test "when the test ends it itself", %{os_pid: os_pid, finish: finish} do
      assert_raise RuntimeError, ~r/^#{os_pid} was not signalled: /, finish
    end
  end

  defp assert_failed(os_pid) do
    assert_receive {:EXIT, _, {%RuntimeError{message: message}, _}}, @soon_ms
    assert message =~ "the program was not ended at the send"
    assert message =~ "#{os_pid} was not signalled"
  end

  # The pid of a program that has exited and been reaped.
  defp gone do
    port = Port.open({:spawn_executable, "/bin/sh"}, [:exit_status, args: ["-c", "read line"]])
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    Port.command(port, "\n")
    assert_receive {^port, {:exit_status, _}}, @soon_ms
    os_pid
  end
end
