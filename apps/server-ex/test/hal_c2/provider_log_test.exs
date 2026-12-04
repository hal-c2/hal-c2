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
