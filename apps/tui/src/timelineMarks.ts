import type {
  OrchestrationV2IdleCompaction,
  OrchestrationV2ThreadProjection,
} from "@hal-c2/contracts";

import type { WorkLogEntry } from "./worklog.ts";
import { formatDuration } from "./timeline.ts";

// What the timeline marks beside the conversation itself: a model that changed, a compaction
// under way, a handoff to come. The rows are drawn by timelineState.ts.

export const HANDOFF_PENDING = "Context handoff pending";

/** Which model or effort changed, by the message it took effect on, in the MC's own words. */
export const selectionChanges = (
  items: OrchestrationV2ThreadProjection["turnItems"],
): ReadonlyMap<string, string> =>
  new Map(
    items.flatMap((item) =>
      item.type === "user_message" && item.selectionChange
        ? [[item.messageId as string, item.selectionChange] as const]
        : [],
    ),
  );

/**
 * The provider instance the latest run went to, one still starting included. A queued run has
 * not gone anywhere yet, and a rewound one is no longer on the thread.
 */
export const ranOnInstance = (runs: OrchestrationV2ThreadProjection["runs"]): string | null =>
  runs
    .filter((run) => run.status !== "queued" && run.status !== "rolled_back")
    .reduce<(typeof runs)[number] | null>(
      (latest, run) => (latest === null || run.ordinal > latest.ordinal ? run : latest),
      null,
    )?.providerInstanceId ?? null;

/** Why the MC compacts an idle thread, in the words its own row for it has. */
export const IDLE_COMPACTING: Record<OrchestrationV2IdleCompaction, string> = {
  onReturn: "Compacting after being idle…",
  beforeCacheExpires: "Compacting before the cache expires…",
};

/** "Compacting for 12s" of a compaction under way; null for every other row. */
export function compactingLabel(entry: WorkLogEntry, nowMs: number): string | null {
  const item = entry.item;
  if (item?.type !== "compaction" || (item.status !== "running" && item.status !== "pending"))
    return null;
  // The row's own time is the start when the MC knows it.
  const started = item.startedAt ? Date.parse(entry.createdAt) : Number.NaN;
  if (Number.isNaN(started)) return "Compacting…";
  const seconds = Math.max(0, Math.floor((nowMs - started) / 1000));
  return `Compacting for ${seconds === 0 ? "0s" : formatDuration(seconds * 1000)}`;
}

/** The latest notice of HAL-C2's own whose row opens into the prompt the agent received. */
export function latestPromptNotice(
  activities: ReadonlyArray<{ readonly id: string; readonly payload: unknown }>,
): string | null {
  return (
    activities.findLast(({ payload }) => {
      const item = (payload as { turnItem?: Record<string, unknown> } | null)?.turnItem;
      return item?.type === "notification" && typeof item.prompt === "string";
    })?.id ?? null
  );
}
