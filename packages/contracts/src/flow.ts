import * as Schema from "effect/Schema";

import {
  FlowEdgeId,
  FlowId,
  FlowNodeId,
  FlowRunId,
  IsoDateTime,
  ThreadId,
  TrimmedNonEmptyString,
} from "./baseSchemas.ts";
import { PluginSettingField } from "./plugin.ts";

/**
 * Flows are typed graphs of nodes the user builds ("Nodes" in the UI). Clients read them
 * from streams, the same subscribe/resume path as Spaces: `FLOWS_STREAM_ID` holds one
 * `flow` entity per flow, and `flowStreamId(id)` holds that flow's `flowNode`, `flowEdge`
 * and `flowRun` entities. An editor follows `flowNode` and `flowEdge` (the `kinds` view
 * filter); a run panel adds `flowRun`. The RPCs below change them. A run's full values are
 * never on a stream: `flow.run.value` fetches one on demand.
 *
 * Never call these `node` or `workflow` on the wire: `NodeId` is the orchestration
 * ExecutionNode and "workflow" is Claude's workflow scripts.
 */
export const FLOWS_STREAM_ID = "flows";

export const flowStreamId = (flowId: FlowId) => `flow:${flowId}`;

/** What a run keeps of each node's output on the stream. */
export const FLOW_LIMITS = {
  previewBytes: 2 * 1024,
  valueBytes: 256 * 1024,
  runsKept: 20,
} as const;

/**
 * What travels on an edge. An edge is allowed when both ends have the same type or either
 * is `any`. There is no secret type, ever: credentials configure connector nodes and never
 * travel on an edge.
 */
export const FlowPortType = Schema.Literals([
  "any",
  "signal",
  "event",
  "text",
  "number",
  "boolean",
  "json",
  "list",
  "thread",
  "project",
  "issue",
  "pullRequest",
  "slackMessage",
  "page",
  "image",
  "proposal",
  "decision",
]);
export type FlowPortType = typeof FlowPortType.Type;

/** Who a flow belongs to: the user, or a plugin that shipped it (its `revision` is the plugin's). */
export const FlowOwner = Schema.Union([
  Schema.Struct({ type: Schema.Literal("user") }),
  Schema.Struct({
    type: Schema.Literal("plugin"),
    pluginId: TrimmedNonEmptyString,
    flowId: TrimmedNonEmptyString,
    revision: Schema.String,
  }),
]);
export type FlowOwner = typeof FlowOwner.Type;

/**
 * What a grant allows a node, by name: `connections` and `ops` for `aws:read`. A node may
 * use a value only when its grant names it.
 */
export const FlowGrantScope = Schema.Record(Schema.String, Schema.Array(Schema.String));
export type FlowGrantScope = typeof FlowGrantScope.Type;

/** A grant a node needs and lacks, with the consent that names it. */
export const FlowGrantNeed = Schema.Struct({
  nodeId: FlowNodeId,
  permission: TrimmedNonEmptyString,
  /** All the node needs, which `flow.grant` should be given to settle it. */
  scope: FlowGrantScope,
  /** "AWS Cost Explorer may read billing data with Production." */
  consent: Schema.String,
  /**
   * The floor of a node that bills by the request (`FlowNodeLimits`), to read beside
   * the consent: "At most 60 Cost Explorer requests an hour, and on its own at most once
   * every 30 minutes."
   */
  limit: Schema.optional(Schema.String),
});
export type FlowGrantNeed = typeof FlowGrantNeed.Type;

/** Why a flow does not run although it is turned on. */
export const FlowHold = Schema.Struct({
  code: Schema.Literals(["pluginOff", "overrideConflict", "awaitingGrant", "nodeTypeMissing"]),
  reason: Schema.String,
  /** For `awaitingGrant`: each grant a node lacks. */
  missing: Schema.optional(Schema.Array(FlowGrantNeed)),
  /** For `overrideConflict` over a node: the node, which `flow.node.reset` puts back. */
  nodeId: Schema.optional(FlowNodeId),
});
export type FlowHold = typeof FlowHold.Type;

