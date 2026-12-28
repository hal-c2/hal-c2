defmodule HalC2.Subprocess.Durable do
  @moduledoc """
  Provider programs that outlive the MC, so the next boot connects to them again.

  Each program runs under a small `sh` shim, detached from the VM, in a private dir
  under `<state dir>/durable/`:

    * `in`, a FIFO the shim holds open for writing, so the program never reads end of
      file because an MC went away. The program is its only reader: a write the helper
      makes once the program has closed its stdin fails, and the helper leaves `deaf`
      behind it, which the MC takes for the failed write a pipe of its own gives;
    * `out`, an append-only file of the program's stdout. A file rather than a FIFO the
      MC reads because reading a FIFO consumes it: what a dying MC had read but not yet
      recorded would be gone. The program writes to the FIFO `stdout`, which the shim
      copies to `out` and which only the program holds: once the program has closed it,
      `out` says so in a line of its own, as a pipe's end of file would;
    * `err`, likewise for stderr, only when the caller asked for a prefix or its tail;
    * `status`, and a last line in `out`, once the program has ended;
    * `alive`, which the attached helper touches; a shim that sees it go stale ends
      the program, so one whose MC never comes back does not run on for good;
    * `meta`, `snapshot`: who it is, and the runtime's state as of an offset in `out`;
    * `revoked`, the MCP credentials revoked since, which a restore never hands back
      (`revoked/2`); and `mcp`, there from the start and gone once a revocation could
      not be written to `revoked`: a program without it gets no credential back.
      A revocation neither took yet, and what a restore holds back while `revoked` cannot
      be read, wait in memory (`start_link/1`). The first is also kept in the MC's own
      data dir (`durable-revoked`), so no later MC restores it either;
    * `lapsed`, the MCP credentials that lapsed since the last save, which a restore
      hands back lapsed (`lapsed/2`).

  An MC talks to the dir through an ordinary tracked Exile program, the helper
  (`attach_args/2`), so `HalC2.Subprocess` reads and writes it as any other. The MC
  dying only ends the helper.

  A runtime checkpoints (`checkpoint/4`) its state, its connection's, and the offset they
  account for. A VM that dies since the last save replays what came after it, so an
  update can repeat but none is lost; an MC stopping saves first (`leaving/2`). The
  files are not synced: a crash of the machine ends the program too. `out` is not
  trimmed, so it grows for as long as the program runs, until the idle release.

  A boot (`survivors/0`) keeps a program only if its checkpoint names the run the thread
  is on (`HalC2.Orchestration.Recovery`). Anything else is killed first, as without
  this: two programs must never work on one provider conversation (hal-c2/hal-c2#254).

  Not on Windows, which has no such FIFO, and not for programs started without
  `:durable` (probes, sign-in, the device hub).
  """

  require Logger

  alias HalC2.Subprocess.Orphans
  alias HalC2.Subprocess.Scopes

  @exit_mark "\x01hal-c2-exit "
  @closed_mark "\x01hal-c2-closed"
  # How long a program waits for an MC, in minutes.
  @wait_minutes 10
  @save_ms 100
  @pending {__MODULE__, :pending}
  @timer {__MODULE__, :timer}
  @last {__MODULE__, :last}
  @mcp {__MODULE__, :mcp}
  # By program dir, what its files have not taken yet: `{dir, {:held, credential}}` for a
  # credential restored while the dir's revocations could not be read, handed to no one
  # until a restore can read them, `{dir, {:unsaved, token}}` for a revocation neither
  # of its files took (`revoked/2`), and `{dir, {:revoked, token}}` for one its runtime
  # has not saved since. `{:ledger, :loaded}` once the ledger is read into it.
  @memory __MODULE__.Memory
  # The `:unsaved` revocations, one `<dir name> <token>` line each, in the MC's data dir:
  # what a program dir refused outlives this process and this MC.
  @ledger "durable-revoked"
  # Bumped when the snapshot's outer shape changes; an older one is not adopted.
  @format 1
  @runtimes [
    HalC2.Codex.ThreadRuntime,
    HalC2.Claude.ThreadRuntime,
    HalC2.Acp.ThreadRuntime,
    HalC2.Pi.ThreadRuntime,
    HalC2.Muse.ThreadRuntime
  ]

  # In the foreground, because `sh` starts a background job with SIGINT and SIGQUIT
  # ignored and it could not undo that: whatever the program runs would inherit it. The
  # shim leads the program's process group (`detach/4`), so the watcher signals both.
  # It needs two stale looks in a row: a machine waking from sleep can run the watcher
  # before the helper has touched `alive`. It is in the group it signals, so it ignores
  # TERM to live to send the KILL, and only KILL stops it. When running inside a Linux
  # systemd user scope (`$4`), the watcher ends the whole scope (`cgroup.kill`) so
  # detached helpers in sessions of their own end with it. The watcher reads its interval
  # and the shim then unsets it, so the program never inherits it (an MC started under
  # one would pass it on). Assigning a variable that came in exported changes it for the
  # program, so the shim assigns none: it keeps the pids it needs in front of its
  # arguments (`set --`), and the program's subshell shifts them all away.
  # A program that ends on the watcher's TERM must not take the watcher with it before
  # it has ended the scope: the watcher marks `stale` first, and the shim then leaves it
  # to finish (it kills the shim's group last) instead of killing it. The same goes for
  # one whose dir is gone, which cannot be marked: `touch`, because a redirection that
  # fails on `:` ends a shell, and the watcher with it.
  # `kill -s`, because dash reads `kill -TERM -- -1` as a bad pid.
  #
  # The program alone reads `in` and writes `stdout`: both are opened in its subshell,
  # after the fork. Until it has `in` open, a reader the shim started holds it, so a
  # helper's early write waits in the FIFO rather than failing. The copier of `stdout`
  # outlives the polite signals, so a program writing as it stops gets no SIGPIPE; the
  # shim waits a second at most for it after the program, so the end of the output comes
  # before its report even when what the program left behind holds `stdout` open. A
  # polite signal cuts that wait short, then the shim ignores the rest, as does what it
  # runs to report, so a stop that comes as the output ends still gets the status.
  @shim ~S"""
  exec </dev/null >/dev/null 2>&1
  exec 3<>"$1/in" 4>"$1/in"
  touch "$1/alive"
  trap : TERM INT HUP
  (
    dir=$1; wait_minutes=$2; scope=$4; scope_killer=$5; shim=$$; look=${HAL_C2_DURABLE_LOOK:-30}
    trap '' TERM
    stale=0
    while sleep "$look"; do
      if [ -z "$(find "$dir/alive" -mmin -"$wait_minutes" 2>/dev/null)" ]; then
        stale=$((stale + 1))
      else
        stale=0
      fi
      if [ "$stale" -ge 2 ]; then
        touch "$dir/stale" 2>/dev/null
        kill -s TERM -- "-$shim" 2>/dev/null
        sleep 5
        if [ -n "$scope" ]; then
          cg=$(awk -F: '$1=="0"{print $3}' /proc/self/cgroup 2>/dev/null)
          case "$cg" in
            */"$scope")
              if [ -w "/sys/fs/cgroup$cg/cgroup.kill" ]; then
                printf 1 > "/sys/fs/cgroup$cg/cgroup.kill" 2>/dev/null
              fi
              ;;
          esac
          if [ -n "$scope_killer" ]; then
            "$scope_killer" "$scope" 2>/dev/null
          else
            systemctl --user kill --signal=SIGKILL "$scope" 2>/dev/null
          fi
        fi
        kill -s KILL -- "-$shim" 2>/dev/null
        exit 0
      fi
    done
  ) 3<&- 4>&- &
  unset HAL_C2_DURABLE_LOOK
  set -- "$!" "$@"
  (
    trap '' TERM INT HUP
    cat
    printf '\n\001hal-c2-closed\n'
  ) <"$2/stdout" >>"$2/out" 3<&- 4>&- &
  set -- "$!" "$@"
  sleep 2147483647 <&3 3<&- 4>&- &
  exec 3<&-
  ( kill -s KILL "$!"; shift 7; exec "$@" ) <"$3/in" >"$3/stdout" 2>>"$5" 4>&-
  set -- "$?" "$3" "$2" "$1"
  ( sleep 1; kill -s TERM "$$" ) &
  wait "$4"
  trap '' TERM INT HUP
  kill -s KILL "$!" 2>/dev/null
  [ ! -d "$2" ] || [ -e "$2/stale" ] || kill -s KILL "$3" 2>/dev/null
  printf '%s' "$1" >"$2/status.tmp"
  mv "$2/status.tmp" "$2/status"
  printf '\n\001hal-c2-exit %s\n' "$1" >>"$2/out"
  """

  # `in` opened for writing only, so a program that closed its stdin fails the write.
  # Once the shim has touched `alive` it has a reader on `in`, and a helper opens it
  # without waiting (a read-write open first); before that it waits for one, which a
  # shim that never gets that far leaves to the beat. A shim gone without its report (a
  # kill of its whole group) gets one written here, so what is left of the output is
  # still read to its end, however much that is. Stderr is read from its start by a
  # helper that reads the output from its start too: a program the spawner could not
  # exec has written its line before any helper attached. A shim that had ended before
  # its start time was read comes with no pid (`launch/3`): it may be another's by now.
  # `deaf` holds how `cat` failed, which says whether the pipe refused it (`undelivered?/1`).
  @helper ~S"""
  dir=$1; offset=$2; prefix=$3; shim=$4; ready=
  if [ -e "$dir/alive" ]; then ready=1; fi
  tail -c +"$((offset + 1))" -f "$dir/out" &
  out=$!
  err=
  if [ -n "$prefix" ]; then
    from=0
    if [ "$offset" = 0 ]; then from=+1; fi
    tail -n "$from" -f "$dir/err" >&2 &
    err=$!
  fi
  (
    while [ -n "$shim" ] && kill -0 "$shim" 2>/dev/null; do
      touch "$dir/alive"
      sleep 2
    done
    if [ ! -e "$dir/status" ]; then
      printf '\n\001hal-c2-exit 137\n' >>"$dir/out"
    fi
    if [ -p "$dir/in" ]; then : <>"$dir/in"; fi
  ) </dev/null >/dev/null 2>&1 &
  beat=$!
  if [ -n "$ready" ]; then exec 4<>"$dir/in"; fi
  exec 3>"$dir/in" 4<&-
  cat >&3 || printf '%s' "$?" >"$dir/deaf"
  kill "$out" $err "$beat" 2>/dev/null
  """

  @doc """
  Owns what program dirs have not taken yet (`revoked/2`). Started before the runtimes,
  so it is still there for the saves they make on the way down. It starts from the
  revocations the ledger holds, so neither its restart nor the MC's loses them, and
  writes the ledger, one change at a time. Until it has read the ledger, no restore
  hands a credential back (`restored/4`).
  """
  def start_link(_opts \\ []) do
    Agent.start_link(
      fn ->
        table = :ets.new(@memory, [:named_table, :public, :bag])
        load_ledger()
        table
      end,
      name: __MODULE__
    )
  end

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  # `:os_type` stands in for the system in tests, as elsewhere.
  @doc "Whether a program may be started durable here."
  def enabled?,
    do:
      Application.get_env(:hal_c2, :durable_programs, true) and
        not match?({:win32, _}, Application.get_env(:hal_c2, :os_type, :os.type()))

  @doc "Where the programs' dirs live."
  def root, do: Path.join(HalC2.Paths.state_dir(), "durable")

  @doc """
  Starts `cmd` detached for `thread_id`, and returns `{:ok, %{dir, pid, started, group}}`.
  A one-argument `cmd` receives the new durable directory before the program starts, so
  launch files can live and be removed with it. `opts`: `:cd`, `:env`, `:scope`, and
  `:agent_sandbox`, the agent sandbox key (or `"off"`) the program starts in, which the
  next MC reads back (`sandboxes/0`).

  A program that ended before its start time could be read is a program all the same,
  with `pid` and `started` nil: its dir holds what it wrote and its status, as any that
  ended early, and its pid, which another process may have by now, is on no record and
  is never signalled. One still running whose start time cannot be read is stopped:
  `{:error, :no_start_time}`.
  """
  def launch(thread_id, cmd, opts) do
    dir = new_dir(thread_id)
    {mark, entry} = Orphans.new_mark()
    opts = Keyword.update(opts, :env, [entry], &(Enum.to_list(&1 || []) ++ [entry]))
    scope = if Keyword.get(opts, :scope, true) and Scopes.available?(), do: Scopes.new_unit()
    # Nothing the program leaves is older, whatever becomes of its own start time.
    since = Orphans.stamp()

    try do
      with :ok <- make_dir(dir),
           :ok <- touch_files(dir),
           cmd = command(cmd, dir),
           {:ok, {group, pid}} <- detach(dir, cmd, opts, scope),
           :ok <- spawned(pid) do
        meta = %{
          "thread" => thread_id,
          "started" => since,
          "group" => group,
          "mark" => mark,
          "created" => now()
        }

        meta = if scope, do: Map.put(meta, "scope", scope), else: meta

        meta =
          if sandbox = opts[:agent_sandbox],
            do: Map.put(meta, "agentSandbox", sandbox),
            else: meta

        program = %{dir: dir, pid: nil, started: nil, group: group, scope: scope}

        # One that reported its end has ended, whatever can be read of its pid.
        time =
          with :unknown <- Orphans.start_time(pid),
               do: if(status(dir), do: :gone, else: :unknown)

        case time do
          {:ok, started} ->
            write_meta(dir, Map.merge(meta, %{"pid" => pid, "started" => started}))
            {:ok, %{program | pid: pid, started: started}}

          :gone ->
            write_meta(dir, meta)
            {:ok, program}

          :unknown ->
            write_meta(dir, meta)
            refuse(dir)
            {:error, :no_start_time}
        end
      else
        {:error, reason} ->
          if scope, do: Scopes.stop(scope, :kill)
          File.rm_rf(dir)
          {:error, reason}
      end
    rescue
      e ->
        if scope, do: Scopes.stop(scope, :kill)
        remove(dir)
        {:error, {:durable, Exception.message(e)}}
    end
  end

  defp write_meta(dir, meta), do: File.write!(Path.join(dir, "meta"), JSON.encode!(meta))

  # Ends a program that cannot be named by its start time: its scope, and what carries its
  # mark. The shim's watcher ends one whose mark cannot be read either, once its dir is
  # gone. A dir whose scope could not be stopped stays, as in `kill_dir/1`. `dir` is the
  # one `launch/3` made, never a caller's path.
  # sobelow_skip ["Traversal.FileModule"]
  defp refuse(dir) do
    with :ok <- kill_dir(dir),
         true <- File.exists?(dir) do
      File.rm_rf(dir)
      HalC2.AgentSandbox.Proxy.durable_gone()
    end
  end

  # Tests hold a launch here, between the program's start and the read of its start time.
  defp spawned(pid) do
    if hook = Application.get_env(:hal_c2, :durable_spawned_hook), do: hook.(pid)
    :ok
  end

  @doc "Where a new program of `thread_id` runs: a fresh dir under `root/0`, not yet made."
  def new_dir(thread_id),
    do: Path.join(root(), "#{hash(thread_id)}-#{System.unique_integer([:positive])}-#{now()}")

  defp command(cmd, dir) when is_function(cmd, 1), do: cmd.(dir)
  defp command(cmd, _dir), do: cmd

  defp make_dir(dir) do
    HalC2.Paths.mkdir_private!(root())
    HalC2.Paths.mkdir_private!(dir)
    :ok
  end

  defp touch_files(dir) do
    with {_, 0} <- shell("mkfifo", [Path.join(dir, "in"), Path.join(dir, "stdout")]),
         :ok <- File.touch(Path.join(dir, "out")),
         :ok <- File.touch(Path.join(dir, "err")),
         :ok <- File.touch(Path.join(dir, "mcp")) do
      :ok
    else
      other -> {:error, {:durable, other}}
    end
  end

  # A port rather than Exile: erl_child_setup makes the program the leader of a session of
  # its own and leaves it running when the port closes or the VM goes, and it gets no
  # background job's ignored signals. The shim lets go of the port's pipes first thing.
  defp detach(dir, cmd, opts, scope) do
    # Kept stderr grows for the session's life, as `out` does with far more, and goes
    # with the dir when the session stops; only its end is ever read.
    err =
      if opts[:stderr_prefix] || opts[:stderr_tail],
        do: Path.join(dir, "err"),
        else: "/dev/null"

    sh = System.find_executable("sh")
    scope_killer = if scope, do: Scopes.watcher_killer(), else: ""

    shim_argv = [
      sh,
      "-c",
      @shim,
      "shim",
      dir,
      "#{@wait_minutes}",
      err,
      scope || "",
      scope_killer | cmd
    ]

    # The shim lets go of the MC's stderr, but what starts the scope around it writes
    # there first: kept with the program's, or a scope that could not start would leave
    # no word of why (hal-c2/hal-c2#3631).
    [executable | args] =
      if scope,
        do: [sh, "-c", ~S(exec 2>>"$0"; exec "$@"), err | Scopes.wrap_argv(shim_argv, scope)],
        else: shim_argv

    look = Application.get_env(:hal_c2, :durable_look_seconds, 30)

    # The shim's own interval is the only one: `Subprocess.start/2` blanks every
    # `HAL_C2_*` name of the MC's environment, and a blank after the real value wins.
    caller =
      for {key, _} = entry <- opts[:env] || [], to_string(key) != "HAL_C2_DURABLE_LOOK", do: entry

    env =
      for {key, value} <- [{"HAL_C2_DURABLE_LOOK", "#{look}"} | caller],
          do: {to_charlist(key), to_charlist(value)}

    cd = if opts[:cd], do: [cd: to_charlist(opts[:cd])], else: []
    settings = [:binary, :exit_status, :hide, {:args, args}, {:env, env}] ++ cd
    {runner, ref} = spawn_monitor(fn -> exit(open(executable, settings)) end)

    receive do
      {:DOWN, ^ref, :process, ^runner, {:spawned, pid}} when is_integer(pid) -> {:ok, {pid, pid}}
      {:DOWN, ^ref, :process, ^runner, reason} -> {:error, {:durable, reason}}
    end
  end

  # Caught here: raised, a port that could not be opened has the program's whole argv
  # and environment in its stacktrace, which the VM logs and the failed turn would show.
  defp open(executable, settings) do
    port = Port.open({:spawn_executable, executable}, settings)
    {:os_pid, pid} = Port.info(port, :os_pid)
    {:spawned, pid}
  rescue
    error -> with %ErlangError{original: reason} <- error, do: reason, else: (%name{} -> name)
  end

  @doc "The argv of the helper that connects an MC to `dir` from byte `offset` of its output."
  def attach_args(dir, offset, prefix \\ nil) do
    shim = (meta(dir) || %{"pid" => 0})["pid"]
    ["sh", "-c", @helper, "helper", dir, "#{offset}", prefix || "", "#{shim}"]
  end

  @doc """
  What a line of output reports, if it is the shim's: `{:exit, status}` once the program
  ended (`status` nil when unreadable), `:closed` once it closed its stdout, else nil.
  """
  def mark(@exit_mark <> status) do
    case Integer.parse(status) do
      {status, _} -> {:exit, status}
      :error -> {:exit, nil}
    end
  end

  def mark(@closed_mark), do: :closed
  def mark(_line), do: nil

  @doc "Whether a helper of `dir` found the program's stdin closed when it wrote to it."
  def deaf?(dir), do: File.exists?(Path.join(dir, "deaf"))

  @doc """
  Whether a helper of `dir` failed to pass on the end of what it was given, because
  nothing read `in` any more: `cat` ended by SIGPIPE (141) or on the failed write (1). The
  program is the only reader, so one that goes once never comes back. A `cat` ended any
  other way, and the empty `deaf` an earlier release's helper leaves, say nothing of it.
  """
  # Reads only the fixed `deaf` name in a program dir the MC made.
  # sobelow_skip ["Traversal.FileModule"]
  def undelivered?(dir), do: File.read(Path.join(dir, "deaf")) in [{:ok, "1"}, {:ok, "141"}]

  @doc """
  A runtime heard a checkpoint from its connection or session; returns its state. What
  was just sent to the program is saved at once, or a reply to it could not be told
  apart after a restart. Output is saved at most every #{@save_ms} ms: a stale save only
  replays more output, and a long turn's state is too big to write for every batch.
  Saving runs `flush` first, and a later flush that writes saves again (`flushed/2`), so
  the state saved holds no text the log has for longer than that interval.
  """
  def checkpoint(checkpoint, runtime, state, flush) do
    Process.put(@pending, {checkpoint, runtime})
    Process.put(@last, {checkpoint, runtime})

    cond do
      checkpoint[:wrote] ->
        save_pending(state, flush)

      Process.get(@timer) ->
        state

      true ->
        Process.put(@timer, Process.send_after(self(), :durable_save, @save_ms))
        state
    end
  end

  @doc "The timer of `checkpoint/4` fired: `:durable_save`."
  def save_due(state, flush) do
    Process.delete(@timer)
    save_pending(state, flush)
  end

  @doc """
  A runtime's flush timer ran, from state `before` to `state`: text it wrote is in the
  log but still in the last save, so another save is due. Returns `state`.
  """
  def flushed(before, state) do
    with true <- before.buffer != state.buffer,
         {_checkpoint, _runtime} = last <- Process.get(@last) do
      Process.put(@pending, last)

      unless Process.get(@timer),
        do: Process.put(@timer, Process.send_after(self(), :durable_save, @save_ms))
    end

    state
  end

  @doc "A runtime is stopping: with the MC, what it has is saved as it stands."
  def leaving(state, flush) do
    if HalC2.Orchestration.Recovery.stopping?() do
      if last = Process.get(@last), do: Process.put(@pending, last)
      save_pending(state, flush)
    else
      state
    end
  catch
    _, _ -> state
  end

  defp save_pending(state, flush) do
    case Process.delete(@pending) do
      {checkpoint, runtime} = pending ->
        Process.put(@last, pending)
        state = flush.(state)
        save(checkpoint, runtime, state)
        state

      nil ->
        state
    end
  end

  defp save(%{dir: dir} = checkpoint, runtime, state) do
    # The MC stops `HalC2.Mcp` after the runtimes that save here as it goes, but a
    # runtime can still save after its table went (a release upgrade restarting the
    # server, a stop of its heir): the credentials this program was given are kept
    # from its last save then, or the next MC would refuse its every HAL-C2 tool call (#840).
    # One revoked since is kept from the next MC by `revoked/2`, and from this save by
    # `record/1`, so a `revoked` the next MC cannot read holds it back from no one. Only
    # this program's own save counts: one before a relaunch may hold a credential
    # rotated away. Nor one from before this module's memory last started, which no
    # longer knows what was revoked since.
    revoked = record(dir)
    generation = generation()

    live =
      case {HalC2.Mcp.credentials(state.thread_id), Process.get(@mcp)} do
        {nil, {^dir, kept, ^generation}} -> kept
        # Kept by the code before a release upgrade, which leaves the memory running.
        {nil, {^dir, kept}} -> kept
        {nil, _other} -> []
        {credentials, _} -> credentials
      end
      |> Enum.reject(fn {token, _caller, _at} -> MapSet.member?(revoked, token) end)

    Process.put(@mcp, {dir, live, generation})
    mcp = live ++ remembered(dir, :held)

    snapshot = %{
      format: @format,
      dir: dir,
      runtime: runtime,
      state: state,
      offset: checkpoint.offset,
      channel: checkpoint.channel,
      mcp: mcp
    }

    path = Path.join(dir, "snapshot")
    tmp = path <> ".tmp"

    with :ok <- File.write(tmp, :erlang.term_to_binary(snapshot)),
         do: File.rename(tmp, path)

    :ok
  end

  @doc """
  A runtime's saved state ready to run on `channel`, the process now holding its
  program: what timers it held are gone, so what they guarded runs now, but for a
  provider retry's deadline, which starts again.
  """
  def restored(state, field, channel, snapshot) do
    {mcp, held} = snapshot.mcp |> still_lapsed(snapshot.dir) |> unrevoked(snapshot.dir)
    HalC2.Mcp.restore(mcp)
    Process.put(@mcp, {snapshot.dir, mcp, generation()})
    hold(snapshot.dir, held)

    if turn = state[:turn],
      do: HalC2.Orchestration.TurnWatch.claim(state.thread_id, turn.ids.run)

    # A program gone quiet sends no checkpoint, and this flush may write what the save
    # holds: `flushed/2` and `leaving/2` need the checkpoint this state came from.
    checkpoint = %{dir: snapshot.dir, offset: snapshot.offset, channel: snapshot.channel}
    Process.put(@last, {checkpoint, snapshot.runtime})
    send(self(), :flush)

    # `text_at` and `heard_at` are the old VM's monotonic time, which means nothing here:
    # kept, they would hold back every paragraph until this VM had been up as long as that
    # one.
    state
    |> Map.put(field, channel)
    |> Map.put(:flush_timer, nil)
    |> Map.drop([:text_at, :heard_at])
    |> HalC2.Orchestration.TurnWriter.rearm_retry()
  end

  @doc """
  `HalC2.Mcp` revoked `tokens` of `thread_id`: none is restored with its programs
  (`restored/4`). The save a program's credentials are restored from can predate the
  revocation, so the revocation is kept on disk beside it, where no shutdown order can
  lose it; the runtime's next save leaves the tokens out too (`save/3`). A dir the
  tokens cannot be written to loses its `mcp` instead, which a full disk still allows:
  its program is then restored with no credential at all, as before #840, never a
  revoked one.

  The credentials a program's dir holds back (`restored/4`) are unknown to `HalC2.Mcp`,
  so any revocation of the thread revokes them too. A dir that takes neither write (a
  read-only disk) keeps the revocation in memory and in the MC's ledger, where every
  restore, in this MC or a later one, finds it, and `save/3` writes it once it can and
  leaves its tokens out of every save until then: `{:error, reason}`. A ledger that
  cannot be written either ends the program, so nothing is left to restore.
  """
  def revoked(thread_id, tokens) do
    held = held(thread_id)

    if tokens == [] and held == [] do
      :ok
    else
      results =
        for dir <- thread_dirs(thread_id) do
          hold(dir, [])
          tokens = tokens ++ for({^dir, {token, _caller, _at}} <- held, do: token)
          # Out of the runtime's next save as well, which may keep what the one before it
          # held (`save/3`), whatever becomes of `revoked` since.
          remember(dir, for(token <- tokens, do: {:revoked, token}))

          case tombstone(dir, tokens) do
            :ok ->
              :ok

            {:dropped, reason} ->
              Logger.error(
                "durable #{dir}: revocation not saved (#{inspect(reason)}), " <>
                  "its program keeps no MCP credential"
              )

            {:error, reason} ->
              Logger.error(
                "durable #{dir}: revocation not saved nor MCP credentials dropped " <>
                  "(#{inspect(reason)}), it waits for the program's next save"
              )

              unsaved(dir, tokens)
              {:error, reason}
          end
        end

      Enum.find(results, :ok, &match?({:error, _}, &1))
    end
  end

  @doc """
  `HalC2.Mcp` let `token` of `thread_id` lapse. An idle program saves nothing, so its last
  save still holds the credential as a live one: the lapse is kept beside it, and a
  restore hands it back lapsed instead of with a new idle day. `unlapsed/2` once a run
  has it answer again.
  """
  # Writes only the fixed `lapsed` name in a program dir the MC made.
  # sobelow_skip ["Traversal.FileModule"]
  def lapsed(thread_id, token) do
    for dir <- thread_dirs(thread_id),
        {:error, reason} <- [File.write(Path.join(dir, "lapsed"), [token, ?\n], [:append])] do
      Logger.warning(
        "durable #{dir}: lapse not saved (#{inspect(reason)}), " <>
          "a crash of the MC would give its MCP credential another idle day"
      )
    end

    :ok
  end

  @doc "The lapsed credential `token` of `thread_id` answers again (`lapsed/2`)."
  # Rewrites only the fixed `lapsed` name in a program dir the MC made.
  # sobelow_skip ["Traversal.FileModule"]
  def unlapsed(thread_id, token) do
    for dir <- thread_dirs(thread_id),
        path = Path.join(dir, "lapsed"),
        {:ok, text} <- [File.read(path)],
        {:error, reason} <- [File.write(path, String.replace(text, token <> "\n", ""))] do
      Logger.warning(
        "durable #{dir}: lapse not cleared (#{inspect(reason)}), after a crash of the MC " <>
          "its MCP credential is refused until the thread's next run"
      )
    end

    :ok
  end

  # Reads only the fixed `lapsed` name in a program dir the MC made.
  # sobelow_skip ["Traversal.FileModule"]
  defp still_lapsed(credentials, dir) do
    case File.read(Path.join(dir, "lapsed")) do
      {:ok, text} ->
        lapsed = String.split(text, "\n", trim: true)

        for {token, caller, last_alive} <- credentials,
            do: {token, caller, if(token in lapsed, do: :lapsed, else: last_alive)}

      {:error, _} ->
        credentials
    end
  end

  @doc "The folders of `thread_id`'s durable programs, which hold what they printed."
  @spec folders(String.t()) :: [String.t()]
  def folders(thread_id), do: thread_dirs(thread_id)

  defp thread_dirs(thread_id) do
    prefix = hash(thread_id) <> "-"
    Enum.filter(dirs(), &String.starts_with?(Path.basename(&1), prefix))
  end

  # A revocation a program dir refused, kept where the MC itself keeps its data: the MC
  # cannot run without writing there, so nothing short of that loses it. If even that
  # fails, the program ends, so nothing is left to restore it to. Writes only the
  # MC's fixed ledger file in its own data dir.
  # sobelow_skip ["Traversal.FileModule"]
  defp unsaved(dir, tokens) do
    remember(dir, for(token <- tokens, do: {:unsaved, token}))
    # Led by a newline too, so a line a crash tore off mid-append ends there and takes
    # none of these with it; the readers skip the empty lines this leaves.
    lines = for token <- tokens, do: [?\n, Path.basename(dir), ?\s, token, ?\n]

    case in_ledger(fn ->
           with :ok <- File.mkdir_p(HalC2.Paths.data_dir()),
                do: File.write(ledger(), lines, [:append])
         end) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "durable #{dir}: revocation not saved in #{ledger()} either " <>
            "(#{inspect(reason)}), its program ends"
        )

        end_program(dir)
    end
  end

  # Kills the program of `dir` and its scope, and leaves the dir: one on a read-only
  # disk could not be removed anyway, and a program gone is never attached again.
  defp end_program(dir) do
    stop_recorded_scope(dir, :kill)

    case meta(dir) do
      %{"group" => group} when is_integer(group) -> if running?(dir), do: signal("-KILL", group)
      _ -> :ok
    end
  end

  defp ledger, do: Path.join(HalC2.Paths.data_dir(), @ledger)

  # Runs `fun` in this module's process, so no two changes to the ledger interleave.
  defp in_ledger(fun) do
    Agent.get(__MODULE__, fn _table -> fun.() end)
  catch
    :exit, reason -> {:error, {:durable, reason}}
  end

  # Fills the memory with the revocations the ledger holds, and drops the lines whose
  # dir is gone. One it cannot read holds back every restore (`unrevoked/2`).
  # sobelow_skip ["Traversal.FileModule"]
  defp load_ledger do
    case File.read(ledger()) do
      {:ok, text} ->
        entries =
          for line <- String.split(text, "\n", trim: true),
              [name, token] <- [String.split(line, " ", parts: 2)],
              do: {Path.join(root(), name), token}

        # Only a dir known gone: one that cannot be looked at now may still be restored.
        {gone, kept} =
          Enum.split_with(entries, fn {dir, _token} -> File.stat(dir) == {:error, :enoent} end)

        :ets.insert(@memory, for({dir, token} <- kept, do: {dir, {:unsaved, token}}))
        if gone != [], do: rewrite_ledger(kept)
        :ets.insert(@memory, {:ledger, :loaded})

      {:error, :enoent} ->
        :ets.insert(@memory, {:ledger, :loaded})

      {:error, reason} ->
        Logger.error(
          "durable: #{ledger()} unreadable (#{inspect(reason)}), " <>
            "no program's MCP credentials are restored"
        )

        :ok
    end
  end

  # The ledger less `dir`'s lines for `tokens` (`:all` of them): they are on its own
  # disk now, or it is gone. A line that stays only keeps its token revoked.
  # Reads only the MC's fixed ledger file in its own data dir.
  # sobelow_skip ["Traversal.FileModule"]
  defp unledger(dir, tokens) do
    in_ledger(fn ->
      with {:ok, text} <- File.read(ledger()) do
        name = Path.basename(dir)

        # A line torn by a crash mid-append is dropped, as `load_ledger/0` drops it.
        kept =
          for line <- String.split(text, "\n", trim: true),
              [line_name, token] <- [String.split(line, " ", parts: 2)],
              line_name != name or not (tokens == :all or token in tokens),
              do: {Path.join(root(), line_name), token}

        rewrite_ledger(kept)
      end
    end)
  end

  # Both clauses touch only the MC's fixed ledger file in its own data dir.
  # sobelow_skip ["Traversal.FileModule"]
  defp rewrite_ledger([]), do: File.rm(ledger())

  # sobelow_skip ["Traversal.FileModule"]
  defp rewrite_ledger(entries) do
    tmp = ledger() <> ".tmp"
    lines = for {dir, token} <- entries, do: [Path.basename(dir), ?\s, token, ?\n]
    with :ok <- File.write(tmp, lines), do: File.rename(tmp, ledger())
  end

  # Records the revocation of `tokens` in `dir`: in `revoked`, or else by dropping `mcp`.
  # Writes only those fixed names in the MC's own program dirs.
  # sobelow_skip ["Traversal.FileModule"]
  defp tombstone(dir, tokens) do
    with {:error, reason} <-
           File.write(Path.join(dir, "revoked"), Enum.map(tokens, &[&1, ?\n]), [:append]) do
      case File.rm(Path.join(dir, "mcp")) do
        :ok -> {:dropped, reason}
        {:error, :enoent} -> {:dropped, reason}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # Records the revocations of `dir` its files refused before (`revoked/2`), and answers
  # their tokens, which no save keeps whether or not they took now, with those revoked
  # since its runtime last saved: this save leaves them out of what the runtime keeps.
  defp record(dir) do
    tokens = remembered(dir, :unsaved)

    if tokens != [] and not match?({:error, _}, tombstone(dir, tokens)) do
      Enum.each(tokens, &:ets.delete_object(@memory, {dir, {:unsaved, &1}}))
      unledger(dir, tokens)
    end

    revoked = remembered(dir, :revoked)
    Enum.each(revoked, &:ets.delete_object(@memory, {dir, {:revoked, &1}}))
    MapSet.new(tokens ++ revoked)
  end

  # What a restore may hand back of `credentials` now, and what it holds back for a later
  # one: none once `mcp` is gone (`revoked/2`), never one revoked and still unsaved or
  # not yet left out by a save of its runtime, and while the revocations cannot be read,
  # the ledger's included (unreadable, not yet loaded, or no memory running to hold
  # them), none now but the rest later, when they can.
  defp unrevoked(credentials, dir) do
    {state, gone} = revocations(dir)
    credentials = Enum.reject(credentials, &MapSet.member?(gone, elem(&1, 0)))

    with :loaded <- state,
         true <- File.exists?(Path.join(dir, "mcp")),
         {:ok, revoked} <- tombstones(dir) do
      {Enum.reject(credentials, &MapSet.member?(revoked, elem(&1, 0))), []}
    else
      false -> {[], []}
      _unreadable -> {[], credentials}
    end
  end

  defp memory?, do: :ets.whereis(@memory) != :undefined

  # Which start of this module's memory, if any, a runtime's last save was under.
  defp generation, do: :ets.whereis(@memory)

  # The tokens revoked for `dir` that are not yet in its save, and `:loaded` when that is
  # all of them (`load_ledger/0` marks the memory once it has read the ledger). Both come
  # from one start of the memory, the mark first: a load finishing between the two reads
  # cannot pass a partial set off as whole, and a memory gone meanwhile counts as unread.
  defp revocations(dir) do
    table = generation()
    state = if :ets.member(table, :ledger), do: :loaded, else: :unknown

    gone =
      for {_dir, {kind, token}} <- :ets.lookup(table, dir),
          kind in [:unsaved, :revoked],
          into: MapSet.new(),
          do: token

    {state, gone}
  rescue
    ArgumentError -> {:unknown, MapSet.new()}
  end

  defp remembered(dir, kind) do
    if memory?(), do: for({_dir, {^kind, item}} <- :ets.lookup(@memory, dir), do: item), else: []
  end

  defp remember(dir, items) do
    if memory?(), do: :ets.insert(@memory, for(item <- items, do: {dir, item}))
  end

  defp hold(dir, credentials) do
    if memory?() do
      :ets.match_delete(@memory, {dir, {:held, :_}})
      remember(dir, for(credential <- credentials, do: {:held, credential}))
    end
  end

  defp held(thread_id) do
    if memory?() do
      for {dir, {:held, credential}} <-
            :ets.match_object(@memory, {:_, {:held, {:_, %{thread_id: thread_id}, :_}}}),
          do: {dir, credential}
    else
      []
    end
  end

  # Reads only the fixed `revoked` name in a program dir the MC made.
  # sobelow_skip ["Traversal.FileModule"]
  defp tombstones(dir) do
    case File.read(Path.join(dir, "revoked")) do
      {:ok, text} ->
        {:ok, MapSet.new(String.split(text, "\n", trim: true))}

      {:error, :enoent} ->
        {:ok, MapSet.new()}

      {:error, reason} ->
        Logger.error(
          "durable #{dir}: revocations unreadable (#{inspect(reason)}), " <>
            "its program's MCP credentials wait until they can be read"
        )

        :error
    end
  end

  @doc """
  What this boot may connect to again: `%{thread_id => %{dir, snapshot}}`. A program with
  no usable checkpoint is killed here, and so is any but a thread's newest.
  """
  def survivors do
    Enum.each(@runtimes, &Code.ensure_loaded/1)

    # A dir kept for a scope it could not stop is no program to go on with.
    candidates =
      for dir <- dirs(), not unstopped?(dir), entry = read(dir), do: entry

    candidates
    |> Enum.group_by(& &1.thread)
    |> Enum.reduce(%{}, fn {thread, entries}, acc ->
      [newest | older] = Enum.sort_by(entries, & &1.created, :desc)
      Enum.each(older, &kill_dir(&1.dir))

      case newest.snapshot do
        nil ->
          kill_dir(newest.dir)
          acc

        _ ->
          Map.put(acc, thread, newest)
      end
    end)
  end

  @doc """
  The scopes of every durable program under `root/0`. The boot's reap in
  `HalC2.Subprocess.Orphans` spares them all: `survivors/0` decides which of them end,
  before Recovery resumes anything.
  """
  def all_scopes do
    for dir <- dirs(),
        %{"scope" => scope} when is_binary(scope) <- [meta(dir)],
        into: MapSet.new(),
        do: scope
  end

  @doc """
  The programs on record, as `%{thread, pid, started, group, scope}`. One runs while its
  pid still has that start (`HalC2.Subprocess.Orphans.started/1`).
  """
  def programs do
    for dir <- dirs(),
        %{"thread" => thread, "pid" => pid, "started" => started} = meta <- [meta(dir)] do
      %{thread: thread, pid: pid, started: started, group: meta["group"], scope: meta["scope"]}
    end
  end

  @doc "The systemd scope unit name recorded in `dir`'s meta, or `nil`."
  def scope(dir) do
    case meta(dir) do
      %{"scope" => scope} when is_binary(scope) and scope != "" -> scope
      _ -> nil
    end
  end

  @doc "Stops the scope recorded for `dir`, if any, without removing `dir`."
  def stop_scope(dir, mode \\ :graceful) do
    case meta(dir) do
      %{"scope" => scope} when is_binary(scope) -> Scopes.stop(scope, mode)
      _ -> :ok
    end
  end

  @doc """
  The agent sandbox each thread's newest program started in, by thread: its key, or
  `"off"`. The newest is picked as `survivors/0` picks it, passing over a dir kept for
  a scope it could not stop. A thread whose newest program started without the record
  (an older MC's) is left out. Reads only, so it can run before `survivors/0` decides
  which programs go on.
  """
  @spec sandboxes() :: %{String.t() => String.t()}
  def sandboxes do
    newest =
      for dir <- dirs(),
          not unstopped?(dir),
          %{"thread" => thread} = meta <- [meta(dir)],
          reduce: %{} do
        acc ->
          created = meta["created"]

          case acc do
            %{^thread => {_key, newer}} when newer > created -> acc
            _ -> Map.put(acc, thread, {meta["agentSandbox"], created})
          end
      end

    for {thread, {key, _}} when is_binary(key) <- newest, into: %{}, do: {thread, key}
  end

  @doc false
  # What `survivors/0` would read, killing nothing: for tests.
  def survivors_peek do
    for dir <- dirs(), entry = read(dir), into: %{}, do: {entry.thread, entry}
  end

  defp dirs(root \\ root()) do
    case File.ls(root) do
      {:ok, names} -> Enum.map(names, &Path.join(root, &1))
      {:error, _} -> []
    end
  end

  defp read(dir) do
    case File.read(Path.join(dir, "meta")) do
      {:ok, text} ->
        meta = JSON.decode!(text)

        %{
          dir: dir,
          thread: meta["thread"],
          created: meta["created"],
          snapshot: snapshot(dir)
        }

      {:error, _} ->
        File.rm_rf(dir)
        nil
    end
  rescue
    _ ->
      File.rm_rf(dir)
      nil
  end

  defp snapshot(dir) do
    with {:ok, binary} <- File.read(Path.join(dir, "snapshot")),
         %{format: @format, runtime: runtime} = snapshot when runtime in @runtimes <-
           :erlang.binary_to_term(binary, [:safe]) do
      snapshot
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc """
  Whether the program of `dir` is still the one started there, or has reported its end,
  and its pipes are still there to reach it by.
  """
  def attachable?(dir) do
    pipes?(dir) and (File.exists?(Path.join(dir, "status")) or running?(dir))
  end

  # A helper opening a missing `in` would make a plain file the program never reads.
  defp pipes?(dir) do
    match?({:ok, %{type: :other}}, File.lstat(Path.join(dir, "in"))) and
      File.regular?(Path.join(dir, "out"))
  end

  @doc "Whether the shim of `dir` still runs: the program, or its report, is on its way."
  def running?(dir) do
    case meta(dir) do
      # A zombie keeps its pid and start time, and runs nothing.
      %{"pid" => pid, "started" => started} ->
        Orphans.started(pid) == started and not Orphans.gone?(pid)

      _ ->
        false
    end
  end

  defp meta(dir) do
    case File.read(Path.join(dir, "meta")) do
      {:ok, text} -> JSON.decode!(text)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc """
  Stops the program of `dir`: a polite signal, then SIGKILL when `timeout` passes, and
  stops its systemd scope if it runs in one so detached helpers end too. Its dir goes
  with it. `{:ok, status}` when it reported one.
  """
  def stop(dir, timeout \\ 2_000) do
    meta = meta(dir)
    running? = meta && running?(dir)
    started = if running?, do: Orphans.started_by(meta["pid"]), else: []

    if running? do
      signal("-TERM", meta["group"])
      await_gone(dir, div(timeout, 10))
      if running?(dir), do: signal("-KILL", meta["group"])
    end

    scope = stop_recorded_scope(dir, :graceful)
    status = read_status(dir)

    if scope == :ok do
      # What left the program's group was asked by neither signal above, nor by a scope.
      if meta && !meta["scope"],
        do: Orphans.ask_moved(meta["group"], meta["mark"], meta["started"])

      Orphans.end_started(started)
      remove(dir)
    else
      forget(dir)
    end

    if status, do: {:ok, status}, else: {:error, :killed}
  end

  @doc """
  Stops every program under `root` (this MC's by default), as `stop/2` does: no MC
  is coming back to them (the service was removed), and waiting out their watch would
  keep them working for minutes.
  """
  def stop_all(root \\ root()) do
    Enum.each(dirs(root), &stop/1)
  end

  @doc """
  Up to the last `bytes` the program of `dir` wrote to stderr, if it was kept: as written,
  secrets and all. `HalC2.Subprocess.stderr_tail/3` is what may be shown.
  """
  def stderr_tail(dir, bytes) do
    path = Path.join(dir, "err")

    with {:ok, %{size: size}} when size > 0 <- File.stat(path),
         {:ok, file} <- File.open(path, [:read, :binary]) do
      try do
        start = max(size - bytes, 0)

        case :file.pread(file, start, size - start) do
          {:ok, data} -> data
          _eof_or_error -> ""
        end
      after
        File.close(file)
      end
    else
      _none -> ""
    end
  end

  @doc """
  A function that tells, once, how many bytes the program of `dir` had written to stderr
  when it is called, 0 when that was not kept. It also tells it of a program stopped since,
  whose dir is gone (`stop/2`), and is for the process that asked for it.
  """
  # Reads only the size of the fixed `err` name in a program dir the MC made.
  # sobelow_skip ["Traversal.FileModule"]
  @spec stderr_counter(Path.t()) :: (-> non_neg_integer)
  def stderr_counter(dir) do
    case File.open(Path.join(dir, "err"), [:read, :raw]) do
      {:ok, file} ->
        fn ->
          written = :file.position(file, :eof)
          File.close(file)

          case written do
            {:ok, size} -> size
            _error -> 0
          end
        end

      _none ->
        fn -> 0 end
    end
  end

  @doc """
  Kills the program of `dir` (and its systemd scope, if any) at once and removes the
  dir. `{:error, reason}` when the scope could not be stopped: the dir is then kept,
  marked, and program starts are refused until a reap stops it (`retry_unstopped/0`), or,
  when the mark cannot be written, until the MC restarts.
  """
  def kill_dir(dir) do
    if meta = meta(dir) do
      scope = stop_recorded_scope(dir, :kill)

      if running?(dir) do
        started = Orphans.started_by(meta["pid"])
        signal("-KILL", meta["group"])
        Orphans.end_started(started, :sigkill)
      end

      if scope == :ok, do: remove(dir), else: forget(dir)
      scope
    else
      remove(dir)
      :ok
    end
  end

  @doc "Kills the programs of `thread_id` (`kill_dir/1`): the user's Force stop."
  def kill_thread(thread_id) do
    for dir <- dirs(), match?(%{"thread" => ^thread_id}, meta(dir)), do: kill_dir(dir)
    :ok
  end

  @doc """
  Tries again to end the scopes of the dirs an earlier stop had to keep, for the reap in
  `HalC2.Subprocess.Orphans`, and returns the dirs whose scope still runs.
  """
  def retry_unstopped do
    for dir <- dirs(), unstopped?(dir), kill_dir(dir) != :ok, do: dir
  end

  # The recorded scope stopped. One that could not be leaves the dir, which records
  # it, for the next reap (or, unmarked, for the next boot): the program group's sweep in `remove/1` cannot reach a
  # helper in a session of its own. `dir` is one of `root/0`'s, never a caller's path.
  # sobelow_skip ["Traversal.FileModule"]
  defp stop_recorded_scope(dir, mode) do
    with %{"scope" => scope} = meta when is_binary(scope) <- meta(dir),
         {:error, reason} <- Scopes.stop(scope, mode) do
      Orphans.log_left(meta["mark"], meta["started"])

      case File.write(Path.join(dir, "unstopped"), "") do
        :ok -> Orphans.scopes_unreaped({:not_stopped, scope, reason})
        {:error, unwritten} -> Orphans.scope_unmarked({:not_stopped, scope, reason, unwritten})
      end

      {:error, {:scope_not_stopped, scope, reason}}
    else
      _ -> :ok
    end
  end

  defp unstopped?(dir), do: File.exists?(Path.join(dir, "unstopped"))

  # What the program left outlives it, a dev server say, and with the dir gone nothing
  # could name it: what is in its group, and for one without a scope, which would have
  # held it, also what moved to a group of its own (upstream #34505). A dir whose commands
  # could not all be killed stays, so the next boot's `survivors/0` comes here again.
  defp remove(dir) do
    forget(dir)

    with %{"group" => group, "mark" => mark} = meta <- meta(dir),
         group = if(meta["scope"], do: group, else: :any),
         :kept <- Orphans.sweep_group(Path.join(dir, "meta"), group, mark, meta["started"]) do
      :ok
    else
      _ ->
        File.rm_rf(dir)
        # The agent sandbox's listener it went out through may be used by nothing now.
        HalC2.AgentSandbox.Proxy.durable_gone()
    end
  end

  defp forget(dir) do
    if memory?() do
      if remembered(dir, :unsaved) != [], do: unledger(dir, :all)
      :ets.delete(@memory, dir)
    end
  end

  defp await_gone(_dir, tries) when tries <= 0, do: :ok

  defp await_gone(dir, tries) do
    if running?(dir) and not File.exists?(Path.join(dir, "status")) do
      Process.sleep(10)
      await_gone(dir, tries - 1)
    else
      :ok
    end
  end

  @doc "The exit status the program of `dir` reported, or nil while it runs or when it reported none."
  @spec status(String.t()) :: non_neg_integer | nil
  def status(dir), do: read_status(dir)

  defp read_status(dir) do
    with {:ok, text} <- File.read(Path.join(dir, "status")),
         {status, ""} <- Integer.parse(String.trim(text)) do
      status
    else
      _ -> nil
    end
  end

  defp signal(signal, group) when is_integer(group) and group > 1 do
    case shell("kill", [signal, "--", "-#{group}"]) do
      {_, 0} -> :ok
      {out, status} -> Logger.debug("kill #{signal} of group #{group}: #{status} #{out}")
    end
  end

  # In a process of its own: `System.cmd` links its port to the caller, and a caller
  # trapping exits (a provider session, which stops on any `:EXIT`) would hear of it.
  defp shell(cmd, args, opts \\ []) do
    {runner, ref} =
      spawn_monitor(fn ->
        exit({:done, System.cmd(cmd, args, [stderr_to_stdout: true] ++ opts)})
      end)

    receive do
      {:DOWN, ^ref, :process, ^runner, {:done, result}} -> result
      {:DOWN, ^ref, :process, ^runner, reason} -> {inspect(reason), 1}
    end
  end

  defp hash(thread_id),
    do:
      :crypto.hash(:sha256, thread_id) |> Base.url_encode64(padding: false) |> binary_part(0, 16)

  defp now, do: System.system_time(:millisecond)
end
