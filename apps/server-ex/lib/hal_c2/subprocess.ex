defmodule HalC2.Subprocess do
  @moduledoc """
  Line-framed subprocess I/O for a GenServer that owns an external program.

  The calling process owns the program and its stdin. A linked reader process owns
  stdout, splits it into lines and sends them to the owner as
  `{:subprocess_lines, reader, lines}`. It does not read again until the owner calls
  `ack/1`, so a flood of output backs up in the OS pipe instead of the mailbox. When
  stdout closes the owner receives `{:subprocess_eof, reader}`; the exit status then
  arrives through Exile as `{exit_ref, {:ok, status}}`.

  Stderr is discarded unless `:stderr_prefix` is given: then another reader drains
  it and sends the owner only the lines that start with the prefix, as
  `{:subprocess_stderr, reader, lines}`. The rest never leaves the reader, since an
  agent's stderr can carry credentials. `:stderr_tail` is the one exception, for a
  program whose own stderr is its error log: the reader keeps the last few KB, and
  `stderr_tail/1` hands over their end once the program has ended, whose last lines become
  the run's error, in the thread's log and wherever that error is shown. What a program
  that died on start said is the only account of why. Secrets are redacted before
  anything is cut from it (`HalC2.Acp.Stderr`), but only those it knows, so ask for the
  tail only where that is worth the chance of another in it.

  Exile stops the program when its owner exits, but not when the VM dies;
  `HalC2.Subprocess.Orphans` records each program so the next boot kills those. On Linux
  under a systemd user manager, agent programs also run in transient scopes of their own
  (`HalC2.Subprocess.Scopes`) unless `scope: false` is passed (for non-agent programs
  such as the device hub or the plugin sandbox). The same agent programs start at nice 10
  everywhere (`HalC2.Subprocess.Priority`).

  With `:durable` (a thread id), the program runs detached instead and outlives the MC
  (`HalC2.Subprocess.Durable`); `adopt/3` connects a later MC to it. What crosses
  the helper program in between is the same lines, plus the byte offset they reach
  as `{:subprocess_offset, reader, offset}` after each batch. A write never fails at
  once: one that found the program's stdin closed ends the helper, and the owner gets
  `{:subprocess_write_failed, reader, :epipe}` where it would have had the end of the
  output; later writes fail as an owned program's do.

  With `:sandbox`, the program runs in an OpenShell sandbox over an exec stream
  (`HalC2.Subprocess.Sandboxed`), with the same messages.

  With `:contain` (a `HalC2.AgentSandbox` spec), the program runs on this machine inside
  the agent sandbox, durable or not.

  The readers wait on `HalC2.Pump`, not in this module, so a hot code update loads
  this module however long they have waited: each chunk runs its newest `step/2`.
  """

  alias Exile.Process, as: Proc
  alias HalC2.Acp.Stderr
  alias HalC2.AgentSandbox.Shim
  alias HalC2.Subprocess.Durable
  alias HalC2.Subprocess.Orphans
  alias HalC2.Subprocess.Priority
  alias HalC2.Subprocess.Sandboxed
  alias HalC2.Subprocess.Scopes

  require Logger

  @enforce_keys [:proc, :reader]
  defstruct [:proc, :reader, :durable, :errors, :scope, :group, unscoped_agent: false]

  @type t :: %__MODULE__{
          proc: Proc.t() | Sandboxed.t(),
          reader: pid,
          durable: map | nil,
          errors: pid | nil,
          scope: String.t() | nil,
          group: group | nil,
          unscoped_agent: boolean
        }

  @typedoc "The process group a port program leads, from `program_group/2`."
  @type group :: %{
          id: pos_integer,
          leader: String.t() | nil,
          mark: String.t() | nil,
          seen: String.t() | nil
        }

  @threads HalC2.Subprocess.Threads
  @read_size 65_535
  # A stdout line longer than this is dropped, however it arrives: one
  # message Pi sends larger than 8 MiB never reaches its handler. An owner that cannot
  # do without a line sets `:max_line` and is told of a longer one instead.
  @max_line 8_388_608
  # A stderr line longer than this is dropped unread; prefixed lines are short.
  @max_stderr_line 65_536
  # How much of the end of stderr `:stderr_tail` keeps, and how much and how many lines of
  # it are handed over. Twice as much is kept, so a secret at the start of what is handed
  # over is still whole when it is looked for.
  @kept_bytes 8_192
  @tail_bytes 4_096
  @tail_lines 8
  # How often a durable program's status file is read while its reader cannot report it.
  @status_poll_ms 10

  @type command :: [String.t()] | (String.t() | nil -> [String.t()])

  @doc """
  Starts `cmd`. A one-argument `cmd` receives the durable directory before launch, or
  `nil` for an owned process, and returns the argv; launch files can be made there first.
  An Omarchy dispatcher that is to find the CLI that works must be named in a list.
  `:cli` is that CLI, as `HalC2.ProviderCli.starting/2` gave it when the start began.
  """
  @spec start(command, keyword) :: {:ok, t} | {:error, term}
  def start(cmd, opts \\ []) do
    {durable, opts} = Keyword.pop(opts, :durable)
    {contain, opts} = Keyword.pop(opts, :contain)
    {cli, opts} = Keyword.pop(opts, :cli)
    contain = if opts[:sandbox], do: nil, else: contain
    # Before the agent sandbox wraps the program, which shows it what is on its PATH. A
    # remote sandbox takes no `:env`.
    opts = if is_list(cmd) && !opts[:sandbox], do: finding_cli(cmd, opts, cli), else: opts
    opts = if is_binary(durable) && !opts[:sandbox], do: started_for(durable, opts), else: opts

    with {:ok, cmd, opts} <- contained(cmd, opts, contain),
         {:ok, sub} <- start(cmd, opts, durable, contain),
         do: still_open(sub, contain)
  end

  defp finding_cli(cmd, opts, cli),
    do: Keyword.put(opts, :env, HalC2.ProviderCli.env(cmd, Enum.to_list(opts[:env] || []), cli))

  # What the program starts names the thread by this, whatever the provider and however it
  # is started (`HalC2.LocalServers.Owner`).
  defp started_for(thread_id, opts) do
    entry = HalC2.LocalServers.Owner.env(thread_id)
    Keyword.update(opts, :env, [entry], &(Enum.to_list(&1 || []) ++ [entry]))
  end

  # A review that closed after its program's listener opened, before the program ran:
  # its close deletes the binding before `kill_thread/2` lists the thread's programs, so
  # either that kill finds this program or this check finds the binding gone, and ends it.
  defp still_open(sub, %{review: true, thread_id: thread_id}) do
    if HalC2.ReviewSandbox.binding(thread_id) do
      {:ok, sub}
    else
      _ = stop(sub)
      {:error, "The review's sandbox closed before its program started."}
    end
  end

  defp still_open(sub, _contain), do: {:ok, sub}

  defp start(cmd, opts, durable, contain) do
    cond do
      # In a sandbox the program gets only the sandbox's environment and directory,
      # never `:env` or `:cd` (`HalC2.Subprocess.Sandboxed`).
      sandbox = opts[:sandbox] ->
        argv = if is_function(cmd, 1), do: cmd.(nil), else: cmd
        sandbox = Map.put(sandbox, :max_line, opts[:max_line])
        HalC2.Subprocess.Sandboxed.start(argv, sandbox, self())

      # The program's record of the sandbox it runs in outlives the MC with it.
      durable && Durable.enabled?() ->
        opts =
          Keyword.put(opts, :agent_sandbox, if(contain, do: Map.get(contain, :key), else: "off"))

        start_durable(durable, cmd, with_scrubbed_env(opts))

      true ->
        with {:ok, sub} <- start_owned(cmd, opts) do
          cond do
            is_binary(durable) -> owned_by(durable, sub)
            HalC2.Plugins.Run.session_root(self()) -> owned_by(:program, sub)
            true -> :ok
          end

          {:ok, sub}
        end
    end
  end

  # The owner (this process) lists the program under its thread until it goes; a
  # provider plugin's runtime (`programs_under/1`) lists one that names none as `:program`.
  defp owned_by(thread_id, sub), do: list(thread_id, os_pid(sub), sub.scope)

  @doc false
  # The calling process lists a program it runs for a thread (`programs/1`) until it
  # takes it off (`unlist/2`) or ends.
  def list(thread_id, os_pid, scope \\ nil) do
    Registry.register(@threads, thread_id, %{pid: os_pid, scope: scope})
    HalC2.RunUse.started()
  rescue
    # An MC upgraded in place, where the registry has not started yet.
    ArgumentError -> :ok
  end

  @doc false
  def unlist(thread_id, os_pid) do
    Registry.unregister_match(@threads, thread_id, %{pid: os_pid})
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Kills every program started for `thread_id` (its `:durable` option) with SIGKILL, with
  its process group, what carries its mark and its scope (`Orphans.kill_program/1`):
  the user's Force stop. SIGKILL reaches a program the kernel stopped or throttles,
  where a closed stdin or SIGTERM waits for it to run again. `programs` are the owned
  ones `programs/1` listed before their owners were stopped, as `with_started/1` reads
  them.
  """
  def kill_thread(thread_id, programs \\ nil) do
    for %{pid: pid, scope: scope} = program <- programs || with_started(programs(thread_id)) do
      if scope, do: Scopes.stop(scope, :kill)
      if is_integer(pid), do: Orphans.kill_program(pid)
      Orphans.end_started(program[:started] || [], :sigkill)
    end

    result = Durable.kill_thread(thread_id)
    HalC2.RunUse.ended()
    result
  end

  @doc "The programs this MC owns for `thread_id`, as `%{pid, scope}`."
  def programs(thread_id) do
    for {_owner, program} <- Registry.lookup(@threads, thread_id), do: program
  rescue
    ArgumentError -> []
  end

  @doc """
  `programs` with what each has started where only its parents name it
  (`Orphans.started_by/1`): read before an owner is stopped, as a program may end with it.
  """
  def with_started(programs),
    do: for(program <- programs, do: Map.put(program, :started, Orphans.started_by(program.pid)))

  @doc "Every program this MC owns, as `{thread id or :program, %{pid, scope}}`."
  def programs do
    Registry.select(@threads, [{{:"$1", :_, :"$2"}, [], [{{:"$1", :"$2"}}]}])
  rescue
    ArgumentError -> []
  end

  @doc """
  The programs this MC owns that `root` or a process it started runs (by their
  `$ancestors` and `$callers`), as `%{pid, scope}`: a provider plugin's runtime, whose
  programs need not name their thread, for Force stop (`kill_thread/2`).
  """
  def programs_under(root) when is_pid(root) do
    for {owner, program} <-
          Registry.select(@threads, [{{:_, :"$1", :"$2"}, [], [{{:"$1", :"$2"}}]}]),
        owner == root or root in lineage(owner),
        do: program
  rescue
    ArgumentError -> []
  end

  defp lineage(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dict} ->
        List.wrap(dict[:"$ancestors"]) ++ List.wrap(dict[:"$callers"])

      nil ->
        []
    end
  end

  defp contained(cmd, opts, nil), do: {:ok, cmd, opts}

  # A review's sandbox closes with its lease (`HalC2.ReviewSandbox`): a program launched
  # after that would open its egress listener again, so it is refused instead. Its shims
  # are resolved here, where the user's mise answers for them and not the review's.
  defp contained(cmd, opts, %{review: true} = spec) do
    with {:ok, launch} <- without_shims(cmd, Enum.to_list(opts[:env] || []), spec),
         {:ok, endpoint} <- HalC2.AgentSandbox.Proxy.listen_review(spec.hosts, spec.thread_id) do
      spec = %{spec | endpoint: endpoint, readable: Enum.uniq(spec.readable ++ launch.readable)}
      contained_in(launch.argv, Keyword.put(opts, :env, launch.env), spec)
    end
  end

  # The proxy listener the program goes out through stays open while the process that
  # starts it lives (`HalC2.AgentSandbox.Proxy.listen/2`), opened again if it had closed
  # since the turn asked for it. A durable program records it, so the next MC listens
  # there again for it and lets go of the ones no program uses.
  defp contained(cmd, opts, spec) do
    spec =
      case HalC2.AgentSandbox.Proxy.listen(spec.hosts, Map.get(spec, :thread_id)) do
        {:ok, endpoint} -> %{spec | endpoint: endpoint}
        {:error, _} -> spec
      end

    contained_in(cmd, opts, spec)
  end

  defp without_shims(cmd, env, spec) do
    reviewed = [spec.workspace | spec.writable]

    with {:ok, launch} <- program(cmd, env, reviewed),
         do: {:ok, Shim.with_tools(launch, reviewed)}
  end

  defp program(cmd, env, reviewed) when is_list(cmd), do: Shim.resolve(cmd, env, reviewed)

  # Not known before the launch: one it names by a shim's path finds no configuration in
  # the review.
  defp program(cmd, env, _reviewed), do: {:ok, %{argv: cmd, env: env, readable: []}}

  # How `systemd-run --user`, which starts an agent's scope outside the sandbox, finds
  # the user manager.
  @session_bus_env ~w(XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS)

  # `HalC2.AgentSandbox.env/2` is the environment of the whole launch, `systemd-run`
  # included, and a review's blanks the session bus, without which no scope starts
  # (hal-c2/hal-c2#3631). So those blanks become an `env -u` between the scope and the
  # sandbox's driver: neither the driver nor anything in the sandbox has the variables.
  defp contained_in(cmd, opts, spec) do
    env = HalC2.AgentSandbox.env(Enum.to_list(opts[:env] || []), spec)

    {bus, launch_env} =
      Enum.split_with(env, fn {name, v} -> name in @session_bus_env and v == "" end)

    without_bus = if bus == [], do: [], else: ["env" | Enum.flat_map(bus, &["-u", elem(&1, 0)])]

    cmd = fn dir ->
      if dir,
        do: :ok = HalC2.AgentSandbox.Proxy.used_by(dir, spec.hosts, Map.get(spec, :thread_id))

      argv = if is_function(cmd, 1), do: cmd.(dir), else: cmd
      without_bus ++ spec.driver.wrap(argv, env, spec)
    end

    {:ok, cmd, Keyword.put(opts, :env, launch_env)}
  end

  defp start_durable(thread_id, cmd, opts) do
    agent? = Keyword.get(opts, :scope, true)

    cmd =
      if is_function(cmd, 1),
        do: fn dir -> cmd.(dir) |> spawn_command() |> agent_priority(agent?) end,
        else: cmd |> spawn_command() |> agent_priority(agent?)

    # Refused before launch: a durable program runs detached from the start.
    with :ok <- trackable(),
         {:ok, program} <- Durable.launch(thread_id, cmd, opts) do
      case attach(program.dir, 0, opts[:stderr_prefix], opts[:max_line]) do
        {:ok, sub} ->
          {:ok, %{sub | scope: program.scope}}

        {:error, reason} ->
          Durable.kill_dir(program.dir)
          {:error, reason}
      end
    end
  end

  @doc """
  Connects to the program a previous MC left in `dir`, reading its output from `offset`.
  `max_line` is what `:max_line` is to `start/2`.
  """
  @spec adopt(String.t(), non_neg_integer, String.t() | nil, pos_integer | nil) ::
          {:ok, t} | {:error, term}
  def adopt(dir, offset, prefix \\ nil, max_line \\ nil) do
    if Durable.attachable?(dir) do
      # The agent sandbox's listener it goes out through, if any, stays while we hold it.
      :ok = HalC2.AgentSandbox.Proxy.adopted(dir)
      attach(dir, offset, prefix, max_line)
    else
      {:error, :program_gone}
    end
  end

  defp attach(dir, offset, prefix, max_line) do
    stderr = if prefix, do: :consume, else: :disable
    {mark, entry} = HalC2.Subprocess.Orphans.new_mark()
    args = Durable.attach_args(dir, offset, prefix)

    with :ok <- trackable(),
         {:ok, proc} <- Proc.start_link(args, stderr: stderr, env: [entry]),
         :ok <- track(proc, mark, nil) do
      owner = self()
      reader = proc |> durable_reader(owner, offset, dir) |> Map.put(:max_line, max_line)
      reader = HalC2.Pump.spawn_link(__MODULE__, reader)
      :ok = Proc.change_pipe_owner(proc, :stdout, reader)
      send(reader, :owned)

      if prefix do
        errors = HalC2.Pump.spawn(__MODULE__, stderr_reader(proc, owner, prefix, nil))
        :ok = Proc.change_pipe_owner(proc, :stderr, errors)
        send(errors, :owned)
      end

      HalC2.Subprocess.Orphans.watch_durable(proc.pid, dir)
      HalC2.RunUse.started()

      {:ok,
       %__MODULE__{proc: proc, reader: reader, durable: %{dir: dir}, scope: Durable.scope(dir)}}
    end
  end

  # Environment prefixes of the MC itself (its settings and credentials, the
  # release launcher's): a spawned program never inherits their values, nor the
  # rest of what a release put there (`HalC2.Subprocess.Env`). A caller that
  # passes one of the names itself (an MCP endpoint for its bridge) still has
  # its say.
  @scrubbed_env_prefixes ~w(HAL_C2_ RELEASE_)

  defp with_scrubbed_env(opts), do: Keyword.put(opts, :env, scrubbed_env(opts[:env] || []))

  @doc false
  # The changes on top of the MC's own environment for a program given `caller`.
  def scrubbed_env(caller) do
    caller = Enum.to_list(caller)
    given = MapSet.new(Enum.map(caller, fn {name, _value} -> to_string(name) end))

    blanked =
      for {name, _value} <- System.get_env(),
          String.starts_with?(name, @scrubbed_env_prefixes),
          not MapSet.member?(given, name),
          do: {name, ""}

    HalC2.Subprocess.Env.overlay(caller ++ blanked)
  end

  defp start_owned(cmd, opts) do
    cmd = if is_function(cmd, 1), do: cmd.(nil) |> spawn_command(), else: spawn_command(cmd)
    opts = with_scrubbed_env(opts)
    {prefix, opts} = Keyword.pop(opts, :stderr_prefix)
    {tail?, opts} = Keyword.pop(opts, :stderr_tail, false)
    {scope?, opts} = Keyword.pop(opts, :scope, true)
    {max_line, opts} = Keyword.pop(opts, :max_line)
    stderr = if prefix || tail?, do: :consume, else: :disable
    {mark, entry} = HalC2.Subprocess.Orphans.new_mark()
    opts = Keyword.update(opts, :env, [entry], &(Enum.to_list(&1 || []) ++ [entry]))

    cmd = agent_priority(cmd, scope?)
    scope = if scope? and Scopes.available?(), do: Scopes.new_unit()
    cmd = if scope, do: Scopes.wrap_argv(cmd, scope), else: cmd

    with :ok <- trackable(),
         {:ok, proc} <- Proc.start_link(cmd, Keyword.put_new(opts, :stderr, stderr)),
         :ok <- track(proc, mark, scope) do
      owner = self()
      reader = proc |> stdout_reader(owner, scope) |> Map.put(:max_line, max_line)
      reader = HalC2.Pump.spawn_link(__MODULE__, reader)
      :ok = Proc.change_pipe_owner(proc, :stdout, reader)
      send(reader, :owned)

      errors =
        if prefix || tail? do
          # Unlinked: stderr closing on its own must not stop the owner. The reader
          # dies with the program, when its read fails.
          tail = if tail?, do: ""
          errors = HalC2.Pump.spawn(__MODULE__, stderr_reader(proc, owner, prefix, tail))
          :ok = Proc.change_pipe_owner(proc, :stderr, errors)
          send(errors, :owned)
          errors
        end

      {:ok,
       %__MODULE__{
         proc: proc,
         reader: reader,
         errors: errors,
         scope: scope,
         group: program_group(port_pid(proc), mark),
         unscoped_agent: scope? and scope == nil
       }}
    end
  end

  # Agent programs (all but those started with `scope: false`) start below the user's own
  # work, whatever the MC's priority (`HalC2.Subprocess.Priority`).
  defp agent_priority(cmd, true), do: Priority.wrap(cmd)
  defp agent_priority(cmd, false), do: cmd

  # Windows cannot exec a command script (`.cmd`/`.bat`, which is how npm installs
  # its shims there) directly: `cmd.exe` runs it, as every Windows launcher does.
  defp spawn_command([executable | args]) do
    os = Application.get_env(:hal_c2, :os_type, :os.type())

    if match?({:win32, _}, os) and
         String.downcase(Path.extname(executable)) in [".cmd", ".bat"],
       do: [System.find_executable("cmd.exe") || "cmd.exe", "/c", executable | args],
       else: [executable | args]
  end

  defp spawn_command(cmd), do: cmd

  # A failure to track that is already known refuses before anything is
  # started, so no program (a provider CLI, a JSON-RPC connection, the device
  # hub: every caller here) is run up just to be killed. `track/1` after
  # the start stays the check that decides, for what races past this one.
  defp trackable do
    case HalC2.Subprocess.Orphans.available?() do
      {:error, reason} -> {:error, {:untracked, reason}}
      _ -> :ok
    end
  end

  # A program the next boot could not find if this MC died does not outlive its failed
  # record. The wait is bounded: one in uninterruptible sleep takes SIGKILL only once it
  # wakes, and the caller is a session's start. A program already gone (its Exile
  # process ended, or the port has no pid) has nothing to record, as in
  # `Orphans.track/4`, though any scope it started in is still stopped so detached
  # helpers do not outlive it.
  defp track(proc, mark, scope) do
    case os_pid_of(proc) do
      {:ok, os_pid} ->
        track_pid(proc, os_pid, mark, scope)

      :gone ->
        if scope, do: Scopes.stop(scope)
        :ok

      # Exile's spawner never handed the program over: nothing ran to track or stop.
      {:spawn_failed, message} ->
        if scope, do: Scopes.stop(scope)
        {:error, {:spawn_failed, message}}

      # Not provably gone, and no pid to record it under: stop it, as a
      # failed record stops it, rather than let it run untracked.
      {:error, reason} ->
        stop_untracked(proc, nil, scope)
        {:error, {:untracked, reason}}
    end
  end

  # Only the documented gone signals read as gone: Exile answering a bare
  # `:undefined` (not an error tuple) once the port is closed, which a
  # program that exits at once can reach before this call, and a `:noproc`
  # exit once its Exile process has ended, unless that process ended on a failed
  # spawner handshake, which reads as a failed spawn (see `ended/2`). Anything
  # else — another return, a timeout exit — leaves the program possibly alive
  # with no pid read.
  defp os_pid_of(proc) do
    case Proc.os_pid(proc) do
      {:ok, os_pid} -> {:ok, os_pid}
      :undefined -> :gone
      other -> {:error, {:os_pid, other}}
    end
  catch
    :exit, reason -> ended(proc, reason)
  end

  # Exile's process ended before it answered. One whose spawner handshake failed
  # (`startup failed during await_ready`, say) ended before it ran anything: the exit
  # says so when it ended during the call, its `:DOWN` when it had already ended,
  # since that was sent before the `:noproc` the call saw.
  defp ended(proc, reason) do
    case reason do
      {{%Exile.Process.Error{} = error, _}, _call} ->
        {:spawn_failed, Exception.message(error)}

      {:noproc, _} ->
        receive do
          {:DOWN, ref, :process, _, {%Exile.Process.Error{} = error, _}}
          when ref == proc.monitor_ref ->
            {:spawn_failed, Exception.message(error)}
        after
          0 -> :gone
        end

      reason ->
        {:error, {:os_pid, {:exit, reason}}}
    end
  end

  defp track_pid(proc, os_pid, mark, scope) do
    with {:error, reason} <- HalC2.Subprocess.Orphans.track(proc.pid, os_pid, mark, scope) do
      stop_untracked(proc, os_pid, scope)
      {:error, {:untracked, reason}}
    end
  end

  # The error return hands no handle back, and some callers live on after it, so the
  # program must not: if the kill does not take, the Exile process itself is ended
  # (unlinked first, so its death does not take the caller), closing its port. That
  # only closes the program's stdin, which it may not exit on, so the program itself
  # is then checked: one still running is said to run untracked, as in the timeout
  # below. A kill that failed only because the program had already exited needs
  # neither the warning nor the port kill.
  defp stop_untracked(proc, os_pid, scope) do
    if scope, do: Scopes.stop(scope, :kill)

    with :ok <- Proc.kill(proc, :sigkill),
         {:ok, _status} <- Proc.await_exit(proc, 2_000) do
      :ok
    else
      failed ->
        if os_pid != nil and HalC2.Subprocess.Orphans.gone?(os_pid) do
          :ok
        else
          Logger.warning(
            "program #{os_pid} would run untracked, its kill gave #{inspect(failed)}; " <>
              "stopping its port process instead"
          )

          ref = Process.monitor(proc.pid)
          Process.unlink(proc.pid)
          Process.exit(proc.pid, :kill)

          receive do
            {:DOWN, ^ref, :process, _, _} ->
              cond do
                os_pid == nil ->
                  Logger.warning(
                    "a program whose pid could not be read may run untracked: " <>
                      "its port process ended, which closes its stdin"
                  )

                await_gone(os_pid) ->
                  :ok

                true ->
                  Logger.warning(
                    "program #{os_pid} runs untracked: it stayed after its port process ended"
                  )
              end
          after
            2_000 ->
              # No stray DOWN for a caller that never made this monitor.
              Process.demonitor(ref, [:flush])
              Logger.warning("program #{os_pid} runs untracked: its port process stayed")
          end
        end
    end
  catch
    # The kill or the wait itself exiting (a wedged Exile process timing out)
    # must not silence the outcome this function exists to announce: unless
    # the program is provably gone, say it may run untracked.
    :exit, reason ->
      if os_pid != nil and HalC2.Subprocess.Orphans.gone?(os_pid) do
        :ok
      else
        Logger.warning(
          "program #{os_pid} may run untracked: stopping it exited #{inspect(reason)}"
        )

        :ok
      end
  end

  # A program that does exit on its closed stdin needs a moment to, so "gone" is
  # awaited, bounded, rather than read once. Nothing signals a process other than
  # its parent that it exited, so its state is what can be read.
  defp await_gone(os_pid, tries \\ 50) do
    cond do
      HalC2.Subprocess.Orphans.gone?(os_pid) ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(10)
        await_gone(os_pid, tries - 1)
    end
  end

  @spec write_line(t, iodata) :: :ok | {:error, term}
  def write_line(%__MODULE__{proc: %Sandboxed{} = proc}, line),
    do: Sandboxed.write_line(proc, line)

  def write_line(%__MODULE__{proc: proc}, line), do: Proc.write(proc, [line, ?\n])

  @spec ack(t) :: :ok
  def ack(%__MODULE__{reader: reader}) do
    send(reader, :ack)
    :ok
  end

  @spec os_pid(t) :: pos_integer | nil
  def os_pid(%__MODULE__{durable: %{dir: dir}}) do
    # None for a program that had ended before its start time was read (`Durable.launch/3`).
    JSON.decode!(File.read!(Path.join(dir, "meta")))["pid"]
  end

  # A sandboxed program's process is the sandbox's, not this machine's.
  def os_pid(%__MODULE__{proc: %Sandboxed{}}), do: nil

  # A program that has already exited has no pid left to give.
  def os_pid(%__MODULE__{proc: proc}) do
    case Proc.os_pid(proc) do
      {:ok, pid} -> pid
      :undefined -> nil
    end
  end

  @doc "The systemd scope `sub` runs in, or `nil`."
  @spec scope(t) :: String.t() | nil
  def scope(%__MODULE__{scope: scope}), do: scope

  @doc """
  Whether an out-of-memory kill in its scope ended `sub` (`Scopes.oom_killed?/1`). Asked
  by its owner once it has ended and before `stop/2`, whose waiting stop forgets it. Each
  start gets a scope of its own, so the answer is about this program alone.
  """
  @spec oom_killed?(t) :: boolean
  def oom_killed?(%__MODULE__{scope: scope}) when is_binary(scope), do: Scopes.oom_killed?(scope)
  def oom_killed?(_sub), do: false

  @doc """
  The exit status in `message`, when it is an owned program's exit as Exile sends it to
  the owner. That can arrive before its output ends, and `stop/2` cannot get it once
  the owner has taken it from its mailbox, so an owner that receives every message
  keeps it from here.

  The program has ended, so what it left ends too, without waiting: its scope, or for
  one run without a scope, its process group, as `stop/2` ends it (`end_group/1`, which
  leaves a group that is no longer the program's). A helper it left holding its stdout
  would otherwise keep the reader going (hal-c2/hal-c2#3441).
  """
  @spec exit_status(t, term) :: {:ok, non_neg_integer} | :error
  def exit_status(
        %__MODULE__{durable: nil, proc: %Proc{exit_ref: ref}} = sub,
        {ref, {:ok, status}}
      ) do
    end_left(sub)
    HalC2.RunUse.ended()
    {:ok, status}
  end

  def exit_status(%__MODULE__{proc: %Sandboxed{exit_ref: ref}}, {ref, {:ok, status}}),
    do: {:ok, status}

  def exit_status(_sub, _message), do: :error

  # Ends, without waiting, what an owned program that has exited left: its scope, or its
  # process group, however its owner learnt of the exit (hal-c2/hal-c2#3486).
  defp end_left(%__MODULE__{scope: scope}) when is_binary(scope),
    do: Scopes.stop(scope, :no_block)

  defp end_left(%__MODULE__{group: %{id: id} = group} = sub) do
    if group_alive?(id) or Map.get(sub, :unscoped_agent),
      do:
        Task.start(fn ->
          end_group(group)
          end_moved(sub)
        end)

    :ok
  end

  defp end_left(_sub), do: :ok

  @doc """
  An owned program's exit status if it exits within `timeout`, else `:running`. For a
  program the MC keeps across its own stop, the status it reported once it ended; one
  still running has closed its stdout or failed a write, and is waited on as an owned
  one is; else `:unknown`: its output is a file, whose end says the program has ended.
  An owned program's exit ends what it left as `exit_status/2` does.
  """
  @spec exited(t, timeout) :: {:ok, non_neg_integer} | :running | :unknown
  def exited(%__MODULE__{durable: nil, proc: %Proc{exit_ref: ref}} = sub, timeout) do
    receive do
      {^ref, {:ok, _}} = exit -> exit_status(sub, exit)
    after
      timeout -> :running
    end
  end

  def exited(%__MODULE__{proc: %Sandboxed{} = proc}, timeout), do: Sandboxed.exited(proc, timeout)

  # The reader reports the status of a program that closed its stdout, but one that
  # ended at a failed write (`{:subprocess_write_failed, ...}`) has gone and never will:
  # the shim's status file is read once per poll until it comes, the shim is gone, or
  # `timeout`. The polls are counted up front, so the wait stays bounded.
  def exited(%__MODULE__{durable: %{dir: dir}, reader: reader}, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    Enum.reduce_while(0..div(timeout, @status_poll_ms), :running, fn _poll, _ ->
      case durable_exited(dir, reader, deadline) do
        :poll -> {:cont, :running}
        result -> {:halt, result}
      end
    end)
  end

  def exited(_sub, _timeout), do: :unknown

  # One poll: the status, or `:poll` when it may still come before `deadline`.
  defp durable_exited(dir, reader, deadline) do
    cond do
      status = Durable.status(dir) ->
        {:ok, status}

      Durable.running?(dir) ->
        left = max(deadline - System.monotonic_time(:millisecond), 0)

        receive do
          {:subprocess_exited, ^reader, status} when is_integer(status) -> {:ok, status}
          {:subprocess_exited, ^reader, nil} -> :unknown
        after
          min(left, @status_poll_ms) ->
            if left > @status_poll_ms, do: :poll, else: :running
        end

      # The shim writes its status before it ends, maybe since it was first read.
      status = Durable.status(dir) ->
        {:ok, status}

      true ->
        :unknown
    end
  end

  # How long the helper of a program that has ended has to pass on what it was given.
  @helper_ms 500

  @doc """
  Whether the last line written to a program the MC keeps, which has ended, certainly
  never reached it: its helper could not pass on the end of what it was given
  (`Durable.undelivered?/1`). A write to the helper is `:ok` whatever becomes of the line,
  so the helper is asked, by closing its stdin: it ends once it has passed everything on or
  failed to. For the owner, before `stop/2`, which removes the answer with the program's
  dir. `false` is no proof of the opposite: a line may wait unread in the pipe of a program
  that ended. An owned program needs no asking: the write itself fails.
  """
  @spec undelivered?(t) :: boolean
  def undelivered?(%__MODULE__{durable: %{dir: dir}, proc: %Proc{exit_ref: ref} = proc}) do
    Durable.undelivered?(dir) or
      (
        try do
          Proc.close_stdin(proc)
        catch
          :exit, _ -> :ok
        end

        receive do
          {^ref, _status} -> :ok
        after
          @helper_ms -> :ok
        end

        Durable.undelivered?(dir)
      )
  end

  def undelivered?(_sub), do: false

  @doc "Closes stdin and waits for the program to exit, escalating to signals after `timeout`."
  @spec stop(t, timeout) :: {:ok, non_neg_integer} | term
  def stop(sub, timeout \\ 2_000) do
    result = end_program(sub, timeout)
    # An MC that stops leaves the program running, and its mark to the next boot.
    if result != :detached, do: HalC2.RunUse.ended()
    result
  end

  # A program the MC keeps running across its own stop only loses its helper; any
  # other stop ends it, and it cannot hear a closed stdin (the shim holds it open).
  defp end_program(%__MODULE__{durable: %{dir: dir}} = sub, timeout) do
    # In this order: the watcher kills a program whose helper ends in a running MC, which
    # must not beat the polite signal; a program the MC keeps must not be stopped at all.
    if HalC2.Orchestration.Recovery.stopping?() do
      detach(sub)
      :detached
    else
      result = Durable.stop(dir, timeout)
      detach(sub)
      result
    end
  end

  defp end_program(%__MODULE__{proc: %Sandboxed{} = proc, reader: reader}, timeout),
    do: Sandboxed.stop(proc, reader, timeout)

  defp end_program(%__MODULE__{proc: proc, scope: scope} = sub, timeout) when is_binary(scope) do
    # The same polite window on closed stdin, then the whole scope ends: what the agent
    # left behind (which may hold its pipes open), and the agent if it is still there.
    status =
      receive do
        {ref, status} when ref == proc.exit_ref -> status
      after
        0 -> if port_pid(proc), do: close_and_wait(proc, timeout), else: taken_exit(proc)
      end

    with {:error, reason} <- Scopes.stop(scope) do
      Logger.warning("could not stop an agent's scope #{scope}: #{inspect(reason)}")
      if group = sub.group, do: Orphans.log_left(group.mark, group.leader)
    end

    if status == :none, do: stop_group(sub, 2_000), else: status
  end

  defp end_program(%__MODULE__{} = sub, timeout) do
    agent? = Map.get(sub, :unscoped_agent)
    started = if agent?, do: Orphans.started_by(port_pid(sub.proc)), else: []

    try do
      stop_group(sub, timeout)
    after
      end_moved(sub)
      Orphans.end_started(started)
    end
  end

  defp stop_group(%__MODULE__{proc: proc} = sub, timeout) do
    if port_pid(proc) do
      group = confirm_group(sub.group)

      try do
        Proc.close_stdin(proc)
        Proc.await_exit(proc, timeout)
      after
        end_group(group)
      end
    else
      taken_exit(proc)
    end
  catch
    # With no pipe left open, Exile's process ends as soon as the program does, so it
    # may be gone before it is asked. It mailed the program's exit status first, which
    # an owner that takes every message may already have (`exit_status/2`): the program
    # has ended all the same.
    :exit, reason ->
      receive do
        {ref, status} when ref == proc.exit_ref -> status
      after
        0 ->
          case reason do
            {gone, _call} when gone in [:normal, :noproc] -> :exited
            _ -> exit(reason)
          end
      end
  end

  # A program whose port has closed has exited, and Exile mailed its exit status before
  # it answered that the port was gone, or does before it answers the next call: the
  # status, or `:exited` when its owner already took it (hal-c2/hal-c2#3444). Exile's
  # wait would wait out its timeout for a status already taken, while a reader holds
  # stdout. That next call closes stdin, the pipe the owner holds, so Exile's process
  # ends once its readers do.
  defp taken_exit(proc) do
    _ = Proc.close_stdin(proc)
    exit_in_mailbox(proc)
  catch
    :exit, _ -> exit_in_mailbox(proc)
  end

  defp exit_in_mailbox(proc) do
    receive do
      {ref, status} when ref == proc.exit_ref -> status
    after
      0 -> :exited
    end
  end

  # The program's pid while its port is open, as `os_pid/1` without its exit.
  defp port_pid(proc) do
    case Proc.os_pid(proc) do
      {:ok, pid} -> pid
      :undefined -> nil
    end
  catch
    :exit, _ -> nil
  end

  # What a program left in its group once it is gone, such as a helper that ignores
  # SIGTERM, gets SIGTERM, and SIGKILL a second later (upstream #12513), as a scoped
  # program's scope ends (`Scopes.stop/1`). A group already empty costs one check, and
  # one that is no longer the program's is left alone.
  @helper_grace_ms 1_000
  @doc false
  def end_group(group) do
    if signal_group(group, :sigterm) == :ok and
         not group_gone?(group, System.monotonic_time(:millisecond) + @helper_grace_ms) do
      signal_group(group, :sigkill)
      group_gone?(group, System.monotonic_time(:millisecond) + @helper_grace_ms)
    end
  end

  # What an agent program without a scope started that then left its group, a background
  # job with job control on say: only the mark still names it (upstream #34505). A scoped
  # agent's scope held it, and a program that is no agent (`scope: false`) may leave some
  # on purpose. The key is read with a default: a live upgrade keeps handles without it.
  defp end_moved(%__MODULE__{group: %{mark: mark, leader: started}} = sub) do
    if Map.get(sub, :unscoped_agent) do
      Orphans.ask_moved(nil, mark, started)
      Orphans.sweep_group(nil, :any, mark, started)
    end

    :ok
  end

  defp end_moved(_sub), do: :ok

  @doc false
  # The process group port program `os_pid` leads, taken as it starts: every port program
  # leads its own session and group (`erl_child_setup` calls `setsid`), whose id is its
  # pid, and the helpers it starts share it unless they leave. With it goes what tells it
  # from a group that took the same id once the program was reaped and its group emptied
  # (`signal_group/2`): the leader's start time and the program's mark.
  @spec program_group(pos_integer | nil, String.t() | nil) :: group | nil
  def program_group(nil, _mark), do: nil

  def program_group(os_pid, mark) do
    now = Orphans.stamp()
    leader = Orphans.started(os_pid)
    %{id: os_pid, leader: leader, mark: mark, seen: if(leader, do: now)}
  end

  @doc false
  # `group` with `seen` now when its leader is still the program (a zombie too, which
  # holds the id as well): a member that started before then is the program's.
  def confirm_group(nil), do: nil

  def confirm_group(group) do
    now = Orphans.stamp()
    if leads?(group), do: %{group | seen: now}, else: group
  end

  @doc false
  # Signals each process of `group` (`nil`: none), only while the group is still the
  # program's (`Orphans.holds_own?/3`): `:ok`, or `:gone` for a group empty or not the
  # program's. Exile's NIFs pass the pid straight to kill(2), where a negative one names a
  # group.
  def signal_group(nil, _signal), do: :gone

  def signal_group(%{id: id} = group, signal) do
    if group_alive?(id) and
         (leads?(group) or Orphans.holds_own?(id, group.mark, group.seen)),
       do: Exile.Process.Nif.nif_kill(-id, signal),
       else: :gone
  end

  defp leads?(%{leader: nil}), do: false
  defp leads?(%{id: id, leader: started}), do: Orphans.started(id) == started

  @doc false
  # Whether the group is empty by `until` (monotonic ms). Its members are not the MC's
  # children, so nothing reports their exit: this looks every few milliseconds. A member
  # killed with SIGKILL is gone once its new parent (init or a subreaper) has reaped it.
  @look_ms 5
  def group_gone?(nil, _until), do: true

  def group_gone?(%{id: group}, until), do: group_gone?(group, until)

  def group_gone?(group, until) do
    cond do
      not group_alive?(group) ->
        true

      System.monotonic_time(:millisecond) >= until ->
        false

      true ->
        Process.sleep(@look_ms)
        group_gone?(group, until)
    end
  end

  defp group_alive?(group), do: Exile.Process.Nif.nif_is_os_pid_alive(-group)

  # Exile's spawner hands an owned program none of the port's pipes, so Exile mails its
  # exit status when it exits, whatever a helper left holding (hal-c2/hal-c2#3301).
  defp close_and_wait(proc, timeout) do
    Proc.close_stdin(proc)

    receive do
      {ref, status} when ref == proc.exit_ref -> status
    after
      timeout -> :none
    end
  catch
    :exit, _ ->
      receive do
        {ref, status} when ref == proc.exit_ref -> status
      after
        0 -> :none
      end
  end

  # Stdin closed first, so what was written still reaches the program: the helper ends
  # once it has passed that on, and its output ending ends the reader. Then the port
  # process goes, not through Exile's own stop, which exits `:kill_timeout` at its linked
  # owner when the helper is gone.
  defp detach(%__MODULE__{proc: proc, reader: reader}) do
    Process.unlink(reader)
    drained = Process.monitor(reader)

    try do
      Proc.close_stdin(proc)
    catch
      :exit, _ -> :ok
    end

    send(reader, :ack)

    receive do
      {:DOWN, ^drained, :process, _, _} -> :ok
    after
      500 ->
        Process.demonitor(drained, [:flush])
        Process.exit(reader, :kill)
    end

    ref = Process.monitor(proc.pid)
    Process.unlink(proc.pid)
    Process.exit(proc.pid, :kill)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      1_000 -> Process.demonitor(ref, [:flush])
    end
  end

  # --- readers ------------------------------------------------------------------------
  #
  # Each reader runs on `HalC2.Pump`, which waits for it, so a reader of a program
  # that is quiet for hours holds no code a hot update changes. Its state is a map
  # whose `:kind` is `:stdout`, `:durable` (counting the bytes of whole lines, so a
  # later MC reads on from there) or `:stderr`.

  @owned %{owned: true}
  @acked %{ack: true}

  @doc false
  def step(reader, :start), do: {:receive, @owned, :infinity, reader}
  def step(reader, {:message, :owned}), do: read(reader)
  def step(%{ended: true} = reader, {:message, :ack}), do: eof(reader)
  def step(%{closed: :told} = reader, {:message, :ack}), do: closed(reader)
  def step(reader, {:message, :ack}), do: read(reader)

  def step(%{kind: :stdout} = reader, {:called, {:ok, data}}) do
    case split_capped(reader.partial, IO.iodata_to_binary(data), Map.get(reader, :max_line)) do
      {:too_long, lines} ->
        too_long(reader, lines)

      {[], rest} ->
        read(%{reader | partial: rest})

      {lines, rest} ->
        send(reader.owner, {:subprocess_lines, self(), lines})
        {:receive, @acked, :infinity, %{reader | partial: rest}}
    end
  end

  # A program that closed its stdout and runs on: its output has ended, and the reader
  # stays only for its exit, which it reports as `{:subprocess_exited, reader, status}`.
  def step(%{kind: :durable, closed: true} = reader, {:called, {:ok, data}}) do
    {lines, rest} = split_lines(reader.partial, IO.iodata_to_binary(data))

    case lines |> Enum.map(&Durable.mark/1) |> Enum.find(&match?({:exit, _}, &1)) do
      {:exit, status} ->
        send(reader.owner, {:subprocess_exited, self(), status})
        if reader.dir, do: Durable.stop_scope(reader.dir, :no_block)
        {:done, :ok}

      nil ->
        read(%{reader | partial: rest})
    end
  end

  # Ends at the shim's report rather than at end of file: the output is a file, which
  # has no end while the helper follows it. The output ends earlier where it says the
  # program closed its stdout; the offset then stays where it was, so a later MC reads
  # that line again.
  def step(%{kind: :durable, partial: partial} = reader, {:called, {:ok, data}}) do
    data = IO.iodata_to_binary(data)

    case split_capped(partial, data, Map.get(reader, :max_line)) do
      {:too_long, lines} -> too_long(reader, lines)
      {lines, rest} -> durable_lines(reader, data, lines, rest)
    end
  end

  def step(%{kind: :stderr, prefix: prefix} = reader, {:called, {:ok, data}}) do
    data = IO.iodata_to_binary(data)
    {lines, rest} = if prefix, do: prefixed_lines(reader.partial, data, prefix), else: {[], ""}
    if lines != [], do: send(reader.owner, {:subprocess_stderr, self(), lines})
    read(keep_tail(%{reader | partial: rest}, data))
  end

  # The reader outlives the program's stderr until the owner asks for its end, or a
  # while has gone by and nobody will.
  def step(%{kind: :stderr, prefix: prefix} = reader, {:called, _eof_or_error}) do
    {lines, _} = if prefix, do: prefixed_lines(reader.partial, "\n", prefix), else: {[], ""}
    if lines != [], do: send(reader.owner, {:subprocess_stderr, self(), lines})

    if reader.tail,
      do: {:receive, %{stderr_tail: true, stderr_written: true}, 10_000, reader},
      else: {:done, :ok}
  end

  def step(%{kind: :stderr} = reader, {:message, {:stderr_written, from, ref}}) do
    send(from, {ref, Map.get(reader, :written, byte_size(reader.tail))})
    {:receive, %{stderr_tail: true, stderr_written: true}, 10_000, reader}
  end

  def step(%{kind: :stderr} = reader, {:message, {:stderr_tail, from, ref}}) do
    send(from, {ref, redacted(reader.tail, tail_cut?(reader))})
    {:done, :ok}
  end

  def step(%{kind: :stderr}, :timeout), do: {:done, :ok}

  def step(%{kind: :stdout} = reader, {:called, _eof_or_error}) do
    if is_binary(reader.partial) and reader.partial != "",
      do: send(reader.owner, {:subprocess_lines, self(), [reader.partial]})

    eof(reader)
  end

  def step(%{kind: :durable, closed: true}, {:called, _eof_or_error}), do: {:done, :ok}

  # The helper ends on its own when a write found the program's stdin closed: that write
  # failed, as one to a pipe would have.
  def step(%{kind: :durable, dir: dir} = reader, {:called, _eof_or_error}) when is_binary(dir) do
    if Durable.deaf?(dir) do
      send(reader.owner, {:subprocess_write_failed, self(), :epipe})
      {:done, :ok}
    else
      eof(reader)
    end
  end

  def step(%{kind: :durable} = reader, {:called, _eof_or_error}), do: eof(reader)

  defp durable_lines(%{partial: partial, offset: offset} = reader, data, lines, rest) do
    offset = offset + line_bytes(partial) + byte_size(data) - line_bytes(rest)
    {lines, marked} = Enum.split_while(lines, &(Durable.mark(&1) == nil))
    ended = Enum.any?(marked, &match?({:exit, _}, Durable.mark(&1)))
    closed = if marked != [] and not ended, do: :told, else: false
    reader = Map.merge(reader, %{partial: rest, offset: offset, ended: ended, closed: closed})

    cond do
      lines != [] ->
        send(reader.owner, {:subprocess_lines, self(), lines})
        if closed == false, do: send(reader.owner, {:subprocess_offset, self(), offset})
        {:receive, @acked, :infinity, reader}

      reader.ended ->
        eof(reader)

      closed ->
        closed(reader)

      true ->
        read(reader)
    end
  end

  defp read(%{kind: :stderr, proc: proc} = reader),
    do: {:call, {Proc, :read_stderr, [proc, @read_size]}, reader}

  defp read(%{proc: proc} = reader), do: {:call, {Proc, :read, [proc, @read_size]}, reader}

  # The owner's to act on: it stops the program, whose line cannot be passed on.
  defp too_long(reader, lines) do
    if lines != [], do: send(reader.owner, {:subprocess_lines, self(), lines})
    send(reader.owner, {:subprocess_too_long, self()})
    {:done, :ok}
  end

  defp closed(reader) do
    send(reader.owner, {:subprocess_eof, self()})
    read(%{reader | closed: true})
  end

  # The program has ended: so does what it left in its scope.
  defp eof(%{kind: :durable, ended: true, dir: dir} = reader) when is_binary(dir) do
    Durable.stop_scope(dir, :no_block)
    send(reader.owner, {:subprocess_eof, self()})
    {:done, :ok}
  end

  defp eof(%{kind: :stdout, scope: scope} = reader) when is_binary(scope) do
    Scopes.stop(scope, :no_block)
    send(reader.owner, {:subprocess_eof, self()})
    {:done, :ok}
  end

  defp eof(reader) do
    send(reader.owner, {:subprocess_eof, self()})
    {:done, :ok}
  end

  defp stdout_reader(proc, owner, scope \\ nil),
    do: %{kind: :stdout, proc: proc, owner: owner, partial: "", scope: scope}

  defp durable_reader(proc, owner, offset, dir \\ nil),
    do: %{
      kind: :durable,
      proc: proc,
      owner: owner,
      partial: "",
      offset: offset,
      ended: false,
      closed: false,
      dir: dir
    }

  defp stderr_reader(proc, owner, prefix, tail),
    do: %{kind: :stderr, proc: proc, owner: owner, prefix: prefix, partial: "", tail: tail}

  # Readers started before the Pump loop in these until their next chunk, then move to
  # the Pump. Drop them once no running MC predates it.
  @doc false
  def durable_reader_loop(proc, owner, partial, offset) do
    reader = %{durable_reader(proc, owner, offset) | partial: partial}
    HalC2.Pump.resume(__MODULE__, read(reader))
  end

  @doc false
  def reader_loop(proc, owner, partial),
    do: HalC2.Pump.resume(__MODULE__, read(%{stdout_reader(proc, owner) | partial: partial}))

  @doc false
  def stderr_loop(proc, owner, prefix, partial, tail \\ nil) do
    reader = %{stderr_reader(proc, owner, prefix, tail) | partial: partial}
    HalC2.Pump.resume(__MODULE__, read(reader))
  end

  # The bytes an unsplit rest holds, counting a dropped line's so far: with
  # them in the offset formula, the offset stays at that line's start while
  # it is skipped, so a reader resumed from a saved offset re-reads (and
  # re-drops) the whole line instead of handing up its tail.
  defp line_bytes({:skip, bytes}), do: bytes
  defp line_bytes(partial), do: byte_size(partial)

  defp keep_tail(%{tail: nil} = reader, _data), do: reader

  defp keep_tail(reader, data) do
    kept = reader.tail <> data
    size = byte_size(kept)
    reader = Map.put(reader, :written, Map.get(reader, :written, 0) + byte_size(data))

    if size > @kept_bytes do
      last = :binary.copy(binary_part(kept, size - @kept_bytes, @kept_bytes))
      Map.merge(reader, %{tail: last, tail_cut: true})
    else
      Map.merge(reader, %{tail: kept, tail_cut: tail_cut?(reader)})
    end
  end

  # Whether the program wrote more than the tail holds. A reader started before this was
  # noted kept `@tail_bytes`.
  defp tail_cut?(reader),
    do: Map.get(reader, :tail_cut, byte_size(reader.tail) >= @tail_bytes)

  defp redacted(text, true), do: Stderr.redact_end(text)
  defp redacted(text, false), do: Stderr.redact(text)

  @doc """
  The last `lines` (or `:all`) of the last 4,096 bytes a program started with
  `:stderr_tail` wrote to stderr, without control characters or blank lines and with its
  secrets redacted (`HalC2.Acp.Stderr.redact/1`), never a part of one: "" when there are
  none or it was not kept. Asked once the program has ended (its output has); a program
  still running is waited on for at most `timeout`.
  """
  @spec stderr_tail(t, timeout, pos_integer | :all) :: String.t()
  def stderr_tail(sub, timeout \\ 1_000, lines \\ @tail_lines)

  def stderr_tail(%__MODULE__{durable: %{dir: dir}}, _timeout, lines) do
    kept = Durable.stderr_tail(dir, @kept_bytes)
    kept |> redacted(byte_size(kept) >= @kept_bytes) |> last_lines(lines)
  end

  def stderr_tail(%__MODULE__{errors: errors}, timeout, lines) when is_pid(errors),
    do: errors |> ask_errors(:stderr_tail, timeout, "") |> last_lines(lines)

  def stderr_tail(_sub, _timeout, _lines), do: ""

  @doc """
  How many bytes a program started with `:stderr_tail` wrote to stderr: so far, for one
  the MC keeps running across its own stop. Any other is asked about once it has ended,
  before `stderr_tail/3`, whose answer is its reader's last.
  """
  @spec stderr_written(t, timeout) :: non_neg_integer
  def stderr_written(sub, timeout \\ 1_000)

  def stderr_written(%__MODULE__{durable: %{dir: dir}}, _timeout),
    do: Durable.stderr_counter(dir).()

  def stderr_written(%__MODULE__{errors: errors}, timeout) when is_pid(errors),
    do: ask_errors(errors, :stderr_written, timeout, 0)

  def stderr_written(_sub, _timeout), do: 0

  defp ask_errors(errors, question, timeout, unknown) do
    ref = Process.monitor(errors)
    send(errors, {question, self(), ref})

    receive do
      {^ref, answer} ->
        Process.demonitor(ref, [:flush])
        answer

      {:DOWN, ^ref, :process, _, _} ->
        unknown
    after
      timeout ->
        Process.demonitor(ref, [:flush])
        unknown
    end
  end

  # Of redacted text, as a cut or a dropped line can leave a secret nothing recognizes.
  defp last_lines(text, lines) do
    text
    |> last_bytes(lines)
    |> String.split("\n")
    |> Enum.map(&String.trim_trailing/1)
    |> Enum.reject(&(&1 == ""))
    |> then(&if lines == :all, do: &1, else: Enum.take(&1, -lines))
    |> Enum.join("\n")
  end

  # When lines are asked for, one the cut falls in goes; of the only one, just the word it
  # falls in, as it can be a sign-in address or code (`HalC2.Acp.Auth.last_words/2`). A word
  # longer than those are may be most of what was said, and shows its end.
  defp last_bytes(text, lines) when byte_size(text) > @tail_bytes do
    last = binary_part(text, byte_size(text) - @tail_bytes, @tail_bytes)
    # The rest of a character the cut fell in.
    last = String.replace_invalid(last, "")

    cond do
      lines == :all -> last
      last =~ ~r/\n\s*\S/ -> Regex.replace(~r/\A[^\n]*\n/, last, "")
      true -> Regex.replace(~r/\A\S{1,1024}\s+(?=\S)/, last, "")
    end
  end

  defp last_bytes(text, _lines), do: text

  @doc """
  Splits `partial <> data` into whole lines and keeps those that start with
  `prefix`, without a trailing `\\r`: `{lines, rest}`. A line that outgrows the
  limit is dropped, and so is the rest of it as it arrives (`rest` is then `:skip`
  until the next newline).
  """
  def prefixed_lines(partial, data, prefix) do
    case :binary.split(data, "\n", [:global]) do
      [tail] ->
        {[], grow(partial, tail)}

      [head | parts] ->
        {middle, [tail]} = Enum.split(parts, -1)
        first = if partial == :skip, do: [], else: [partial <> head]

        lines =
          for line <- first ++ middle,
              byte_size(line) <= @max_stderr_line,
              String.starts_with?(line, prefix),
              do: line |> String.trim_trailing("\r") |> :binary.copy()

        {lines, grow("", tail)}
    end
  end

  defp grow(:skip, _data), do: :skip

  defp grow(partial, data) do
    if byte_size(partial) + byte_size(data) > @max_stderr_line,
      do: :skip,
      else: :binary.copy(partial <> data)
  end

  @doc """
  Splits `partial <> data` into whole lines: `{lines, rest}`. A line longer
  than `max` bytes is dropped, and so is the rest of it as it arrives (`rest`
  is then `{:skip, bytes}` — how much of it has been seen — until the next
  newline), so one oversized message neither reaches the owner nor piles up
  in the reader. Lines are copied so a retained line never pins the whole
  read chunk.
  """
  def split_lines(partial, data, max \\ @max_line) do
    case :binary.split(data, "\n", [:global]) do
      [tail] ->
        {[], grow_line(partial, tail, max)}

      [head | parts] ->
        {middle, [tail]} = Enum.split(parts, -1)
        first = if match?({:skip, _}, partial), do: [], else: [partial <> head]

        lines =
          for line <- first ++ middle,
              line != "",
              byte_size(line) <= max,
              do: :binary.copy(line)

        {lines, grow_line("", tail, max)}
    end
  end

  @doc """
  `split_lines/3`, or with a `max` of the owner's own `{:too_long, lines}`, the whole
  lines before the first longer than that, which is not read to its end.
  """
  def split_capped(partial, data, nil), do: split_lines(partial, data)

  def split_capped(partial, data, max) do
    {lines, rest} = split_lines(partial, data, :infinity)

    case Enum.split_while(lines, &(byte_size(&1) <= max)) do
      {^lines, []} when byte_size(rest) <= max -> {lines, rest}
      {before, _} -> {:too_long, before}
    end
  end

  defp grow_line({:skip, bytes}, data, _max), do: {:skip, bytes + byte_size(data)}

  defp grow_line(partial, data, max) do
    seen = byte_size(partial) + byte_size(data)
    # Appended to in place: a copy per read would cost a long line its length squared.
    if seen > max, do: {:skip, seen}, else: partial <> data
  end
end
