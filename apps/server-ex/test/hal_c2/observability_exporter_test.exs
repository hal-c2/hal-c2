Code.require_file("../../../../plugins/observability/mc/exporter.ex", __DIR__)

defmodule HalC2.ObservabilityExporterTest do
  @moduledoc """
  The observability plugin's `HalC2Plugins.Observability.Exporter`: which values of the
  standard switch it knows, where a test of an endpoint goes with which headers, and that
  neither a test nor an export follows a redirect. How a test answers is in
  `features/settings/observability.feature`.
  """
  use ExUnit.Case, async: true

  alias HalC2Plugins.Observability.Exporter

  defmodule Moved do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, test) do
      send(test, {:reached, conn.request_path})
      conn |> put_resp_header("location", "/elsewhere") |> send_resp(307, "")
    end
  end

  @settings %{
    "otlpTracesUrl" => " http://127.0.0.1:4318/v1/traces ",
    "otlpHeaders" => "x-key=s3cret"
  }

  test "only true, in any case, turns export off" do
    for value <- ~w(true TRUE True), do: assert(Exporter.switch(value) == :off)
    for value <- [nil, "", "false", "FALSE"], do: assert(Exporter.switch(value) == :on)
    for value <- ["1", "yes", "0", " true"], do: assert(Exporter.switch(value) == :unknown)
  end

  test "the export headers go with the signal's own endpoint, typed or saved" do
    own = "http://127.0.0.1:4318/v1/traces"
    headers = %{"x-key" => "s3cret"}

    for address <- [nil, own, " #{own}\n"],
        do: assert({:ok, own, headers} == Exporter.test_request(@settings, "traces", address))
  end

  test "any other address gets no headers" do
    for address <- [
          "http://127.0.0.1:4318/v1/traces/",
          "http://127.0.0.1:4318/v1/traces?x=1",
          "http://127.0.0.1:4318",
          "https://127.0.0.1:4318/v1/traces"
        ],
        do: assert({:ok, address, %{}} == Exporter.test_request(@settings, "traces", address))

    # Traces' endpoint is another address to logs.
    own = "http://127.0.0.1:4318/v1/traces"
    assert {:ok, own, %{}} == Exporter.test_request(@settings, "logs", own)
  end

  test "what cannot be tested is said without repeating it" do
    for {signal, address} <- [{"logs", nil}, {"logs", ""}, {"traces", "ftp://ada:s3cret@host"}] do
      assert {:error, message} = Exporter.test_request(@settings, signal, address)
      assert message =~ "OTLP #{signal} endpoint: give an http:// or https:// address"
      refute message =~ "s3cret"
    end

    assert {:error, "The signals to test are" <> _} =
             Exporter.test_request(@settings, "spans", "http://127.0.0.1")
  end

  test "an export does not take its payload and headers where a redirect points" do
    {:ok, _} = Application.ensure_all_started(:inets)
    pid = start_supervised!({Bandit, plug: {Moved, self()}, port: 0, ip: :loopback})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)

    assert {:error, message} =
             Exporter.post("http://127.0.0.1:#{port}/v1/traces", %{"x-key" => "s3cret"}, %{})

    assert message =~ "answered 307"
    assert_received {:reached, "/v1/traces"}
    refute_received {:reached, "/elsewhere"}
  end
end
