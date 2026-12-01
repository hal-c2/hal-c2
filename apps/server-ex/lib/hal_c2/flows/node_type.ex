defmodule HalC2.Flows.NodeType do
  @moduledoc """
  One kind of node a flow can hold (`HalC2.Flows.NodeTypes`).

  `spec/0` is what `flow.nodeTypes` sends (`FlowNodeTypeSpec`): the type's name, its
  role, its typed input and output ports and its settings. `run/3` does the node's
  one thing in the run's own process, given its inputs by port id and its settings,
  and answers its outputs by port id. A source answers from `ctx.trigger`, what started
  the run.

  `ctx` carries `flow_id`, `run_id`, `node_id`, `owner` (the flow's `FlowOwner`:
  `%{"type" => "user"}`, or a plugin's with its `"pluginId"`), `trigger`, `thread`
  (a function a node calls with the thread it started) and `waiting`, a function a
  node calls when it starts waiting on something outside the MC (an agent's turn, a
  person), so the run shows it waiting rather than working.
  """

  @callback spec() :: map
  @callback run(inputs :: map, config :: map, ctx :: map) :: {:ok, map} | {:error, String.t()}

  @doc "An input port; `optional` ones may be left unconnected."
  def input(id, label, type, optional \\ false),
    do: %{"id" => id, "label" => label, "type" => type, "optional" => optional}

  @doc "An output port."
  def output(id, label, type), do: %{"id" => id, "label" => label, "type" => type}

  @doc "A setting, as a plugin's settings field (`PluginSettingField`)."
  def setting(key, label, type, extra \\ %{}),
    do: Map.merge(%{"key" => key, "label" => label, "type" => type}, extra)

  @doc "A spec with what every core node type leaves empty filled in."
  def spec(fields) do
    Map.merge(
      %{
        "pluginId" => nil,
        "inputs" => [],
        "outputs" => [],
        "config" => [],
        "permissions" => []
      },
      fields
    )
  end

  @doc "A text setting, or `default` when it is missing or blank."
  def text(config, key, default \\ nil) do
    case config[key] do
      value when is_binary(value) and value != "" -> value
      _ -> default
    end
  end

  @doc "A value as the text a person reads: text as it is, anything else as JSON."
  def to_text(nil), do: ""
  def to_text(value) when is_binary(value), do: value
  def to_text(value) when is_number(value) or is_boolean(value), do: to_string(value)
  def to_text(value), do: JSON.encode!(value)
end
