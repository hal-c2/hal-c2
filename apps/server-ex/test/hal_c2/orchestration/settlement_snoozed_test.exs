defmodule HalC2.Orchestration.SettlementSnoozedTest do
  # A snoozed thread wakes early only when it needs the user (upstream #22202,
  # features/threads/snooze.feature): an approval it waits on, a question asked after
  # the snooze (upstream #20058), or a run that began and failed after the snooze; never
  # a run that finished.
  use ExUnit.Case, async: true

  alias HalC2.Mcp.Tools
  alias HalC2.Orchestration.Settlement
  alias HalC2.Projection.JS

  @now 1_800_000_000_000
  @hour 3_600_000

  defp snoozed(fields \\ %{}) do
    Map.merge(
      %{
        "id" => "thread-1",
        "status" => "idle",
        "snoozedAt" => JS.iso(@now - @hour),
        "snoozedUntil" => JS.iso(@now + @hour)
      },
      fields
    )
  end

  defp request(kind),
    do: %{"id" => "request-1", "kind" => kind, "createdAt" => JS.iso(@now - 1_000)}

  defp run(status, began),
    do: %{
      "status" => status,
      "latestRunStartedAt" => JS.iso(began),
      "latestRunCompletedAt" => JS.iso(@now - 1_000)
    }

  test "a snoozed thread nothing needs the user for stays parked" do
    assert Settlement.snoozed?(snoozed(), @now)
    assert Settlement.blocker(snoozed(), @now) == "snoozed"
  end

  for kind <- ~w(command_execution_approval file_change_approval user_input) do
    test "the agent waiting on the user (#{kind}) wakes it" do
      row = snoozed(%{"pendingRuntimeRequest" => request(unquote(kind))})
      refute Settlement.snoozed?(row, @now)
      assert Settlement.blocker(row, @now) == "waiting on the user"
    end
  end

  test "a question the user snoozed over leaves it parked; a newer one wakes it" do
    asked = fn at -> %{request("user_input") | "createdAt" => JS.iso(at)} end

    assert Settlement.snoozed?(
             snoozed(%{"pendingRuntimeRequest" => asked.(@now - 2 * @hour)}),
             @now
           )

    refute Settlement.snoozed?(snoozed(%{"pendingRuntimeRequest" => asked.(@now - 1_000)}), @now)
    # An approval asked before the snooze still wakes it: the MC refuses that snooze.
    approval = %{request("command_execution_approval") | "createdAt" => JS.iso(@now - 2 * @hour)}
    refute Settlement.snoozed?(snoozed(%{"pendingRuntimeRequest" => approval}), @now)
  end

  test "a provider's token refresh, which no user answers, leaves it parked" do
    assert Settlement.snoozed?(
             snoozed(%{"pendingRuntimeRequest" => request("auth_refresh")}),
             @now
           )
  end

  test "a run that began and failed after the snooze wakes it" do
    refute Settlement.snoozed?(snoozed(run("failed", @now - 60_000)), @now)
  end

  test "a run that finished, or one from before the snooze failing, leaves it parked" do
    assert Settlement.snoozed?(snoozed(run("completed", @now - 60_000)), @now)
    assert Settlement.snoozed?(snoozed(run("failed", @now - 2 * @hour)), @now)
  end

  test "a snooze whose wake time passed parks nothing" do
    refute Settlement.snoozed?(snoozed(%{"snoozedUntil" => JS.iso(@now - 1)}), @now)
    refute Settlement.snoozed?(%{"snoozedUntil" => nil}, @now)
  end

  test "the MCP thread list reads a woken thread as not snoozed" do
    row = snoozed(%{"pendingRuntimeRequest" => request("user_input")})
    assert %{"snoozed" => false, "snoozedUntil" => until} = Tools.list_item(row)
    assert until == row["snoozedUntil"]
  end
end
