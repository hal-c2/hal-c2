import type { TuiClient } from "../connection.ts";
import { printable } from "../controlCharacters.ts";

/** Enough of a branch's name to know it by; the working line has more to say. */
const SHOWN = 60;

/**
 * The branch the open thread's new worktree starts from, followed only while the MC prepares it.
 * It is the one the MC used, which is not the one asked for when that one was gone.
 */
export function createSetupBase(
  client: Pick<TuiClient, "subscribeWorktreeSetup">,
  changed: () => void,
) {
  let threadId: string | null = null;
  let base: string | null = null;
  let stop = () => {};
  return {
    base: () => base,
    /** `preparing` is the thread whose worktree is being made, or null. */
    follow: (preparing: string | null) => {
      if (preparing === threadId) return;
      stop();
      stop = () => {};
      threadId = preparing;
      base = null;
      if (preparing === null) return;
      stop = client.subscribeWorktreeSetup(preparing as never, (setup) => {
        if (threadId !== preparing) return;
        const named = setup?.baseRef ? printable(setup.baseRef).slice(0, SHOWN) : null;
        if (named === base) return;
        base = named;
        changed();
      });
    },
  };
}
