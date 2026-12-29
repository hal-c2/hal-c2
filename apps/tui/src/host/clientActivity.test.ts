import { afterEach, describe, expect, it } from "bun:test";

import { createClientActivity, REPORT_ANSWER_MS } from "./clientActivity.ts";

const stops: Array<() => void> = [];
afterEach(() => {
  for (const stop of stops.splice(0)) stop();
});

/** Reports to an MC that answers when told to; `elapse` runs the waits for its answers. */
function reporting() {
  const waits = new Set<() => void>();
  const sent: Array<{ readonly scopes: number; readonly answer: () => void }> = [];
  let open: { threadId: string; cwd: string } | null = { threadId: "t1", cwd: "/work" };
  const activity = createClientActivity({
    client: {
      mcCall: (_method, payload) =>
        new Promise((resolve) => {
          const { scopes } = payload as { scopes: unknown[] };
          sent.push({ scopes: scopes.length, answer: () => resolve(null as never) });
        }),
    },
    watching: () => open,
    now: () => "2026-12-29T00:00:00.000Z",
    after: (ms, run) => {
      expect(ms).toBe(REPORT_ANSWER_MS);
      waits.add(run);
      return () => void waits.delete(run);
    },
  });
  stops.push(activity.dispose);
  return {
    activity,
    leave: () => {
      open = null;
      activity.sync();
    },
    scopes: () => sent.map(({ scopes }) => scopes),
    answer: async () => {
      sent.at(-1)!.answer();
      await new Promise((resolve) => setImmediate(resolve));
    },
    elapse: () => {
      const due = [...waits];
      waits.clear();
      due.forEach((run) => run());
    },
  };
}

describe("the report that nothing is open any more", () => {
  it("is sent again until the MC answers it, and then no more", async () => {
    const { activity, leave, scopes, answer, elapse } = reporting();
    activity.sync();
    await answer();
    leave();
    expect(scopes()).toEqual([2, 0]);
    // The renewal has nothing to renew.
    activity.renew();
    expect(scopes()).toEqual([2, 0]);
    elapse();
    expect(scopes()).toEqual([2, 0, 0]);
    await answer();
    elapse();
    activity.renew();
    expect(scopes()).toEqual([2, 0, 0]);
  });
});
