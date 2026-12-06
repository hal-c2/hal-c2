defmodule HalC2.Flows.Overrides do
  @moduledoc """
  The algebra of a plugin's flow and a user's changes to it. Pure: no stream, no
  process.

  A plugin ships a flow as a *base*: nodes and edges with ids its author chose and
  keeps across versions (`base/1` reads the shipped JSON). Enabling the plugin
  materialises the base as a *graph* (`materialise/1`) whose nodes and edges carry
  `origin: "plugin"`. The user then edits the graph as any other flow; each edit to a
  plugin node names what it changed in the node's `overrides` (`"config.<key>"` for
  a config key, `"label"`, `"position"`), and removing a plugin node or edge hides it instead of deleting it, so
  the next version of the plugin does not bring it back. Nodes and edges the user adds
  are `origin: "user"` and are theirs alone.

  When the plugin updates, `rebase/2` takes the new base and puts the user's values
  back for every key in `overrides`. Nothing else of the old graph is kept, so a
  rebase onto the same base changes nothing, and a reset (`reset/1`, `reset_nodes/3`)
  is a rebase with the overrides forgotten.

  A rebase can leave what the new base no longer fits: a node the user changed that
  the update dropped or gave another type, which stays in the graph as it was, or a
  wire of the user's that makes a loop with the plugin's. A wire, the plugin's too, can
  also join a port its node type no longer has, or ports whose types no longer fit.
  `conflicts/3`, asked of the rebased graph, names them; a flow with conflicts is held
  until the user resets or removes them. Held is a function of the graph and its base,
  so recomputing it after any edit is what lets the flow run again.

  A graph is `%{nodes: %{id => flowNode}, edges: %{id => flowEdge}}`, each entity in
  its wire shape (`packages/contracts/src/flow.ts`), without `flowId`.
  """

  @typedoc "A flowNode or flowEdge as it goes on the wire, with string keys."
  @type entity :: %{optional(String.t()) => term()}
  @type graph :: %{nodes: %{String.t() => entity()}, edges: %{String.t() => entity()}}
  @type conflict ::
          {:removed, node_id :: String.t()}
          | {:retyped, node_id :: String.t()}
          | {:port, edge_id :: String.t()}
          | {:type, edge_id :: String.t()}
          | {:loop, edge_id :: String.t()}

  alias HalC2.Flows.Graph

  @fields ["label", "position"]

  @doc "The name a changed config key goes by in a node's `overrides`."
  @spec config_key(String.t()) :: String.t()
  def config_key(key), do: "config." <> key

  @doc "An empty graph."
  @spec empty() :: graph()
  def empty, do: %{nodes: %{}, edges: %{}}

  @doc """
  The base of a shipped flow file: `{"nodes": [{id, type, label?, config?, position?}],
  "edges": [{id?, from: {nodeId, port}, to: {nodeId, port}}]}`. An edge without an id
  is named after its ends. Refuses a file whose ids repeat, whose edges name a node it
  does not have, join the same ports twice or make a loop (`HalC2.Flows.Graph`), as
  the core refuses those edits. Whether its ports are there and their types fit
  depends on the node types running, so `conflicts/3` asks that of the graph.
  """
  @spec base(map()) :: {:ok, graph()} | {:error, String.t()}
  def base(%{} = flow) do
    with {:ok, nodes} <- base_nodes(Map.get(flow, "nodes", [])),
         {:ok, edges} <- base_edges(Map.get(flow, "edges", []), nodes) do
      sound(%{nodes: nodes, edges: edges})
    end
  end

  def base(_), do: {:error, "A flow is an object with nodes and edges."}

  defp base_nodes(nodes) when is_list(nodes) do
    Enum.reduce_while(nodes, {:ok, %{}}, fn node, {:ok, acc} ->
      case node do
        %{"id" => id, "type" => type} when is_binary(id) and id != "" and is_binary(type) ->
          cond do
            Map.has_key?(acc, id) ->
              {:halt, {:error, "Node #{id} is in the flow twice."}}

            not (is_binary(node["label"]) or is_nil(node["label"])) ->
              {:halt, {:error, "Node #{id}'s label is text."}}

            true ->
              {:cont, {:ok, Map.put(acc, id, base_node(node))}}
          end

        _ ->
          {:halt, {:error, "Each node needs an id and a type."}}
      end
    end)
  end

  defp base_nodes(_), do: {:error, "nodes is a list."}

  defp base_node(node) do
    %{
      "id" => node["id"],
      "type" => node["type"],
      "label" => node["label"],
      "config" => if(is_map(node["config"]), do: node["config"], else: %{}),
      "position" => position(node["position"])
    }
  end

  defp position(%{"x" => x, "y" => y}) when is_number(x) and is_number(y),
    do: %{"x" => x, "y" => y}

  defp position(_), do: %{"x" => 0, "y" => 0}

  defp base_edges(edges, nodes) when is_list(edges) do
    Enum.reduce_while(edges, {:ok, %{}}, fn edge, {:ok, acc} ->
      with %{"from" => from, "to" => to} <- edge,
           {:ok, from} <- end_of(from, nodes),
           {:ok, to} <- end_of(to, nodes) do
        id = edge["id"] || "#{from["nodeId"]}.#{from["port"]}->#{to["nodeId"]}.#{to["port"]}"

        if Map.has_key?(acc, id),
          do: {:halt, {:error, "Edge #{id} is in the flow twice."}},
          else: {:cont, {:ok, Map.put(acc, id, %{"id" => id, "from" => from, "to" => to})}}
      else
        {:error, _} = error -> {:halt, error}
        _ -> {:halt, {:error, "Each edge needs a from and a to."}}
      end
    end)
  end

  defp base_edges(_, _), do: {:error, "edges is a list."}

  defp sound(graph) do
    case {Graph.doubled(graph), Graph.stuck(graph)} do
      {[{from, to} | _], _} ->
        {:error,
         "Two edges join #{from["nodeId"]}.#{from["port"]} to #{to["nodeId"]}.#{to["port"]}."}

      {[], [_ | _] = stuck} ->
        {:error, "Its edges make a loop, so #{Enum.join(stuck, ", ")} could never run."}

      {[], []} ->
        {:ok, graph}
    end
  end

  defp end_of(%{"nodeId" => node, "port" => port}, nodes)
       when is_binary(node) and is_binary(port) do
    if Map.has_key?(nodes, node),
      do: {:ok, %{"nodeId" => node, "port" => port}},
      else: {:error, "An edge names node #{node}, which the flow does not have."}
  end

  defp end_of(_, _), do: {:error, "An edge end is {nodeId, port}."}

  @doc "The graph a base starts as: every node and edge the plugin's, nothing changed."
  @spec materialise(graph()) :: graph()
  def materialise(%{nodes: nodes, edges: edges}) do
    %{
      nodes: Map.new(nodes, fn {id, node} -> {id, plugin_node(node)} end),
      edges: Map.new(edges, fn {id, edge} -> {id, plugin_edge(edge)} end)
    }
  end

  defp plugin_node(node) do
    node
    |> Map.delete("base")
    |> Map.merge(%{"origin" => "plugin", "overrides" => [], "hidden" => false})
    |> Map.put_new("collapsed", false)
  end

  defp plugin_edge(edge), do: Map.merge(edge, %{"origin" => "plugin", "hidden" => false})

  # --- edits ---------------------------------------------------------------------------

  @doc """
  Adds a node of the user's. `node` is `{id, type, label?, config?, position?}`.
  """
  @spec add_node(graph(), map()) :: graph()
  def add_node(graph, %{"id" => id}) when is_map_key(graph.nodes, id), do: graph

  def add_node(graph, %{"id" => id} = node) do
    node =
      node
      |> base_node()
      |> Map.merge(%{"origin" => "user", "overrides" => [], "hidden" => false})
      |> Map.put("collapsed", node["collapsed"] == true)

    put_in(graph, [:nodes, id], node)
  end

  @doc """
  Changes a visible node: `changes` may give a partial `"config"` (a `nil` value
  clears that key), a `"label"`, a `"position"` and `"collapsed"`. On a plugin node
  each key it changes joins `overrides`; `collapsed` is how the user looks at it and
  never one.
  """
  @spec update_node(graph(), String.t(), map()) :: graph()
  def update_node(graph, id, changes) do
    case visible_node(graph, id) do
      nil ->
        graph

      node ->
        config = Map.get(changes, "config", %{})

        new_config =
          Enum.reduce(config, node["config"], fn
            {key, nil}, acc -> Map.delete(acc, key)
            {key, value}, acc -> Map.put(acc, key, value)
          end)

        fields = Map.take(changes, @fields)
        keys = Enum.map(Map.keys(config), &config_key/1) ++ Map.keys(fields)

        next =
          node
          |> Map.merge(fields)
          |> Map.put("config", new_config)
          |> Map.merge(Map.take(changes, ["collapsed"]))

        put_in(graph, [:nodes, id], record(node, next, keys))
    end
  end

  @doc """
  `next` after the user changed `keys` of `node`: on a plugin's node the keys join its
  overrides and the plugin's value of each newly overridden one joins `"base"` (the
  ghost the editor shows beside the user's). A key the plugin had no value for has no
  ghost; `"base"` is left out when empty. A node of the user's comes back as it is.
  """
  @spec record(map(), map(), [String.t()]) :: map()
  def record(%{"origin" => "plugin"} = node, next, keys) do
    overrides = node["overrides"] || []
    fresh = Enum.reject(keys, &(&1 in overrides))
    base = Map.merge(Map.get(node, "base", %{}), base_of(node, fresh))

    next
    |> Map.put("overrides", Enum.sort(Enum.uniq(overrides ++ keys)))
    |> put_base(base)
  end

  def record(_node, next, _keys), do: next

  @doc """
  The plugin's values of `overrides` on `base_node`, keyed like the overrides
  (`"config.<key>"`, `"label"`, `"position"`); a key the plugin has no value for is
  left out.
  """
  @spec base_of(map(), [String.t()]) :: map()
  def base_of(base_node, overrides) do
    for key <- overrides,
        {:ok, value} <- [base_value(base_node, key)],
        into: %{},
        do: {key, value}
  end

  defp base_value(node, "config." <> key), do: Map.fetch(node["config"] || %{}, key)
  defp base_value(node, field) when field in @fields, do: Map.fetch(node, field)
  defp base_value(_node, _key), do: :error

  defp put_base(node, base) when base == %{}, do: Map.delete(node, "base")
  defp put_base(node, base), do: Map.put(node, "base", base)

  @doc """
  Removes nodes and every edge that touches them. A plugin node or edge is hidden, so
  an update of the plugin does not bring it back; the user's are deleted.
  """
  @spec remove_nodes(graph(), [String.t()]) :: graph()
  def remove_nodes(graph, ids) do
    ids = MapSet.new(ids)

    nodes =
      Enum.flat_map(graph.nodes, fn {id, node} ->
        cond do
          not MapSet.member?(ids, id) -> [{id, node}]
          node["origin"] == "plugin" -> [{id, Map.put(node, "hidden", true)}]
          true -> []
        end
      end)

    touching =
      for {id, edge} <- graph.edges,
          MapSet.member?(ids, edge["from"]["nodeId"]) or MapSet.member?(ids, edge["to"]["nodeId"]),
          do: id

    %{graph | nodes: Map.new(nodes)} |> disconnect(touching)
  end

  @doc """
  Joins two visible nodes with an edge of the user's, unless a visible edge already
  joins those ports. Whether the ports exist, their types agree and no loop comes of
  it is the caller's to check against the node types (`HalC2.Flows.Graph`).
  """
  @spec connect(graph(), String.t(), map(), map()) :: {:ok, graph()} | {:error, :node | :exists}
  def connect(graph, id, _from, _to) when is_map_key(graph.edges, id), do: {:error, :exists}

  def connect(graph, id, %{"nodeId" => a} = from, %{"nodeId" => b} = to) do
    edge = %{"id" => id, "from" => from, "to" => to, "origin" => "user", "hidden" => false}

    cond do
      !(visible_node(graph, a) && visible_node(graph, b)) -> {:error, :node}
      Enum.any?(visible_edges(graph), &(ends(&1) == ends(edge))) -> {:error, :exists}
      true -> {:ok, put_in(graph, [:edges, id], edge)}
    end
  end

  @doc "Removes edges: the plugin's are hidden, the user's deleted."
  @spec disconnect(graph(), [String.t()]) :: graph()
  def disconnect(graph, ids) do
    edges =
      Enum.reduce(ids, graph.edges, fn id, edges ->
        case edges do
          %{^id => %{"origin" => "plugin"} = edge} ->
            Map.put(edges, id, %{edge | "hidden" => true})

          %{^id => _} ->
            Map.delete(edges, id)

          _ ->
            edges
        end
      end)

    %{graph | edges: edges}
  end

  defp visible_edges(graph), do: for({_, %{"hidden" => false} = e} <- graph.edges, do: e)

  defp ends(edge), do: {edge["from"], edge["to"]}

  # No two edges join the same ports (`HalC2.Flows.Graph`): where the plugin ships a
  # wire the user already drew, the user's stands for both and the plugin's is hidden,
  # so an update that drops the plugin's keeps the user's, and removing the user's
  # removes the wire.
  defp single_wires(graph) do
    drawn = for {_, %{"origin" => "user"} = e} <- graph.edges, into: MapSet.new(), do: ends(e)

    edges =
      Map.new(graph.edges, fn {id, e} ->
        if e["origin"] == "plugin" and MapSet.member?(drawn, ends(e)),
          do: {id, %{e | "hidden" => true}},
          else: {id, e}
      end)

    %{graph | edges: edges}
  end

  defp visible_node(graph, id) do
    case graph.nodes do
      %{^id => %{"hidden" => false} = node} -> node
      _ -> nil
    end
  end

  # --- rebase and reset ----------------------------------------------------------------

  @doc """
  The graph on a new base: the base's nodes and edges with the user's values put back
  for every key in a node's `overrides`, what the user hid still hidden, and the user's
  own nodes and edges as they were.

  A plugin node the new base dropped goes with it unless the user changed it or wired
  a node of theirs to it; then it stays as it was, for `conflicts/3` to name. A node
  the base gave another type stays as it was if the user changed it, and takes the
  base otherwise.
  """
  @spec rebase(graph(), graph()) :: graph()
  def rebase(graph, base) do
    kept =
      for {id, node} <- graph.nodes,
          node["origin"] == "plugin",
          not Map.has_key?(base.nodes, id),
          cared?(graph, id, node),
          into: %{},
          do: {id, node}

    plugin_nodes =
      Map.new(base.nodes, fn {id, base_node} ->
        {id, rebase_node(Map.get(graph.nodes, id), base_node)}
      end)

    user_nodes = for {id, %{"origin" => "user"} = node} <- graph.nodes, into: %{}, do: {id, node}
    nodes = user_nodes |> Map.merge(kept) |> Map.merge(plugin_nodes)

    plugin_edges =
      Map.new(base.edges, fn {id, edge} ->
        hidden =
          match?(%{^id => %{"origin" => "plugin", "hidden" => true}}, graph.edges) or
            hidden?(nodes, edge["from"]["nodeId"]) or hidden?(nodes, edge["to"]["nodeId"])

        {id, edge |> plugin_edge() |> Map.put("hidden", hidden)}
      end)

    # A kept node keeps the plugin edges between it and what is still there.
    kept_edges =
      for {id, %{"origin" => "plugin"} = edge} <- graph.edges,
          not Map.has_key?(base.edges, id),
          Map.has_key?(kept, edge["from"]["nodeId"]) or Map.has_key?(kept, edge["to"]["nodeId"]),
          Map.has_key?(nodes, edge["from"]["nodeId"]) and
            Map.has_key?(nodes, edge["to"]["nodeId"]),
          into: %{},
          do: {id, edge}

    user_edges = for {id, %{"origin" => "user"} = edge} <- graph.edges, into: %{}, do: {id, edge}

    edges = user_edges |> Map.merge(kept_edges) |> Map.merge(plugin_edges)
    single_wires(%{nodes: nodes, edges: edges})
  end

  defp cared?(_graph, _id, %{"hidden" => true}), do: false

  defp cared?(graph, id, node) do
    node["overrides"] != [] or
      Enum.any?(graph.edges, fn {_, edge} ->
        edge["origin"] == "user" and
          (edge["from"]["nodeId"] == id or edge["to"]["nodeId"] == id)
      end)
  end

  defp hidden?(nodes, id), do: match?(%{^id => %{"hidden" => true}}, nodes)

  defp rebase_node(nil, base_node), do: plugin_node(base_node)

  defp rebase_node(%{"type" => type} = node, %{"type" => base_type} = base_node)
       when type != base_type do
    if node["overrides"] == [],
      do: Map.merge(plugin_node(base_node), Map.take(node, ["hidden", "collapsed"])),
      else: node
  end

  defp rebase_node(node, base_node) do
    overrides = node["overrides"]

    config =
      Enum.reduce(overrides, base_node["config"], fn
        "config." <> key, acc ->
          if Map.has_key?(node["config"], key),
            do: Map.put(acc, key, node["config"][key]),
            else: Map.delete(acc, key)

        _field, acc ->
          acc
      end)

    base_node
    |> plugin_node()
    |> Map.merge(Map.take(node, Enum.filter(overrides, &(&1 in @fields))))
    |> Map.merge(%{
      "config" => config,
      "overrides" => overrides,
      "hidden" => node["hidden"],
      "collapsed" => node["collapsed"]
    })
    |> put_base(base_of(base_node, overrides))
  end

  @doc "The plugin's flow as it ships: every change and every node of the user's gone."
  @spec reset(graph()) :: graph()
  def reset(base), do: materialise(base)

  @doc """
  Puts nodes back as the base ships them: their overrides forgotten, shown again with
  the plugin's edges between them and what is visible. A node of the plugin's the base
  no longer has goes, with every edge that touched it. Nodes of the user's are left
  alone.
  """
  @spec reset_nodes(graph(), graph(), [String.t()]) :: graph()
  def reset_nodes(graph, base, ids) do
    ids = ids |> Enum.filter(&match?(%{"origin" => "plugin"}, graph.nodes[&1])) |> MapSet.new()

    {nodes, gone} =
      Enum.reduce(ids, {graph.nodes, []}, fn id, {nodes, gone} ->
        case base.nodes do
          %{^id => base_node} ->
            collapsed = nodes[id]["collapsed"]
            {Map.put(nodes, id, %{plugin_node(base_node) | "collapsed" => collapsed}), gone}

          _ ->
            {Map.delete(nodes, id), [id | gone]}
        end
      end)

    edges =
      graph.edges
      |> Enum.reject(fn {_, e} -> e["from"]["nodeId"] in gone or e["to"]["nodeId"] in gone end)
      |> Map.new()

    edges =
      Enum.reduce(base.edges, edges, fn {id, edge}, edges ->
        touches =
          MapSet.member?(ids, edge["from"]["nodeId"]) or MapSet.member?(ids, edge["to"]["nodeId"])

        if touches and not hidden?(nodes, edge["from"]["nodeId"]) and
             not hidden?(nodes, edge["to"]["nodeId"]),
           do: Map.put(edges, id, plugin_edge(edge)),
           else: edges
      end)

    single_wires(%{nodes: nodes, edges: edges})
  end

  @doc """
  What in the graph its base no longer fits, in a stable order: a changed node the
  base dropped (`:removed`) or gave another type (`:retyped`), an edge on a port its
  node does not have (`:port`) or joining ports whose types do not fit (`:type`), as
  `spec_of` (a node type's spec, or nil) says, and an edge of the user's on a loop
  (`:loop`), whose nodes could never run. Without `spec_of` ports are not checked.
  Hidden nodes and edges never conflict.
  """
  @spec conflicts(graph(), graph(), (String.t() -> map() | nil) | nil) :: [conflict()]
  def conflicts(graph, base, spec_of \\ nil) do
    nodes =
      for {id, %{"origin" => "plugin", "hidden" => false} = node} <- Enum.sort(graph.nodes),
          reason = node_conflict(node, base.nodes[id]),
          do: {reason, id}

    shown = %{graph | edges: Map.new(visible_edges(graph), &{&1["id"], &1})}

    edges =
      for {id, %{"hidden" => false} = edge} <- Enum.sort(graph.edges),
          reason = edge_conflict(shown, edge, spec_of),
          do: {reason, id}

    nodes ++ edges
  end

  defp edge_conflict(graph, edge, spec_of) do
    problem = spec_of && Graph.edge_problem(graph, edge, spec_of)

    cond do
      problem in [:node, :port] -> :port
      problem == :type -> :type
      edge["origin"] == "user" and on_loop?(graph, edge) -> :loop
      true -> nil
    end
  end

  defp on_loop?(graph, %{"from" => from, "to" => to}),
    do: Graph.reaches?(graph, to["nodeId"], from["nodeId"])

  defp node_conflict(_node, nil), do: :removed
  defp node_conflict(%{"type" => t}, %{"type" => t}), do: nil
  defp node_conflict(_node, _base), do: :retyped

  @doc "Says what a conflict is in words for the flow's held reason."
  @spec describe(conflict(), graph()) :: String.t()
  def describe({:removed, id}, graph),
    do:
      "The plugin's update no longer has #{name(graph, id)}, which you changed or wired. Reset it or remove it."

  def describe({:retyped, id}, graph),
    do:
      "The plugin's update made #{name(graph, id)} a different kind of node. Reset it to take the plugin's."

  def describe({:port, id}, graph),
    do: wire(graph, id) <> " joins a port its node does not have. Remove the wire."

  def describe({:type, id}, graph),
    do: wire(graph, id) <> " joins ports whose types do not fit. Remove the wire."

  def describe({:loop, id}, graph),
    do: wire(graph, id) <> " makes a loop with the plugin's wires. Remove the wire."

  defp wire(graph, id) do
    edge = graph.edges[id]
    owner = if edge["origin"] == "plugin", do: "The plugin's wire", else: "The wire"
    "#{owner} from #{name(graph, edge["from"]["nodeId"])} to #{name(graph, edge["to"]["nodeId"])}"
  end

  defp name(graph, id) do
    case graph.nodes[id] do
      %{"label" => label} when is_binary(label) and label != "" -> "“#{label}”"
      %{"type" => type} -> "the #{type} node #{id}"
      _ -> "node #{id}"
    end
  end
end
