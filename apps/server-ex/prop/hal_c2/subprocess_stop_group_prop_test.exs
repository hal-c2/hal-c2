defmodule HalC2.SubprocessStopGroupPropTest do
  @moduledoc """
  `HalC2.Subprocess.stop/2` against its promise, as upstream #12513 asks: whichever of
  the helpers the programs started ignore SIGTERM, stopping one program leaves nothing of
  its process group running, and every other program and its helper still run. Each
  program leaves its helper in its own group, as a provider's app-server does, and a
  helper may scrub the program's mark from its environment.

  The stopped program's handle on its group, given the id of a program started after it
  (as a group that took the id once the program was reaped would have, hal-c2/hal-c2#3305),
  signals nothing.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Subprocess
  alias HalC2.Subprocess.Orphans

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  # The program starts a helper that says its pid and sleeps, ignoring SIGTERM when told
  # to ($1 = 1), then reads stdin until it closes. The helper lets go of the program's
  # pipes and of the port's fds 3 and 4, so only the group ties it to the program: Exile
  # reports an unscoped program's exit only once every holder of those is gone.
  # A scrubbed helper ($2 = 1) runs without the program's mark.
  @program """
  helper='[ "$0" = 1 ] && trap "" TERM; echo $$; exec sleep 1000 </dev/null >/dev/null 2>&1 3>&- 4>&-'
  if [ "$2" = 1 ]; then env -u HAL_C2_PROGRAM_ID sh -c "$helper" "$1" &
  else sh -c "$helper" "$1" &
  fi
  while read l; do :; done
  """

  property "a stopped program's group is gone, and no other program's is touched",
    numtests: HalC2.Prop.numtests(10) do
    forall {helpers, pick} <- {resize(3, non_empty(list({boolean(), boolean()}))), nat()} do
      HalC2.Prop.scratch_home("stop-group")
      programs = Enum.map(helpers, &start/1)
      stopped = rem(pick, length(programs))
      {sub, _, _} = Enum.at(programs, stopped)
      handle = sub.group

      # Only a start before the stop last saw the program proves a scrubbed helper is its,
      # so the stop comes ticks after every helper's.
      for {_, _, helper} <- programs, do: past(Orphans.started(helper))
      Subprocess.stop(sub)

      {[{_, pid, helper}], others} =
        programs |> Enum.with_index() |> Enum.split_with(&(elem(&1, 1) == stopped)) |> strip()

      left = for p <- [pid, helper], not Orphans.gone?(p), do: p

      signalled =
        for {{_, p, _}, i} <- Enum.with_index(programs),
            i > stopped,
            Subprocess.signal_group(%{handle | id: p}, :sigkill) != :gone,
            do: p

      killed = for {_, p, h} <- others, q <- [p, h], Orphans.gone?(q), do: q

      for {other, _, _} <- others, do: Subprocess.stop(other)
      HalC2.Prop.restore_env()

      (left == [] and signalled == [] and killed == [])
      |> when_fail(
        IO.puts(
          "helpers {ignores TERM, scrubbed}: #{inspect(helpers)}, stopped #{stopped}; " <>
            "left running: #{inspect(left)}, reused groups signalled: #{inspect(signalled)}, " <>
            "others killed: #{inspect(killed)}"
        )
      )
    end
  end

  # Starts a program, ticks after the last one, as a program that has a pid next starts
  # after the one before had it; returns it with its pid and its helper's.
  defp start({ignores, scrubbed}) do
    past(Process.get(:last_seen))

    {:ok, sub} =
      Subprocess.start(["sh", "-c", @program, "program", flag(ignores), flag(scrubbed)])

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
