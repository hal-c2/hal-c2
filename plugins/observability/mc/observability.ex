defmodule HalC2Plugins.Observability do
  @moduledoc """
  Monitoring your own HAL-C2: exports the trace spans clients send this MC to
  the OTLP collector named in this plugin's settings, and answers the Resource
  monitor page from the MC's resource sampler (`HalC2.Plugins.Host` diagnostics,
  grouped by `HalC2Plugins.Observability.Exporter.groups/1`).

  HAL-C2 sends no product telemetry to its maintainers. What this plugin sends
  goes only to the endpoints the user sets here, with the export headers they
  set; an endpoint left empty exports nothing, and with the plugin off or
  absent the MC sends nothing anywhere (its local trace file and Diagnostics
  are core and carry on without it). Only traces have a producer today (client
  spans); the metrics and logs endpoints are kept and reported as configured
  until the MC produces those signals.

  Its process holds nothing but its settings: exporting runs in the caller
  (`export_traces/2` reads the settings the host hands it), and the page's
  calls read the sampler as they come. Nothing is kept on disk.

  OpenTelemetry's own switch, `OTEL_SDK_DISABLED`, is read as the plugin starts: while
  it is true, client spans are exported nowhere, whatever the settings say.
  """
  use GenServer
  @behaviour HalC2.Plugins.Extension

  require Logger

  alias HalC2.Plugins.Host
  alias HalC2Plugins.Observability.{ExportNode, Exporter}

  @id "observability"

  # Whether the standard switch turned export off, read by every export in its caller.
  @switched_off {__MODULE__, :switched_off}

  # The history windows the page offers, held to what the sampler keeps.
  @windows %{
    "5m" => {5 * 60_000, 5_000},
    "15m" => {15 * 60_000, 15_000},
    "30m" => {30 * 60_000, 30_000},
    "1h" => {60 * 60_000, 60_000}
  }

  @impl HalC2.Plugins.Extension
  def start_link(settings), do: GenServer.start_link(__MODULE__, settings, name: __MODULE__)

  @impl HalC2.Plugins.Extension
  def settings_changed(pid, settings, _old), do: GenServer.call(pid, {:settings, settings})

  @impl HalC2.Plugins.Extension
  def validate_settings(settings), do: Exporter.validate(settings)

  @impl HalC2.Plugins.Extension
  def node_types, do: [ExportNode]

  # --- export -----------------------------------------------------------------------

  @impl HalC2.Plugins.Extension
  def export_traces(payload, %{settings: settings}) do
    case Exporter.endpoint_for(exporting(settings), "traces") do
      nil ->
        :ok

      url ->
        case Exporter.headers(settings) do
          {:ok, headers} -> Exporter.post(url, headers, payload)
          :error -> {:error, "The export headers do not read as name=value pairs."}
        end
    end
  end

  def export_traces(_payload, _context), do: :ok

  @impl HalC2.Plugins.Extension
  def trace_export_status(%{settings: settings}), do: Exporter.status(exporting(settings))
  def trace_export_status(_context), do: nil

  # The settings exports go by: none while the standard switch, or the machine's policy,
  # turns them off.
  defp exporting(settings) do
    if :persistent_term.get(@switched_off, false) or refusal() != nil, do: %{}, else: settings
  end

  defp refusal, do: HalC2.ManagedPolicy.Limits.switched_off("telemetry")

  # --- the page ---------------------------------------------------------------------

  @impl HalC2.Plugins.Extension
  def call("live", _input, _context), do: GenServer.call(__MODULE__, :live)

  def call("history", %{"window" => window}, _context) when is_binary(window),
    do: GenServer.call(__MODULE__, {:history, window})

  def call("history", _input, _context), do: GenServer.call(__MODULE__, {:history, "15m"})

  def call("status", _input, context), do: {:ok, status(context.settings)}

  # The user asked, so the standard switch does not stop it: nothing of theirs is in it.
  # A machine's policy does.
  def call("test", %{"signal" => signal} = input, context) do
    if message = refusal(),
      do: {:error, message},
      else: Exporter.test(context.settings, signal, input["url"])
  end

  def call(method, _input, _context), do: {:error, "observability has no method #{method}."}

  # What the page shows of the export: each signal's redacted endpoint and whether
  # it is on, and whether the MC records traces locally at all.
  defp status(settings) do
    traces =
      case Host.trace_diagnostics(@id) do
        {:ok, diagnostics} -> diagnostics
        _ -> %{}
      end

    %{
      "export" => Exporter.status(exporting(settings)),
      "recordCount" => traces["recordCount"],
      "failureCount" => traces["failureCount"],
      "windows" => Map.keys(@windows)
    }
  end

  # --- server -------------------------------------------------------------------------

  @impl GenServer
  def init(settings) do
    switch = Exporter.switch(System.get_env("OTEL_SDK_DISABLED"))

    if switch == :unknown,
      do:
        Logger.warning(
          "The value of OTEL_SDK_DISABLED is not recognised, so traces are still exported. Only true turns export off."
        )

    :persistent_term.put(@switched_off, switch == :off)
    {:ok, %{settings: settings}}
  end

  @impl GenServer
  def handle_call({:settings, settings}, _from, state),
    do: {:reply, :ok, %{state | settings: settings}}

  # A fresh sample, grouped: opening the page is what asks the sampler to
  # sample, and each of its refreshes takes the sample it shows.
  def handle_call(:live, _from, state) do
    reply =
      with {:ok, %{"snapshot" => snapshot}} <- Host.retry_resources(@id) do
        {:ok, view(snapshot, state.settings)}
      end

    {:reply, reply, state}
  end

  def handle_call({:history, window}, _from, state) do
    reply =
      case @windows[window] do
        {window_ms, bucket_ms} -> Host.resource_history(@id, window_ms, bucket_ms)
        nil -> {:error, "The resource history offers #{Map.keys(@windows) |> Enum.join(", ")}."}
      end

    {:reply, reply, state}
  end

  defp view(snapshot, settings) do
    %{
      "readAt" => snapshot["readAt"],
      "sampleIntervalMs" => snapshot["sampleIntervalMs"],
      "groups" => Exporter.groups(snapshot),
      "attribution" => snapshot["attribution"],
      "power" => snapshot["power"],
      "export" => Exporter.status(exporting(settings))
    }
  end
end
