import { FlowEdgeId, FlowId, type FlowNode, FlowNodeId } from "@hal-c2/contracts";
import { describe, expect, it } from "vite-plus/test";

import { orderNodes } from "./flows.ts";

const flowId = FlowId.make("flow");

const node = (id: string, x: number, y = 0): FlowNode => ({
  id: FlowNodeId.make(id),
  flowId,
  type: "text.template",
  label: null,
  config: {},
  position: { x, y },
  collapsed: false,
  origin: "user",
  overrides: [],
  hidden: false,
});

const edge = (from: string, to: string) => ({
  id: FlowEdgeId.make(`${from}-${to}`),
  flowId,
  from: { nodeId: FlowNodeId.make(from), port: "out" },
  to: { nodeId: FlowNodeId.make(to), port: "in" },
  origin: "user" as const,
  hidden: false,
});

const order = (nodes: ReadonlyArray<FlowNode>, edges: ReturnType<typeof edge>[]) =>
  orderNodes(nodes, edges).map((each) => each.id);

describe("orderNodes", () => {
  it("puts a node after everything that feeds it, wherever it sits on the canvas", () => {
    expect(
      order(
        [node("join", 0), node("late", 500), node("early", 100)],
        [edge("early", "join"), edge("late", "join")],
      ),
    ).toEqual(["early", "late", "join"]);
  });

  it("orders nodes ready at once from the left, then from the top", () => {
    expect(order([node("right", 200), node("low", 0, 100), node("high", 0)], [])).toEqual([
      "high",
      "low",
      "right",
    ]);
  });

  it("still lists nodes caught in a loop", () => {
    expect(
      order([node("a", 0), node("b", 100), node("free", 200)], [edge("a", "b"), edge("b", "a")]),
    ).toEqual(["free", "a", "b"]);
  });
});
