defmodule HalC2.Flows.OverridesTest do
  use ExUnit.Case, async: true

  alias HalC2.Flows.Overrides

  defp base!(nodes, edges \\ []) do
    {:ok, base} = Overrides.base(%{"nodes" => nodes, "edges" => edges})
    base
  end

  defp node(id, type, config \\ %{}, label \\ nil),
    do: %{"id" => id, "type" => type, "config" => config, "label" => label}

  defp edge(a, pa, b, pb),
    do: %{"from" => %{"nodeId" => a, "port" => pa}, "to" => %{"nodeId" => b, "port" => pb}}

  test "a shipped flow file with a repeated id or an edge to nowhere is refused" do
    assert {:error, _} = Overrides.base(%{"nodes" => [node("a", "t"), node("a", "t")]})

    assert {:error, _} =
             Overrides.base(%{
               "nodes" => [node("a", "t")],
               "edges" => [edge("a", "out", "b", "in")]
             })

    assert {:error, _} = Overrides.base(%{"nodes" => "no"})
  end

  test "a shipped node's label is text or left out" do
    assert {:error, "Node a's label is text."} =
             Overrides.base(%{"nodes" => [%{"id" => "a", "type" => "t", "label" => 42}]})

    assert {:ok, %{nodes: %{"a" => %{"label" => nil}}}} =
             Overrides.base(%{"nodes" => [%{"id" => "a", "type" => "t"}]})
  end

  test "an edit to a plugin node records the keys it changed, and a rebase keeps their values" do
    v1 = base!([node("ask", "agent.run", %{"prompt" => "v1", "model" => "m1"}, "Ask")])

    graph =
      v1
      |> Overrides.materialise()
      |> Overrides.update_node("ask", %{"config" => %{"prompt" => "mine"}})

    assert graph.nodes["ask"]["overrides"] == ["config.prompt"]

    v2 = base!([node("ask", "agent.run", %{"prompt" => "v2", "model" => "m2"}, "Ask more")])
    rebased = Overrides.rebase(graph, v2)

    assert rebased.nodes["ask"]["config"] == %{"prompt" => "mine", "model" => "m2"}
    assert rebased.nodes["ask"]["label"] == "Ask more"
    assert Overrides.conflicts(rebased, v2) == []
  end

  # Regression: a config key named like a node field shared its override, so a rebase
  # took the plugin's config value and kept the user's old display label.
  test "a config key named label is its own override, apart from the node's label" do
    v1 = base!([node("a", "t", %{"label" => "shipped"}, "Shipped")])

    graph =
      v1
      |> Overrides.materialise()
      |> Overrides.update_node("a", %{"config" => %{"label" => "mine"}})

    assert graph.nodes["a"]["overrides"] == ["config.label"]

    v2 = base!([node("a", "t", %{"label" => "shipped 2"}, "Shipped 2")])
    rebased = Overrides.rebase(graph, v2).nodes["a"]
    assert rebased["config"] == %{"label" => "mine"}
    assert rebased["label"] == "Shipped 2"

    graph =
      Overrides.update_node(graph, "a", %{"label" => "My node", "config" => %{"label" => nil}})

    rebased = Overrides.rebase(graph, v2).nodes["a"]
    assert rebased["config"] == %{}
    assert rebased["label"] == "My node"
  end

  test "collapsing a node is never an override" do
    graph = [node("a", "t")] |> base!() |> Overrides.materialise()
    assert Overrides.update_node(graph, "a", %{"collapsed" => true}).nodes["a"]["overrides"] == []
  end

  test "a removed plugin node stays hidden across an update, with its edges" do
    v1 = base!([node("a", "t"), node("b", "t")], [edge("a", "out", "b", "in")])
    graph = v1 |> Overrides.materialise() |> Overrides.remove_nodes(["b"])

    rebased = Overrides.rebase(graph, v1)
    assert rebased.nodes["b"]["hidden"]
    assert Map.keys(rebased.edges) == Map.keys(v1.edges)
    assert Enum.all?(rebased.edges, fn {_, e} -> e["hidden"] end)
  end

  # Regression: an update giving a node the user removed another type showed it again.
  test "a removed plugin node stays hidden when an update gives it another type" do
    v1 = base!([node("a", "t"), node("b", "t")], [edge("a", "out", "b", "in")])
    graph = v1 |> Overrides.materialise() |> Overrides.remove_nodes(["b"])

    v2 = base!([node("a", "t"), node("b", "n")], [edge("a", "out", "b", "in")])
    rebased = Overrides.rebase(graph, v2)
    assert %{"type" => "n", "hidden" => true} = rebased.nodes["b"]
    assert Enum.all?(rebased.edges, fn {_, e} -> e["hidden"] end)
    assert Overrides.conflicts(rebased, v2) == []
  end

  test "an update dropping a node the user changed holds the flow with a reason, and a reset settles it" do
    v1 = base!([node("a", "t", %{}, "Triage")])

    graph =
      v1 |> Overrides.materialise() |> Overrides.update_node("a", %{"config" => %{"k" => 1}})

    v2 = base!([node("b", "t")])

    rebased = Overrides.rebase(graph, v2)
    assert [{:removed, "a"} = conflict] = Overrides.conflicts(rebased, v2)
    assert Overrides.describe(conflict, rebased) =~ "“Triage”"

    reset = Overrides.reset_nodes(rebased, v2, ["a"])
    refute Map.has_key?(reset.nodes, "a")
    assert Overrides.conflicts(reset, v2) == []
  end

  test "an update retyping a node the user changed keeps theirs and names the conflict" do
    v1 = base!([node("a", "t1")])
    graph = v1 |> Overrides.materialise() |> Overrides.update_node("a", %{"label" => "Mine"})
    v2 = base!([node("a", "t2")])

    rebased = Overrides.rebase(graph, v2)
    assert rebased.nodes["a"]["type"] == "t1"
    assert [{:retyped, "a"}] = Overrides.conflicts(rebased, v2)
    assert Overrides.reset_nodes(rebased, v2, ["a"]).nodes["a"]["type"] == "t2"
  end

  test "an edge whose port the update dropped is a conflict when ports are checked" do
    v1 = base!([node("a", "t"), node("b", "t")])

    {:ok, graph} =
      v1
      |> Overrides.materialise()
      |> Overrides.connect("e", %{"nodeId" => "a", "port" => "gone"}, %{
        "nodeId" => "b",
        "port" => "in"
      })

    assert [{:port, "e"} = conflict] = Overrides.conflicts(graph, v1, &spec/1)
    assert Overrides.describe(conflict, graph) =~ "Remove the wire"
  end

  # `t` takes and gives text on `in` and `out`, `n` a number.
  defp spec("t"), do: %{"inputs" => [port("in", "text")], "outputs" => [port("out", "text")]}
  defp spec("n"), do: %{"inputs" => [port("in", "number")], "outputs" => [port("out", "number")]}
  defp spec(_), do: nil

  defp port(id, type), do: %{"id" => id, "type" => type}

  defp visible(graph), do: for({_, %{"hidden" => false} = e} <- Enum.sort(graph.edges), do: e)

  test "a shipped flow file whose edges make a loop or join the same ports twice is refused" do
    nodes = [node("a", "t"), node("b", "t"), node("c", "t")]

    assert {:error, message} =
             Overrides.base(%{
               "nodes" => nodes,
               "edges" => [edge("a", "out", "b", "in"), edge("b", "out", "a", "in")]
             })

    assert message =~ "make a loop, so a, b could never run"

    assert {:error, message} =
             Overrides.base(%{"nodes" => nodes, "edges" => [edge("c", "out", "c", "in")]})

    assert message =~ "loop, so c could never"

    twice = edge("a", "out", "b", "in")

    assert {:error, message} =
             Overrides.base(%{
               "nodes" => nodes,
               "edges" => [Map.put(twice, "id", "one"), Map.put(twice, "id", "two")]
             })

    assert message =~ "Two edges join a.out to b.in"
  end

  test "a plugin's wire joining ports whose types do not fit holds its flow" do
    base =
      base!([node("a", "t", %{}, "Words"), node("b", "n", %{}, "Sum")], [
        edge("a", "out", "b", "in")
      ])

    graph = Overrides.materialise(base)

    assert [{:type, _} = conflict] = Overrides.conflicts(graph, base, &spec/1)

    assert Overrides.describe(conflict, graph) =~
             "The plugin's wire from “Words” to “Sum” joins ports whose types"

    [id] = Map.keys(base.edges)
    assert graph |> Overrides.disconnect([id]) |> Overrides.conflicts(base, &spec/1) == []
  end

  # Regression: the plugin's wire replaced the user's, so a later update dropping it left
  # the two nodes unjoined.
  test "an update shipping a wire the user already drew leaves one wire, the user's" do
    v1 = base!([node("a", "t"), node("b", "t")])
    from = %{"nodeId" => "a", "port" => "out"}
    to = %{"nodeId" => "b", "port" => "in"}
    {:ok, graph} = v1 |> Overrides.materialise() |> Overrides.connect("e", from, to)
    assert {:error, :exists} = Overrides.connect(graph, "again", from, to)

    v2 = base!([node("a", "t"), node("b", "t")], [edge("a", "out", "b", "in")])
    rebased = Overrides.rebase(graph, v2)
    assert [%{"id" => "e", "origin" => "user"}] = visible(rebased)

    assert [%{"id" => "e"}] = rebased |> Overrides.rebase(v1) |> visible()
    assert [] = rebased |> Overrides.disconnect(["e"]) |> Overrides.rebase(v2) |> visible()
  end

  test "resetting a node whose removed wire the user drew again leaves one wire" do
    base = base!([node("a", "t"), node("b", "t")], [edge("a", "out", "b", "in")])
    [id] = Map.keys(base.edges)
    graph = base |> Overrides.materialise() |> Overrides.disconnect([id])

    {:ok, graph} =
      Overrides.connect(graph, "e", %{"nodeId" => "a", "port" => "out"}, %{
        "nodeId" => "b",
        "port" => "in"
      })

    assert [%{"id" => "e"}] = graph |> Overrides.reset_nodes(base, ["a"]) |> visible()
  end

  test "a wire of the user's that an update turns into a loop holds the flow until removed" do
    v1 = base!([node("a", "t", %{}, "First"), node("b", "t", %{}, "Then")])

    {:ok, graph} =
      v1
      |> Overrides.materialise()
      |> Overrides.connect("e", %{"nodeId" => "b", "port" => "out"}, %{
        "nodeId" => "a",
        "port" => "in"
      })

    v2 = base!(Map.values(v1.nodes), [edge("a", "out", "b", "in")])
    rebased = Overrides.rebase(graph, v2)

    assert [{:loop, "e"} = conflict] = Overrides.conflicts(rebased, v2)
    assert Overrides.describe(conflict, rebased) =~ "from “Then” to “First” makes a loop"
    assert rebased |> Overrides.disconnect(["e"]) |> Overrides.conflicts(v2) == []
  end

  test "user nodes and edges survive an update untouched" do
    v1 = base!([node("a", "t")])
    graph = v1 |> Overrides.materialise() |> Overrides.add_node(%{"id" => "u", "type" => "t"})

    {:ok, graph} =
      Overrides.connect(graph, "e", %{"nodeId" => "a", "port" => "out"}, %{
        "nodeId" => "u",
        "port" => "in"
      })

    rebased = Overrides.rebase(graph, base!([node("a", "t", %{"x" => 1})]))
    assert rebased.nodes["u"] == graph.nodes["u"]
    assert rebased.edges["e"] == graph.edges["e"]
  end
end
