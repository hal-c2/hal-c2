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

  # Bounded: a shim that fetched a Node.js would otherwise hold the test for minutes.
  defp exec_path(node, cwd) do
    task =
      Task.async(fn ->
        System.cmd(node, ["-p", "process.execPath"], cd: cwd, stderr_to_stdout: true)
      end)

    case Task.yield(task, 20_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, {out, 0}} -> String.trim(out)
      {:ok, {out, status}} -> flunk("node exited #{status}: #{out}")
      nil -> flunk("node did not answer within 20 s")
    end
  end
end
