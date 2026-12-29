import type { ProjectId } from "@hal-c2/contracts";

import type { TuiClient } from "../connection.ts";

/** What a thread's worktree is now: deleted from disk, or on no branch, whatever the thread says. */
export type WorktreeState = "gone" | "detached";

/** A worktree on the machine of its project: two machines can have one path. */
export interface Worktree {
  readonly cwd: string;
  readonly projectId: string;
}

const keyOf = ({ cwd, projectId }: Worktree) => JSON.stringify([projectId, cwd]);

/**
 * The worktrees of the threads on screen, each followed only while one of its rows shows.
 * What was last heard of a worktree stands until it is followed again, so a row scrolled
 * back does not show the old branch for a moment.
 */
export function createWorktreeStates(
  client: Pick<TuiClient, "subscribeVcsStatus">,
  changed: () => void,
) {
  const heard = new Map<string, WorktreeState>();
  const followed = new Map<string, () => void>();
  return {
    /** Null while nothing says the thread's own words about its branch are stale. */
    stateOf: (worktree: Worktree): WorktreeState | null => heard.get(keyOf(worktree)) ?? null,
    follow: (worktrees: ReadonlyArray<Worktree>) => {
      const shown = new Map(worktrees.map((worktree) => [keyOf(worktree), worktree]));
      for (const [key, stop] of followed) {
        if (shown.has(key)) continue;
        followed.delete(key);
        stop();
      }
      for (const [key, { cwd, projectId }] of shown) {
        if (followed.has(key)) continue;
        // A client that has the status says it while it is being subscribed to.
        followed.set(key, () => {});
        const stop = client.subscribeVcsStatus(
          cwd,
          ({ isRepo, refName }) => {
            const state = !isRepo ? "gone" : refName === null ? "detached" : undefined;
            if (state === heard.get(key)) return;
            if (state) heard.set(key, state);
            else heard.delete(key);
            changed();
          },
          projectId as ProjectId,
        );
        if (followed.has(key)) followed.set(key, stop);
        else stop();
      }
    },
  };
}
