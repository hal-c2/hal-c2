// features/timeline/streaming.feature on the terminal client: running work timed with the
// MC's clock, which the MC's config tells (`serverTime`).
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { hostState, openThread, settle } from "../threadWorld.ts";
import { NOW_MS, startRun, type TurnWorld } from "../turnWorld.ts";
import { advance } from "../world.ts";
import { workingRow } from "./timeline-streaming.steps.ts";

const HOUR_MS = 3_600_000;

step("the client's clock is an hour behind the MC", async (ctx: TurnWorld) => {
  await openThread(ctx, undefined, {
    // Said as the MC answers, by a clock an hour ahead of the client's.
    getServerConfig: async () =>
      ({ serverTime: new Date(Date.now() + HOUR_MS).toISOString() }) as never,
  });
});

step("a turn has been running for thirty seconds on the MC", async (ctx: TurnWorld) => {
  // Half a second in, so the moment the config took to arrive does not turn the count.
  await startRun(ctx, 0, "running", NOW_MS + HOUR_MS - 30_500);
});

step("the thread shows thirty seconds of work and keeps counting", async (ctx: TurnWorld) => {
  expect(await workingRow(ctx)).toBe("● Working for 30s");
  // The row's own timer moves it on: nothing arrives from the MC.
  ctx.nowMs! += 1000;
  await advance(ctx, hostState(ctx, "timeline").working.refreshInMs);
  await settle();
  expect(await workingRow(ctx)).toBe("● Working for 31s");
});
