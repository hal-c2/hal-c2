defmodule HalC2.SubprocessStopGroupPropTest do
  @moduledoc """
  `HalC2.Subprocess.stop/2` against its promise, as upstream #12513 asks: whichever of
  the helpers the programs started ignore SIGTERM, stopping one program leaves nothing of
  its process group running, and every other program and its helper still run. Each
  program leaves its helper in its own group, as a provider's app-server does.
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
  @program """
  sh -c '[ "$0" = 1 ] && trap "" TERM; echo $$; exec sleep 1000 </dev/null >/dev/null 2>&1 3>&- 4>&-' "$1" &
  while read l; do :; done
  """

  property "a stopped program's group is gone, and no other program's is touched",
    numtests: HalC2.Prop.numtests(10) do
    forall {ignores, pick} <- {resize(3, non_empty(list(boolean()))), nat()} do
      HalC2.Prop.scratch_home("stop-group")
      programs = Enum.map(ignores, &start/1)
      stopped = rem(pick, length(programs))
      {sub, _, _} = Enum.at(programs, stopped)

      Subprocess.stop(sub)

      {[{_, pid, helper}], others} =
        programs |> Enum.with_index() |> Enum.split_with(&(elem(&1, 1) == stopped)) |> strip()

      left = for p <- [pid, helper], not Orphans.gone?(p), do: p
      killed = for {_, p, h} <- others, q <- [p, h], Orphans.gone?(q), do: q

      for {other, _, _} <- others, do: Subprocess.stop(other)
      HalC2.Prop.restore_env()

      (left == [] and killed == [])
      |> when_fail(
        IO.puts(
          "ignores TERM: #{inspect(ignores)}, stopped #{stopped}; " <>
            "left running: #{inspect(left)}, others killed: #{inspect(killed)}"
        )
      )
    end
  end

  # Starts a program; returns it with its pid and its helper's.
  defp start(ignores) do
    {:ok, sub} =
      Subprocess.start(["sh", "-c", @program, "program", if(ignores, do: "1", else: "0")])

    reader = sub.reader

    receive do
      {:subprocess_lines, ^reader, [line]} ->
        {sub, Subprocess.os_pid(sub), String.to_integer(String.trim(line))}
    after
      5_000 -> raise "the helper said no pid"
    end
  end

  defp strip({stopped, others}),
    do: {Enum.map(stopped, &elem(&1, 0)), Enum.map(others, &elem(&1, 0))}
end
