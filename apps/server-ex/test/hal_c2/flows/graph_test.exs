defmodule HalC2.Flows.GraphTest do
  use ExUnit.Case, async: true

  alias HalC2.Flows.Graph
  alias HalC2.Flows.Nodes.McpTool

  defp node(id, y), do: {id, %{"id" => id, "position" => %{"x" => 0, "y" => y}}}

  defp edge(id, from, to),
    do:
      {id,
       %{
         "id" => id,
         "from" => %{"nodeId" => from, "port" => "o"},
         "to" => %{"nodeId" => to, "port" => "i"}
       }}

  # Regression (review): an edge from a node that was not there counted against the node
  # it ran into, which then never came in the order, and so never ran.
  test "an edge naming a node that is not there orders nothing" do
    graph =
      Graph.new(
        Map.new([node("a", 0), node("b", 100)]),
        Map.new([edge("e1", "gone", "b"), edge("e2", "a", "b"), edge("e3", "b", "missing")])
      )

    assert Graph.order(graph) == ["a", "b"]
  end

  # Regression (review): `$` let a name end in a newline.
  test "a tool name ending in a newline is not one MCP allows" do
    assert McpTool.name(%{"name" => "digest"}) == "digest"
    assert McpTool.name(%{"name" => "digest\n"}) == nil
  end
end
