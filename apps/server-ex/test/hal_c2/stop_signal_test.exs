defmodule HalC2.Test.StopSignalTest do
  # A finished run must exit even when sockets of its own hold output nobody reads
  # (hal-c2#2675): its halt used to wait on them forever.
  use ExUnit.Case, async: true

  test "a run exits when two of its sockets hold output the other never reads" do
    script = """
    HalC2.Test.StopSignal.fail_run(200)
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, server} = :gen_tcp.accept(listen)
    chunk = :binary.copy("x", 65_536)
    # Queue output until the port is busy: the peer's buffers are full and it never reads.
    fill = fn fill, socket ->
      if :erlang.port_command(socket, chunk, [:nosuspend]), do: fill.(fill, socket)
    end
    fill.(fill, client)
    fill.(fill, server)
    IO.puts("STUCK")
    """

    assert {out, 255} = run(script)
    assert out =~ "STUCK"
  end

  test "a run keeps the status its exit hooks settled on" do
    script = """
    HalC2.Test.StopSignal.fail_run(200)
    System.at_exit(fn _ -> exit({:shutdown, 3}) end)
    """

    assert {_, 3} = run(script)
  end

  test "a run halts after the exit hooks registered before it" do
    # As `mix test --listen-on-stdin` registers its restart before test_helper.exs runs.
    script = """
    System.at_exit(fn _ -> IO.puts("EARLIER HOOK") end)
    HalC2.Test.StopSignal.fail_run(200)
    """

    assert {out, 0} = run(script)
    assert out =~ "EARLIER HOOK"
  end

  test "a run's last log messages reach its output" do
    script = """
    HalC2.Test.StopSignal.fail_run(200)
    require Logger
    Logger.error("LAST WORDS")
    """

    assert {out, 0} = run(script)
    assert out =~ "LAST WORDS"
  end

  # Runs `script` in a VM of its own; one that does not end is killed by the pid it started with.
  defp run(script) do
    paths = Enum.flat_map(:code.get_path(), &["-pa", to_string(&1)])

    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: paths ++ ["-e", script]
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    collect(port, os_pid, "")
  end

  defp collect(port, os_pid, out) do
    receive do
      {^port, {:data, data}} -> collect(port, os_pid, out <> data)
      {^port, {:exit_status, status}} -> {out, status}
    after
      30_000 ->
        System.cmd("kill", ["-KILL", to_string(os_pid)])
        flunk("the run did not halt:\n" <> out)
    end
  end
end
