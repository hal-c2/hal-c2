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

    test "failed writes warn once per streak, and again after a write succeeds" do
      path = ProviderLog.path("thread-1")
      ProviderLog.prepare()
      count = &length(Regex.scan(~r/Failed to log a provider event/, &1))

      write = fn ->
        ExUnit.CaptureLog.capture_log(fn -> ProviderLog.native("thread-1", ~s({"type":"x"})) end)
      end

      # A directory where the file goes fails every write.
      File.mkdir_p!(path)
      assert count.(write.()) == 1
      assert count.(write.()) == 0

      File.rm_rf!(path)
      assert count.(write.()) == 0

      File.rm_rf!(path)
      File.mkdir_p!(path)
      assert count.(write.()) == 1
    end

    test "streamed text and a running command's output size write no CANON record" do
      path = ProviderLog.path("thread-canon")

      :ok =
        ProviderLog.made("thread-canon", [
          {:patch, "message:1", %{"a" => %{"text" => "more"}}},
          {:patch, "tool:1", %{"s" => %{"outputSize" => 12}}, 1}
        ])

      refute File.exists?(path)

      :ok =
        ProviderLog.made("thread-canon", [{:patch, "tool:1", %{"s" => %{"status" => "done"}}}])

      assert File.read!(path) =~ ~r/CANON: .*"status":"done"/
      assert length(String.split(File.read!(path), "\n", trim: true)) == 1
    end

    test "a shape-only log keeps what an event is and none of its content" do
      log = {:shape, "thread-shape"}

      update = %{
        "sessionUpdate" => "tool_call",
        "toolCallId" => "secret-id",
        "status" => "not a status: secret",
        "rawInput" => %{"command" => "secret"}
      }

      for event <- [
            %{"method" => "session/update", "params" => %{"update" => update}},
            %{"id" => 1, "method" => "secret method", "params" => ["secret"]},
            %{"id" => 2, "result" => "secret"},
            %{"id" => 3, "error" => %{"code" => 1, "message" => "secret"}}
          ],
          do: :ok = ProviderLog.native(log, JSON.encode!(event))

      :ok = ProviderLog.native(log, "secret, not JSON")

      :ok =
        ProviderLog.made(log, [
          {"turn-item", "i1",
           %{"s" => %{"type" => "tool", "status" => "completed", "output" => "secret"}}},
          {"turn-item", "i2", %{"d" => true}}
        ])

      text = File.read!(ProviderLog.path("thread-shape"))
      refute text =~ "secret"

      assert [
               %{
                 "messageKind" => "notification",
                 "method" => "session/update",
                 "update" => "tool_call",
                 "status" => "unknown",
                 "payload" => %{"valueType" => "object", "fieldCount" => 4}
               },
               %{"messageKind" => "request", "method" => "unknown"},
               %{"messageKind" => "response", "payload" => %{"byteLength" => 6}},
               %{"messageKind" => "error", "payload" => %{"fieldCount" => 2}},
               %{"stage" => "decode_failed", "byteLength" => 16},
               %{
                 "patch" => %{
                   "s" => %{
                     "type" => "tool",
                     "status" => "completed",
                     "output" => %{"valueType" => "string", "byteLength" => 6}
                   }
                 }
               },
               %{"patch" => %{"d" => true}}
             ] =
               for(
                 line <- String.split(text, "\n", trim: true),
                 do: line |> String.replace(~r/^\[[^\]]+\] \w+: /, "") |> JSON.decode!()
               )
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

    # Found by review on #2392: a write that began before the writers' table existed (the MC
    # starting, or upgrading from a release without it) went uncounted, and the first check
    # removed the log under it. The write now makes the table, held by the root heir.
    test "a write that began before the writers' table existed holds off the first check" do
      start_supervised!(HalC2.Heir)
      :ok = ProviderLog.native("thread-old", ~s({"type":"before"}))
      path = ProviderLog.path("thread-old")
      File.touch!(path, System.os_time(:second) - 15 * 86_400)
      # As before an upgrade from a release without it.
      if :ets.whereis(ProviderLog.Retention) != :undefined, do: :ets.delete(ProviderLog.Retention)

      ProviderLog.Retention.writing(path, fn ->
        # The service starts, and its first check runs, while the write is under way.
        start_supervised!(ProviderLog.Retention)
        :ok = ProviderLog.native("thread-old", ~s({"type":"after"}))
      end)

      assert [first, second] = String.split(File.read!(path), "\n", trim: true)
      assert first =~ "before"
      assert second =~ "after"
    end

    # Found by review on #2392: a write made the table and only then handed it to the root
    # heir, so a write that ended between the two took the table, and a check's claim in it,
    # with it. The table names the heir from the moment it is made.
    test "the writers' table a write makes outlives the write, whenever it ends" do
      heir = start_supervised!(HalC2.Heir)
      if :ets.whereis(ProviderLog.Retention) != :undefined, do: :ets.delete(ProviderLog.Retention)

      ProviderLog.Retention.writing(ProviderLog.path("thread-made"), fn ->
        assert :ets.info(ProviderLog.Retention, :heir) == heir
      end)

      assert :ets.info(ProviderLog.Retention, :owner) == heir
    end

    # Found by review on #2392: an upgrade loads this code while a write may still run the
    # code before it, which counts nowhere. No check removes anything until none does.
    test "no check removes a file while a write runs the code before an upgrade" do
      start_supervised!(ProviderLog.Retention)
      old = ProviderLog.path("thread-old")
      File.mkdir_p!(Path.dirname(old))
      File.write!(old, ~s({"type":"before"}\n))
      File.touch!(old, System.os_time(:second) - 15 * 86_400)
      # A write held inside the log's code by a claim, which the reload then makes old code.
      busy = ProviderLog.path("thread-busy")
      :ets.insert(ProviderLog.Retention, {busy, {:removing, self()}, 0})
      writer = spawn(fn -> :ok = ProviderLog.native("thread-busy", ~s({"type":"busy"})) end)
      assert_held(writer)
      {ProviderLog, beam, file} = :code.get_object_code(ProviderLog)
      {:module, ProviderLog} = :code.load_binary(ProviderLog, file, beam)

      assert ProviderLog.Retention.check() == []
      assert File.exists?(old)

      :ets.delete(ProviderLog.Retention, busy)
      ref = Process.monitor(writer)
      assert_receive {:DOWN, ^ref, :process, ^writer, :normal}
      assert old in ProviderLog.Retention.check()
    end

    # Found by review on #2392: a check claimed only the backup it removed, so a write could
    # rotate the log onto that backup's name between the check's decision and the removal,
    # and the check removed the log just rotated. A check now claims the whole family.
    test "a rotation during a backup's removal waits for it and keeps the log it rotates" do
      :ok = ProviderLog.native("thread-big", ~s({"type":"oldest"}))
      path = ProviderLog.path("thread-big")
      File.rename!(path, path <> ".1")
      File.touch!(path <> ".1", System.os_time(:second) - 15 * 86_400)
      :ok = ProviderLog.native("thread-big", ~s({"type":"rotated"}))
      # Past the 10 MiB a log rotates at, so the next write rotates it.
      {:ok, file} = :file.open(path, [:read, :write, :raw])
      {:ok, _} = :file.position(file, 10 * 1024 * 1024)
      :ok = :file.truncate(file)
      :ok = :file.close(file)
      backup = path <> ".1"
      test = self()

      removing = fn ^backup ->
        writer =
          spawn(fn ->
            :ok = ProviderLog.native("thread-big", ~s({"type":"newest"}))
            send(test, :written)
          end)

        # Held by the claim on the family: it cannot have rotated before the removal.
        assert_held(writer)
        refute_received :written
        :ok
      end

      start_supervised!({ProviderLog.Retention, removing: removing})

      assert_receive :written
      assert File.read!(backup) =~ "rotated"
      refute File.read!(backup) =~ "oldest"
      assert File.read!(path) =~ "newest"
      refute File.exists?(path <> ".2")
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
