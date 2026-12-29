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

/** What started a run the user did not, by the MC's kind (`latestRunWokenBy`), as an alert says it. */
const STARTED_BY: Readonly<Record<string, string>> = {
  monitor: "monitor",
  background_command: "background command",
  background_task: "background work",
  delegated_task: "delegated task",
  pull_request: "pull request",
  scheduled_task: "scheduled task",
  usage_limit: "after a usage limit",
  restart: "after a restart",
};

/** What started the latest run when the user did not; null where the MC names nothing. */
export function startedBy({ latestRunWokenBy: kind }: ShellThread): string | null {
  if (kind === undefined) return null;
  return Object.hasOwn(STARTED_BY, kind) ? STARTED_BY[kind]! : "automatic";
}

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

/** In `announced` while the thread is done, and through the wakes that find it so. */
const atRest = (thread: ShellThread) => `at-rest:${thread.id}`;

/** What the thread waits on the user for that they were not told of yet; they are now. */
function newRequests(thread: ShellThread, announced: Set<string>) {
  return (thread.openRequests ?? []).filter(({ id }) => {
    const known = announced.has(`request:${id}`);
    announced.add(`request:${id}`);
    return !known;
  });
}

/**
 * The transitions between two shell snapshots worth an alert, oldest first.
 * `announced` holds what was already seen: the finished turns, so a turn that is held again
 * and released does not alert twice, and the requests, so each is told once however the row
 * changes while it waits. A subagent's own thread raises none, as the MC's do not:
 * what it asks shows, and alerts, on the thread that delegated to it. A thread that was done
 * and is woken by its monitor's lines is still done: that is no news until the monitor ends.
 */
export function threadTransitions(
  before: ReadonlyArray<ShellThread> | null,
  after: ReadonlyArray<ShellThread>,
  announced: Set<string> = new Set(),
): Array<{ readonly thread: ShellThread; readonly kind: AlertKind }> {
  const previous = new Map((before ?? []).map((thread) => [thread.id, thread]));
  for (const thread of previous.values()) {
    const finished = finishedTurn(thread);
    if (finished) announced.add(finished).add(atRest(thread));
    if (!isSubagentThread(thread)) newRequests(thread, announced);
  }
  const events: Array<{ thread: ShellThread; kind: AlertKind }> = [];
  for (const thread of after) {
    const was = previous.get(thread.id);
    const finished = finishedTurn(thread);
    const turn = thread.latestTurn;
    const woken = thread.latestRunAutomatic === true && announced.has(atRest(thread));
    const news =
      finished !== null && !announced.has(finished) && !(woken && thread.monitored === true);
    if (finished) announced.add(finished);
    if (finished || (woken && turn?.state === "running")) announced.add(atRest(thread));
    else announced.delete(atRest(thread));
    if (isSubagentThread(thread)) continue;
    const [asks] = newRequests(thread, announced);
    if (!was || thread.archivedAt) continue;
    const turnChanged =
      turn !== null &&
      (was.latestTurn?.turnId !== turn.turnId || was.latestTurn?.state !== turn.state);
    if (news) events.push({ thread, kind: "completed" });
    // A secret is asked for as a question is.
    if (asks) events.push({ thread, kind: asks.kind === "approval" ? "approval" : "input" });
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
    // Only the end of a run is news of it: what it asks for is the same whoever started it.
    const why = kind === "completed" || kind === "error" ? startedBy(thread) : null;
    next = [
      {
        id: nextId(),
        threadId: thread.id,
        ...alert,
        // Before the thread's name, whose end a narrow pane cuts.
        title: why === null ? alert.title : `${alert.title} (${why})`,
        description: thread.title,
        updateKey: 0,
        actions: [{ id: OPEN_THREAD_ACTION, label: "Open", primary: true }],
      },
      ...next.filter((existing) => existing.threadId !== thread.id),
    ];
  }
  return next;
}
