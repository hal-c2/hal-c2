defmodule HalC2Plugins.Maintenance.RunDueNode do
  @moduledoc """
  The `maintenance.runDue` node: runs scheduled maintenance for every followed
  repository whose slot is due, keeping the plugin's per-repository slot tracking,
  open pull request hold and concurrency limit (`HalC2Plugins.Maintenance`).

  The shipped `maintenance` flow wires `trigger.schedule` into this node, so
  turning that flow on drives scheduled maintenance from the MC's central timer
  (`HalC2.ScheduledTasks`) and lets the user edit the schedule or attach extra
  steps on the canvas.
  """

  @behaviour HalC2.Flows.NodeType

  @impl true
  def spec do
    %{
      "type" => "runDue",
      "label" => "Run due maintenance",
      "description" =>
        "Starts scheduled maintenance runs for repositories whose slot is due, respecting per-repository slots, open maintenance pull requests and concurrency.",
      "category" => "effect",
      "role" => "step",
      "pluginId" => nil,
      "inputs" => [
        %{"id" => "event", "label" => "Trigger", "type" => "event", "optional" => true}
      ],
      "outputs" => [
        %{"id" => "started", "label" => "Started repositories", "type" => "list"},
        %{"id" => "count", "label" => "Started count", "type" => "number"}
      ],
      "config" => [],
      "permissions" => ["projects:read", "pullRequests:read", "threads:create"]
    }
  end

  @impl true
  def own_outputs, do: ["count"]

  @impl true
  def run(inputs, _config, _ctx) do
    event = if is_map(inputs["event"]), do: inputs["event"], else: %{}

    with {:ok, started} <- HalC2Plugins.Maintenance.run_due(event) do
      {:ok, %{"started" => started, "count" => length(started)}}
    end
  end
end