/** A `flow` entity on the `flows` stream. */
export const Flow = Schema.Struct({
  id: FlowId,
  name: TrimmedNonEmptyString,
  /** True while its triggers are live. */
  enabled: Schema.Boolean,
  /** When it was last turned on from off; its GitHub triggers hear from then. */
  enabledAt: Schema.optional(IsoDateTime),
  /** New each time it is turned on from off, so two turnings on in one second differ. */
  enabledId: Schema.optional(Schema.String),
  /** Runs at once; extra triggers while one runs coalesce into one more run. */
  concurrency: Schema.Literal(1),
  /**
   * Whether its runs keep the values their triggers passed on (a turn's answer, a page's
   * text, a comment), and what nodes built from them, in what they store. Absent means kept.
   * When false, nodes downstream still get them within the run, and the run's nodes
   * list the outputs it did not keep in `notKept`.
   */
  keepTriggerValues: Schema.optional(Schema.Boolean),
  owner: FlowOwner,
  held: Schema.NullOr(FlowHold),
  /** Why a trigger cannot be watched just now (GitHub unreachable); the flow stays armed. */
  triggerError: Schema.optional(Schema.NullOr(Schema.String)),
  createdAt: IsoDateTime,
  updatedAt: IsoDateTime,
});
export type Flow = typeof Flow.Type;

export const FlowPosition = Schema.Struct({ x: Schema.Finite, y: Schema.Finite });
export type FlowPosition = typeof FlowPosition.Type;

/** Where a node came from: the user, or the plugin that shipped its flow. */
export const FlowOrigin = Schema.Literals(["user", "plugin"]);
export type FlowOrigin = typeof FlowOrigin.Type;

/** A `flowNode` entity on `flowStreamId(flowId)`. */
export const FlowNode = Schema.Struct({
  id: FlowNodeId,
  flowId: FlowId,
  /** A node type from `flow.nodeTypes`: `"trigger.slack"`, or `"<pluginId>.<type>"`. */
  type: TrimmedNonEmptyString,
  /** Null shows the node type's label. */
  label: Schema.NullOr(Schema.String),
  /** Values for the node type's `config` fields, by key. */
  config: Schema.Record(Schema.String, Schema.Unknown),
  position: FlowPosition,
  collapsed: Schema.Boolean,
  origin: FlowOrigin,
  /**
   * What the user changed on a plugin's node: `"config.<key>"` for each config key,
   * `"label"` and `"position"`.
   */
  overrides: Schema.Array(Schema.String),
  /**
   * The plugin's value of each override, keyed like `overrides`; a key the plugin has
   * no value for is left out, and so is `base` when no override has one.
   */
  base: Schema.optional(Schema.Record(Schema.String, Schema.Unknown)),
  hidden: Schema.Boolean,
  /** The MC's: when a GitHub trigger was last pointed at its repository, or away. */
  boundAt: Schema.optional(Schema.String),
  /** The MC's: new each time the node is added or gets another type, settings or visibility. */
  revision: Schema.optional(Schema.String),
});
export type FlowNode = typeof FlowNode.Type;

/** One end of an edge: a node and the id of one of its ports. */
export const FlowPortRef = Schema.Struct({
  nodeId: FlowNodeId,
  port: TrimmedNonEmptyString,
});
export type FlowPortRef = typeof FlowPortRef.Type;

/** A `flowEdge` entity: an output port (`from`) feeding an input port (`to`). */
export const FlowEdge = Schema.Struct({
  id: FlowEdgeId,
  flowId: FlowId,
  from: FlowPortRef,
  to: FlowPortRef,
  origin: FlowOrigin,
  hidden: Schema.Boolean,
});
export type FlowEdge = typeof FlowEdge.Type;

export const FlowRunStatus = Schema.Literals([
  "queued",
  "running",
  "waiting",
  "completed",
  "failed",
  "cancelled",
]);
export type FlowRunStatus = typeof FlowRunStatus.Type;

