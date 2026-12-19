defmodule HalC2.Flows.Rpc do
  @moduledoc """
  The `flow.*` RPC methods (`packages/contracts/src/flow.ts`) on `HalC2.Flows`.
  Refusals are `FlowNotFound`, `FlowNodeTypeUnknown`, `FlowEdgeRefused` and `FlowHeld`;
  input that is not the contract's shape is a plain error.
  """

  alias HalC2.Flows

  @doc "Answers `flow.<method>` with `input`."
  def handle(method, input) when is_map(input), do: method |> call(input) |> reply()
  def handle(_method, _input), do: {:error, "The request is an object."}

  defp call("nodeTypes", _), do: {:ok, %{"nodeTypes" => Flows.NodeTypes.specs()}}

  defp call("create", %{"name" => name}),
    do: with({:ok, flow} <- Flows.create(name), do: {:ok, %{"flowId" => flow["id"]}})

  defp call("rename", %{"flowId" => id, "name" => name}), do: flow_id(Flows.rename(id, name), id)
  defp call("delete", %{"flowId" => id}), do: flow_id(Flows.delete(id), id)

  defp call("setEnabled", %{"flowId" => id, "enabled" => enabled}),
    do: flow_id(Flows.set_enabled(id, enabled), id)

  defp call("setKeepTriggerValues", %{"flowId" => id, "keepTriggerValues" => keep}),
    do: flow_id(Flows.set_keep_trigger_values(id, keep), id)

  defp call("node.add", input),
    do: with({:ok, node} <- Flows.add_node(input), do: {:ok, %{"nodeId" => node["id"]}})

  defp call("node.update", input), do: ack(Flows.update_node(input))
  defp call("node.move", input), do: ack(Flows.move_nodes(input))
  defp call("node.remove", input), do: ack(Flows.remove_nodes(input))

  defp call("edge.connect", input),
    do: with({:ok, edge} <- Flows.connect(input), do: {:ok, %{"edgeId" => edge["id"]}})

  defp call("edge.disconnect", input), do: ack(Flows.disconnect(input))
  defp call("grant", input), do: ack(Flows.grant(input))
  defp call("revoke", input), do: ack(Flows.revoke(input))
  defp call("runNow", input), do: Flows.run_now(input)
  defp call("run.cancel", input), do: ack(Flows.cancel_run(input))
  defp call("run.decide", input), do: ack(Flows.decide_run(input))
  defp call("run.value", input), do: Flows.run_value(input)
  defp call("mermaid", %{"flowId" => id}), do: Flows.mermaid(id)
  defp call("node.reset", input), do: Flows.Shipped.reset_nodes(input)
  defp call("reset", input), do: Flows.Shipped.reset(input)
  defp call("duplicate", input), do: Flows.Shipped.duplicate(input)

  defp call(method, _input),
    do: {:error, "flow.#{method} is not served by this MC, or its input is not its shape."}

  # `FlowIdResult`: the flow the call changed.
  defp flow_id({:ok, _}, id), do: {:ok, %{"flowId" => id}}
  defp flow_id(other, _id), do: other

  # `FlowAck`.
  defp ack({:ok, _}), do: {:ok, %{}}
  defp ack(other), do: other

  defp reply({:ok, _} = ok), do: ok
  defp reply({:error, _} = error), do: error
end
