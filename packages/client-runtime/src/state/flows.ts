// Flows ("Nodes" in the UI): a graph of typed nodes joined by edges. The MC keeps
// an index of them on the `flows` stream and each one's nodes, edges and recent
// runs on `flow:<id>`; these read what `foldStreamEntities` holds of those, and
// say what an outline needs of the graph. Pure.
import type {
  Flow,
  FlowEdge,
  FlowGrant,
  FlowNode,
  FlowNodeTypeSpec,
  FlowPortRef,
  FlowPortType,
  FlowRun,
} from "@hal-c2/contracts";

import { entitiesOf, type StreamEntities } from "./streamEntities.ts";

/** A flow's visible graph: nodes in the order they run, and its runs, newest first. */
export interface FlowGraph {
  readonly nodes: ReadonlyArray<FlowNode>;
  readonly edges: ReadonlyArray<FlowEdge>;
  readonly runs: ReadonlyArray<FlowRun>;
  /** What the user let each node do (`flow.grant`), by id. */
  readonly grants: ReadonlyArray<FlowGrant>;
}

const read = <T>(state: StreamEntities, kind: string): ReadonlyArray<T> =>
  entitiesOf(state, kind) as unknown as ReadonlyArray<T>;

/** The index's flows, oldest first. */
export const readFlows = (state: StreamEntities): ReadonlyArray<Flow> =>
  read<Flow>(state, "flow").toSorted(
    (a, b) => a.createdAt.localeCompare(b.createdAt) || a.name.localeCompare(b.name),
  );

export function readFlowGraph(state: StreamEntities): FlowGraph {
  const visible = read<FlowNode>(state, "flowNode").filter((node) => !node.hidden);
  const ids = new Set(visible.map((node) => node.id));
  const edges = read<FlowEdge>(state, "flowEdge").filter(
    (edge) => !edge.hidden && ids.has(edge.from.nodeId) && ids.has(edge.to.nodeId),
  );
  return {
    nodes: orderNodes(visible, edges),
    edges,
    runs: read<FlowRun>(state, "flowRun").toSorted((a, b) =>
      b.startedAt.localeCompare(a.startedAt),
    ),
    grants: read<FlowGrant>(state, "flowGrant").toSorted((a, b) => (a.id < b.id ? -1 : 1)),
  };
}

/**
 * Nodes after everything that feeds them; among those ready at once, the one
 * higher (then further left) on the canvas first, as the MC runs them. An input
 * with several feeders takes the first of them in this order that completed. The
 * MC refuses cycles, but a node caught in one is still listed, last.
 */
export function orderNodes(
  nodes: ReadonlyArray<FlowNode>,
  edges: ReadonlyArray<FlowEdge>,
): ReadonlyArray<FlowNode> {
  const waiting = new Map(nodes.map((node) => [node.id, 0]));
  for (const edge of edges) waiting.set(edge.to.nodeId, (waiting.get(edge.to.nodeId) ?? 0) + 1);
  const rest = nodes.toSorted(
    (a, b) => a.position.y - b.position.y || a.position.x - b.position.x || (a.id < b.id ? -1 : 1),
  );
  const ordered: FlowNode[] = [];
  while (rest.length > 0) {
    const ready = rest.findIndex((node) => waiting.get(node.id) === 0);
    const [next] = rest.splice(Math.max(0, ready), 1);
    ordered.push(next!);
    for (const edge of edges) {
      if (edge.from.nodeId === next!.id) {
        waiting.set(edge.to.nodeId, waiting.get(edge.to.nodeId)! - 1);
      }
    }
  }
  return ordered;
}

/** The runs that can still be cancelled. */
export const activeRuns = (graph: FlowGraph): ReadonlyArray<FlowRun> =>
  graph.runs.filter(
    (run) => run.status === "queued" || run.status === "running" || run.status === "waiting",
  );

/** A proposal a waiting run asks a person to approve or reject, still undecided. */
export interface OpenProposal {
  readonly run: FlowRun;
  readonly nodeId: string;
  readonly text: string;
}

/** The proposals the flow's runs wait on that nobody has decided (`flow.run.decide`). */
export const openProposals = (graph: FlowGraph): ReadonlyArray<OpenProposal> =>
  graph.runs.flatMap((run) =>
    run.status !== "waiting"
      ? []
      : Object.entries(run.nodes).flatMap(([nodeId, entry]) =>
          entry.status === "waiting" && entry.proposal !== undefined && !entry.decision
            ? [{ run, nodeId, text: entry.proposal }]
            : [],
        ),
  );

/** An output may feed an input of its own type, and `any` takes and gives everything. */
export const portsCompatible = (from: FlowPortType, to: FlowPortType): boolean =>
  from === to || from === "any" || to === "any";

export interface FlowConnection {
  readonly from: { readonly node: FlowNode; readonly port: FlowNodeTypeSpec["outputs"][number] };
  readonly to: { readonly node: FlowNode; readonly port: FlowNodeTypeSpec["inputs"][number] };
}

/**
 * Every edge that could be added at `nodeId`, to it or from it: the port types
 * match and those two ports are not joined yet. An input takes any number of
 * edges, so one that already has a feeder is still offered. The MC has the last
 * word (it refuses cycles).
 */
export function connectionChoices(
  graph: FlowGraph,
  types: ReadonlyMap<string, FlowNodeTypeSpec>,
  nodeId: string,
): ReadonlyArray<FlowConnection> {
  const joined = (from: FlowPortRef, to: FlowPortRef) =>
    graph.edges.some(
      (edge) =>
        edge.from.nodeId === from.nodeId &&
        edge.from.port === from.port &&
        edge.to.nodeId === to.nodeId &&
        edge.to.port === to.port,
    );
  const between = (source: FlowNode, target: FlowNode): FlowConnection[] =>
    (types.get(source.type)?.outputs ?? []).flatMap((output) =>
      (types.get(target.type)?.inputs ?? [])
        .filter(
          (input) =>
            portsCompatible(output.type, input.type) &&
            !joined({ nodeId: source.id, port: output.id }, { nodeId: target.id, port: input.id }),
        )
        .map((input) => ({
          from: { node: source, port: output },
          to: { node: target, port: input },
        })),
    );
  const node = graph.nodes.find((candidate) => candidate.id === nodeId);
  if (!node) return [];
  const others = graph.nodes.filter((candidate) => candidate.id !== nodeId);
  return [
    ...others.flatMap((other) => between(node, other)),
    ...others.flatMap((other) => between(other, node)),
  ];
}

/** Where a node added from an outline goes: a column right of everything there. */
export function placeNewNode(nodes: ReadonlyArray<FlowNode>): { x: number; y: number } {
  const last = nodes.reduce<FlowNode | null>(
    (rightmost, node) => (!rightmost || node.position.x > rightmost.position.x ? node : rightmost),
    null,
  );
  return last ? { x: last.position.x + 280, y: last.position.y } : { x: 0, y: 0 };
}
