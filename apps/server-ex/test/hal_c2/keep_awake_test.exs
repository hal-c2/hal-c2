defmodule HalC2.KeepAwakeTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HalC2.{KeepAwake, Settings, Shell}
  alias HalC2.Test.FakeKeepAwake

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    previous = Application.fetch_env!(:hal_c2, :keep_awake)
    on_exit(fn -> Application.put_env(:hal_c2, :keep_awake, previous) end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(Settings)
    start_supervised!(Shell)

    fake = FakeKeepAwake.new(Path.join(dir, "fake"))
    Application.put_env(:hal_c2, :keep_awake, fake.command)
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

  test "the system's command holds off idle sleep and nothing else" do
    linux = KeepAwake.host_command({:unix, :linux})
    assert hd(linux) == "systemd-inhibit"
    assert Enum.filter(linux, &(&1 =~ "--what")) == ["--what=idle"]
    assert "--mode=block" in linux
    # caffeinate's -d, -s and -u would hold the display or the whole system awake.
    assert ["caffeinate", "-i", "sh" | _] = KeepAwake.host_command({:unix, :darwin})
    assert KeepAwake.host_command({:win32, :nt}) == nil
    assert KeepAwake.host_command({:unix, :freebsd}) == nil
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
    FakeKeepAwake.refuse(fake, true)
    pid = start()

    log =
      capture_log(fn ->
        row("t1", %{"activeRunId" => "r1"})

        for wait <- [5_000, 10_000, 20_000] do
          assert_receive {:timer, {:retry, _} = retry, ^wait}, 10_000
          refute KeepAwake.holding?()
          send(pid, retry)
        end

        assert_receive {:timer, {:retry, _}, 40_000}, 10_000
      end)

    assert [_, _] = String.split(log, "could not keep the computer awake while agents work")
    assert log =~ "Access denied"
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
    Application.put_env(:hal_c2, :keep_awake, ["hal-c2-no-such-program"])
    start()

    log =
      capture_log(fn ->
        row("t1", %{"activeRunId" => "r1"})
        refute KeepAwake.holding?()
      end)

    assert log =~ "hal-c2-no-such-program is not installed"
    assert_received {:timer, {:retry, _}, 5_000}
  end
end