export const FlowRunNodeStatus = Schema.Literals([
  "pending",
  "running",
  "waiting",
  "completed",
  "failed",
  "skipped",
  "cancelled",
]);
export type FlowRunNodeStatus = typeof FlowRunNodeStatus.Type;

/**
 * A `flowGrant` entity on `flowStreamId(flowId)`, id `<nodeId>:<permission>`: what the
 * user let one node do. It goes with its node, and `flow.revoke` takes it back.
 */
export const FlowGrant = Schema.Struct({
  id: TrimmedNonEmptyString,
  flowId: FlowId,
  nodeId: FlowNodeId,
  permission: TrimmedNonEmptyString,
  scope: FlowGrantScope,
  grantedAt: IsoDateTime,
});
export type FlowGrant = typeof FlowGrant.Type;

/**
 * A `flowMeter` entity on `flowStreamId(flowId)`, id the node's: what a node whose type
 * has `FlowNodeLimits` billed. `at` holds the epoch ms of each billed request still in
 * the window; `lastAt` when the run `runId`, the last that billed, first did. The MC
 * keeps it; a node's run refuses past its floor with a reason the run shows.
 */
export const FlowMeter = Schema.Struct({
  nodeId: FlowNodeId,
  runId: FlowRunId,
  lastAt: Schema.Finite,
  at: Schema.Array(Schema.Finite),
});
export type FlowMeter = typeof FlowMeter.Type;

/** A person's answer to a proposal node. */
export const FlowDecision = Schema.Literals(["approved", "rejected"]);
export type FlowDecision = typeof FlowDecision.Type;

/** What one node did in a run. Its status changes ride progress patches. */
export const FlowRunNode = Schema.Struct({
  status: FlowRunNodeStatus,
  startedAt: Schema.optional(IsoDateTime),
  endedAt: Schema.optional(IsoDateTime),
  error: Schema.optional(Schema.String),
  /** Its output, cut to `FLOW_LIMITS.previewBytes`; `flow.run.value` has the whole. */
  preview: Schema.optional(Schema.String),
  /**
   * Its output ports the run did not keep, because they can carry its trigger's values and
   * the flow does not keep them (`Flow.keepTriggerValues`).
   */
  notKept: Schema.optional(Schema.Array(Schema.String)),
  /** The thread it started, if it started one. */
  threadId: Schema.optional(ThreadId),
  /** A for each's items' threads, by item number, while their turns go on. */
  itemThreads: Schema.optional(Schema.Record(Schema.String, ThreadId)),
  counts: Schema.optional(Schema.Record(Schema.String, Schema.Finite)),
  /**
   * What a proposal node proposes, cut to `FLOW_LIMITS.previewBytes`. While the node waits
   * on it, a person decides it with `flow.run.decide`, and the run outlives an MC restart.
   * Gone once decided in a flow that does not keep its trigger's values.
   */
  proposal: Schema.optional(Schema.String),
  decision: Schema.optional(FlowDecision),
});
export type FlowRunNode = typeof FlowRunNode.Type;

/** What fired a run: the source node, its dedupe key, and a line saying what happened. */
export const FlowRunTrigger = Schema.Struct({
  nodeId: FlowNodeId,
  key: Schema.String,
  summary: Schema.String,
  /** A person asked for the run. With an agent's (`trigger.mcpTool`), it is spared a floor's interval. */
  byHand: Schema.optional(Schema.Boolean),
});
export type FlowRunTrigger = typeof FlowRunTrigger.Type;

/**
 * A `flowRun` entity: a run's receipt. The MC keeps the last `FLOW_LIMITS.runsKept` runs
 * per flow, and fails a run it restarted during with "The MC restarted during this run."
 */
export const FlowRun = Schema.Struct({
  id: FlowRunId,
  flowId: FlowId,
  trigger: FlowRunTrigger,
  status: FlowRunStatus,
  startedAt: IsoDateTime,
  endedAt: Schema.NullOr(IsoDateTime),
  error: Schema.NullOr(Schema.String),
  nodes: Schema.Record(Schema.String, FlowRunNode),
});
export type FlowRun = typeof FlowRun.Type;

