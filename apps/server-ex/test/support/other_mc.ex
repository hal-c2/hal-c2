defmodule HalC2.Test.OtherMc do
  @moduledoc """
  Another MC working in a test's repository or home, for what an MC does about the others on
  its machine: a VM of its own, so killing it ends it as a crash or `kill -9` ends an MC.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]
  import HalC2.Test.Shell, only: [sh: 1]

  @doc """
  Starts one and holds it in the `git add` of a capture of `dir`, its private index in the
  repository. Its files go under `tmp`. Answers its OS process id and the monitor whose
  `:DOWN` says it is gone; it stops when the test ends.
  """
  def capturing(dir, tmp) do
    hold = Path.join(tmp, "other-mc-#{System.unique_integer([:positive])}")
    File.mkdir_p!(hold)
    notify = Path.join(hold, "notify")
    gate = Path.join(hold, "gate")
    for fifo <- [notify, gate], do: {_, 0} = System.cmd("mkfifo", [fifo])
    script = Path.join(hold, "git")

    File.write!(script, """
    #!/bin/sh
    case "$GIT_INDEX_FILE" in *hal-c2-checkpoint-index-*)
      case " $* " in *" add "*) echo held > #{sh(notify)}; read _ < #{sh(gate)}; exit 1;; esac;;
    esac
    exec #{sh(System.find_executable("git"))} "$@"
    """)

    File.chmod!(script, 0o755)

    peer = vm()

    on_exit(fn ->
      # Lets the held git and the `cat` below go, then the VM if it still runs.
      for fifo <- [gate, notify], do: System.cmd("sh", ["-c", ~s(: 3<>"$1"), "sh", fifo])
      if Process.alive?(peer), do: :peer.stop(peer)
    end)

    stopped = Process.monitor(peer)
    os_pid = :peer.call(peer, System, :pid, [])
    {:ok, _} = :peer.call(peer, :application, :ensure_all_started, [:exile])
    :ok = :peer.call(peer, Application, :put_env, [:hal_c2, :git_command, script])

    # `cat` hears the held git as soon as it speaks: a receipt, not a poll.
    cat = System.find_executable("cat")
    port = Port.open({:spawn_executable, cat}, [:binary, :exit_status, args: [notify]])
    :peer.cast(peer, HalC2.Checkpoint, :capture, [dir, "refs/hal-c2/test/other-mc"])
    assert_receive {^port, {:data, "held\n"}}, 30_000
    {os_pid, stopped}
  end

  @doc """
  Starts one on the same home as this MC, with this one's `PATH`, for `:peer.call/4`. It
  stops when the test ends.
  """
  def sharing(home) do
    peer = vm()
    on_exit(fn -> if Process.alive?(peer), do: :peer.stop(peer) end)
    {:ok, _} = :peer.call(peer, :application, :ensure_all_started, [:exile])
    {:ok, _} = :peer.call(peer, :application, :ensure_all_started, [:exqlite])
    :ok = :peer.call(peer, Application, :put_env, [:hal_c2, :home, home])
    peer
  end

  @doc "What `kill/1` takes for the MC `sharing/1` answered."
  def monitored(peer), do: {:peer.call(peer, System, :pid, []), Process.monitor(peer)}

  defp vm do
    {:ok, peer, _node} =
      :peer.start(%{
        connection: :standard_io,
        args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      })

    peer
  end

  @doc "Kills the MC `capturing/2` answered outright, and returns once it is gone."
  def kill({os_pid, stopped}) do
    {_, 0} = System.cmd("kill", ["-KILL", os_pid])
    assert_receive {:DOWN, ^stopped, :process, _, _}, 15_000
    :ok
  end
end
