defmodule HalC2.Codex.ResetTextTest do
  # Ported from upstream #32188's codexUsageLimits tests.
  use ExUnit.Case, async: true

  alias HalC2.Codex.ResetText

  # 09:00 in Dhaka.
  @failed_at ~U[2026-11-07 03:00:00Z]

  test "reads Codex's same-day and dated reset text in Codex's zone" do
    assert ResetText.reset_at(
             "You’ve hit your usage limit. Try again at 3:37 PM.",
             @failed_at,
             "Asia/Dhaka"
           ) == "2026-11-07T09:38:00Z"

    assert ResetText.reset_at(
             "Upgrade, or try again at Dec 1st, 2026 12:05 AM.",
             @failed_at,
             "Asia/Dhaka"
           ) == "2026-11-30T18:06:00Z"

    assert ResetText.reset_at("Try again at 12:30 PM.", @failed_at, "Asia/Dhaka") ==
             "2026-11-07T06:31:00Z"
  end

  test "dates today's form by when Codex failed, across local midnight" do
    assert ResetText.reset_at("Try again at 11:59 PM.", ~U[2026-11-07 17:59:59Z], "Asia/Dhaka") ==
             "2026-11-07T18:00:00Z"
  end

  test "takes the later instant of a repeated hour" do
    # 1:30 AM happens twice in New York on Nov 1st, 2026: 05:30Z (EDT) and 06:30Z (EST).
    for at <- [~U[2026-11-01 05:15:00Z], ~U[2026-11-01 06:15:00Z]] do
      assert ResetText.reset_at("Try again at 1:30 AM.", at, "America/New_York") ==
               "2026-11-01T06:31:00Z"
    end
  end

  test "leaves the reset unknown without reset text or once it has passed" do
    assert ResetText.reset_at(
             "You’ve hit your usage limit. Try again later.",
             @failed_at,
             "Asia/Dhaka"
           ) == nil

    assert ResetText.reset_at(
             "exceeded retry limit, last status: 429 Too Many Requests",
             @failed_at,
             "Asia/Dhaka"
           ) == nil

    assert ResetText.reset_at("Try again at 8:15 AM.", @failed_at, "Asia/Dhaka") == nil
  end

  test "uses Codex's TZ, else this machine's zone" do
    assert ResetText.zone(%{"TZ" => ":Asia/Dhaka"}) == "Asia/Dhaka"
    assert ResetText.zone(%{"TZ" => "not/a-zone"}) == ResetText.zone(%{})
  end
end
