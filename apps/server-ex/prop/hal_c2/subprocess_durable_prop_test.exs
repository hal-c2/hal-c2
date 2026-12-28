defmodule HalC2.SubprocessDurablePropTest do
  @moduledoc """
  `HalC2.Subprocess.Durable` against its lifecycle promises: whichever order lines
  are sent, read, and the MC leaves and comes back in, the program stays the same one
  and every line it wrote reaches the MC once, in order, from the last checkpoint.
  Files made in its launch directory survive those same restarts and go with its final
  stop, or with the uninstall that stops what a leaving MC kept in the service's home.
  A program another MC keeps in another home outlives both. What the program does to its
  own pipes reaches the MC within a bound, as a pipe of its own would tell it, and so
  does its exit status, after either. A program that ends at once ends the same whether
  the MC read when it started before that or found it gone. How much a program wrote to
  stderr, up to its last words as it is stopped, is still told once its dir is gone.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Orchestration.Recovery
  alias HalC2.Subprocess
  alias HalC2.Subprocess.Durable
  alias HalC2.Subprocess.Orphans

  @moduletag timeout: :infinity
  @moduletag capture_log: true
  @echo ["sh", "-c", ~s(while read l; do echo "$l"; done)]
  # The echo, which closes its stdout or its stdin and runs on, or exits, or closes its
  # stdin and exits a moment later, when told to.
  @closer [
    "sh",
    "-c",
    ~S"""
    while read l; do
      case "$l" in
        out) exec >&-; sleep 30 ;;
        in) exec <&-; echo closed-in; sleep 30 ;;
        in-exit) exec <&-; echo closed-in; sleep 0.3; exit 3 ;;
        exit) exit 3 ;;
        *) echo "$l" ;;
      esac
    done
    """
  ]
  @bound 2_000

  property "lines and launch files survive restarts, and final stop or uninstall removes them",
    numtests: HalC2.Prop.numtests(15) do
    forall {ops, ending} <- {list(oneof([:send, :drain, :restart])), oneof([:stop, :uninstall])} do
      home = HalC2.Prop.scratch_home("durable")
      flush()
      Application.put_env(:hal_c2, :durable_programs, true)
      # An MC in the foreground on another home, the one the uninstall runs from.
      foreground = Path.join(home, "foreground")
      {other_dir, other_pid} = kept(foreground)
      Application.put_env(:hal_c2, :home, home)

      launch = fn dir ->
        path = Path.join(dir, "launch-config")
        File.write!(path, "secret")
        File.chmod!(path, 0o600)
        @echo
      end

      {:ok, sub} = Subprocess.start(launch, durable: "t1")
      pid = Subprocess.os_pid(sub)
      dir = sub.durable.dir
      config = Path.join(dir, "launch-config")
      world = %{sub: sub, n: 0, read: [], offset: 0}
      world = Enum.reduce(ops ++ [:drain], world, &step/2)
      same = Subprocess.os_pid(world.sub) == pid
      kept = File.read!(config) == "secret"
      finish(ending, world.sub, home, foreground)
      removed = not File.exists?(dir) and Orphans.gone?(pid)
      other = Durable.attachable?(other_dir) and not Orphans.gone?(other_pid)
      Durable.stop(other_dir)
      Application.put_env(:hal_c2, :durable_programs, false)
      expected = Enum.map(1..world.n//1, &"#{&1}")

      (same and kept and removed and other and world.read == expected)
      |> when_fail(
        IO.puts(
          "ending: #{ending}, same program: #{same}, config kept: #{kept}, removed: #{removed}, " <>
            "other home's kept: #{other}, " <>
            "read #{inspect(world.read)}, sent #{world.n}"
        )
      )
    end
  end

  # Whatever came before: a closed stdout ends the output while the program runs on, a
  # closed stdin fails the next write rather than leaving it to wait forever, and an exit
  # ends the output with its code, which comes as well after a write that failed.
  property "a closed stdout or stdin, or an exit, is reported within the bound",
    numtests: HalC2.Prop.numtests(10) do
    forall {ops, closing} <-
             {list(oneof([:send, :drain, :restart])), oneof([:out, :in, :exit, :in_exit])} do
      home = HalC2.Prop.scratch_home("durable-closed")
      flush()
      Application.put_env(:hal_c2, :durable_programs, true)
      Application.put_env(:hal_c2, :home, home)
      {:ok, sub} = Subprocess.start(@closer, durable: "t3")
      world = Enum.reduce(ops ++ [:drain], %{sub: sub, n: 0, read: [], offset: 0}, &step/2)
      told = close(closing, world.sub)
      Subprocess.stop(world.sub)
      Application.put_env(:hal_c2, :durable_programs, false)

      (told == :ok and world.read == Enum.map(1..world.n//1, &"#{&1}"))
      |> when_fail(IO.puts("#{closing} after #{inspect(ops)}: #{inspect(told)}"))
    end
  end

  # What a program that ends by itself tells the MC does not depend on how far the MC got
  # with its launch, nor on a restart since: its lines, its last words, its status, and
  # no dir left. Only one found gone has no pid on record.
  property "a program that ends at once ends the same, read before it did or after",
    numtests: HalC2.Prop.numtests(15) do
    forall {lines, said, status, found, restart} <-
             {integer(0, 40), boolean(), integer(0, 125), oneof([:running, :gone]), boolean()} do
      home = HalC2.Prop.scratch_home("durable-early")
      flush()
      Application.put_env(:hal_c2, :durable_programs, true)
      Application.put_env(:hal_c2, :home, home)
      go = Path.join(home, "go")

      # It waits for its start to be read, or the read waits for its end.
      Application.put_env(:hal_c2, :durable_spawned_hook, fn pid ->
        if found == :gone do
          File.touch!(go)
          await_gone(pid)
        end
      end)

      program = ~S"""
      while [ ! -e "$1" ]; do sleep 0.01; done
      i=0; while [ $i -lt $2 ]; do i=$((i+1)); echo $i; done
      [ -z "$3" ] || echo "$3" >&2
      exit $4
      """

      words = if said, do: "no config", else: ""
      argv = ["sh", "-c", program, "_", go, "#{lines}", words, "#{status}"]

      # Never left for the next program, which may not end.
      {:ok, sub} =
        try do
          Subprocess.start(argv, durable: "t4", stderr_tail: true)
        after
          Application.delete_env(:hal_c2, :durable_spawned_hook)
        end

      recorded = Subprocess.os_pid(sub) != nil
      File.touch!(go)

      sub =
        if restart do
          detach(sub)
          {:ok, sub} = Subprocess.adopt(sub.durable.dir, 0)
          sub
        else
          sub
        end

      read = to_end(sub, [])
      exited = Subprocess.exited(sub, 5_000)
      tail = if restart, do: words, else: String.trim(Subprocess.stderr_tail(sub) || "")
      Subprocess.stop(sub)
      left = File.exists?(sub.durable.dir)
      Application.put_env(:hal_c2, :durable_programs, false)

      (read == Enum.map(1..lines//1, &"#{&1}") and exited == {:ok, status} and tail == words and
         recorded == (found == :running) and not left)
      |> when_fail(
        IO.puts(
          "#{found}, restart: #{restart}: read #{inspect(read)} of #{lines}, " <>
            "exited #{inspect(exited)} of #{status}, said #{inspect(tail)} of " <>
            "#{inspect(words)}, pid on record: #{recorded}, dir left: #{left}"
        )
      )
    end
  end

  # The MC logs the size of a stopped Pi's stderr (`HalC2.JsonRpc.Connection`), whose last
  # words come as it is told to stop: each of `before` and `during` is one write's bytes.
  property "a program's stderr is counted to its end, though its dir is gone",
    numtests: HalC2.Prop.numtests(8) do
    writes = fn -> resize(4, list(integer(1, 5_000))) end

    forall {before, during, restart} <- {writes.(), writes.(), boolean()} do
      home = HalC2.Prop.scratch_home("durable-stderr")
      flush()
      Application.put_env(:hal_c2, :durable_programs, true)
      Application.put_env(:hal_c2, :home, home)

      # The shell writes to its own stderr as well: dash says "Terminated" there when the
      # stop ends the `sleep` it waits for. Only what `say` writes is to be counted.
      program = ~S"""
      exec 3>&2 2>/dev/null
      say() { for n in $1; do printf "%${n}s" "" >&3; done; }
      trap 'say "$2"; exit 0' TERM
      say "$1"
      echo ready
      while :; do sleep 0.01; done
      """

      argv = ["sh", "-c", program, "_", Enum.join(before, " "), Enum.join(during, " ")]
      {:ok, sub} = Subprocess.start(argv, durable: "t5", stderr_tail: true)
      :ok = line(sub, "ready", deadline())

      sub =
        if restart do
          detach(sub)
          {:ok, sub} = Subprocess.adopt(sub.durable.dir, 0)
          sub
        else
          sub
        end

      count = Durable.stderr_counter(sub.durable.dir)
      stopped = Subprocess.stop(sub)
      left = File.exists?(sub.durable.dir)
      counted = count.()
      Application.put_env(:hal_c2, :durable_programs, false)

      (stopped == {:ok, 0} and not left and counted == Enum.sum(before) + Enum.sum(during))
      |> when_fail(
        IO.puts(
          "restart: #{restart}: counted #{counted} of #{inspect(before)} and " <>
            "#{inspect(during)}, stopped #{inspect(stopped)}, dir left: #{left}"
        )
      )
    end
  end

  # The program is the spawner's to reap, whose word of it reaches no one here.
  defp await_gone(pid) do
    if Orphans.start_time(pid) != :gone do
      Process.sleep(5)
      await_gone(pid)
    end
  end

  defp to_end(%{reader: reader} = sub, read) do
    receive do
      {:subprocess_lines, ^reader, lines} ->
        Subprocess.ack(sub)
        to_end(sub, read ++ lines)

      {:subprocess_offset, ^reader, _offset} ->
        to_end(sub, read)

      {:subprocess_eof, ^reader} ->
        read
    after
      5_000 -> {:no_end, read}
    end
  end

  defp close(:out, sub) do
    :ok = Subprocess.write_line(sub, "out")

    case told(sub, deadline()) do
      :eof -> if Subprocess.exited(sub, 0) == :running, do: :ok, else: :not_running
      other -> other
    end
  end

  defp close(:in, sub), do: close_in(sub, "in")

  # The status comes after the write failed, from a program whose reader has gone.
  defp close(:in_exit, sub) do
    with :ok <- close_in(sub, "in-exit") do
      if Subprocess.exited(sub, @bound) == {:ok, 3}, do: :ok, else: :no_code
    end
  end

  defp close(:exit, sub) do
    :ok = Subprocess.write_line(sub, "exit")

    case told(sub, deadline()) do
      :eof -> if Subprocess.exited(sub, @bound) == {:ok, 3}, do: :ok, else: :no_code
      other -> other
    end
  end

  defp close_in(sub, command) do
    :ok = Subprocess.write_line(sub, command)
    deadline = deadline()

    with :ok <- line(sub, "closed-in", deadline) do
      :ok = Subprocess.write_line(sub, "after")

      case told(sub, deadline) do
        {:write_failed, :epipe} -> :ok
        other -> other
      end
    end
  end

  defp deadline, do: System.monotonic_time(:millisecond) + @bound
  defp left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # The first thing that ends what the MC hears of the program, by `deadline`.
  defp told(%{reader: reader} = sub, deadline) do
    receive do
      {:subprocess_lines, ^reader, _lines} ->
        Subprocess.ack(sub)
        told(sub, deadline)

      {:subprocess_offset, ^reader, _offset} ->
        told(sub, deadline)

      {:subprocess_eof, ^reader} ->
        :eof

      {:subprocess_write_failed, ^reader, reason} ->
        {:write_failed, reason}
    after
      left(deadline) -> :not_told
    end
  end

  defp line(%{reader: reader} = sub, line, deadline) do
    receive do
      {:subprocess_lines, ^reader, lines} ->
        Subprocess.ack(sub)
        if line in lines, do: :ok, else: line(sub, line, deadline)

      {:subprocess_offset, ^reader, _offset} ->
        line(sub, line, deadline)
    after
      left(deadline) -> {:no_line, line}
    end
  end

  defp step(:send, world) do
    n = world.n + 1
    :ok = Subprocess.write_line(world.sub, "#{n}")
    %{world | n: n}
  end

  # Whatever it has, up to everything once it is told to wait for it.
  defp step(:drain, %{sub: %{reader: reader}} = world) do
    if length(world.read) >= world.n do
      world
    else
      receive do
        {:subprocess_lines, ^reader, lines} ->
          Subprocess.ack(world.sub)
          step(:drain, %{world | read: world.read ++ lines})

        {:subprocess_offset, ^reader, offset} ->
          step(:drain, %{world | offset: offset})
      after
        5_000 -> world
      end
    end
  end

  # Only what a checkpoint accounts for counts as read: the rest comes again.
  defp step(:restart, world) do
    world = settle(world)
    Recovery.leaving(true)
    :detached = Subprocess.stop(world.sub)
    Recovery.leaving(false)
    flush()
    true = Durable.attachable?(world.sub.durable.dir)
    {:ok, sub} = Subprocess.adopt(world.sub.durable.dir, world.offset)
    %{world | sub: sub}
  end

  defp finish(:stop, sub, _home, _foreground), do: Subprocess.stop(sub)

  # The MC leaves the program running, then its service is removed for good, from a
  # command that runs on the foreground MC's home and stops the service's.
  defp finish(:uninstall, sub, home, foreground) do
    detach(sub)
    Application.put_env(:hal_c2, :home, foreground)
    Durable.stop_all(Path.join(home, "durable"))
    Application.put_env(:hal_c2, :home, home)
  end

  # A program an MC on `home` started and left running.
  defp kept(home) do
    Application.put_env(:hal_c2, :home, home)
    {:ok, sub} = Subprocess.start(@echo, durable: "t2")
    detach(sub)
    {sub.durable.dir, Subprocess.os_pid(sub)}
  end

  defp detach(sub) do
    Recovery.leaving(true)
    :detached = Subprocess.stop(sub)
    Recovery.leaving(false)
    flush()
  end

  defp settle(%{sub: %{reader: reader}} = world) do
    receive do
      {:subprocess_lines, ^reader, lines} ->
        Subprocess.ack(world.sub)
        settle(%{world | read: world.read ++ lines})

      {:subprocess_offset, ^reader, offset} ->
        settle(%{world | offset: offset})
    after
      20 -> world
    end
  end

  defp flush do
    receive do
      {tag, _, _} when tag in [:subprocess_lines, :subprocess_offset] -> flush()
      {tag, _, _} when tag in [:subprocess_write_failed, :subprocess_exited] -> flush()
      {:subprocess_eof, _} -> flush()
    after
      0 -> :ok
    end
  end
end
