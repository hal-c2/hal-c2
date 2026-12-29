// Whether the open thread says it is catching up with its MC. A running thread always has
// something to catch up on when it opens, so saying so at once would flicker on every open:
// the status waits, and once it shows it stays long enough to be read.

/** How long a catch-up goes on before it is said, and how long it is then said for at least. */
export const CATCH_UP_MS = 400;

export interface CatchUp {
  /** What the thread's MC said last; another thread, or none, drops what waits for the one before. */
  readonly follow: (threadId: string | null, catchingUp: boolean) => void;
  readonly shown: () => boolean;
  readonly stop: () => void;
}

export function createCatchUp(options: {
  readonly after: (ms: number, run: () => void) => () => void;
  /** The status came or went by itself, not by a `follow`. */
  readonly changed: () => void;
}): CatchUp {
  let thread: string | null = null;
  let behind = false;
  let shown = false;
  /** The one wait there is: for the status to show, or for the least time it shows. */
  let cancel: (() => void) | null = null;

  const wait = (run: () => void) => {
    cancel = options.after(CATCH_UP_MS, () => {
      cancel = null;
      run();
    });
  };
  const stop = () => {
    cancel?.();
    cancel = null;
    behind = false;
    shown = false;
  };
  const show = () => {
    shown = true;
    wait(() => {
      if (behind) return;
      shown = false;
      options.changed();
    });
    options.changed();
  };

  return {
    follow: (threadId, catchingUp) => {
      if (threadId !== thread) {
        stop();
        thread = threadId;
      }
      if (catchingUp === behind) return;
      behind = catchingUp;
      if (shown) {
        // Within its least time the wait takes it away.
        if (!behind && cancel === null) shown = false;
      } else if (behind) {
        wait(show);
      } else {
        cancel?.();
        cancel = null;
      }
    },
    shown: () => shown,
    stop,
  };
}
