import type { OrchestrationThread } from "@hal-c2/contracts";

/** The title the MC gives the error item a failed worktree preparation leaves on its run. */
export const WORKSPACE_PREPARATION_FAILED = "Workspace preparation failed";

/**
 * The thread's latest run failed in its workspace preparation: the MC's error item for it
 * is what the timeline shows, with its reason. False once the run has gone on (a retry
 * that worked) or when the latest run failed for another reason.
 */
export function workspacePreparationFailed(
  thread: Pick<OrchestrationThread, "activities" | "latestTurn"> | null,
): boolean {
  const run = thread?.latestTurn?.turnId;
  if (!thread || !run || thread.latestTurn?.state !== "error") return false;
  return thread.activities.some((activity) => {
    if (activity.turnId !== run) return false;
    const item = (activity.payload as { turnItem?: { type?: string; title?: string } } | null)
      ?.turnItem;
    return item?.type === "error" && item.title === WORKSPACE_PREPARATION_FAILED;
  });
}
