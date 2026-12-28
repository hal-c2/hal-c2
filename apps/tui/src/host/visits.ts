import type { TuiClient } from "../connection.ts";
import type { TuiThreadShell } from "../orchestrationV2Adapter.ts";
import { isUnseen, visibleWokeAt } from "../theme.ts";

/** Activity in the open thread is told at most this often; a finished turn is told at once. */
export const VISIT_EVERY_MS = 5_000;

/**
 * Tells the MC what the user has seen (`thread.visit`), which is what clears Done, Failed and
 * Woke for a thread on every device: the open thread up to its newest change, once per change.
 * A thread marked unread while it is open stays unread until something new happens in it. An
 * MC that keeps no visits (no `lastVisitedAt` on its rows) is not told.
 */
export function createVisits(ctx: {
  readonly client: Pick<TuiClient, "visitThread">;
  /** The thread the conversation shows; null when something else is there. */
  readonly open: () => TuiThreadShell | null;
  /** The MC keeps visits (`capabilities.threadVisitedTracking`) and can be reached. */
  readonly ready: () => boolean;
  readonly now: () => string;
  readonly after: (ms: number, run: () => void) => () => void;
}) {
  // undefined until a thread was shown: the one the client starts on was not opened by the user.
  let shown: TuiThreadShell | undefined;
  let told = "";
  let toldAtMs = Number.NEGATIVE_INFINITY;
  let cancelLater: (() => void) | null = null;

  const visit = (threadId: string, visitedAt: string) =>
    ctx.client.visitThread(threadId as never, visitedAt);
  // A visit that is lost is told again with the thread's next change.
  const lost = () => {};

  /** Say the user saw that the thread woke; settles once the MC has it. */
  const dismissWoke = async (thread: TuiThreadShell) => {
    const wokeAt = visibleWokeAt(thread, ctx.now());
    if (wokeAt !== null) await visit(thread.id, wokeAt);
  };

  const sync = () => {
    cancelLater?.();
    cancelLater = null;
    const thread = ctx.open();
    if (!thread || !ctx.ready()) return;
    const { id, updatedAt, lastVisitedAt } = thread;
    // Opening a thread that woke is seeing that it did, as is leaving one that woke while open.
    if (shown !== undefined && shown.id !== id) {
      dismissWoke(shown).catch(lost);
      dismissWoke(thread).catch(lost);
    }
    shown = thread;
    if (lastVisitedAt === undefined) return;
    if (lastVisitedAt !== null && Date.parse(lastVisitedAt) >= Date.parse(updatedAt)) return;
    const change = `${id}\0${updatedAt}`;
    if (change === told) return;
    const nowMs = Date.parse(ctx.now());
    const finished = lastVisitedAt === null ? thread.latestTurn?.completedAt : isUnseen(thread);
    if (!finished && nowMs - toldAtMs < VISIT_EVERY_MS) {
      cancelLater = ctx.after(toldAtMs + VISIT_EVERY_MS - nowMs, sync);
      return;
    }
    told = change;
    toldAtMs = nowMs;
    visit(id, updatedAt).catch(lost);
  };

  return { sync, dismissWoke, dispose: () => cancelLater?.() };
}
