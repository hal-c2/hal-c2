defmodule HalC2.CodexMessageResetTest do
  # The reset Codex writes into a usage-limit failure when a proxy strips the snapshot's
  # (upstream #32188), read in Codex's own zone.
  use ExUnit.Case, async: true

  alias HalC2.ProviderUsageLimits.Codex

  # 09:00 in Dhaka (UTC+6, no daylight saving).
  @failed_at ~U[2026-11-07 03:00:00Z]

  defp reset(message, at \\ @failed_at, zone \\ "Asia/Dhaka"),
    do: Codex.message_reset(message, at, zone)

  test "reads today's and dated text in Codex's zone, the minute after it" do
    assert reset("You’ve hit your usage limit. Try again at 3:37 PM.") ==
             "2026-11-07T09:38:00.000Z"

    assert reset("Upgrade, or try again at Dec 1st, 2026 12:05 AM.") ==
             "2026-11-30T18:06:00.000Z"

    assert reset("Try again at 12:30 PM.") == "2026-11-07T06:31:00.000Z"
  end

  test "dates today's form by when Codex failed, across local midnight" do
    assert reset("Try again at 11:59 PM.", ~U[2026-11-07 17:59:59Z]) ==
             "2026-11-07T18:00:00.000Z"
  end

  test "takes the later instant of a repeated hour" do
    # 1:30 AM happens twice in New York on Nov 1st, 2026: 05:30Z (EDT) and 06:30Z (EST).
    for at <- [~U[2026-11-01 05:15:00Z], ~U[2026-11-01 06:15:00Z]] do
      assert reset("Try again at 1:30 AM.", at, "America/New_York") ==
               "2026-11-01T06:31:00.000Z"
    end
  end

  test "leaves the reset unknown without a time, or once it has passed" do
    assert reset("You’ve hit your usage limit. Try again later.") == nil
    assert reset("exceeded retry limit, last status: 429 Too Many Requests") == nil
    assert reset("Try again at 8:15 AM.") == nil
    assert reset("try again at Foo 1st, 2026 3:37 PM.") == nil
    assert reset(nil) == nil
  end

  test "Codex's zone is its TZ, else the MC's own" do
    assert Codex.zone([{"TZ", ":Asia/Dhaka"}]) == "Asia/Dhaka"
    assert Codex.zone(%{"TZ" => "Europe/Berlin"}) == "Europe/Berlin"
    assert Codex.zone([{"TZ", "not/a-zone"}]) == :local
    assert Codex.zone([]) == :local
  end

  test "the MC's own zone reads a dated time in the future" do
    assert is_binary(reset("try again at Nov 11th, 2033 3:37 PM.", @failed_at, :local))
  end
end
