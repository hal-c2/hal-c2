defmodule HalC2.Steps.Plugins.Observability do
  @moduledoc """
  Steps for `features/settings/observability.feature`, on the real package in the
  repository's `plugins/observability`, copied into the MC's plugins directory as
  a user would install it.

  Client spans arrive as a client's do, over HTTP at `/api/observability/v1/traces`
  with a paired token; the export is part of that request, so by the time it
  answers a collector has either been sent the payload or never will. The
  collector is a Bandit on loopback that tells the scenario what it received —
  or refuses, for the refusal scenario. What the clients would show is read from
  the same ServerConfig a config subscription delivers.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.{Flows, StreamState, Streams}
  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @id "observability"

  defmodule Collector do
    @moduledoc false
    use Plug.Router
    plug(:match)
    plug(:dispatch)

    post "/v1/traces" do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      {test, status} = Application.fetch_env!(:hal_c2, :test_collector)
      send(test, {:collected, body, Plug.Conn.get_req_header(conn, "x-team")})
      send_resp(conn, status, "{}")
    end
  end

  # --- background ---------------------------------------------------------------------

  # The package ships bundled (`apps/server-ex/priv/bundled-plugins.txt`), so the
  # MC has it from its checkout's `plugins/observability` with nothing installed
  # by hand — which is also what lets its upgrade migration run.
  step("an MC with the observability plugin installed", context, do: installed(context))

  defp installed(context) do
    # The sampler the monitor reads, and the local trace file the MC keeps.
    World.put_app_env(:trace, true)
    Mc.ensure(HalC2.Diagnostics)

    context = context |> Fixtures.ensure() |> Fixtures.rescan() |> paired()
    assert %{"source" => "bundled"} = Fixtures.entry(@id)
    context
  end

  step "a collector the traces endpoint points at", context do
    context |> collector(200) |> point_traces()
  end

  step "a collector that refuses spans", context do
    context |> collector(401) |> point_traces()
  end

  step("the observability plugin is on", context, do: turn_on(context))

  @doc "The plugin on, exporting to a collector that tells the scenario what it got."
  def exporting_to_collector(context),
    do: context |> installed() |> collector(200) |> point_traces() |> turn_on()

  step "the observability plugin is on with no endpoints", context do
    context |> save(%{"otlpTracesUrl" => ""}) |> turn_on()
  end

  # --- spans in, spans out ----------------------------------------------------------------

  step("client spans arrive", context, do: post_spans(context, "composer.submit"))

  step "the collector receives them with the export headers", context do
    assert {204, _, _} = context.response
    assert_receive {:collected, body, ["hal_c2"]}, 5_000
    assert %{"resourceSpans" => [%{"scopeSpans" => [%{"spans" => [span]}]}]} = JSON.decode!(body)
    assert span["name"] == "composer.submit"
    context
  end

  step "the MC reports trace export on, at that collector without its credentials", context do
    {config, context} = server_config(context)
    assert config["observability"]["otlpTracesEnabled"] == true

    assert config["observability"]["otlpTracesUrl"] ==
             "http://127.0.0.1:#{context.collector_port}/v1/traces?api_key=%5BREDACTED%5D"

    context
  end

  step "the MC reports trace export off", context do
    {config, context} = server_config(context)
    assert config["observability"]["otlpTracesEnabled"] == false
    refute Map.has_key?(config["observability"], "otlpTracesUrl")
    context
  end

  step("the MC records the spans in its trace file", context, do: recorded(context))
  step("the spans are still written to the MC's trace file", context, do: recorded(context))

  step "the collector receives nothing", context do
    refute_received {:collected, _, _}
    context
  end

  step "the client is told its export failed", context do
    assert {502, _, _} = context.response
    context
  end

  step "the user saves a traces endpoint of {string}", %{args: [url]} = context do
    {reply, context} =
      World.call(context, "plugins.saveSettings", %{
        "id" => @id,
        "settings" => %{"otlpTracesUrl" => url}
      })

    Map.put(context, :reply, reply)
  end

  step "the save is refused, saying to give an http or https address", context do
    assert {:error, message, %{"_tag" => "PluginSettingsInvalid"}} = context.reply
    assert message =~ "http:// or https://"
    context
  end

  # --- the upgrade move -----------------------------------------------------------------------

  step "the settings the core kept name a collector for traces", context do
    context = collector(context, 200)

    seed_legacy(context, %{
      "otlpTracesUrl" => traces_url(context),
      "otlpMetricsUrl" => "",
      "otlpLogsUrl" => ""
    })
  end

  # Written by hand, as an older version left it: a save would not take the value.
  step "settings.json still sets the response streaming mode to the retired {string}",
       %{args: [mode]} = context do
    path = Path.join(HalC2.Paths.config_dir(), "settings.json")
    saved = path |> File.read!() |> JSON.decode!()
    assert saved["observability"]["otlpTracesUrl"] == traces_url(context)
    File.write!(path, JSON.encode!(Map.put(saved, "responseStreamingMode", mode)))

    # The file check, run now and waited for.
    send(HalC2.Settings, :check)
    :sys.get_state(HalC2.Settings)
    context
  end

  step "the settings the core kept name no collector", context do
    seed_legacy(context, %{"otlpTracesUrl" => "", "otlpMetricsUrl" => "", "otlpLogsUrl" => ""})
  end

  step "the observability plugin already has a traces endpoint of its own", context do
    save(context, %{"otlpTracesUrl" => "http://127.0.0.1:9/own"})
  end

  step("the MC scans its plugins", context, do: Fixtures.rescan(context))

  step "the observability plugin runs with that endpoint as its own", context do
    assert %{"status" => "running"} = entry = Fixtures.entry(@id)
    assert entry["settings"]["otlpTracesUrl"] == traces_url(context)
    context
  end

  step "the observability plugin is off", context do
    assert Fixtures.entry(@id)["status"] != "running"
    context
  end

  step "the core settings no longer hold the endpoints", context do
    refute Map.has_key?(HalC2.Settings.settings(), "observability")
    context
  end

  step("client spans are exported to the collector", context, do: exported(context))
  step("client spans are still exported to the collector", context, do: exported(context))

  step "the plugin keeps its own endpoint", context do
    assert Fixtures.entry(@id)["settings"]["otlpTracesUrl"] == "http://127.0.0.1:9/own"
    context
  end

  # --- the export traces node ----------------------------------------------------------------------

  step "a flow feeding a trace payload to an export traces node addressed to that collector, with spaces around the address",
       context do
    export_flow(context, "  #{traces_url(context)} ")
  end

  step "a flow feeding a trace payload to an export traces node with no address", context do
    export_flow(context, "")
  end

  step("the user runs that flow", context, do: run_export_flow(context))

  defp run_export_flow(context) do
    {%{"runId" => run}, context} =
      World.call!(context, "flow.runNow", %{"flowId" => context.export_flow, "inputs" => %{}})

    context = Map.put(context, :export_run, run)

    World.await_stream(Flows.stream_id(context.export_flow), fn state ->
      case StreamState.get(state, "flowRun")[run] do
        %{"status" => status} -> status in ~w(completed failed cancelled)
        _ -> false
      end
    end)

    context
  end

  step "the collector receives the flow's payload", context do
    assert %{"status" => "completed"} = export_run(context)
    assert_receive {:collected, body, _headers}, 5_000
    assert is_map(JSON.decode!(body))
    context
  end

  step "the run fails, saying there is no collector to export to", context do
    assert %{"status" => "failed", "error" => error} = export_run(context)
    assert error =~ "No collector to export to"
    context
  end

  # A manual trigger feeding an `observability.exportTraces` node addressed to `url`.
  defp export_flow(context, url) do
    Mc.ensure(Flows.Supervisor)

    {%{"flowId" => flow}, context} =
      World.call!(context, "flow.create", %{"name" => "Export traces"})

    {%{"nodeId" => trigger}, context} =
      World.call!(context, "flow.node.add", %{
        "flowId" => flow,
        "type" => "trigger.manual",
        "position" => %{"x" => 0, "y" => 40},
        "config" => %{}
      })

    {%{"nodeId" => exporter}, context} =
      World.call!(context, "flow.node.add", %{
        "flowId" => flow,
        "type" => "observability.exportTraces",
        "position" => %{"x" => 300, "y" => 40},
        "config" => %{"url" => url}
      })

    {_, context} =
      World.call!(context, "flow.edge.connect", %{
        "flowId" => flow,
        "from" => %{"nodeId" => trigger, "port" => "event"},
        "to" => %{"nodeId" => exporter, "port" => "payload"}
      })

    Map.put(context, :export_flow, flow)
  end

  defp export_run(context) do
    Streams.state(Flows.stream_id(context.export_flow))
    |> StreamState.get("flowRun")
    |> Map.fetch!(context.export_run)
  end

  # --- the resource monitor ------------------------------------------------------------------------

  step "the user opens the plugin's resource monitor", context do
    {view, context} =
      World.call!(context, "plugins.call", %{"id" => @id, "method" => "live", "input" => %{}})

    Map.put(context, :view, view)
  end

  step "processes are grouped as server, provider and terminal", context do
    assert Enum.map(context.view["groups"], & &1["id"]) == ["server", "provider", "terminal"]

    server = Enum.find(context.view["groups"], &(&1["id"] == "server"))
    assert server["count"] >= 1
    assert is_list(server["processes"])
    context
  end

  # --- the generic hooks (features/plugins/observability-hooks.feature) ------------------------------

  # A package that implements the export callback and reads the MC's resources,
  # but whose manifest asks for neither permission: the host must hand it no
  # spans and refuse its reads, whatever its code tries.
  step "a probe plugin that would export spans but asks for no permissions", context do
    dir = Path.join([context.mc.home, "plugins", "probe"])
    File.mkdir_p!(Path.join(dir, "mc"))

    File.write!(
      Path.join(dir, "plugin.json"),
      JSON.encode!(%{
        "id" => "probe",
        "name" => "Probe",
        "version" => "0.1.0",
        "apiVersion" => 1,
        "description" => "A probe that tries the observability hooks without asking.",
        "settings" => [
          %{"key" => "url", "label" => "Collector", "type" => "text", "default" => ""}
        ]
      })
    )

    File.write!(Path.join([dir, "mc", "probe.ex"]), """
    defmodule HalC2Plugins.Probe do
      @behaviour HalC2.Plugins.Extension
      use GenServer

      alias HalC2.Plugins.Host

      def start_link(settings), do: GenServer.start_link(__MODULE__, settings, name: __MODULE__)
      def init(settings), do: {:ok, settings}

      def export_traces(payload, %{settings: %{"url" => url}}) when is_binary(url) and url != "" do
        request = {String.to_charlist(url), [], ~c"application/json", JSON.encode!(payload)}
        :httpc.request(:post, request, [timeout: 10_000], body_format: :binary)
        :ok
      end

      def export_traces(_payload, _context), do: :ok

      def call("resources", _input, _context) do
        case Host.resource_snapshot("probe") do
          {:ok, snapshot} -> {:ok, snapshot}
          {:error, message} -> {:error, message}
        end
      end

      def call(method, _input, _context), do: {:error, "probe has no method \#{method}."}
    end
    """)

    context
    |> Fixtures.ensure()
    |> Fixtures.rescan()
    |> paired()
    |> then(fn context ->
      {_, context} = World.call!(context, "plugins.enable", %{"id" => "probe"})
      assert %{"status" => "running"} = Fixtures.entry("probe")
      context
    end)
  end

  step "a collector the probe would export to", context do
    context = collector(context, 200)

    {_, context} =
      World.call!(context, "plugins.saveSettings", %{
        "id" => "probe",
        "settings" => %{"url" => "http://127.0.0.1:#{context.collector_port}/v1/traces"}
      })

    context
  end

  step "the probe reads the MC's resources", context do
    {reply, context} =
      World.call(context, "plugins.call", %{
        "id" => "probe",
        "method" => "resources",
        "input" => %{}
      })

    Map.put(context, :reply, reply)
  end

  step "it is refused for want of diagnostics:read", context do
    assert inspect(context.reply) =~ "diagnostics:read"
    context
  end

  step "a package whose migration names a field it has no setting for", context do
    dir = Path.join([context.mc.home, "plugins", "bad-migration"])
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "plugin.json"),
      JSON.encode!(%{
        "id" => "bad-migration",
        "name" => "Bad migration",
        "version" => "0.1.0",
        "apiVersion" => 1,
        "description" => "A package whose migration names a setting it does not have.",
        "settings" => [%{"key" => "endpoint", "label" => "Endpoint", "type" => "text"}],
        "migration" => %{"moveSettings" => %{"oldFeature" => "nope"}}
      })
    )

    context
  end

  step "the package is listed with that problem", context do
    assert inspect(Fixtures.entry("bad-migration")) =~ "which is not one of its settings"
    context
  end

  # --- helpers -----------------------------------------------------------------------------------------------

  @doc "Every way this MC sends traces, each with what it answered: the MC's `:export` first."
  def send_traces(context) do
    context = post_spans(context, "composer.submit")
    {config, context} = server_config(context)
    context = context |> export_flow(traces_url(context)) |> run_export_flow()

    {test, context} =
      World.call(context, "plugins.call", %{
        "id" => @id,
        "method" => "test",
        "input" => %{"signal" => "traces"}
      })

    answers = %{
      posted: context.response,
      shown: config["observability"],
      flow: export_run(context),
      test: test
    }

    {answers, context}
  end

  defp recorded(context) do
    assert {204, _, _} = context.response
    {traces, context} = rpc!(context, "server.getTraceDiagnostics")
    assert "composer.submit" in Enum.map(traces["topSpansByCount"], & &1["name"])
    context
  end

  defp exported(context) do
    context = post_spans(context, "composer.submit")
    assert {204, _, _} = context.response
    assert_receive {:collected, body, _headers}, 5_000
    assert %{"resourceSpans" => [%{"scopeSpans" => [%{"spans" => [span]}]}]} = JSON.decode!(body)
    assert span["name"] == "composer.submit"
    context
  end

  defp collector(context, status) do
    {:ok, server} = Bandit.start_link(plug: Collector, port: 0, ip: :loopback, startup_log: false)
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    World.put_app_env(:test_collector, {self(), status})
    Map.put(context, :collector_port, port)
  end

  # The endpoint carries a credential in its query, as collectors' do.
  defp traces_url(context),
    do: "http://127.0.0.1:#{context.collector_port}/v1/traces?api_key=secret"

  defp point_traces(context) do
    save(context, %{
      "otlpTracesUrl" => traces_url(context),
      "otlpHeaders" => "x-team=hal_c2"
    })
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

  defp seed_legacy(context, observability) do
    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(Map.put(settings, "observability", observability), version, :host)

    context
  end

  defp paired(context) do
    {:ok, access, _expires, _scopes} =
      HalC2.Auth.exchange(HalC2.Auth.create_pairing_token(context.mc.store), %{"label" => "Web"})

    Map.put(context, :access_token, access)
  end

  defp post_spans(context, name) do
    response =
      Mc.request(context.mc, :post, "/api/observability/v1/traces",
        bearer: context.access_token,
        json: otlp_spans(name)
      )

    Map.put(context, :response, response)
  end

  defp rpc!(context, method, payload \\ %{}) do
    {result, context} = World.call!(context, method, payload)
    {result, context}
  end

  # The client's ServerConfig, as the config subscription delivers it.
  defp server_config(context) do
    client =
      World.client(context)
      |> Mc.sub(9, %{"type" => "config", "environment" => context.mc.environment})

    {frame, client} = Mc.await_config(client, 9)
    {frame["config"], World.put_client(context, client)}
  end

  # OTLP JSON for one client span.
  defp otlp_spans(name) do
    now = System.system_time(:nanosecond)

    %{
      "resourceSpans" => [
        %{
          "resource" => %{
            "attributes" => [
              %{"key" => "service.name", "value" => %{"stringValue" => "hal-c2-web"}}
            ]
          },
          "scopeSpans" => [
            %{
              "scope" => %{"name" => "hal-c2-web"},
              "spans" => [
                %{
                  "traceId" => "0af7651916cd43dd8448eb211c80319c",
                  "spanId" => "b7ad6b7169203331",
                  "name" => name,
                  "kind" => 3,
                  "startTimeUnixNano" => Integer.to_string(now - 5_000_000),
                  "endTimeUnixNano" => Integer.to_string(now),
                  "attributes" => [%{"key" => "route", "value" => %{"stringValue" => "/chat"}}],
                  "events" => [],
                  "links" => [],
                  "status" => %{"code" => 1}
                }
              ]
            }
          ]
        }
      ]
    }
  end
end
