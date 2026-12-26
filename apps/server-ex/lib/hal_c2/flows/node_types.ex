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
    Nodes.GitHub,
    Nodes.Turn,
    Nodes.Page,
    Nodes.McpTool,
    Nodes.Alert,
    Nodes.ToolAnswer,
    Nodes.Template,
    Nodes.AgentRun,
    Nodes.AgentSend,
    Nodes.SlackPost,
    Nodes.GitHubComment,
    Nodes.PageWrite,
    Nodes.ImageGenerate,
    Nodes.TopicPublish,
    Nodes.StateRead,
    Nodes.StateWrite,
    Nodes.Setting,
    Nodes.Proposal,
    Nodes.ForEach,
    Nodes.Lock,
    Nodes.Filter,
    Nodes.AwsBilling
  ]

  @doc "Every node type's module, the core's first."
  def modules, do: @core ++ Application.get_env(:hal_c2, :flow_node_types, [])

  @doc """
  Every node type's spec, as `flow.nodeTypes` sends them: these modules', then the
  running plugins' (`HalC2.Plugins.node_types/0`).
  """
  def specs,
    do: Enum.map(modules(), & &1.spec()) ++ Enum.map(HalC2.Plugins.node_types(), & &1.spec)

  @doc "The module of `type`, or nil; a plugin's node type has none here."
  def module(type), do: Enum.find(modules(), &(&1.spec()["type"] == type))

  @doc "Whether `type` takes some of its outputs' branches only (`c:HalC2.Flows.NodeType.branches?/0`)."
  def branches?(type) do
    module = module(type) || plugin_module(type)
    module != nil and function_exported?(module, :branches?, 0) and module.branches?()
  end

  @doc """
  The output ports of `type` that cannot carry what the node read
  (`c:HalC2.Flows.NodeType.own_outputs/0`): none for a type that does not say, or one a
  plugin's sandbox runs, whose code is not here to say it.
  """
  def own_outputs(type) do
    module = module(type) || plugin_module(type)

    if module != nil and function_exported?(module, :own_outputs, 0),
      do: module.own_outputs(),
      else: []
  end

  defp plugin_module(type) when is_binary(type) do
    case HalC2.Plugins.node_type(type) do
      %{module: module} when is_atom(module) and not is_nil(module) -> module
      _ -> nil
    end
  end

  defp plugin_module(_type), do: nil

  @doc "The spec of `type`, or nil."
  def spec(type) do
    case module(type) do
      nil -> plugin_spec(type)
      module -> module.spec()
    end
  end

  defp plugin_spec(type) when is_binary(type) do
    case HalC2.Plugins.node_type(type) do
      %{spec: spec} -> spec
      nil -> nil
    end
  end

  defp plugin_spec(_type), do: nil

  @doc """
  Whether settings may be saved on a node of `type`
  (`HalC2.Flows.NodeType.validate/1`); a type with no rule of its own — a
  plugin's, whose code this module does not hold — allows them.
  """
  def validate(type, config) do
    case module(type) do
      nil ->
        :ok

      module ->
        if function_exported?(module, :validate, 1), do: module.validate(config), else: :ok
    end
  end

  @doc "What a trigger of `type` reads its `outputs` again by (`HalC2.Flows.NodeType.ref/1`)."
  def ref(type, outputs) do
    module = module(type)
    if module && function_exported?(module, :ref, 1), do: module.ref(outputs)
  end

  @doc """
  A trigger of `type`'s outputs read again by `ref` (`HalC2.Flows.NodeType.reread/2`),
  or `{:error, why}` for a type that cannot.
  """
  def reread(type, ref, config) do
    module = module(type)

    if module && function_exported?(module, :reread, 2),
      do: module.reread(ref, config),
      else: {:error, "A #{type} trigger cannot read its values again."}
  end

  @doc """
  What a node of `type` answered for `inputs`, worked out again
  (`c:HalC2.Flows.NodeType.recompute/2`), or `{:error, why}` for a type that cannot, a
  plugin's among them.
  """
  def recompute(type, inputs, config) do
    module = module(type)

    if module && function_exported?(module, :recompute, 2),
      do: module.recompute(inputs, config),
      else: {:error, "A #{type} node cannot work out its outputs again."}
  end

  @doc """
  Runs node type `type` (`HalC2.Flows.NodeType.run/3`): one of these modules in the
  caller, or a running plugin's through `HalC2.Plugins.run_node/4`.
  """
  def run(type, inputs, config, ctx) do
    case module(type) do
      nil -> HalC2.Plugins.run_node(type, inputs, config, ctx)
      module -> module.run(inputs, config, ctx)
    end
  end
end
