defmodule HalC2.Test.AgentUse do
  @moduledoc """
  Stands in for what `HalC2.RunUse.Host` reads of the machine, so a test says what agents
  use instead of using it: a machine of 8 cores and 32 GiB, whose agents together may have
  1000 processes.

  A program with a scope is given as its cgroup's files, any other as rows of `ps` in which
  a child does all the work, in a group of its own. `on: :macos` has no `/proc` and answers
  `sysctl`. Nothing here is a real process, so `pid` may be any number the machine has not.
  """

  @cores 8
  @gib 1024 * 1024 * 1024
  @memory 32 * @gib
  @processes 1000

  def cores, do: @cores
  def memory, do: @memory
  def processes, do: @processes
  def gib, do: @gib

  @doc """
  What `programs` have used at `at` (milliseconds): each `%{pid, scope, cpu, memory,
  processes}`, `cpu` in milliseconds so far. `dir` holds the files; `opts[:tell]` is a
  process told `{:ran, name}` of each command.
  """
  def put(dir, at, programs, opts \\ []) do
    proc = Path.join(dir, "proc")
    cgroup = Path.join(dir, "cgroup")
    on = Keyword.get(opts, :on, :linux)
    tell = opts[:tell]
    unless on == :macos, do: write(proc, "meminfo", "MemTotal:       #{div(@memory, 1024)} kB\n")

    for %{scope: scope} = program when is_binary(scope) <- programs,
        do: scope(proc, cgroup, program)

    table = Enum.map_join(programs, &rows/1)

    Application.put_env(:hal_c2, :run_use,
      proc: proc,
      cgroup: cgroup,
      cores: fn -> @cores end,
      at: fn -> at end,
      command: fn name, _args ->
        if tell, do: send(tell, {:ran, name})

        case {name, on} do
          {"ps", _} -> {:ok, table}
          {"sysctl", :macos} -> {:ok, "#{@memory}\n"}
          _ -> :error
        end
      end
    )
  end

  def clear, do: Application.delete_env(:hal_c2, :run_use)

  defp scope(proc, cgroup, %{pid: pid, scope: scope} = program) do
    slice = "user.slice/halc2_agents_test.slice"
    # The agent went on to a cgroup of its own below its scope.
    write(Path.join(proc, "#{pid}"), "cgroup", "0::/#{slice}/#{scope}/tools\n")
    write(Path.join(cgroup, slice), "pids.max", "#{@processes}\n")
    dir = Path.join([cgroup, slice, scope])
    write(dir, "cpu.stat", "usage_usec #{program.cpu * 1000}\nuser_usec 1\n")
    # The kernel counts the files it cached too, which it drops when it needs the room.
    write(dir, "memory.current", "#{program.memory + @gib}\n")
    write(dir, "memory.stat", "anon #{program.memory}\ninactive_file #{@gib}\n")
    write(dir, "pids.current", "#{program.processes}\n")
  end

  defp rows(%{pid: pid, cpu: cpu, memory: memory}) do
    seconds = div(cpu, 1000)
    child = pid + 10_000_000
    time = "#{div(seconds, 60)}:#{String.pad_leading("#{rem(seconds, 60)}", 2, "0")}.00"

    """
    #{pid} 1 #{pid} S 0 0:00.00
    #{child} #{pid} #{child} R #{div(memory, 1024)} #{time}
    """
  end

  defp write(dir, name, text) do
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, name), text)
  end
end
