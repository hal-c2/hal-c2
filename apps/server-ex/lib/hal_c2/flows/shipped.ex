defmodule HalC2.Flows.Shipped do
  @moduledoc """
  The flows plugins ship, as flows on this MC, and why a flow is held.

  A running plugin's `contributes.flows` are in `HalC2.Plugins.shipped_flows/0`, each
  with its base (`HalC2.Flows.Overrides.base/1`) and the plugin's revision. `refresh/0`
  makes each one the flow `plugin:<pluginId>:<flowId>` (turned off, owned by the
  plugin), rebases it onto the base when the revision moved, and works out every
  flow's hold: its plugin is off (`pluginOff`), a node's type is not offered
  (`nodeTypeMissing`), a change of the user's no longer fits the plugin's update
  (`overrideConflict`), or a node needs more than the user granted it (`awaitingGrant`,
  `HalC2.Flows.grant_hold/1`). `HalC2.Plugins` calls it when what the running plugins offer
  changes, and `HalC2.Flows.boot/0` as flows start.

  The user edits a plugin's flow as any other (`HalC2.Flows`), and the way back is here:
  `reset_nodes/1`, `reset/1`, and `duplicate/1`, a copy of their own.
  """

  alias HalC2.Flows
  alias HalC2.Flows.{Live, NodeTypes, Overrides}
  alias HalC2.Orchestration.Entities
  alias HalC2.{Patch, StreamState, Streams}

  @doc "The id of the flow plugin `plugin_id` ships as `flow_id`."
  def id(plugin_id, flow_id), do: "plugin:#{plugin_id}:#{flow_id}"

  @doc """
  Materialises and rebases the running plugins' flows, then settles every flow's hold.
  A flow whose hold changed while it is on is armed again (`HalC2.Flows.Live`).
  """
  def refresh do
    shipped = HalC2.Plugins.shipped_flows()
    Enum.each(shipped, &materialise/1)
    shipped = Map.new(shipped, &{&1.id, &1})

    for flow <- Flows.list() do
      hold = hold(flow, shipped[flow["id"]])

      if hold != flow["held"] do
        Streams.transact(Flows.index(), :flow, fn state ->
          case StreamState.get(state, "flow")[flow["id"]] do
            nil -> {[], :ok}
            now -> {[{"flow", flow["id"], Patch.diff(now, Map.put(now, "held", hold))}], :ok}
          end
        end)

        if flow["enabled"], do: Live.rearm(flow["id"])
      end
    end

    :ok
  end

  # A shipped flow the MC has not got yet starts as the plugin ships it, turned off; one
  # it has from another revision is rebased onto this one.
  defp materialise(%{id: id} = shipped) do
    owner = %{
      "type" => "plugin",
      "pluginId" => shipped.plugin_id,
      "flowId" => shipped.flow_id,
      "revision" => shipped.revision
    }

    case Flows.get(id) do
      nil ->
        at = Entities.now()

        flow = %{
          "id" => id,
          "name" => shipped.name,
          "enabled" => false,
          "concurrency" => 1,
          "owner" => owner,
          "held" => nil,
          "createdAt" => at,
          "updatedAt" => at
        }

        Streams.transact(Flows.index(), :flow, fn _ ->
          {[{"flow", id, Patch.diff(nil, flow)}], :ok}
        end)

        write(id, fn _graph -> Overrides.materialise(shipped.base) end)

      %{"owner" => %{"revision" => revision}} when revision == shipped.revision ->
        :ok

      flow ->
        write(id, &Overrides.rebase(&1, shipped.base))

        Streams.transact(Flows.index(), :flow, fn state ->
          now = StreamState.get(state, "flow")[id] || flow
          next = %{now | "owner" => owner, "updatedAt" => Entities.now()}
          {[{"flow", id, Patch.diff(now, next)}], :ok}
        end)
    end
  end

  # Why `flow` does not run, or nil. `shipped` is what its plugin ships now, or nil.
  defp hold(%{"owner" => %{"type" => "plugin", "pluginId" => plugin}}, nil),
    do: %{"code" => "pluginOff", "reason" => "The plugin #{plugin} that ships it is off."}

  defp hold(flow, shipped) do
    state = Streams.state(Flows.stream_id(flow["id"]))
    graph = full_graph(state)

    missing =
      graph.nodes
      |> Map.values()
      |> Enum.filter(&(not &1["hidden"]))
      |> Enum.map(& &1["type"])
      |> Enum.sort()
      |> Enum.find(&(NodeTypes.spec(&1) == nil))

    conflicts = if shipped, do: Overrides.conflicts(graph, shipped.base, &port?/3), else: []

    cond do
      missing ->
        %{
          "code" => "nodeTypeMissing",
          "reason" => "There is no node type #{missing} on this MC: its plugin is off or gone."
        }

      conflicts != [] ->
        %{"code" => "overrideConflict", "reason" => Overrides.describe(hd(conflicts), graph)}

      true ->
        Flows.grant_hold(state)
    end
  end

  defp port?(type, side, port) do
    case NodeTypes.spec(type) do
      nil -> false
      spec -> Enum.any?(spec[if(side == :in, do: "inputs", else: "outputs")], &(&1["id"] == port))
    end
  end

  # --- the way back ----------------------------------------------------------------------

  @doc "`flow.node.reset`: puts nodes of a plugin's flow back as the plugin ships them."
  def reset_nodes(%{"flowId" => flow_id, "nodeIds" => ids}) when is_list(ids) do
    with {:ok, shipped} <- shipped(flow_id) do
      write(flow_id, &Overrides.reset_nodes(&1, shipped.base, ids))
      refresh()
      {:ok, %{}}
    end
  end

  def reset_nodes(_input), do: {:error, "flowId and nodeIds are required."}

  @doc "`flow.reset`: puts a plugin's flow back as the plugin ships it."
  def reset(%{"flowId" => flow_id}) do
    with {:ok, shipped} <- shipped(flow_id) do
      write(flow_id, fn _graph -> Overrides.reset(shipped.base) end)
      refresh()
      {:ok, %{}}
    end
  end

  def reset(_input), do: {:error, "flowId is required."}

  # The plugin's flow `flow_id` as its plugin ships it now.
  defp shipped(flow_id) do
    case Flows.get(flow_id) do
      nil ->
        Flows.not_found(flow_id)

      %{"owner" => %{"type" => "plugin", "pluginId" => plugin}} ->
        case HalC2.Plugins.shipped_flow(flow_id) do
          nil -> {:error, "The plugin #{plugin} is off, so its flow cannot be put back now."}
          shipped -> {:ok, shipped}
        end

      _ ->
        {:error, "Only a plugin's flow can be put back as the plugin ships it."}
    end
  end

  @doc """
  `flow.duplicate`: a copy of the flow as it shows, turned off and the user's, so a
  plugin's update never touches it. What the user hid is left out.
  """
  def duplicate(%{"flowId" => flow_id, "name" => name}) do
    with %{} <- Flows.get(flow_id) || Flows.not_found(flow_id),
         {:ok, copy} <- Flows.create(name) do
      graph = Flows.graph(Streams.state(Flows.stream_id(flow_id)))
      mine = &Map.merge(&1, %{"origin" => "user", "hidden" => false})

      write(copy["id"], fn _ ->
        %{
          nodes:
            Map.new(graph.nodes, fn {id, n} -> {id, mine.(n) |> Map.put("overrides", [])} end),
          edges: Map.new(graph.edges, fn {id, e} -> {id, mine.(e)} end)
        }
      end)

      {:ok, %{"flowId" => copy["id"]}}
    end
  end

  def duplicate(_input), do: {:error, "flowId and name are required."}

  # --- the graph in the stream -----------------------------------------------------------

  @doc "The flow's nodes and edges, hidden ones too, as `HalC2.Flows.Overrides` takes them."
  def full_graph(state),
    do: %{nodes: StreamState.get(state, "flowNode"), edges: StreamState.get(state, "flowEdge")}

  @doc """
  Writes `fun.(graph)` over the flow's nodes and edges in its stream, as the patches
  between them, and arms the flow again if it is on.
  """
  def write(flow_id, fun) do
    Flows.transact(flow_id, fn state ->
      graph = full_graph(state)
      {changes(graph, fun.(graph), flow_id), {:ok, %{}}}
    end)
  end

  @doc "The patches that take the flow `flow_id`'s graph `from` to `to`."
  def changes(from, to, flow_id) do
    changes("flowNode", from.nodes, to.nodes, flow_id) ++
      changes("flowEdge", from.edges, to.edges, flow_id)
  end

  defp changes(kind, from, to, flow_id) do
    gone = for id <- Map.keys(from), not Map.has_key?(to, id), do: {kind, id, Patch.delete()}

    set =
      for {id, entity} <- Enum.sort(to),
          entity = Map.put(entity, "flowId", flow_id),
          entity != from[id],
          do: {kind, id, Patch.diff(from[id], entity)}

    gone ++ set
  end
end
