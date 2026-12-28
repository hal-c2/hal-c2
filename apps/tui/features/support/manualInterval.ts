// A `setInterval` the scenario fires, for a timer whose ticks decide something: on a busy
// machine a short real one ticks again before the answer to its last tick is read.

export interface ManualInterval {
  /** Fires every such interval once. False when none is running any more. */
  tick(): boolean;
  restore(): void;
}

/** Takes over the intervals of exactly `ms` started from now on; others run as they do. */
export function manualInterval(ms: number): ManualInterval {
  const { setInterval: start, clearInterval: stop } = globalThis;
  const running = new Map<unknown, () => void>();
  globalThis.setInterval = ((run: () => void, delay?: number, ...rest: []) => {
    if (delay !== ms) return start(run, delay, ...rest);
    const timer = {};
    running.set(timer, run);
    return timer;
  }) as typeof setInterval;
  globalThis.clearInterval = ((timer?: Parameters<typeof stop>[0]) => {
    if (!running.delete(timer)) stop(timer);
  }) as typeof clearInterval;
  return {
    tick: () => {
      for (const run of [...running.values()]) run();
      return running.size > 0;
    },
    restore: () => {
      globalThis.setInterval = start;
      globalThis.clearInterval = stop;
    },
  };
}
