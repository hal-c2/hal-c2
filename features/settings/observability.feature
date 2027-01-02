# Sources:
#   https://github.com/pingdotgg/t3code/pull/39067
#   https://github.com/pingdotgg/t3code/pull/38091
#   https://github.com/pingdotgg/t3code/pull/36863
#   plugins/observability/plugin.json (settings, permissions, migration, page, node type)
#   plugins/observability/mc/observability.ex (export, page calls)
#   plugins/observability/mc/exporter.ex (endpoints, headers, the standard switch, testing an endpoint, grouping)
#   plugins/observability/mc/export_node.ex (the observability.exportTraces node)
#   plugins/observability/ui/ResourceMonitorPage.qml
#   apps/server-ex/lib/hal_c2/traces.ex (accept/1 hands client spans to the exporters)
#   apps/server-ex/lib/hal_c2/plugins.ex (export_traces/1, trace_export_status/0)
#   apps/server-ex/lib/hal_c2/plugins/migration.ex (the upgrade move)
#   docs/user/observability.md
#   features/mc/platform/diagnostics.feature (the forwarding the core used to do)
#   features/settings/diagnostics.feature (the export endpoints a user used to set)

@plugin-observability
Feature: Observability plugin
  Monitoring your own HAL-C2: the trace spans clients send the MC are exported
  to the user's own OTLP collector, and a resource monitor page shows live CPU
  and memory for everything the MC runs. HAL-C2 sends no product telemetry to
  its maintainers; data only goes where the user points it.

  Background:
    Given an MC with the observability plugin installed

  Rule: Traces go only to the user's own collector

    # Upstream #36863: independent requests no longer share one trace for the lifetime of the socket.
    @backlog @mc @priority-low
    Scenario: Each WebSocket request has its own trace
      Given the MC exports traces to the user's collector
      When a client makes two independent requests over one WebSocket
      Then the collector shows two separate traces with each request's work under it

    @mc
    Scenario: Client spans are exported to the configured collector
      Given a collector the traces endpoint points at
      And the observability plugin is on
      When client spans arrive
      Then the collector receives them with the export headers
      And the MC reports trace export on, at that collector without its credentials

    @mc
    Scenario: With no endpoint set, spans stay local
      Given the observability plugin is on with no endpoints
      When client spans arrive
      Then the MC records the spans in its trace file
      And the MC reports trace export off

    @mc
    Scenario: With the plugin off, spans are recorded and sent nowhere
      Given a collector the traces endpoint points at
      And the observability plugin is off
      When client spans arrive
      Then the MC records the spans in its trace file
      And the collector receives nothing

    @mc
    Scenario: A collector that refuses spans makes the client hear its export failed
      Given a collector that refuses spans
      And the observability plugin is on
      When client spans arrive
      Then the client is told its export failed

    @mc
    Scenario: An endpoint that is not an address is refused when saving
      Given the observability plugin is on
      When the user saves a traces endpoint of "not an address"
      Then the save is refused, saying to give an http or https address

    # The MC's own spans and metrics are not produced for export yet; only client spans are.
    @backlog @mc @priority-low
    Scenario: The MC sends its own spans and metrics to a configured collector
      Given collectors the traces and metrics endpoints point at
      And the observability plugin is on
      When a turn runs and the MC's metrics are sampled
      Then the collectors receive the MC's spans and metrics

    @backlog @mc @priority-low
    Scenario: Exported log records are not duplicated onto spans
      Given a collector the logs endpoint points at
      And the observability plugin is on
      When the MC writes log records during a traced operation
      Then the records are exported once
      And the same messages are not also copied onto the span

    @backlog @mc @priority-low
    Scenario: The MC sends its log records to a configured logs endpoint
      Given a collector the logs endpoint points at
      And the observability plugin is on
      When the MC writes log records
      Then the collector receives them with the export headers

    # Upstream #38091: a collector that refused a batch lost a minute of logs or traces without a word
    # anywhere.
    @backlog @mc @priority-low
    Scenario: Telemetry exports that fail are counted
      Given collectors the logs and metrics endpoints point at
      And the observability plugin is on
      When the logs collector answers 503
      Then the metrics collector receives a count of the failed log exports, naming the signal and 503
      And an export that succeeds is not counted

    # The standard OpenTelemetry switch turns export off without losing the local trace file.
    @mc @priority-low
    Scenario Outline: The standard telemetry switch stops the export
      Given a collector the traces endpoint points at
      And the observability plugin is on
      And tracing is enabled on the MC
      And the MC's environment sets the standard telemetry switch to "<value>"
      When client spans arrive
      Then the collector receives nothing
      And the spans are still written to the MC's trace file

      Examples:
        | value |
        | true  |
        | TRUE  |

    @mc @priority-low
    Scenario: A standard telemetry switch that is not true is warned about and leaves export on
      Given a collector the traces endpoint points at
      And the observability plugin is on
      And the MC's environment sets the standard telemetry switch to "1"
      When the MC starts
      Then the MC warns that the switch's value is not recognised
      And client spans are still exported to the collector

  Rule: A flow can export the traces it built

    @mc
    Scenario: The export traces node posts to the address it is given, spaces and all
      Given a collector the traces endpoint points at
      And the observability plugin is on
      And a flow feeding a trace payload to an export traces node addressed to that collector, with spaces around the address
      When the user runs that flow
      Then the collector receives the flow's payload

    @mc
    Scenario: An export traces node with no collector anywhere fails its run saying so
      Given the observability plugin is on with no endpoints
      And a flow feeding a trace payload to an export traces node with no address
      When the user runs that flow
      Then the run fails, saying there is no collector to export to

  Rule: Nobody loses export on upgrade, and nobody gains it unasked

    @mc
    Scenario: Endpoints the core settings held move to the plugin, which turns on
      Given the settings the core kept name a collector for traces
      When the MC scans its plugins
      Then the observability plugin runs with that endpoint as its own
      And the core settings no longer hold the endpoints
      And client spans are exported to the collector

    @mc
    Scenario: Endpoints nobody set leave the plugin off
      Given the settings the core kept name no collector
      When the MC scans its plugins
      Then the observability plugin is off
      And the core settings no longer hold the endpoints

    # Upstream #29786: the collector addresses were read by decoding the whole settings
    # file, so a retired "token" streaming mode still on disk dropped them. The move
    # reads the document as it is, so an older value elsewhere must not lose them.
    @mc @priority-low
    Scenario: A settings file with a value from an older version keeps its collector
      Given the settings the core kept name a collector for traces
      And settings.json still sets the response streaming mode to the retired "token"
      When the MC scans its plugins
      Then the observability plugin runs with that endpoint as its own

    @mc
    Scenario: Settings the plugin already has are never overwritten by the move
      Given the settings the core kept name a collector for traces
      And the observability plugin already has a traces endpoint of its own
      When the MC scans its plugins
      Then the plugin keeps its own endpoint

  Rule: The resource monitor is the plugin's page

    @mc
    Scenario: The plugin groups the MC's processes by what they are for
      Given the observability plugin is on
      When the user opens the plugin's resource monitor
      Then processes are grouped as server, provider and terminal

    # Proved by plugins/observability/test/tst_ResourceMonitorPage.qml until a runner
    # opens plugin pages itself.
    @desktop @mobile @backlog-desktop @backlog-mobile
    Scenario: The resource monitor page shows the groups and where traces go
      Given the observability plugin is on
      When the user opens the resource monitor page
      Then each group shows its processes with their CPU and memory
      And the page says traces are only recorded locally, or names their collector

    # Proved by plugins/observability/test/tst_ResourceMonitorPage.qml, as above.
    @desktop @mobile @backlog-desktop @backlog-mobile
    Scenario: The resource monitor page charts CPU and memory over the chosen window
      Given the observability plugin is on
      And the MC was not sampled for part of the past 5 minutes
      When the user opens the resource monitor page and chooses the past 5 minutes
      Then CPU and memory are each charted over those 5 minutes
      And the part that was not sampled is left empty and read out as "Not sampled"

    @backlog @mc @desktop
    Scenario: The user sets where traces, metrics and logs are exported
      Given the user opens the observability plugin's settings
      When the user changes the logs endpoint and saves
      Then only the logs endpoint is saved for that environment
      And typing a field back to its saved value leaves nothing to save

    @mc @desktop @backlog-desktop
    Scenario Outline: Testing an export endpoint says whether it answers
      Given the traces endpoint is <endpoint>
      When the user tests it
      Then the test reads <result>

      Examples:
        | endpoint                                | result                       |
        | a collector that accepts the export     | Connected, with its latency  |
        | a collector that refuses with 401       | Rejected, with 401           |
        | a host that nothing listens on          | Unreachable                  |
        | a collector that does not answer in 5 s | Timed out                    |

    @mc
    Scenario: Testing an export endpoint sends its credentials only to its own endpoint
      Given the logs endpoint sends export headers
      When the user tests another URL for logs
      Then the test sends no export headers and follows no redirect
      And the test's own request is not exported as a trace

    # Upstream #39067: a slow test of a mistyped address kept the corrected one from being tested.
    @backlog @desktop @priority-low
    Scenario: A corrected endpoint can be tested while the earlier test still runs
      Given a test of the traces endpoint "http://collector.old:4318" has not been answered yet
      When the user changes the endpoint to "http://collector.new:4318" and tests it
      Then the new endpoint is tested at once
      And the late answer of the earlier test does not replace the new endpoint's result
