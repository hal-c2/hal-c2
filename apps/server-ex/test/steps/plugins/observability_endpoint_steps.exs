defmodule HalC2.Steps.Plugins.ObservabilityEndpoint do
  @moduledoc """
  Steps for `features/settings/observability.feature` about testing an export endpoint
  and about OpenTelemetry's own switch, `OTEL_SDK_DISABLED`.

  The endpoints are listeners of the scenario's own on loopback, each telling the
  scenario what reached it. The switch is read as the MC starts, so setting it starts
  the MC again.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @id "observability"
  @secret "s3cret"

  defmodule Endpoint do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    # `/moved` sends whoever follows it to the logs endpoint.
    def call(conn, {test, status}) do
      {:ok, body, conn} = read_body(conn)
      send(test, {:reached, conn.request_path, conn.req_headers, body})

      if conn.request_path == "/moved",
        do: conn |> put_resp_header("location", "/v1/logs") |> send_resp(307, ""),
        else: send_resp(conn, status, "what the collector wrote")
    end
  end

  # --- the standard switch --------------------------------------------------------------

  step "the MC's environment sets the standard telemetry switch to {string}",
       %{args: [value]} = context do
    World.put_os_env("OTEL_SDK_DISABLED", value)
    context = World.capture_log(context)
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    Fixtures.ensure(context)
    assert %{"status" => "running"} = Fixtures.entry(@id)
    context
  end

  step "the MC warns that the switch's value is not recognised", context do
    assert World.logged(context) =~ "The value of OTEL_SDK_DISABLED is not recognised"
    context
  end

  # --- testing an endpoint ----------------------------------------------------------------

  step("the traces endpoint is a collector that accepts the export", context,
    do: traces_endpoint(context, listen(200))
  )

  step("the traces endpoint is a collector that refuses with 401", context,
    do: traces_endpoint(context, listen(401))
  )

  step "the traces endpoint is a host that nothing listens on", context do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    traces_endpoint(context, port)
  end

  # It takes the connection and never says a word on it.
  step "the traces endpoint is a collector that does not answer in 5 s", context do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    context |> Map.put(:silent, socket) |> traces_endpoint(port)
  end

  step("the user tests it", context, do: test_endpoint(context, %{"signal" => "traces"}))

  step "the test reads Connected, with its latency", context do
    assert %{"result" => "connected", "latencyMs" => latency} = context.tested
    assert map_size(context.tested) == 2
    assert is_integer(latency) and latency >= 0
    # Nothing of the user's was in it, and the endpoint's own headers were.
    assert_received {:reached, "/v1/traces", headers, body}
    assert {"x-key", @secret} in headers
    assert JSON.decode!(body) == %{"resourceSpans" => []}
    context
  end

  step("the test reads Rejected, with 401", context,
    do: tested(context, %{"result" => "rejected", "status" => 401})
  )

  step("the test reads Unreachable", context, do: tested(context, %{"result" => "unreachable"}))

  step "the test reads Timed out", context do
    tested(context, %{"result" => "timedOut"})
  end

  # Traces go to a collector too, so an export of the test's own request would reach it.
  step "the logs endpoint sends export headers", context do
    port = listen(200)

    context
    |> save(%{
      "otlpTracesUrl" => "http://127.0.0.1:#{port}/v1/traces",
      "otlpLogsUrl" => "http://127.0.0.1:#{port}/v1/logs",
      "otlpHeaders" => "x-key=#{@secret}"
    })
    |> turn_on()
    |> Map.put(:endpoint_port, port)
  end

  # That URL answers with a redirect to the logs endpoint.
  step "the user tests another URL for logs", context do
    # The headers are sent where they belong, so their absence below says something.
    context = test_endpoint(context, %{"signal" => "logs"})
    assert %{"result" => "connected"} = context.tested
    assert_received {:reached, "/v1/logs", headers, _body}
    assert {"x-key", @secret} in headers

    url = "http://127.0.0.1:#{context.endpoint_port}/moved"
    test_endpoint(context, %{"signal" => "logs", "url" => url})
  end

  step "the test sends no export headers and follows no redirect", context do
    assert context.tested == %{"result" => "rejected", "status" => 307}
    assert_received {:reached, "/moved", headers, _body}
    refute List.keymember?(headers, "x-key", 0)
    refute inspect(headers) =~ @secret
    refute_received {:reached, "/v1/logs", _, _}
    context
  end

  step "the test's own request is not exported as a trace", context do
    refute_received {:reached, "/v1/traces", _, _}
    context
  end

  # --- helpers -----------------------------------------------------------------------------

  defp listen(status) do
    {:ok, server} =
      Bandit.start_link(
        plug: {Endpoint, {self(), status}},
        port: 0,
        ip: :loopback,
        startup_log: false
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    port
  end

  # With credentials in each place an address or the settings can hold them.
  defp traces_endpoint(context, port) do
    context
    |> save(%{
      "otlpTracesUrl" => "http://ada:#{@secret}@127.0.0.1:#{port}/v1/traces?api_key=#{@secret}",
      "otlpHeaders" => "x-key=#{@secret}"
    })
    |> turn_on()
  end

  defp test_endpoint(context, input) do
    {tested, context} =
      World.call!(context, "plugins.call", %{"id" => @id, "method" => "test", "input" => input})

    Map.put(context, :tested, tested)
  end

  # The whole answer: no address, no credential and nothing the collector wrote.
  defp tested(context, expected) do
    assert context.tested == expected
    context
  end

  defp save(context, settings) do
    {_, context} =
      World.call!(context, "plugins.saveSettings", %{"id" => @id, "settings" => settings})

    context
  end

  defp turn_on(context) do
    accepted = Enum.map(Fixtures.entry(@id)["permissions"], & &1["id"])

    {_, context} =
      World.call!(context, "plugins.enable", %{"id" => @id, "acceptPermissions" => accepted})

    assert %{"status" => "running"} = Fixtures.entry(@id)
    context
  end
end
