defmodule HalC2.Flows.Graph do
  @moduledoc """
  A flow's nodes and edges as plain data, and the rules every edit keeps: no edge
  names a node or port that is not there, no edge joins ports whose types differ
  (`any` takes and gives anything), no edges form a loop, and an input has at most
  one edge. `HalC2.Flows` decides each edit here inside the flow's stream, and
  `HalC2.Flows.Run` walks `order/1`.

  A graph is `%{nodes: %{id => flowNode}, edges: %{id => flowEdge}}`, the entities as
  the stream holds them; `spec_of` answers a node type's spec (`"inputs"`, `"outputs"`,
  each `%{"id", "type"}`), or nil for a type the MC does not know.
  """

  @type graph :: %{nodes: %{String.t() => map}, edges: %{String.t() => map}}
  @type reason :: :node | :port | :type | :cycle

  def new(nodes \\ %{}, edges \\ %{}), do: %{nodes: nodes, edges: edges}

  @doc """
  Whether an edge from `from` to `to` (each `%{"nodeId", "port"}`) may be added:
  `:ok`, or the first rule it breaks. An edge already on `to` does not count, since
  connecting replaces it (`connect/4`).
  """
  @spec check(graph, map, map, (String.t() -> map | nil)) :: :ok | {:error, reason}
  def check(graph, from, to, spec_of) do
    with {:ok, out} <- port(graph, from, "outputs", spec_of),
         {:ok, in_} <- port(graph, to, "inputs", spec_of),
         :ok <- types(out["type"], in_["type"]) do
      rest = drop_into(graph, to)
      if reaches?(rest, to["nodeId"], from["nodeId"]), do: {:error, :cycle}, else: :ok
    end
  end

  defp port(graph, %{"nodeId" => id, "port" => port}, side, spec_of)
       when is_binary(id) and is_binary(port) do
    with %{"type" => type} <- graph.nodes[id] || {:error, :node},
         %{} = spec <- spec_of.(type) || {:error, :port},
         %{} = found <- Enum.find(spec[side], &(&1["id"] == port)) || {:error, :port} do
      {:ok, found}
    end
  end

  defp port(_graph, _ref, _side, _spec_of), do: {:error, :node}

  @doc "Whether a value of type `out` may travel into an input of type `in`."
  def fits?(out, in_), do: out == in_ or out == "any" or in_ == "any"

  defp types(out, in_), do: if(fits?(out, in_), do: :ok, else: {:error, :type})

  @doc """
  Adds `edge` once `check/4` allows it: `{:ok, graph, replaced}`, where `replaced`
  holds the ids of the edge it took the input from (none or one).
  """
  def connect(graph, edge, spec_of) do
    with :ok <- check(graph, edge["from"], edge["to"], spec_of) do
      replaced = for {id, e} <- graph.edges, same_port?(e["to"], edge["to"]), do: id
      rest = drop_into(graph, edge["to"])
      {:ok, %{rest | edges: Map.put(rest.edges, edge["id"], edge)}, replaced}
    end
  end

  defp drop_into(graph, to),
    do: %{graph | edges: Map.reject(graph.edges, fn {_, e} -> same_port?(e["to"], to) end)}

  defp same_port?(a, b), do: a["nodeId"] == b["nodeId"] and a["port"] == b["port"]

  @doc "Removes nodes and every edge that touches them: `{graph, removed_edge_ids}`."
  def remove_nodes(graph, ids) do
    ids = MapSet.new(ids)

    {gone, kept} =
      Enum.split_with(graph.edges, fn {_, e} ->
        MapSet.member?(ids, e["from"]["nodeId"]) or MapSet.member?(ids, e["to"]["nodeId"])
      end)

    nodes = Map.reject(graph.nodes, fn {id, _} -> MapSet.member?(ids, id) end)
    {%{nodes: nodes, edges: Map.new(kept)}, Enum.map(gone, &elem(&1, 0))}
  end

  @doc "The edges into node `id`."
  def inputs(graph, id), do: for({_, e} <- graph.edges, e["to"]["nodeId"] == id, do: e)

  @doc """
  The node ids so each comes after every node that feeds it; among nodes free at the
  same time, the one placed higher, then further left, comes first, so a run walks a
  drawing as it reads.
  """
  def order(graph) do
    indegree =
      Enum.reduce(graph.edges, Map.new(graph.nodes, fn {id, _} -> {id, 0} end), fn {_, e}, acc ->
        Map.update(acc, e["to"]["nodeId"], 1, &(&1 + 1))
      end)

    walk(graph, indegree, [])
  end

  defp walk(graph, indegree, acc) do
    case indegree |> Enum.filter(fn {_, n} -> n == 0 end) |> Enum.map(&elem(&1, 0)) do
      [] ->
        Enum.reverse(acc)

      free ->
        id = Enum.min_by(free, &place(graph.nodes[&1]))

        indegree =
          Enum.reduce(graph.edges, Map.delete(indegree, id), fn {_, e}, acc ->
            if e["from"]["nodeId"] == id and Map.has_key?(acc, e["to"]["nodeId"]),
              do: Map.update!(acc, e["to"]["nodeId"], &(&1 - 1)),
              else: acc
          end)

        walk(graph, indegree, [id | acc])
    end
  end

  defp place(node),
    do: {node["position"]["y"] || 0, node["position"]["x"] || 0, node["id"]}

  @doc "Whether following edges from node `a` reaches node `b` (`a` reaches itself)."
  def reaches?(graph, a, b), do: reach(graph, [a], MapSet.new()) |> MapSet.member?(b)

  defp reach(_graph, [], seen), do: seen

  defp reach(graph, [id | rest], seen) do
    if MapSet.member?(seen, id) do
      reach(graph, rest, seen)
    else
      next = for {_, e} <- graph.edges, e["from"]["nodeId"] == id, do: e["to"]["nodeId"]
      reach(graph, next ++ rest, MapSet.put(seen, id))
    end
  end

  @doc """
  The rules broken in `graph`, for the property tests and a flow read back from disk:
  edges to missing nodes or ports, edges whose types do not fit, inputs with two
  edges, and loops. Empty when the graph is sound.
  """
  def problems(graph, spec_of) do
    edges =
      for {id, e} <- graph.edges,
          problem = edge_problem(graph, e, spec_of),
          do: {id, problem}

    doubled =
      graph.edges
      |> Enum.group_by(fn {_, e} -> {e["to"]["nodeId"], e["to"]["port"]} end)
      |> Enum.filter(fn {_, es} -> length(es) > 1 end)
      |> Enum.map(fn {port, _} -> {:doubled, port} end)

    loop = if length(order(graph)) < map_size(graph.nodes), do: [:cycle], else: []
    edges ++ doubled ++ loop
  end

  defp edge_problem(graph, e, spec_of) do
    with {:ok, out} <- port(graph, e["from"], "outputs", spec_of),
         {:ok, in_} <- port(graph, e["to"], "inputs", spec_of),
         :ok <- types(out["type"], in_["type"]) do
      nil
    else
      {:error, reason} -> reason
    end
  end
end
