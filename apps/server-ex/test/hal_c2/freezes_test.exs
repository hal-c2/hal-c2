defmodule HalC2.FreezesTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HalC2.Freezes
  alias HalC2.Test.FakeClock

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "proc"))
    previous = Application.fetch_env(:hal_c2, :host_root)
    Application.put_env(:hal_c2, :host_root, dir)

    on_exit(fn ->
      case previous do
        {:ok, root} -> Application.put_env(:hal_c2, :host_root, root)
        :error -> Application.delete_env(:hal_c2, :host_root)
      end
    end)

    clock = FakeClock.new()
    start_supervised!({Freezes, FakeClock.options(clock)})
    %{clock: clock}
  end

  defp froze(clock, ms) do
    FakeClock.freeze(clock, ms)
    with_log(&Freezes.latest/0)
  end

  @tag skip: :os.type() == {:unix, :darwin}
  test "a freeze is reported with the machine's load, and logged", %{clock: clock, tmp_dir: dir} do
    File.write!(Path.join(dir, "proc/loadavg"), "219.04 80.10 30.00 9/2000 12345\n")
    FakeClock.pass(clock, 5)
    {freeze, log} = froze(clock, 12_300)

    assert %{"durationMs" => 12_300, "loadAverage" => 219.0, "cpuCount" => cpus} = freeze
    assert freeze["detectedAt"] == "2027-01-15T08:00:18.300Z"
    assert log =~ "HAL-C2 froze for 12 s (load 219.0 on #{cpus} cores)"
  end

  @tag skip: :os.type() == {:unix, :darwin}
  test "the load is left out where it cannot be read", %{clock: clock} do
    assert {%{"durationMs" => 5_000} = freeze, _} = froze(clock, 5_000)
    refute is_map_key(freeze, "loadAverage")
  end

  test "a computer that slept did not freeze", %{clock: clock} do
    FakeClock.sleep(clock, 3_600_000)
    assert Freezes.latest() == nil
  end

  test "a freeze before the computer slept is as old as the wall says", %{clock: clock} do
    assert {%{}, _} = froze(clock, 8_000)
    FakeClock.sleep(clock, 3_600_000)
    assert Freezes.latest() == nil
  end

  test "an upgrade that held the MC still is not a freeze", %{clock: clock} do
    :ok = :sys.suspend(Freezes)
    FakeClock.freeze(clock, 20_000)
    :ok = :sys.change_code(Freezes, Freezes, nil, [])
    :ok = :sys.resume(Freezes)
    assert Freezes.latest() == nil
  end

  test "a config does without it while the service is gone" do
    :ok = stop_supervised(Freezes)
    assert Freezes.latest() == nil
  end

  test "an upgrade replaces clock and scheduler funs of the old code with the defaults" do
    old = %{clock: fn -> {1, 2} end, schedule: fn _, _ -> :ok end, seen: 0, last: nil}
    assert {:ok, %{clock: nil, schedule: nil, seen: seen}} = Freezes.code_change(nil, old, [])
    assert is_integer(seen)
  end
end
