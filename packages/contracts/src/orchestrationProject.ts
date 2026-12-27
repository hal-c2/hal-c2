import * as Schema from "effect/Schema";

import { FolderPath, IsoDateTime, ProjectId, TrimmedNonEmptyString } from "./baseSchemas.ts";
import { RepositoryIdentity, ThreadEnvMode } from "./environment.ts";
import { ModelSelection } from "./modelSelection.ts";
import { RuntimeMode } from "./providerPolicy.ts";
import { ProjectIconOverride, ProjectScript } from "./project.ts";

/**
 * The project's containment tier, resolved by the MC that owns it so every
 * client in the cluster shows that MC's state. While `on`: `tier` is `os` or
 * `microvm` (absent means `os` on older MCs), with the `driver` there or the
 * `reason` it cannot make the tier. Turns fail saying that reason.
 */
export const ProjectAgentSandbox = Schema.Struct({
  on: Schema.Boolean,
  tier: Schema.optional(Schema.Literals(["off", "os", "microvm"])),
  driver: Schema.optional(TrimmedNonEmptyString),
  reason: Schema.optional(TrimmedNonEmptyString),
});
export type ProjectAgentSandbox = typeof ProjectAgentSandbox.Type;

/** Project summary shared by the V2 shell and application project APIs. */
export const OrchestrationProjectShell = Schema.Struct({
  id: ProjectId,
  title: TrimmedNonEmptyString,
  workspaceRoot: FolderPath,
  repositoryIdentity: Schema.optional(Schema.NullOr(RepositoryIdentity)),
  defaultModelSelection: Schema.NullOr(ModelSelection),
  /** What a new thread here gets, resolved by the MC that owns the project; absent from older MCs, and the selection until that MC has read its providers. Null: no provider can run. */
  newThreadModelSelection: Schema.optional(Schema.NullOr(ModelSelection)),
  /**
   * Present while `newThreadModelSelection` is the fallback model, in place of a default
   * whose provider is out of usage: that default, and when it has usage again (null when
   * the provider does not say). A thread that names the default still runs on it.
   */
  newThreadFallback: Schema.optional(
    Schema.Struct({
      defaultModelSelection: ModelSelection,
      resetsAt: Schema.NullOr(IsoDateTime),
    }),
  ),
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
  // Pinned projects lead the project pickers; archived ones leave them. Null or absent,
  // also from an older MC: neither.
  pinnedAt: Schema.optional(Schema.NullOr(IsoDateTime)),
  archivedAt: Schema.optional(Schema.NullOr(IsoDateTime)),
  createdAt: IsoDateTime,
  updatedAt: IsoDateTime,
});
export type OrchestrationProjectShell = typeof OrchestrationProjectShell.Type;
