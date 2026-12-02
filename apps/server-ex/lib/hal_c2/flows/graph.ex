defmodule HalC2.Flows.Graph do
  @moduledoc """
  A flow's nodes and edges as plain data, and the rules every edit keeps: no edge
  names a node or port that is not there, no edge joins ports whose types differ
  (`any` takes and gives anything), no edges form a loop, and no two edges join the
  same ports. An input may have several edges (a schedule and a manual trigger both
  feeding one step); a run takes it from whichever completed (`HalC2.Flows.Run`).
  `HalC2.Flows` decides each edit here inside the flow's stream, and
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
  `:ok`, or the first rule it breaks.
  """
  @spec check(graph, map, map, (String.t() -> map | nil)) :: :ok | {:error, reason}
  def check(graph, from, to, spec_of) do
    with {:ok, out} <- port(graph, from, "outputs", spec_of),
         {:ok, in_} <- port(graph, to, "inputs", spec_of),
         :ok <- types(out["type"], in_["type"]) do
      if reaches?(graph, to["nodeId"], from["nodeId"]), do: {:error, :cycle}, else: :ok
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
  Adds `edge` once `check/4` allows it: `{:ok, graph, kept}`, where `kept` is `edge`,
  or the edge already joining the same ports, which stays as it is.
  """
  def connect(graph, edge, spec_of) do
    with :ok <- check(graph, edge["from"], edge["to"], spec_of) do
      case Enum.find(Map.values(graph.edges), &same_ports?(&1, edge)) do
        nil -> {:ok, %{graph | edges: Map.put(graph.edges, edge["id"], edge)}, edge}
        kept -> {:ok, graph, kept}
      end
    end
  end

  defp same_ports?(a, b), do: a["from"] == b["from"] and a["to"] == b["to"]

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
  drawing as it reads. An edge naming a node that is not there orders nothing.
  """
  def order(graph) do
    edges =
      for {_, e} <- graph.edges,
          Map.has_key?(graph.nodes, e["from"]["nodeId"]),
          Map.has_key?(graph.nodes, e["to"]["nodeId"]),
          do: e

    indegree =
      Enum.reduce(edges, Map.new(graph.nodes, fn {id, _} -> {id, 0} end), fn e, acc ->
        Map.update!(acc, e["to"]["nodeId"], &(&1 + 1))
      end)

    walk(graph, edges, indegree, [])
  end

  defp walk(graph, edges, indegree, acc) do
    case indegree |> Enum.filter(fn {_, n} -> n == 0 end) |> Enum.map(&elem(&1, 0)) do
      [] ->
        Enum.reverse(acc)

      free ->
        id = Enum.min_by(free, &place(graph.nodes[&1]))

        indegree =
          Enum.reduce(edges, Map.delete(indegree, id), fn e, acc ->
            if e["from"]["nodeId"] == id and Map.has_key?(acc, e["to"]["nodeId"]),
              do: Map.update!(acc, e["to"]["nodeId"], &(&1 - 1)),
              else: acc
          end)

        walk(graph, edges, indegree, [id | acc])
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
  edges to missing nodes or ports, edges whose types do not fit, two edges joining
  the same ports, and loops. Empty when the graph is sound.
  """
  def problems(graph, spec_of) do
    edges =
      for {id, e} <- graph.edges,
          problem = edge_problem(graph, e, spec_of),
          do: {id, problem}

    doubled = for ports <- doubled(graph), do: {:doubled, ports}
    loop = if stuck(graph) != [], do: [:cycle], else: []
    edges ++ doubled ++ loop
  end

  @doc "The `{from, to}` ports joined by more than one edge, in a stable order."
  def doubled(graph) do
    graph.edges
    |> Enum.group_by(fn {_, e} -> {e["from"], e["to"]} end)
    |> Enum.filter(fn {_, es} -> length(es) > 1 end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  @doc """
  The nodes a loop keeps from ever running: those on a loop and every node after one,
  sorted. Empty when the edges form no loop.
  """
  def stuck(graph) do
    ordered = MapSet.new(order(graph))
    graph.nodes |> Map.keys() |> Enum.reject(&MapSet.member?(ordered, &1)) |> Enum.sort()
  end

  @doc """
  The first rule edge `e` breaks on its own, or nil: `:node` or `:port` for an end that
  is not there, `:type` for ports whose types do not fit.
  """
  @spec edge_problem(graph, map, (String.t() -> map | nil)) :: reason | nil
  def edge_problem(graph, e, spec_of) do
    with {:ok, out} <- port(graph, e["from"], "outputs", spec_of),
         {:ok, in_} <- port(graph, e["to"], "inputs", spec_of),
         :ok <- types(out["type"], in_["type"]) do
      nil
    else
      {:error, reason} -> reason
    end
  end
end
