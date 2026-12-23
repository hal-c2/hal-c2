defmodule HalC2.Terminal.Hub do
  @moduledoc """
  This MC's terminals as a list (`subscribeTerminalMetadata`), and which command
  each shell is running.

  Terminals report their summary here; watchers (client sockets, possibly on other
  MCs) get the list once and then `{:hal_c2_terminals, mc, event}` messages shaped
  as `TerminalMetadataStreamEvent`. While any shell runs, one `ps` per second finds
  each shell's child process and tells the terminal when it changes, so its label
  can show the running command.

  It also holds what outlives one terminal's process: who follows a closed terminal
  until it opens again (`closed/3`), which terminals were closed and not opened since
  (`follow_closed/3`), and how many ended terminals stay in memory.
  """

  use GenServer

  @poll_ms 1_000
  @ended_limit 128
  @ended ~w(exited error)
  # Closed terminals remembered for a resumed attach (`follow_closed/3`), the oldest
  # forgotten first.
  @closed_limit 1024

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Adds `pid` as a watcher; returns every terminal's summary."
  def watch(pid, ref \\ nil), do: GenServer.call(__MODULE__, {:watch, pid, ref})

  def unwatch(pid, ref \\ nil), do: GenServer.cast(__MODULE__, {:unwatch, pid, ref})

  @doc "Records a terminal's current summary; `session` is its process."
  def upsert(summary, session), do: GenServer.cast(__MODULE__, {:upsert, summary, session})

  @doc "A terminal has closed; `followers` are handed to its next process when it reports."
  def closed(thread_id, terminal_id, followers),
    do: GenServer.cast(__MODULE__, {:closed, {thread_id, terminal_id}, followers})

  @doc """
  Whether the terminal was closed and has not opened since; if so `pid` follows it, as
  `closed/3`'s followers do. A client resuming its attach after a reconnect is told
  such a terminal is closed rather than opening it again (`HalC2.Terminal.attach/2`).
  """
  def follow_closed(thread_id, terminal_id, pid),
    do: GenServer.call(__MODULE__, {:follow_closed, {thread_id, terminal_id}, pid})

  @doc "`pid` no longer follows a closed terminal."
  def forget(thread_id, terminal_id, pid),
    do: GenServer.cast(__MODULE__, {:forget, {thread_id, terminal_id}, pid})

  @doc "Every terminal's summary, without watching."
  def summaries do
    GenServer.call(__MODULE__, :summaries)
  catch
    :exit, {:noproc, _} -> []
  end

  @doc """
  Looks at the shells' children once now and returns when every terminal has been told
  what it found. The hub also looks by itself while any shell runs; this is for a caller
  that needs the answer to a change it just made.
  """
  def refresh, do: GenServer.call(__MODULE__, :refresh, 30_000)

  @impl true
  def init(nil) do
    {:ok,
     %{
       terminals: %{},
       sessions: %{},
       watchers: %{},
       activity: %{},
       polling: false,
       # Closed terminal => %{following pid => monitor}.
       followers: %{},
       # Closed terminal not opened since => when, in closing order.
       closed: %{}
     }, {:continue, :resync}}
  end

  # A restarted hub starts empty while the terminals live on: each running terminal is
  # asked to report its summary again. Watchers have to watch again.
  @impl true
  def handle_continue(:resync, state) do
    pids =
      try do
        Registry.select(HalC2.Terminal.Registry, [{{:_, :"$1", :_}, [], [:"$1"]}])
      rescue
        ArgumentError -> []
      end

    for pid <- pids, do: send(pid, :report)
    {:noreply, state}
  end

  @impl true
  def handle_call(:refresh, _from, state),
    do: {:reply, :ok, apply_processes(state, process_table())}

  def handle_call(:summaries, _from, state),
    do: {:reply, for({_key, {summary, _session}} <- state.terminals, do: summary), state}

  def handle_call({:follow_closed, key, pid}, _from, state) do
    if is_map_key(Map.get(state, :closed, %{}), key) do
      pids = Map.get(state.followers, key, %{})
      pids = if is_map_key(pids, pid), do: pids, else: Map.put(pids, pid, Process.monitor(pid))
      {:reply, true, %{state | followers: Map.put(state.followers, key, pids)}}
    else
      {:reply, false, state}
    end
  end

  def handle_call({:watch, pid, ref}, _from, state) do
    watchers = HalC2.Watchers.add(state.watchers, pid, ref)
    summaries = for {_key, {summary, _session}} <- state.terminals, do: summary
    {:reply, summaries, %{state | watchers: watchers}}
  end

  @impl true
  def handle_cast({:unwatch, pid, ref}, state) do
    watchers = HalC2.Watchers.remove(state.watchers, pid, ref)
    {:noreply, %{state | watchers: watchers}}
  end

  def handle_cast({:upsert, summary, session}, state) do
    key = {summary["threadId"], summary["terminalId"]}

    sessions =
      if Map.has_key?(state.sessions, session),
        do: state.sessions,
        else: Map.put(state.sessions, session, {key, Process.monitor(session)})

    broadcast(state, %{"type" => "upsert", "terminal" => summary})

    {followers, waiting} = Map.pop(state.followers, key, %{})
    for {_pid, ref} <- followers, do: Process.demonitor(ref, [:flush])
    if followers != %{}, do: send(session, {:followers, Map.keys(followers)})

    state = %{
      state
      | terminals: Map.put(state.terminals, key, {summary, session}),
        sessions: sessions,
        followers: waiting
    }

    state = Map.put(state, :closed, Map.delete(Map.get(state, :closed, %{}), key))

    if summary["status"] in @ended, do: evict_ended(state)
    {:noreply, maybe_poll(state)}
  end

  def handle_cast({:closed, key, followers}, state) do
    followers =
      if followers == [],
        do: state.followers,
        else: Map.put(state.followers, key, Map.new(followers, &{&1, Process.monitor(&1)}))

    {:noreply, %{state | followers: followers} |> mark_closed(key) |> drop(key)}
  end

  def handle_cast({:forget, key, pid}, state) do
    followers = Map.get(state.followers, key, %{})
    if ref = followers[pid], do: Process.demonitor(ref, [:flush])

    {:noreply,
     %{state | followers: put_followers(state.followers, key, Map.delete(followers, pid))}}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _}, state) do
    cond do
      (watchers = HalC2.Watchers.down(state.watchers, ref, pid)) != state.watchers ->
        {:noreply, %{state | watchers: watchers}}

      match?(%{^pid => {_, ^ref}}, state.sessions) ->
        {key, _} = state.sessions[pid]
        state = %{state | sessions: Map.delete(state.sessions, pid)}

        # A terminal reopened under the same key may have reported before this DOWN.
        case state.terminals do
          %{^key => {_summary, ^pid}} -> {:noreply, drop(state, key)}
          _ -> {:noreply, state}
        end

      true ->
        followers =
          Enum.reduce(state.followers, state.followers, fn {key, pids}, acc ->
            put_followers(acc, key, Map.delete(pids, pid))
          end)

        {:noreply, %{state | followers: followers}}
    end
  end

  def handle_info(:poll, state) do
    hub = self()
    Task.start(fn -> send(hub, {:processes, process_table()}) end)
    {:noreply, state}
  end

  def handle_info({:processes, table}, state),
    do: {:noreply, state |> apply_processes(table) |> Map.put(:polling, false) |> maybe_poll()}

  def handle_info(_other, state), do: {:noreply, state}

  defp apply_processes(state, table) do
    activity =
      for {key, {%{"status" => "running", "pid" => pid}, session}} <- state.terminals,
          is_integer(pid),
          into: %{} do
        current = child(table, pid)

        if current != Map.get(state.activity, key, {false, nil}),
          do: send(session, {:activity, elem(current, 0), elem(current, 1)})

        {key, current}
      end

    %{state | activity: activity}
  end

  # A hub from before followers or closed terminals has no field for them.
  @impl true
  def code_change(_old, state, _extra),
    do: {:ok, state |> Map.put_new(:followers, %{}) |> Map.put_new(:closed, %{})}

  defp mark_closed(state, key) do
    closed = Map.put(Map.get(state, :closed, %{}), key, System.unique_integer([:monotonic]))

    closed =
      if map_size(closed) > @closed_limit,
        do: Map.delete(closed, closed |> Enum.min_by(&elem(&1, 1)) |> elem(0)),
        else: closed

    Map.put(state, :closed, closed)
  end

  defp put_followers(followers, key, pids) when pids == %{}, do: Map.delete(followers, key)
  defp put_followers(followers, key, pids), do: Map.put(followers, key, pids)

  # An ended terminal is only there to be read, and its scrollback stays on disk, so past
  # the limit those that changed least recently are told to go.
  defp evict_ended(state) do
    limit = Application.get_env(:hal_c2, :terminal_ended_limit, @ended_limit)

    ended =
      for {_key, {%{"status" => status, "updatedAt" => at}, session}} <- state.terminals,
          status in @ended,
          do: {at, session}

    for {_at, session} <- ended |> Enum.sort() |> Enum.take(max(length(ended) - limit, 0)),
        do: send(session, :evict)
  end

  defp drop(state, key) do
    case Map.pop(state.terminals, key) do
      {nil, _} ->
        state

      {_, terminals} ->
        {thread_id, terminal_id} = key

        broadcast(state, %{
          "type" => "remove",
          "threadId" => thread_id,
          "terminalId" => terminal_id
        })

        %{state | terminals: terminals, activity: Map.delete(state.activity, key)}
    end
  end

  defp broadcast(state, event) do
    HalC2.Watchers.notify(state.watchers, {:hal_c2_terminals, node(), event})
  end

  # Polls only while some shell is running.
  defp maybe_poll(%{polling: true} = state), do: state

  defp maybe_poll(state) do
    if Enum.any?(state.terminals, fn {_, {summary, _}} -> summary["status"] == "running" end) do
      Process.send_after(self(), :poll, Application.get_env(:hal_c2, :terminal_poll_ms, @poll_ms))
      %{state | polling: true}
    else
      state
    end
  end

  @doc """
  Whether a shell, the process `shell_pid` started as the program `shell`, is known to
  wait at its prompt with nothing of the user's left running on its terminal, read
  from the process list now. `false` whenever that is not certain: the list could not
  be read, or this is not Linux, where alone the list has been checked to say it.

  Idle is the shell asleep in the terminal's foreground, still the program it was
  started as (not one it was replaced by with `exec`), and beside it on the terminal
  only copies of itself in its own process group, which prompt themes fork. A command
  gets a group of its own, in the background too, and one its subshell left behind
  (`(npm run dev &)`) still has the terminal. A builtin that waits, such as `read`,
  cannot be told from the prompt.
  """
  @spec idle?(pos_integer, String.t()) :: boolean
  def idle?(shell_pid, shell) do
    rows = if linux?(), do: processes(), else: []
    # Linux keeps the first 15 bytes of a program's name.
    name = shell |> Path.basename() |> binary_slice(0, 15)

    with {[%{state: "S" <> _, group: group, foreground: group, command: ^name}], others} <-
           Enum.split_with(rows, &(&1.pid == shell_pid)) do
      Enum.all?(others, fn other ->
        (other.foreground != group and other.parent != shell_pid) or
          String.starts_with?(other.state, "Z") or
          (other.group == group and other.command == name)
      end)
    else
      _ -> false
    end
  end

  defp linux?, do: Application.get_env(:hal_c2, :os_type, :os.type()) == {:unix, :linux}

  # `{children by parent pid, command by pid, {process group, terminal's foreground group}
  # by pid}`.
  defp process_table do
    for %{pid: pid, parent: parent} = row <- processes(), reduce: {%{}, %{}, %{}} do
      {children, commands, groups} ->
        {Map.update(children, parent, [pid], &(&1 ++ [pid])), Map.put(commands, pid, row.command),
         Map.put(groups, pid, {row.group, row.foreground})}
    end
  end

  # Every process as `ps` lists them, by pid; none when it can't be run.
  defp processes do
    ps =
      Application.get_env(:hal_c2, :terminal_ps) ||
        Enum.find(["/bin/ps", "/usr/bin/ps"], &File.exists?/1) || "ps"

    case System.cmd(ps, ["-eo", "pid=,ppid=,pgid=,tpgid=,stat=,comm="], stderr_to_stdout: true) do
      {out, 0} ->
        for line <- String.split(out, "\n"),
            [_, pid, parent, group, foreground, state, command] <-
              [Regex.run(~r/^\s*(\d+)\s+(\d+)\s+(\d+)\s+(-?\d+)\s+(\S+)\s+(.+)$/, line)] do
          %{
            pid: String.to_integer(pid),
            parent: String.to_integer(parent),
            group: String.to_integer(group),
            # The terminal's foreground process group; -1 off any terminal.
            foreground: String.to_integer(foreground),
            state: state,
            command: String.trim(command)
          }
        end

      _ ->
        []
    end
  rescue
    _ -> []
  end

  # The shell's first child that is a command, and its name, e.g. `{true, "vim"}`. A prompt
  # theme forks subshells to compute the prompt, and command substitution does too; they
  # stay in the shell's process group. A command the shell runs gets a group of its own
  # (job control), which the terminal then hands the foreground. So a child counts when it
  # is outside the shell's group, or when the shell is not the terminal's foreground group.
  defp child({children, commands, groups}, shell_pid) do
    {shell_group, foreground} = Map.get(groups, shell_pid, {nil, nil})

    command =
      children
      |> Map.get(shell_pid, [])
      |> Enum.find(fn pid ->
        {group, _} = Map.get(groups, pid, {nil, nil})
        group != shell_group or foreground != shell_group
      end)

    case command do
      nil -> {false, nil}
      pid -> {true, command_name(Map.get(commands, pid, ""))}
    end
  end

  # `ps comm=` is the command's name, which may itself hold spaces
  # ("Google Chrome"): the whole of it is the label.
  defp command_name(raw) do
    raw = String.trim(raw)

    raw =
      if Regex.match?(~r/^(\[.*\]|\(.*\))$/, raw),
        do: raw |> String.slice(1..-2//1) |> String.trim(),
        else: raw

    case raw do
      "" -> nil
      name -> name |> Path.basename() |> String.slice(0, 128)
    end
  end
end
