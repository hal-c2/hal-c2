defmodule HalC2.Devices.LeftDaemonTest do
  use ExUnit.Case, async: true

  alias HalC2.Devices.LeftDaemon

  @moduletag :tmp_dir

  test "a daemon that recorded itself in this folder is found by its version", %{tmp_dir: dir} do
    record(dir, daemon(dir))
    assert LeftDaemon.find(dir) == {:running, "0.21.12"}
  end

  test "no record, or one of a process that is gone, names no daemon", %{tmp_dir: dir} do
    assert LeftDaemon.find(dir) == :none

    {pid, port} = process(dir, "node_modules/agent-device/daemon")
    record = of(dir, pid)
    Port.close(port)
    await_gone(pid)
    record(dir, record)
    assert LeftDaemon.find(dir) == :none
  end

  test "a record copied from another home is not this one's daemon", %{tmp_dir: dir} do
    record(dir, %{daemon(dir) | "stateDir" => Path.join(dir, "other")})
    assert {:unsure, "its record is not of this folder"} = LeftDaemon.find(dir)

    record(dir, Map.delete(daemon(dir), "stateDir"))
    assert {:unsure, _} = LeftDaemon.find(dir)
  end

  test "a process that took over the number is not the daemon", %{tmp_dir: dir} do
    record(dir, %{daemon(dir) | "processStartTime" => "Mon Jan  1 00:00:00 2024"})
    assert {:unsure, "process " <> _} = LeftDaemon.find(dir)

    for start <- [nil, "", "Mon"] do
      record(dir, %{daemon(dir) | "processStartTime" => start})
      assert {:unsure, _} = LeftDaemon.find(dir)
    end

    # Another program, whose start time is right.
    {pid, _port} = process(dir, "node_modules/other/daemon")
    record(dir, of(dir, pid))
    assert {:unsure, _} = LeftDaemon.find(dir)
  end

  test "a record that cannot be read leaves whatever runs alone", %{tmp_dir: dir} do
    for text <- ["", "{", "[]", ~s({"pid":"12"}), ~s({"pid":0}), ~s({"pid":1}), ~s({"pid":-1})] do
      File.write!(LeftDaemon.file(dir), text)
      assert {:unsure, "its record cannot be read"} = LeftDaemon.find(dir)
    end
  end

  defp daemon(dir) do
    {pid, _port} = process(dir, "node_modules/agent-device/daemon")
    of(dir, pid)
  end

  # A process that runs until the test ends, which closes its input.
  defp process(dir, name) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\necho up\nread -r line\n")
    File.chmod!(path, 0o755)
    port = Port.open({:spawn_executable, path}, [:binary])
    assert_receive {^port, {:data, "up\n"}}, 5_000
    {:os_pid, pid} = Port.info(port, :os_pid)
    {pid, port}
  end

  defp of(dir, pid) do
    {start, 0} = System.cmd("ps", ["-o", "lstart=", "-p", "#{pid}"])

    %{
      "pid" => pid,
      "processStartTime" => String.trim(start),
      "stateDir" => dir,
      "version" => "0.21.12"
    }
  end

  defp await_gone(pid) do
    if match?({_, 0}, System.cmd("ps", ["-o", "pid=", "-p", "#{pid}"])), do: await_gone(pid)
  end

  defp record(dir, record), do: File.write!(LeftDaemon.file(dir), JSON.encode!(record))
end
