defmodule HalC2.Acp.ClientTerminals do
  @moduledoc """
  The terminals the MC runs for one ACP agent (`terminal/create` and the calls on what it
  returns): one process per agent process, linked to the thread's runtime
  (`HalC2.Acp.ThreadRuntime`), which decides what may run (`HalC2.Acp.ClientPolicy`) and
  answers the agent.

  A terminal here is a command and its output, not a pty. Each command leads its own
  process group and carries a mark, as `HalC2.Command`'s do, and has a guard process that
  ends all of it: on a kill, on the terminal's release, when `end_all/1` ends a turn, and
  when this process is gone, however it went. A program an MC that died left running is
  killed by the next one (`HalC2.Subprocess.Orphans`), and the user's Force stop reaches it.

  What the runtime is told comes as `{:client_terminals, pid, event}`:

    * `{:answer, request, result}`: the answer to a `wait/4` or a `release/4`, once each.
    * `{:output, id}`: a terminal it asked to `show/2` printed more, at most every
      #{250} ms.
    * `{:ended, id}`: the command of a shown terminal ended.
  """

  use GenServer

  alias HalC2.Acp.ClientTerminals.Output
  alias HalC2.Orchestration.CommandTail
  alias HalC2.Subprocess
  alias HalC2.Subprocess.Orphans

  @live 16
  @unreleased 64
  @kept 32
  @mib 1024 * 1024
  @kept_bytes 16 * @mib
  @output_bytes 4 * @mib
  @max_output_bytes 8 * @mib

  # A command that ignores a stop is killed after `@kill_ms`, or `@end_ms` when the turn or
  # the session ends, which the user waits on.
  @kill_ms 5_000
  @end_ms 1_000
  # How long the output of a command that ended is still read while something it started
  # holds its streams open.
  @drain_ms 250
  @show_ms 250
  @look_ms 10

  # What the port reports for a program a signal ended is 128 and the signal's number, which
  # is also how a shell reports it. 129 is left a code: git exits with it on wrong usage.
  @signals %{
    130 => "SIGINT",
    131 => "SIGQUIT",
    132 => "SIGILL",
    133 => "SIGTRAP",
    134 => "SIGABRT",
    135 => "SIGBUS",
    136 => "SIGFPE",
    137 => "SIGKILL",
    139 => "SIGSEGV",
    141 => "SIGPIPE",
    142 => "SIGALRM",
    143 => "SIGTERM"
  }

  @type session :: String.t()
  @type id :: String.t()

  @doc """
  Starts the terminals of an agent for the calling process. Options: `:thread_id`, `:env`
  (what the agent's own program was given, on top of the MC's own environment, whose
  settings and credentials are left out) and `:shell` (a command without arguments is a
  line for `sh`).
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, {self(), Map.new(opts)})

  @doc """
  Runs a command: `:command`, `:args`, `:cwd`, `:env` (extra variables) and `:limit` (bytes
  of output kept, or nil).
  """
  @spec create(pid, session, map) :: {:ok, id} | {:error, String.t()}
  def create(pid, session, spec), do: GenServer.call(pid, {:create, session, spec}, :infinity)

  @doc "What the terminal printed and how it ended, as `terminal/output` answers it."
  @spec output(pid, session, id) :: {:ok, map} | :unknown
  def output(pid, session, id), do: GenServer.call(pid, {:output, session, id}, :infinity)

  @doc "Answers `request` when the command ends."
  @spec wait(pid, session, id, term) :: :ok | :unknown
  def wait(pid, session, id, request),
    do: GenServer.call(pid, {:wait, session, id, request}, :infinity)

  @doc "Stops the command; the terminal and its output stay."
  @spec kill(pid, session, id) :: :ok | :unknown
  def kill(pid, session, id), do: GenServer.call(pid, {:kill, session, id}, :infinity)

  @doc """
  Stops the command and forgets the terminal; answers `request` once nothing of it runs.
  Its output stays for `show/2`, among the newest #{@kept} released.
  """
  @spec release(pid, session, id, term) :: :ok | :unknown
  def release(pid, session, id, request),
    do: GenServer.call(pid, {:release, session, id, request}, :infinity)

  @doc """
  The output of a terminal shown in the thread, released or not, from byte `from` on: its
  last `CommandTail.kept/0` bytes, all the bytes it printed so far, and whether it runs.
  Nil for a terminal that is not known. The runtime is told when a running one prints more.
  """
  @spec show(pid, id, non_neg_integer) ::
          %{text: String.t(), total: non_neg_integer, running: boolean} | nil
  def show(pid, id, from \\ 0), do: GenServer.call(pid, {:show, id, from}, :infinity)

  @doc "Stops every command, and returns once none is left. The terminals stay."
  @spec end_all(pid) :: :ok
  def end_all(pid) do
    GenServer.call(pid, :end_all, :infinity)
  catch
    # Gone already, and its guards ended the commands.
    :exit, _ -> :ok
  end

  @doc "Stops every command, then this process."
  @spec stop(pid) :: :ok
  def stop(pid) do
    :ok = end_all(pid)
    GenServer.stop(pid)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init({owner, opts}) do
    # Exile links each program to this process, and one that crashes ends alone.
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       owner: owner,
       thread_id: opts[:thread_id],
       env: opts[:env] || [],
       shell: opts[:shell] == true,
       # An id outlives this process in the agent when the MC restarts under it.
       prefix: "hal-c2-term-#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}",
       count: 0,
       terminals: %{},
       kept: [],
       ending: []
     }}
  end

  # The environment holds the agent's credentials, and a command's what the agent added.
  @impl true
  def format_status(status),
    do: Map.drop(status, [:message, :log]) |> Map.replace(:state, :redacted)

  @impl true
  def handle_call({:create, session, spec}, _from, state) do
    cond do
      Enum.count(state.terminals, fn {_, t} -> not t.released end) >= @unreleased ->
        {:reply, limit("#{@unreleased} unreleased terminals"), state}

      Enum.count(state.terminals, fn {_, t} -> t.exit == nil end) >= @live ->
        {:reply, limit("#{@live} concurrent terminals"), state}

      true ->
        case start(state, session, spec) do
          {:ok, terminal} ->
            state = put_in(state.terminals[terminal.id], terminal)
            {:reply, {:ok, terminal.id}, %{state | count: state.count + 1}}

          :error ->
            {:reply, {:error, "Could not start terminal command '#{spec.command}'."}, state}
        end
    end
  end

  def handle_call({:output, session, id}, _from, state) do
    with_terminal(state, session, id, fn terminal ->
      answer = %{
        "output" => Output.text(terminal.output),
        "truncated" => Output.truncated?(terminal.output)
      }

      answer = if terminal.exit, do: Map.put(answer, "exitStatus", terminal.exit), else: answer
      {{:ok, answer}, terminal}
    end)
  end

  def handle_call({:wait, session, id, request}, _from, state) do
    with_terminal(state, session, id, fn terminal ->
      if terminal.exit do
        tell(state, {:answer, request, terminal.exit})
        {:ok, terminal}
      else
        {:ok, %{terminal | waits: [request | terminal.waits]}}
      end
    end)
  end

  def handle_call({:kill, session, id}, _from, state) do
    with_terminal(state, session, id, fn terminal ->
      finish(terminal, Application.get_env(:hal_c2, :acp_terminal_kill_ms, @kill_ms))
      {:ok, terminal}
    end)
  end

  def handle_call({:release, session, id, request}, _from, state) do
    {:reply, reply, state} =
      with_terminal(state, session, id, fn terminal ->
        finish(terminal, Application.get_env(:hal_c2, :acp_terminal_kill_ms, @kill_ms))
        {:ok, %{terminal | released: true, releases: [request]}}
      end)

    {:reply, reply, settled(state, id)}
  end

  def handle_call({:show, id, from}, _from, state) do
    case state.terminals[id] || Enum.find(state.kept, &(&1.id == id)) do
      nil ->
        {:reply, nil, state}

      %{output: output} = terminal ->
        shown = %{
          text: Output.newest(output, output.total |> Kernel.-(from) |> max(0) |> min(cap())),
          total: output.total,
          running: Map.get(terminal, :exit, %{}) == nil
        }

        state =
          if Map.has_key?(state.terminals, id),
            do: put_in(state.terminals[id].shown, true),
            else: state

        {:reply, shown, state}
    end
  end

  def handle_call(:end_all, from, state) do
    for {_, terminal} <- state.terminals, do: finish(terminal, @end_ms)
    {:noreply, all_ended(%{state | ending: [from | state.ending]})}
  end

  # From a reader, which waits for this before it reads on: a command that prints faster
  # than this process keeps up fills its pipe.
  def handle_call({:read, id, stream, data}, _from, state) do
    case state.terminals do
      %{^id => terminal} ->
        terminal = %{terminal | output: Output.add(terminal.output, stream, data)}
        {:reply, :ok, put_in(state.terminals[id], announce(terminal))}

      _ ->
        {:reply, :gone, state}
    end
  end

  @impl true
  def handle_info({:closed, id}, state) do
    change(state, id, fn terminal ->
      ended(%{terminal | output: Output.close(terminal.output), closed: true}, state)
    end)
  end

  def handle_info({:drained, id}, state),
    do: change(state, id, &ended(%{&1 | closed: true}, state))

  def handle_info({:show, id}, state) do
    change(state, id, fn terminal ->
      if terminal.exit == nil, do: tell(state, {:output, id})
      %{terminal | announced: false}
    end)
  end

  def handle_info({:killed, id}, state),
    do: change(state, id, &(&1 |> exited(137) |> ended(state)))

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case Enum.find(state.terminals, fn {_, t} ->
           t.guard == pid or t.process.monitor_ref == ref
         end) do
      # Everything of it is gone, so the exit status is on its way, if there is one.
      {id, %{guard: ^pid} = terminal} ->
        Subprocess.unlist(state.thread_id, terminal.os_pid)
        if terminal.code == nil, do: Process.send_after(self(), {:killed, id}, @end_ms)
        change(state, id, &%{&1 | guard: nil})

      # Exile's process crashed; the program does not outlive it.
      {_id, terminal} ->
        if terminal.code == nil, do: finish(terminal, 0)
        {:noreply, state}

      nil ->
        {:noreply, state}
    end
  end

  # How a program exited (`Exile.Process`).
  def handle_info({ref, {status, value}}, state) when is_reference(ref) do
    code = if status == :ok, do: value, else: 137

    case Enum.find(state.terminals, fn {_, t} -> t.process.exit_ref == ref end) do
      {id, _} -> change(state, id, &(&1 |> exited(code) |> ended(state)))
      nil -> {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp limit(what), do: {:error, "ACP terminal/create exceeded the limit of #{what}."}

  defp cap, do: CommandTail.kept()

  defp tell(state, event), do: send(state.owner, {:client_terminals, self(), event})

  # A terminal of another session, or one the agent released, is no terminal to it.
  defp with_terminal(state, session, id, fun) do
    case state.terminals do
      %{^id => %{session: ^session, released: false} = terminal} ->
        {reply, terminal} = fun.(terminal)
        {:reply, reply, put_in(state.terminals[id], terminal)}

      _ ->
        {:reply, :unknown, state}
    end
  end

  defp change(state, id, fun) do
    case state.terminals do
      %{^id => terminal} ->
        {:noreply, state.terminals[id] |> put_in(fun.(terminal)) |> settled(id)}

      _ ->
        {:noreply, state}
    end
  end

  defp exited(%{code: nil, id: id} = terminal, code) do
    drain = Application.get_env(:hal_c2, :acp_terminal_drain_ms, @drain_ms)
    unless terminal.closed, do: Process.send_after(self(), {:drained, id}, drain)
    %{terminal | code: code}
  end

  defp exited(terminal, _code), do: terminal

  # The command has ended for the agent once it exited and its output is in.
  defp ended(%{exit: nil, closed: true, code: code} = terminal, state) when code != nil do
    signal = @signals[code]
    exit = %{"exitCode" => if(signal, do: nil, else: code), "signal" => signal}
    for request <- terminal.waits, do: tell(state, {:answer, request, exit})
    if terminal.shown, do: tell(state, {:ended, terminal.id})
    %{terminal | exit: exit, waits: []}
  end

  defp ended(terminal, _state), do: terminal

  # A released terminal nothing of which runs any more keeps only its output.
  defp settled(state, id) do
    case state.terminals do
      %{^id => %{released: true, exit: %{}, guard: nil} = terminal} ->
        for request <- terminal.releases, do: tell(state, {:answer, request, %{}})
        kept = keep([%{id: id, output: terminal.output} | state.kept])
        all_ended(%{state | terminals: Map.delete(state.terminals, id), kept: kept})

      _ ->
        all_ended(state)
    end
  end

  defp keep(kept) do
    {kept, _bytes} =
      kept
      |> Enum.take(@kept)
      |> Enum.flat_map_reduce(0, fn terminal, bytes ->
        bytes = bytes + min(terminal.output.total, terminal.output.limit)
        if bytes <= @kept_bytes, do: {[terminal], bytes}, else: {:halt, bytes}
      end)

    kept
  end

  defp all_ended(%{ending: []} = state), do: state

  defp all_ended(state) do
    if Enum.all?(state.terminals, fn {_, t} -> t.exit != nil and t.guard == nil end) do
      for from <- state.ending, do: GenServer.reply(from, :ok)
      %{state | ending: []}
    else
      state
    end
  end

  defp announce(%{shown: true, announced: false, exit: nil} = terminal) do
    Process.send_after(self(), {:show, terminal.id}, @show_ms)
    %{terminal | announced: true}
  end

  defp announce(terminal), do: terminal

  defp finish(%{guard: nil}, _grace), do: :ok
  defp finish(%{guard: guard}, grace), do: send(guard, {:finish, grace})

  # --- running a command --------------------------------------------------------------

  defp start(state, session, spec) do
    {mark, entry} = Orphans.new_mark()
    env = env(state.env, Map.get(spec, :env, []))
    path = Map.get_lazy(Map.new(env), "PATH", fn -> System.get_env("PATH", "") end)

    with argv when is_list(argv) <- argv(spec, state.shell, path),
         false <- match?({:error, _}, Orphans.available?()),
         {:ok, process} <- spawn_program(argv, env ++ [entry], spec.cwd) do
      own(state, session, spec, process, mark)
    else
      _ -> :error
    end
  end

  defp own(state, session, spec, process, mark) do
    id = "#{state.prefix}-#{state.count + 1}"
    os_pid = os_pid(process)
    group = Subprocess.program_group(os_pid, mark)
    {guard, _ref} = spawn_guard(group, mark)
    Exile.Process.close_stdin(process)
    reader = HalC2.Pump.spawn_link(__MODULE__, {:reader, self(), id, process})
    for stream <- [:stdout, :stderr], do: Exile.Process.change_pipe_owner(process, stream, reader)
    send(reader, :owned)

    # The record goes with the guard, once all the command started is gone.
    case if(os_pid, do: Orphans.track(guard, os_pid, mark), else: :ok) do
      :ok ->
        Subprocess.list(state.thread_id, os_pid)

        {:ok,
         %{
           id: id,
           session: session,
           process: process,
           os_pid: os_pid,
           guard: guard,
           output: Output.new(min(spec[:limit] || @output_bytes, @max_output_bytes)),
           # The status the program exited with, then what the agent is told of it.
           code: nil,
           exit: nil,
           closed: false,
           waits: [],
           released: false,
           releases: [],
           shown: false,
           announced: false
         }}

      # The next boot could not find it if this MC died, so it does not run.
      {:error, _reason} ->
        send(guard, {:finish, 0})
        :error
    end
  end

  defp spawn_program(argv, env, cwd) do
    argv
    |> HalC2.Subprocess.Priority.wrap()
    |> Exile.Process.start_link(stderr: :consume, env: env, cd: cwd)
  rescue
    _ -> :error
  end

  defp os_pid(process) do
    case Exile.Process.os_pid(process) do
      {:ok, os_pid} -> os_pid
      :undefined -> nil
    end
  catch
    :exit, _ -> nil
  end

  defp env(agent, extra) do
    given = Map.new(agent ++ extra, fn {name, value} -> {to_string(name), to_string(value)} end)
    Subprocess.scrubbed_env(given)
  end

  # The program is found the way the agent's own shell would find it: on the PATH it was
  # given, or from the folder the command runs in.
  defp argv(%{command: command, args: []}, true, path) do
    case :os.find_executable(~c"sh", String.to_charlist(path)) do
      false -> :error
      sh -> [to_string(sh), "-c", command]
    end
  end

  defp argv(%{command: command, args: args, cwd: cwd}, _shell, path) do
    name = if String.contains?(command, "/"), do: Path.expand(command, cwd), else: command

    case :os.find_executable(String.to_charlist(name), String.to_charlist(path)) do
      false -> :error
      found -> [to_string(found) | args]
    end
  end

  # --- the guard and the reader (`HalC2.Pump`) ------------------------------------------

  defp spawn_guard(group, mark) do
    guard = HalC2.Pump.spawn(__MODULE__, {:guard, self(), group, mark, nil})
    {guard, Process.monitor(guard)}
  end

  # Ends what the command started, once told to or once this process is gone: SIGTERM to
  # its group, SIGKILL to what is left of it at the deadline, then to what left the group.
  @doc false
  def step({:guard, owner, _group, _mark, _until} = state, :start) do
    Process.monitor(owner)
    guard(state, :infinity)
  end

  def step({:guard, owner, group, mark, until}, {:message, message}) do
    grace = with {:finish, grace} <- message, do: grace, else: (_ -> @end_ms)
    group = Subprocess.confirm_group(group)
    if until == nil, do: Subprocess.signal_group(group, :sigterm)
    # Any number is below nil, no deadline yet.
    look({:guard, owner, group, mark, min(until, now() + grace)})
  end

  def step({:guard, _, _, _, _} = state, :timeout), do: look(state)

  def step({:reader, _, _, _} = state, :start),
    do: {:receive, %{:owned => true}, :infinity, state}

  def step({:reader, _, _, process} = state, {:message, :owned}), do: read(process, state)

  def step({:reader, owner, id, _process} = state, {:called, {:ok, {stream, data}}}),
    do: {:call, {__MODULE__, :read, [owner, id, stream, IO.iodata_to_binary(data)]}, state}

  def step({:reader, _, _, process} = state, {:called, :ok}), do: read(process, state)

  # The end of both streams, or a read that failed.
  def step({:reader, owner, id, _process}, {:called, _ended}) do
    send(owner, {:closed, id})
    {:done, :ok}
  end

  @doc false
  def read(owner, id, stream, data) do
    GenServer.call(owner, {:read, id, stream, data}, :infinity)
  catch
    :exit, _ -> :gone
  end

  defp read(process, state), do: {:call, {Exile.Process, :read_any, [process]}, state}

  defp guard(state, timeout),
    do: {:receive, %{:finish => true, :DOWN => true}, timeout, state}

  defp look({:guard, _owner, group, mark, until} = state) do
    cond do
      Subprocess.group_gone?(group, now()) -> sweep(group, mark)
      now() < until -> guard(state, @look_ms)
      true -> kill(group, mark)
    end
  end

  defp kill(group, mark) do
    Subprocess.signal_group(group, :sigkill)
    Subprocess.group_gone?(group, now() + @end_ms)
    sweep(group, mark)
  end

  defp sweep(group, mark) do
    Orphans.sweep_group(nil, :any, mark, group && group.leader)
    {:done, :ok}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
