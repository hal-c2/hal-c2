import { describe, expect, it } from "bun:test";
import type { VcsStatusResult } from "@hal-c2/contracts";

import { createWorktreeStates } from "./worktreeStates.ts";

type Told = Pick<VcsStatusResult, "isRepo" | "refName">;

const HERE = { cwd: "/w/tax", projectId: "p1" };
/** The same path on another machine. */
const THERE = { cwd: "/w/tax", projectId: "p2" };

function setup(atOnce?: Told) {
  const open = new Map<string, (status: Told) => void>();
  const log: string[] = [];
  let changes = 0;
  const states = createWorktreeStates(
    {
      subscribeVcsStatus: (cwd, onStatus, projectId) => {
        const key = `${projectId} ${cwd}`;
        log.push(`+${key}`);
        open.set(key, onStatus as (status: Told) => void);
        if (atOnce) onStatus(atOnce as VcsStatusResult);
        return () => {
          log.push(`-${key}`);
          open.delete(key);
        };
      },
    },
    () => (changes += 1),
  );
  return { states, open, log, changes: () => changes };
}

describe("createWorktreeStates", () => {
  it("follows a worktree once while it shows, and stops when it no longer does", () => {
    const { states, log } = setup();
    states.follow([HERE, { ...HERE }]);
    states.follow([HERE, THERE]);
    states.follow([THERE]);
    states.follow([]);
    expect(log).toEqual(["+p1 /w/tax", "+p2 /w/tax", "-p1 /w/tax", "-p2 /w/tax"]);
  });

  it("tells one machine's deleted folder from another's at the same path", () => {
    const { states, open } = setup();
    states.follow([HERE, THERE]);
    open.get("p2 /w/tax")!({ isRepo: false, refName: null });
    expect([states.stateOf(HERE), states.stateOf(THERE)]).toEqual([null, "gone"]);
  });

  it("says a change once, and takes it back when the branch is there again", () => {
    const { states, open, changes } = setup();
    states.follow([HERE]);
    const tell = open.get("p1 /w/tax")!;
    tell({ isRepo: true, refName: "tax" });
    expect(changes()).toBe(0);
    tell({ isRepo: true, refName: null });
    tell({ isRepo: true, refName: null });
    expect([states.stateOf(HERE), changes()]).toEqual(["detached", 1]);
    tell({ isRepo: true, refName: "tax" });
    expect([states.stateOf(HERE), changes()]).toEqual([null, 2]);
  });

  it("keeps what it heard of a worktree that is off screen", () => {
    const { states } = setup({ isRepo: false, refName: null });
    states.follow([HERE]);
    states.follow([]);
    expect(states.stateOf(HERE)).toBe("gone");
  });
});
