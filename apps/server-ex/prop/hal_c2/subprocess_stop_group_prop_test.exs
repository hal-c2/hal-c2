defmodule HalC2.SubprocessStopGroupPropTest do
  @moduledoc """
  `HalC2.Subprocess.stop/2` against its promise, as upstream #12513 asks: whichever of
  the helpers the programs started ignore SIGTERM, stopping one program leaves nothing of
  its process group running, and every other program and its helper still run. Each
  program leaves its helper in its own group, as a provider's app-server does, a helper
  may scrub the program's mark from its environment, and one may keep the program's
  stdout. Each keeps every fd its program had beyond stdio, so a stop fails here if the
  program was given one of the port's (hal-c2/hal-c2#3301). A helper may also leave for
  a session of its own, as a shell with job control moves a background job: with no user
  manager, so no scope to hold it, the stop of the agent that started it, and its exit,
  end it by its mark (upstream #34505), so a scrubbed one, and one of a program stopped
  in the MC's other ways, is left. On macOS, which `:os_type` stands in for, no mark is
  read and the stop ends it as the agent's descendant (hal-c2/hal-c2#1483), scrubbed or
  not; there it is left by the agent's own exit, after which no parent names it.

  The stopped program's handle on its group, given the id of a program started after it
  (as a group that took the id once the program was reaped would have, hal-c2/hal-c2#3305),
  signals nothing.

  The MC's other group stops keep the same promise (hal-c2/hal-c2#3399), so a run stops
  its program as one of them does: git's stop through the run's claim
  (`HalC2.Git.stop_children/1`), a clone's (`HalC2.ProjectClones.kill/1`), or a login
  shell's, which kills what the shell left in its group once the shell has exited
  (`HalC2.LoginShell`). There only the mark, or a start before the shell was last seen,
  shows a helper is the shell's, so a scrubbed helper that started after is left. Each
  given the id of a later program signals nothing: git's through a claim with the run's
  mark that names it.

  A program may also exit on its own, its owner taking the exit as the MC's owners do,
  from its mailbox (`Subprocess.exit_status/2`) or by waiting for it
  (`Subprocess.exited/2`): what it left in its group goes then either way, as after a
  login shell's exit, so a helper that kept its stdout no longer keeps its reader going
  (hal-c2/hal-c2#3441, hal-c2/hal-c2#3486). A stop after any of these exits returns at
  once (hal-c2/hal-c2#3444).
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Subprocess
  alias HalC2.Subprocess.Orphans
  alias HalC2.Test.FakeSystemd

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  # The program starts a helper that says its pid and sleeps, ignoring SIGTERM when told
  # to ($1 = 1), then reads stdin until it closes. The helper lets go of the program's
  # stdio, so only the group ties it to the program. A scrubbed helper ($2 = 1) runs
  # without the program's mark; one that keeps stdout ($3 = 1) holds the pipe the
  # program's reader reads; one that moves ($4 = 1) leads a session and group of its own.
  @program """
  helper='[ "$0" = 1 ] && trap "" TERM; echo $$; exec sleep 1000 </dev/null 2>/dev/null'
  [ "$3" = 1 ] || helper="$helper >/dev/null"
  move=; [ "$4" = 1 ] && move=setsid
  if [ "$2" = 1 ]; then env -u HAL_C2_PROGRAM_ID $move sh -c "$helper" "$1" &
  else $move sh -c "$helper" "$1" &
  fi
  while read l; do :; done
  """

  property "a stopped program's group is gone, and no other program's is touched",
    numtests: HalC2.Prop.numtests(20) do
    forall {helpers, pick, how, macos?} <- frequency([{3, any_stop()}, {1, moved_on_macos()}]) do
      HalC2.Prop.scratch_home("stop-group")
      os = if macos?, do: [os_type: {:unix, :darwin}], else: []
      FakeSystemd.install!([probe: {:error, "no bus"}] ++ os)
      programs = Enum.map(helpers, &start/1)
      stopped = rem(pick, length(programs))
      {sub, pid, helper} = Enum.at(programs, stopped)
      {_, scrubbed, _, moved} = Enum.at(helpers, stopped)
      handle = sub.group

      # Only a start before the stop last saw the program proves a scrubbed helper is its,
      # so the stop comes ticks after every helper's.
      for {_, _, helper} <- programs, do: past(Orphans.started(helper))

      # A login shell, or a program that exited on its own, is last seen as it starts: a
      # scrubbed helper that started after is not provably its, and is left.
      started_before_seen = Orphans.older?(Orphans.started(helper), handle.seen)

      moved_left? =
        if macos?, do: how != :stop, else: scrubbed or how in [:git, :clone, :login]

      kept =
        if (moved and moved_left?) or
             (not moved and how in [:login, :exits, :exited] and scrubbed and
                not started_before_seen),
           do: [helper],
           else: []

      stop(how, sub, pid, kept)
      # An exit ends a moved helper, which leads its own group, without waiting.
      if moved and kept == [],
        do: Subprocess.group_gone?(helper, System.monotonic_time(:millisecond) + 5_000)

      {[_], others} =
        programs |> Enum.with_index() |> Enum.split_with(&(elem(&1, 1) == stopped)) |> strip()

      left = for p <- [pid, helper], not Orphans.gone?(p), do: p

      signalled =
        for {{_, p, _}, i} <- Enum.with_index(programs),
            i > stopped,
            reused(how, sub, p) != :gone,
            do: p

      killed = for {_, p, h} <- others, q <- [p, h], Orphans.gone?(q), do: q

      for p <- kept, do: Exile.Process.Nif.nif_kill(p, :sigkill)
      # The login and exit stops took the program's exit already, which this stop returns
      # at once on.
      if how != :stop, do: Subprocess.stop(sub)

      for {other, _, other_helper} <- others do
        Subprocess.stop(other)
        # A scrubbed one that moved is nobody's to end but this test's.
        Exile.Process.Nif.nif_kill(other_helper, :sigkill)
      end

      FakeSystemd.uninstall!()
      HalC2.Prop.restore_env()

      (left == kept and signalled == [] and killed == [])
      |> when_fail(
        IO.puts(
          "helpers {ignores TERM, scrubbed, keeps stdout, moves}: #{inspect(helpers)}, " <>
            "stopped #{stopped} " <>
            "by #{how}#{if macos?, do: " on macOS"}; left running: #{inspect(left)} (kept #{inspect(kept)}), " <>
            "reused groups signalled: #{inspect(signalled)}, others killed: #{inspect(killed)}"
        )
      )
    end
  end

  defp helper, do: {boolean(), boolean(), boolean(), boolean()}

  defp any_stop do
    {resize(3, non_empty(list(helper()))), nat(),
     oneof([:stop, :git, :clone, :login, :exits, :exited]), boolean()}
  end

  # What `any_stop/0` rarely draws: the one stop on macOS that ends a helper by its parent.
  defp moved_on_macos, do: {[{boolean(), boolean(), boolean(), true}], 0, :stop, true}

  # Stops `sub` as `how` stops its program, and returns once its group is gone, but for
  # the helpers `kept`.
  defp stop(:stop, sub, _pid, _kept), do: Subprocess.stop(sub)

  defp stop(:git, sub, pid, _kept) do
    key = {:prop, System.unique_integer()}
    claim(key, sub.group.mark, pid)
    HalC2.Git.stop_children(key)
  end

  defp stop(:clone, sub, _pid, _kept) do
    HalC2.ProjectClones.kill({sub.proc, sub.group})
    Subprocess.group_gone?(sub.group, System.monotonic_time(:millisecond) + 5_000)
  end

  # `HalC2.LoginShell` takes its port's exit itself, so its stop alone ends the group.
  defp stop(:login, sub, _pid, kept) do
    ref = sub.proc.exit_ref
    Exile.Process.close_stdin(sub.proc)

    receive do
      {^ref, {:ok, _}} -> :ok
    after
      5_000 -> raise "the shell did not exit"
    end

    Subprocess.signal_group(Subprocess.confirm_group(sub.group), :sigkill)

    if kept == [],
      do: Subprocess.group_gone?(sub.group, System.monotonic_time(:millisecond) + 5_000)
  end

  # The program ends once its input does, and its owner takes the exit as the MC's owners
  # do, from its mailbox (`:exits`) or by waiting for it (`:exited`); its reader then
  # ends, unless a helper that is not provably the program's (`kept`) keeps its stdout.
  defp stop(how, sub, _pid, kept) when how in [:exits, :exited] do
    reader = sub.reader
    Subprocess.ack(sub)
    Exile.Process.close_stdin(sub.proc)
    {:ok, _} = take_exit(how, sub)

    if kept == [] do
      receive do
        {:subprocess_eof, ^reader} -> :ok
      after
        5_000 -> raise "its reader kept reading after the program exited"
      end

      Subprocess.group_gone?(sub.group, System.monotonic_time(:millisecond) + 5_000)
    end
  end

  defp take_exit(:exited, sub) do
    with :running <- Subprocess.exited(sub, 5_000), do: raise("the program did not exit")
  end

  defp take_exit(:exits, sub) do
    ref = sub.proc.exit_ref

    receive do
      {^ref, _} = exit -> Subprocess.exit_status(sub, exit)
    after
      5_000 -> raise "the program did not exit"
    end
  end

  # What the stopped program's stop does to a group that took the id `p`: `:gone` when it
  # leaves it alone.
  defp reused(:git, sub, p) do
    key = {:prop, System.unique_integer()}
    claim(key, sub.group.mark, p)
    HalC2.Git.stop_children(key)
    if Orphans.gone?(p), do: :ok, else: :gone
  end

  defp reused(:clone, sub, p) do
    HalC2.ProjectClones.kill({sub.proc, %{sub.group | id: p}})
    if Orphans.gone?(p), do: :ok, else: :gone
  end

  defp reused(_how, sub, p), do: Subprocess.signal_group(%{sub.group | id: p}, :sigkill)

  # A claim on a run of `key` with `mark`, as the program that leads `pid`'s group makes.
  defp claim(key, mark, pid) do
    dir = Path.join(HalC2.Paths.state_dir(), "git")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "#{System.pid()}-#{:erlang.phash2(key)}.#{mark}.#{pid}"), "")
  end

  # Starts a program, ticks after the last one, as a program that has a pid next starts
  # after the one before had it; returns it with its pid and its helper's.
  defp start({ignores, scrubbed, keeps_stdout, moves}) do
    past(Process.get(:last_seen))

    flags = Enum.map([ignores, scrubbed, keeps_stdout, moves], &flag/1)
    {:ok, sub} = Subprocess.start(["sh", "-c", @program, "program" | flags])

    Process.put(:last_seen, sub.group.seen)

    reader = sub.reader

    receive do
      {:subprocess_lines, ^reader, [line]} ->
        {sub, Subprocess.os_pid(sub), String.to_integer(String.trim(line))}
    after
      5_000 -> raise "the helper said no pid"
    end
  end

  defp flag(on), do: if(on, do: "1", else: "0")

  # Returns once the clock is past `started`'s tick.
  defp past(nil), do: :ok
  defp past(started), do: unless(Orphans.older?(started, Orphans.stamp()), do: past(started))

  defp strip({stopped, others}),
    do: {Enum.map(stopped, &elem(&1, 0)), Enum.map(others, &elem(&1, 0))}
end
