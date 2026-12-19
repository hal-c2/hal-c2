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
  changes, and `HalC2.Flows.boot/0` as flows start; `prune/1`, called from both, deletes
  the flows of a plugin that is gone.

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
    for flow <- Flows.list(), do: settle(flow, shipped[flow["id"]])
    :ok
  end

  @doc """
  Works out the flow `flow_id`'s hold again: `HalC2.Flows.transact/2` calls it after an
  edit of a held flow, so removing the wire or node a hold names lets the flow run.
  """
  def settle(flow_id) when is_binary(flow_id) do
    case Flows.get(flow_id) do
      nil -> :ok
      flow -> settle(flow, HalC2.Plugins.shipped_flow(flow_id))
    end
  end

  defp settle(flow, shipped) do
    hold = hold(flow, shipped)

    if hold != flow["held"] do
      # Another write (a grant, a refresh) may have set the same hold since `flow` was read.
      Streams.transact(Flows.index(), :flow, fn state ->
        case StreamState.get(state, "flow")[flow["id"]] do
          nil -> {[], :ok}
          %{"held" => ^hold} -> {[], :ok}
          now -> {[{"flow", flow["id"], Patch.diff(now, Map.put(now, "held", hold))}], :ok}
        end
      end)

      if flow["enabled"], do: Live.rearm(flow["id"])
    end

    :ok
  end

  @doc """
  Deletes the flows of the plugins that are no longer on this MC; `installed` are the
  ids of those that are, running or not. A copy the user duplicated is theirs and stays.
  """
  def prune(installed) do
    for %{"owner" => %{"type" => "plugin", "pluginId" => plugin}, "id" => id} <- Flows.list(),
        plugin not in installed,
        do: Flows.drop(id)

    :ok
  end

  # A shipped flow the MC has not got yet starts as the plugin ships it, turned off; one
  # it has from another revision is rebased onto this one. The flow takes the revision
  # only once its graph is written, so a write the store refuses is tried again on the
  # next refresh: a new flow starts without one, and a rebase onto nothing is the
  # plugin's flow as it ships.
  defp materialise(%{id: id} = shipped) do
    owner = %{
      "type" => "plugin",
      "pluginId" => shipped.plugin_id,
      "flowId" => shipped.flow_id,
      "revision" => shipped.revision
    }

    case Flows.get(id) do
      %{"owner" => %{"revision" => revision}} when revision == shipped.revision ->
        :ok

      flow ->
        with {:ok, flow} <-
               if(flow, do: {:ok, flow}, else: create(shipped, %{owner | "revision" => nil})),
             {:ok, _} <- write(id, &Overrides.rebase(&1, shipped.base)) do
          Streams.transact(Flows.index(), :flow, fn state ->
            now = StreamState.get(state, "flow")[id] || flow
            next = %{now | "owner" => owner, "updatedAt" => Entities.now()}

            # A plugin that comes to not keep its triggers' values sets that on a flow
            # whose user never chose.
            next =
              if Map.get(shipped, :keep_trigger_values, true) or
                   Map.has_key?(now, "keepTriggerValues"),
                 do: next,
                 else: Map.put(next, "keepTriggerValues", false)

            case Patch.diff(now, next) do
              :unchanged -> {[], :ok}
              patch -> {[{"flow", id, patch}], :ok}
            end
          end)
        end
    end
  end

  defp create(%{id: id} = shipped, owner) do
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

    # Absent, as the plugin shipped before it said, its runs keep them.
    flow =
      if Map.get(shipped, :keep_trigger_values, true),
        do: flow,
        else: Map.put(flow, "keepTriggerValues", false)

    Streams.transact(Flows.index(), :flow, fn _ ->
      {[{"flow", id, Patch.diff(nil, flow)}], {:ok, flow}}
    end)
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

    conflicts =
      if shipped, do: Overrides.conflicts(graph, shipped.base, &NodeTypes.spec/1), else: []

    cond do
      missing ->
        %{
          "code" => "nodeTypeMissing",
          "reason" =>
            HalC2.Plugins.why_missing(missing) ||
              "There is no node type #{missing} on this MC: its plugin is off or gone."
        }

      conflicts != [] ->
        conflict_hold(hd(conflicts), graph)

      true ->
        Flows.grant_hold(state)
    end
  end

  # A node's conflict names the node, so the editor can offer to reset it.
  defp conflict_hold({kind, id} = conflict, graph) do
    hold = %{"code" => "overrideConflict", "reason" => Overrides.describe(conflict, graph)}
    if kind in [:removed, :retyped], do: Map.put(hold, "nodeId", id), else: hold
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

  @doc """
  `flow.reset`: puts a plugin's flow back as the plugin ships it, whether its runs keep
  their triggers' values with it.
  """
  def reset(%{"flowId" => flow_id}) do
    with {:ok, shipped} <- shipped(flow_id) do
      write(flow_id, fn _graph -> Overrides.reset(shipped.base) end)
      Flows.set_keep_trigger_values(flow_id, Map.get(shipped, :keep_trigger_values, true))
      refresh()
      {:ok, %{}}
    end
  end

  def reset(_input), do: {:error, "flowId is required."}

  @doc """
  The visible nodes of the flow `flow_id`, by id, as the user left them: each with its
  `origin`, `overrides` and, where it has one, `base`.
  """
  def nodes(flow_id) do
    case Flows.get(flow_id) do
      nil ->
        Flows.not_found(flow_id)

      _flow ->
        nodes = StreamState.get(Streams.state(Flows.stream_id(flow_id)), "flowNode")
        {:ok, for({id, %{"hidden" => false} = node} <- nodes, into: %{}, do: {id, node})}
    end
  end

  @doc """
  Edits a plugin's flow `flow_id` the way the user does on its canvas, in one write,
  for a page of the plugin's own that shows the same nodes (the planner's actions in
  its settings). `edits` are taken in order:

    * `{:reset, ids}` puts nodes back as the plugin ships them (`Overrides.reset_nodes/3`)
    * `{:update, id, %{"label" => ..., "config" => partial}}` changes a visible node;
      only the keys whose value differs are the user's changes (`Overrides.update_node/3`)
    * `{:add, %{"id", "type", "label", "config"}}` adds a node of the user's under the
      lowest one, or does nothing when a node has the id
    * `{:remove, ids}` removes nodes (`Overrides.remove_nodes/2`)

  `edits` may instead be a function of the visible nodes as the write finds them (as
  `nodes/1` gives them) answering the edits, or `{:error, reason}` to write nothing: an
  edit that depends on what the user changed, decided in the same write, so a canvas
  edit landing just before it is seen.
  """
  def edit(flow_id, edits) when is_list(edits), do: edit(flow_id, fn _nodes -> edits end)

  def edit(flow_id, fun) when is_function(fun, 1) do
    with {:ok, shipped} <- shipped(flow_id) do
      Flows.transact(flow_id, fn state ->
        graph = full_graph(state)
        visible = for {id, %{"hidden" => false} = node} <- graph.nodes, into: %{}, do: {id, node}

        with edits when is_list(edits) <- fun.(visible),
             {:ok, next} <- edited(graph, shipped.base, edits) do
          {changes(graph, next, flow_id), {:ok, %{}}}
        else
          error -> {[], error}
        end
      end)
    end
  end

  defp edited(graph, base, edits) do
    Enum.reduce_while(edits, {:ok, graph}, fn edit, {:ok, graph} ->
      case edited_by(graph, base, edit) do
        {:ok, graph} -> {:cont, {:ok, graph}}
        error -> {:halt, error}
      end
    end)
  end

  defp edited_by(graph, base, {:reset, ids}), do: {:ok, Overrides.reset_nodes(graph, base, ids)}
  defp edited_by(graph, _base, {:remove, ids}), do: {:ok, Overrides.remove_nodes(graph, ids)}

  defp edited_by(graph, _base, {:update, id, changes}) do
    case graph.nodes[id] do
      %{"hidden" => false} = node ->
        config =
          for {key, value} <- Map.get(changes, "config", %{}),
              Map.get(node["config"], key) != value,
              into: %{},
              do: {key, value}

        changes =
          changes
          |> Map.take(["label"])
          |> Map.reject(fn {key, value} -> node[key] == value end)
          |> then(&if(config == %{}, do: &1, else: Map.put(&1, "config", config)))

        next = Overrides.update_node(graph, id, changes)

        with :ok <- NodeTypes.validate(node["type"], next.nodes[id]["config"]),
             do: {:ok, next}

      _ ->
        {:error, %{"_tag" => "FlowNotFound", "message" => "There is no node #{id} in the flow."}}
    end
  end

  defp edited_by(graph, _base, {:add, %{"id" => _, "type" => type} = node}) do
    lowest =
      for({_, %{"hidden" => false, "position" => %{"y" => y}}} <- graph.nodes, do: y)
      |> Enum.max(fn -> -160 end)

    node =
      node
      |> Map.take(~w(id type label config))
      |> Map.put("position", %{"x" => 0, "y" => lowest + 160})

    with :ok <- NodeTypes.validate(type, node["config"] || %{}),
         do: {:ok, Overrides.add_node(graph, node)}
  end

  # The plugin's flow `flow_id` as its plugin ships it now.
  defp shipped(flow_id) do
    case Flows.get(flow_id) do
      nil ->
        Flows.not_found(flow_id)

      %{"owner" => %{"type" => "plugin", "pluginId" => plugin}} = flow ->
        case HalC2.Plugins.shipped_flow(flow_id) do
          nil ->
            {:error,
             %{
               "_tag" => "FlowHeld",
               "message" => "The plugin #{plugin} is off, so its flow cannot be put back now.",
               "hold" => hold(flow, nil)
             }}

          shipped ->
            {:ok, shipped}
        end

      _ ->
        {:error, "Only a plugin's flow can be put back as the plugin ships it."}
    end
  end

  @doc """
  `flow.duplicate`: a copy of the flow as it shows, turned off and the user's, so a
  plugin's update never touches it. What the user hid is left out; whether its runs
  keep their triggers' values is not.
  """
  def duplicate(%{"flowId" => flow_id, "name" => name}) do
    with %{} = flow <- Flows.get(flow_id) || Flows.not_found(flow_id),
         {:ok, copy} <- Flows.create(name) do
      if not Flows.keeps_trigger_values?(flow),
        do: Flows.set_keep_trigger_values(copy["id"], false)

      graph = Flows.graph(Streams.state(Flows.stream_id(flow_id)))
      mine = &Map.merge(&1, %{"origin" => "user", "hidden" => false})

      write(copy["id"], fn _ ->
        %{
          nodes:
            Map.new(graph.nodes, fn {id, n} ->
              {id, mine.(n) |> Map.put("overrides", []) |> Map.delete("base")}
            end),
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