// The node type catalog

export const FlowNodeCategory = Schema.Literals([
  "trigger",
  "read",
  "transform",
  "ai",
  "human",
  "effect",
  "control",
]);
export type FlowNodeCategory = typeof FlowNodeCategory.Type;

/** A source starts runs (triggers), a step takes inputs and gives outputs, a sink only takes. */
export const FlowNodeRole = Schema.Literals(["source", "step", "sink"]);
export type FlowNodeRole = typeof FlowNodeRole.Type;

export const FlowInputPort = Schema.Struct({
  id: TrimmedNonEmptyString,
  label: TrimmedNonEmptyString,
  type: FlowPortType,
  /** A node runs once every input that is not optional has a value. */
  optional: Schema.Boolean,
});
export type FlowInputPort = typeof FlowInputPort.Type;

export const FlowOutputPort = Schema.Struct({
  id: TrimmedNonEmptyString,
  label: TrimmedNonEmptyString,
  type: FlowPortType,
});
export type FlowOutputPort = typeof FlowOutputPort.Type;

/**
 * The floor of a node type that bills by the request (`aws.billing`): at most `requests`
 * of what `billed` names (the run's `counts` keys) in any `windowMinutes`, and, on a run
 * no person or agent asked for, none sooner than `minIntervalMinutes` after the node last
 * billed. The MC holds each node of the type to it across runs and restarts.
 */
export const FlowNodeLimits = Schema.Struct({
  billed: Schema.Array(Schema.String),
  /** What a request is called: "Cost Explorer requests". */
  unit: Schema.optional(Schema.String),
  requests: Schema.optional(Schema.Int),
  windowMinutes: Schema.optional(Schema.Int),
  minIntervalMinutes: Schema.optional(Schema.Int),
});
export type FlowNodeLimits = typeof FlowNodeLimits.Type;

export const FlowNodeTypeSpec = Schema.Struct({
  /** `"trigger.manual"` for a core type, `"<pluginId>.<type>"` for a plugin's. */
  type: TrimmedNonEmptyString,
  label: TrimmedNonEmptyString,
  description: Schema.String,
  category: FlowNodeCategory,
  role: FlowNodeRole,
  /** Null for the core's own node types. */
  pluginId: Schema.NullOr(TrimmedNonEmptyString),
  inputs: Schema.Array(FlowInputPort),
  outputs: Schema.Array(FlowOutputPort),
  /** Settings-shaped fields, so the node inspector reuses the settings rows. */
  config: Schema.Array(PluginSettingField),
  /** What the node needs to be allowed to do (plugin permission ids). */
  permissions: Schema.Array(Schema.String),
  /** Null unless the type bills by the request. */
  limits: Schema.optional(Schema.NullOr(FlowNodeLimits)),
});
export type FlowNodeTypeSpec = typeof FlowNodeTypeSpec.Type;

// RPC payloads and results

export const FlowNodeTypesInput = Schema.Struct({});
export type FlowNodeTypesInput = typeof FlowNodeTypesInput.Type;

export const FlowNodeTypesResult = Schema.Struct({ nodeTypes: Schema.Array(FlowNodeTypeSpec) });
export type FlowNodeTypesResult = typeof FlowNodeTypesResult.Type;

export const FlowCreateInput = Schema.Struct({ name: TrimmedNonEmptyString });
export type FlowCreateInput = typeof FlowCreateInput.Type;

export const FlowIdResult = Schema.Struct({ flowId: FlowId });
export type FlowIdResult = typeof FlowIdResult.Type;

export const FlowRenameInput = Schema.Struct({ flowId: FlowId, name: TrimmedNonEmptyString });
export type FlowRenameInput = typeof FlowRenameInput.Type;

