// features/providers/claude.feature on the terminal client: a Claude turn stopped by a
// proxy whose credentials are all cooling down (Upstream #36642). The MC reads only the
// proxy's own cooldown, never the one nested in "(last error: …)", and sends the reset it
// read, or none (HalC2.Claude.ThreadRuntime's gateway_cooldown). The fake sends what the
// MC does, with Claude's words as the error, nested reset and all: the TUI shows the reset
// the MC sent and nothing it could read from those words.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { project, shell } from "../fakeClient.ts";
import { settle, updateThread, type ThreadWorld } from "../threadWorld.ts";
import { itemsOf, linesOf, NOW_MS } from "../turnWorld.ts";
import { snapshot } from "../world.ts";

type CooldownWorld = ThreadWorld & { proxySaid?: string };

/** Claude's words for a pool whose credentials all cool down, then `outer`. */
const proxySaid = (outer: string) =>
  `API Error: Request rejected (429) · All credentials for model claude-opus-5-5 are cooling down${outer}`;

/** The thread's latest run stopped on the proxy's 429 at NOW_MS; the MC read `resetAt`. */
async function report(ctx: CooldownWorld, said: string, resetAt: number | null) {
  if (!ctx.thread) await updateThread(ctx, () => ({}));
  ctx.nowMs = NOW_MS;
  ctx.fake!.emitShell(
    shell(
      [
        {
          id: "t1",
          projectId: "p1",
          title: "Thread one",
          updatedAt: new Date(NOW_MS).toISOString(),
          session: { status: "error", lastError: said },
          latestTurn: null,
          lastErrorClass: "usage_limit",
          lastErrorCode: "api_error_429",
          ...(resetAt === null ? {} : { usageLimitResetAt: new Date(resetAt).toISOString() }),
        },
      ] as never,
      [{ ...project, title: ctx.projectTitle ?? project.title }] as never,
    ),
  );
  await settle();
}

/** The usage limit's one line, as the timeline and the screen show it. */
async function limitLine(ctx: CooldownWorld) {
  const [notice, ...rest] = itemsOf(ctx, "notice");
  expect(rest).toEqual([]);
  expect(linesOf(notice!)).toHaveLength(1);
  const line = linesOf(notice!)[0]!;
  expect(await snapshot(ctx)).toContain(line);
  return line;
}

/** Whether `said` names the local time of day `ms`, in 12 or 24 hours. */
function names(said: string, ms: number) {
  const at = new Date(ms);
  const minutes = String(at.getMinutes()).padStart(2, "0");
  const hours24 = String(at.getHours()).padStart(2, "0");
  const hours12 = String(at.getHours() % 12 || 12);
  return new RegExp(`\\b(${hours24}|${hours12}):${minutes}\\b`).test(said);
}

step(
  "a proxy reports that all credentials are cooling down with a reset only inside the last credential error",
  (ctx: CooldownWorld) => {
    ctx.proxySaid = proxySaid(" (last error: rate_limit_error (reset after 1h))");
  },
);

step("Claude reports that limit", async (ctx: CooldownWorld) => {
  if (!ctx.proxySaid) throw new Error("no proxy said anything");
  // The MC reads no reset from a cooldown only the last error names.
  await report(ctx, ctx.proxySaid, null);
});

step(
  "Claude reports that all credentials are cooling down for 5 minutes with a nested last error resetting in an hour",
  async (ctx: CooldownWorld) => {
    ctx.proxySaid = proxySaid(
      " (reset after 5m) (last error: All credentials for model upstream are cooling down (reset after 1h))",
    );
    await report(ctx, ctx.proxySaid, NOW_MS + 5 * 60_000);
  },
);

step("the pool's reset time remains unknown", async (ctx: CooldownWorld) => {
  expect(await limitLine(ctx)).toBe("⚠ Usage limit reached");
  const screen = await snapshot(ctx);
  expect(screen).not.toContain("retry at");
  expect(screen).not.toContain("reset after");
});

step("the pool's cooldown ends in 5 minutes", async (ctx: CooldownWorld) => {
  const line = await limitLine(ctx);
  const at = line.match(/^⚠ Usage limit reached · retry at (.+)$/)?.[1];
  if (!at) throw new Error(`the usage limit names no time to retry: "${line}"`);
  expect(names(at, NOW_MS + 5 * 60_000)).toBe(true);
  expect(names(at, NOW_MS + 60 * 60_000)).toBe(false);
});
