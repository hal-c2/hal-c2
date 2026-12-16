import {
  FlowEdgeId,
  FlowId,
  type FlowNode,
  FlowNodeId,
  type FlowNodeTypeSpec,
} from "@hal-c2/contracts";
import { describe, expect, it } from "bun:test";

import { connectionChoices, orderNodes, readFlowGraph } from "./flows.ts";
import { EMPTY_STREAM_ENTITIES, foldStreamEntities } from "./streamEntities.ts";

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

  it("orders nodes ready at once from the top, then from the left, as the MC runs them", () => {
    expect(order([node("low", 0, 100), node("right", 200), node("left", 0)], [])).toEqual([
      "left",
      "right",
      "low",
    ]);
  });

  it("still lists nodes caught in a loop", () => {
    expect(
      order([node("a", 0), node("b", 100), node("free", 200)], [edge("a", "b"), edge("b", "a")]),
    ).toEqual(["free", "a", "b"]);
  });
});

describe("connectionChoices", () => {
  const types = new Map<string, FlowNodeTypeSpec>([
    [
      "text.template",
      {
        type: "text.template",
        label: "Template",
        description: "",
        category: "transform",
        role: "step",
        pluginId: null,
        inputs: [{ id: "in", label: "In", type: "text", optional: false }],
        outputs: [{ id: "out", label: "Out", type: "text" }],
        config: [],
        permissions: [],
      },
    ],
  ]);

  it("offers an input that has a feeder to another feeder, but not the same ports again", () => {
    const graph = {
      nodes: [node("first", 0), node("second", 100), node("join", 200)],
      edges: [edge("first", "join")],
      runs: [],
      grants: [],
    };
    expect(
      connectionChoices(graph, types, "join")
        .filter(({ to }) => to.node.id === "join")
        .map(({ from }) => from.node.id),
    ).toEqual(["second"]);
  });
});

describe("readFlowGraph", () => {
  const grant = (nodeId: string, permission: string) => ({
    id: `${nodeId}:${permission}`,
    flowId,
    nodeId,
    permission,
    scope: {},
    grantedAt: "2026-01-01T00:00:00Z",
  });
  const fold = (grants: ReadonlyArray<ReturnType<typeof grant>>) =>
    foldStreamEntities(EMPTY_STREAM_ENTITIES, {
      type: "snapshot",
      part: 0,
      done: true,
      offset: 1,
      rows: grants.map((each) => ["flowGrant", each.id, each] as const),
    });

  it("lists the grants by id, and none once they are revoked", () => {
    expect(
      readFlowGraph(fold([grant("b", "aws:read"), grant("a", "aws:read")])).grants.map(
        (each) => each.id,
      ),
    ).toEqual(["a:aws:read", "b:aws:read"]);
    expect(readFlowGraph(fold([])).grants).toEqual([]);
  });
});
