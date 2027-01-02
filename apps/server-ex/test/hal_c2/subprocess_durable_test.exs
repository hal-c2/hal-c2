defmodule HalC2.SubprocessDurableTest do
  use ExUnit.Case, async: false

  alias HalC2.JsonRpc.Connection
  alias HalC2.Subprocess
  alias HalC2.Subprocess.Durable

  @moduletag :tmp_dir
  @echo ["sh", "-c", ~s(while read l; do echo "got $l"; done)]

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :durable_programs, true)

    on_exit(fn ->
      Application.put_env(:hal_c2, :home, previous)
      Application.put_env(:hal_c2, :durable_programs, false)
    end)

    {:ok, home: dir}
  end

  # A program's dir as `Durable.launch/3` makes it, as far as its MCP credentials go.
  defp program_dir(thread_id) do
    dir = Durable.new_dir(thread_id)
    File.mkdir_p!(dir)
    File.touch!(Path.join(dir, "mcp"))
    dir
  end

  defp saved(dir), do: :erlang.binary_to_term(File.read!(Path.join(dir, "snapshot")))

  defp lines(sub, count, acc \\ [], offset \\ 0)
  defp lines(_sub, 0, acc, offset), do: {Enum.reverse(acc), offset}

  defp lines(sub, count, acc, offset) do
    receive do
      {:subprocess_lines, _, new} ->
        Subprocess.ack(sub)
        lines(sub, count - length(new), Enum.reverse(new) ++ acc, offset)

      {:subprocess_offset, _, offset} ->
        lines(sub, count, acc, offset)
    after
      5_000 -> flunk("got #{inspect(acc)}, #{count} more expected")
    end
  end

  # The offset message follows its lines.
  defp offset(fallback) do
    receive do
      {:subprocess_offset, _, offset} -> offset
    after
      200 -> fallback
    end
  end

  # The error reaches the log and the user's turn; the raise it came from holds the
  # program's arguments and environment (hal-c2/hal-c2#3631).
  test "a program that cannot be spawned names neither its arguments nor its environment" do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        # A port takes no NUL in a variable.
        assert Subprocess.start(["cat", "argument"],
                 durable: "t1",
                 env: [{"SECRET", "hunter2\0"}]
               ) == {:error, {:durable, ArgumentError}}
      end)

    refute log =~ ~r/argument|hunter2|SECRET/
  end

  # `survivors/0` passes over a dir kept for a scope it could not stop; the record of
  # the sandbox a thread's session started in names the one it goes on with.
  test "a thread's sandbox is its newest program's that can be stopped" do
    record = fn thread, key, created, unstopped? ->
      dir = Durable.new_dir(thread)
      File.mkdir_p!(dir)
      meta = %{"thread" => thread, "created" => created}
      meta = if key, do: Map.put(meta, "agentSandbox", key), else: meta
      File.write!(Path.join(dir, "meta"), JSON.encode!(meta))
      if unstopped?, do: File.touch!(Path.join(dir, "unstopped"))
    end

    record.("t1", "bubblewrap", 1, false)
    record.("t1", "microvm", 2, true)
    record.("t2", "bubblewrap", 1, false)
    record.("t2", nil, 2, false)

    assert Durable.sandboxes() == %{"t1" => "bubblewrap"}
  end

  test "a program goes on after its VM is killed, and a later VM connects to it", %{home: home} do
    # A VM of its own, killed the way a crash kills one, with no chance to tidy up.
    script = """
    {:ok, _} = Application.ensure_all_started(:exile)
    Application.put_env(:hal_c2, :home, #{inspect(home)})
    Application.put_env(:hal_c2, :durable_programs, true)
    {:ok, sub} = HalC2.Subprocess.start(#{inspect(@echo)}, durable: "t1")
    HalC2.Subprocess.write_line(sub, "before")
    receive do {:subprocess_lines, _, _} -> :ok end
    offset = receive do {:subprocess_offset, _, offset} -> offset end
    IO.puts("ATTACHED \#{sub.durable.dir} \#{offset} \#{HalC2.Subprocess.os_pid(sub)}")
    HalC2.Subprocess.write_line(sub, "while dying")
    Process.sleep(200)
    System.cmd("kill", ["-KILL", System.pid()])
    """

    paths = Enum.flat_map(:code.get_path(), &["-pa", to_string(&1)])
    {out, status} = System.cmd("elixir", paths ++ ["-e", script], stderr_to_stdout: true)
    assert status != 0

    [_, dir, offset, pid] = Regex.run(~r/ATTACHED (\S+) (\d+) (\d+)/, out)
    assert Durable.attachable?(dir)

    {:ok, sub} = Subprocess.adopt(dir, String.to_integer(offset))
    assert Subprocess.os_pid(sub) == String.to_integer(pid)
    Subprocess.write_line(sub, "after")

    # Written with no MC reading, and what was sent to the new one.
    assert {["got while dying", "got after"], _} = lines(sub, 2)
    assert {:ok, _} = Subprocess.stop(sub)
    refute File.exists?(dir)
  end

  test "an unfinished line is read whole from where the last whole line ended" do
    {:ok, sub} =
      Subprocess.start(["sh", "-c", ~s(printf 'one\\ntw'; read l; printf 'o\\n'; read l)],
        durable: "t1"
      )

    assert {["one"], _} = lines(sub, 1)
    offset = offset(4)
    assert offset == 4
    dir = sub.durable.dir
    HalC2.Orchestration.Recovery.leaving(true)
    assert Subprocess.stop(sub) == :detached
    HalC2.Orchestration.Recovery.leaving(false)

    {:ok, sub} = Subprocess.adopt(dir, offset)
    Subprocess.write_line(sub, "go")
    assert {["two"], _} = lines(sub, 1)
    Subprocess.stop(sub)
  end

  test "a line past the owner's limit ends the reading, adopted or started" do
    script = ~S"""
    import sys
    print("12345", flush=True)
    sys.stdin.readline()
    print("123456", flush=True)
    sys.stdin.readline()
    """

    {:ok, sub} = Subprocess.start(["python3", "-c", script], durable: "t1", max_line: 5)
    assert {["12345"], offset} = lines(sub, 1)
    offset = offset(offset)
    dir = sub.durable.dir
    HalC2.Orchestration.Recovery.leaving(true)
    assert Subprocess.stop(sub) == :detached
    HalC2.Orchestration.Recovery.leaving(false)

    {:ok, sub} = Subprocess.adopt(dir, offset, nil, 5)
    Subprocess.write_line(sub, "go")
    reader = sub.reader
    assert_receive {:subprocess_too_long, ^reader}, 5_000
    refute_received {:subprocess_lines, _, _}
    Subprocess.stop(sub)
  end

  test "an oversized line is dropped whole, and its tail is not a line after a resume" do
    script = ~S"""
    import sys
    print("one", flush=True)
    sys.stdin.readline()
    print("x" * 9_000_000, flush=True)
    print("two", flush=True)
    sys.stdin.readline()
    print("three", flush=True)
    sys.stdin.readline()
    """

    {:ok, sub} = Subprocess.start(["python3", "-c", script], durable: "t1")
    assert {["one"], _} = lines(sub, 1)

    Subprocess.write_line(sub, "go")
    # The 9 MB line is dropped; "two" is the next line handed up, and the
    # offset is every byte so far ("one\n", the dropped line, "two\n").
    assert {["two"], offset} = lines(sub, 1)
    offset = offset(offset)
    assert offset == 4 + 9_000_001 + 4

    dir = sub.durable.dir
    HalC2.Orchestration.Recovery.leaving(true)
    assert Subprocess.stop(sub) == :detached
    HalC2.Orchestration.Recovery.leaving(false)

    {:ok, sub} = Subprocess.adopt(dir, offset)
    Subprocess.write_line(sub, "go")
    assert {["three"], _} = lines(sub, 1)
    Subprocess.stop(sub)
  end

  test "the end of a program ends its output, with its status" do
    {:ok, sub} = Subprocess.start(["sh", "-c", "echo bye; exit 3"], durable: "t1")
    assert {["bye"], _} = lines(sub, 1)
    assert_receive {:subprocess_eof, _}, 5_000
    assert {:ok, 3} = Subprocess.stop(sub)
  end

  # Holds each launch between the program's start and the read of its start time until the
  # program has ended, as a loaded machine does by chance.
  defp end_before_read do
    test = self()

    HalC2.Test.Env.put_app(:durable_spawned_hook, fn pid ->
      ended = await_gone(pid, 300)
      send(test, {:spawned, pid, ended})
    end)
  end

  test "a program that ended before its start time was read ends as any other does" do
    end_before_read()

    {:ok, sub} =
      Subprocess.start(["sh", "-c", "echo bye; echo 'no config' >&2; exit 3"],
        durable: "t1",
        stderr_tail: true
      )

    assert_received {:spawned, _pid, true}
    assert {["bye"], _} = lines(sub, 1)
    assert_receive {:subprocess_eof, _}, 5_000
    assert {:ok, 3} = Subprocess.exited(sub, 5_000)
    assert Subprocess.stderr_tail(sub) =~ "no config"
    assert {:ok, 3} = Subprocess.stop(sub)
    refute File.exists?(sub.durable.dir)
  end

  # Its pid may be another process's by then, so nothing is left that could signal it.
  test "a program that ended before its start time was read has no pid on record" do
    end_before_read()
    {:ok, sub} = Subprocess.start(["sh", "-c", "exit 3"], durable: "t1")
    assert_received {:spawned, pid, true}

    assert Subprocess.os_pid(sub) == nil
    refute Durable.running?(sub.durable.dir)
    assert Durable.programs() == []
    refute File.read!(Path.join(sub.durable.dir, "meta")) =~ ~s("pid")
    refute "#{pid}" in Durable.attach_args(sub.durable.dir, 0)
    assert {:ok, 3} = Subprocess.stop(sub)
  end

  # The shim itself was killed, so nobody wrote how the program ended.
  test "a program killed before its start time was read ends without a status" do
    HalC2.Test.Env.put_app(:durable_spawned_hook, fn pid ->
      {_, 0} = System.cmd("kill", ["-KILL", "--", "-#{pid}"])
      true = await_gone(pid, 300)
    end)

    {:ok, sub} = Subprocess.start(["sh", "-c", "read l"], durable: "t1")
    assert_receive {:subprocess_eof, _}, 5_000
    assert :unknown = Subprocess.exited(sub, 5_000)
    Subprocess.stop(sub)
    refute File.exists?(sub.durable.dir)
  end

  # Reads of a process's start time answer nothing from here on: no boot to name it by.
  defp unreadable_starts do
    test = self()
    key = {HalC2.Subprocess.Orphans, :boot_id}
    boot = :persistent_term.get(key, nil)

    restore = fn ->
      if boot, do: HalC2.PersistentTerm.put(key, boot), else: :persistent_term.erase(key)
    end

    on_exit(restore)

    HalC2.Test.Env.put_app(:durable_spawned_hook, fn pid ->
      HalC2.PersistentTerm.put(key, "")
      send(test, {:spawned, pid})
    end)

    restore
  end

  # Nothing can name it by its start time, so its watcher stops it, its dir gone: what it
  # started that no polite signal ends goes too.
  test "a running program whose start time cannot be read is refused and stopped", %{home: home} do
    HalC2.Test.Env.put_app(:durable_look_seconds, 1)
    restore = unreadable_starts()
    left = Path.join(home, "left")
    program = ["sh", "-c", ~S{sh -c 'trap "" TERM; echo $$ >"$1"; sleep 60' _ "$1" & read l}, "_"]

    assert {:error, reason} = Subprocess.start(program ++ [left], durable: "t1")
    assert_received {:spawned, pid}
    assert inspect(reason) =~ "no_start_time"
    restore.()
    assert await_gone(pid, 300)
    assert await_gone(left |> File.read!() |> String.trim() |> String.to_integer(), 300)
    assert Path.wildcard(Path.join(Durable.root(), "*")) == []
  end

  test "a program that closes its stdout and runs on ends its output, and keeps running" do
    program = ["sh", "-c", "echo bye; exec >&-; read l; exit 5"]
    {:ok, sub} = Subprocess.start(program, durable: "t1")
    assert {["bye"], _} = lines(sub, 1)
    assert_receive {:subprocess_eof, _}, 2_000
    assert Subprocess.exited(sub, 0) == :running
    :ok = Subprocess.write_line(sub, "go")
    assert {:ok, 5} = Subprocess.exited(sub, 5_000)
    Subprocess.stop(sub)
  end

  test "a write to a program that closed its stdin fails, and never waits" do
    program = ["sh", "-c", "exec <&-; echo deaf; sleep 30"]
    {:ok, sub} = Subprocess.start(program, durable: "t1")
    assert {["deaf"], _} = lines(sub, 1)
    _ = Subprocess.write_line(sub, "anyone?")
    assert_receive {:subprocess_write_failed, _, :epipe}, 2_000
    Subprocess.stop(sub)
  end

  # The helper that took the failed write has gone, and its reader with it, so nothing
  # reports the status: a Claude whose interpreter was missing ended as a failed write
  # rather than as one that could not start (hal-c2/hal-c2#2579).
  test "a program whose write failed still has its status once it ends" do
    program = ["sh", "-c", "exec <&-; echo deaf; sleep 0.5; exit 3"]
    {:ok, sub} = Subprocess.start(program, durable: "t1")
    assert {["deaf"], _} = lines(sub, 1)
    _ = Subprocess.write_line(sub, "anyone?")
    assert_receive {:subprocess_write_failed, _, :epipe}, 2_000
    assert {:ok, 3} = Subprocess.exited(sub, 5_000)
    Subprocess.stop(sub)
  end

  test "an agent run durably starts at nice 10 above an MC raised to -4" do
    Application.put_env(:hal_c2, :agent_nice_probe, "echo -4")
    on_exit(fn -> Application.delete_env(:hal_c2, :agent_nice_probe) end)
    own = ["sh", "-c", "ps -o nice= -p $$"]
    {plain, 0} = System.cmd("sh", ["-c", "ps -o nice= -p $$"])

    {:ok, sub} = Subprocess.start(own, durable: "t1")
    assert {[nice], _} = lines(sub, 1)

    assert String.to_integer(String.trim(nice)) ==
             min(String.to_integer(String.trim(plain)) + 14, 19)

    Subprocess.stop(sub)
  end

  test "a program starts with no signal ignored, and leads its group" do
    script = ~S"""
    import signal, os
    print(signal.getsignal(signal.SIGINT) == signal.default_int_handler,
          signal.getsignal(signal.SIGQUIT) == signal.SIG_DFL,
          os.getpgrp() == os.getppid(), flush=True)
    input()
    """

    {:ok, sub} = Subprocess.start(["python3", "-c", script], durable: "t1")
    assert {["True True True"], _} = lines(sub, 1)
    Subprocess.stop(sub)
  end

  test "a shim gone without its report still gets all the output read, then ends" do
    program = ~S|i=0; while [ $i -lt 3000 ]; do echo line$i; i=$((i+1)); done; sleep 60|
    {:ok, sub} = Subprocess.start(["sh", "-c", program], durable: "t1")
    %{"group" => group} = JSON.decode!(File.read!(Path.join(sub.durable.dir, "meta")))
    Process.sleep(200)
    System.cmd("kill", ["-KILL", "--", "-#{group}"])
    assert {lines, _} = lines(sub, 3000)
    assert List.last(lines) == "line2999"
    assert_receive {:subprocess_eof, _}, 10_000
    Subprocess.stop(sub)
  end

  test "output a stopped program left is read to its end when adopted later" do
    {:ok, sub} = Subprocess.start(["sh", "-c", "echo one; echo two; exit 4"], durable: "t1")
    dir = sub.durable.dir
    HalC2.Orchestration.Recovery.leaving(true)
    :detached = Subprocess.stop(sub)
    HalC2.Orchestration.Recovery.leaving(false)
    flush_messages()
    Process.sleep(300)

    {:ok, sub} = Subprocess.adopt(dir, 0)
    assert {["one", "two"], _} = lines(sub, 2)
    assert_receive {:subprocess_eof, _}, 5_000
    assert {:ok, 4} = Subprocess.stop(sub)
  end

  test "saving flushes first; output's saves wait and a write's do not", %{home: home} do
    dir = Path.join(home, "program")
    File.mkdir_p!(dir)
    snapshot = Path.join(dir, "snapshot")
    me = self()

    flush = fn state ->
      send(me, :flushed)
      %{state | buffer: %{}}
    end

    state = %{thread_id: "t1", buffer: %{"a" => "text"}}
    point = %{dir: dir, offset: 1, channel: %{}, wrote: false}

    state = Durable.checkpoint(point, __MODULE__, state, flush)
    refute File.exists?(snapshot)
    assert_receive :durable_save, 1_000
    state = Durable.save_due(state, flush)
    assert_received :flushed
    assert %{state: %{buffer: buffer}} = :erlang.binary_to_term(File.read!(snapshot))
    assert buffer == %{}

    File.rm!(snapshot)
    Durable.checkpoint(%{point | wrote: true}, __MODULE__, state, flush)
    assert File.exists?(snapshot)
  end

  test "a program that ignores SIGTERM still ends when no MC comes back", %{home: home} do
    Application.put_env(:hal_c2, :durable_look_seconds, 1)
    on_exit(fn -> Application.delete_env(:hal_c2, :durable_look_seconds) end)

    {:ok, program} =
      Durable.launch("t1", ["sh", "-c", "trap '' TERM; while :; do sleep 1; done"], [])

    # After the shim's own first touch. No helper touches it: long stale, as an MC gone
    # for good leaves it.
    Process.sleep(500)
    long_ago = :calendar.system_time_to_universal_time(System.os_time(:second) - 3600, :second)
    File.touch!(Path.join(program.dir, "alive"), long_ago)
    assert home != nil
    assert await_gone(program.pid, 200)
  end

  # An MC started inside an agent session has HAL_C2_DURABLE_LOOK set itself, and
  # `Subprocess.start/2` blanks it for the program: the blank must not beat the shim's.
  test "the watchdog keeps its look when the MC's own environment sets one" do
    Application.put_env(:hal_c2, :durable_look_seconds, 1)
    on_exit(fn -> Application.delete_env(:hal_c2, :durable_look_seconds) end)
    put_mc_look("30")

    {:ok, sub} =
      Subprocess.start(["sh", "-c", "trap '' TERM; while :; do sleep 1; done"], durable: "t1")

    %{"pid" => pid, "group" => group} =
      JSON.decode!(File.read!(Path.join(sub.durable.dir, "meta")))

    on_exit(fn ->
      System.cmd("kill", ["-s", "KILL", "--", "-#{group}"], stderr_to_stdout: true)
    end)

    # The helper touches `alive` while attached; let it go, as an MC gone for good does.
    HalC2.Orchestration.Recovery.leaving(true)
    :detached = Subprocess.stop(sub)
    HalC2.Orchestration.Recovery.leaving(false)
    Process.sleep(500)
    long_ago = :calendar.system_time_to_universal_time(System.os_time(:second) - 3600, :second)
    File.touch!(Path.join(sub.durable.dir, "alive"), long_ago)
    assert await_gone(pid, 200)
  end

  # Sets the MC's own HAL_C2_DURABLE_LOOK for one test, restoring what it was: the
  # suite itself may run inside an agent session that sets it.
  defp put_mc_look(value) do
    previous = System.get_env("HAL_C2_DURABLE_LOOK")
    System.put_env("HAL_C2_DURABLE_LOOK", value)

    on_exit(fn ->
      if previous,
        do: System.put_env("HAL_C2_DURABLE_LOOK", previous),
        else: System.delete_env("HAL_C2_DURABLE_LOOK")
    end)
  end

  # The shim exports its interval to the program only if it forgets to unset it.
  if :os.type() == {:unix, :linux} do
    test "the program does not inherit the shim's interval" do
      put_mc_look("30")
      script = ~S"tr '\0' '\n' </proc/$$/environ | grep -c '^HAL_C2_DURABLE_LOOK='; sleep 30"
      {:ok, sub} = Subprocess.start(["sh", "-c", script], durable: "t1")
      %{"group" => group} = JSON.decode!(File.read!(Path.join(sub.durable.dir, "meta")))

      on_exit(fn ->
        System.cmd("kill", ["-s", "KILL", "--", "-#{group}"], stderr_to_stdout: true)
      end)

      assert {["0"], _} = lines(sub, 1)
    end
  end

  # The shim must not overwrite what the caller exports: these are names its watcher
  # uses and names the shim itself once assigned.
  test "the program keeps the caller's variables whatever the shim names its own" do
    names = ~w(dir err look wait_minutes shim watch status shim_dir)
    script = "echo \"#{Enum.map_join(names, " ", &"$#{&1}")}\"; sleep 30"

    {:ok, sub} =
      Subprocess.start(["sh", "-c", script],
        durable: "t1",
        env: Enum.map(names, &{&1, "x" <> &1})
      )

    %{"group" => group} = JSON.decode!(File.read!(Path.join(sub.durable.dir, "meta")))

    on_exit(fn ->
      System.cmd("kill", ["-s", "KILL", "--", "-#{group}"], stderr_to_stdout: true)
    end)

    assert {[line], _} = lines(sub, 1)
    assert line == Enum.map_join(names, " ", &("x" <> &1))
  end

  defp await_gone(_pid, 0), do: false

  defp await_gone(pid, tries) do
    if HalC2.Subprocess.Orphans.gone?(pid) do
      true
    else
      Process.sleep(100)
      await_gone(pid, tries - 1)
    end
  end

  test "text a later flush writes is saved again, and a stop saves the latest", %{home: home} do
    dir = Path.join(home, "flushed")
    File.mkdir_p!(dir)
    snapshot = Path.join(dir, "snapshot")
    flush = fn state -> %{state | buffer: %{}} end
    keep = & &1
    state = %{thread_id: "t1", buffer: %{"a" => "A\n\nB"}}
    point = %{dir: dir, offset: 1, channel: %{}, wrote: true}

    state = Durable.checkpoint(point, __MODULE__, state, keep)
    assert %{state: %{buffer: %{"a" => _}}} = :erlang.binary_to_term(File.read!(snapshot))

    # The flush timer writes what the save still holds.
    written = %{state | buffer: %{"a" => "B"}}
    assert Durable.flushed(state, written) == written
    assert_receive :durable_save, 1_000
    Durable.save_due(written, keep)
    assert %{state: %{buffer: %{"a" => "B"}}} = :erlang.binary_to_term(File.read!(snapshot))

    HalC2.Orchestration.Recovery.leaving(true)
    Durable.leaving(%{written | buffer: %{"a" => "BC"}}, flush)
    HalC2.Orchestration.Recovery.leaving(false)
    assert %{state: %{buffer: buffer}} = :erlang.binary_to_term(File.read!(snapshot))
    assert buffer == %{}
  end

  # The MC stops HAL-C2's MCP server, and its table of credentials, before the runtimes
  # that save as they go: the program's credential must still be in that last save, or
  # the next MC refuses its agent's every HAL-C2 tool call (#840).
  test "a stop after the MCP server went keeps the program's credential", %{home: home} do
    dir = Path.join(home, "credential")
    File.mkdir_p!(dir)
    snapshot = Path.join(dir, "snapshot")
    start_supervised!(HalC2.Mcp)
    caller = %{thread_id: "t1", instance: "claudeAgent", capabilities: MapSet.new(), plugin: nil}
    :ets.insert(HalC2.Mcp.Credentials, {"token", caller, 0})
    state = %{thread_id: "t1", buffer: %{}}
    point = %{dir: dir, offset: 1, channel: %{}, wrote: true}

    Durable.checkpoint(point, __MODULE__, state, & &1)
    assert %{mcp: [{"token", _, _}]} = :erlang.binary_to_term(File.read!(snapshot))

    stop_supervised!(HalC2.Mcp)
    HalC2.Orchestration.Recovery.leaving(true)
    Durable.leaving(state, & &1)
    HalC2.Orchestration.Recovery.leaving(false)
    assert %{mcp: [{"token", _, _}] = saved} = :erlang.binary_to_term(File.read!(snapshot))

    # The next MC honours it again.
    start_supervised!(HalC2.Mcp)
    :ok = HalC2.Mcp.restore(saved)
    assert [{"token", %{thread_id: "t1"}, _}] = HalC2.Mcp.credentials("t1")
  end

  # The save the next MC restores from can come after a revocation, from what the save
  # before it held: a credential revoked before the stop stays revoked.
  test "a credential revoked before the stop is not restored" do
    dir = program_dir("t1")
    snapshot = Path.join(dir, "snapshot")
    start_supervised!(HalC2.Mcp)
    caller = %{thread_id: "t1", instance: "claudeAgent", capabilities: MapSet.new(), plugin: nil}
    :ets.insert(HalC2.Mcp.Credentials, {"token", caller, 0})
    state = %{thread_id: "t1", buffer: %{}}
    point = %{dir: dir, offset: 1, channel: %{}, wrote: true}

    Durable.checkpoint(point, __MODULE__, state, & &1)
    :ok = HalC2.Mcp.revoke("t1")

    stop_supervised!(HalC2.Mcp)
    HalC2.Orchestration.Recovery.leaving(true)
    Durable.leaving(state, & &1)
    HalC2.Orchestration.Recovery.leaving(false)

    start_supervised!(HalC2.Mcp)
    Durable.restored(state, :conn, nil, :erlang.binary_to_term(File.read!(snapshot)))
    assert HalC2.Mcp.credentials("t1") == []
  end

  # The stop's save leaves out what the runtime kept from before a revocation, so a
  # `revoked` the next MC cannot read holds the revoked credential back from no one,
  # and no later save carries it (hal-c2/hal-c2#2149).
  test "a credential revoked before the stop is not in the stop's save" do
    start_supervised!(Durable)
    dir = program_dir("t1")
    revoked = Path.join(dir, "revoked")
    on_exit(fn -> File.chmod(revoked, 0o644) end)
    start_supervised!(HalC2.Mcp)
    caller = %{thread_id: "t1", instance: "claudeAgent", capabilities: MapSet.new(), plugin: nil}
    :ets.insert(HalC2.Mcp.Credentials, {"token", caller, 0})
    state = %{thread_id: "t1", buffer: %{}}
    point = %{dir: dir, offset: 1, channel: %{}, wrote: true}

    Durable.checkpoint(point, __MODULE__, state, & &1)
    :ok = HalC2.Mcp.revoke("t1")
    File.chmod!(revoked, 0o000)

    stop_supervised!(HalC2.Mcp)
    HalC2.Orchestration.Recovery.leaving(true)
    Durable.leaving(state, & &1)
    HalC2.Orchestration.Recovery.leaving(false)
    assert saved(dir).mcp == []

    # The next MC remembers nothing, and has nothing to hold back or save again.
    stop_supervised!(Durable)
    start_supervised!(Durable)
    start_supervised!(HalC2.Mcp)
    Durable.restored(state, :conn, nil, saved(dir))
    Durable.checkpoint(point, __MODULE__, state, & &1)
    assert saved(dir).mcp == []
  end

  # An idle program saves nothing, so its last save has the credential from before it
  # lapsed: an MC that crashed must not give it another idle day (hal-c2/hal-c2#3152).
  test "a credential that lapsed since the last save is restored lapsed", %{home: home} do
    dir = program_dir("t1")
    snapshot = Path.join(dir, "snapshot")
    start_supervised!({HalC2.Store, path: Path.join(home, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(Durable)
    start_supervised!(HalC2.Mcp)
    caller = %{thread_id: "t1", instance: "codex", capabilities: MapSet.new(), plugin: nil}
    now = System.monotonic_time(:millisecond)
    :ets.insert(HalC2.Mcp.Credentials, {"token", caller, now})
    state = %{thread_id: "t1", buffer: %{}}
    point = %{dir: dir, offset: 1, channel: %{}, wrote: true}
    Durable.checkpoint(point, __MODULE__, state, & &1)

    ping = JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"})
    day_ago = now - (24 * 60 + 1) * 60 * 1_000
    :ets.update_element(HalC2.Mcp.Credentials, "token", {3, day_ago})
    assert {401, _} = HalC2.Mcp.handle("Bearer token", ping)

    crash = fn ->
      stop_supervised!(HalC2.Mcp)
      start_supervised!(HalC2.Mcp)
      Durable.restored(state, :conn, nil, :erlang.binary_to_term(File.read!(snapshot)))
    end

    crash.()
    assert [{"token", _, :lapsed}] = HalC2.Mcp.credentials("t1")
    assert {401, _} = HalC2.Mcp.handle("Bearer token", ping)

    # The thread's next run has it answer again, and that outlives a crash too.
    run = %{"id" => "run-1", "status" => "running"}
    {:ok, _} = HalC2.Streams.commit("t1", :thread, [{"run", "run-1", %{"s" => run}}])
    assert {200, _} = HalC2.Mcp.handle("Bearer token", ping)
    crash.()
    assert [{"token", _, used}] = HalC2.Mcp.credentials("t1")
    assert is_integer(used)
  end

  test "a lapse that cannot be saved or cleared is logged" do
    dir = program_dir("t1")
    start_supervised!(Durable)
    path = Path.join(dir, "lapsed")
    File.write!(path, "token\n")
    File.chmod!(path, 0o444)

    for {name, words} <- [lapsed: "lapse not saved", unlapsed: "lapse not cleared"] do
      log = ExUnit.CaptureLog.capture_log(fn -> apply(Durable, name, ["t1", "token"]) end)
      assert log =~ "#{words} (:eacces)"
      refute log =~ "token"
    end
  end

  # A revocation that cannot reach the disk (full, failing) leaves the token in the save
  # already there, and the next save can keep it too: the program then gets no
  # credential back rather than the revoked one.
  test "a revocation that cannot be saved restores no credential" do
    dir = program_dir("t1")
    snapshot = Path.join(dir, "snapshot")
    start_supervised!(HalC2.Mcp)
    caller = %{thread_id: "t1", instance: "claudeAgent", capabilities: MapSet.new(), plugin: nil}
    :ets.insert(HalC2.Mcp.Credentials, {"token", caller, 0})
    state = %{thread_id: "t1", buffer: %{}}
    point = %{dir: dir, offset: 1, channel: %{}, wrote: true}

    Durable.checkpoint(point, __MODULE__, state, & &1)
    File.write!(Path.join(dir, "revoked"), "")
    File.chmod!(Path.join(dir, "revoked"), 0o444)
    :ok = HalC2.Mcp.revoke("t1")

    # From the save before the revocation, as after a crash.
    before = :erlang.binary_to_term(File.read!(snapshot))
    assert [{"token", _, _}] = before.mcp
    Durable.restored(state, :conn, nil, before)
    assert HalC2.Mcp.credentials("t1") == []

    # From the stop's save, after the server went.
    stop_supervised!(HalC2.Mcp)
    HalC2.Orchestration.Recovery.leaving(true)
    Durable.leaving(state, & &1)
    HalC2.Orchestration.Recovery.leaving(false)

    start_supervised!(HalC2.Mcp)
    Durable.restored(state, :conn, nil, :erlang.binary_to_term(File.read!(snapshot)))
    assert HalC2.Mcp.credentials("t1") == []
  end

  # Revocations that cannot be read may hold any saved token.
  test "revocations that cannot be read restore no credential" do
    dir = program_dir("t1")
    start_supervised!(HalC2.Mcp)
    caller = %{thread_id: "t1", instance: "claudeAgent", capabilities: MapSet.new(), plugin: nil}
    :ets.insert(HalC2.Mcp.Credentials, {"token", caller, 0})
    state = %{thread_id: "t1", buffer: %{}}
    point = %{dir: dir, offset: 1, channel: %{}, wrote: true}

    Durable.checkpoint(point, __MODULE__, state, & &1)
    File.write!(Path.join(dir, "revoked"), "other\n")
    File.chmod!(Path.join(dir, "revoked"), 0o000)
    stop_supervised!(HalC2.Mcp)

    start_supervised!(HalC2.Mcp)
    snapshot = :erlang.binary_to_term(File.read!(Path.join(dir, "snapshot")))
    assert [{"token", _, _}] = snapshot.mcp
    Durable.restored(state, :conn, nil, snapshot)
    assert HalC2.Mcp.credentials("t1") == []
  end

  # Unreadable revocations hold the saved credentials back rather than drop them: the
  # saves keep them, and a restore that can read the revocations again hands back those
  # never revoked.
  test "credentials held back while revocations cannot be read come back once they can" do
    start_supervised!(Durable)
    dir = program_dir("t1")
    revoked = Path.join(dir, "revoked")
    on_exit(fn -> File.chmod(revoked, 0o644) end)
    start_supervised!(HalC2.Mcp)
    caller = %{thread_id: "t1", instance: "claudeAgent", capabilities: MapSet.new(), plugin: nil}
    :ets.insert(HalC2.Mcp.Credentials, [{"kept", caller, 0}, {"gone", caller, 0}])
    state = %{thread_id: "t1", buffer: %{}}
    point = %{dir: dir, offset: 1, channel: %{}, wrote: true}
    Durable.checkpoint(point, __MODULE__, state, & &1)

    # An earlier MC revoked "gone" after that save; the next cannot read that it did.
    File.write!(revoked, "gone\n")
    File.chmod!(revoked, 0o000)
    stop_supervised!(HalC2.Mcp)
    start_supervised!(HalC2.Mcp)
    Durable.restored(state, :conn, nil, saved(dir))
    assert HalC2.Mcp.credentials("t1") == []

    Durable.checkpoint(point, __MODULE__, state, & &1)
    assert ["gone", "kept"] = Enum.sort(for {token, _, _} <- saved(dir).mcp, do: token)

    File.chmod!(revoked, 0o644)
    stop_supervised!(HalC2.Mcp)
    start_supervised!(HalC2.Mcp)
    Durable.restored(state, :conn, nil, saved(dir))
    assert [{"kept", %{thread_id: "t1"}, _}] = HalC2.Mcp.credentials("t1")
  end

  # `HalC2.Mcp` never had the held credentials, so a revocation of the thread revokes
  # them on disk too.
  test "a thread revoked while its credentials are held back gets none of them back" do
    start_supervised!(Durable)
    dir = program_dir("t1")
    revoked = Path.join(dir, "revoked")
    on_exit(fn -> File.chmod(revoked, 0o644) end)
    start_supervised!(HalC2.Mcp)
    caller = %{thread_id: "t1", instance: "claudeAgent", capabilities: MapSet.new(), plugin: nil}
    :ets.insert(HalC2.Mcp.Credentials, {"token", caller, 0})
    state = %{thread_id: "t1", buffer: %{}}
    point = %{dir: dir, offset: 1, channel: %{}, wrote: true}
    Durable.checkpoint(point, __MODULE__, state, & &1)

    # Written to, never read.
    File.write!(revoked, "")
    File.chmod!(revoked, 0o200)
    stop_supervised!(HalC2.Mcp)
    start_supervised!(HalC2.Mcp)
    Durable.restored(state, :conn, nil, saved(dir))
    :ok = HalC2.Mcp.revoke("t1")
    Durable.checkpoint(point, __MODULE__, state, & &1)
    assert saved(dir).mcp == []

    File.chmod!(revoked, 0o644)
    assert File.read!(revoked) == "token\n"
  end

  # A read-only disk takes neither the revocation nor the dropped `mcp`, and the save
  # already there holds the token: the revocation waits in memory, out of every save,
  # until a save can write it.
  test "a revocation the disk takes no part of is kept until a save can write it" do
    start_supervised!(Durable)
    dir = program_dir("t1")
    revoked = Path.join(dir, "revoked")

    on_exit(fn ->
      File.chmod(dir, 0o755)
      File.chmod(revoked, 0o644)
    end)

    start_supervised!(HalC2.Mcp)
    caller = %{thread_id: "t1", instance: "claudeAgent", capabilities: MapSet.new(), plugin: nil}
    :ets.insert(HalC2.Mcp.Credentials, {"token", caller, 0})
    state = %{thread_id: "t1", buffer: %{}}
    point = %{dir: dir, offset: 1, channel: %{}, wrote: true}
    Durable.checkpoint(point, __MODULE__, state, & &1)
    before = saved(dir)

    File.write!(revoked, "")
    File.chmod!(revoked, 0o444)
    File.chmod!(dir, 0o555)
    # `HalC2.Mcp.revoke/1`, which logs what this answers.
    :ets.delete(HalC2.Mcp.Credentials, "token")
    assert {:error, :eacces} = Durable.revoked("t1", ["token"])
    assert File.exists?(Path.join(dir, "mcp"))
    assert saved(dir) == before

    # A restore from the older save, as the new runtime of one that crashed takes.
    Task.await(Task.async(fn -> Durable.restored(state, :conn, nil, before) end))
    assert HalC2.Mcp.credentials("t1") == []

    # The stop's save, once the server went, would keep what the save before it held.
    stop_supervised!(HalC2.Mcp)
    File.chmod!(dir, 0o755)
    File.chmod!(revoked, 0o644)
    Durable.checkpoint(point, __MODULE__, state, & &1)
    assert File.read!(revoked) == "token\n"
    assert saved(dir).mcp == []
    start_supervised!(HalC2.Mcp)

    # The next MC remembers nothing, and restores none from the older save either.
    stop_supervised!(Durable)
    start_supervised!(Durable)
    stop_supervised!(HalC2.Mcp)
    start_supervised!(HalC2.Mcp)
    Durable.restored(state, :conn, nil, before)
    assert HalC2.Mcp.credentials("t1") == []
  end

  # A program checkpointed with "token", then its dir went read-only and the token was
  # revoked: the dir took no record of it, and its save still holds the token
  # (hal-c2/hal-c2#2111).
  defp revoked_on_a_read_only_disk do
    dir = program_dir("t1")
    revoked = Path.join(dir, "revoked")

    on_exit(fn ->
      File.chmod(dir, 0o755)
      File.chmod(revoked, 0o644)
    end)

    caller = %{thread_id: "t1", instance: "claudeAgent", capabilities: MapSet.new(), plugin: nil}
    :ets.insert(HalC2.Mcp.Credentials, {"token", caller, 0})
    state = %{thread_id: "t1", buffer: %{}}
    point = %{dir: dir, offset: 1, channel: %{}, wrote: true}
    Durable.checkpoint(point, __MODULE__, state, & &1)

    File.write!(revoked, "")
    File.chmod!(revoked, 0o444)
    File.chmod!(dir, 0o555)
    :ok = HalC2.Mcp.revoke("t1")
    assert [{"token", _, _}] = saved(dir).mcp
    %{dir: dir, revoked: revoked, state: state, point: point}
  end

  # The MC stops before the disk is writable again: its stop's save is refused too, and
  # the next MC remembers nothing of it but what it wrote to its own data.
  test "a revocation the disk takes no part of is not restored by the next MC" do
    start_supervised!(Durable)
    start_supervised!(HalC2.Mcp)
    %{dir: dir, revoked: revoked, state: state, point: point} = revoked_on_a_read_only_disk()

    stop_supervised!(HalC2.Mcp)
    HalC2.Orchestration.Recovery.leaving(true)
    Durable.leaving(state, & &1)
    HalC2.Orchestration.Recovery.leaving(false)
    stop_supervised!(Durable)

    File.chmod!(dir, 0o755)
    File.chmod!(revoked, 0o644)
    start_supervised!(Durable)
    start_supervised!(HalC2.Mcp)
    Task.await(Task.async(fn -> Durable.restored(state, :conn, nil, saved(dir)) end))
    assert HalC2.Mcp.credentials("t1") == []

    # Its next save records the revocation on the program's own disk.
    Durable.checkpoint(point, __MODULE__, state, & &1)
    assert File.read!(revoked) == "token\n"
    assert saved(dir).mcp == []
  end

  # A crash mid-append can leave the ledger's last line torn: the save that takes the
  # revocation onto the program's disk still clears its line, and Durable keeps running.
  test "a torn ledger line does not stop a save clearing the ledger" do
    start_supervised!(Durable)
    start_supervised!(HalC2.Mcp)
    %{dir: dir, revoked: revoked, state: state, point: point} = revoked_on_a_read_only_disk()
    ledger = Path.join(HalC2.Paths.data_dir(), "durable-revoked")
    File.write!(ledger, "torn", [:append])
    durable = Process.whereis(Durable)

    File.chmod!(dir, 0o755)
    File.chmod!(revoked, 0o644)
    Durable.checkpoint(point, __MODULE__, state, & &1)
    assert File.read!(revoked) == "token\n"
    assert Process.whereis(Durable) == durable
    refute File.exists?(ledger)
  end

  # A crash mid-append can leave the ledger's last line torn, with no newline: the next
  # revocation's line is still a line of its own, and outlives a restart.
  test "a revocation appended after a torn ledger line outlives a restart" do
    start_supervised!(Durable)
    start_supervised!(HalC2.Mcp)
    ledger = Path.join(HalC2.Paths.data_dir(), "durable-revoked")
    File.mkdir_p!(Path.dirname(ledger))
    File.write!(ledger, "torn")
    %{dir: dir, state: state} = revoked_on_a_read_only_disk()

    stop_supervised!(Durable)
    start_supervised!(Durable)
    Task.await(Task.async(fn -> Durable.restored(state, :conn, nil, saved(dir)) end))
    assert HalC2.Mcp.credentials("t1") == []
  end

  # A program dir that cannot be looked at (its parent unreadable) is not known gone:
  # a start of Durable then keeps its ledger lines for one that can.
  test "a ledger line whose dir cannot be looked at is kept" do
    start_supervised!(Durable)
    start_supervised!(HalC2.Mcp)
    %{dir: dir, revoked: revoked, state: state} = revoked_on_a_read_only_disk()
    root = Durable.root()

    on_exit(fn ->
      File.chmod(root, 0o755)
      File.chmod(dir, 0o755)
      File.chmod(revoked, 0o644)
    end)

    stop_supervised!(Durable)
    File.chmod!(root, 0o000)
    start_supervised!(Durable)
    stop_supervised!(Durable)
    File.chmod!(root, 0o755)

    start_supervised!(Durable)
    Task.await(Task.async(fn -> Durable.restored(state, :conn, nil, saved(dir)) end))
    assert HalC2.Mcp.credentials("t1") == []
  end

  # The ledger could hold a revocation of any program: with no Durable running, or one
  # whose memory is not yet filled from it, no restore hands a credential back.
  test "no credential is restored before Durable has read the ledger" do
    start_supervised!(HalC2.Mcp)
    dir = program_dir("t1")
    caller = %{thread_id: "t1", instance: "claudeAgent", capabilities: MapSet.new(), plugin: nil}
    :ets.insert(HalC2.Mcp.Credentials, {"token", caller, 0})
    state = %{thread_id: "t1", buffer: %{}}
    Durable.checkpoint(%{dir: dir, offset: 1, channel: %{}, wrote: true}, __MODULE__, state, & &1)
    snapshot = saved(dir)
    assert [{"token", _, _}] = snapshot.mcp

    restore = fn ->
      Task.await(Task.async(fn -> Durable.restored(state, :conn, nil, snapshot) end))
    end

    stop_supervised!(HalC2.Mcp)
    start_supervised!(HalC2.Mcp)
    restore.()
    assert HalC2.Mcp.credentials("t1") == []

    # Its memory there, as `start_link/1` makes it before the ledger is read.
    table = :ets.new(HalC2.Subprocess.Durable.Memory, [:named_table, :public, :bag])
    restore.()
    assert HalC2.Mcp.credentials("t1") == []
    :ets.delete(table)

    start_supervised!(Durable)
    restore.()
    assert [{"token", _, _}] = HalC2.Mcp.credentials("t1")
  end

  # What it holds in memory goes with the process: a runtime that crashed and is
  # restored after that restores no revoked credential either.
  test "a revocation the disk takes no part of outlives a restart of what remembers it" do
    start_supervised!(Durable)
    start_supervised!(HalC2.Mcp)
    %{dir: dir, state: state} = revoked_on_a_read_only_disk()

    stop_supervised!(Durable)
    start_supervised!(Durable)
    Task.await(Task.async(fn -> Durable.restored(state, :conn, nil, saved(dir)) end))
    assert HalC2.Mcp.credentials("t1") == []
  end

  # Nor can the MC's own data take it: the program ends, and with it what could restore it.
  test "a revocation nothing can record ends its program" do
    start_supervised!(Durable)
    start_supervised!(HalC2.Mcp)
    {:ok, sub} = Subprocess.start(@echo, durable: "t1")
    dir = sub.durable.dir
    revoked = Path.join(dir, "revoked")
    ledger = Path.join(HalC2.Paths.data_dir(), "durable-revoked")

    on_exit(fn ->
      File.chmod(dir, 0o755)
      File.chmod(revoked, 0o644)
      File.chmod(ledger, 0o644)
    end)

    File.write!(revoked, "")
    File.chmod!(revoked, 0o444)
    File.chmod!(dir, 0o555)
    File.write!(ledger, "")
    File.chmod!(ledger, 0o444)

    assert {:error, :eacces} = Durable.revoked("t1", ["token"])
    assert_receive {:subprocess_eof, _}, 10_000
    refute Durable.attachable?(dir)
    File.chmod!(dir, 0o755)
    Subprocess.stop(sub)
  end

  # A revocation could be in the ledger it cannot read, so no program, revoked or not,
  # gets its credentials back until a start of Durable can read it.
  test "an unreadable ledger holds back every program's credentials" do
    start_supervised!(HalC2.Mcp)
    dir = program_dir("t1")
    ledger = Path.join(HalC2.Paths.data_dir(), "durable-revoked")
    on_exit(fn -> File.chmod(ledger, 0o644) end)

    caller = %{thread_id: "t1", instance: "claudeAgent", capabilities: MapSet.new(), plugin: nil}
    :ets.insert(HalC2.Mcp.Credentials, {"token", caller, 0})
    state = %{thread_id: "t1", buffer: %{}}
    Durable.checkpoint(%{dir: dir, offset: 1, channel: %{}, wrote: true}, __MODULE__, state, & &1)
    assert [{"token", _, _}] = saved(dir).mcp
    stop_supervised!(HalC2.Mcp)

    File.mkdir_p!(Path.dirname(ledger))
    File.write!(ledger, "")
    File.chmod!(ledger, 0o000)
    start_supervised!(Durable)
    start_supervised!(HalC2.Mcp)
    Task.await(Task.async(fn -> Durable.restored(state, :conn, nil, saved(dir)) end))
    assert HalC2.Mcp.credentials("t1") == []

    # Readable again, the next start restores what was never revoked.
    stop_supervised!(HalC2.Mcp)
    stop_supervised!(Durable)
    File.chmod!(ledger, 0o644)
    start_supervised!(Durable)
    start_supervised!(HalC2.Mcp)
    Task.await(Task.async(fn -> Durable.restored(state, :conn, nil, saved(dir)) end))
    assert [{"token", _, _}] = HalC2.Mcp.credentials("t1")
  end

  # A runtime that relaunched its program saves for the new one: what the earlier one
  # held may have been rotated away, and is not kept for it.
  test "a program's last save keeps no credential an earlier program held", %{home: home} do
    [first, second] = for name <- ["first", "second"], do: Path.join(home, name)
    Enum.each([first, second], &File.mkdir_p!/1)
    start_supervised!(HalC2.Mcp)
    caller = %{thread_id: "t1", instance: "claudeAgent", capabilities: MapSet.new(), plugin: nil}
    :ets.insert(HalC2.Mcp.Credentials, {"token", caller, 0})
    state = %{thread_id: "t1", buffer: %{}}

    Durable.checkpoint(
      %{dir: first, offset: 1, channel: %{}, wrote: true},
      __MODULE__,
      state,
      & &1
    )

    stop_supervised!(HalC2.Mcp)

    Durable.checkpoint(
      %{dir: second, offset: 1, channel: %{}, wrote: true},
      __MODULE__,
      state,
      & &1
    )

    assert %{mcp: []} = :erlang.binary_to_term(File.read!(Path.join(second, "snapshot")))
  end

  test "a line just written reaches the program across a stop with the MC" do
    {:ok, sub} = Subprocess.start(@echo, durable: "t1")
    dir = sub.durable.dir
    Subprocess.write_line(sub, "in flight")
    HalC2.Orchestration.Recovery.leaving(true)
    :detached = Subprocess.stop(sub)
    HalC2.Orchestration.Recovery.leaving(false)
    flush_messages()

    {:ok, sub} = Subprocess.adopt(dir, 0)
    assert {["got in flight"], _} = lines(sub, 1)
    Subprocess.stop(sub)
  end

  test "an adopted state forgets the old VM's clock and can save what it flushes", %{home: home} do
    dir = Path.join(home, "adopted")
    File.mkdir_p!(dir)
    snapshot = %{dir: dir, offset: 7, channel: %{}, runtime: __MODULE__, mcp: []}
    ahead = System.monotonic_time(:millisecond) + :timer.hours(72)
    state = %{thread_id: "t1", buffer: %{"a" => "One.\n\nTw"}, text_at: ahead, flush_timer: nil}
    state = Map.put(state, :heard_at, %{"a" => ahead})

    restored = Durable.restored(state, :conn, self(), snapshot)
    refute Map.has_key?(restored, :text_at)
    refute Map.has_key?(restored, :heard_at)
    assert_received :flush

    # Nothing has checkpointed in this VM, and the program is quiet.
    written = %{restored | buffer: %{"a" => "Tw"}}
    Durable.flushed(restored, written)
    assert_receive :durable_save, 1_000
    Durable.save_due(written, & &1)

    assert %{offset: 7, state: %{buffer: %{"a" => "Tw"}}} =
             :erlang.binary_to_term(File.read!(Path.join(dir, "snapshot")))
  end

  test "an adopted turn waiting on a provider's retry gets a deadline of this VM", %{home: home} do
    dir = Path.join(home, "retrying")
    File.mkdir_p!(dir)
    snapshot = %{dir: dir, offset: 0, channel: %{}, runtime: __MODULE__, mcp: []}
    window = %{native: "opencode/retry", token: make_ref(), timer: make_ref()}
    state = %{thread_id: "t1", buffer: %{}, turn: %{retry_window: window, ids: %{run: "run:1"}}}

    %{turn: turn} = Durable.restored(state, :conn, self(), snapshot)
    assert %{native: "opencode/retry", token: token, timer: timer} = turn.retry_window
    assert token != window.token
    assert is_integer(Process.cancel_timer(timer))
    assert turn.ids == %{run: "run:1"}
  end

  # Marks are read from `/proc`, as for a program a boot finds gone (`Orphans`).
  @tag skip: not File.dir?("/proc/self")
  test "what a program left in its group goes with it, under a stop and a kill" do
    for finish <- [&Subprocess.stop/1, &Durable.kill_dir(&1.durable.dir)] do
      {:ok, sub} = Subprocess.start(["sh", "-c", "sleep 60 & echo $!; exit 0"], durable: "t1")
      assert {[line], _} = lines(sub, 1)
      left = String.to_integer(line)
      assert_receive {:subprocess_eof, _}, 5_000
      refute HalC2.Subprocess.Orphans.gone?(left)

      finish.(sub)
      assert await_gone(left, 100)
      refute File.exists?(sub.durable.dir)
      flush_messages()
    end
  end

  defp flush_messages do
    receive do
      _ -> flush_messages()
    after
      0 -> :ok
    end
  end

  # The stop removes the file the program's stderr went to.
  test "a stop counts what the program wrote to stderr until its end" do
    Logger.put_module_level(Connection, :info)
    on_exit(fn -> Logger.delete_module_level(Connection) end)

    # Not a shell: some report a child that the stop's signal ends on stderr too.
    script = """
    import os, signal
    signal.signal(signal.SIGTERM, lambda *_: (os.write(2, b"0" * 100), os._exit(0)))
    os.write(2, b"up")
    os.write(1, b"{}\\n")
    while True: signal.pause()
    """

    {:ok, conn} =
      Connection.start_link(
        cmd: ["python3", "-c", script],
        handler: self(),
        durable: "t1",
        stderr_tail: true,
        stderr_label: "Agent"
      )

    assert_receive {:json_rpc, ^conn, _}, 5_000
    log = ExUnit.CaptureLog.capture_log(fn -> Connection.stop(conn) end)
    assert log =~ "Agent: wrote 102 bytes to its error output"
  end

  test "a stop ends a program, whose stdin never closes" do
    {:ok, sub} = Subprocess.start(@echo, durable: "t1")
    pid = Subprocess.os_pid(sub)
    Subprocess.stop(sub)
    refute Durable.attachable?(sub.durable.dir)
    assert HalC2.Subprocess.Orphans.gone?(pid)
  end

  # A request the program made is the next MC's to answer, once (upstream #24538).
  test "a program's snapshot names the requests that wait for an answer" do
    echo = Path.expand("../support/echo_rpc.py", __DIR__)

    conn =
      start_supervised!(
        {Connection, cmd: ["python3", "-u", echo], handler: self(), durable: "thread-asks"}
      )

    ask = Task.async(fn -> Connection.call(conn, "ask", %{}) end)
    assert_receive {:json_rpc, ^conn, {:request, "srv-1", "approve", _}}, 5_000
    saved = saved_with(conn, %{"srv-1" => "approve"})

    # One that an earlier version saved kept none.
    assert Connection.unanswered(Map.delete(saved.channel, :asked)) == %{}

    Connection.respond(conn, "srv-1", {:ok, "allow"})
    assert {:ok, %{"answer" => "allow"}} = Task.await(ask)
    assert saved_with(conn, %{})
  end

  # An ACP agent of the second protocol generation, whose turn ends at its idle report.
  test "a prompt acknowledged before the MC went is answered by the end it comes to after" do
    say = """
    import json, sys
    for line in sys.stdin:
        print(json.dumps(json.loads(line)["params"].get("say", {"method": "read"})), flush=True)
    """

    opts = [
      cmd: ["python3", "-u", "-c", say],
      handler: self(),
      durable: "thread-idle",
      generations: true
    ]

    says = fn conn, message -> Connection.notify(conn, "say", %{"say" => message}) end
    trap = Process.flag(:trap_exit, true)
    {:ok, conn} = Connection.start_link(opts)
    init = Task.async(fn -> Connection.call(conn, "initialize", %{}) end)
    assert_receive {:json_rpc, ^conn, {:notification, "read", _}}, 5_000
    says.(conn, %{"id" => 1, "result" => %{"info" => %{}, "capabilities" => %{}}})
    assert {:ok, %{"agentCapabilities" => _}} = Task.await(init)

    Connection.ask(conn, {"session/prompt", "turn"}, %{"sessionId" => "s"}, :turn)
    says.(conn, %{"id" => 2, "result" => %{}})
    says.(conn, %{"method" => "acknowledged"})
    assert_receive {:json_rpc, ^conn, {:notification, "acknowledged", _}}, 5_000

    refute_received {:json_rpc, ^conn, {:reply, :turn, _}}
    HalC2.Orchestration.Recovery.leaving(true)
    Connection.stop(conn)
    HalC2.Orchestration.Recovery.leaving(false)
    adopt = conn |> last_saved(nil) |> Map.take([:dir, :offset, :channel])

    {:ok, adopted} = Connection.start_link(opts ++ [adopt: adopt])
    idle = %{"sessionUpdate" => "state_update", "state" => "idle", "stopReason" => "max_tokens"}
    params = %{"sessionId" => "s", "update" => idle}
    says.(adopted, %{"method" => "session/update", "params" => params})

    assert_receive {:json_rpc, ^adopted,
                    {:response_after_restart, {"session/prompt", "turn"},
                     {:ok, %{"stopReason" => "max_tokens"}}}},
                   5_000

    Connection.close(adopted)
    Process.flag(:trap_exit, trap)
  after
    HalC2.Orchestration.Recovery.leaving(false)
  end

  defp last_saved(conn, saved) do
    receive do
      {:json_rpc, ^conn, {:checkpoint, saved}} -> last_saved(conn, saved)
    after
      0 -> saved
    end
  end

  # The next snapshot whose unanswered requests are `asked`.
  defp saved_with(conn, asked) do
    assert_receive {:json_rpc, ^conn, {:checkpoint, saved}}, 5_000

    if Connection.unanswered(saved.channel) == asked,
      do: saved,
      else: saved_with(conn, asked)
  end

  test "a durable program's exit carries the end of its stderr, when kept" do
    dies = ["sh", "-c", ~S(read l; echo 'config is not trusted' >&2; exit 3)]

    conn =
      start_supervised!(
        {HalC2.JsonRpc.Connection,
         cmd: dies, handler: self(), program: "Peer", stderr_tail: true, durable: "thread-tail"},
        restart: :temporary
      )

    assert {:error, %{"message" => "Peer process exited with code 3", "stderr" => said}} =
             HalC2.JsonRpc.Connection.call(conn, "start", %{})

    assert said == "config is not trusted"
  end

  # hal-c2#3367: a kept program that dies as it is written to ends its reader with the
  # helper (`{:subprocess_write_failed, _, :epipe}`), and no end of output follows. Its
  # calls fail with its exit and what it printed, as an owned program's do.
  test "a durable program that dies at a write says how it ended" do
    dies =
      [
        "sh",
        "-c",
        ~S(read l; exec 0<&-; echo '{"method":"deaf"}'; echo 'config is not trusted' >&2; sleep 0.1; exit 3)
      ]

    {:ok, conn} =
      GenServer.start(HalC2.JsonRpc.Connection,
        cmd: dies,
        handler: self(),
        program: "Peer",
        stderr_tail: true,
        durable: "thread-dies"
      )

    ref = Process.monitor(conn)
    open = Task.async(fn -> HalC2.JsonRpc.Connection.call(conn, "start", %{}) end)
    assert_receive {:json_rpc, ^conn, {:notification, "deaf", _}}, 5_000

    error = %{
      "message" => "Peer process exited with code 3",
      "exitCode" => 3,
      "stderr" => "config is not trusted",
      "ended" => true
    }

    # The program never got the call made after it stopped reading; the one it read it may
    # have acted on.
    unsent = Map.put(error, "unsent", true)
    assert HalC2.JsonRpc.Connection.call(conn, "next", %{}) == {:error, unsent}
    assert Task.await(open) == {:error, error}
    assert_receive {:DOWN, ^ref, :process, ^conn, {:shutdown, {:ended, ^error}}}, 5_000
  end

  # hal-c2#4054, hal-c2#4039: the MC writes to the helper, which takes every line, so only the
  # helper can say that the program never got one.
  describe "a call to a durable program that has ended" do
    test "is certainly unsent when the program ended before the write" do
      {conn, kill} = reader("thread-unsent")
      HalC2.Test.GoneAtSend.at_write(conn, "next", kill)
      assert {:error, %{"exitCode" => 137, "unsent" => true}} = call(conn, "next")
    end

    test "is not once the program has read it" do
      {conn, kill} = reader("thread-read")
      call = Task.async(fn -> call(conn, "next") end)
      assert_receive {:json_rpc, ^conn, {:notification, "read", _}}, 5_000
      kill.()
      assert {:error, %{"exitCode" => 137} = error} = Task.await(call)
      refute is_map_key(error, "unsent")
    end

    test "is not when something was written after it" do
      {conn, kill} = reader("thread-after")
      HalC2.Test.GoneAtSend.held_until_written(conn, "cancel")
      test = self()

      # The notification waits behind the call before the program ends, and is written too.
      HalC2.Test.GoneAtSend.at_write(conn, "next", fn ->
        send(test, :taken_up)

        receive do
          :notified -> kill.()
        end
      end)

      call = Task.async(fn -> call(conn, "next") end)
      assert_receive :taken_up, 30_000
      HalC2.JsonRpc.Connection.notify(conn, "cancel", %{})
      send(conn, :notified)

      assert {:error, %{"exitCode" => 137} = error} = Task.await(call, 10_000)
      refute is_map_key(error, "unsent")
    end

    # The `deaf` an earlier release's helper leaves does not say how its `cat` ended.
    test "is not on the word of an earlier release's helper" do
      {conn, kill} = reader("thread-earlier")
      dir = :sys.get_state(conn).sub.durable.dir

      HalC2.Test.GoneAtSend.at_write(conn, "next", fn ->
        kill.()
        File.write!(Path.join(dir, "deaf"), "")
        File.chmod!(Path.join(dir, "deaf"), 0o400)
      end)

      assert {:error, %{"exitCode" => 137} = error} = call(conn, "next")
      refute is_map_key(error, "unsent")
    end
  end

  # A program that says when it has read a line, and never answers one.
  defp reader(thread_id) do
    says = ~S(while read l; do echo '{"method":"read","params":'$$'}'; done)

    {:ok, conn} =
      GenServer.start(HalC2.JsonRpc.Connection,
        cmd: ["sh", "-c", says],
        handler: self(),
        program: "Peer",
        durable: thread_id
      )

    HalC2.JsonRpc.Connection.notify(conn, "hello", %{})
    assert_receive {:json_rpc, ^conn, {:notification, "read", os_pid}}, 5_000
    {conn, HalC2.Test.GoneAtSend.finish(os_pid)}
  end

  defp call(conn, method), do: HalC2.JsonRpc.Connection.call(conn, method, %{})

  # One that closed its stdin and runs on has not ended: its calls fail with the write.
  test "a durable program that stopped taking input and runs on fails with the write" do
    deaf = ["sh", "-c", ~S(read l; exec 0<&-; echo '{"method":"deaf"}'; exec sleep 30)]

    {:ok, conn} =
      GenServer.start(HalC2.JsonRpc.Connection,
        cmd: deaf,
        handler: self(),
        program: "Peer",
        stderr_tail: true,
        durable: "thread-deaf"
      )

    ref = Process.monitor(conn)
    open = Task.async(fn -> HalC2.JsonRpc.Connection.call(conn, "start", %{}) end)
    assert_receive {:json_rpc, ^conn, {:notification, "deaf", _}}, 5_000

    error = %{"message" => "Peer stopped taking input (write failed: epipe)", "ended" => true}
    assert HalC2.JsonRpc.Connection.call(conn, "next", %{}) == {:error, error}
    assert Task.await(open) == {:error, error}
    assert_receive {:DOWN, ^ref, :process, ^conn, {:shutdown, {:write_failed, ^error}}}, 5_000
  end

  test "a spawned program does not inherit the MC's own environment values" do
    System.put_env("HAL_C2_TEST_SECRET", "mc-secret")
    System.put_env("RELEASE_TEST_SECRET", "release-secret")
    on_exit(fn -> System.delete_env("HAL_C2_TEST_SECRET") end)
    on_exit(fn -> System.delete_env("RELEASE_TEST_SECRET") end)

    program = [
      "sh",
      "-c",
      ~s(printf '%s|%s|%s|%s\n' "$HAL_C2_TEST_SECRET" "$RELEASE_TEST_SECRET" "$HAL_C2_GIVEN" "$KEEP_ME"; exit 0)
    ]

    {:ok, sub} =
      Subprocess.start(program,
        durable: "t1",
        env: [{"HAL_C2_GIVEN", "given"}, {"KEEP_ME", "kept"}]
      )

    assert {["||given|kept"], _offset} = lines(sub, 1)
    Subprocess.stop(sub)
  end
end
