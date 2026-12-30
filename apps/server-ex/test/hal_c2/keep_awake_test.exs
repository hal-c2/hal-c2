defmodule HalC2.KeepAwakeTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HalC2.{KeepAwake, Settings, Shell}
  alias HalC2.Test.{FakeKeepAwake, Mc}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    previous = Application.fetch_env!(:hal_c2, :keep_awake)
    on_exit(fn -> Application.put_env(:hal_c2, :keep_awake, previous) end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(Settings)
    start_supervised!(Shell)

    fake = FakeKeepAwake.new(Path.join(dir, "fake"))
    Application.put_env(:hal_c2, :keep_awake, fake.commands)
    %{fake: fake}
  end

  defp start, do: start_supervised!({KeepAwake, schedule: FakeKeepAwake.schedule()})

  defp row(id, fields) do
    Shell.put_row(id, {"thread", Map.merge(%{"id" => id, "activeRunId" => nil}, fields)})
  end

  defp put_setting(on) do
    {settings, version} = Settings.get()
    {:ok, _} = Settings.put(Map.put(settings, "keepAwakeWhileAgentsWork", on), version)
  end

  # The retry's timers of a try that `sleep` was refused in: the first is set when it
  # goes on to `idle`.
  defp fell_back do
    assert_receive {:timer, {:retry, _} = again, 600_000}, 10_000
    again
  end

  test "the system's command holds off sleep and leaves the screen alone" do
    # `idle` would tell the desktop that somebody is there, and it would never lock.
    assert [linux, _when_refused] = KeepAwake.host_commands({:unix, :linux})
    assert hd(linux) == "systemd-inhibit"
    assert Enum.filter(linux, &(&1 =~ "--what")) == ["--what=sleep"]
    assert "--mode=block" in linux
    # caffeinate's -d, -s and -u would hold the display or the whole system awake.
    assert [["caffeinate", "-i", "sh" | _]] = KeepAwake.host_commands({:unix, :darwin})
    assert KeepAwake.host_commands({:win32, :nt}) == []
    assert KeepAwake.host_commands({:unix, :freebsd}) == []
  end

  test "tests run nothing unless they set a command", %{fake: fake} do
    assert Config.Reader.read!("config/test.exs", env: :test)[:hal_c2][:keep_awake] == false
    Application.put_env(:hal_c2, :keep_awake, false)
    start()
    row("t1", %{"activeRunId" => "r1"})
    refute KeepAwake.holding?()
    assert FakeKeepAwake.running() == nil
    refute FakeKeepAwake.event?(fake)
  end

  test "a thread at work when the service starts is counted", %{fake: fake} do
    row("t1", %{"activeRunId" => "r1"})
    :ok = Shell.sync()
    start()
    assert KeepAwake.holding?()
    assert FakeKeepAwake.await(fake, :start) == FakeKeepAwake.running()
  end

  test "one hold serves every thread until a minute after the last", %{fake: fake} do
    pid = start()
    row("t1", %{"activeRunId" => "r1"})
    row("t2", %{"activeRunId" => "r2"})
    assert KeepAwake.holding?()
    program = FakeKeepAwake.await(fake, :start)

    row("t1", %{})
    assert KeepAwake.holding?()
    refute_received {:timer, _, _}

    # An agent that asked something is the user's to move on.
    row("t2", %{"activeRunId" => "r2", "pendingRuntimeRequest" => %{"kind" => "approval"}})
    assert KeepAwake.holding?()
    assert_received {:timer, first, 60_000}

    # Answered in time: the same program goes on, and the first minute counts no more.
    row("t2", %{"activeRunId" => "r2"})
    assert KeepAwake.holding?()
    send(pid, first)
    assert KeepAwake.holding?()
    assert FakeKeepAwake.running() == program

    row("t2", %{})
    assert KeepAwake.holding?()
    assert_received {:timer, second, 60_000}
    send(pid, second)
    refute KeepAwake.holding?()
    assert FakeKeepAwake.await(fake, :end) == program
  end

  test "the setting lets go and takes hold at once", %{fake: fake} do
    start()
    row("t1", %{"activeRunId" => "r1"})
    assert KeepAwake.holding?()
    first = FakeKeepAwake.await(fake, :start)

    put_setting(false)
    refute KeepAwake.holding?()
    assert FakeKeepAwake.await(fake, :end) == first

    put_setting(true)
    assert KeepAwake.holding?()
    assert FakeKeepAwake.await(fake, :start) != first
  end

  test "a refused hold is logged once and tried again after a longer wait each time",
       %{fake: fake} do
    FakeKeepAwake.refuse(fake, ~w(sleep idle))
    pid = start()

    log =
      capture_log(fn ->
        row("t1", %{"activeRunId" => "r1"})

        for wait <- [5_000, 10_000, 20_000] do
          fell_back()
          assert_receive {:timer, {:retry, _} = retry, ^wait}, 10_000
          refute KeepAwake.holding?()
          send(pid, retry)
        end

        assert_receive {:timer, {:retry, _}, 40_000}, 10_000
      end)

    assert [_, _] = String.split(log, "could not keep the computer awake while agents work")
    assert log =~ "Access denied"
    refute FakeKeepAwake.event?(fake)
  end

  test "refused sleep, the same try holds idle, and says nothing", %{fake: fake} do
    FakeKeepAwake.refuse(fake, ~w(sleep))
    pid = start()

    log =
      capture_log(fn ->
        row("t1", %{"activeRunId" => "r1"})
        fell_back()
        assert KeepAwake.holding?()
      end)

    refute log =~ "could not keep the computer awake"
    first = FakeKeepAwake.await(fake, :start)
    assert FakeKeepAwake.running() == first
    assert FakeKeepAwake.kind(fake, first) == "idle"
    assert "--mode=block" in FakeKeepAwake.asked(fake, first)

    # Let go like any other, and the next hold tries sleep first again.
    row("t1", %{})
    assert KeepAwake.holding?()
    assert_received {:timer, {:grace, _} = minute, 60_000}
    send(pid, minute)
    refute KeepAwake.holding?()
    assert FakeKeepAwake.await(fake, :end) == first

    FakeKeepAwake.refuse(fake, [])
    row("t1", %{"activeRunId" => "r2"})
    assert KeepAwake.holding?()
    second = FakeKeepAwake.await(fake, :start)
    assert FakeKeepAwake.kind(fake, second) == "sleep"
    refute_received {:timer, _, _}
  end

  test "a hold on idle gives way to one on sleep once that is allowed", %{fake: fake} do
    FakeKeepAwake.refuse(fake, ~w(sleep))
    pid = start()
    row("t1", %{"activeRunId" => "r1"})
    again = fell_back()
    first = FakeKeepAwake.await(fake, :start)

    # The user logged in at the computer while the agent worked.
    FakeKeepAwake.refuse(fake, [])
    send(pid, again)
    assert KeepAwake.holding?()
    assert FakeKeepAwake.await(fake, :end) == first
    second = FakeKeepAwake.await(fake, :start)
    assert FakeKeepAwake.running() == second
    assert FakeKeepAwake.kind(fake, second) == "sleep"
  end

  for {where, session} <- [
        {"at the screen", "Class=user\nState=online\nType=wayland\nSeat=seat0\n"},
        {"at the screen from a console", "Class=user\nState=active\nType=tty\nSeat=seat0\n"},
        {"to a remote desktop", "Class=user\nState=active\nType=x11\nSeat=\n"}
      ] do
    test "idle is never held while somebody is logged in #{where}", %{fake: fake} do
      FakeKeepAwake.refuse(fake, ~w(sleep))
      FakeKeepAwake.log_in(fake, "desktop", unquote(session))
      pid = start()

      log =
        capture_log(fn ->
          row("t1", %{"activeRunId" => "r1"})
          assert_receive {:timer, {:retry, _} = retry, 5_000}, 10_000
          refute KeepAwake.holding?()

          # Logged out, though something of theirs still runs.
          closing = String.replace(unquote(session), ~r/State=\w+/, "State=closing")
          FakeKeepAwake.log_in(fake, "desktop", closing)
          fell_back()
          send(pid, retry)
          fell_back()
          assert KeepAwake.holding?()
        end)

      assert log =~ "Somebody is logged in at a screen"
      program = FakeKeepAwake.await(fake, :start)
      assert FakeKeepAwake.kind(fake, program) == "idle"
    end
  end

  test "a hold on idle ends with an MC that is killed", %{fake: fake, tmp_dir: dir} do
    FakeKeepAwake.refuse(fake, ~w(sleep))
    mc = Mc.start_peer(%{home: dir}, stoppable: true, env: [keep_awake: fake.commands])
    row = {"thread", %{"id" => "t1", "activeRunId" => "r1"}}
    :erpc.call(mc, Shell, :put_row, ["t1", row])
    program = FakeKeepAwake.await(fake, :start)
    assert FakeKeepAwake.kind(fake, program) == "idle"

    {_, 0} = System.cmd("kill", ["-KILL", :erpc.call(mc, System, :pid, [])])
    assert FakeKeepAwake.await(fake, :end) == program
  end

  # Found by the property: the killed program's `cat` kept its output open, so the MC
  # went on believing it held sleep off.
  test "a program killed on its own is started again", %{fake: fake} do
    pid = start()
    row("t1", %{"activeRunId" => "r1"})
    assert KeepAwake.holding?()
    first = FakeKeepAwake.await(fake, :start)

    capture_log(fn ->
      {_, 0} = System.cmd("kill", ["-KILL", to_string(first)])
      assert_receive {:timer, {:retry, _} = retry, 5_000}, 10_000
      refute KeepAwake.holding?()
      send(pid, retry)
      assert KeepAwake.holding?()
    end)

    assert FakeKeepAwake.await(fake, :start) != first
  end

  test "a program that is not installed is a refusal" do
    Application.put_env(:hal_c2, :keep_awake, [["hal-c2-no-such-program"]])
    start()

    log =
      capture_log(fn ->
        row("t1", %{"activeRunId" => "r1"})
        refute KeepAwake.holding?()
      end)

    assert log =~ "hal-c2-no-such-program is not installed"
    assert_received {:timer, {:retry, _}, 5_000}
  end

  # A hot load purges the old beam a stored anonymous fun points into, and the next
  # timer crashed this server with BadFunctionError (seen on a live `mc:reload`).
  test "an upgrade replaces a scheduler fun of the old code with the default" do
    assert {:ok, %{schedule: nil}} =
             KeepAwake.code_change(nil, %{schedule: fn _, _ -> :ok end}, [])

    external = &Kernel.send/2
    assert {:ok, %{schedule: ^external}} = KeepAwake.code_change(nil, %{schedule: external}, [])
    assert {:ok, %{schedule: nil}} = KeepAwake.code_change(nil, %{}, [])
  end
end
