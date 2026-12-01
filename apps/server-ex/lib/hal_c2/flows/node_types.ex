defmodule HalC2.Flows.NodeTypes do
  @moduledoc """
  The node types this MC knows: the core's (`HalC2.Flows.Nodes.*`) and any more the
  app env's `:flow_node_types` lists (tests, and phase 2's plugin node types named
  `<pluginId>.<type>`). Each is a `HalC2.Flows.NodeType` module.
  """

  alias HalC2.Flows.Nodes

  @core [
    Nodes.Manual,
    Nodes.Schedule,
    Nodes.Slack,
    Nodes.McpTool,
    Nodes.ToolAnswer,
    Nodes.Template,
    Nodes.AgentRun,
    Nodes.SlackPost,
    Nodes.PageWrite,
    Nodes.ImageGenerate,
    Nodes.TopicPublish,
    Nodes.StateRead,
    Nodes.StateWrite,
    Nodes.AwsBilling
  ]

  @doc "Every node type's module, the core's first."
  def modules, do: @core ++ Application.get_env(:hal_c2, :flow_node_types, [])

  @doc "Every node type's spec, as `flow.nodeTypes` sends them."
  def specs, do: Enum.map(modules(), & &1.spec())

  @doc "The module of `type`, or nil."
  def module(type), do: Enum.find(modules(), &(&1.spec()["type"] == type))

  @doc "The spec of `type`, or nil."
  def spec(type) do
    case module(type) do
      nil -> nil
      module -> module.spec()
    end
  end
end
