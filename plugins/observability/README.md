# Observability

Monitor your own HAL-C2: a resource monitor page with live CPU and memory for
everything the MC runs, grouped by what it is for, and OTLP export of the trace
spans clients send the MC to a collector of your own.

HAL-C2 sends no product telemetry to its maintainers, and this plugin sends
data only where you point it: the OTLP endpoints in its settings. An endpoint
left empty exports nothing, and with the plugin off or absent the MC sends
nothing anywhere (it still records spans in its local trace file for
Diagnostics, which stays in core). `OTEL_SDK_DISABLED=true` in the MC's
environment turns the export off too.

Only traces have a producer today (the spans clients post to the MC). The
metrics and logs endpoints are kept in the settings and shown as configured
until the MC produces those signals. A flow node, `observability.exportTraces`,
posts a payload of a flow's to the same collector.

Its behaviour is written in
[features/settings/observability.feature](../../features/settings/observability.feature)
and [features/settings/resource-telemetry.feature](../../features/settings/resource-telemetry.feature);
how to use it is in [docs/user/observability.md](../../docs/user/observability.md).
