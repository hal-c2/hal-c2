defmodule HalC2.Test.GoneAtSendTest do
  use ExUnit.Case, async: true

  alias HalC2.Test.GoneAtSend

  # Less than the helper waits for a program to end: a failed signal is told at once.
  @soon_ms 20_000

  # Stands for a runtime, or the connection to a program that runs on.
  defmodule Healthy do
    use GenServer

    def init(state), do: {:ok, state}
    def handle_call(_call, _from, state), do: {:reply, :answered, state}
    def handle_cast(_message, state), do: {:noreply, state}
    def handle_info(_message, state), do: {:noreply, state}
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

    test "when its helper cannot be let go on" do
      {proc, cat} = helper()
      {:ok, conn} = GenServer.start_link(Healthy, %{sub: %{proc: proc}})
      GoneAtSend.held_until_written(conn, "cancel")

      # The shell speaks once it has reaped `cat`: until then the pid still takes a signal.
      GoneAtSend.finish(cat).()
      assert {:ok, "reaped\n"} = Exile.Process.read(proc)

      GenServer.cast(conn, {:notify, "cancel", %{}})
      assert_failed(cat, "the helper was not let go on")
      assert GenServer.call(conn, :next, @soon_ms) == :answered
    end

    test "when the test ends it itself", %{os_pid: os_pid, finish: finish} do
      assert_raise RuntimeError, ~r/^#{os_pid} was not signalled: /, finish
    end
  end

  defp assert_failed(os_pid, failed \\ "the program was not ended at the send") do
    assert_receive {:EXIT, _, {%RuntimeError{message: message}, _}}, @soon_ms
    assert message =~ failed
    assert message =~ "#{os_pid} was not signalled"
  end

  # Stands for a durable program's helper, with the `cat` its input goes through.
  defp helper do
    script = ~s(sh -c 'echo $$; exec cat'; echo reaped; read line)
    {:ok, proc} = Exile.Process.start_link(["/bin/sh", "-c", script])
    {:ok, pid} = Exile.Process.read(proc)

    # What comes back came through `cat`, so the inner shell has become it.
    :ok = Exile.Process.write(proc, "up\n")
    {:ok, "up\n"} = Exile.Process.read(proc)
    {proc, pid |> String.trim() |> String.to_integer()}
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
