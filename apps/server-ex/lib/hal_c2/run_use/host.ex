defmodule HalC2.RunUse.Host do
  @moduledoc """
  What agent programs and all they started use now, read from the machine (`read/2`), and
  what that says they used since the read before (`readings/2`).

  A program in a systemd scope is read from its scope's cgroup: a few small files, whatever
  it runs. Any other (macOS, a container, no user manager) is the sum of its process tree and
  its process group, from one `ps` for all of them together. There a process that left both
  is missed, memory shared between processes counts once for each, and there is no limit
  on processes to compare with, so that is never heavy.

  A scope's memory leaves out the file cache the kernel drops when it needs room
  (`inactive_file`): a build that read many files is not using them.
  """

  require Logger

  alias HalC2.Subprocess.Orphans

  @type key :: {pos_integer, String.t() | nil}
  @type program :: %{
          pid: pos_integer,
          group: pos_integer | nil,
          scope: String.t() | nil,
          thread: String.t()
        }
  @type t :: %{at: integer, cores: pos_integer, memory: pos_integer | nil, programs: map}

  @doc "What tells `program` from the others, and from one started after it."
  @spec key(program) :: key
  def key(%{pid: pid, scope: scope}), do: {pid, scope}

  @doc """
  What each of `programs` that still runs has used, by `key/1`; one that cannot be read now
  is `:unknown`. `before` is the last read, whose memory total stands.
  """
  @spec read([program], t | nil) :: t
  def read(programs, before \\ nil) do
    {scoped, others} =
      Enum.split_with(Enum.map(programs, &{&1, cgroup(&1)}), fn {_, dir} -> dir != nil end)

    scoped =
      for {program, dir} <- scoped,
          not Orphans.gone?(program.pid),
          do: {key(program), scope_use(dir)}

    %{
      at: seam(:at, fn -> System.monotonic_time(:millisecond) end).(),
      cores: seam(:cores, &cores/0).(),
      memory: (before && before.memory) || total_memory(),
      programs: Map.new(scoped ++ tree_use(Enum.map(others, &elem(&1, 0))))
    }
  end

  @doc """
  What each program in `now` used, as `HalC2.RunUse.Level` takes it. CPU is what was spent
  since `before`, so a program new since then has none yet.
  """
  @spec readings(t, t | nil) :: %{key => HalC2.RunUse.Level.reading()}
  def readings(now, before) do
    for {key, used} <- now.programs, into: %{} do
      {key, if(used == :unknown, do: %{}, else: reading(used, now, before, key))}
    end
  end

  defp reading(used, now, before, key) do
    cpu =
      with %{at: at, programs: %{^key => %{cpu: earlier}}} <- before,
           true <- now.at > at,
           spent when is_number(spent) <- spent(used.cpu, earlier),
           do: {Float.round(min(spent / (now.at - at), now.cores * 1.0), 1), now.cores},
           else: (_ -> nil)

    [
      {"cpu", cpu},
      {"memory", used.memory && now.memory && {used.memory, now.memory}},
      {"processes", used.processes}
    ]
    |> Enum.filter(&elem(&1, 1))
    |> Map.new()
  end

  # CPU milliseconds between two reads of one program. Of its processes, one that was not
  # there before spent all it has since; one with less than before took another's pid.
  defp spent({:scope, now}, {:scope, before}), do: max(now - before, 0)

  defp spent({:tree, now}, {:tree, before}) do
    Enum.sum_by(now, fn {pid, ms} ->
      case before do
        %{^pid => earlier} when earlier <= ms -> ms - earlier
        _ -> ms
      end
    end)
  end

  defp spent(_now, _before), do: nil

  # --- scopes ------------------------------------------------------------------------

  # The cgroup folder of the program's scope, nil for one in none. A program may have moved
  # to a cgroup of its own below it (the scope is delegated), so the path ends at the scope.
  # Reviewed: `pid` is an integer, and the path under it is the kernel's.
  # sobelow_skip ["Traversal.FileModule"]
  defp cgroup(%{pid: pid, scope: scope}) when is_binary(scope) do
    with {:ok, text} <- File.read(Path.join([seam(:proc, "/proc"), "#{pid}", "cgroup"])),
         [_, path] <- Regex.run(~r/^0::(.*)$/m, text),
         {above, [^scope | _]} <- path |> Path.split() |> Enum.split_while(&(&1 != scope)) do
      Path.join([seam(:cgroup, "/sys/fs/cgroup") | Enum.drop(above, 1)] ++ [scope])
    else
      _ -> nil
    end
  end

  defp cgroup(_program), do: nil

  defp scope_use(dir) do
    memory = number(dir, "memory.current")
    limit = number(Path.dirname(dir), "pids.max")

    case field(dir, "cpu.stat", "usage_usec") do
      nil ->
        :unknown

      usec ->
        %{
          cpu: {:scope, usec / 1000},
          memory: memory && max(memory - (field(dir, "memory.stat", "inactive_file") || 0), 0),
          processes:
            with(n when is_integer(n) <- number(dir, "pids.current"), do: limit && {n, limit})
        }
    end
  end

  defp field(dir, file, name) do
    with text when is_binary(text) <- contents(dir, file),
         [_, value] <- Regex.run(~r/^#{name} (\d+)$/m, text),
         do: String.to_integer(value),
         else: (_ -> nil)
  end

  # Nil for `max`, no limit, too.
  defp number(dir, file) do
    with text when is_binary(text) <- contents(dir, file),
         {number, _} <- Integer.parse(text),
         do: number,
         else: (_ -> nil)
  end

  # Reviewed: a cgroup folder `cgroup/1` read from the kernel, and a constant name.
  # sobelow_skip ["Traversal.FileModule"]
  defp contents(dir, file) do
    case File.read(Path.join(dir, file)) do
      {:ok, text} -> text
      {:error, _} -> nil
    end
  end

  # --- process trees -----------------------------------------------------------------

  defp tree_use([]), do: []

  defp tree_use(programs) do
    case command("ps", ["-A", "-o", "pid=,ppid=,pgid=,state=,rss=,time="]) do
      {:ok, out} ->
        rows = table(out)
        children = Enum.group_by(rows, fn {_, row} -> row.parent end, &elem(&1, 0))
        groups = Enum.group_by(rows, fn {_, row} -> row.group end, &elem(&1, 0))

        for %{pid: pid} = program <- programs, own = rows[pid] do
          group = program.group || if(own.group == pid, do: pid)
          held = walk([pid | Map.get(groups, group, [])], children, MapSet.new())
          used = Map.take(rows, MapSet.to_list(held))

          {key(program),
           %{
             cpu: {:tree, Map.new(used, fn {pid, row} -> {pid, row.cpu} end)},
             memory: Enum.sum_by(used, fn {_, row} -> row.memory end),
             processes: nil
           }}
        end

      :error ->
        for program <- programs, do: {key(program), :unknown}
    end
  end

  defp table(out) do
    for line <- String.split(out, "\n", trim: true),
        [pid, parent, group, state, rss, time] <- [String.split(line)],
        String.first(state) not in ["Z", "X"],
        into: %{} do
      {String.to_integer(pid),
       %{
         parent: String.to_integer(parent),
         group: String.to_integer(group),
         memory: String.to_integer(rss) * 1024,
         cpu: HalC2.Diagnostics.cpu_time_ms(time)
       }}
    end
  end

  defp walk([], _children, seen), do: seen

  defp walk([pid | rest], children, seen) do
    if MapSet.member?(seen, pid),
      do: walk(rest, children, seen),
      else: walk(Map.get(children, pid, []) ++ rest, children, MapSet.put(seen, pid))
  end

  # --- the machine -------------------------------------------------------------------

  defp cores do
    case :erlang.system_info(:logical_processors) do
      count when is_integer(count) -> count
      _ -> System.schedulers_online()
    end
  end

  # Reviewed: a constant path; `:proc` is a test's.
  # sobelow_skip ["Traversal.FileModule"]
  defp total_memory do
    with {:error, _} <- File.read(Path.join(seam(:proc, "/proc"), "meminfo")),
         {:ok, bytes} <- command("sysctl", ["-n", "hw.memsize"]),
         {bytes, _} <- Integer.parse(bytes) do
      bytes
    else
      {:ok, text} ->
        with [_, kib] <- Regex.run(~r/^MemTotal:\s+(\d+) kB/m, text),
             do: String.to_integer(kib) * 1024

      _ ->
        nil
    end
  end

  defp command(name, args), do: seam(:command, &run/2).(name, args)

  defp run(name, args) do
    case HalC2.Command.run(name, args, timeout: 10_000, env: [{"LC_ALL", "C"}]) do
      {:ok, %{stdout: out}} ->
        {:ok, out}

      {:error, {_reason, message}} ->
        Logger.warning("could not read what the agents use: #{message}")
        :error
    end
  end

  # What a test puts in place of a part of the machine: the folders `:proc` and `:cgroup`,
  # and the functions `:command`, `:cores` and `:at`.
  defp seam(part, real), do: Keyword.get(Application.get_env(:hal_c2, :run_use, []), part, real)
end