export const FlowDeleteInput = Schema.Struct({ flowId: FlowId });
export type FlowDeleteInput = typeof FlowDeleteInput.Type;

export const FlowSetEnabledInput = Schema.Struct({ flowId: FlowId, enabled: Schema.Boolean });
export type FlowSetEnabledInput = typeof FlowSetEnabledInput.Type;

export const FlowSetKeepTriggerValuesInput = Schema.Struct({
  flowId: FlowId,
  keepTriggerValues: Schema.Boolean,
});
export type FlowSetKeepTriggerValuesInput = typeof FlowSetKeepTriggerValuesInput.Type;

/** What an edit that names no new entity answers. */
export const FlowAck = Schema.Struct({});
export type FlowAck = typeof FlowAck.Type;

export const FlowNodeAddInput = Schema.Struct({
  flowId: FlowId,
  type: TrimmedNonEmptyString,
  position: FlowPosition,
  config: Schema.optional(Schema.Record(Schema.String, Schema.Unknown)),
  label: Schema.optional(Schema.NullOr(Schema.String)),
});
export type FlowNodeAddInput = typeof FlowNodeAddInput.Type;

export const FlowNodeAddResult = Schema.Struct({ nodeId: FlowNodeId });
export type FlowNodeAddResult = typeof FlowNodeAddResult.Type;

/** `config` is partial: the keys it names are set, a null value clears one, the rest stay. */
export const FlowNodeUpdateInput = Schema.Struct({
  flowId: FlowId,
  nodeId: FlowNodeId,
  config: Schema.optional(Schema.Record(Schema.String, Schema.Unknown)),
  label: Schema.optional(Schema.NullOr(Schema.String)),
  collapsed: Schema.optional(Schema.Boolean),
});
export type FlowNodeUpdateInput = typeof FlowNodeUpdateInput.Type;

/** Sent once per drop, never per drag frame; one call moves every node dropped. */
export const FlowNodeMoveInput = Schema.Struct({
  flowId: FlowId,
  moves: Schema.Array(Schema.Struct({ nodeId: FlowNodeId, position: FlowPosition })),
});
export type FlowNodeMoveInput = typeof FlowNodeMoveInput.Type;

/** Removes the nodes and every edge touching them. */
export const FlowNodeRemoveInput = Schema.Struct({
  flowId: FlowId,
  nodeIds: Schema.Array(FlowNodeId),
});
export type FlowNodeRemoveInput = typeof FlowNodeRemoveInput.Type;

export const FlowEdgeConnectInput = Schema.Struct({
  flowId: FlowId,
  from: FlowPortRef,
  to: FlowPortRef,
});
export type FlowEdgeConnectInput = typeof FlowEdgeConnectInput.Type;

export const FlowEdgeConnectResult = Schema.Struct({ edgeId: FlowEdgeId });
export type FlowEdgeConnectResult = typeof FlowEdgeConnectResult.Type;

export const FlowEdgeDisconnectInput = Schema.Struct({
  flowId: FlowId,
  edgeIds: Schema.Array(FlowEdgeId),
});
export type FlowEdgeDisconnectInput = typeof FlowEdgeDisconnectInput.Type;

/**
 * Runs the flow now. `nodeId` names the trigger to fire; without it the flow's manual
 * triggers fire, or every trigger when it has none. `inputs` become the trigger's event.
 */
export const FlowRunNowInput = Schema.Struct({
  flowId: FlowId,
  nodeId: Schema.optional(FlowNodeId),
  inputs: Schema.optional(Schema.Record(Schema.String, Schema.Unknown)),
});
export type FlowRunNowInput = typeof FlowRunNowInput.Type;

export const FlowRunNowResult = Schema.Struct({ runId: FlowRunId });
export type FlowRunNowResult = typeof FlowRunNowResult.Type;

export const FlowRunCancelInput = Schema.Struct({ flowId: FlowId, runId: FlowRunId });
export type FlowRunCancelInput = typeof FlowRunCancelInput.Type;

