// The MC's flows, faked: the `flows` and `flow:<id>` streams and the `flow.*`
// methods as the MC answers them, plus drawing a flow as text. A change sends
// its watchers a fresh snapshot. Each machine of the cluster ("" is this one)
// keeps its own flows, and one that goes offline drops its streams as the MC
// does and refuses what it is asked.
import type { EntityStreamFrame, StreamEntity } from "@hal-c2/client-runtime/state/stream-entities";
import {
  type Flow,
  type FlowEdge,
  FlowEdgeId,
  type FlowGrant,
  type FlowGrantNeed,
  FlowId,
  type FlowNode,
  FlowNodeId,
  type FlowNodeTypeSpec,
  type FlowRun,
  FlowRunId,
  type PluginSettingField,
} from "@hal-c2/contracts";
import { ClusterRpcError } from "../../../../packages/client-runtime/src/v3/clusterSocket.ts";

import type { FakeSettingsMc } from "./fakeSettingsMc.ts";

type Row = readonly [string, string, StreamEntity];

export interface FakeFlow {
  /** The machine that keeps it; "" is the MC the terminal is connected to. */
  readonly environmentId: string;
  flow: Flow;
  nodes: FlowNode[];
  edges: FlowEdge[];
  runs: FlowRun[];
  /** What its nodes need, and what the user let them do. */
  needs: FlowGrantNeed[];
  grants: FlowGrant[];
}

const text = (key: string, label: string): PluginSettingField => ({ key, label, type: "text" });

const nodeType = (
  spec: Pick<FlowNodeTypeSpec, "type" | "label" | "description" | "category" | "role"> &
    Partial<Pick<FlowNodeTypeSpec, "inputs" | "outputs" | "config" | "permissions">>,
): FlowNodeTypeSpec => ({
  pluginId: null,
  inputs: [],
  outputs: [],
  config: [],
  permissions: [],
  ...spec,
});

export const NODE_TYPES: ReadonlyArray<FlowNodeTypeSpec> = [
  nodeType({
    type: "trigger.slack",
    label: "Slack message",
    description: "Starts when a message arrives.",
    category: "trigger",
    role: "source",
    outputs: [{ id: "message", label: "Message", type: "slackMessage" }],
  }),
  nodeType({
    type: "transform.filter",
    label: "Filter",
    description: "Keeps what matches.",
    category: "transform",
    role: "step",
    inputs: [{ id: "messages", label: "Messages", type: "slackMessage", optional: false }],
    outputs: [{ id: "matches", label: "Matches", type: "text" }],
    config: [
      text("contains", "Contains"),
      { key: "limit", label: "Limit", type: "number", default: 10 },
      { key: "ignoreCase", label: "Ignore case", type: "boolean" },
      {
        key: "match",
        label: "Match",
        type: "choice",
        default: "all",
        options: [
          { value: "all", label: "All words" },
          { value: "any", label: "Any word" },
        ],
      },
      { key: "channels", label: "Channels", type: "list" },
      { key: "note", label: "Note", type: "longText" },
    ],
  }),
  nodeType({
    type: "effect.createIssue",
    label: "Create issue",
    description: "Opens an issue.",
    category: "effect",
    role: "step",
    inputs: [{ id: "title", label: "Title", type: "text", optional: false }],
    outputs: [{ id: "issue", label: "Issue", type: "issue" }],
  }),
  nodeType({
    type: "aws.billing",
    label: "AWS Cost Explorer",
    description: "Reads billing data.",
    category: "effect",
    role: "step",
    outputs: [{ id: "costs", label: "Costs", type: "text" }],
    permissions: ["aws:read"],
  }),
  nodeType({
    type: "ai.summarize",
    label: "Summarize",
    description: "Writes a short account of its text.",
    category: "ai",
    role: "step",
    inputs: [{ id: "text", label: "Text", type: "text", optional: false }],
    outputs: [{ id: "summary", label: "Summary", type: "text" }],
  }),
  nodeType({
    type: "lock",
    label: "Lock",
    description: "Lets one run at a time through for each key.",
    category: "control",
    role: "step",
    inputs: [{ id: "value", label: "Value", type: "any", optional: false }],
    outputs: [{ id: "value", label: "Value", type: "any" }],
    config: [text("key", "Key")],
  }),
  nodeType({
    type: "forEach",
    label: "For each",
    description: "Runs a node once for each item of a list.",
    category: "control",
    role: "step",
    inputs: [{ id: "items", label: "Items", type: "list", optional: false }],
    outputs: [{ id: "results", label: "Results", type: "list" }],
    config: [text("type", "Node type")],
  }),
];

