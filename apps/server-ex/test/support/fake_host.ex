defmodule HalC2.Test.FakeHost do
  @moduledoc """
  A machine made of data, in place of `HalC2.LocalServers.Host` and of `lsof`: its
  processes with what each is, the ports they hold and what they do when asked to stop.
  Every signal is kept, as `{name, pid, process, processes}`: the process it reached, and
  all there were.

  A process id can go to another process between any two looks at the machine
  (`later/2`), which no real process can be made to do.
  """

  alias HalC2.LocalServers.Owner

  @mc 100
  @above 50

  @doc "Starts the machine, with an MC and the shell that started it, and puts it in place."
  def start do
    {:ok, _} = Agent.start(&machine/0, name: __MODULE__)
    Application.put_env(:hal_c2, :local_servers_host, __MODULE__)
    Application.put_env(:hal_c2, :local_servers_listeners, &listeners/0)
    :ok
  end

  def stop do
    Application.delete_env(:hal_c2, :local_servers_host)
    Application.delete_env(:hal_c2, :local_servers_listeners)
    if Process.whereis(__MODULE__), do: Agent.stop(__MODULE__)
    :ok
  end

  defp machine do
    %{processes: %{}, next: 1_000, signals: [], held: %{}, later: nil, asked: []}
    |> put(@above, process(:above))
    |> put(@mc, process(:mc, parent: @above))
  end

  @doc """
  A process that is `is`: `{:server, thread, terminal}`, `{:agent, thread}`, `{:shell,
  thread, terminal}`, `:other_mc`, `:stranger`, `:hidden`, `:mc` or `:above`, the MC and what
  started it. `known_by` is what tells a server's thread: `:env`, or `:scope` and `:parent`
  for one started with a clean environment. On a TERM one `:ends`, `:ignores` it, or its id
  goes to another server of its thread, `:reused`.
  """
  def process(is, opts \\ []) do
    base = %{is: is, ports: [], parent: 1, group: nil, scope: nil, env: {:ok, nil}, term: :ends}
    known_by = opts[:known_by] || :env
    base |> Map.merge(evidence_of(is, known_by)) |> Map.merge(Map.new(opts))
  end

  defp evidence_of({:server, thread, nil}, :scope), do: %{scope: "agent-#{thread}"}
  defp evidence_of({:server, thread, id}, :scope), do: %{scope: "shell-#{thread}-#{id}"}
  defp evidence_of({:server, _, _}, :parent), do: %{}
  defp evidence_of({:server, thread, id}, _env), do: %{env: entry(thread, id)}
  defp evidence_of({:shell, t, id}, _), do: %{env: entry(t, id), scope: "shell-#{t}-#{id}"}
  defp evidence_of({:agent, t}, _), do: %{env: entry(t, nil), scope: "agent-#{t}"}
  defp evidence_of(:hidden, _), do: %{env: :hidden}
  defp evidence_of(is, _) when is in [:other_mc, :above], do: %{env: {:ok, "another/dDE"}}
  defp evidence_of(_, _), do: %{}

  defp entry(thread, id), do: {:ok, elem(Owner.env(thread, id), 1)}

  @doc "Adds a process, whose id it returns."
  def add(process) do
    Agent.get_and_update(__MODULE__, &{&1.next, put(&1, &1.next, process)})
  end

  @doc "Changes the machine at once; `fun` is given it and uses `put/3` and `drop/2`."
  def change(fun), do: Agent.update(__MODULE__, fun)

  @doc "Changes it just before the `count`th look at it from now, if there are that many."
  def later(count, fun), do: change(&%{&1 | later: {count, fun}})

  @doc """
  The process `pid`, new, in place of any that had the id. As on a real machine the id is
  not given again while a process group still has it: the one that had it then only ends.
  """
  def put(machine, pid, process) do
    machine = drop(machine, pid)

    if Enum.any?(machine.processes, fn {_, %{group: group}} -> group == pid end) do
      machine
    else
      process =
        process |> Map.put(:started, "s#{machine.next}") |> Map.update!(:group, &(&1 || pid))

      hold(%{put_in(machine.processes[pid], process) | next: machine.next + 1})
    end
  end

  @doc """
  Ends `pid`. What it started goes on, but for a server that only its scope tells the
  thread of: a scope ends whole.
  """
  def drop(machine, pid) do
    {ended, left} = Map.pop(machine.processes, pid)

    {ending, left} =
      Map.split_with(left, fn {_, process} ->
        match?({:server, _, _}, process.is) and process.env == {:ok, nil} and
          process.scope != nil and process.scope == ended[:scope]
      end)

    left =
      Map.new(left, fn {id, process} ->
        {id, if(process.parent == pid, do: %{process | parent: 1}, else: process)}
      end)

    Enum.reduce(Map.keys(ending), %{machine | processes: Map.merge(left, ending)}, fn id,
                                                                                      machine ->
      if machine.processes[id], do: drop(machine, id), else: machine
    end)
  end

  # Everything that ever held a port, or was started by one that did, as `{pid, started}`.
  defp hold(machine) do
    held =
      for {_, %{ports: ports}} = found <- machine.processes,
          port <- ports,
          reduce: machine.held do
        held -> Map.update(held, port, family(machine, found), &(&1 ++ family(machine, found)))
      end

    %{machine | held: held}
  end

  defp family(machine, {pid, process}) do
    below = for {_, %{parent: ^pid}} = child <- machine.processes, do: family(machine, child)
    [{pid, process.started} | Enum.concat(below)]
  end

  @doc "Gives `pid` the port too."
  def listen(pid, port) do
    change(fn machine ->
      hold(update_in(machine.processes[pid].ports, &Enum.uniq([port | &1])))
    end)
  end

  @doc """
  Forgets the signals sent and what held each port, but for what does now: `held` is
  every process that held a port since, or was started by one that did.
  """
  def forget, do: change(&hold(%{&1 | signals: [], held: %{}, later: nil}))

  @doc "The machine as it is now."
  def now, do: Agent.get(__MODULE__, & &1)

  @doc "The processes on `port`, `{pid, process}` each."
  def on(machine, port), do: Enum.filter(machine.processes, fn {_, p} -> port in p.ports end)

  # --- what the MC asks ------------------------------------------------------------------

  def listeners do
    look(fn processes ->
      # The name stands for the program: another one in its place has another.
      for {pid, process} <- processes,
          port <- process.ports,
          do: {port, pid, process.started, false}
    end)
  end

  def own, do: @mc
  def scoped?, do: false
  def table, do: look(&Map.new(&1, fn {pid, p} -> {pid, {p.parent, p.group}} end))
  def scope(pid), do: look(&(&1[pid] && &1[pid].scope))

  def evidence(pids),
    do: look(fn all -> Map.new(pids, &{&1, if(all[&1], do: all[&1].env, else: :gone)}) end)

  def started(pids),
    do: look(fn all -> for pid <- pids, all[pid], into: %{}, do: {pid, all[pid].started} end)

  def agents do
    look(fn all ->
      for {pid, %{is: {:agent, thread}} = p} <- all,
          do: %{thread: thread, pid: pid, group: nil, scope: p.scope}
    end)
  end

  def shells do
    look(fn all ->
      for {pid, %{is: {:shell, thread, id}} = p} <- all,
          do: %{thread: thread, terminal: id, pid: pid, scope: p.scope}
    end)
  end

  # The process that is there when the signal arrives gets it.
  def signal(pid, name) do
    change(fn machine ->
      process = machine.processes[pid]
      machine = %{machine | signals: machine.signals ++ [{name, pid, process, machine.processes}]}

      case {name, process} do
        {_, nil} -> machine
        {:TERM, %{term: :ignores}} -> machine
        {:TERM, %{term: :reused}} -> machine |> drop(pid) |> put(pid, process(process.is))
        _ -> drop(machine, pid)
      end
    end)
  end

  defp look(answer) do
    Agent.get_and_update(__MODULE__, fn machine ->
      machine =
        case machine.later do
          {1, fun} -> fun.(%{machine | later: nil})
          {count, fun} -> %{machine | later: {count - 1, fun}}
          nil -> machine
        end

      {answer.(machine.processes), machine}
    end)
  end
end
