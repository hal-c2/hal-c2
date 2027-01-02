import type { OrchestrationThread, ThreadId } from "@hal-c2/contracts";

import type { TuiClient } from "../connection.ts";

interface Away {
  detail: OrchestrationThread | null;
  stop: () => void;
}

/** Threads read beside the one on screen; `changed` runs when one of them says something new. */
export function createAwayThreads(client: Pick<TuiClient, "subscribeThread">, changed: () => void) {
  const reading = new Map<string, Away>();
  return {
    has: (threadId: string): boolean => reading.has(threadId),
    detail: (threadId: string): OrchestrationThread | null => reading.get(threadId)?.detail ?? null,
    /** Reads exactly the threads of `ids` from here on. */
    follow: (ids: ReadonlySet<string>) => {
      for (const [id, away] of reading) {
        if (ids.has(id)) continue;
        reading.delete(id);
        away.stop();
      }
      for (const id of ids) {
        if (reading.has(id)) continue;
        const away: Away = { detail: null, stop: () => {} };
        reading.set(id, away);
        const stop = client.subscribeThread(
          id as ThreadId,
          (thread) => {
            if (reading.get(id) !== away) return;
            away.detail = thread;
            changed();
          },
          { beside: true },
        );
        // What it said at once may have been all there was to know.
        if (reading.get(id) === away) away.stop = stop;
        else stop();
      }
    },
  };
}