/** What a scenario sets of a run; the rest is filled in. */
export type FakeRun = Pick<FlowRun, "status" | "nodes"> & {
  readonly id: string;
  readonly summary: string;
};

export interface FakeFlows {
  readonly flows: Map<string, FakeFlow>;
  /** The flow named `name`; throws when there is none. */
  readonly named: (name: string) => FakeFlow;
  /** A new flow on a machine ("" or nothing: this one). */
  readonly add: (name: string, patch?: Partial<Flow>, environmentId?: string) => FakeFlow;
  /** Say what a node needs; the flow is held until it is granted, as the MC holds it. */
  readonly need: (flow: FakeFlow, need: FlowGrantNeed) => void;
  readonly addNode: (flow: FakeFlow, typeLabel: string, label?: string) => FlowNodeId;
  readonly connect: (flow: FakeFlow, from: FlowNodeId, to: FlowNodeId) => void;
  /** Start a run of the flow, or replace the one with this id. */
  readonly run: (flow: FakeFlow, run: FakeRun) => void;
  /** Send every watcher what the MC holds now. */
  readonly changed: () => void;
  /** Refuse new connections, with this reason. */
  refuseEdges: string | null;
  /** The machine goes offline: its streams end as the MC's do, and it is asked nothing. */
  readonly goOffline: (environmentId: string) => void;
  /** The machine is reachable again; nothing follows it until asked. */
  readonly comeBack: (environmentId: string) => void;
  /** How many follow a machine's stream right now. */
  readonly followers: (environmentId: string, stream: string) => number;
  /** Keep a stream's first snapshot from its next followers until the returned call. */
  readonly holdStream: (stream: string) => () => void;
}

/** What the MC answers about a member it lost. */
export const UNREACHABLE = "MC unavailable: noconnection";

/** The MC's refusal, as the client receives it. */
const refuse = (detail: Record<string, unknown>) =>
  new ClusterRpcError(String(detail._tag), detail);

