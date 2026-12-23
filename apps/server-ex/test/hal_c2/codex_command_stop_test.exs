defmodule HalC2.CodexCommandStopTest do
  # Which signals from the user's process list Codex's runtimes hear of as the stop of a
  # command Codex runs (`HalC2.Diagnostics.signal/1`).
  use ExUnit.Case, async: false

  alias HalC2.Diagnostics

  # As Codex starts a command: the leader of a process group, its item id in its
  # environment. The command starts a job in its own group and one in a group of its own.
  # Prints the pids of the app-server, the command and the two jobs.
  @app_server """
  import os, subprocess, sys
  job = "import sys; sys.stdin.read()"
  command = '''
  import os, subprocess, sys
  same = subprocess.Popen([sys.executable, "-c", sys.argv[1]])
  own = subprocess.Popen([sys.executable, "-c", sys.argv[1]], preexec_fn=os.setpgrp)
  print(os.getppid(), os.getpid(), same.pid, own.pid, flush=True)
  sys.stdin.read()
  '''
  env = {**os.environ, "CODEX_TOOL_CALL_ID": "call-1"}
  subprocess.run([sys.executable, "-c", command, job], env=env, preexec_fn=os.setpgrp)
  """

  setup do
    start_supervised!({Registry, keys: :unique, name: HalC2.Codex.Registry})
    {:ok, _} = Registry.register(HalC2.Codex.Registry, "thread", nil)
    python = System.find_executable("python3")
    port = Port.open({:spawn_executable, python}, [:binary, args: ["-c", @app_server]])
    assert_receive {^port, {:data, pids}}, 10_000
    [app_server, command, same, own] = pids |> String.split() |> Enum.map(&String.to_integer/1)
    %{app_server: app_server, command: command, same: same, own: own}
  end

  test "stopping a command, or a job in its process group, is told as the command's stop",
       %{command: command, same: same} do
    for pid <- [same, command] do
      assert signal(pid)
      assert_received {:command_stop, "call-1", :sent}
      refute_received {:command_stop, _, _}
    end
  end

  test "stopping a job in a group of its own, or Codex itself, is no stop of the command",
       %{app_server: app_server, own: own} do
    for pid <- [own, app_server] do
      assert signal(pid)
      refute_received {:command_stop, _, _}
    end
  end

  defp signal(pid) do
    {:ok, %{"processes" => processes}} = Diagnostics.processes()
    %{"startTimeMs" => started} = Enum.find(processes, &(&1["pid"] == pid))

    {:ok, %{"signaled" => signaled}} =
      Diagnostics.signal(%{"pid" => pid, "startTimeMs" => started, "signal" => "SIGKILL"})

    signaled
  end
end
