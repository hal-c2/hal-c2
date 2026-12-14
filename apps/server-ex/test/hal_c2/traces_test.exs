defmodule HalC2.TracesTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  setup %{tmp_dir: home} do
    previous = for key <- [:home, :trace], do: {key, Application.fetch_env(:hal_c2, key)}
    Application.put_env(:hal_c2, :home, home)
    Application.put_env(:hal_c2, :trace, true)

    start_supervised!(
      Supervisor.child_spec({Registry, keys: :duplicate, name: HalC2.Traces.Registry},
        id: :registry
      )
    )

    on_exit(fn ->
      for {key, previous} <- previous do
        case previous do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)
  end

  test "a span's receipt arrives once the span is in the trace file" do
    :ok = HalC2.Traces.subscribe("provider.turn")
    HalC2.Traces.finished("other", %{}, System.system_time(:millisecond))
    HalC2.Traces.finished("provider.turn", %{"run.id" => "r1"}, System.system_time(:millisecond))

    assert_receive {:hal_c2_span, "provider.turn", %{"run.id" => "r1"}}
    refute_received {:hal_c2_span, "other", _}
    assert File.read!(HalC2.Traces.path()) =~ ~s("name":"provider.turn")

    # #1035: the trace log holds thread content and is its owner's alone.
    assert Bitwise.band(File.stat!(HalC2.Traces.path()).mode, 0o777) == 0o600
  end

  test "a span that could not be written sends no receipt", %{tmp_dir: home} do
    # The home is a file, so the logs directory cannot be made.
    blocked = Path.join(home, "blocked")
    File.write!(blocked, "")
    Application.put_env(:hal_c2, :home, blocked)

    :ok = HalC2.Traces.subscribe("provider.turn")

    ExUnit.CaptureLog.capture_log(fn ->
      HalC2.Traces.finished("provider.turn", %{}, System.system_time(:millisecond))
    end)

    refute_received {:hal_c2_span, "provider.turn", _}
  end

  test "a collector URL shown to clients or logs carries no credential" do
    assert HalC2.Traces.redacted_url(
             "https://user:password@collector.example/v1/traces?api_key=secret&credential=c&sig=s&service=mc"
           ) ==
             "https://collector.example/v1/traces?api_key=%5BREDACTED%5D&credential=%5BREDACTED%5D&sig=%5BREDACTED%5D&service=%5BREDACTED%5D"

    assert HalC2.Traces.redacted_url("https://collector.example/v1/traces") ==
             "https://collector.example/v1/traces"
  end

  test "subscribing where the registry is not running is a no-op" do
    stop_supervised!(:registry)
    assert HalC2.Traces.subscribe("provider.turn") == :ok
    HalC2.Traces.finished("provider.turn", %{}, System.system_time(:millisecond))
    refute_received {:hal_c2_span, _, _}
  end

  # Found by review on #2392: the fast path matched three spellings of the scheme only.
  test "a bearer token is redacted from a span whatever the case of its scheme" do
    :ok = HalC2.Traces.subscribe("provider.turn")

    HalC2.Traces.finished(
      "provider.turn",
      %{"header" => "Authorization: bEARER abc.def"},
      System.system_time(:millisecond),
      %{"_tag" => "Failure", "cause" => "refused: bEARER abc.def"}
    )

    assert_receive {:hal_c2_span, "provider.turn", _}
    refute File.read!(HalC2.Traces.path()) =~ "abc.def"
  end

  # Found by review on #2392: a record written before records were redacted was returned as
  # it was in the file.
  test "trace diagnostics redact the records already in the file" do
    path = HalC2.Traces.path()
    File.mkdir_p!(Path.dirname(path))
    now = System.system_time(:nanosecond)

    record = %{
      "name" => "GET /ws?wsTicket=s3cret-ticket",
      "traceId" => "t",
      "spanId" => "s",
      "durationMs" => 1,
      "startTimeUnixNano" => now - 1_000_000,
      "endTimeUnixNano" => now,
      "exit" => %{"_tag" => "Failure", "cause" => "Authorization: Bearer s3cret-bearer"},
      "events" => [
        %{
          "name" => "fetched /api/assets/s3cret-asset",
          "attributes" => %{"effect.logLevel" => "Error"}
        }
      ]
    }

    File.write!(path, JSON.encode!(record) <> "\n")
    diagnostics = HalC2.Traces.diagnostics()

    refute inspect(diagnostics, limit: :infinity) =~ "s3cret"
    assert diagnostics["recordCount"] == 1
    assert [%{"cause" => "Authorization: Bearer [REDACTED]"}] = diagnostics["latestFailures"]
  end
end
