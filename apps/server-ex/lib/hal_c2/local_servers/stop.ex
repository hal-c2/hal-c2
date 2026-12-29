defmodule HalC2.LocalServers.Stop do
  @moduledoc """
  Stops a server a thread started (`preview.stopLocalServer`).

  The client names what it saw: the thread, the port, the process and when that started.
  A port changes hands and a process id is used again, so all of it is looked up afresh,
  and each signal goes to one process whose start was read just before. A server's
  processes are those that hold the port and what they started. What started them, a shell
  or a package runner, ends by itself or stays; stopping it could take an agent's shell or
  a second server with it.

  It runs in the process that asks, not in `HalC2.LocalServers`, whose watchers would
  otherwise wait with it.
  """

  alias HalC2.LocalServers
  alias HalC2.LocalServers.Host
  alias HalC2.LocalServers.Owner

  @asked_ms 3_000
  @killed_ms 2_000
  @poll_ms 50

  @messages %{
    invalid: "a threadId, a port, a pid and a processStart are required",
    unsupported: "servers cannot be stopped on this system",
    not_listening: "no server listens on that port any more",
    changed: "another process holds that port now",
    protected: "that port is held by HAL-C2, an agent or a terminal's shell",
    not_owned: "this thread did not start what holds that port",
    still_running: "the server did not stop"
  }

  @doc "`preview.stopLocalServer`: nil once the server's processes have ended."
  def request(%{"threadId" => thread, "port" => port, "pid" => pid, "processStart" => started})
      when is_binary(thread) and is_integer(port) and is_integer(pid) and is_binary(started) do
    with :ok <- supported(),
         {:ok, targets} <- look(thread, port, pid, started),
         :ok <- stop(fn -> targets end, &again(thread, &1)) do
      {:ok, nil}
    else
      {:error, reason} -> error(reason)
    end
  after
    LocalServers.rescan()
  end

  def request(_input), do: error(:invalid)

  @doc """
  Ends what was started in `terminal` of `thread`, whether or not it holds a port or its
  parent still runs, and returns once it has. The terminal's shell stays, for the terminal
  to close.
  """
  @spec started_in(String.t(), String.t()) :: :ok | {:error, :still_running}
  def started_in(thread, terminal), do: stop_in(thread, terminal, fn _pid, _facts -> true end)

  @doc """
  `started_in/2` for a terminal that closed: what runs under a shell belongs to a terminal
  opened since, and stays.
  """
  @spec left_by(String.t(), String.t()) :: :ok | {:error, :still_running}
  def left_by(thread, terminal) do
    stop_in(thread, terminal, fn pid, facts ->
      shells = Enum.map(facts.shells, & &1.pid)
      not Enum.any?(Owner.ancestors(pid, facts), &(&1 in shells))
    end)
  end

  defp stop_in(thread, terminal, also?) do
    if LocalServers.owners?(),
      do: stop(fn -> in_terminal(thread, terminal, also?) end),
      else: :ok
  end

  defp in_terminal(thread, terminal, also?) do
    starts = Host.module().started(Map.keys(Host.module().table()))
    facts = Owner.facts()

    for {pid, owner} <- Owner.find(Map.keys(starts), facts),
        owner == {:thread, thread, terminal},
        not protected?(pid, facts) and also?.(pid, facts),
        do: {pid, starts[pid]}
  end

  defp error(reason) do
    {:error,
     %{
       "_tag" => "PreviewStopLocalServerError",
       "reason" => to_string(reason),
       "message" => Map.fetch!(@messages, reason)
     }}
  end

  defp supported, do: if(LocalServers.owners?(), do: :ok, else: {:error, :unsupported})

  # The processes to stop with when each started, or why none is. The starts are read
  # before all the rest: a process that still has its start when it is signalled is the one
  # that held the port, whose owner was read and which was none of the protected. The port
  # is read again after them, since an id may have gone to another process in between.
  defp look(thread, port, pid, started) do
    starts = starts(LocalServers.holders(port))
    holders = LocalServers.holders(port)
    facts = Owner.facts()
    owners = Owner.find(Map.keys(starts), facts)

    cond do
      holders == [] -> {:error, :not_listening}
      Enum.any?(holders, &protected?(&1, facts)) -> {:error, :protected}
      pid not in holders or starts[pid] != started -> {:error, :changed}
      # One that took the port since the starts were read: nothing is known of it.
      not Enum.all?(holders, &is_map_key(starts, &1)) -> {:error, :changed}
      not Enum.all?(holders, &owned?(owners[&1], thread)) -> {:error, :not_owned}
      true -> {:ok, targets(holders, thread, starts, owners, facts)}
    end
  end

  # `look` names the processes to end; what is left of them, with what `again` finds then,
  # is killed.
  defp stop(look, again \\ nil) do
    targets = look.()
    signal(targets, :TERM)

    case await(targets, Application.get_env(:hal_c2, :local_servers_stop_ms, @asked_ms)) do
      [] ->
        :ok

      left ->
        # What was the thread's at the first look still is, even if what told so has ended.
        targets = Enum.uniq(left ++ if(again, do: again.(left), else: look.()))
        signal(targets, :KILL)
        if await(targets, @killed_ms) == [], do: :ok, else: {:error, :still_running}
    end
  end

  # What is left of the server, with what it has started since.
  defp again(thread, left) do
    starts = starts(Enum.map(left, &elem(&1, 0)))
    facts = Owner.facts()
    owners = Owner.find(Map.keys(starts), facts)
    roots = for {pid, started} <- left, starts[pid] == started, do: pid
    targets(roots, thread, starts, owners, facts)
  end

  # `roots` and what they started, `{pid, started}` each, leaving out what is not the
  # thread's or must not be stopped, with everything below that.
  defp targets(roots, thread, starts, owners, facts) do
    children = children(facts.table)
    ours? = &(owned?(owners[&1], thread) and not protected?(&1, facts))

    roots
    |> walk(fn pid -> children |> Map.get(pid, []) |> Enum.filter(ours?) end)
    |> Enum.filter(&(is_map_key(starts, &1) and ours?.(&1)))
    |> Enum.map(&{&1, starts[&1]})
  end

  # When `pids` and all below them started.
  defp starts(pids) do
    children = children(Host.module().table())
    pids |> walk(&Map.get(children, &1, [])) |> Host.module().started()
  end

  defp children(table),
    do: Enum.group_by(table, fn {_, {parent, _}} -> parent end, &elem(&1, 0))

  # `pids` and all that `next` leads to from them, each once, those first asked first.
  defp walk(pids, next, seen \\ [])
  defp walk([], _next, seen), do: Enum.reverse(seen)

  defp walk([pid | rest], next, seen) do
    if pid in seen, do: walk(rest, next, seen), else: walk(rest ++ next.(pid), next, [pid | seen])
  end

  defp owned?({:thread, thread, _terminal}, thread), do: true
  defp owned?(_owner, _thread), do: false

  # This MC and what started it, an agent's own program and a terminal's shell.
  defp protected?(pid, facts) do
    pid == facts.own or pid in Owner.ancestors(facts.own, facts) or Owner.agent?(pid, facts) or
      Enum.any?(facts.shells, &(&1.pid == pid))
  end

  defp signal(targets, name) do
    for {pid, _} = target <- targets, running([target]) != [], do: Host.module().signal(pid, name)
    :ok
  end

  # Those of `targets` still running once all have ended or `left` milliseconds are over.
  defp await(targets, left) do
    case running(targets) do
      [] ->
        []

      running when left <= 0 ->
        running

      running ->
        Process.sleep(@poll_ms)
        await(running, left - @poll_ms)
    end
  end

  defp running(targets) do
    starts = Host.module().started(Enum.map(targets, &elem(&1, 0)))
    Enum.filter(targets, fn {pid, started} -> starts[pid] == started end)
  end
end
