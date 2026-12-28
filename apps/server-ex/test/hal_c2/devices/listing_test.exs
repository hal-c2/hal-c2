defmodule HalC2.Devices.ListingTest do
  use ExUnit.Case, async: true

  alias HalC2.Devices.Listing

  @both ["ios", "android"]
  @iphone %{"id" => "SIM-1", "name" => "iPhone 17", "platform" => "ios"}
  # One whose model adb could not read goes by its serial.
  @phone %{"id" => "R5CT", "name" => "R5CT", "platform" => "android", "booted" => true}
  @running %{"id" => "emulator-5554", "name" => "Pixel_9", "platform" => "android"}
  @stopped %{"id" => "Pixel_9", "name" => "Pixel_9", "platform" => "android"}

  test "a whole listing misses nothing, and names a running virtual device once" do
    hub = %{"simulators" => [@iphone], "emulators" => [@running]}

    assert Listing.read(hub, ["Pixel_9", "Tablet"], @both) ==
             {[@iphone, @running, %{@stopped | "id" => "Tablet", "name" => "Tablet"}], nil}
  end

  test "each part that fails names its platform, and why" do
    ios = %{"errors" => [%{"message" => "[apple-utils] No simctl", "error" => ""}]}
    assert {[], %{platforms: ["ios"], detail: "[apple-utils] No simctl"}} = read(ios, [])

    android = %{"errors" => [%{"message" => "[android-utils] No adb"}]}
    assert {[], %{platforms: ["android"]}} = read(android, [])

    unknown = %{"errors" => [%{"message" => "Something else"}]}
    assert {[], %{platforms: @both}} = read(unknown, [])

    assert {[@stopped], %{platforms: @both, detail: "No answer."}} =
             read({:failed, "No answer."}, ["Pixel_9"])

    assert {[], %{platforms: ["android"], detail: "No emulator."}} =
             read(%{}, {:failed, "No emulator."})
  end

  test "the known devices of the part that failed stay, and only those" do
    known = [@iphone, @phone, %{@stopped | "id" => "Tablet", "name" => "Tablet"}]

    {listed, missing} = read(%{"errors" => [%{"message" => "[apple-utils] No simctl"}]}, [])
    assert Listing.keep_known(listed, known, missing) == [@iphone]

    {listed, missing} = read({:failed, "No answer."}, [])
    assert Listing.keep_known(listed, known, missing) == [@iphone, @phone]

    {listed, missing} = read(%{"simulators" => [@iphone]}, [])
    assert Listing.keep_known(listed, known, missing) == [@iphone]
  end

  test "a virtual device is kept once, whether it was last seen running or stopped" do
    {listed, missing} = read({:failed, "No answer."}, ["Pixel_9"])
    assert Listing.keep_known(listed, [@running], missing) == [@running]

    {listed, missing} = read(%{"emulators" => [@running]}, {:failed, "No emulator."})
    assert Listing.keep_known(listed, [@stopped], missing) == [@running]
  end

  test "a warning is one line with its cause, without the stack or a secret" do
    error = %{
      "message" => "[apple-utils] Failed to run `xcrun simctl list devices --json`:",
      "error" => """
      Error: Command failed: xcrun simctl list devices --json
      https://me:hunter2secret@example An error was encountered (code=60):
      Unable to connect to CoreSimulatorService
          at run (file:///opt/hub/index.mjs:1:2)
          at async list (file:///opt/hub/index.mjs:3:4)
      """
    }

    warning = Listing.warning(error)
    assert warning =~ "Unable to connect to CoreSimulatorService"
    assert String.starts_with?(warning, "[apple-utils] Failed to run")
    refute warning =~ ~r/\n|index\.mjs|hunter2secret/

    assert String.length(Listing.warning(%{"message" => String.duplicate("x", 9_000)})) == 2_000
    assert Listing.warning(%{"message" => %{}}) =~ "without saying which"
  end

  defp read(hub, avds), do: Listing.read(hub, avds, @both)
end
