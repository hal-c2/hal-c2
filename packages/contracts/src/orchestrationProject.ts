import * as Schema from "effect/Schema";

import { IsoDateTime, ProjectId, TrimmedNonEmptyString } from "./baseSchemas.ts";
import { RepositoryIdentity, ThreadEnvMode } from "./environment.ts";
import { ModelSelection } from "./modelSelection.ts";
import { RuntimeMode } from "./providerPolicy.ts";
import { ProjectIconOverride, ProjectScript } from "./project.ts";

/**
 * Whether a project's agents run in the OS sandbox, resolved by the MC that owns the
 * project (its settings and what its machine can do), so a client of any MC in the
 * cluster shows that MC's state. While `on`: the `driver` that makes it there
 * ("bubblewrap", "seatbelt"), or the `reason` that machine cannot, in which case its
 * turns fail saying so. Neither while the MC has not checked its machine yet.
 */
export const ProjectAgentSandbox = Schema.Struct({
  on: Schema.Boolean,
  driver: Schema.optional(TrimmedNonEmptyString),
  reason: Schema.optional(TrimmedNonEmptyString),
});
export type ProjectAgentSandbox = typeof ProjectAgentSandbox.Type;

/** Project summary shared by the V2 shell and application project APIs. */
export const OrchestrationProjectShell = Schema.Struct({
  id: ProjectId,
  title: TrimmedNonEmptyString,
  workspaceRoot: TrimmedNonEmptyString,
  repositoryIdentity: Schema.optional(Schema.NullOr(RepositoryIdentity)),
  defaultModelSelection: Schema.NullOr(ModelSelection),
  /** What a new thread here gets, resolved by the MC that owns the project; absent from older MCs, and the selection until that MC has read its providers. Null: no provider can run. */
  newThreadModelSelection: Schema.optional(Schema.NullOr(ModelSelection)),
  newThreadRuntimeMode: Schema.optional(RuntimeMode),
  /** Absent from MCs without the agent sandbox, which never sandbox. */
  agentSandbox: Schema.optional(ProjectAgentSandbox),
  // Per-project override for where new threads start. Null/absent means
  // "no override": clients fall back to hal-c2.json, then the global setting.
  defaultThreadEnvMode: Schema.optional(Schema.NullOr(ThreadEnvMode)),
  // Opt-in because background sync performs network I/O and may move the checkout.
  // Optional on the wire so cached snapshots from older servers still decode.
  autoPull: Schema.optional(Schema.Boolean),
  // Optional on the wire so cached snapshots from older servers still decode.
  faviconPath: Schema.optional(Schema.NullOr(TrimmedNonEmptyString)),
  projectIcon: Schema.optional(Schema.NullOr(ProjectIconOverride)),
  // Optional so cached snapshots from older MCs still decode; absent means trusted.
  trusted: Schema.optional(Schema.Boolean),
  scripts: Schema.Array(ProjectScript),
  createdAt: IsoDateTime,
  updatedAt: IsoDateTime,
});
export type OrchestrationProjectShell = typeof OrchestrationProjectShell.Type;
