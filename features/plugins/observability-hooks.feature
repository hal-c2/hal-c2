# Sources:
#   apps/server-ex/lib/hal_c2/plugins/kinds.ex (export_traces/2, trace_export_status/1)
#   apps/server-ex/lib/hal_c2/plugins.ex (export_traces/1, trace_export_status/0)
#   apps/server-ex/lib/hal_c2/plugins/host.ex (resource_snapshot/1, resource_history/3, retry_resources/1, trace_diagnostics/1)
#   apps/server-ex/lib/hal_c2/plugins/package.ex (observability:export, diagnostics:read, migration)
#   apps/server-ex/lib/hal_c2/plugins/migration.ex
#   packages/contracts/src/plugin.ts (PluginPermissionId, PluginMigration)
#   plugins/observability (the plugin these hooks were added for)

Feature: Plugin observability hooks
  The MC hands the trace spans clients send it to running plugins the user
  granted `observability:export`, and lends its resource samples and trace
  diagnostics to plugins granted `diagnostics:read`. A package that took a
  core feature over declares which of the core's settings move into its own.
  Any plugin can use these; the observability plugin is the first.

  @mc
  Scenario: A plugin that never asked for export is handed no spans
    Given a probe plugin that would export spans but asks for no permissions
    And a collector the probe would export to
    When client spans arrive
    Then the collector receives nothing

  @mc
  Scenario: Reading the MC's resources without asking for diagnostics is refused
    Given a probe plugin that would export spans but asks for no permissions
    When the probe reads the MC's resources
    Then it is refused for want of diagnostics:read

  @mc
  Scenario: A package may only migrate fields that are its own settings
    Given an MC with the observability plugin installed
    And a package whose migration names a field it has no setting for
    When the MC scans its plugins
    Then the package is listed with that problem
