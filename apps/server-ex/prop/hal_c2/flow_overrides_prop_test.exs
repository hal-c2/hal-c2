defmodule HalC2.FlowOverridesPropTest do
  @moduledoc """
  The laws of `HalC2.Flows.Overrides`, the algebra of a plugin's flow and the user's
  changes to it: a rebase onto the base the graph already has changes nothing, a reset
  forgets every change, and a value the user set survives any update of the plugin
  that keeps its node. The module holds no state, so these are plain `forall`s over a
  base, a run of user edits and a second base.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Flows.Overrides

  @node_ids ~w(a b c d)
  @types ~w(t1 t2)
  @keys ~w(k1 k2 prompt)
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

      {:ok, base} = Overrides.base(%{"nodes" => nodes, "edges" => Enum.uniq(edges)})
      base
    end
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
          Enum.all?(node["overrides"], fn key ->
            if key in ["label", "position"],
              do: after_[key] == node[key],
              else: Map.fetch(after_["config"], key) == Map.fetch(node["config"], key)
          end)
      end) and Enum.all?(user, fn {id, node} -> rebased.nodes[id] == node end)
    end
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
