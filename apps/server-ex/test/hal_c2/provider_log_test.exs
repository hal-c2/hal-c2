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
    # the file the write had just appended to. The check now looks again before removing.
    test "a write that arrives during a check is kept" do
      start_supervised!(ProviderLog.Retention)
      :ok = ProviderLog.native("thread-old", ~s({"type":"before"}))
      path = ProviderLog.path("thread-old")
      # Spared by the check after its write, then older than any limit allows.
      assert path not in ProviderLog.Retention.check()
      File.touch!(path, System.os_time(:second) - 15 * 86_400)

      write = fn -> :ok = ProviderLog.native("thread-old", ~s({"type":"after"})) end
      assert path not in ProviderLog.Retention.sweep(write)
      assert [first, second] = String.split(File.read!(path), "\n", trim: true)
      assert first =~ "before"
      assert second =~ "after"
    end

    # Found by review on #2392: while retention restarts, a write notes nothing, and the new
    # service's first check could remove what it appended after the check listed the file.
    test "a write during a restarted service's first check is kept" do
      :ok = ProviderLog.native("thread-old", ~s({"type":"before"}))
      path = ProviderLog.path("thread-old")
      File.touch!(path, System.os_time(:second) - 15 * 86_400)

      write = fn ->
        :ok = ProviderLog.native("thread-old", ~s({"type":"after"}))
        # As if written while the service was down: noted nowhere.
        :ets.delete(ProviderLog.Retention, path)
      end

      start_supervised!({ProviderLog.Retention, before_removal: write})
      assert [first, second] = String.split(File.read!(path), "\n", trim: true)
      assert first =~ "before"
      assert second =~ "after"
    end

    # Found by review on #2392: a write between the check's last look at a file and its
    # removal appended to a file that was then removed. A check now claims the file first,
    # and the write waits out the removal, then starts the log again.
    test "a write during a removal waits for it and starts the log again" do
      :ok = ProviderLog.native("thread-old", ~s({"type":"before"}))
      path = ProviderLog.path("thread-old")
      test = self()

      removing = fn ^path ->
        writer =
          spawn(fn ->
            :ok = ProviderLog.native("thread-old", ~s({"type":"after"}))
            send(test, :written)
          end)

        # Held by the claim: it cannot have written before the removal.
        assert_held(writer)
        refute_received :written
        :ok
      end

      File.touch!(path, System.os_time(:second) - 15 * 86_400)
      # Written before the service started, so counted nowhere: the first check removes it.
      start_supervised!({ProviderLog.Retention, removing: removing})

      assert_receive :written
      assert [only] = String.split(File.read!(path), "\n", trim: true)
      assert only =~ "after"
    end

    # Round 3 ran every write in the retention service: a busy or stuck check held up every
    # provider's stream handling, and a timed-out call exited the session.
    test "a write never waits on the retention service" do
      retention = start_supervised!(ProviderLog.Retention)
      :sys.suspend(retention)
      assert :ok = ProviderLog.native("thread-busy", ~s({"type":"while-busy"}))
      :sys.resume(retention)
      assert File.read!(ProviderLog.path("thread-busy")) =~ "while-busy"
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

  defp assert_held(writer) do
    stack =
      case Process.info(writer, :current_stacktrace) do
        {:current_stacktrace, stack} -> stack
        nil -> flunk("the write finished before the check removed the file")
      end

    unless Enum.any?(stack, &match?({ProviderLog.Retention, :count_in, _, _}, &1)) or
             Enum.any?(stack, &match?({ProviderLog.Retention, :claimed, _, _}, &1)) do
      :erlang.yield()
      assert_held(writer)
    end
  end
end