/** Decides the proposal the run's node `nodeId` waits on, once. */
export const FlowRunDecideInput = Schema.Struct({
  flowId: FlowId,
  runId: FlowRunId,
  nodeId: FlowNodeId,
  decision: FlowDecision,
});
export type FlowRunDecideInput = typeof FlowRunDecideInput.Type;

/** One node output of a kept run, whole (at most `FLOW_LIMITS.valueBytes`). */
export const FlowRunValueInput = Schema.Struct({
  flowId: FlowId,
  runId: FlowRunId,
  nodeId: FlowNodeId,
  port: TrimmedNonEmptyString,
});
export type FlowRunValueInput = typeof FlowRunValueInput.Type;

export const FlowRunValueResult = Schema.Struct({
  type: FlowPortType,
  value: Schema.Unknown,
});
export type FlowRunValueResult = typeof FlowRunValueResult.Type;

export const FlowMermaidInput = Schema.Struct({ flowId: FlowId });
export type FlowMermaidInput = typeof FlowMermaidInput.Type;

/** The flow as Mermaid flowchart text, for clients that show a picture instead of a canvas. */
export const FlowMermaidResult = Schema.Struct({ text: Schema.String });
export type FlowMermaidResult = typeof FlowMermaidResult.Type;

// A plugin's flows: what the user changed on one, and the way back

/** Puts the plugin's nodes back as the plugin ships them; nodes it no longer has go. */
export const FlowNodeResetInput = Schema.Struct({
  flowId: FlowId,
  nodeIds: Schema.Array(FlowNodeId),
});
export type FlowNodeResetInput = typeof FlowNodeResetInput.Type;

/** Puts a plugin's flow back as the plugin ships it, forgetting every change. */
export const FlowResetInput = Schema.Struct({ flowId: FlowId });
export type FlowResetInput = typeof FlowResetInput.Type;

/** A copy the user owns, turned off; a plugin's update never touches it. */
export const FlowDuplicateInput = Schema.Struct({ flowId: FlowId, name: TrimmedNonEmptyString });
export type FlowDuplicateInput = typeof FlowDuplicateInput.Type;
/**
 * Lets the node do what `scope` names under `permission`, replacing its earlier grant. A
 * flow held for grants runs again once none is missing.
 */
export const FlowGrantInput = Schema.Struct({
  flowId: FlowId,
  nodeId: FlowNodeId,
  permission: TrimmedNonEmptyString,
  scope: FlowGrantScope,
});
export type FlowGrantInput = typeof FlowGrantInput.Type;

/** Takes a node's grant back: it stops at its next call, and the flow is held for it. */
export const FlowRevokeInput = Schema.Struct({
  flowId: FlowId,
  nodeId: FlowNodeId,
  permission: TrimmedNonEmptyString,
});
export type FlowRevokeInput = typeof FlowRevokeInput.Type;

// Errors

/** No such flow, or no such node, edge, run or value in it. */
export class FlowNotFound extends Schema.TaggedError<FlowNotFound>()("FlowNotFound", {
  message: Schema.String,
}) {}

/** The node type is not in the catalog (a plugin that is off or gone). */
export class FlowNodeTypeUnknown extends Schema.TaggedError<FlowNodeTypeUnknown>()(
  "FlowNodeTypeUnknown",
  {
    message: Schema.String,
    type: Schema.String,
  },
) {}

/**
 * An edge the flow cannot hold: it would make a loop (`cycle`), its ends carry different
 * types (`type`), a port is not on its node or is not that side's (`port`), or a node is
 * not in the flow (`node`).
 */
export class FlowEdgeRefused extends Schema.TaggedError<FlowEdgeRefused>()("FlowEdgeRefused", {
  message: Schema.String,
  reason: Schema.Literals(["cycle", "type", "port", "node"]),
}) {}

/** The flow is held and cannot run until what `hold` names is settled. */
export class FlowHeld extends Schema.TaggedError<FlowHeld>()("FlowHeld", {
  message: Schema.String,
  hold: FlowHold,
}) {}
