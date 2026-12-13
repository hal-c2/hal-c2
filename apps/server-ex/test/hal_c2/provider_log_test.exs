defmodule HalC2.ProviderLogTest do
  use ExUnit.Case, async: false

  alias HalC2.ProviderLog

  describe "the log file" do
    @describetag :tmp_dir

    setup %{tmp_dir: home} do
      previous =
        for key <- [:home, :provider_event_log], do: {key, Application.fetch_env(:hal_c2, key)}

      Application.put_env(:hal_c2, :home, home)
      Application.put_env(:hal_c2, :provider_event_log, true)

      on_exit(fn ->
        for {key, previous} <- previous do
          case previous do
            {:ok, value} -> Application.put_env(:hal_c2, key, value)
            :error -> Application.delete_env(:hal_c2, key)
          end
        end
      end)
    end

    # #1035: provider logs hold terminal content and are their owner's alone.
    test "a new provider log is its owner's alone, and later lines append to it" do
      :ok = ProviderLog.native("thread-1", ~s({"type":"first"}))
      path = ProviderLog.path("thread-1")
      assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600

      :ok = ProviderLog.native("thread-1", ~s({"type":"second"}))
      assert [first, second] = String.split(File.read!(path), "\n", trim: true)
      assert first =~ "first"
      assert second =~ "second"
    end

    # Found by review on #2392: a 201-character ID was cut to 160 characters and 16 hex digits
    # of its hash, which is an ID short enough to keep as it is.
    test "a shortened log name never meets an ID kept as it is" do
      long = String.duplicate("x", 201)
      hash = :crypto.hash(:sha256, long) |> Base.encode16(case: :lower)
      short = String.duplicate("x", 160) <> "-" <> binary_part(hash, 0, 16)

      assert ProviderLog.path(long) != ProviderLog.path(short)
      assert byte_size(Path.basename(ProviderLog.path(long)) <> ".10") <= 255
    end

    # Found by review on #2392: a check planned from what it saw before a write, then removed
    # the file the write had just appended to. A write now waits for the check under way.
    test "a write that arrives during a check waits for it, and is kept" do
      retention = start_supervised!(ProviderLog.Retention)
      :ok = ProviderLog.native("thread-old", ~s({"type":"before"}))
      path = ProviderLog.path("thread-old")
      # Spared by the check after its write, then older than any limit allows.
      assert path not in ProviderLog.Retention.check()
      File.touch!(path, System.os_time(:second) - 15 * 86_400)

      :erlang.trace(retention, true, [:receive])
      :sys.suspend(retention)
      check = Task.async(&ProviderLog.Retention.check/0)
      assert_receive {:trace, ^retention, :receive, {:"$gen_call", _, :check}}, 5_000
      write = Task.async(fn -> ProviderLog.native("thread-old", ~s({"type":"after"})) end)
      # The write is queued behind the check, not written under it.
      assert_receive {:trace, ^retention, :receive, {:"$gen_call", _, {:append, ^path, _}}},
                     5_000

      :sys.resume(retention)
      assert path in Task.await(check)
      assert :ok = Task.await(write)
      assert [line] = String.split(File.read!(path), "\n", trim: true)
      assert line =~ "after"
    end
  end

  test "whatever sits under a credential key is redacted, whatever its shape" do
    event = %{
      "apiKey" => %{"value" => "sk-live-1"},
      "authorization" => %{"type" => "bearer", "credentials" => "sk-live-1"},
      "tokens" => ["kept"],
      "refresh_token" => ["sk-live-1"]
    }

    assert ProviderLog.redact(event) == %{
             "apiKey" => "[REDACTED]",
             "authorization" => "[REDACTED]",
             "tokens" => ["kept"],
             "refresh_token" => "[REDACTED]"
           }
  end

  test "a bearer token is redacted wherever it sits in a string" do
    redacted =
      ProviderLog.redact(%{
        "command" => "curl -H 'Authorization: Bearer sk-live-1' https://example.test",
        "output" => ~s({"headers":"authorization: bearer sk-live-2"}),
        "start" => "Bearer sk-live-3"
      })

    refute JSON.encode!(redacted) =~ "sk-live"

    assert redacted["command"] ==
             "curl -H 'Authorization: Bearer [REDACTED]' https://example.test"

    assert redacted["start"] == "[REDACTED]"
    assert ProviderLog.redact(redacted) == redacted
  end
end
