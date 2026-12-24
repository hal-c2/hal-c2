defmodule HalC2.LocalServers.Host do
  @moduledoc """
  What `HalC2.LocalServers.Owner` and `HalC2.LocalServers.Stop` ask of this machine about
  its processes, and the one place they signal one. `config :hal_c2, :local_servers_host`
  names a module that stands in for the machine in tests.

  Linux answers from `/proc`, but for the process table, which is one `ps`; macOS, which
  has no `/proc`, answers each question about any number of processes with one `ps`.
  """

  alias HalC2.LocalServers.Owner
  alias HalC2.Subprocess
  alias HalC2.Subprocess.Orphans

  @type evidence :: {:ok, String.t() | nil} | :hidden | :gone

  @doc "The module that answers for the machine."
  def module, do: Application.get_env(:hal_c2, :local_servers_host, __MODULE__)

  @doc "The MC's own process id."
  def own, do: String.to_integer(System.pid())

  @doc "Whether every agent and terminal of this MC runs in a systemd scope of its own."
  def scoped?, do: Subprocess.Scopes.available?()

  @doc """
  The value of `Owner.name/0` each of `pids` was started with, nil without one; `:hidden`
  for a process whose environment cannot be read.
  """
  @spec evidence([pos_integer]) :: %{pos_integer => evidence}
  def evidence([]), do: %{}

  def evidence(pids) do
    if proc?() do
      Map.new(pids, &{&1, proc_evidence(&1)})
    else
      found = parse_ps_env(ps(["-E", "-ww", "-o", "pid=,command=", "-p", Enum.join(pids, ",")]))
      Map.new(pids, &{&1, Map.get(found, &1, :gone)})
    end
  end

  # Reviewed: `pid` is a process id `lsof` or `ps` listed, an integer.
  # sobelow_skip ["Traversal.FileModule"]
  defp proc_evidence(pid) do
    case File.read("/proc/#{pid}/environ") do
      {:ok, environ} -> parse_environ(environ)
      {:error, reason} when reason in [:enoent, :esrch] -> :gone
      {:error, _} -> :hidden
    end
  end

  @doc false
  # `/proc/<pid>/environ`. A program that writes its title over its environment, as many
  # databases do, leaves a part of it at best: without our entry in what is left, nothing
  # can be said.
  @spec parse_environ(binary) :: evidence
  def parse_environ(environ) do
    entries = environ |> String.trim_trailing(<<0>>) |> :binary.split(<<0>>, [:global])
    prefix = Owner.name() <> "="

    case Enum.find(entries, &String.starts_with?(&1, prefix)) do
      nil -> if Enum.all?(entries, &(&1 =~ ~r/^[^=]+=/)), do: {:ok, nil}, else: :hidden
      entry -> {:ok, binary_part(entry, byte_size(prefix), byte_size(entry) - byte_size(prefix))}
    end
  end

  @doc false
  # `ps -E -ww -o pid=,command=` on macOS: the command line, then the environment, spaces
  # between them all. The last entry is the environment's; one in the arguments is before
  # it. The system's own programs show no environment.
  @spec parse_ps_env(String.t()) :: %{pos_integer => evidence}
  def parse_ps_env(out) do
    entry = Regex.compile!("(?:^| )#{Owner.name()}=(\\S*)")

    for line <- String.split(out, "\n", trim: true),
        {pid, command} <- [Integer.parse(String.trim_leading(line))],
        into: %{} do
      seen =
        case Regex.scan(entry, command) do
          [] -> if command =~ ~r/ (PATH|HOME|USER)=/, do: {:ok, nil}, else: :hidden
          found -> {:ok, found |> List.last() |> List.last()}
        end

      {pid, seen}
    end
  end

  @doc "The systemd scope of an agent or a terminal, of any MC, that `pid` runs in, or nil."
  # Reviewed: `pid` is a process id `lsof` or `ps` listed, an integer.
  # sobelow_skip ["Traversal.FileModule"]
  @spec scope(pos_integer) :: String.t() | nil
  def scope(pid) do
    with {:ok, cgroup} <- File.read("/proc/#{pid}/cgroup"),
         [unit] <- Regex.run(~r/halc2-(?:agent|term)-[0-9a-f]+-[0-9a-f]+\.scope/, cgroup) do
      unit
    else
      _ -> nil
    end
  end

  @doc "Every process as `%{pid => {parent, process group}}`."
  @spec table() :: %{pos_integer => {integer, integer}}
  def table do
    for line <- String.split(ps(["-eo", "pid=,ppid=,pgid="]), "\n", trim: true),
        [pid, parent, group] <- [String.split(line)],
        into: %{},
        do: {String.to_integer(pid), {String.to_integer(parent), String.to_integer(group)}}
  end

  @doc """
  When each of `pids` that still runs started, as one opaque string: the same process id
  with another start is another process. One that ended is left out, reaped or not.
  """
  @spec started([pos_integer]) :: %{pos_integer => String.t()}
  def started([]), do: %{}

  def started(pids) do
    if proc?() do
      for pid <- pids, started = proc_started(pid), into: %{}, do: {pid, started}
    else
      parse_ps_started(ps(["-o", "pid=,state=,pgid=,lstart=", "-p", Enum.join(pids, ",")]))
    end
  end

  # Reviewed: `pid` is a process id `lsof` or `ps` listed, or one a client names, checked
  # to be an integer.
  # sobelow_skip ["Traversal.FileModule"]
  defp proc_started(pid) do
    with {:ok, stat} <- File.read("/proc/#{pid}/stat"),
         {:ok, {state, started, _group}} when state not in ["Z", "X"] <-
           Orphans.parse_stat(stat) do
      started
    else
      _ -> nil
    end
  end

  @doc false
  # Each line is a pid, then what `HalC2.Subprocess.Orphans` reads of one process.
  @spec parse_ps_started(String.t()) :: %{pos_integer => String.t()}
  def parse_ps_started(out) do
    for line <- String.split(out, "\n", trim: true),
        {pid, rest} <- [Integer.parse(String.trim_leading(line))],
        {state, started, _group} when state not in ["Z", "X"] <- [Orphans.parse_ps(rest)],
        into: %{},
        do: {pid, started}
  end

  @doc """
  The agent programs this MC runs or left running, as `%{thread, pid, group, scope}`;
  `thread` is nil for a plugin's program that names none, `group` nil where only the
  process table says it.
  """
  def agents do
    owned =
      for {thread, %{pid: pid, scope: scope}} when is_integer(pid) <- Subprocess.programs(),
          do: %{thread: if(is_binary(thread), do: thread), pid: pid, group: nil, scope: scope}

    durable = Subprocess.Durable.programs()
    started = started(Enum.map(durable, & &1.pid))
    owned ++ Enum.filter(durable, &(started[&1.pid] == &1.started))
  end

  @doc "The shells of this MC's open terminals, as `%{thread, terminal, pid, scope}`."
  def shells do
    for %{"threadId" => thread, "terminalId" => terminal} = summary <-
          HalC2.Terminal.Hub.summaries() do
      pid = summary["pid"]

      %{
        thread: thread,
        terminal: terminal,
        pid: pid,
        scope: if(is_integer(pid), do: module().scope(pid))
      }
    end
  end

  @doc "Sends `pid`, that one process, the signal."
  # Reviewed: a constant program and signal, and an integer process id.
  # sobelow_skip ["CI.System"]
  @spec signal(pos_integer, :TERM | :KILL) :: :ok
  def signal(pid, name) when name in [:TERM, :KILL] and is_integer(pid) and pid > 1 do
    _ = System.cmd("kill", ["-#{name}", "#{pid}"], stderr_to_stdout: true)
    :ok
  end

  defp proc?, do: File.dir?("/proc/self")

  # Nothing where `ps` cannot run, which every reader takes for "cannot tell". The locale
  # and the time zone are pinned, or a process would start at another time after either
  # changed.
  # Reviewed: a constant program, constant options and integer process ids.
  # sobelow_skip ["CI.System"]
  defp ps(args) do
    {out, _status} =
      System.cmd("ps", args, stderr_to_stdout: false, env: [{"LC_ALL", "C"}, {"TZ", "UTC"}])

    out
  rescue
    _ -> ""
  end
end
