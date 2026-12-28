import type { ShellDesktopNotification, ShellNotification } from "@hal-c2/contracts/shell";

import type { OrchestrationShellSnapshot } from "../connection.ts";
import { isSubagentThread } from "../orchestrationV2Adapter.ts";

// In-app alerts for threads the user is not looking at, published under
// `notifications` (the desktop toast contract). Mirrors the web's
// createDesktopNotificationTracker: only transitions raise an alert, never the
// state a thread was already in when the client connected.

type ShellThread = OrchestrationShellSnapshot["threads"][number];
type AlertKind = ShellDesktopNotification["kind"];

const ALERTS: Partial<Record<AlertKind, Pick<ShellNotification, "type" | "title">>> = {
  completed: { type: "success", title: "Thread completed" },
  approval: { type: "warning", title: "Approval needed" },
  input: { type: "warning", title: "Input needed" },
  error: { type: "error", title: "Thread failed" },
};

export interface ThreadAlert extends ShellNotification {
  readonly threadId: string;
}

export const OPEN_THREAD_ACTION = "open";

/**
 * The latest turn once the thread is done with it. A turn that ended while background
 * work or a pull request watch still holds the thread is not: the MC's alerts wait
 * for that too (HalC2.Push.Alerts).
 */
function finishedTurn(thread: ShellThread): string | null {
  if (thread.latestTurn?.state !== "completed" || thread.backgroundLiveness != null) return null;
  return `${thread.id}:${thread.latestTurn.turnId}`;
}

/**
 * The transitions between two shell snapshots worth an alert, oldest first.
 * `announced` holds the finished turns already seen, so a turn that is held again
 * and released does not alert twice. A subagent's own thread raises none, as the MC's do not:
 * what it asks shows, and alerts, on the thread that delegated to it.
 */
export function threadTransitions(
  before: ReadonlyArray<ShellThread> | null,
  after: ReadonlyArray<ShellThread>,
  announced: Set<string> = new Set(),
): Array<{ readonly thread: ShellThread; readonly kind: AlertKind }> {
  const previous = new Map((before ?? []).map((thread) => [thread.id, thread]));
  for (const thread of previous.values()) {
    const finished = finishedTurn(thread);
    if (finished) announced.add(finished);
  }
  const events: Array<{ thread: ShellThread; kind: AlertKind }> = [];
  for (const thread of after) {
    const was = previous.get(thread.id);
    const finished = finishedTurn(thread);
    const news = finished !== null && !announced.has(finished);
    if (finished) announced.add(finished);
    if (!was || thread.archivedAt || isSubagentThread(thread)) continue;
    const turn = thread.latestTurn;
    const turnChanged =
      turn !== null &&
      (was.latestTurn?.turnId !== turn.turnId || was.latestTurn?.state !== turn.state);
    if (news) events.push({ thread, kind: "completed" });
    if (thread.hasPendingApprovals && !was.hasPendingApprovals)
      events.push({ thread, kind: "approval" });
    if (thread.hasPendingUserInput && !was.hasPendingUserInput)
      events.push({ thread, kind: "input" });
    if (turnChanged && turn.state === "error") events.push({ thread, kind: "error" });
  }
  return events;
}

/**
 * Fold new transitions into the alert list: a newer alert for a thread
 * replaces its older one, the viewed thread never alerts, newest first. None is
 * dropped for room: the list leaves only by opening or dismissing, and the
 * view decides how many rows to show.
 */
export function nextThreadAlerts(
  alerts: ReadonlyArray<ThreadAlert>,
  transitions: ReturnType<typeof threadTransitions>,
  viewedThreadId: string | null,
  nextId: () => string,
): ReadonlyArray<ThreadAlert> {
  let next = [...alerts];
  for (const { thread, kind } of transitions) {
    const alert = ALERTS[kind];
    if (!alert || thread.id === viewedThreadId) continue;
    next = [
      {
        id: nextId(),
        threadId: thread.id,
        ...alert,
        description: thread.title,
        updateKey: 0,
        actions: [{ id: OPEN_THREAD_ACTION, label: "Open", primary: true }],
      },
      ...next.filter((existing) => existing.threadId !== thread.id),
    ];
  }
  return next;
}
