defmodule HalC2.Subprocess.OrphansTest do
  import HalC2.Test.Shell, only: [sh: 1]
  # hal-c2/hal-c2#254: an MC that died left its provider CLIs running, and the next
  # turn resumed their sessions in second ones.
  use ExUnit.Case, async: false

  alias HalC2.Subprocess
  alias HalC2.Subprocess.Orphans

  @moduletag :tmp_dir

  # chmod does not restrict root, so the tests that lean on it say nothing there.
  @chmod_skip (case System.cmd("id", ["-u"]) do
                 {"0\n", 0} -> "chmod does not restrict root"
                 _ -> false
               end)

  # A stand-in provider: echoes its input. An MC that dies here only stops tracking
  # it, so its stdin stays open, as a provider CLI with work in flight carries on.
  @echo ~s(while read l; do echo "$l"; done)

  setup %{tmp_dir: dir} do
    # A test here turns the home into a file; the next test file must not inherit it.
    home = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)

    on_exit(fn ->
      Application.put_env(:hal_c2, :home, home)
      Application.delete_env(:hal_c2, :pid_kill_helper)
    end)

    :ok
  end

  # The tests that take `kill` off PATH mean there is no way to signal at all.
  defp no_pid_kill_helper, do: Application.put_env(:hal_c2, :pid_kill_helper, false)

  # A stand-in hal-c2-pid-kill that says how it was run, then runs `script`.
  defp pid_kill_stub(dir, script) do
    {stub, args} = {Path.join(dir, "pid-kill"), Path.join(dir, "pid-kill-args")}
    File.write!(stub, ~s(#!/bin/sh\necho "$@" >> #{sh(args)}\n#{script}\n))
    File.chmod!(stub, 0o755)
    Application.put_env(:hal_c2, :pid_kill_helper, stub)
    args
  end

  defp ticks(started), do: started |> String.split(":") |> List.last()

  # An MC that is gone: this VM's pid, but not its start time.
  defp dead_mc, do: %{"pid" => String.to_integer(System.pid()), "started" => "an earlier boot"}

  defp boot(id, opts \\ []),
    do: start_supervised!(Supervisor.child_spec({Orphans, opts}, id: id))

  defp alive!(sub) do
    :ok = Subprocess.write_line(sub, "ping")
    assert_receive {:subprocess_lines, reader, ["ping"]} when reader == sub.reader
    Subprocess.ack(sub)
  end

  test "the next boot kills a program an MC that died left running, and its background commands" do
    boot(:died, owner: dead_mc())
    # The background `sleep` keeps stdout open, so its end is seen as end of file too.
    {:ok, sub} = Subprocess.start(["sh", "-c", "sleep 60 & " <> @echo])
    alive!(sub)
    :ok = stop_supervised(:died)

    boot(:next)

    assert_receive {:subprocess_eof, reader} when reader == sub.reader, 5_000
    exit_ref = sub.proc.exit_ref
    assert_receive {^exit_ref, {:ok, 137}}
    assert File.ls!(Orphans.dir()) == []
  end

  # hal-c2/hal-c2#380. The line `leave` makes the program exit, as a provider does on its
  # closed stdin, with its background command running; it answers with that command's pid.
  @leaves ~s(sleep 60 & while read l; do [ "$l" = leave ] && { echo $!; exit 0; }; done)

  defp left_behind(sub) do
    leader = Subprocess.os_pid(sub)
    :ok = Subprocess.write_line(sub, "leave")
    assert_receive {:subprocess_lines, reader, [line]} when reader == sub.reader, 5_000
    Subprocess.ack(sub)
    await_reaped(leader, 500)
    String.to_integer(line)
  end

  # Not `Orphans.gone?`, which a zombie passes too: a boot kills the group a zombie still
  # leads. Nor its exit status, which the port holds back while a command keeps its pipes;
  # so this reads the process; the bound is only how long a failure waits.
  defp await_reaped(pid, tries) when tries > 0 do
    if Orphans.started(pid) do
      Process.sleep(10)
      await_reaped(pid, tries - 1)
    end
  end

  defp await_reaped(pid, 0), do: flunk("#{pid} was never reaped")

  test "a boot kills what a program that exited after its MC died left in its group" do
    boot(:died, owner: dead_mc())
    {:ok, sub} = Subprocess.start(["sh", "-c", @leaves])
    :ok = stop_supervised(:died)
    command = left_behind(sub)
    refute Orphans.gone?(command)

    boot(:next)

    assert Orphans.gone?(command)
    assert File.ls!(Orphans.dir()) == []
  end

  test "a kill goes through the helper with the start time that was read", %{tmp_dir: dir} do
    boot(:died, owner: dead_mc())
    {:ok, sub} = Subprocess.start(["sh", "-c", @echo])
    pid = Subprocess.os_pid(sub)
    started = Orphans.started(pid)
    :ok = stop_supervised(:died)
    args = pid_kill_stub(dir, ~s(exec kill -KILL -- "-$2"))

    boot(:next)

    assert File.read!(args) == "--group #{pid} #{ticks(started)}\n"
    assert_receive {:subprocess_eof, reader} when reader == sub.reader, 5_000
    assert File.ls!(Orphans.dir()) == []
  end

  test "a sweep signals each command through the helper, alone", %{tmp_dir: dir} do
    boot(:died, owner: dead_mc())
    {:ok, sub} = Subprocess.start(["sh", "-c", @leaves])
    :ok = stop_supervised(:died)
    command = left_behind(sub)
    started = Orphans.started(command)
    args = pid_kill_stub(dir, ~s(exec kill -KILL -- "$1"))

    boot(:next)

    assert File.read!(args) == "#{command} #{ticks(started)}\n"
    assert Orphans.gone?(command)
    assert File.ls!(Orphans.dir()) == []
  end

  test "a kill the helper finds the pid reused for does not fall back to kill", %{tmp_dir: dir} do
    boot(:died, owner: dead_mc())
    {:ok, sub} = Subprocess.start(["sh", "-c", @echo])
    :ok = stop_supervised(:died)
    pid_kill_stub(dir, "exit 3")

    boot(:next)

    alive!(sub)
    assert {:ok, 0} = Subprocess.stop(sub)
  end

  # No pidfds (4), and what a binary that will not load comes back as (8, 127).
  for status <- [4, 8, 127] do
    test "a helper exiting #{status} gets the kill it always got", %{tmp_dir: dir} do
      boot(:died, owner: dead_mc())
      {:ok, sub} = Subprocess.start(["sh", "-c", @echo])
      :ok = stop_supervised(:died)
      pid_kill_stub(dir, "exit #{unquote(status)}")

      boot(:next)

      assert_receive {:subprocess_eof, reader} when reader == sub.reader, 5_000
      assert File.ls!(Orphans.dir()) == []
    end
  end

  test "a program that exits just before the helper's check still has its commands swept",
       %{tmp_dir: dir} do
    boot(:died, owner: dead_mc())
    {:ok, sub} = Subprocess.start(["sh", "-c", "sleep 60 & echo $!; " <> @echo])
    assert_receive {:subprocess_lines, reader, [line]} when reader == sub.reader, 5_000
    Subprocess.ack(sub)
    command = String.to_integer(line)
    leader = Subprocess.os_pid(sub)
    :ok = stop_supervised(:died)

    # The first run ends the program alone and finds it gone, as the helper would; the
    # sweep's run is a plain kill of the command.
    pid_kill_stub(
      dir,
      ~s(if [ "$1" = --group ]; then kill -KILL "$2"; exit 3; fi; exec kill -KILL "$1")
    )

    boot(:next)

    assert Orphans.gone?(leader)
    assert Orphans.gone?(command)
    assert File.ls!(Orphans.dir()) == []
  end

  test "a boot spares a process in that group without the program's mark" do
    # What a later group with the same id looks like: no leader, and not this program's.
    # It says its own pid: `$!` would name the fork, which has the mark until `env` execs.
    stranger = ~S{env -u HAL_C2_PROGRAM_ID sh -c 'echo $$; exec sleep 60'}
    boot(:died, owner: dead_mc())
    {:ok, sub} = Subprocess.start(["sh", "-c", stranger <> " & while read l; do exit 0; done"])
    assert_receive {:subprocess_lines, reader, [line]} when reader == sub.reader, 5_000
    Subprocess.ack(sub)
    stranger = String.to_integer(line)
    :ok = stop_supervised(:died)
    leader = Subprocess.os_pid(sub)
    :ok = Subprocess.write_line(sub, "leave")
    await_reaped(leader, 500)

    boot(:next)

    refute Orphans.gone?(stranger)
    assert File.ls!(Orphans.dir()) == []
    System.cmd("kill", ["-KILL", "#{stranger}"])
  end

  test "a boot kills the whole group of a program that exited but was not reaped yet" do
    # A zombie leader, as in the unreaped-MC test below, with a command in a group of its
    # own: `setsid` execs in place, as a background job leads no group. Its pid is held,
    # so the group cannot be a later one's, and even an unmarked command in it goes.
    leader = ~S{while [ "$(cat /proc/$PPID/comm)" != sleep ]; do sleep 0.01; done; }
    child = ~s{setsid sh -c '#{leader}sleep 60 & echo $$ $!'}
    {:ok, holder} = Exile.Process.start_link(["sh", "-c", child <> " & exec sleep 60"])
    {:ok, line} = Exile.Process.read(holder)
    [zombie, command] = line |> String.split() |> Enum.map(&String.to_integer/1)
    await_zombie(zombie, 500)
    refute Orphans.gone?(command)

    File.mkdir_p!(Orphans.dir())
    record = "#{zombie}-1.json"

    File.write!(
      Path.join(Orphans.dir(), record),
      JSON.encode!(%{"pid" => zombie, "started" => Orphans.started(zombie), "mc" => dead_mc()})
    )

    boot(:next)

    assert Orphans.gone?(command)
    assert File.ls!(Orphans.dir()) == [record]
    :ok = Exile.Process.kill(holder, :sigkill)
  end

  test "only a marked process holds up a sweep when it cannot be read" do
    marked = fn -> true end
    stranger = fn -> false end

    assert Orphans.member({:ok, {"S", "t", 7}}, 7, marked) == :member
    assert Orphans.member({:ok, {"S", "t", 7}}, 7, stranger) == :stranger
    assert Orphans.member({:ok, {"Z", "t", 7}}, 7, marked) == :stranger
    assert Orphans.member({:ok, {"S", "t", 8}}, 7, marked) == :stranger
    assert Orphans.member(:gone, 7, marked) == :stranger
    assert Orphans.member(:unknown, 7, marked) == :unreadable
    # Another user's process under `hidepid`: neither its stat nor its environ reads.
    assert Orphans.member(:unknown, 7, stranger) == :stranger
  end

  test "a record from before marks signals nothing once its program is gone" do
    boot(:died, owner: dead_mc())
    {:ok, sub} = Subprocess.start(["sh", "-c", @leaves])
    :ok = stop_supervised(:died)
    command = left_behind(sub)
    [record] = File.ls!(Orphans.dir())
    path = Path.join(Orphans.dir(), record)

    File.write!(
      path,
      path |> File.read!() |> JSON.decode!() |> Map.delete("mark") |> JSON.encode!()
    )

    boot(:next)

    refute Orphans.gone?(command)
    assert File.ls!(Orphans.dir()) == []
    System.cmd("kill", ["-KILL", "#{command}"])
  end

  test "a boot with no kill to run keeps the record of what a gone program left" do
    no_pid_kill_helper()
    boot(:died, owner: dead_mc())
    {:ok, sub} = Subprocess.start(["sh", "-c", @leaves])
    :ok = stop_supervised(:died)
    command = left_behind(sub)
    path = System.get_env("PATH")
    System.put_env("PATH", Path.join(Orphans.dir(), "no-bin"))

    try do
      boot(:blind)
    after
      System.put_env("PATH", path)
    end

    refute Orphans.gone?(command)
    assert [_record] = File.ls!(Orphans.dir())
    :ok = stop_supervised(:blind)

    boot(:next)

    assert Orphans.gone?(command)
    assert File.ls!(Orphans.dir()) == []
  end

  test "a record a VM that died while writing it left is reaped when whole, dropped when not" do
    boot(:died, owner: dead_mc())
    {:ok, sub} = Subprocess.start(["sh", "-c", @echo])
    :ok = stop_supervised(:died)
    # Died after the write but before the rename, and mid-write of another record.
    [record] = File.ls!(Orphans.dir())
    path = Path.join(Orphans.dir(), record)
    File.rename!(path, path <> ".tmp")
    File.write!(Path.join(Orphans.dir(), "1-1.json.tmp"), ~s({"pid": 1))

    boot(:next)

    assert_receive {:subprocess_eof, reader} when reader == sub.reader, 5_000
    assert File.ls!(Orphans.dir()) == []
  end

  test "a record that is not one this MC writes is dropped, and the boot goes on" do
    {:ok, sub} = Subprocess.start(["sh", "-c", @echo])
    pid = Subprocess.os_pid(sub)
    File.mkdir_p!(Orphans.dir())
    mc = dead_mc()

    self_pid = String.to_integer(System.pid())

    records = [
      %{"pid" => 0, "started" => Orphans.started(pid), "mc" => mc},
      %{"pid" => -1, "started" => Orphans.started(pid), "mc" => mc},
      # This boot itself, and a program that is its own MC: never signalled.
      %{"pid" => self_pid, "started" => Orphans.started(self_pid), "mc" => mc},
      %{"pid" => mc["pid"], "started" => Orphans.started(self_pid), "mc" => mc},
      %{"pid" => pid, "started" => Orphans.started(pid), "mc" => %{"pid" => mc["pid"]}},
      %{"pid" => pid, "started" => nil, "mc" => mc},
      %{"pid" => "#{pid}", "started" => Orphans.started(pid), "mc" => mc},
      %{"pid" => pid, "started" => Orphans.started(pid), "mc" => %{mc | "started" => 1}},
      %{"pid" => pid, "started" => Orphans.started(pid), "mc" => mc["pid"]},
      [pid],
      pid
    ]

    for {record, n} <- Enum.with_index(records),
        do: File.write!(Path.join(Orphans.dir(), "#{n}-1.json"), JSON.encode!(record))

    boot(:next)

    alive!(sub)
    assert File.ls!(Orphans.dir()) == []
    assert {:ok, 0} = Subprocess.stop(sub)
  end

  test "a boot leaves files in the records dir that are not records alone" do
    File.mkdir_p!(Orphans.dir())
    foreign = Path.join(Orphans.dir(), "notes.txt")
    File.write!(foreign, "not a record")
    File.write!(Path.join(Orphans.dir(), "1-1.json"), ~s({"pid": 1))

    boot(:next)

    assert File.read!(foreign) == "not a record"
    assert File.ls!(Orphans.dir()) == ["notes.txt"]
  end

  test "a failed kill of a zombie program keeps its record for the next boot", %{tmp_dir: dir} do
    no_pid_kill_helper()
    # A zombie (as in the unreaped-MC test below): exited, so "not running" before
    # any signal — a failed kill must not be read as success from that alone.
    child = ~S{sh -c 'while [ "$(cat /proc/$PPID/comm)" != sleep ]; do sleep 0.01; done'}
    {:ok, holder} = Exile.Process.start_link(["sh", "-c", child <> " & echo $!; exec sleep 60"])
    {:ok, line} = Exile.Process.read(holder)
    zombie = line |> String.trim() |> String.to_integer()
    await_zombie(zombie, 500)

    File.mkdir_p!(Orphans.dir())
    record = "#{zombie}-1.json"

    File.write!(
      Path.join(Orphans.dir(), record),
      JSON.encode!(%{"pid" => zombie, "started" => Orphans.started(zombie), "mc" => dead_mc()})
    )

    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    File.write!(Path.join(bin, "kill"), "#!/bin/sh\nexit 1\n")
    File.chmod!(Path.join(bin, "kill"), 0o755)
    path = System.get_env("PATH")
    System.put_env("PATH", bin)

    try do
      boot(:next)
    after
      System.put_env("PATH", path)
    end

    assert File.ls!(Orphans.dir()) == [record]
    :ok = Exile.Process.kill(holder, :sigkill)
  end

  test "a boot with no kill to run keeps the record, and a later one kills the program" do
    no_pid_kill_helper()
    boot(:died, owner: dead_mc())
    {:ok, sub} = Subprocess.start(["sh", "-c", @echo])
    :ok = stop_supervised(:died)
    path = System.get_env("PATH")
    System.put_env("PATH", Path.join(Orphans.dir(), "no-bin"))

    try do
      boot(:blind)
    after
      System.put_env("PATH", path)
    end

    alive!(sub)
    assert [_record] = File.ls!(Orphans.dir())
    :ok = stop_supervised(:blind)

    boot(:next)

    assert_receive {:subprocess_eof, reader} when reader == sub.reader, 5_000
    assert File.ls!(Orphans.dir()) == []
  end

  @tag skip: @chmod_skip
  test "a record that cannot be read is kept, and a later boot kills its program" do
    boot(:died, owner: dead_mc())
    {:ok, sub} = Subprocess.start(["sh", "-c", @echo])
    :ok = stop_supervised(:died)
    [record] = File.ls!(Orphans.dir())
    path = Path.join(Orphans.dir(), record)
    File.chmod!(path, 0o000)

    boot(:blind)

    alive!(sub)
    assert File.ls!(Orphans.dir()) == [record]
    :ok = stop_supervised(:blind)
    File.chmod!(path, 0o600)

    boot(:next)

    assert_receive {:subprocess_eof, reader} when reader == sub.reader, 5_000
    assert File.ls!(Orphans.dir()) == []
  end

  @tag skip: @chmod_skip
  test "records that cannot be listed are left for a later boot" do
    boot(:died, owner: dead_mc())
    {:ok, sub} = Subprocess.start(["sh", "-c", @echo])
    :ok = stop_supervised(:died)
    File.chmod!(Orphans.dir(), 0o300)
    on_exit(fn -> File.chmod(Orphans.dir(), 0o700) end)

    boot(:blind)

    alive!(sub)
    :ok = stop_supervised(:blind)
    File.chmod!(Orphans.dir(), 0o700)

    boot(:next)

    assert_receive {:subprocess_eof, reader} when reader == sub.reader, 5_000
    assert File.ls!(Orphans.dir()) == []
  end

  test "a file where the records go does not stop the boot" do
    File.mkdir_p!(Path.dirname(Orphans.dir()))
    File.write!(Orphans.dir(), "")

    boot(:next)

    assert {:error, {:untracked, :enotdir}} = Subprocess.start(["sh", "-c", @echo])
  end

  test "a records dir that cannot be made does not stop the boot, but no program runs untracked",
       %{tmp_dir: dir} do
    # A file where a parent of the records dir goes makes creating it fail outright
    # (`:enotdir` from the mkdir itself), not just list/write fails inside it.
    parent = Path.dirname(Orphans.dir())
    File.rm_rf!(parent)
    File.write!(parent, "")

    boot(:next)

    # The MC still boots, but a program start fails closed, as a failed record
    # write does, instead of reopening the untracked hole for the whole boot —
    # before the program is started at all, not by killing it after.
    ran = Path.join(Path.dirname(dir), "orphans-ran-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm(ran) end)

    assert {:error, {:untracked, :no_records_dir}} =
             Subprocess.start(["sh", "-c", "echo ran > #{sh(ran)}; " <> @echo])

    refute File.exists?(ran)

    # The refusal comes before any spawn is tried: even a program that is not
    # there is answered with the tracking failure, not the spawn's own.
    assert {:error, {:untracked, :no_records_dir}} = Subprocess.start(["/no/such/program"])
  end

  # hal-c2/hal-c2#451. A file where the state dir goes; the dir, records and all, waits
  # beside it until the returned function puts it back.
  defp break_records_dir do
    parent = Path.dirname(Orphans.dir())
    File.mkdir_p!(parent)
    File.rename!(parent, parent <> ".aside")
    File.write!(parent, "")

    fn ->
      File.rm!(parent)
      File.rename!(parent <> ".aside", parent)
    end
  end

  test "a records dir that can be made again reaps, as the owner the boot was given, before any start" do
    boot(:died, owner: dead_mc())
    {:ok, orphan} = Subprocess.start(["sh", "-c", "sleep 60 & " <> @echo])
    orphan_pid = Subprocess.os_pid(orphan)
    :ok = stop_supervised(:died)

    restore = break_records_dir()
    owner = %{"pid" => String.to_integer(System.pid()), "started" => "the boot's own"}
    boot(:next, owner: owner)

    assert {:error, {:untracked, :no_records_dir}} = Subprocess.start(["sh", "-c", @echo])
    alive!(orphan)

    restore.()

    # Starts at once, each behind the same attempt: every one that returns finds the
    # orphan reaped already and its own record written, and none is refused.
    results =
      1..4
      |> Enum.map(fn _ ->
        Task.async(fn ->
          {:ok, sub} = Subprocess.start(["sh", "-c", @echo])
          reaped? = Orphans.gone?(orphan_pid)
          record? = sub |> Subprocess.os_pid() |> record_of() |> Map.get("mc")
          {:ok, 0} = Subprocess.stop(sub)
          {reaped?, record?}
        end)
      end)
      |> Task.await_many(10_000)

    assert results == List.duplicate({true, owner}, 4)
    assert_receive {:subprocess_eof, reader} when reader == orphan.reader, 5_000
  end

  defp record_of(pid) do
    Orphans.dir()
    |> File.ls!()
    # Another program's record may go, or be half written, while this reads.
    |> Enum.flat_map(fn name ->
      with {:ok, text} <- File.read(Path.join(Orphans.dir(), name)),
           {:ok, record} <- JSON.decode(text) do
        [record]
      else
        _ -> []
      end
    end)
    |> Enum.find(&(&1["pid"] == pid))
  end

  test "a start time that can be read again turns tracking on for the next start", %{tmp_dir: dir} do
    me = String.to_integer(System.pid())
    readable = Path.join(dir, "readable")
    # A function, as the MC's own identity is: read again at each attempt.
    owner = fn -> %{"pid" => me, "started" => if(File.exists?(readable), do: "now")} end
    boot(:next, owner: owner)

    assert {:error, {:untracked, :no_start_time}} = Subprocess.start(["sh", "-c", @echo])

    File.write!(readable, "")

    {:ok, sub} = Subprocess.start(["sh", "-c", @echo])
    alive!(sub)
    assert record_of(Subprocess.os_pid(sub))["mc"] == %{"pid" => me, "started" => "now"}
    assert {:ok, 0} = Subprocess.stop(sub)
  end

  # What `Subprocess.start` reaches when the mark turns unavailable after its first check.
  test "tracking a running program while unavailable is refused, then recorded once it heals" do
    restore = break_records_dir()
    boot(:next, owner: dead_mc())
    me = String.to_integer(System.pid())

    assert {:error, :no_records_dir} = Orphans.track(self(), me, "mark")

    restore.()

    assert :ok = Orphans.track(self(), me, "mark")
    assert %{"mark" => "mark", "mc" => mc} = record_of(me)
    assert mc == dead_mc()
  end

  test "a start time still unreadable does not reap again at each refused start", %{tmp_dir: dir} do
    me = String.to_integer(System.pid())
    readable = Path.join(dir, "readable")
    owner = fn -> %{"pid" => me, "started" => if(File.exists?(readable), do: "now")} end
    boot(:died, owner: dead_mc())
    {:ok, orphan} = Subprocess.start(["sh", "-c", @echo])
    :ok = stop_supervised(:died)
    # Out of the way of the boot's own reap, so only a retry could reach it.
    [record] = File.ls!(Orphans.dir())
    path = Path.join(Orphans.dir(), record)
    File.rename!(path, Path.join(dir, record))
    boot(:next, owner: owner)
    File.rename!(Path.join(dir, record), path)

    assert {:error, {:untracked, :no_start_time}} = Subprocess.start(["sh", "-c", @echo])
    alive!(orphan)

    File.write!(readable, "")

    {:ok, sub} = Subprocess.start(["sh", "-c", @echo])
    assert_receive {:subprocess_eof, reader} when reader == orphan.reader, 5_000
    assert {:ok, 0} = Subprocess.stop(sub)
  end

  test "with both failures at boot, the dir coming back reaps once and the start stays refused",
       %{tmp_dir: dir} do
    me = String.to_integer(System.pid())
    readable = Path.join(dir, "readable")
    owner = fn -> %{"pid" => me, "started" => if(File.exists?(readable), do: "now")} end
    boot(:died, owner: dead_mc())
    {:ok, first} = Subprocess.start(["sh", "-c", @echo])
    {:ok, second} = Subprocess.start(["sh", "-c", @echo])
    :ok = stop_supervised(:died)
    # The second's record is out of reach of the first attempt's reap, so only a later
    # reap could kill it.
    [record] =
      File.ls!(Orphans.dir())
      |> Enum.filter(&String.starts_with?(&1, "#{Subprocess.os_pid(second)}-"))

    path = Path.join(Orphans.dir(), record)
    File.rename!(path, Path.join(dir, record))

    restore = break_records_dir()
    boot(:next, owner: owner)
    assert {:error, {:untracked, :no_records_dir}} = Subprocess.start(["sh", "-c", @echo])
    restore.()

    assert {:error, {:untracked, :no_start_time}} = Subprocess.start(["sh", "-c", @echo])
    assert_receive {:subprocess_eof, reader} when reader == first.reader, 5_000

    File.rename!(Path.join(dir, record), path)
    assert {:error, {:untracked, :no_start_time}} = Subprocess.start(["sh", "-c", @echo])
    alive!(second)

    File.write!(readable, "")
    {:ok, sub} = Subprocess.start(["sh", "-c", @echo])
    assert_receive {:subprocess_eof, reader} when reader == second.reader, 5_000
    assert {:ok, 0} = Subprocess.stop(sub)
  end

  test "in a running MC a program is not run untracked before the service has started" do
    # No service in this test: as in the window before the service's init, or
    # after a hot upgrade before it is started.
    :persistent_term.erase(Orphans)
    previous = Application.get_env(:hal_c2, :start_mc)
    on_exit(fn -> Application.put_env(:hal_c2, :start_mc, previous) end)

    Application.put_env(:hal_c2, :start_mc, true)
    assert {:error, :not_started} = Orphans.available?()

    assert {:error, {:untracked, :not_started}} = Subprocess.start(["sh", "-c", @echo])

    Application.put_env(:hal_c2, :start_mc, false)
    assert :off = Orphans.available?()
    {:ok, sub} = Subprocess.start(["sh", "-c", @echo])
    alive!(sub)
    assert {:ok, 0} = Subprocess.stop(sub)
  end

  test "a program that exits at once starts cleanly and reports its status" do
    boot(:mc)

    assert {:ok, sub} = Subprocess.start(["sh", "-c", "exit 3"])
    assert {:ok, 3} = Subprocess.stop(sub)
  end

  test "a program that leads no group is killed alone" do
    # The background `sleep` is in the shell's group, which a group kill would end; the
    # shell says how it ended, then carries on.
    script = ~s(sleep 60 & echo $!; wait $!; echo "ended $?"; ) <> @echo
    {:ok, sub} = Subprocess.start(["sh", "-c", script])
    assert_receive {:subprocess_lines, reader, [line]} when reader == sub.reader
    Subprocess.ack(sub)
    sleep = String.to_integer(line)
    File.mkdir_p!(Orphans.dir())

    File.write!(
      Path.join(Orphans.dir(), "#{sleep}-1.json"),
      JSON.encode!(%{"pid" => sleep, "started" => Orphans.started(sleep), "mc" => dead_mc()})
    )

    boot(:next)

    assert_receive {:subprocess_lines, reader, ["ended 137"]} when reader == sub.reader, 5_000
    Subprocess.ack(sub)
    alive!(sub)
    assert File.ls!(Orphans.dir()) == []
    assert {:ok, 0} = Subprocess.stop(sub)
  end

  test "a restart leaves the record a program is being given" do
    {:ok, tracker} = GenServer.start(Orphans, [owner: dead_mc()], name: Orphans)
    ref = Process.monitor(tracker)
    Process.exit(tracker, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}
    # Half written by a `Subprocess.start` racing the restart.
    in_flight = Path.join(Orphans.dir(), "1-1.json.tmp")
    File.write!(in_flight, ~s({"pid": 1))

    boot(:again)

    assert File.exists?(in_flight)
  end

  test "ps output is read with its group and start time" do
    assert {"S", "Sat Oct 18 12:00:00 2026", 123} =
             Orphans.parse_ps("Ss     123 Sat Oct 18 12:00:00 2026\n")

    assert Orphans.parse_ps("") == nil
    assert Orphans.parse_ps("Ss x Sat Oct 18 12:00:00 2026") == nil
  end

  test "a program of an MC still running is left alone when the service restarts" do
    boot(:first)
    {:ok, sub} = Subprocess.start(["sh", "-c", @echo])
    :ok = stop_supervised(:first)

    boot(:again)

    alive!(sub)
    assert [_record] = File.ls!(Orphans.dir())
    assert {:ok, 0} = Subprocess.stop(sub)
  end

  test "a record whose pid another program has now is dropped without killing it" do
    {:ok, sub} = Subprocess.start(["sh", "-c", @echo])
    pid = Subprocess.os_pid(sub)
    File.mkdir_p!(Orphans.dir())

    File.write!(
      Path.join(Orphans.dir(), "#{pid}-1.json"),
      JSON.encode!(%{"pid" => pid, "started" => "an earlier program", "mc" => dead_mc()})
    )

    boot(:next)

    alive!(sub)
    assert File.ls!(Orphans.dir()) == []
    assert {:ok, 0} = Subprocess.stop(sub)
  end

  test "a records dir removed mid-boot is made again for the next program" do
    boot(:mc)
    File.rm_rf!(Orphans.dir())

    {:ok, sub} = Subprocess.start(["sh", "-c", @echo])
    alive!(sub)
    assert [_record] = File.ls!(Orphans.dir())
    assert {:ok, 0} = Subprocess.stop(sub)
  end

  # The macOS commands themselves run in no test, so their argv and the
  # empty-output-means-gone rule are pinned where they are built.
  test "the macOS ps and kill argv are the ones BSD takes" do
    assert Orphans.ps_args(123) == ["-o", "state=,pgid=,lstart=", "-p", "123"]
    assert Orphans.kill_args(123, true) == ["-KILL", "--", "-123", "123"]
    assert Orphans.kill_args(123, false) == ["-KILL", "--", "123"]

    assert Orphans.ps_outcome({"Ss 123 Sat Oct 18 12:00:00 2026\n", 0}) ==
             {:ok, {"S", "Sat Oct 18 12:00:00 2026", 123}}

    assert Orphans.ps_outcome({"", 1}) == :gone
    assert Orphans.ps_outcome({"ps: no such process\n", 1}) == :unknown
    assert Orphans.ps_outcome({"garbage", 0}) == :unknown
  end

  # Without a `ps` no port opens, so there is nothing to hand an exit.
  @tag skip: !System.find_executable("ps") && "needs a ps"
  test "reading a process with ps hands a caller that traps exits no exit" do
    # A provider session stops on any `:EXIT`, so on macOS every turn ended at
    # once ("Claude exited") when tracking its program read `ps`.
    Process.flag(:trap_exit, true)
    me = String.to_integer(System.pid())
    assert {:ok, {_state, _started, _group}} = Orphans.ps_process_result(me)
    # The port either is still linked or has already sent its exit.
    {:links, links} = Process.info(self(), :links)
    refute Enum.any?(links, &is_port/1)
    refute_received {:EXIT, _, _}
  end

  test "a program that ends takes its record with it" do
    tracker = boot(:mc)
    # The tracker's own DOWN, not the test's: nothing orders the two (#460).
    :erlang.trace(tracker, true, [:receive])
    {:ok, sub} = Subprocess.start(["sh", "-c", @echo])
    proc = sub.proc.pid
    assert [_record] = File.ls!(Orphans.dir())

    assert {:ok, 0} = Subprocess.stop(sub)
    assert_receive {:trace, ^tracker, :receive, {:DOWN, _, :process, ^proc, _}}
    # The DOWN is in the tracker's mailbox; a call is answered after it.
    :sys.get_state(tracker)
    assert File.ls!(Orphans.dir()) == []
  end

  @tag skip: @chmod_skip
  # It has necessarily started by then (its pid is only known once spawned);
  # it is stopped again rather than left running untracked.
  test "a program whose record cannot be written is stopped again" do
    boot(:mc)
    File.chmod!(Orphans.dir(), 0o500)
    on_exit(fn -> File.chmod(Orphans.dir(), 0o700) end)

    assert {:error, {:untracked, :eacces}} = Subprocess.start(["sh", "-c", @echo])
    assert File.ls!(Orphans.dir()) == []
  end

  test "a program started while the service restarts is still recorded" do
    {:ok, tracker} = GenServer.start(Orphans, [owner: dead_mc()], name: Orphans)
    ref = Process.monitor(tracker)
    # A crash, which the supervisor answers by starting it again.
    Process.exit(tracker, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}

    {:ok, sub} = Subprocess.start(["sh", "-c", @echo])
    assert [_record] = File.ls!(Orphans.dir())

    boot(:next)

    assert_receive {:subprocess_eof, reader} when reader == sub.reader, 5_000
    assert File.ls!(Orphans.dir()) == []
  end

  test "an MC that cannot read its own start time runs no program untracked" do
    # Its records would name an owner no later boot could tell from a live MC.
    # Off Windows that makes program starts fail closed (on Windows no start
    # time can ever be read, so tracking stays off there by design).
    boot(:blind, owner: %{"pid" => String.to_integer(System.pid()), "started" => nil})
    assert {:error, {:untracked, :no_start_time}} = Subprocess.start(["sh", "-c", @echo])
    assert File.ls!(Orphans.dir()) == []
  end

  test "a stat that cannot be read as a process is unknown, not gone" do
    rest = Enum.join(List.duplicate("0", 16) ++ ["999"], " ")
    assert {:ok, {"S", started, 123}} = Orphans.parse_stat("123 (sh) S 1 123 " <> rest)
    assert String.ends_with?(started, ":999")
    assert Orphans.parse_stat("123 (sh) S 1") == :unknown
    assert Orphans.parse_stat("123 (sh) S 1 x " <> rest) == :unknown
    # Non-numeric ticks stamped into a record could never be reproduced.
    garbage = Enum.join(List.duplicate("0", 16) ++ ["soon"], " ")
    assert Orphans.parse_stat("123 (sh) S 1 123 " <> garbage) == :unknown
    # Without the boot it started in, the ticks are no identity at all.
    assert Orphans.parse_stat("123 (sh) S 1 123 " <> rest, "") == :unknown
  end

  test "only a read that says the process is no more reads as gone" do
    # A program reaped between the read's open and its read answers :esrch.
    assert Orphans.unreadable_stat(:enoent) == :gone
    assert Orphans.unreadable_stat(:esrch) == :gone
    assert Orphans.unreadable_stat(:eacces) == :unknown
    assert Orphans.unreadable_stat(:eio) == :unknown
  end

  test "a sweep passes over only what started before the program, in the same boot" do
    assert Orphans.older?("boot-a:99", "boot-a:100")
    refute Orphans.older?("boot-a:100", "boot-a:100")
    refute Orphans.older?("boot-a:101", "boot-a:100")
    # Ticks of another boot say nothing about this one's.
    refute Orphans.older?("boot-b:1", "boot-a:100")
    refute Orphans.older?("boot-a:1", nil)
  end

  # A helper with a session of its own, as a daemon a program started has, that runs
  # `script` first. `setsid` waits for it, so its exit is the helper's.
  defp detached(env, script) do
    {:ok, proc} =
      Exile.Process.start_link(
        ["setsid", "--wait", "sh", "-c", script <> "; echo $$; exec sleep 600"],
        env: env
      )

    {:ok, line} = Exile.Process.read(proc)
    {proc, line |> String.trim() |> String.to_integer()}
  end

  defp kill({proc, pid}) do
    exit_ref = proc.exit_ref
    {_, 0} = System.cmd("kill", ["-KILL", "#{pid}"])
    assert_receive {^exit_ref, _status}, 5_000
    assert Orphans.gone?(pid)
  end

  test "what a program left at work in a folder is found, and signalled by nobody",
       %{tmp_dir: tmp} do
    # The path the kernel gives.
    {real, 0} = System.cmd("pwd", ["-P"], cd: tmp)
    dir = Path.join(String.trim(real), "shop")
    for path <- [dir <> "/src", dir <> "-2"], do: File.mkdir_p!(path)

    for {script, found?} <- [
          {"cd #{sh(dir)}", true},
          {"cd #{sh(dir)}/src", true},
          {"cd /; exec 9> #{sh(dir)}/open", true},
          {"cd /; exec 9> #{sh(dir)}/open; rm #{sh(dir)}/open", true},
          {"mkdir #{sh(dir)}/gone; cd #{sh(dir)}/gone; rmdir #{sh(dir)}/gone", true},
          {"cd /", false},
          {"cd #{sh(dir)}-2", false},
          {"cd #{sh(dir)}; rm -r #{sh(dir)}", true}
        ] do
      {_, entry} = Orphans.new_mark()
      {_, pid} = helper = detached([entry], script)
      assert {script, Orphans.left_behind(entry, dir, 0)} == {script, if(found?, do: pid)}
      refute Orphans.gone?(pid)

      # Another program's is not this one's.
      {_, other} = Orphans.new_mark()
      assert Orphans.left_behind(other, dir, 0) == nil
      kill(helper)
      assert Orphans.left_behind(entry, dir, 0) == nil
    end
  end

  test "what a program left at work that ends during the wait is not found", %{tmp_dir: tmp} do
    {real, 0} = System.cmd("pwd", ["-P"], cd: tmp)
    dir = String.trim(real)
    {_, entry} = Orphans.new_mark()
    helper = detached([entry], "cd #{sh(dir)}")

    look =
      Task.async(fn ->
        receive do: (:look -> Orphans.left_behind(entry, dir, 60_000))
      end)

    # Its first pause says a look has found the helper.
    :erlang.trace_pattern({Process, :sleep, 1}, true, [])
    :erlang.trace(look.pid, true, [:call])
    on_exit(fn -> :erlang.trace_pattern({Process, :sleep, 1}, false, []) end)
    send(look.pid, :look)
    assert_receive {:trace, _, :call, {Process, :sleep, _}}, 5_000

    kill(helper)
    assert Task.await(look, 10_000) == nil
  end

  test "tracking a program already gone is fine, and gone? tells it from a running one" do
    boot(:mc)
    assert :ok = Orphans.track(self(), 2_000_000_000, "mark")
    {:ok, sub} = Subprocess.start(["sh", "-c", @echo])
    pid = Subprocess.os_pid(sub)
    refute Orphans.gone?(pid)
    assert {:ok, 0} = Subprocess.stop(sub)
    assert Orphans.gone?(pid)
  end

  test "an MC that exited but was not reaped yet is gone" do
    # A zombie: the shell forks a child, then becomes `sleep`, which never waits for it.
    # The child exits only once its parent is `sleep`, so the shell cannot reap it first.
    child = ~S{sh -c 'while [ "$(cat /proc/$PPID/comm)" != sleep ]; do sleep 0.01; done'}
    {:ok, holder} = Exile.Process.start_link(["sh", "-c", child <> " & echo $!; exec sleep 60"])
    {:ok, line} = Exile.Process.read(holder)
    zombie = line |> String.trim() |> String.to_integer()
    await_zombie(zombie, 500)
    boot(:died, owner: %{"pid" => zombie, "started" => Orphans.started(zombie)})
    {:ok, sub} = Subprocess.start(["sh", "-c", @echo])
    :ok = stop_supervised(:died)

    boot(:next)

    assert_receive {:subprocess_eof, reader} when reader == sub.reader, 5_000
    assert File.ls!(Orphans.dir()) == []
    :ok = Exile.Process.kill(holder, :sigkill)
  end

  # Nothing tells a process other than the parent that a child exited without reaping
  # it, so this reads the child's state; the bound is only how long a failure waits.
  defp await_zombie(pid, tries) when tries > 0 do
    case File.read("/proc/#{pid}/stat") do
      {:ok, stat} ->
        if stat |> String.split(")") |> List.last() |> String.split() |> hd() == "Z" do
          :ok
        else
          Process.sleep(10)
          await_zombie(pid, tries - 1)
        end

      {:error, reason} ->
        flunk("#{pid} was reaped before it was seen as a zombie: #{reason}")
    end
  end

  test "an upgrade replaces an owner fun of the old code with the default" do
    assert {:ok, %{owner: nil}} = Orphans.code_change(nil, %{owner: fn -> %{} end}, [])

    given = %{"pid" => 1, "started" => "then"}
    assert {:ok, %{owner: ^given}} = Orphans.code_change(nil, %{owner: given}, [])
  end

  defp await_zombie(pid, 0), do: flunk("#{pid} never became a zombie")
end
