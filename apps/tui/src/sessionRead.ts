/**
 * Reading what the user's session may do (`/api/auth/session`) from an MC that
 * may be slow to describe it (upstream #25526), as the desktop does
 * (`apps/desktop/shell/src/auth_session.rs`).
 *
 * Each attempt waits longer than the one before, up to `SESSION_WAITS_MS`'s
 * last. An attempt that lapses unanswered is asked again; its request stays
 * out, and the first answer from any attempt settles the read. A refusal
 * (`SessionRefused`) settles it at once. A request that fails without an
 * answer (the connection closed first) is not a refusal: its attempt's wait
 * runs on. Only the last attempt lapsing unanswered, or a refusal, rejects,
 * with a sentence the user can read.
 */

/** How long each attempt waits for its answer, in ms. */
export const SESSION_WAITS_MS: ReadonlyArray<number> = [6_000, 12_000, 24_000, 48_000, 60_000];

/** The MC answered and would not describe the session; `message` is its reason. */
export class SessionRefused extends Error {}

/** The clock the attempts wait on; a test passes its own. */
export interface SessionTimers {
  readonly set: (run: () => void, ms: number) => unknown;
  readonly clear: (handle: unknown) => void;
}

const realTimers: SessionTimers = {
  set: (run, ms) => setTimeout(run, ms),
  clear: (handle) => clearTimeout(handle as ReturnType<typeof setTimeout>),
};

function refused(message: string): string {
  const reason = message.trim().replace(/\.+$/, "");
  return reason === ""
    ? "This environment refused to describe your session."
    : `This environment refused to describe your session: ${reason}.`;
}

/**
 * Ask with `ask` until it answers, by the waits above. `ask` gets a signal
 * that aborts once the read settled, so the requests still out can be let go.
 */
export function readSession<T>(
  ask: (signal: AbortSignal) => Promise<T>,
  timers: SessionTimers = realTimers,
): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    const done = new AbortController();
    let timer: unknown = null;
    const settle = (finish: () => void) => {
      if (done.signal.aborted) return;
      if (timer !== null) timers.clear(timer);
      done.abort();
      finish();
    };
    const attempt = (index: number) => {
      const wait = SESSION_WAITS_MS[index]!;
      timer = timers.set(() => {
        timer = null;
        if (done.signal.aborted) return;
        if (index + 1 < SESSION_WAITS_MS.length) attempt(index + 1);
        else {
          settle(() =>
            reject(
              new Error(
                `This environment did not describe your session within ${wait / 1000} seconds.`,
              ),
            ),
          );
        }
      }, wait);
      ask(done.signal).then(
        (answer) => settle(() => resolve(answer)),
        (cause: unknown) => {
          // Unanswered: the attempt's wait runs on and asks again.
          if (cause instanceof SessionRefused) {
            settle(() => reject(new Error(refused(cause.message))));
          }
        },
      );
    };
    attempt(0);
  });
}
