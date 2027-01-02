defmodule HalC2.Subprocess.Orphans do
  @moduledoc """
  `<state dir>/subprocesses/`: a record of each program `HalC2.Subprocess` runs, so
  the next boot kills the ones an MC that died left behind.

  Exile stops a program when the process that owns it exits, not when the VM dies.
  After a crash, a hard kill or `halt`, a provider CLI that does not exit on a closed
  stdin keeps working, and the thread's next turn would `--resume` its session in a
  second one (hal-c2/hal-c2#254). So each program gets a file naming it and the MC
  that started it, removed when the program's Exile process ends. At boot, before
  `HalC2.Orchestration.Recovery`, a record whose MC is gone and whose program is still
  the one it names (same pid and start time, so a reused pid is spared) has the
  program's process group killed: erl_child_setup starts every port program as the
  leader of a session of its own, and the commands it ran in the background share
  its group. A record of an MC still running is kept, as when this service restarts
  inside one.

  On Linux under a systemd user manager (`HalC2.Subprocess.Scopes`), each agent also
  runs in a scope of its own, which a record names. The boot probes the user manager
  once, then stops every scope of this home but those of a live MC's records and of
  durable programs, before any thread resumes: `Durable.survivors/0` ends the durable
  ones Recovery will not take back. Scopes that cannot be listed or stopped mark
  tracking unavailable, as an unmakeable records dir does, so starts fail closed.
  Without a user manager the records and marks below are all there is.

  SIGKILL rather than a polite signal: once `kill` returns the program runs no more
  code, so nothing the boot resumes races it.

  A descendant that started a session or group of its own (`setsid`, `setpgid`: a
  shell on a pty, a `node` child spawned `detached`) is not in that group. It still
  carries the program's mark (below), so once the program is gone the boot kills every
  process with the mark, whatever its group (hal-c2/hal-c2#387). One that stripped the
  mark from its environment keeps running. macOS shows no process's environment, so there
  what an agent started is found through its parents just before the agent is ended
  (`started_by/1`, hal-c2/hal-c2#1483). That is no containment: one whose parent had
  already ended is launchd's by then and keeps running.

  A program that had already exited by the boot (a CLI that stopped on its closed
  stdin) may have left background commands in its group. A leader that exited but is
  not reaped yet still holds its pid, so its group can be no other and is killed whole,
  as for a running one. With no leader, the group's
  id alone cannot be told from a later group's: a daemon that reused the pid and
  called `setsid` has the same one. So each program runs with a random mark in its
  environment (`HAL_C2_PROGRAM_ID`), which its record names and its descendants
  inherit, and the boot kills, one pid at a time, the processes whose
  `/proc/<pid>/environ` holds the mark. A command started with the mark stripped from
  its environment is not told from a stranger and keeps running. macOS offers no
  `/proc`, so there such a record is dropped with its commands left running
  (hal-c2/hal-c2#702). Nor does anything reach what a program left behind when it
  exited under a live MC, which removes the record at that exit.

  On Linux the signal goes through a pidfd (native/pid-kill, hal-c2/hal-c2#411): the
  helper opens one on the pid, then compares the start time just read here, so a pid
  reused at any point on the way is not signalled. Its group kill is as exact from
  Linux 6.9, and before that only checks the program is still there right before it.
  With no helper (a checkout that has not built it) or no pidfds in the kernel, and on
  macOS, the external `kill` runs
  instead, and a pid reused in the moment between the last read and that `kill` would
  be signalled. Nor is a program recorded before it runs: its pid is only known
  once it is spawned, so it executes — argv and all — between the spawn and its
  record landing, and a VM that dies in that moment leaves an orphan no boot can
  find. Closing that would take spawning it held until tracked; the fail-closed
  checks below refuse the failures known before the spawn, and a failed record
  write kills the program, but neither un-runs those first moments.

  The kernel's parent-death signal (`PR_SET_PDEATHSIG`) is not used. It would kill
  the program but leave its background commands with no leader to check the group
  against, and macOS has none. A thread's provider program is outside the records: it
  outlives the MC on purpose (`HalC2.Subprocess.Durable`), and they only track the
  helper connecting the MC to it. It has a mark of its own, for `sweep_group/4`.

  macOS reads processes with `ps` and kills with BSD `kill`; no test runs there but
  the one of how `ps` output is read. Windows has neither `/proc` nor `ps`, so an MC
  there cannot read its own start time and tracks no programs: that platform runs
  its programs untracked by design.

  Off Windows, tracking that cannot be set up fails closed rather than quietly
  off. If the records dir cannot be made, or this MC's own start time cannot be
  read, the MC still boots, but `track/3` returns an error, so
  `HalC2.Subprocess.start` refuses to run a program no later boot could find —
  the same answer a failed record write gets, given before the program is
  started at all when the failure is already known. That refusal covers every
  program `HalC2.Subprocess` runs, not only provider CLIs: the Claude session
  and every JSON-RPC provider connection, and the device hub alike, so a
  broken state dir refuses all of them. A single program whose start
  time cannot be read (as against one already gone) is refused the same way, and
  so is a start in a running MC before this service has started.

  A refused start first has this service try the setup again, so a moment's read
  failure does not outlast the moment (`handle_call/3`). The attempt runs in the
  service, one at a time, with the owner `init/1` was given, and reaps before it marks
  tracking on: a dir that can be made again may hold records of a dead MC that
  `init/1` never reaped, and a caller waiting on the attempt is answered after that
  reap, so nothing resumes ahead of it. A failed attempt logs a warning, once per
  refused start, and otherwise changes nothing unless the dir has come back: then it
  reaps, and only the start time is still missing. Attempts behind that mark do not
  reap again until the start time reads, so a stuck orphan's wait is not paid by every
  refused start.

  The boot-time reap is synchronous, in `init/1`, before Recovery resumes
  anything. Its cost is bounded per orphan, not in total: a program that does
  not leave at once (in uninterruptible sleep, or a zombie whose parent never
  reaps it — that one pays in full at every boot until it does) is awaited up
  to about half a second, so N such records hold the boot for about N times
  that. Genuinely stuck orphans are rare; a total budget would leave the rest
  for the next boot at the price of resuming a session ahead of its reap.
  """

  use GenServer

  require Logger

  alias HalC2.Subprocess.Scopes

  @doc """
  `opts[:owner]` replaces this MC's identity in the records it writes, for tests: the
  identity, or a function read at each attempt to set tracking up.
  """
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # The name is free of KEY, SECRET and TOKEN: providers that filter what their
  # commands inherit (Codex's default shell policy) drop names with those in them.
  @mark_var "HAL_C2_PROGRAM_ID"

  @doc "Where the records live."
  def dir, do: Path.join(HalC2.Paths.state_dir(), "subprocesses")

  @doc """
  Whether a program started now would be tracked, known before it exists: `:ok`,
  `{:error, reason}` with the reason `track/3` would refuse it (tracking could
  not be set up, tried again just now, or, in a running MC, this service has not
  started yet), or `:off` where nothing is tracked by design (no MC services in
  this VM, or Windows). `HalC2.Subprocess.start` refuses on the error before
  spawning, so a known-unavailable boot starts no CLI just to kill it;
  `track/3` stays the authoritative check for what races past this one.
  """
  @spec available?() :: :ok | :off | {:error, term}
  def available? do
    case :persistent_term.get(__MODULE__, nil) do
      %{} -> :ok
      {:unavailable, reason} -> retry_setup(reason)
      nil -> if tracking_expected?(), do: {:error, :not_started}, else: :off
    end
  end

  # Waits for the attempt, and for the reap that comes with it, as a boot waits for
  # its own: bounded per orphan (see the moduledoc). A service that is not there
  # (restarting) leaves the start refused, for the next one to try again.
  defp retry_setup(reason) do
    GenServer.call(__MODULE__, :retry_setup, :infinity)
  catch
    :exit, _ -> {:error, reason}
  end

  # An MC running its services off Windows is expected to track: no mark from
  # this service yet is the exception there, the ordinary state elsewhere.
  defp tracking_expected?,
    do:
      Application.get_env(:hal_c2, :start_mc, false) and
        HalC2.Paths.platform() != :windows

  @doc """
  Marks a scope left running after a stop that could not end it (`Durable` calls this),
  so program starts are refused until a reap stops it, as after a failed boot reap. A
  no-op where this service keeps no tracking.
  """
  @spec scopes_unreaped(term) :: :ok
  def scopes_unreaped(reason), do: refuse(:scopes_unreaped, reason)

  @doc """
  As `scopes_unreaped/1`, for a scope left running whose dir could not be marked: no reap
  can find it again, so program starts stay refused until the MC restarts, whose boot
  meets the dir again in `Durable.survivors/0`. A no-op where this service keeps no
  tracking.
  """
  @spec scope_unmarked(term) :: :ok
  def scope_unmarked(reason), do: refuse(:scope_unmarked, reason)

  # In this service, after any setup under way: one that read the mark before this
  # refusal would otherwise publish its own over it. This service's own stops (its
  # reap, a durable program's end) refuse in place.
  defp refuse(mark, reason) do
    if Process.whereis(__MODULE__) in [nil, self()],
      do: put_refusal(mark, reason),
      else: GenServer.call(__MODULE__, {:refuse, mark, reason}, :infinity)
  catch
    # Gone mid-call: its restart reaps again, and finds what was left marked.
    :exit, _ -> put_refusal(mark, reason)
  end

  defp put_refusal(mark, reason) do
    case :persistent_term.get(__MODULE__, nil) do
      nil ->
        :ok

      # Already refused for good: a retried reap must not reopen starts.
      {:unavailable, :scope_unmarked} ->
        :ok

      _tracking_or_unavailable ->
        if mark == :scope_unmarked,
          do:
            Logger.error(
              "not starting programs until the MC restarts: an agent scope was left " <>
                "running and could not be recorded: #{inspect(reason)}"
            ),
          else:
            Logger.warning(
              "not starting programs: an agent scope was left running: #{inspect(reason)}"
            )

        HalC2.PersistentTerm.put(__MODULE__, {:unavailable, mark})
    end

    :ok
  end

  @doc "A new mark for a program, and the environment entry that carries it."
  def new_mark do
    mark = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    {mark, {@mark_var, mark}}
  end

  @doc """
  Records the program `os_pid`, started with the environment entry of `mark`, run by the Exile process `proc`, until `proc` ends.
  When `scope` is given (a Linux systemd scope unit name), the record names it and the
  scope is stopped when `proc` ends.
  `track/4` writes the record in the calling process, not in this service, so a
  program started while the service restarts is still on disk for the next boot; only
  removing the record when the program ends needs the service. `{:error, reason}` when
  the record could not be written, when tracking could not be set up, tried again
  just now (`:no_records_dir`, `:no_start_time`; see the moduledoc), or when the program's
  start time could not be read (`:no_start_time`): the caller must stop the program
  rather than run it untracked. A program already gone has nothing to record. A
  no-op when this service has not been started in this VM and none is expected
  (tests, Mix tasks, Windows); in a running MC that window — before this
  service's `init/1`, or after a hot upgrade before it is started — refuses
  with `:not_started` instead, and logs it once.
  """
  @spec track(pid, pos_integer, String.t(), String.t() | nil) :: :ok | {:error, term}
  def track(proc, os_pid, mark, scope \\ nil) do
    case :persistent_term.get(__MODULE__, nil) do
      %{dir: dir, owner: owner} ->
        record(dir, owner, proc, os_pid, mark, scope)

      {:unavailable, reason} ->
        with :ok <- retry_setup(reason), do: track(proc, os_pid, mark, scope)

      nil ->
        untracked()
    end
  end

  defp record(dir, owner, proc, os_pid, mark, scope) do
    case process_result(os_pid) do
      # Already gone: nothing to record, but stop any scope so detached helpers end too.
      # Unreadable is not gone: refuse, as a failed write is refused, rather than run
      # the program unrecorded.
      :gone ->
        if scope, do: Scopes.stop(scope)
        :ok

      :unknown ->
        {:error, :no_start_time}

      {:ok, {_state, started, _group}} ->
        # The start time in the name keeps a reused pid's record apart from the one
        # before.
        path = Path.join(dir, "#{os_pid}-#{:erlang.phash2(started)}.json")
        record = %{"pid" => os_pid, "started" => started, "mark" => mark, "mc" => owner}
        record = if scope, do: Map.put(record, "scope", scope), else: record

        # Written whole under another name, then renamed, so a VM that dies mid-write
        # leaves no partial record. `reap/2` reads a `.tmp` like any record, and drops
        # one that does not parse.
        tmp = path <> ".tmp"

        case write_record(tmp, path, record) do
          :ok ->
            GenServer.cast(__MODULE__, {:watch, proc, path, scope})

          # The dir was removed under a running MC (cleanup tooling, a user
          # tidying state): tracking is still marked on, so make it again and
          # write once more rather than refuse every start for the boot.
          {:error, :enoent} ->
            with :ok <- mkdir(dir),
                 :ok <- write_record(tmp, path, record) do
              GenServer.cast(__MODULE__, {:watch, proc, path, scope})
            else
              error ->
                File.rm(tmp)
                if error == :error, do: {:error, :no_records_dir}, else: error
            end

          error ->
            File.rm(tmp)
            error
        end
    end
  end

  defp write_record(tmp, path, record) do
    with :ok <- File.write(tmp, JSON.encode!(record)),
         :ok <- File.rename(tmp, path),
         do: :ok
  end

  @doc """
  A durable program's helper `proc` was attached to `dir`. If the helper ends with the
  program still recorded while this MC goes on (something killed what connected them),
  no one could reach the program and the thread's next turn would start a second one,
  so it is killed. An MC that is stopping leaves it for the next boot.
  """
  def watch_durable(proc, dir), do: GenServer.cast(__MODULE__, {:watch_durable, proc, dir})

  defp untracked do
    if Application.get_env(:hal_c2, :start_mc, false) and
         not :persistent_term.get({__MODULE__, :untracked}, false) do
      HalC2.PersistentTerm.put({__MODULE__, :untracked}, true)
      Logger.warning("programs are not tracked: #{inspect(__MODULE__)} is not running")
    end

    if tracking_expected?(), do: {:error, :not_started}, else: :ok
  end

  @doc """
  When the process `pid` started, as a string that differs between two processes that
  had the same pid, or nil when there is no such process. On macOS it is to the
  second, so two that had the same pid differ only when they started in different
  seconds.
  """
  def started(pid) do
    case start_time(pid) do
      {:ok, started} -> started
      _gone_or_unknown -> nil
    end
  end

  @doc """
  `started/1` for a caller that treats a process that has ended, `:gone`, otherwise than
  one whose start time cannot be read, `:unknown`.
  """
  @spec start_time(pos_integer) :: {:ok, String.t()} | :gone | :unknown
  def start_time(pid) do
    case process_result(pid) do
      {:ok, {_state, started, _group}} -> {:ok, started}
      gone_or_unknown -> gone_or_unknown
    end
  end

  @doc """
  Now, as `started/1` would read it for a process starting now, for `older?/2`; nil
  when it cannot be read.
  """
  def stamp do
    if File.dir?("/proc/self") do
      # Seconds since boot to the hundredth, the clock and tick (USER_HZ) a stat's start is in.
      with {:ok, uptime} <- File.read("/proc/uptime"),
           [seconds, hundredths | _] <- String.split(uptime, [".", " "]),
           boot when boot != "" <- boot_id() do
        "#{boot}:#{seconds}#{hundredths}"
      else
        _ -> nil
      end
    else
      Calendar.strftime(DateTime.utc_now(), "%a %b %d %H:%M:%S %Y")
    end
  end

  @doc """
  Whether a running process in the process group `group` is one of the program that led
  it: one carrying its `mark`, or one that started before `seen` (`stamp/0`, taken when
  the program was known to still lead the group; nil when it never was). The system
  gives the group's id to no new process while the group has a member, so a group
  holding one of these is still the program's. Marks are read only where `/proc` is.
  """
  def holds_own?(group, mark, seen) do
    entry = if is_binary(mark) and mark != "", do: "#{@mark_var}=#{mark}"

    group
    |> group_members()
    |> Enum.any?(fn {pid, started} ->
      older?(started, seen) or (entry != nil and marked?(pid, entry))
    end)
  end

  # `{pid, start time}` of each running process in `group`, read lazily: `/proc`, or `ps`.
  defp group_members(group) do
    if File.dir?("/proc/self") do
      case File.ls("/proc") do
        {:ok, names} ->
          names
          |> Stream.filter(&(&1 =~ ~r/^\d+$/))
          |> Stream.flat_map(fn name ->
            case process_result(name) do
              {:ok, {state, started, ^group}} when state not in ["Z", "X"] -> [{name, started}]
              _ -> []
            end
          end)

        {:error, _} ->
          []
      end
    else
      ps_group_members(group)
    end
  end

  @doc false
  # macOS's reading of `group_members/1`, run as `ps_process_result/1` runs `ps`; none
  # when `ps` fails or does not answer in time, which proves nothing about the group.
  @ps_members_ms 10_000
  def ps_group_members(group), do: parse_ps_members(ps_all("pid=,state=,pgid=,lstart="), group)

  # What `ps` says of every process in the columns `format`; "" when it fails or does not
  # answer in time.
  defp ps_all(format) do
    {runner, ref} =
      spawn_monitor(fn ->
        out =
          try do
            HalC2.Executable.cmd("ps", ["-A", "-o", format],
              stderr_to_stdout: true,
              env: [{"LC_ALL", "C"}, {"TZ", "UTC"}]
            )
          rescue
            _ -> {"", 1}
          end

        exit({:ps, out})
      end)

    receive do
      {:DOWN, ^ref, :process, ^runner, {:ps, {out, 0}}} -> out
      {:DOWN, ^ref, :process, ^runner, _failed} -> ""
    after
      @ps_members_ms ->
        Process.demonitor(ref, [:flush])
        Process.exit(runner, :kill)
        ""
    end
  end

  @doc false
  # The running processes of `group` in the output of `ps -o pid=,state=,pgid=,lstart=`.
  def parse_ps_members(out, group) do
    for line <- String.split(out, "\n", trim: true),
        [pid, state, pgid, started] <- [String.split(String.trim(line), ~r/\s+/, parts: 4)],
        Integer.parse(pgid) == {group, ""},
        String.first(state) not in ["Z", "X"],
        do: {pid, String.trim(started)}
  end

  @doc """
  What the program `os_pid`, seen running just now, has started, and what that started in
  turn, in whatever group or session: `{pid, start time}` each, for `end_started/2`. It is
  read before the program is told to end, as a process whose parent has ended is launchd's
  and no longer names the program. For macOS (hal-c2/hal-c2#1483), where no mark can be
  read: `[]` where one can, as the mark finds what was left behind, too.
  """
  @spec started_by(pos_integer | nil) :: [{pos_integer, String.t()}]
  def started_by(nil), do: []

  def started_by(os_pid),
    do: if(marks_read?(), do: [], else: descendants(process_table(), [os_pid]))

  @doc """
  Ends what `started_by/1` found once its program is gone, and what that has started since:
  SIGTERM, and SIGKILL a second later, or SIGKILL at once with `:sigkill`, which is given
  as long to take. A pid that is no longer the process it was, by its start time, is spared.
  """
  @ask_ms 1_000
  @spec end_started([{pos_integer, String.t()}], :sigterm | :sigkill) :: :ok
  def end_started(started, signal \\ :sigterm)
  def end_started([], _signal), do: :ok

  def end_started(started, signal) do
    table = process_table()
    left = for {pid, since} <- started, match?(%{^pid => {_, ^since}}, table), do: {pid, since}
    left = Enum.uniq(left ++ descendants(table, Enum.map(left, &elem(&1, 0))))
    for {pid, _since} <- left, do: Exile.Process.Nif.nif_kill(pid, signal)

    ended? = ended?(left, System.monotonic_time(:millisecond) + @ask_ms)
    if signal == :sigterm and not ended?, do: end_started(left, :sigkill), else: :ok
  end

  # Nothing signals an outside process's death, so it is looked for.
  defp ended?(left, deadline) do
    cond do
      not Enum.any?(left, fn {pid, _} -> Exile.Process.Nif.nif_is_os_pid_alive(pid) end) ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(10)
        ended?(left, deadline)
    end
  end

  # Every running process by its pid: `{its parent's, its start time}`.
  defp process_table, do: parse_ps_table(ps_all("pid=,ppid=,state=,lstart="))

  @doc false
  # The running processes in the output of `ps -A -o pid=,ppid=,state=,lstart=`.
  def parse_ps_table(out) do
    for line <- String.split(out, "\n", trim: true),
        [pid, parent, state, started] <- [String.split(String.trim(line), ~r/\s+/, parts: 4)],
        String.first(state) not in ["Z", "X"],
        {pid, ""} <- [Integer.parse(pid)],
        {parent, ""} <- [Integer.parse(parent)],
        into: %{},
        do: {pid, {parent, String.trim(started)}}
  end

  @doc false
  # The processes of `table` whose parent is one of `pids`, theirs, and so on, never one
  # of `pids`.
  def descendants(table, pids) do
    children = Enum.group_by(table, fn {_, {parent, _}} -> parent end, &elem(&1, 0))
    found = below(pids, children, MapSet.new(pids))
    for pid <- MapSet.difference(found, MapSet.new(pids)), do: {pid, elem(table[pid], 1)}
  end

  # `found` stops a table read as pids changed hands, which may name a circle.
  defp below([], _children, found), do: found

  defp below(pids, children, found) do
    next = for pid <- pids, child <- children[pid] || [], child not in found, do: child
    below(next, children, MapSet.union(found, MapSet.new(next)))
  end

  # Whether another process's environment, and so its mark, can be read: `/proc`. The
  # `:os_type` of the application environment stands in for macOS in tests.
  defp marks_read? do
    File.dir?("/proc/self") and
      Application.get_env(:hal_c2, :os_type, :os.type()) != {:unix, :darwin}
  end

  @doc """
  Whether the process `pid` runs no more code: no such process, or one that
  exited and waits to be reaped. An identity that cannot be read counts as
  not gone: the callers are deciding whether a program whose kill may have
  failed can be left, where unreadable must not read as dead.
  """
  def gone?(pid) do
    case process_result(pid) do
      {:ok, {state, _started, _group}} -> state in ["Z", "X"]
      :gone -> true
      :unknown -> false
    end
  end

  # Whether the process a record names (a program, or the MC that ran it) is still that
  # process and alive. One that exited but that its parent has not reaped yet keeps its
  # pid and start time, as a zombie. An identity that cannot be read counts as
  # still running: an owner only momentarily unreadable must not read as a dead
  # MC whose programs may be killed.
  defp running?(%{"pid" => pid, "started" => started}) do
    case process_result(pid) do
      {:ok, {state, ^started, _group}} -> state not in ["Z", "X"]
      {:ok, _other} -> false
      :gone -> false
      :unknown -> true
    end
  end

  # `{:ok, {state, started, process group}}`, `:gone` when there is no such
  # process, or `:unknown` when its identity cannot be read (a stat that does
  # not parse, a read error other than a missing pid, `ps` that cannot run).
  # Only `started/1` takes the last two for one, where nil fails closed (a start
  # time that cannot be read tracks nothing); every path that decides a kill or
  # a record's fate tells them apart, so unreadable is never taken for gone there.
  defp process_result(pid) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, stat} ->
        parse_stat(stat)

      {:error, reason} ->
        if File.dir?("/proc/self"), do: unreadable_stat(reason), else: ps_process_result(pid)
    end
  end

  @doc false
  # What a failed read of a stat proves. A process reaped between the read's open and
  # its read answers `:esrch` where one already gone answers `:enoent`: gone both ways.
  # Anything else says nothing about the process.
  def unreadable_stat(reason) when reason in [:enoent, :esrch], do: :gone
  def unreadable_stat(_reason), do: :unknown

  @doc false
  # Fields 3, 5 and 22, the state, the group and the start time in ticks since
  # boot, counted after the command name, which may hold spaces and
  # parentheses. A process exiting as it is read can leave less: `:unknown`, as
  # is a stat whose boot could not be read: ticks without their boot are no
  # identity, and a record stamped without one never matches a later boot
  # that reads it, so its orphans would be silently spared.
  def parse_stat(stat), do: parse_stat(stat, boot_id())

  @doc false
  def parse_stat(_stat, ""), do: :unknown

  def parse_stat(stat, boot) do
    case stat |> String.split(")") |> List.last() |> String.split() do
      [state, _parent, group | rest] when length(rest) >= 17 ->
        # The ticks are validated like the group: a non-numeric field stamped
        # into a record could never be reproduced by a later boot, silently
        # sparing that program's orphans instead of refusing the start.
        with {group, ""} <- Integer.parse(group),
             {_ticks, ""} <- Integer.parse(Enum.at(rest, 16)) do
          {:ok, {state, "#{boot}:#{Enum.at(rest, 16)}", group}}
        else
          _ -> :unknown
        end

      _ ->
        :unknown
    end
  end

  # A boot of the machine, so ticks since boot from an earlier one never match.
  # Immutable for the life of the VM, so a successful read is cached. A failed
  # or empty one is not: caching "" would stamp every record this VM writes
  # with no boot id (and read every process `:unknown` for its life), and no
  # later boot (reading the file fine) would ever match one of them.
  defp boot_id do
    case :persistent_term.get({__MODULE__, :boot_id}, nil) do
      nil ->
        case File.read("/proc/sys/kernel/random/boot_id") do
          {:ok, id} ->
            case String.trim(id) do
              "" ->
                ""

              id ->
                HalC2.PersistentTerm.put({__MODULE__, :boot_id}, id)
                id
            end

          {:error, _} ->
            ""
        end

      id ->
        id
    end
  end

  # macOS. `lstart` is written in the locale's words in local time, so both are
  # pinned: an MC read under another locale, or after the machine's timezone
  # changed (a laptop that travels), would look like a different process, and
  # be taken for gone.
  # For a pid with no process `ps` exits non-zero saying nothing (the headers are
  # suppressed), and only that silence is read as `:gone`; a non-zero exit that
  # says something, output that does not parse, and a `ps` that cannot run at
  # all are failures, not proof of absence: `:unknown`.
  # `ps` runs in a process of its own: `System.cmd` links its port to the
  # caller, and a caller trapping exits (a provider session, which stops on
  # any `:EXIT`) would be handed the port's `{:EXIT, port, :normal}`.
  @doc false
  def ps_process_result(pid) do
    {runner, ref} = spawn_monitor(fn -> exit({:ps, run_ps(pid)}) end)

    receive do
      {:DOWN, ^ref, :process, ^runner, {:ps, outcome}} -> outcome
      {:DOWN, ^ref, :process, ^runner, _crash} -> :unknown
    end
  end

  defp run_ps(pid) do
    ps_outcome(
      HalC2.Executable.cmd("ps", ps_args(pid),
        stderr_to_stdout: true,
        env: [{"LC_ALL", "C"}, {"TZ", "UTC"}]
      )
    )
  rescue
    _ -> :unknown
  end

  @doc false
  # The argv BSD `ps` takes for one process with no headers, pinned in a test:
  # the macOS commands themselves run in no test, so an edit here is otherwise
  # invisible until a macOS-only bug report.
  def ps_args(pid), do: ["-o", "state=,pgid=,lstart=", "-p", "#{pid}"]

  @doc false
  # What a finished `ps` run proves: as `ps_process_result/1` reads it.
  def ps_outcome({out, 0}) do
    case parse_ps(out) do
      nil -> :unknown
      process -> {:ok, process}
    end
  end

  def ps_outcome({out, _status}), do: if(String.trim(out) == "", do: :gone, else: :unknown)

  @doc false
  # The state's first letter, the group, and the wall-clock start time to the second.
  def parse_ps(out) do
    with [state, group, started] <- String.split(String.trim(out), ~r/\s+/, parts: 3),
         {group, ""} <- Integer.parse(group) do
      {String.first(state), String.trim(started), group}
    else
      _ -> nil
    end
  end

  @impl true
  def init(opts) do
    # So a supervisor's shutdown runs `terminate/2`.
    Process.flag(:trap_exit, true)

    # No owner is this MC's own (`read_owner/1`): a stored anonymous fun would
    # point into the code a hot load purges.
    owner = Keyword.get(opts, :owner)

    # Tracking still on is a restart inside this MC, after a crash: a program may be
    # being recorded right now, so its record's `.tmp` is not this reap's to drop.
    # Only the tracking mark means that: after an unavailable boot no record
    # write can be in flight, so its restart reaps `.tmp` records like a boot.
    set_up(owner, match?(%{}, :persistent_term.get(__MODULE__, nil)))

    {:ok, %{programs: %{}, owner: owner}}
  end

  defp own_identity do
    pid = String.to_integer(System.pid())
    %{"pid" => pid, "started" => started(pid)}
  end

  defp read_owner(nil), do: own_identity()
  defp read_owner(owner) when is_function(owner), do: owner.()
  defp read_owner(owner), do: owner

  # A state from before the owner had a default holds an anonymous fun of the
  # code this load purges; calling it would crash the server. An owner given as
  # a value is no fun and is kept as it is.
  @impl true
  def code_change(_old, state, _extra) do
    owner =
      if is_function(state[:owner]),
        do: HalC2.Upgrade.kept_fun(state.owner),
        else: state[:owner]

    {:ok, Map.put(state, :owner, owner)}
  end

  # Nothing short of a restart of the MC finds a scope `scope_unmarked/1` refused for.
  defp set_up(owner, restart?) do
    case :persistent_term.get(__MODULE__, nil) do
      {:unavailable, :scope_unmarked} ->
        Logger.warning(
          "not starting programs until the MC restarts: an agent scope is unrecorded"
        )

      _ ->
        set_up_tracking(owner, restart?)
    end
  end

  defp set_up_tracking(owner, restart?) do
    # A reap still owed (scopes that could not be listed or stopped) is owed until one
    # succeeds: a probe that now finds no user manager does not settle it.
    owed? = :persistent_term.get(__MODULE__, nil) == {:unavailable, :scopes_unreaped}
    unless restart?, do: Scopes.probe!()
    owner = read_owner(owner)
    dir = dir()

    # Nothing here may stop the MC from booting (cf. `reap_one/1`): a records dir
    # that cannot be made (a parent that is a file, a read-only or full filesystem)
    # must not raise out of `init/1`, where a restart would burn through the
    # supervisor's restart intensity and take the application down. The boot goes
    # on, but tracking is marked unavailable, so program starts fail closed (see
    # the moduledoc) instead of running untracked for the whole boot.
    case mkdir(dir) do
      :ok ->
        scopes = if restart?, do: :ok, else: reap_scopes(dir, owed?)
        reap(dir, restart?)

        # Without its own start time no later boot could tell this MC from one that reused
        # its pid, so its records could get a live MC's programs killed: track nothing.
        # On Windows no start time can ever be read, so programs there run
        # untracked by design; anywhere else the same unavailable mark applies.
        # Published once, the reap's outcome included: starts read the mark without
        # this service, so an interim one would let them through.
        case scopes do
          {:error, reason} ->
            Logger.warning("not starting programs: agent scopes left running: #{inspect(reason)}")
            publish({:unavailable, :scopes_unreaped})

          :ok ->
            cond do
              owner["started"] ->
                publish(%{dir: dir, owner: owner})

              HalC2.Paths.platform() == :windows ->
                Logger.warning("not tracking programs: this MC's start time cannot be read")
                publish(nil)

              true ->
                Logger.warning("not tracking programs: this MC's start time cannot be read")
                publish({:unavailable, :no_start_time})
            end
        end

      :error ->
        # As the no-start-time branch: on Windows programs run untracked by
        # design, so an unmakeable dir is not a reason to refuse every start. A reap
        # owed stays owed: no reap ran.
        cond do
          HalC2.Paths.platform() == :windows -> publish(nil)
          owed? -> publish({:unavailable, :scopes_unreaped})
          true -> publish({:unavailable, :no_records_dir})
        end
    end
  end

  # A hold the reap itself set (`scope_unmarked/1`) outlasts what the setup found.
  defp publish(mark) do
    cond do
      :persistent_term.get(__MODULE__, nil) == {:unavailable, :scope_unmarked} -> :ok
      mark == nil -> :persistent_term.erase(__MODULE__)
      true -> HalC2.PersistentTerm.put(__MODULE__, mark)
    end
  end

  defp mkdir(dir) do
    HalC2.Paths.mkdir_private!(dir)
    :ok
  rescue
    e ->
      Logger.warning("not tracking programs: cannot create #{dir}: #{Exception.message(e)}")

      :error
  end

  # Here rather than in the caller, so concurrent starts cannot reap twice, and the
  # ones behind the attempt that succeeded find tracking on and do nothing. Reaps like
  # a boot: the mark said no record write was in flight. One that began just before a
  # crash and a failed `init/1` is at worst a live MC's record, which is kept, or a
  # half-written `.tmp`, dropped, whose rename then fails and is written again.
  @impl true
  def handle_call(:retry_setup, _from, state) do
    case :persistent_term.get(__MODULE__, nil) do
      # Set up as far as the start time, reap included: without it there is no more to do.
      {:unavailable, :no_start_time} ->
        if read_owner(state.owner)["started"],
          do: set_up(state.owner, false),
          else: Logger.warning("not tracking programs: this MC's start time cannot be read")

      {:unavailable, _} ->
        set_up(state.owner, false)

      _tracking ->
        :ok
    end

    reply =
      case :persistent_term.get(__MODULE__, nil) do
        {:unavailable, reason} -> {:error, reason}
        _tracking -> :ok
      end

    {:reply, reply, state}
  end

  def handle_call({:refuse, mark, reason}, _from, state),
    do: {:reply, put_refusal(mark, reason), state}

  @impl true
  def handle_cast({:watch, proc, path}, state) do
    ref = Process.monitor(proc)
    {:noreply, put_in(state.programs[ref], {path, nil})}
  end

  def handle_cast({:watch, proc, path, scope}, state) do
    ref = Process.monitor(proc)
    {:noreply, put_in(state.programs[ref], {path, scope})}
  end

  def handle_cast({:watch_durable, proc, dir}, state) do
    ref = Process.monitor(proc)
    {:noreply, put_in(state.programs[ref], {:durable, dir})}
  end

  # Removes only record files `record/6` wrote under `dir/0`, named from an OS pid.
  # sobelow_skip ["Traversal.FileModule"]
  @impl true
  def handle_info({:DOWN, ref, :process, _proc, _reason}, state) do
    {entry, programs} = Map.pop(state.programs, ref)

    case entry do
      nil ->
        :ok

      {:durable, dir} ->
        unless HalC2.Orchestration.Recovery.stopping?(),
          do: HalC2.Subprocess.Durable.kill_dir(dir)

      {path, scope} ->
        if scope, do: Scopes.stop(scope, :no_block)
        File.rm(path)

      path when is_binary(path) ->
        File.rm(path)
    end

    {:noreply, %{state | programs: programs}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Stopped on purpose, programs are untracked again. A crash keeps tracking on, so
  # the programs started before the supervisor brings this back are still recorded.
  # The ones still running then lose their monitors, so their records stay on disk until
  # the next boot reaps them. They name this MC, which that boot finds gone: leave them.
  @impl true
  def terminate(reason, _state) do
    if reason in [:normal, :shutdown] or match?({:shutdown, _}, reason) do
      :persistent_term.erase(__MODULE__)
      Scopes.reset()
    end
  end

  # Durable programs whose scope an earlier stop could not end come first: their dirs
  # were kept for this (`Durable.retry_unstopped/0`), and they are no longer spared.
  defp reap_scopes(dir, owed?) do
    with {:available, true} <- {:available, Scopes.available?()},
         [] <- HalC2.Subprocess.Durable.retry_unstopped(),
         {:ok, live} <- live_record_scopes(dir),
         {:ok, scopes} <- Scopes.list() do
      keep = MapSet.union(live, HalC2.Subprocess.Durable.all_scopes())
      orphans = Enum.reject(scopes, &MapSet.member?(keep, &1))
      failed = for unit <- orphans, Scopes.stop(unit, :kill) != :ok, do: unit

      if orphans != [],
        do: Logger.warning("stopped #{length(orphans)} agent scopes an earlier MC left running")

      if failed == [], do: :ok, else: {:error, {:not_stopped, failed}}
    else
      # No user manager: nothing runs in a scope, unless a reap was owed, whose scopes
      # may still be running where this boot cannot see them.
      {:available, false} -> if owed?, do: {:error, :no_user_manager}, else: :ok
      [_ | _] = failed -> {:error, {:not_stopped, failed}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp live_record_scopes(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.reduce_while(names, {:ok, MapSet.new()}, fn name, {:ok, acc} ->
          if name =~ ~r/^\d+-\d+\.json(\.tmp)?$/ do
            case read_live_scope(Path.join(dir, name)) do
              {:ok, nil} -> {:cont, {:ok, acc}}
              {:ok, scope} -> {:cont, {:ok, MapSet.put(acc, scope)}}
              {:error, reason} -> {:halt, {:error, reason}}
            end
          else
            {:cont, {:ok, acc}}
          end
        end)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Reads only record files listed under `dir/0`, the MC's own state directory.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_live_scope(path) do
    case File.read(path) do
      {:ok, text} ->
        case JSON.decode(text) do
          {:ok, %{"mc" => %{"pid" => _, "started" => _} = owner, "scope" => scope}}
          when is_binary(scope) ->
            {:ok, if(running?(owner), do: scope, else: nil)}

          _ ->
            {:ok, nil}
        end

      {:error, :enoent} ->
        {:ok, nil}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp reap(dir, restart?) do
    names =
      case File.ls(dir) do
        {:ok, names} ->
          names

        {:error, reason} ->
          Logger.warning("could not list #{dir}, left for the next boot: #{reason}")
          []
      end

    # Only names this module writes are records; anything else in the dir (a file a
    # user or another tool put there) is not this boot's to remove.
    killed =
      for name <- names,
          name =~ ~r/^\d+-\d+\.json(\.tmp)?$/,
          not (restart? and String.ends_with?(name, ".tmp")),
          path = Path.join(dir, name),
          reap_one(path) == :killed,
          do: path

    if killed != [],
      do: Logger.warning("killed #{length(killed)} programs an earlier MC left running")
  end

  @doc """
  Kills program `os_pid`, which this MC runs, as a boot kills one an earlier MC left
  (`reap_record/2`): its process group with SIGKILL, then what carries its mark. For
  the user's Force stop (`HalC2.Subprocess.kill_thread/2`). `:killed`, `:gone`, or
  `:kept` for one that could not be proven gone.
  """
  # Reads only a record file `record/6` wrote under `dir/0`, named from an integer OS pid.
  # sobelow_skip ["Traversal.FileModule"]
  def kill_program(os_pid) when is_integer(os_pid) and os_pid > 1 do
    record =
      with [path | _] <- Path.wildcard(Path.join(dir(), "#{os_pid}-*.json")),
           {:ok, text} <- File.read(path),
           {:ok, %{"started" => started} = record} <- JSON.decode(text) do
        {path, started, record["mark"]}
      else
        _ -> nil
      end

    case {process_result(os_pid), record} do
      {{:ok, {_state, started, group}}, {path, started, mark}} ->
        kill(path, os_pid, started, group == os_pid, mark)

      # Not recorded (tracking off): the program and its group, nothing it marked.
      {{:ok, {_state, started, group}}, _} ->
        send_kill(os_pid, started, group == os_pid)
        if await_left(os_pid, started), do: :killed, else: :kept

      {:unknown, _} ->
        :kept

      {_gone, {path, started, mark}} ->
        sweep(path, :any, mark, started)

      {_gone, nil} ->
        :gone
    end
  end

  def kill_program(_os_pid), do: :gone

  @doc false
  # `-KILL`, not `-s KILL`: the one-dash form is the one both GNU and BSD `kill`
  # take as separate argv entries, with `--` before a negative (group) pid.
  # The group first, when the program still leads it: the leader's pid names
  # it. Pinned in a test, like `ps_args/1`.
  def kill_args(pid, leader?) do
    targets = if leader?, do: ["-#{pid}", "#{pid}"], else: ["#{pid}"]
    ["-KILL", "--" | targets]
  end

  @pid_kill "hal-c2-pid-kill"
  @not_that_process 3
  # Its verdicts: delivered, failed, and no longer that process. Any other status (no
  # pidfds in the kernel, a binary that will not load) says nothing about the program.
  @pid_kill_verdicts [0, 1, @not_that_process]
  # Built by `mise run build:pid-kill` in a checkout; a release bundles it in priv/bin.
  @pid_kill_checkout Path.expand("../../../../../native/pid-kill/target", __DIR__)

  # The helper binary: the configured one (`false` for none), the release's, or the
  # checkout's. Never PATH's: it decides what gets killed.
  defp pid_kill_helper do
    case Application.get_env(:hal_c2, :pid_kill_helper) do
      false ->
        nil

      configured ->
        [
          configured,
          Application.app_dir(:hal_c2, "priv/bin/#{@pid_kill}"),
          Path.join([@pid_kill_checkout, "release", @pid_kill]),
          Path.join([@pid_kill_checkout, "debug", @pid_kill])
        ]
        |> Enum.find(&(is_binary(&1) and File.regular?(&1)))
    end
  end

  # SIGKILLs the process `pid` that started at `started`, and the group it leads with
  # `leader?`: `{output, status}`, non-zero when any of it was not delivered.
  defp send_kill(pid, started, leader?) do
    helper = pid_kill_helper()

    case helper && pid_kill(helper, pid, started, leader?) do
      {_out, status} = result when status in @pid_kill_verdicts -> result
      _ -> HalC2.Executable.cmd("kill", kill_args(pid, leader?), stderr_to_stdout: true)
    end
  end

  # A start time here is `<boot>:<ticks>`, the boot having been compared with this one's.
  defp pid_kill(helper, pid, started, leader?) do
    ticks = started |> String.split(":") |> List.last()
    args = if(leader?, do: ["--group"], else: []) ++ ["#{pid}", ticks]
    System.cmd(helper, args, stderr_to_stdout: true)
  rescue
    # There at the check, but it cannot run (not executable, built for another machine).
    ErlangError -> nil
  end

  defp kill(path, pid, started, leader?, mark) do
    children = started_by(pid)

    # Killed, so the pid was the program's as its children were read, too.
    with :killed <- kill_it(path, pid, started, leader?, mark) do
      end_started(children, :sigkill)
      :killed
    end
  end

  # A program that survives keeps its record, so the next boot tries again.
  defp kill_it(path, pid, started, leader?, mark) do
    case send_kill(pid, started, leader?) do
      # It exited since the last read, and nothing was signalled, so what it left in
      # its group is still there.
      {_, @not_that_process} ->
        sweep(path, :any, mark, started)

      {_, 0} ->
        # Exit 0 proves the signal was delivered, not that the program died:
        # one in uninterruptible sleep takes SIGKILL only when it wakes. The
        # record goes only once the pid no longer holds that process (a
        # zombie keeping its start time keeps the record, as below, since its
        # group may have survived); nothing signals an outside process's
        # death, so that is awaited bounded rather than read once.
        if await_left(pid, started) do
          # What it ran in a session of its own is outside the group just killed.
          with :gone <- sweep(path, :any, mark, started), do: :killed
        else
          Logger.warning(
            "kill of #{pid}, which an earlier MC left running, was delivered but it is still there"
          )

          :kept
        end

      # One target failed (the group, when the program led none; a member it may not
      # signal), and the program may yet show as running for a moment after SIGKILL.
      # Only a pid no longer holding that process proves it gone: a zombie leader is
      # "not running" before any signal, while its group may have survived this one,
      # so its record is kept for the next boot rather than counted killed.
      {out, status} ->
        case process_result(pid) do
          # Still that process, or unreadable either way: not provably gone,
          # so the record stays for the next boot.
          {:ok, {_state, ^started, _group}} ->
            Logger.warning(
              "could not kill #{pid}, which an earlier MC left running: #{status} #{out}"
            )

            :kept

          :unknown ->
            Logger.warning(
              "could not kill #{pid}, which an earlier MC left running: #{status} #{out}" <>
                " (and its identity cannot be read, kept for the next boot)"
            )

            :kept

          _gone_or_reused ->
            with :gone <- sweep(path, :any, mark, started), do: :killed
        end
    end
  end

  defp await_left(pid, started, tries \\ 50) do
    case process_result(pid) do
      {:ok, {_state, ^started, _group}} -> await_left_again(pid, started, tries)
      :unknown -> await_left_again(pid, started, tries)
      _gone_or_reused -> true
    end
  end

  defp await_left_again(_pid, _started, 0), do: false

  defp await_left_again(pid, started, tries) do
    Process.sleep(10)
    await_left(pid, started, tries - 1)
  end

  # Nothing here may stop the MC from booting: a record that cannot be dealt with now
  # (unreadable, no `kill` to run) is kept for a later boot.
  defp reap_one(path) do
    case File.read(path) do
      {:ok, text} ->
        reap_record(path, JSON.decode(text))

      {:error, :enoent} ->
        :gone

      {:error, reason} ->
        Logger.warning("could not read #{path}, kept for the next boot: #{reason}")
        :kept
    end
  rescue
    e ->
      Logger.warning("could not reap #{path}, kept for the next boot: #{Exception.message(e)}")
      :kept
  end

  # A record that is not one this module writes is dropped.
  defp reap_record(
         path,
         {:ok,
          %{
            "pid" => pid,
            "started" => started,
            "mc" => %{"pid" => mc, "started" => mc_started} = owner
          } = record}
       )
       when is_integer(pid) and pid > 1 and is_binary(started) and is_integer(mc) and mc > 0 and
              is_binary(mc_started) do
    cond do
      # Never signal ourselves, and never a "program" that is its own MC: a corrupt
      # or crafted record (anything running as this user can write here) naming this
      # boot's pid with a matching start would otherwise have it kill its own group.
      pid == String.to_integer(System.pid()) or pid == mc ->
        File.rm(path)
        :gone

      running?(owner) ->
        :kept

      true ->
        # Read again right before the signal, with the group the program leads now.
        # The signal itself holds to this start time where it can (see the moduledoc).
        # Unreadable is not gone: the record stays for the next boot, as an
        # unreadable record does; dropping it would spare the orphan forever.
        case process_result(pid) do
          {:ok, {_state, ^started, group}} ->
            kill(path, pid, started, group == pid, record["mark"])

          :unknown ->
            :kept

          _gone_or_reused ->
            sweep(path, :any, record["mark"], started)
        end
    end
  end

  defp reap_record(path, _malformed) do
    File.rm(path)
    :gone
  end

  # The program is gone: kills what it left in its group (`:any` for every group, as
  # the mark alone names the program's descendants), until none is left. With no
  # `/proc` to read marks from, or no mark (a record from before marks), nothing can
  # be told from a stranger, so nothing is signalled.
  @doc """
  Kills what a program whose leader is gone left in `group` (`:any`: in every group), as
  a boot does for a record: the processes carrying `mark`, one pid at a time. `path`
  (`nil`: none) goes once none are left; `:kept` means some are, and it stays for the
  next boot. `since`, the program's start time (`started/1`), spares a sweep of `:any`
  reading what is older. Nothing is signalled on macOS (`end_started/2` is its part).
  """
  @sweep_ms 60_000
  # In a process of its own: the kill helper's port would leave its exit in the mailbox
  # of a caller that traps exits.
  def sweep_group(path, group, mark, since \\ nil) do
    {runner, ref} = spawn_monitor(fn -> exit({:swept, sweep(path, group, mark, since)}) end)

    receive do
      {:DOWN, ^ref, :process, ^runner, {:swept, outcome}} -> outcome
      {:DOWN, ^ref, :process, ^runner, _crash} -> :kept
    after
      # Its rounds end well before this, even on a machine too busy to read `/proc` fast.
      @sweep_ms ->
        Process.demonitor(ref, [:flush])
        Process.exit(runner, :kill)
        :kept
    end
  end

  @doc """
  Asks what a program that has ended left at work outside its process group `group` (nil:
  asks all of it) to end, the processes carrying `mark`, and gives it a second to, as a
  scope's stop does (`Scopes.stop/2`): SIGTERM ahead of the SIGKILL of `sweep_group/4`,
  which the caller runs next. `since` is as there, and nothing is asked on macOS.
  """
  @spec ask_moved(pos_integer | nil, String.t() | nil, String.t() | nil) :: :ok
  def ask_moved(group, mark, since) when is_binary(mark) and mark != "" do
    asked =
      if marks_read?() do
        {marked, _unreadable?, _strangers} =
          members(:any, {mark_entry(mark), since}, MapSet.new())

        for {pid, started} <- marked, ask(pid, started, group), do: {pid, started}
      else
        []
      end

    deadline = System.monotonic_time(:millisecond) + @ask_ms
    await_asked(asked, deadline)
  end

  def ask_moved(_group, _mark, _since), do: :ok

  # Read once more right before the signal, so a pid that came round again is spared.
  defp ask(pid, started, group) do
    case process_result(pid) do
      {:ok, {_state, ^started, own}} when own != group ->
        Exile.Process.Nif.nif_kill(pid, :sigterm)
        true

      _ ->
        false
    end
  end

  # Nothing signals an outside process's death, so it is looked for.
  defp await_asked(asked, deadline) do
    left = for {pid, started} <- asked, running_since?(pid, started), do: {pid, started}

    if left != [] and System.monotonic_time(:millisecond) < deadline do
      Process.sleep(10)
      await_asked(left, deadline)
    else
      :ok
    end
  end

  defp running_since?(pid, started),
    do: match?({:ok, {state, ^started, _}} when state not in ["Z", "X"], process_result(pid))

  @doc """
  Names in the log what of a stopped program is still running: the processes carrying its
  `mark`, in any group. `since` is as in `sweep_group/4`.
  """
  @spec log_left(String.t() | nil, String.t() | nil) :: :ok
  def log_left(mark, since) when is_binary(mark) and mark != "" do
    {left, _unreadable?, _strangers} = members(:any, {mark_entry(mark), since}, MapSet.new())
    if left != [], do: Logger.warning(still_running(left))
    :ok
  end

  def log_left(_mark, _since), do: :ok

  # Each by its pid and its program's name, never its arguments, which may hold a secret.
  # The path is made of a pid read from /proc, never of anything a client sends.
  # sobelow_skip ["Traversal.FileModule"]
  defp still_running(left) do
    names =
      Enum.map_join(Enum.sort(left), ", ", fn {pid, _started} ->
        case File.read("/proc/#{pid}/comm") do
          {:ok, name} -> "#{pid} (#{name |> String.replace_invalid() |> String.trim()})"
          _ -> "#{pid}"
        end
      end)

    "processes of a stopped program are still running after a kill: #{names}"
  end

  defp mark_entry(mark), do: "#{@mark_var}=#{mark}"

  # `since`, the program's start time: nothing it started can be older, so a sweep of
  # `:any` reads no environ of a process that is.
  defp sweep(path, group, mark, since) when is_binary(mark) and mark != "" do
    if marks_read?() do
      sweep(path, group, {mark_entry(mark), since}, 50, :gone, MapSet.new())
    else
      drop_record(path)
      :gone
    end
  end

  defp sweep(path, _group, _mark, _since) do
    drop_record(path)
    :gone
  end

  @doc """
  The pid of something a program left at work in the folder `dir` (a canonical path): a
  process with `entry` in its environment (`{name, value}`, which the program was started
  with), in any group, whose working directory or an open file is `dir` or inside it. nil
  when there is none, and where nobody can look (no `/proc`, as on macOS). Nothing is
  signalled. A process whose environment, working directory or files cannot be read, as
  an agent that protects its memory, is not seen.

  What is found has about `wait` ms to go first: one just killed takes a moment to.
  """
  @spec left_behind({String.t(), String.t()}, String.t(), integer) :: pos_integer | nil
  def left_behind({name, value}, dir, wait),
    do: look({"#{name}=#{value}", dir}, wait, 10, MapSet.new())

  # `strangers`: the pids known not to count, not read again, so each look reads only
  # what is new. A process gone by the time it was read may have started another since
  # the listing, so after a look that met one comes another, `again` times at most: where
  # short-lived processes come and go all the time, every look meets one.
  defp look(sought, wait, again, strangers) do
    names = with {:ok, names} <- File.ls("/proc"), do: names, else: (_ -> [])

    found =
      names
      |> Enum.filter(&(&1 =~ ~r/^\d+$/ and &1 not in strangers))
      |> Enum.group_by(&trace(&1, sought))

    strangers = MapSet.union(strangers, MapSet.new(found[:stranger] || []))

    cond do
      found[:left] && wait > 0 ->
        # Nothing signals an outside process's death.
        Process.sleep(10)
        look(sought, wait - 10, again, strangers)

      left = found[:left] ->
        left |> hd() |> String.to_integer()

      found[:gone] && again > 0 ->
        Process.sleep(10)
        look(sought, wait, again - 1, strangers)

      true ->
        nil
    end
  end

  # `pid` is a number listed in `/proc`. One `:outside` may still move into the folder.
  # sobelow_skip ["Traversal.FileModule"]
  defp trace(pid, {entry, dir}) do
    with {:ok, {state, _, _}} when state not in ["Z", "X"] <- process_result(pid),
         {:ok, environ} <- File.read("/proc/#{pid}/environ"),
         # Empty also for a moment while the process starts a program.
         true <- environ == "" or has?(environ, entry),
         {:ok, cwd} <- link("/proc/#{pid}/cwd"),
         {:ok, fds} <- File.ls("/proc/#{pid}/fd") do
      open = for fd <- fds, {:ok, path} <- [link("/proc/#{pid}/fd/#{fd}")], do: path
      if Enum.any?([cwd | open], &inside?(&1, dir)), do: :left, else: :outside
    else
      :gone -> :gone
      {:error, reason} when reason in [:enoent, :esrch] -> :gone
      _ -> :stranger
    end
  end

  # A name that is not UTF-8 comes as its bytes.
  defp link(path) do
    with {:ok, target} when is_list(target) <- :file.read_link_all(path),
         do: {:ok, List.to_string(target)}
  end

  # The kernel marks the path of what was deleted.
  defp inside?(path, dir),
    do: path in [dir, dir <> " (deleted)"] or String.starts_with?(path, dir <> "/")

  # Marks are read afresh each round, so a command that forked meanwhile is caught and
  # each pid is signalled right after its mark is read. A sweep of `:any` does not read
  # a process found without the mark again (`strangers`): what it inherited at its
  # start does not change.
  # Nothing signals an outside process's death, so the result is awaited, bounded, as in
  # `await_left/3`; what stays keeps the record for the next boot.
  defp sweep(path, group, entry, tries, outcome, strangers) do
    case members(group, entry, strangers) do
      {[], false, _strangers} ->
        drop_record(path)
        outcome

      {[], true, _strangers} when tries == 0 ->
        Logger.warning(
          "what a stopped program left in #{if group == :any, do: "any group", else: "group #{group}"} could not be read"
        )

        :kept

      {left, _unreadable?, _strangers} when tries == 0 ->
        Logger.warning(still_running(left))
        :kept

      {[], true, strangers} ->
        Process.sleep(10)
        sweep(path, group, entry, tries - 1, outcome, strangers)

      {pids, _unreadable?, strangers} ->
        for {pid, started} <- pids, do: send_kill(pid, started, false)

        Process.sleep(10)
        sweep(path, group, entry, tries - 1, :killed, strangers)
    end
  end

  # `path` is a record of `dir/0` or a durable program's meta, never a caller's input.
  # sobelow_skip ["Traversal.FileModule"]
  defp drop_record(nil), do: :ok
  defp drop_record(path), do: File.rm(path)

  # `{{pid, start time} of the running processes in group that carry entry, never this
  # MC itself; whether a marked process could not be placed}`. No listing of `/proc` proves nothing, so it counts
  # as unreadable.
  defp members(group, {entry, since}, strangers) do
    case File.ls("/proc") do
      {:ok, names} ->
        me = System.pid()

        for name <- names, name != me, name =~ ~r/^\d+$/, reduce: {[], false, strangers} do
          {pids, unreadable?, strangers} ->
            process = process_result(name)

            seen? =
              case process do
                {:ok, {_state, started, _group}} when group == :any ->
                  MapSet.member?(strangers, {name, started}) or older?(started, since)

                _ ->
                  false
              end

            outcome =
              if seen?,
                do: :stranger,
                else: member(process, group, fn -> marked?(name, entry) end)

            case {outcome, process} do
              {:member, {:ok, {_state, started, _group}}} ->
                {[{String.to_integer(name), started} | pids], unreadable?, strangers}

              {:unreadable, _} ->
                {pids, true, strangers}

              {:stranger, {:ok, {_state, started, _group}}} when group == :any ->
                {pids, unreadable?, MapSet.put(strangers, {name, started})}

              {:stranger, _} ->
                {pids, unreadable?, strangers}
            end
        end

      {:error, _} ->
        {[], true, strangers}
    end
  end

  @doc false
  # Whether start time `started` is before `since`: both `<boot>:<ticks>`, never across
  # boots, whose ticks do not compare, or both `ps`'s `lstart` in the C locale and UTC
  # (macOS), to the second. Both are cut down to their unit, so only a start in an
  # earlier one is surely before.
  def older?(_started, nil), do: false

  def older?(started, since) do
    case {instant(started), instant(since)} do
      {{clock, at}, {clock, since_at}} -> at < since_at
      _ -> false
    end
  end

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)
  defp instant(stamp) when is_binary(stamp) do
    with [boot, ticks] <- String.split(stamp, ":"),
         {ticks, ""} <- Integer.parse(ticks) do
      {boot, ticks}
    else
      _ -> lstart(stamp)
    end
  end

  defp instant(_stamp), do: nil

  defp lstart(stamp) do
    with [_weekday, month, day, time, year] <- String.split(stamp),
         index when is_integer(index) <- Enum.find_index(@months, &(&1 == month)),
         {day, ""} <- Integer.parse(day),
         {year, ""} <- Integer.parse(year),
         {:ok, date} <- Date.new(year, index + 1, day),
         {:ok, time} <- Time.from_iso8601(time),
         {:ok, at} <- NaiveDateTime.new(date, time) do
      {:utc, NaiveDateTime.diff(at, ~N[1970-01-01 00:00:00])}
    else
      _ -> nil
    end
  end

  @doc false
  # What a process read from `/proc` is to a sweep of `group`. An unreadable stat holds
  # the sweep up only when the process has the mark: a stranger's (another user's under
  # `hidepid`, which stays that way) must not keep the record at every boot. `marked?`
  # is a function so most processes, in other groups, have no environ read.
  def member({:ok, {state, _started, group}}, group, marked?) when state not in ["Z", "X"],
    do: if(marked?.(), do: :member, else: :stranger)

  def member({:ok, {state, _started, _group}}, :any, marked?) when state not in ["Z", "X"],
    do: if(marked?.(), do: :member, else: :stranger)

  def member(:unknown, _group, marked?), do: if(marked?.(), do: :unreadable, else: :stranger)
  def member(_other, _group, _marked?), do: :stranger

  # An environ that cannot be read (another user's, one exiting) carries no mark we
  # can prove. Compared whole, so no other variable's value can pass for it.
  defp marked?(pid, entry) do
    case File.read("/proc/#{pid}/environ") do
      {:ok, environ} -> has?(environ, entry)
      {:error, _} -> false
    end
  end

  defp has?(environ, entry), do: entry in :binary.split(environ, <<0>>, [:global])
end
