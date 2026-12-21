defmodule HalC2.SubprocessStopGroupPropTest do
  @moduledoc """
  `HalC2.Subprocess.stop/2` against its promise, as upstream #12513 asks: whichever of
  the helpers the programs started ignore SIGTERM, stopping one program leaves nothing of
  its process group running, and every other program and its helper still run. Each
  program leaves its helper in its own group, as a provider's app-server does, a helper
  may scrub the program's mark from its environment, and one may keep the port's fds 3
  and 4, as a helper started without close-on-exec does (hal-c2/hal-c2#3301).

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
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Subprocess
  alias HalC2.Subprocess.Orphans

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  # The program starts a helper that says its pid and sleeps, ignoring SIGTERM when told
  # to ($1 = 1), then reads stdin until it closes. The helper lets go of the program's
  # pipes, so only the group ties it to the program. A scrubbed helper ($2 = 1) runs
  # without the program's mark; one that keeps the fds ($3 = 1) holds the port's fds 3
  # and 4, which Exile waits on for the exit of a program that kept them.
  @program """
  helper='[ "$0" = 1 ] && trap "" TERM; echo $$; exec sleep 1000 </dev/null >/dev/null 2>&1'
  [ "$3" = 1 ] || helper="$helper 3>&- 4>&-"
  if [ "$2" = 1 ]; then env -u HAL_C2_PROGRAM_ID sh -c "$helper" "$1" &
  else sh -c "$helper" "$1" &
  fi
  while read l; do :; done
  """

  property "a stopped program's group is gone, and no other program's is touched",
    numtests: HalC2.Prop.numtests(10) do
    forall {helpers, pick, how} <-
             {resize(3, non_empty(list({boolean(), boolean(), boolean()}))), nat(),
              oneof([:stop, :git, :clone, :login])} do
      HalC2.Prop.scratch_home("stop-group")
      programs = Enum.map(helpers, &start/1)
      stopped = rem(pick, length(programs))
      {sub, pid, helper} = Enum.at(programs, stopped)
      {_, scrubbed, _} = Enum.at(helpers, stopped)
      handle = sub.group

      # Only a start before the stop last saw the program proves a scrubbed helper is its,
      # so the stop comes ticks after every helper's.
      for {_, _, helper} <- programs, do: past(Orphans.started(helper))

      # A login shell is last seen as it starts: a scrubbed helper that started after is
      # not provably its, and is left.
      kept =
        if how == :login and scrubbed and not Orphans.older?(Orphans.started(helper), handle.seen),
          do: [helper],
          else: []

      stop(how, sub, pid, kept)

      {[_], others} =
        programs |> Enum.with_index() |> Enum.split_with(&(elem(&1, 1) == stopped)) |> strip()

      left = for p <- [pid, helper], not Orphans.gone?(p), do: p

      signalled =
        for {{_, p, _}, i} <- Enum.with_index(programs),
            i > stopped,
            reused(how, sub, p) != :gone,
            do: p

      killed = for {_, p, h} <- others, q <- [p, h], Orphans.gone?(q), do: q

      for p <- kept, do: System.cmd("kill", ["-KILL", "#{p}"])
      # The login stop took the shell's exit already, as `HalC2.LoginShell` takes its port's.
      if how in [:git, :clone], do: Subprocess.stop(sub)
      for {other, _, _} <- others, do: Subprocess.stop(other)
      HalC2.Prop.restore_env()

      (left == kept and signalled == [] and killed == [])
      |> when_fail(
        IO.puts(
          "helpers {ignores TERM, scrubbed, keeps fds}: #{inspect(helpers)}, stopped #{stopped} " <>
            "by #{how}; left running: #{inspect(left)} (kept #{inspect(kept)}), " <>
            "reused groups signalled: #{inspect(signalled)}, others killed: #{inspect(killed)}"
        )
      )
    end
  end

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

  defp stop(:login, sub, _pid, kept) do
    Exile.Process.close_stdin(sub.proc)
    with :running <- Subprocess.exited(sub, 5_000), do: raise("the shell did not exit")
    Subprocess.signal_group(Subprocess.confirm_group(sub.group), :sigkill)

    if kept == [],
      do: Subprocess.group_gone?(sub.group, System.monotonic_time(:millisecond) + 5_000)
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
  defp start({ignores, scrubbed, keeps_fds}) do
    past(Process.get(:last_seen))

    flags = Enum.map([ignores, scrubbed, keeps_fds], &flag/1)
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
