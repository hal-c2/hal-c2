import { expect, test } from "bun:test";

import { createMcClock } from "./mcClock.ts";

const HOUR = 3_600_000;
const NOW = Date.UTC(2026, 8, 23, 10);
const config = (ms: number) => ({ serverTime: new Date(ms).toISOString() }) as never;

/** Threads "here" on the client's own MC and "there" on another machine, which share a label. */
const shell = {
  machines: [{ id: "m1" }, { id: "m2" }],
  projects: [
    { id: "p", machineId: "m1", workspaceRoot: "/work" },
    { id: "m2:p", machineId: "m2", workspaceRoot: "/work" },
  ],
  threads: [
    { id: "here", projectId: "p", machine: "box" },
    { id: "there", projectId: "m2:p", machine: "box" },
    { id: "there-too", projectId: "m2:p", machine: "box", worktreePath: "/tree" },
  ],
};
const open = (id: string) => ({ detail: { id }, shell }) as never;

function clock(answer: () => Promise<never>) {
  const seen = { now: NOW, asked: [] as (string | undefined)[], changes: 0 };
  const mcClock = createMcClock({
    client: {
      getServerConfig: (cwd) => {
        seen.asked.push(cwd);
        return answer();
      },
    },
    nowMs: () => seen.now,
    changed: () => void seen.changes++,
  });
  return { mcClock, seen };
}

test("a clock behind the MC's counts with the MC's", () => {
  const { mcClock, seen } = clock(async () => config(0));
  mcClock.home(config(NOW + HOUR), NOW);
  expect(mcClock.nowMs()).toBe(NOW + HOUR);
  expect(seen.changes).toBe(1);
});

test("a slow answer from an MC whose clock agrees moves nothing", () => {
  const { mcClock, seen } = clock(async () => config(0));
  seen.now = NOW + 4000;
  mcClock.home(config(NOW + 1000), NOW);
  expect(mcClock.nowMs()).toBe(NOW + 4000);
  expect(seen.changes).toBe(0);
});

test("an MC that does not say its time is taken to agree", () => {
  const { mcClock } = clock(async () => config(0));
  mcClock.home({} as never, NOW);
  expect(mcClock.nowMs()).toBe(NOW);
});

test("a thread on another machine counts with that machine's clock, asked for once", async () => {
  const { mcClock, seen } = clock(async () => config(NOW - HOUR));
  mcClock.home(config(NOW + HOUR), NOW);
  mcClock.follow(open("there"));
  await Bun.sleep(0);
  expect(mcClock.nowMs()).toBe(NOW - HOUR);
  mcClock.follow(open("here"));
  expect(mcClock.nowMs()).toBe(NOW + HOUR);
  mcClock.follow(open("there-too"));
  expect(mcClock.nowMs()).toBe(NOW - HOUR);
  expect(seen.asked).toEqual(["/work"]);
});

test("a machine that did not answer is asked again when another of its threads opens", async () => {
  let down = true;
  const { mcClock, seen } = clock(async () => {
    if (down) throw new Error("gone");
    return config(NOW + HOUR);
  });
  mcClock.follow(open("there"));
  await Bun.sleep(0);
  mcClock.follow(open("there"));
  expect(seen.asked).toEqual(["/work"]);
  down = false;
  mcClock.follow(open("there-too"));
  await Bun.sleep(0);
  expect(seen.asked).toEqual(["/work", "/tree"]);
  expect(mcClock.nowMs()).toBe(NOW + HOUR);
});
