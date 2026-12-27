# Observability

Observability is an MC plugin (see [Plugins](plugins.md)) for monitoring your
own HAL-C2: a resource monitor, and export of trace spans to an OpenTelemetry
collector of your own.

HAL-C2 sends no product telemetry to its maintainers, and this plugin is the
only part of HAL-C2 that sends anything of the kind anywhere: your traces go
only to the endpoints you set in its settings, with only the headers you set.
With the plugin off, absent, or its endpoints empty, nothing is sent anywhere.
The MC recording spans in its local trace file for Diagnostics is separate and
stays on the machine either way.

## Start

Put the `observability` folder from this repository's `plugins/` into your MC's
`plugins` folder. With the MC running, select **Look for plugins** beside the
machine's name in **Settings › Plugins**, then turn Observability on there.

If an older HAL-C2 kept OTLP endpoints in its own settings, they move into this
plugin's settings when the MC first finds the plugin installed, and the plugin
turns itself on with them, so export carries on across the upgrade. If you
never set an endpoint, nothing is turned on for you.

## Exporting traces

In **Settings › Plugins › Observability**, set the **OTLP traces endpoint** to
your collector's traces address, such as `http://localhost:4318/v1/traces`.
The spans clients send the MC are then posted there as OTLP JSON. If your
collector wants a key or other headers, put them in **Export headers** as
`name=value` pairs joined by commas; they are sent only to your endpoints.

To stop the export without touching these settings, start the MC with
`OTEL_SDK_DISABLED=true` in its environment, the switch OpenTelemetry programs
share. Spans are still written to the local trace file.

The metrics and logs endpoints are there for when the MC produces those
signals; today only traces are exported, and the resource monitor page says so.

A flow can export a payload of its own with the **Export traces (OTLP)** node,
to the same traces endpoint or an address the node names.

## The resource monitor

The plugin's **Resource monitor** page shows live CPU and memory for
everything the MC runs, grouped as server, providers and terminals, each group
collapsible, with charts of CPU and memory over the window you pick. It samples
while the page is open, so time it was closed shows as gaps, and it says where
traces go. Settings › Diagnostics keeps its own summary of
the same sampling, with the plugin or without it. The terminal client cannot
show plugin pages yet, so its resource monitor section still reads the MC's
sampling directly.
