defmodule HalC2Plugins.Observability.ExportNode do
  @moduledoc """
  The `observability.exportTraces` node: posts its `payload` input as OTLP JSON
  to a collector of the user's, so a flow can export traces it built or heard.
  Its address is its `url` config, or the plugin's OTLP traces endpoint setting
  when the config is empty; with neither it answers an error rather than
  sending nothing quietly. The export headers setting never reaches a node
  (it is secret, and a run keeps what its nodes hand on), so a collector that
  needs a key in a header is reached through the plugin's own export, not a flow.
  """

  alias HalC2Plugins.Observability.Exporter

  def spec do
    %{
      "type" => "exportTraces",
      "label" => "Export traces (OTLP)",
      "description" =>
        "Posts a trace payload as OTLP JSON to your collector (the plugin's traces endpoint, or the address given).",
      "category" => "effect",
      "role" => "sink",
      "pluginId" => nil,
      "inputs" => [%{"id" => "payload", "label" => "Payload", "type" => "event"}],
      "outputs" => [],
      "config" => [
        %{
          "key" => "url",
          "label" => "Collector address (empty uses the plugin's traces endpoint)",
          "type" => "text"
        }
      ],
      "permissions" => ["observability:export"]
    }
  end

  def run(inputs, config, _ctx) do
    with {:ok, url} <- address(config),
         :ok <- Exporter.post(url, %{}, inputs["payload"] || %{}),
         do: {:ok, %{}}
  end

  defp address(config) do
    url =
      case config["url"] do
        value when is_binary(value) and value != "" -> value
        _ -> plugin_endpoint()
      end

    settings = %{"otlpTracesUrl" => url}

    case Exporter.endpoint_for(settings, "traces") do
      nil ->
        {:error,
         "No collector to export to: give the node an address, or set the observability plugin's OTLP traces endpoint."}

      endpoint ->
        {:ok, endpoint}
    end
  end

  # The plugin's own traces endpoint, as a flow's `setting` node would read it.
  defp plugin_endpoint do
    case HalC2.Plugins.setting("observability", "otlpTracesUrl") do
      {:ok, value} when is_binary(value) -> value
      _ -> ""
    end
  end
end
