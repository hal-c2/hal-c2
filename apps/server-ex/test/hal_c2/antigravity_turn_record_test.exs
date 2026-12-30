defmodule HalC2.Acp.Antigravity.TurnRecordTest do
  use ExUnit.Case, async: true

  alias HalC2.Acp.Antigravity.TurnRecord

  @now 1_760_000_000_000
  @quota "You have reached your Antigravity quota for this period."

  # An error step as Antigravity keeps one: protobuf around the error and its stack.
  defp read(error, now \\ @now) do
    TurnRecord.read(
      <<0x0A, 0x24>> <>
        "Agent execution terminated due to error.\u0012" <>
        "agent executor error: #{error}: #{error}\n(1) attached stack trace\n  -- stack trace:" <>
        <<0xFF, 0x01>>,
      now
    )
  end

  defp reset_in(error) do
    %{"class" => "usage_limit", "resetAt" => at} = read(error)
    at && ms(at) - @now
  end

  defp ms(at), do: at |> DateTime.from_iso8601() |> elem(1) |> DateTime.to_unix(:millisecond)

  defp limited(details),
    do: "Error 429, Message: Too many., Status: RESOURCE_EXHAUSTED, Details: [#{details}]"

  test "a spent quota is a usage limit until the time Google gives" do
    error =
      limited(
        "map[retryDelay:42s] map[metadata:map[quotaResetDelay:3600s " <>
          "quotaResetTimeStamp:2026-12-26T10:00:00Z] reason:QUOTA_EXHAUSTED]"
      )

    assert %{
             "class" => "usage_limit",
             "message" => @quota,
             "code" => "RESOURCE_EXHAUSTED",
             "resetAt" => "2026-12-26T10:00:00Z"
           } = read(error)

    # Without a time that reads as one, the quota's own delay, not the retry's.
    assert reset_in(String.replace(error, "2026-12-26T10:00:00Z", "soon")) == 3_600_000

    json = ~s({"reason": "QUOTA_EXHAUSTED", "metadata": {"quotaResetDelay": "1h0m0.5s"}})
    assert reset_in(json) == 3_600_500
  end

  test "a rate limit keeps Google's message and its retry delay" do
    assert %{"class" => "usage_limit", "message" => "Too many."} =
             read(limited("map[reason:RATE_LIMIT_EXCEEDED] map[retryDelay:42s]"))

    assert reset_in(limited("map[retryDelay:42s]")) == 42_000
    assert reset_in(limited("map[retryDelay:250ms]")) == 250
    assert reset_in(limited("")) == nil
  end

  test "the form without the error's fields is read too" do
    said = "Individual quota reached. Please upgrade your subscription. Resets in 4h42m7s."

    for prefix <- ["request failed", "RESOURCE_EXHAUSTED"] do
      assert %{"class" => "usage_limit", "message" => message} =
               read("#{prefix} (code 429): #{said}")

      assert message =~ "Individual quota reached."
      assert reset_in("#{prefix} (code 429): #{said}") == (4 * 3600 + 42 * 60 + 7) * 1000
    end

    assert %{"class" => "provider_error", "retryable" => true, "message" => message} =
             read("request failed (code 503): The service is currently unavailable.")

    assert message =~ "The service is currently unavailable."
  end

  test "another refused request fails with Google's words for it" do
    assert %{
             "class" => "provider_error",
             "message" => "Request contains an invalid argument.",
             "code" => "INVALID_ARGUMENT",
             "retryable" => false
           } =
             read(
               "Error 400, Message: Request contains an invalid argument., " <>
                 "Status: INVALID_ARGUMENT, Details: []"
             )

    assert %{"message" => "Bad Gateway: Failed to connect", "retryable" => true} =
             read(
               "Error 502, Message: Bad Gateway: Failed to connect, " <>
                 "Status: 502 Bad Gateway, Details: []"
             )
  end

  # hal-c2/hal-c2#4457: an executor that could not load MCP must not read as opaque.
  test "a failed executor construction is told in its own words" do
    error =
      ~s(failed to construct executor: MCP load failed for hal-c2: sending "notifications/roots/list_changed": Bad Request)

    assert %{"class" => "provider_error", "message" => message} =
             TurnRecord.read("agent executor error: #{error}\n(1) attached stack trace", @now)

    assert message =~ "MCP load failed for hal-c2"
    assert message =~ "notifications/roots/list_changed"
    refute message =~ "attached stack trace"
  end

  test "a credential in an error is neither shown nor logged" do
    import ExUnit.CaptureLog

    assert %{"message" => message} =
             TurnRecord.read(
               "agent executor error: failed to construct executor: MCP load failed " <>
                 "with Bearer abcdef0123456789token\n(1) attached stack trace",
               @now
             )

    assert message =~ "[redacted]"
    refute message =~ "abcdef0123456789token"

    log =
      capture_log(fn ->
        assert %{"message" => "Antigravity stopped this turn because of an error."} =
                 TurnRecord.read("agent executor error: x-api-key: sekret0123456789", @now)
      end)

    assert log =~ "[redacted]"
    refute log =~ "sekret0123456789"

    # A credential in an address is `HalC2.Redact`'s, not the stderr redactor's.
    assert %{"message" => message} =
             TurnRecord.read(
               "agent executor error: failed to construct executor: MCP load failed: " <>
                 ~s(Post "https://user:s3cr3tpass@mcp.example.com/mcp?api_key=mysecretkey") <>
                 "\n(1) attached stack trace",
               @now
             )

    assert message =~ "[REDACTED]"
    refute message =~ "s3cr3tpass"
    refute message =~ "mysecretkey"

    # One straddling the log excerpt's cut loses no part of itself to it either.
    log =
      capture_log(fn ->
        TurnRecord.read(
          String.duplicate("a", 480) <> " https://user:s3cr3tpass@mcp.example.com/mcp",
          @now
        )
      end)

    refute log =~ "s3cr3t"
  end

  test "an error of Antigravity's own is told in ours" do
    import ExUnit.CaptureLog

    capture_log(fn ->
      assert %{
               "class" => "provider_error",
               "message" => "Antigravity stopped this turn because of an error."
             } = read("could not write the trajectory to disk")
    end)
  end

  test "a checkpoint Antigravity lost track of is told as one to continue past" do
    assert %{"class" => "provider_error", "code" => "checkpoint_lost", "message" => message} =
             read("could not find doneCh for checkpoint")

    assert message =~ "checkpoint"
    assert message =~ "next message starts a new conversation"
    refute message == "Antigravity stopped this turn because of an error."
  end

  test "a delay counts from nothing when it is not known when the error came" do
    assert %{"class" => "usage_limit", "resetAt" => nil} =
             read(limited("map[retryDelay:42s]"), nil)

    assert %{"resetAt" => "2026-12-26T10:00:00Z"} =
             read(limited("map[quotaResetTimeStamp:2026-12-26T10:00:00Z]"), nil)
  end
end
