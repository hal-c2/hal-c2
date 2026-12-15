defmodule HalC2.SubprocessForceStopPropTest do
  @moduledoc """
  `HalC2.Subprocess.kill_thread/2`, the user's Force stop, against its promise: whichever
  mix of owned and durable programs two threads run, and whichever of them the kernel
  has stopped (so they read no stdin and handle no SIGTERM), the stopped thread's
  programs are all gone and the other thread's all still run.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Subprocess
  alias HalC2.Subprocess.Orphans

  @moduletag timeout: :infinity
  @moduletag capture_log: true
  @sleep ["sh", "-c", "while read l; do :; done"]

  setup do
    unless Process.whereis(HalC2.Subprocess.Threads) do
      start_supervised!({Registry, keys: :duplicate, name: HalC2.Subprocess.Threads})
    end

    on_exit(fn -> Application.put_env(:hal_c2, :durable_programs, false) end)
    :ok
  end

  property "Force stop kills every program of its thread and none of another's",
    numtests: HalC2.Prop.numtests(10) do
    program = {oneof(["t1", "t2"]), oneof([:owned, :durable]), boolean()}

    forall programs <- non_empty(list(program)) do
      HalC2.Prop.scratch_home("force-stop")
      started = Enum.map(programs, &start/1)
      for {_, _, true, pid, _} <- started, do: signal("-STOP", pid)

      Subprocess.kill_thread("t1")
      gone = for {"t1", _, _, pid, _} <- started, not Orphans.gone?(pid), do: pid
      killed = for {"t2", _, _, pid, _} <- started, Orphans.gone?(pid), do: pid

      for {_, _, _, pid, _} <- started, do: signal("-CONT", pid)
      Subprocess.kill_thread("t2")
      for {_, _, _, _, owner} <- started, do: Process.exit(owner, :kill)
      HalC2.Prop.restore_env()

      (gone == [] and killed == [])
      |> when_fail(
        IO.puts(
          "t1 programs left running: #{inspect(gone)}, t2 programs killed: #{inspect(killed)}"
        )
      )
    end
  end

  # An owner process starts the program, as a thread's runtime does, and holds it.
  defp start({thread, kind, stopped}) do
    Application.put_env(:hal_c2, :durable_programs, kind == :durable)
    test = self()

    owner =
      spawn(fn ->
        {:ok, sub} = Subprocess.start(@sleep, durable: thread)
        send(test, {:started, self(), Subprocess.os_pid(sub)})
        Process.sleep(:infinity)
      end)

    receive do
      {:started, ^owner, pid} -> {thread, kind, stopped, pid, owner}
    end
  end

  defp signal(sig, pid), do: System.cmd("kill", [sig, "#{pid}"], stderr_to_stdout: true)
end
