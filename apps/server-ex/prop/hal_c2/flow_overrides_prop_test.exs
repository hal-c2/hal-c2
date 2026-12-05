defmodule HalC2.FlowOverridesPropTest do
  @moduledoc """
  The laws of `HalC2.Flows.Overrides`, the algebra of a plugin's flow and the user's
  changes to it: a rebase onto the base the graph already has changes nothing, a reset
  forgets every change, and a value the user set survives any update of the plugin
  that keeps its node; and the patches `HalC2.Flows.Shipped` writes to the flow's stream
  take it to the graph the algebra gave. Neither holds state, so these are plain
  `forall`s over a base, a run of user edits and a second base.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Flows.Overrides

  @node_ids ~w(a b c d)
  @types ~w(t1 t2)
  @keys ~w(k1 label prompt)
  @ports ~w(in out)

  # --- generators ----------------------------------------------------------------------

  defp value, do: oneof([nil, integer(0, 3), elements(["", "x", "y"])])

  defp config, do: let(pairs <- list({elements(@keys), value()}), do: Map.new(pairs))

  defp position, do: let({x, y} <- {integer(0, 3), integer(0, 3)}, do: %{"x" => x, "y" => y})

  defp base do
    let {present, nodes, edges} <-
          {vector(length(@node_ids), boolean()),
           vector(
             length(@node_ids),
             {elements(@types), oneof([nil, elements(["A", "B"])]), config(), position()}
           ),
           resize(
             6,
             list({elements(@node_ids), elements(@ports), elements(@node_ids), elements(@ports)})
           )} do
      ids = for {id, true} <- Enum.zip(@node_ids, present), do: id

      nodes =
        for {id, {type, label, config, position}} <- Enum.zip(@node_ids, nodes), id in ids do
          %{
            "id" => id,
            "type" => type,
            "label" => label,
            "config" => config,
            "position" => position
          }
        end

      edges =
        for {a, pa, b, pb} <- edges, a in ids, b in ids, uniq: true do
          %{"from" => %{"nodeId" => a, "port" => pa}, "to" => %{"nodeId" => b, "port" => pb}}
        end

      # A shipped file whose edges make a loop is refused (`Overrides.base/1`), so a
      # base keeps only the edges that close none.
      {:ok, base} = Overrides.base(%{"nodes" => nodes, "edges" => without_loops(edges)})
      base
    end
  end

  defp without_loops(edges) do
    edges
    |> Enum.reduce([], fn %{"from" => %{"nodeId" => a}, "to" => %{"nodeId" => b}} = e, kept ->
      if reaches?(kept, b, a), do: kept, else: [e | kept]
    end)
    |> Enum.reverse()
  end

  # Whether following `edges` from node `a` reaches node `b`; `a` reaches itself.
  defp reaches?(edges, a, b), do: reach(edges, [a], MapSet.new()) |> MapSet.member?(b)

  defp reach(_edges, [], seen), do: seen

  defp reach(edges, [id | rest], seen) do
    if MapSet.member?(seen, id),
      do: reach(edges, rest, seen),
      else:
        reach(
          edges,
          for(e <- edges, e["from"]["nodeId"] == id, do: e["to"]["nodeId"]) ++ rest,
          MapSet.put(seen, id)
        )
  end

  defp node_ref, do: elements(@node_ids ++ ~w(u1 u2))

  defp edit do
    oneof([
      {:update, node_ref(), config(), oneof([nil, elements(["L", "M"])]),
       oneof([nil, position()]), oneof([nil, boolean()])},
      {:remove, resize(2, list(node_ref()))},
      {:add, elements(~w(u1 u2)), elements(@types), config()},
      {:connect, elements(~w(e1 e2 e3)), node_ref(), elements(@ports), node_ref(),
       elements(@ports)},
      {:disconnect, resize(2, list(oneof([elements(~w(e1 e2 e3)), edge_ref()])))},
      {:reset_nodes, resize(2, list(node_ref()))}
    ])
  end

  defp edge_ref do
    let {a, pa, b, pb} <-
          {elements(@node_ids), elements(@ports), elements(@node_ids), elements(@ports)},
        do: "#{a}.#{pa}->#{b}.#{pb}"
  end

  defp edits, do: resize(12, list(edit()))

  defp apply_edits(graph, base, edits), do: Enum.reduce(edits, graph, &apply_edit(&2, base, &1))

  defp apply_edit(graph, _base, {:update, id, config, label, position, collapsed}) do
    changes =
      %{"config" => config}
      |> put_some("label", label)
      |> put_some("position", position)
      |> put_some("collapsed", collapsed)

    Overrides.update_node(graph, id, changes)
  end

  defp apply_edit(graph, _base, {:remove, ids}), do: Overrides.remove_nodes(graph, ids)

  defp apply_edit(graph, _base, {:add, id, type, config}),
    do: Overrides.add_node(graph, %{"id" => id, "type" => type, "config" => config})

  defp apply_edit(graph, _base, {:connect, id, a, pa, b, pb}) do
    case Overrides.connect(graph, id, %{"nodeId" => a, "port" => pa}, %{
           "nodeId" => b,
           "port" => pb
         }) do
      {:ok, graph} -> graph
      {:error, _} -> graph
    end
  end

  defp apply_edit(graph, _base, {:disconnect, ids}), do: Overrides.disconnect(graph, ids)
  defp apply_edit(graph, base, {:reset_nodes, ids}), do: Overrides.reset_nodes(graph, base, ids)

  defp put_some(map, _key, nil), do: map
  defp put_some(map, key, value), do: Map.put(map, key, value)

  defp edited,
    do: let({b, es} <- {base(), edits()}, do: {b, apply_edits(Overrides.materialise(b), b, es)})

  # --- laws ----------------------------------------------------------------------------

  property "a shipped file is refused when an edge closes a loop, and every base has none",
    numtests: HalC2.Prop.numtests(300) do
    forall {b, pick, ports} <- {base(), integer(0, 5), {elements(@ports), elements(@ports)}} do
      nodes = Map.values(b.nodes)
      edges = for {_, e} <- b.edges, do: Map.take(e, ["from", "to"])
      {pa, pb} = ports

      # A wire back from the end of any shipped edge to its start, on other ports.
      closing =
        case Enum.at(Enum.sort_by(edges, &{&1["from"], &1["to"]}), pick) do
          nil -> nil
          e -> %{"from" => %{e["to"] | "port" => pa}, "to" => %{e["from"] | "port" => pb}}
        end

      refused =
        closing == nil or
          match?(
            {:error, "Its edges make a loop" <> _},
            Overrides.base(%{"nodes" => nodes, "edges" => edges ++ [closing]})
          )

      (refused and HalC2.Flows.Graph.stuck(Overrides.materialise(b)) == [])
      |> when_fail(IO.inspect({b, closing}, label: "base, closing edge"))
    end
  end

  property "a rebase onto the base the graph already has changes nothing",
    numtests: HalC2.Prop.numtests(300) do
    forall {b, g} <- edited() do
      rebased = Overrides.rebase(g, b)

      # The user's own wires may make a loop on any base; nothing else conflicts.
      (rebased == g and Enum.all?(Overrides.conflicts(g, b), &match?({:loop, _}, &1)))
      |> when_fail(IO.inspect({b, g, rebased}, label: "base, graph, rebased"))
    end
  end

  property "a reset forgets every change, and resetting every node forgets every override",
    numtests: HalC2.Prop.numtests(300) do
    forall {b, g} <- edited() do
      reset = Overrides.reset(b)
      plugin_ids = for {id, %{"origin" => "plugin"}} <- g.nodes, do: id
      nodes_reset = Overrides.reset_nodes(g, b, plugin_ids)

      reset == Overrides.materialise(b) and
        Enum.all?(reset.nodes, fn {_, n} -> n["overrides"] == [] and not n["hidden"] end) and
        Enum.all?(reset.edges, fn {_, e} -> not e["hidden"] and e["origin"] == "plugin" end) and
        Map.keys(reset.nodes) == Map.keys(b.nodes) and
        Enum.all?(nodes_reset.nodes, fn {_, n} -> n["overrides"] == [] and not n["hidden"] end) and
        Overrides.rebase(nodes_reset, b) == nodes_reset
    end
  end

  property "a value the user set survives any update that keeps its node",
    numtests: HalC2.Prop.numtests(300) do
    forall {{_b1, g}, b2} <- {edited(), base()} do
      rebased = Overrides.rebase(g, b2)

      kept =
        for {id, %{"origin" => "plugin", "type" => type} = node} <- g.nodes,
            match?(%{"type" => ^type}, b2.nodes[id]),
            do: {id, node}

      user = for {id, %{"origin" => "user"} = node} <- g.nodes, do: {id, node}

      Enum.all?(kept, fn {id, node} ->
        after_ = rebased.nodes[id]

        after_["overrides"] == node["overrides"] and after_["hidden"] == node["hidden"] and
          Enum.all?(node["overrides"], fn
            "config." <> key -> Map.fetch(after_["config"], key) == Map.fetch(node["config"], key)
            key -> after_[key] == node[key]
          end)
      end) and Enum.all?(user, fn {id, node} -> rebased.nodes[id] == node end)
    end
  end

  # The editor shows the plugin's value beside each one the user changed, so a node's
  # `"base"` is the plugin's value of its overrides: after edits on its own base, and
  # after an update to a base that keeps the node's type.
  property "a node's base holds the plugin's value of each override, and only those",
    numtests: HalC2.Prop.numtests(300) do
    forall {{b1, g}, b2} <- {edited(), base()} do
      ghosts_fit = fn graph, base ->
        Enum.all?(graph.nodes, fn
          {id, %{"origin" => "plugin", "type" => type} = node} ->
            case base.nodes[id] do
              %{"type" => ^type} = base_node ->
                Map.get(node, "base", %{}) == Overrides.base_of(base_node, node["overrides"]) and
                  Map.get(node, "base") != %{}

              _ ->
                true
            end

          {_id, node} ->
            not Map.has_key?(node, "base")
        end)
      end

      rebased = Overrides.rebase(g, b2)

      (ghosts_fit.(g, b1) and ghosts_fit.(rebased, b2))
      |> when_fail(IO.inspect({b1, g, b2, rebased}, label: "base, graph, new base, rebased"))
    end
  end

  # `HalC2.Flows.Shipped.write/2` appends `Shipped.changes/3` to the flow's stream, so the
  # stream's entities after any update, reset, node reset or edit from a client are the
  # graph the algebra gave, each stamped with its flow; and an entity's stamp never
  # changes what the algebra gives.
  property "the patches a plugin's flow is written with take its stream to the graph given",
    numtests: HalC2.Prop.numtests(300) do
    forall {{b1, g}, b2, step} <-
             {edited(), base(),
              oneof([:rebase, :reset, {:reset_nodes, resize(2, list(node_ref()))}, edit()])} do
      stored = stamp(g)
      to = step(stored, b1, b2, step)
      changes = HalC2.Flows.Shipped.changes(stored, to, "f")

      kinds = %{"flowNode" => :nodes, "flowEdge" => :edges}

      replayed =
        Enum.reduce(changes, stored, fn {kind, id, patch}, graph ->
          update_in(graph, [kinds[kind]], fn entities ->
            case HalC2.Patch.apply(entities[id], patch) do
              nil -> Map.delete(entities, id)
              entity -> Map.put(entities, id, entity)
            end
          end)
        end)

      (replayed == stamp(to) and stamp(to) == stamp(step(g, b1, b2, step)) and
         HalC2.Flows.Shipped.changes(replayed, to, "f") == [])
      |> when_fail(
        IO.inspect({g, step, changes, replayed}, label: "graph, step, patches, replayed")
      )
    end
  end

  defp step(graph, _b1, b2, :rebase), do: Overrides.rebase(graph, b2)
  defp step(_graph, _b1, b2, :reset), do: Overrides.reset(b2)
  defp step(graph, b1, _b2, {:reset_nodes, ids}), do: Overrides.reset_nodes(graph, b1, ids)
  defp step(graph, b1, _b2, edit), do: apply_edit(graph, b1, edit)

  defp stamp(graph) do
    put = &Map.new(&1, fn {id, e} -> {id, Map.put(e, "flowId", "f")} end)
    %{graph | nodes: put.(graph.nodes), edges: put.(graph.edges)}
  end

  property "a rebase is idempotent, joins no ports twice and leaves no edge without its nodes",
    numtests: HalC2.Prop.numtests(300) do
    forall {{_b1, g}, b2} <- {edited(), base()} do
      once = Overrides.rebase(g, b2)

      wires = for {_, %{"hidden" => false} = e} <- once.edges, do: {e["from"], e["to"]}

      Overrides.rebase(once, b2) == once and wires == Enum.uniq(wires) and
        Enum.all?(once.edges, fn {_, e} ->
          Map.has_key?(once.nodes, e["from"]["nodeId"]) and
            Map.has_key?(once.nodes, e["to"]["nodeId"])
        end)
    end
  end
end
