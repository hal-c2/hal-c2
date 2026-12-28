import type { TuiThreadShell } from "./orchestrationV2Adapter.ts";

/** What a resumed limited thread is told, as the MC's own resume at the reset says it. */
export const CONTINUE_PROMPT = "Continue where you left off.";

type LimitFacts = Pick<
  TuiThreadShell,
  | "lastErrorClass"
  | "latestTurn"
  | "session"
  | "settledOverride"
  | "archivedAt"
  | "hasPendingApprovals"
  | "hasPendingUserInput"
>;

/**
 * The run a usage limit ended, while the user can go on from it: the thread is at rest on
 * it, not settled, and asks the user nothing. Null for any other thread.
 */
export function limitedRun(row: LimitFacts | null | undefined): string | null {
  if (row?.lastErrorClass !== "usage_limit" || row.latestTurn?.state !== "error") return null;
  const status = row.session?.status;
  if (status === "running" || status === "starting") return null;
  if (row.settledOverride === "settled" || row.archivedAt) return null;
  if (row.hasPendingApprovals || row.hasPendingUserInput) return null;
  return row.latestTurn.turnId as string;
}
