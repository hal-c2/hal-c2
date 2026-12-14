defmodule HalC2.Test.ScenarioHomeTest do
  # hal-c2/hal-c2#1944: under a scenario's `$HOME`, CI's `node` (vite-plus's shim) lost
  # its installed runtimes and pinned version and fetched a Node.js over the network
  # before every fake Cursor launch. A scenario's `node` is the one outside it.
  use ExUnit.Case, async: false

  alias HalC2.Test.Mc.Host

  @moduletag :tmp_dir

  test "node under a scenario's home is the node outside it", %{tmp_dir: dir} do
    node = System.find_executable("node") || flunk("no node on PATH")
    # A folder with no package.json, as an agent's working directory is.
    cwd = Path.join(dir, "cwd")
    File.mkdir_p!(cwd)

    outside = exec_path(node, cwd)
    home = Host.home(%{mc: %{home: Path.join(dir, "mc")}})

    assert System.get_env("HOME") == home
    assert exec_path(node, cwd) == outside
  end

  # hal-c2/hal-c2#2508: a scenario read the machine's real `~/.codex`.
  test "a scenario's Codex and gh homes are its own", %{tmp_dir: dir} do
    context = %{mc: %{home: Path.join(dir, "mc")}}
    Host.provider_homes(context)
    home = Host.path(context, "/home/sam")

    assert System.get_env("CODEX_HOME") == Path.join(home, ".codex")
    assert HalC2.GitHub.config_dir() == Path.join(home, ".config/gh")
  end

  # Bounded: a shim that fetched a Node.js would otherwise hold the test for minutes.
  # On a timeout the `node` this spawned, by the pid it was spawned with, is killed too.
  defp exec_path(node, cwd) do
    port =
      Port.open({:spawn_executable, node}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-p", "process.execPath"],
        cd: cwd
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    deadline = System.monotonic_time(:millisecond) + 20_000

    case collect(port, deadline, "") do
      {:ok, out} ->
        String.trim(out)

      {:exit, status, out} ->
        flunk("node exited #{status}: #{out}")

      :timeout ->
        System.cmd("kill", ["-KILL", Integer.to_string(pid)])
        flunk("node did not answer within 20 s")
    end
  end

  defp collect(port, deadline, out) do
    receive do
      {^port, {:data, data}} -> collect(port, deadline, out <> data)
      {^port, {:exit_status, 0}} -> {:ok, out}
      {^port, {:exit_status, status}} -> {:exit, status, out}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> :timeout
    end
  end
end