export function fakeFlows(server: FakeSettingsMc): FakeFlows {
  const flows = new Map<string, FakeFlow>();
  interface Watcher {
    readonly onFrame: (frame: EntityStreamFrame) => void;
    readonly onError?: ((message: string) => void) | undefined;
  }
  /** Followers by machine and stream. */
  const watchers = new Map<string, Set<Watcher>>();
  const keyOf = (environmentId: string, stream: string) => `${environmentId}\u0000${stream}`;
  const offline = new Set<string>();
  const heldStreams = new Map<string, Array<() => void>>();
  let next = 0;
  let offset = 0;

  const rows = (key: string): Row[] => {
    const [environmentId, stream] = key.split("\u0000") as [string, string];
    const row = <T extends { readonly id: string }>(kind: string, entity: T): Row => [
      kind,
      entity.id,
      entity as unknown as StreamEntity,
    ];
    if (stream === "flows") {
      return [...flows.values()]
        .filter((each) => each.environmentId === environmentId)
        .map((each) => row("flow", each.flow));
    }
    const held = flows.get(stream.replace(/^flow:/, ""));
    return held?.environmentId === environmentId
      ? [
          ...held.nodes.map((node) => row("flowNode", node)),
          ...held.edges.map((edge) => row("flowEdge", edge)),
          ...held.runs.map((run) => row("flowRun", run)),
          ...held.grants.map((grant) => row("flowGrant", grant)),
        ]
      : [];
  };
  const snapshot = (key: string): EntityStreamFrame => ({
    type: "snapshot",
    part: 0,
    done: true,
    offset: ++offset,
    rows: rows(key),
  });
  const changed = () => {
    for (const [key, followers] of watchers) {
      for (const watcher of followers) watcher.onFrame(snapshot(key));
    }
  };
  server.streams = (stream, onFrame, onError, environmentId) => {
    const key = keyOf(environmentId ?? "", stream);
    if (offline.has(environmentId ?? "")) {
      onError?.(UNREACHABLE);
      return () => {};
    }
    const followers = watchers.get(key) ?? new Set();
    watchers.set(key, followers);
    const watcher: Watcher = { onFrame, onError };
    let stopped = false;
    const start = () => {
      if (stopped) return;
      followers.add(watcher);
      onFrame(snapshot(key));
    };
    const waiting = heldStreams.get(stream);
    if (waiting) waiting.push(start);
    else start();
    return () => {
      stopped = true;
      followers.delete(watcher);
    };
  };

  const at = (second: number) => `2026-01-01T00:00:${String(second).padStart(2, "0")}Z`;

  const add = (name: string, patch: Partial<Flow> = {}, environmentId = ""): FakeFlow => {
    const id = FlowId.make(`flow-${++next}`);
    const created: FakeFlow = {
      environmentId,
      flow: {
        id,
        name,
        enabled: true,
        concurrency: 1,
        owner: { type: "user" },
        held: null,
        createdAt: at(next),
        updatedAt: at(next),
        ...patch,
      },
      nodes: [],
      edges: [],
      runs: [],
      needs: [],
      grants: [],
    };
    flows.set(id, created);
    changed();
    return created;
  };

  const newNode = (
    flow: FakeFlow,
    node: Pick<FlowNode, "type" | "label" | "position">,
  ): FlowNodeId => {
    const id = FlowNodeId.make(`node-${++next}`);
    flow.nodes.push({
      id,
      flowId: flow.flow.id,
      config: {},
      collapsed: false,
      origin: "user",
      overrides: [],
      hidden: false,
      ...node,
    });
    changed();
    return id;
  };

  const newEdge = (flow: FakeFlow, ends: Pick<FlowEdge, "from" | "to">): FlowEdgeId => {
    const id = FlowEdgeId.make(`edge-${++next}`);
    flow.edges.push({ id, flowId: flow.flow.id, origin: "user", hidden: false, ...ends });
    changed();
    return id;
  };

  const run = (flow: FakeFlow, shown: FakeRun) => {
    const id = FlowRunId.make(shown.id);
    flow.runs = [
      ...flow.runs.filter((each) => each.id !== id),
      {
        id,
        flowId: flow.flow.id,
        trigger: {
          nodeId: flow.nodes[0]?.id ?? FlowNodeId.make("none"),
          key: shown.id,
          summary: shown.summary,
        },
        status: shown.status,
        startedAt: at(++next),
        endedAt: null,
        error: null,
        nodes: shown.nodes,
      },
    ];
    changed();
  };

  /** The flow, as the machine asked holds it: another machine's is not there. */
  const held = (flowId: string, environmentId: string): FakeFlow => {
    const found = flows.get(flowId);
    if (found?.environmentId !== environmentId) {
      throw refuse({ _tag: "FlowNotFound", message: "No such flow." });
    }
    return found;
  };
  // A method answered by the machine asked ("" this one); one offline is out of reach.
  const on = (method: string, handler: (payload: any, environmentId: string) => unknown) =>
    server.on(method, (payload, environmentId) => {
      if (offline.has(environmentId ?? "")) throw new ClusterRpcError(UNREACHABLE, undefined);
      return handler(payload, environmentId ?? "");
    });

  // As the MC: a flow is held for each need no grant covers, and runs once none is left.
  const rehold = (flow: FakeFlow) => {
    const missing = flow.needs.filter(
      (need) =>
        !flow.grants.some(
          (grant) => grant.nodeId === need.nodeId && grant.permission === need.permission,
        ),
    );
    flow.flow = {
      ...flow.flow,
      held:
        missing.length === 0
          ? null
          : { code: "awaitingGrant", reason: "A node waits for a grant.", missing },
    };
    changed();
  };
  on("flow.grant", ({ flowId, nodeId, permission, scope }, environmentId) => {
    const flow = held(flowId, environmentId);
    flow.grants = [
      ...flow.grants.filter((g) => !(g.nodeId === nodeId && g.permission === permission)),
      {
        id: `${nodeId}:${permission}`,
        flowId: flow.flow.id,
        nodeId,
        permission,
        scope,
        grantedAt: at(++next),
      },
    ];
    rehold(flow);
    return {};
  });
  on("flow.revoke", ({ flowId, nodeId, permission }, environmentId) => {
    const flow = held(flowId, environmentId);
    flow.grants = flow.grants.filter((g) => !(g.nodeId === nodeId && g.permission === permission));
    rehold(flow);
    return {};
  });
  on("flow.nodeTypes", () => ({ nodeTypes: NODE_TYPES }));
  on("flow.create", ({ name }, environmentId) => ({
    flowId: add(name, {}, environmentId).flow.id,
  }));
  const change = (flowId: string, environmentId: string, patch: Partial<Flow>) => {
    held(flowId, environmentId).flow = { ...held(flowId, environmentId).flow, ...patch };
    changed();
    return { flowId };
  };
  on("flow.rename", ({ flowId, name }, environmentId) => change(flowId, environmentId, { name }));
  on("flow.setEnabled", ({ flowId, enabled }, environmentId) =>
    change(flowId, environmentId, { enabled }),
  );
  on("flow.setKeepTriggerValues", ({ flowId, keepTriggerValues }, environmentId) =>
    change(flowId, environmentId, { keepTriggerValues }),
  );
  on("flow.delete", ({ flowId }, environmentId) => {
    flows.delete(held(flowId, environmentId).flow.id);
    changed();
    return { flowId };
  });
  on("flow.node.add", ({ flowId, type, position }, environmentId) => ({
    nodeId: newNode(held(flowId, environmentId), { type, label: null, position }),
  }));
  on("flow.node.update", ({ flowId, nodeId, config, label }, environmentId) => {
    const flow = held(flowId, environmentId);
    // What the MC refuses as a for each is saved (flows/nodes/control.ex).
    const target = flow.nodes.find((node) => node.id === nodeId);
    if (target?.type === "forEach" && config?.type === "lock") {
      // A refused save arrives as the error's own words, with no detail.
      throw new ClusterRpcError("A lock holds for the run; put it before the for each.", undefined);
    }
    flow.nodes = flow.nodes.map((node) =>
      node.id === nodeId
        ? {
            ...node,
            config: { ...node.config, ...config },
            ...(label === undefined ? {} : { label }),
          }
        : node,
    );
    changed();
    return {};
  });
  on("flow.node.remove", ({ flowId, nodeIds }, environmentId) => {
    const flow = held(flowId, environmentId);
    const gone = new Set<string>(nodeIds);
    flow.nodes = flow.nodes.filter((node) => !gone.has(node.id));
    flow.edges = flow.edges.filter(
      (edge) => !gone.has(edge.from.nodeId) && !gone.has(edge.to.nodeId),
    );
    changed();
    return {};
  });
  const fake: FakeFlows = {
    flows,
    refuseEdges: null,
    holdStream: (stream) => {
      heldStreams.set(stream, []);
      return () => {
        const waiting = heldStreams.get(stream) ?? [];
        heldStreams.delete(stream);
        for (const start of waiting) start();
      };
    },
    changed,
    add,
    goOffline: (environmentId) => {
      offline.add(environmentId);
      for (const [key, followers] of watchers) {
        if (!key.startsWith(`${environmentId}\u0000`)) continue;
        watchers.delete(key);
        for (const watcher of followers) watcher.onError?.(UNREACHABLE);
      }
    },
    comeBack: (environmentId) => {
      offline.delete(environmentId);
    },
    followers: (environmentId, stream) => watchers.get(keyOf(environmentId, stream))?.size ?? 0,
    need: (flow, need) => {
      flow.needs.push(need);
      rehold(flow);
    },
    run,
    named: (name) => {
      const found = [...flows.values()].find((each) => each.flow.name === name);
      if (!found) throw new Error(`the MC has no flow "${name}"`);
      return found;
    },
    addNode: (flow, typeLabel, label) => {
      const type = NODE_TYPES.find((each) => each.label === typeLabel);
      if (!type) throw new Error(`no node type "${typeLabel}"`);
      return newNode(flow, {
        type: type.type,
        label: label ?? null,
        position: { x: flow.nodes.length * 280, y: 0 },
      });
    },
    connect: (flow, from, to) => {
      const end = (nodeId: FlowNodeId, side: "inputs" | "outputs") => {
        const node = flow.nodes.find((each) => each.id === nodeId)!;
        return { nodeId, port: NODE_TYPES.find((each) => each.type === node.type)![side][0]!.id };
      };
      newEdge(flow, { from: end(from, "outputs"), to: end(to, "inputs") });
    },
  };
  on("flow.edge.connect", ({ flowId, from, to }, environmentId) => {
    if (fake.refuseEdges !== null) {
      throw refuse({
        _tag: "FlowEdgeRefused",
        message: "The edge is refused.",
        reason: fake.refuseEdges,
      });
    }
    // As the MC: connecting the same two ports again keeps the one edge.
    const flow = held(flowId, environmentId);
    const same = (a: FlowEdge["from"], b: FlowEdge["from"]) =>
      a.nodeId === b.nodeId && a.port === b.port;
    const kept = flow.edges.find((edge) => same(edge.from, from) && same(edge.to, to));
    return { edgeId: kept?.id ?? newEdge(flow, { from, to }) };
  });
  on("flow.edge.disconnect", ({ flowId, edgeIds }, environmentId) => {
    const flow = held(flowId, environmentId);
    flow.edges = flow.edges.filter((edge) => !(edgeIds as string[]).includes(edge.id));
    changed();
    return {};
  });
  on("flow.runNow", ({ flowId }, environmentId) => {
    const flow = held(flowId, environmentId);
    const hold = flow.flow.held;
    if (hold) throw refuse({ _tag: "FlowHeld", message: hold.reason, hold });
    const id = `run-${++next}`;
    // One run at a time (the flow's concurrency): a second waits its turn.
    const busy = flow.runs.some((each) => ["queued", "running", "waiting"].includes(each.status));
    run(flow, { id, summary: "Run by hand", status: busy ? "queued" : "running", nodes: {} });
    return { runId: id };
  });
  on("flow.run.cancel", ({ flowId, runId }, environmentId) => {
    const flow = held(flowId, environmentId);
    flow.runs = flow.runs.map((each) =>
      each.id === runId ? { ...each, status: "cancelled" } : each,
    );
    changed();
    return {};
  });
  // As the MC: a proposal is decided once, while its run waits on it.
  on("flow.run.decide", ({ flowId, runId, nodeId, decision }, environmentId) => {
    const flow = held(flowId, environmentId);
    const run = flow.runs.find((each) => each.id === runId);
    const entry = run?.status === "waiting" ? run.nodes[nodeId] : undefined;
    if (!run || entry?.status !== "waiting" || entry.proposal === undefined) {
      throw refuse({
        _tag: "FlowRunNotWaiting",
        message: "That run is not waiting on a proposal there.",
      });
    }
    if (entry.decision) {
      throw refuse({ _tag: "FlowDecided", message: "That proposal was decided already." });
    }
    flow.runs = flow.runs.map((each) =>
      each.id === runId
        ? { ...each, nodes: { ...each.nodes, [nodeId]: { ...entry, decision } } }
        : each,
    );
    changed();
    return {};
  });
  // The picture's source names the nodes, so a drawing shows which graph it was asked for.
  on("flow.mermaid", ({ flowId }, environmentId) => {
    const flow = held(flowId, environmentId);
    const name = (nodeId: string) => {
      const node = flow.nodes.find((each) => each.id === nodeId)!;
      return node.label ?? NODE_TYPES.find((each) => each.type === node.type)!.label;
    };
    const joined = new Set(flow.edges.flatMap((edge) => [edge.from.nodeId, edge.to.nodeId]));
    return {
      text: [
        "flowchart LR",
        ...flow.edges.map((edge) => `${name(edge.from.nodeId)} --> ${name(edge.to.nodeId)}`),
        ...flow.nodes.filter((node) => !joined.has(node.id)).map((node) => name(node.id)),
      ].join("\n"),
    };
  });
  // The drawing is the source without its header, boxed in a line.
  server.on("mermaid.render", ({ source }) => ({
    status: "drawn",
    kind: "flowchart",
    text: ["────────", ...String(source).split("\n").slice(1)].join("\n"),
  }));
  return fake;
}
