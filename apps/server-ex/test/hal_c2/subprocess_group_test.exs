defmodule HalC2.SubprocessGroupTest do
  # hal-c2/hal-c2#3305: stopping a program signalled its process group by the id it had,
  # after the program was reaped, when the id could already be another program's group.
  # A test cannot make the kernel hand a pid out again, so the reused group here is a
  # stranger's, named by a handle that is the stopped program's in all but its id.
  use ExUnit.Case, async: true

  alias HalC2.Subprocess
  alias HalC2.Subprocess.Orphans

  # Says its pid, then holds its group until its stdin closes.
  @holds "echo $$; while read l; do :; done"

  # A helper that says its pid and ignores SIGTERM, without the program's mark, as a
  # helper that scrubs its environment runs; then the program holds its group.
  @scrubbed_helper """
  env -u HAL_C2_PROGRAM_ID sh -c 'trap "" TERM; echo $$; exec sleep 600 </dev/null >/dev/null 2>&1' &
  while read l; do :; done
  """

  defp start(script) do
    {:ok, sub} = Subprocess.start(["sh", "-c", script], scope: false)
    reader = sub.reader
    assert_receive {:subprocess_lines, ^reader, [line]}, 5_000
    Subprocess.ack(sub)
    {sub, String.to_integer(String.trim(line))}
  end

  # The stopped program's handle on its group, as if the stranger's group had its id. It
  # is the one taken at its start: the stranger started before the stop, which a group
  # that took the id once the program was reaped cannot have.
  defp reused(stopped, stranger_pid) do
    group = stopped.group
    assert {:ok, _} = Subprocess.stop(stopped)
    assert Orphans.gone?(group.id)
    %{group | id: stranger_pid}
  end

  # A pid comes round again only after every other one has, so the program that has it
  # next starts ticks later; here the stranger waits out the first program's tick, or it
  # would look like the first program's leader.
  test "a group whose id another program took is never signalled" do
    {first, _} = start(@holds)
    past(first.group.seen)
    {stranger, pid} = start(@holds)
    handle = reused(first, pid)

    assert Subprocess.signal_group(handle, :sigkill) == :gone
    refute Orphans.gone?(pid)
    # Nor once the stop has looked again: the leader is still not the stopped program.
    assert Subprocess.signal_group(Subprocess.confirm_group(handle), :sigkill) == :gone
    refute Orphans.gone?(pid)

    assert {:ok, _} = Subprocess.stop(stranger)
  end

  test "a group with no proof it is the program's is not signalled" do
    {stranger, pid} = start(@holds)

    assert Subprocess.signal_group(%{id: pid, leader: nil, mark: nil, seen: nil}, :sigkill) ==
             :gone

    refute Orphans.gone?(pid)
    assert {:ok, _} = Subprocess.stop(stranger)
  end

  # The proof a helper without the mark is the program's is its start, before the stop
  # last saw the program lead its group; one of the same tick proves nothing, so this
  # waits out the tick the helper started in.
  test "a helper without the program's mark that ignores SIGTERM is gone once its program stops" do
    {sub, helper} = start(@scrubbed_helper)
    started = Orphans.started(helper)
    past(started)

    Subprocess.stop(sub)

    assert Orphans.gone?(helper)
  end

  # hal-c2/hal-c2#3301: a helper keeps every fd its program had beyond the three it
  # redirects. When one of those was the port's, Exile never saw an unscoped program
  # exit, its stop ended in `:kill_timeout`, and that exit killed an owner that does not
  # trap exits before the group kill could end the helper.
  @keeping_helper """
  sh -c 'echo $$; exec sleep 600 </dev/null >/dev/null 2>&1' &
  while read l; do :; done
  """

  for scope <- [true, false] do
    test "an owner that does not trap exits stops a program whose helper keeps the fds it was given (scope: #{scope})" do
      test = self()

      {owner, ref} =
        spawn_monitor(fn ->
          {:ok, sub} = Subprocess.start(["sh", "-c", @keeping_helper], scope: unquote(scope))
          reader = sub.reader
          assert_receive {:subprocess_lines, ^reader, [line]}, 5_000
          send(test, {:helper, String.to_integer(String.trim(line))})
          send(test, {:stopped, Subprocess.stop(sub)})
        end)

      assert_receive {:helper, helper}, 5_000
      on_exit(fn -> Exile.Process.Nif.nif_kill(helper, :sigkill) end)

      assert_receive {:stopped, {:ok, _}}, 10_000
      assert_receive {:DOWN, ^ref, :process, ^owner, :normal}, 5_000
      assert Orphans.gone?(helper)
    end
  end

  # hal-c2/hal-c2#3441: a helper that kept an unscoped program's stdout kept its reader
  # reading after the program had exited, and the owner never saw the output end.
  @stdout_helper """
  sh -c 'echo $$; exec sleep 600 </dev/null 2>/dev/null' &
  while read l; do :; done
  """

  test "a program that exits on its own ends the helper holding its stdout, and its reader" do
    {sub, helper} = start(@stdout_helper)
    on_exit(fn -> Exile.Process.Nif.nif_kill(helper, :sigkill) end)
    ref = sub.proc.exit_ref
    reader = sub.reader

    # Its input ends, so the program does; its owner takes the exit as the MC's do.
    Exile.Process.close_stdin(sub.proc)
    assert_receive {^ref, {:ok, 0}}, 5_000
    assert Subprocess.exit_status(sub, {ref, {:ok, 0}}) == {:ok, 0}

    assert_receive {:subprocess_eof, ^reader}, 5_000
    assert Subprocess.group_gone?(sub.group, System.monotonic_time(:millisecond) + 5_000)
    assert Orphans.gone?(helper)
    assert Subprocess.stop(sub) == :exited
  end

  # hal-c2/hal-c2#3486: an owner that waited for the exit (`exited/2`) left the group, and
  # the helper kept the reader reading.
  test "a program whose owner waits for its exit ends the helper holding its stdout, and its reader" do
    {sub, helper} = start(@stdout_helper)
    on_exit(fn -> Exile.Process.Nif.nif_kill(helper, :sigkill) end)
    reader = sub.reader

    Exile.Process.close_stdin(sub.proc)
    assert Subprocess.exited(sub, 5_000) == {:ok, 0}

    assert_receive {:subprocess_eof, ^reader}, 5_000
    assert Subprocess.group_gone?(sub.group, System.monotonic_time(:millisecond) + 5_000)
    assert Orphans.gone?(helper)
    assert Subprocess.stop(sub) == :exited
  end

  test "a handle is taken for the program a port runs, and a stop sees it still leads" do
    {sub, pid} = start(@holds)
    assert %{id: ^pid, leader: leader, mark: mark, seen: seen} = sub.group
    assert leader == Orphans.started(pid)
    assert is_binary(mark) and mark != ""
    refute Orphans.older?(seen, seen)
    refute Orphans.older?(Orphans.stamp(), seen)
    assert {:ok, _} = Subprocess.stop(sub)
  end

  # Where `/proc` is not (macOS), starts are `ps`'s, to the second in UTC.
  test "starts ps reads are told apart to the second" do
    assert Orphans.older?("Mon Dec 21 10:00:00 2026", "Mon Dec 21 10:00:01 2026")
    assert Orphans.older?("Thu Dec 31 23:59:59 2026", "Fri Jan  1 00:00:00 2027")
    refute Orphans.older?("Mon Dec 21 10:00:00 2026", "Mon Dec 21 10:00:00 2026")
    refute Orphans.older?("Mon Dec 21 10:00:01 2026", "Mon Dec 21 10:00:00 2026")
    # A start of one clock says nothing against the other's, nor does one that does not read.
    refute Orphans.older?("Mon Dec 21 10:00:00 2026", "boot-a:100")
    refute Orphans.older?("Mon Foo 21 10:00:00 2026", "Mon Dec 21 10:00:01 2026")
  end

  test "ps output is read for the running members of one group" do
    out = """
       12 Ss      12 Mon Dec 21 10:00:00 2026
       13 Z       12 Mon Dec 21 10:00:01 2026
       14 S      140 Mon Dec 21 10:00:02 2026
       15 R+      12 Tue Dec  1 09:00:00 2026
    garbage
    """

    assert Orphans.parse_ps_members(out, 12) == [
             {"12", "Mon Dec 21 10:00:00 2026"},
             {"15", "Tue Dec  1 09:00:00 2026"}
           ]
  end

  test "a program's descendants are found through their parents, in any group" do
    table =
      Orphans.parse_ps_table("""
          1     0 Ss  Mon Dec 21 10:00:00 2026
         12     1 Ss  Mon Dec 21 10:00:01 2026
         13    12 S+  Mon Dec 21 10:00:02 2026
         14    13 R   Tue Dec  1 09:00:00 2026
         15    12 Z   Mon Dec 21 10:00:03 2026
         16     1 S   Mon Dec 21 10:00:04 2026
      garbage
      """)

    assert Enum.sort(Orphans.descendants(table, [12])) == [
             {13, "Mon Dec 21 10:00:02 2026"},
             {14, "Tue Dec  1 09:00:00 2026"}
           ]

    assert Orphans.descendants(table, [13, 14]) == []
    assert Orphans.descendants(table, [99]) == []
    # Pids that changed hands as they were read can name a circle.
    assert [{21, _}] = Orphans.descendants(%{20 => {21, "a"}, 21 => {20, "b"}}, [20])
  end

  @tag skip: if(System.find_executable("ps"), do: false, else: "no ps here")
  test "ps names a running program in its group, with a start that reads" do
    {sub, pid} = start(@holds)
    later = Calendar.strftime(DateTime.add(DateTime.utc_now(), 2), "%a %b %d %H:%M:%S %Y")

    assert Enum.any?(Orphans.ps_group_members(pid), fn {member, started} ->
             member == "#{pid}" and Orphans.older?(started, later)
           end)

    assert {:ok, _} = Subprocess.stop(sub)
  end

  defp past(started) do
    unless Orphans.older?(started, Orphans.stamp()), do: past(started)
  end
end
