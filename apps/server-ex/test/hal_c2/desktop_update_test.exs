defmodule HalC2.DesktopUpdateTest do
  use ExUnit.Case, async: false

  alias HalC2.DesktopUpdate

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    HalC2.Test.Env.put_app(:home, dir)
    HalC2.Test.Env.put_system("HAL_C2_DESKTOP_HOST", "1")
    # What the app said is read from outside its process, so it outlives the test.
    on_exit(fn -> :persistent_term.erase({DesktopUpdate, :installs}) end)
    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(DesktopUpdate)
    HalC2.Shell.subscribe(self())
    :ok = HalC2.Settings.watch(self())
  end

  defp report(state), do: DesktopUpdate.report(%{"state" => state})

  # Both were told only as they connected, before the app had said anything.
  test "connected clients hear whether the desktop app can install updates" do
    refute DesktopUpdate.installs?()

    for enabled <- [true, false, true] do
      report(%{"enabled" => enabled})

      assert_receive {:hal_c2_shell, {:environment, mc, %{"capabilities" => capabilities}}}
      assert mc == node()
      assert Map.get(capabilities, "desktopAppUpdate", false) == enabled
      assert_receive {:hal_c2_discovered, ^mc}
      assert [{^mc, %{"capabilities" => ^capabilities}}] = HalC2.Shell.environments()
    end

    # A download's progress is one report after another, and changes neither.
    report(%{"enabled" => true, "status" => "downloading"})
    DesktopUpdate.latest()
    HalC2.Shell.version()
    HalC2.Settings.settings()
    refute_received {:hal_c2_shell, {:environment, _, _}}
    refute_received {:hal_c2_discovered, _}
  end
end
