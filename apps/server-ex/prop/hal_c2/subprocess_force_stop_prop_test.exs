defmodule HalC2.SubprocessForceStopPropTest do
  @moduledoc """
  `HalC2.Subprocess.kill_thread/2`, the user's Force stop, against its promise: whichever
  mix of owned and durable programs two threads run, and whichever of them the kernel
  has stopped (so they read no stdin and handle no SIGTERM), the stopped thread's
  programs are all gone and the other thread's all still run. A thread's programs
  include those a provider plugin's runtime for it started without naming the thread
  (`:plugin`), found from the runtime (`HalC2.Subprocess.programs_under/1`), as
  Force stop finds them.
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
    {:ok, sessions: start_supervised!(HalC2.Plugins.Run.Sessions)}
  end

  property "Force stop kills every program of its thread and none of another's",
           [numtests: HalC2.Prop.numtests(10)],
           %{sessions: sessions} do
    program = {oneof(["t1", "t2"]), oneof([:owned, :durable, :plugin]), boolean()}

    forall programs <- non_empty(list(program)) do
      HalC2.Prop.scratch_home("force-stop")
      runtimes = %{"t1" => runtime(sessions), "t2" => runtime(sessions)}
      started = Enum.map(programs, &start(&1, runtimes))
      for {_, _, true, pid, _} <- started, do: signal("-STOP", pid)

      Subprocess.kill_thread(
        "t1",
        Subprocess.programs("t1") ++ Subprocess.programs_under(runtimes["t1"])
      )

      gone = for {"t1", _, _, pid, _} <- started, not Orphans.gone?(pid), do: pid
      killed = for {"t2", _, _, pid, _} <- started, Orphans.gone?(pid), do: pid

      for {_, _, _, pid, _} <- started, do: signal("-CONT", pid)
      Subprocess.kill_thread("t2")
      for {_, _, _, _, owner} <- started, do: Process.exit(owner, :kill)
      for {_, runtime} <- runtimes, do: Process.exit(runtime, :kill)
      HalC2.Prop.restore_env()

      (gone == [] and killed == [])
      |> when_fail(
        IO.puts(
          "t1 programs left running: #{inspect(gone)}, t2 programs killed: #{inspect(killed)}"
        )
      )
    end
  end

  # An owner process starts the program, as a thread's runtime does, and holds it. A
  # plugin's program names no thread, and its owner is a process the thread's plugin
  # runtime started.
  defp start({thread, kind, stopped}, runtimes) do
    Application.put_env(:hal_c2, :durable_programs, kind == :durable)
    test = self()
    opts = if kind == :plugin, do: [], else: [durable: thread]

    run = fn ->
      {:ok, sub} = Subprocess.start(@sleep, opts)
      send(test, {:started, self(), Subprocess.os_pid(sub)})
      Process.sleep(:infinity)
    end

    owner =
      if kind == :plugin do
        send(runtimes[thread], {:start, run, test})

        receive do
          {:owner, pid} -> pid
        after
          5_000 -> raise "the runtime started no owner"
        end
      else
        spawn(run)
      end

    receive do
      {:started, ^owner, pid} -> {thread, kind, stopped, pid, owner}
    after
      5_000 -> raise "no program started"
    end
  end

  # A plugin runtime under its plugin's sessions supervisor: each owner it starts has
  # it among its `$ancestors`.
  defp runtime(sessions) do
    {:ok, pid} =
      DynamicSupervisor.start_child(sessions, %{
        id: :runtime,
        start: {Task, :start_link, [&runtime_loop/0]},
        restart: :temporary
      })

    pid
  end

  defp runtime_loop do
    receive do
      {:start, run, test} ->
        {:ok, owner} = Task.start(run)
        send(test, {:owner, owner})
        runtime_loop()
    after
      :infinity -> :ok
    end
  end

  defp signal(sig, pid), do: System.cmd("kill", [sig, "#{pid}"], stderr_to_stdout: true)
end
