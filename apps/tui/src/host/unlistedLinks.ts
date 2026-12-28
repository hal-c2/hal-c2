// Threads a message links to that the list does not have. The MC leaves older settled ones
// out of the list, so it is asked for those by id: one it has joins the list, which names
// the link, and one it does not have is gone.
import type { TuiClient } from "../connection.ts";

export interface UnlistedLinks {
  /** Asks for a thread, once; the links of one drawing are asked for together. */
  readonly ask: (threadId: string) => void;
  /** Whether the MC said it has no such thread. */
  readonly gone: (threadId: string) => boolean;
  /** A new list came: a thread that could not be asked for (offline) may be asked for again. */
  readonly listed: () => void;
}

export function createUnlistedLinks(options: {
  readonly client: Pick<TuiClient, "readSettledThreads">;
  /** The MC has no thread by one of the ids asked for. */
  readonly changed: () => void;
}): UnlistedLinks {
  const states = new Map<string, "asked" | "failed" | "found" | "gone">();
  let batch: string[] | null = null;

  const send = async (threadIds: string[]) => {
    const found = await options.client.readSettledThreads({ threadIds }).catch(() => null);
    for (const id of threadIds)
      states.set(id, found === null ? "failed" : found.includes(id) ? "found" : "gone");
    if (threadIds.some((id) => states.get(id) === "gone")) options.changed();
  };

  return {
    ask: (threadId) => {
      if (states.has(threadId)) return;
      states.set(threadId, "asked");
      if (batch) return void batch.push(threadId);
      const ids = (batch = [threadId]);
      queueMicrotask(() => {
        batch = null;
        void send(ids);
      });
    },
    gone: (threadId) => states.get(threadId) === "gone",
    listed: () => {
      for (const [id, state] of states) if (state === "failed") states.delete(id);
    },
  };
}
