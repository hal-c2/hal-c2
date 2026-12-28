// The timeline redraws when what it says stops being true, with no news from the MC.
import { afterEach, describe, expect, it } from "bun:test";

import { project, shell } from "../../features/support/fakeClient.ts";
import { itemsOf, linesOf, startRun, type TurnWorld } from "../../features/support/turnWorld.ts";
import { openThread } from "../../features/support/threadWorld.ts";
import { settle, snapshot } from "../../features/support/world.ts";

const worlds: TurnWorld[] = [];

afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

const NOW = Date.parse("2026-12-28T14:58:30.000Z");

/** A client whose QML timers of a tenth of a second or more run when the test says: `fire(ms)`. */
function clocked() {
  const waits = new Map<object, { run: () => void; ms: number }>();
  const held = (run: () => void, ms: number) => {
    if (ms < 100) return setTimeout(run, ms);
    const handle = {};
    waits.set(handle, { run, ms });
    return handle;
  };
  const drop = (handle: unknown) => {
    if (!waits.delete(handle as object)) clearTimeout(handle as Timer);
  };
  const ctx = {
    tags: [],
    cleanups: [],
    qml: {
      scheduler: {
        setTimeout: held,
        clearTimeout: drop,
        setInterval: () => ({}),
        clearInterval: () => {},
      },
    },
  } as unknown as TurnWorld;
  worlds.push(ctx);
  const pending = () => [...waits.values()].map((wait) => wait.ms);
  /** `ms` pass, and the timer set for that long runs. */
  const fire = async (ms: number) => {
    const [handle, wait] = [...waits].find(([, { ms: set }]) => set === ms)!;
    waits.delete(handle);
    ctx.nowMs! += ms;
    wait.run();
    await settle(ctx);
  };
  return { ctx, pending, fire };
}

const notice = (ctx: TurnWorld) => linesOf(itemsOf(ctx, "notice")[0]!)[0]!;

async function limitedUntil(ctx: TurnWorld, resetAt: number) {
  await openThread(ctx);
  ctx.nowMs = NOW;
  ctx.fake!.emitShell(
    shell(
      [
        {
          id: "t1",
          projectId: "p1",
          title: "Thread one",
          updatedAt: "2026-12-28T14:00:00.000Z",
          session: { status: "error", lastError: "You've hit your limit" },
          latestTurn: null,
          lastErrorClass: "usage_limit",
          usageLimitResetAt: new Date(resetAt).toISOString(),
        },
      ] as never,
      [project] as never,
    ),
  );
  await settle(ctx);
  await snapshot(ctx);
}

describe("the usage limit's line", () => {
  it("stops saying that the limit resets once it has", async () => {
    const { ctx, fire, pending } = clocked();
    await limitedUntil(ctx, NOW + 90_000);
    expect(notice(ctx)).toContain(" · resets ");
    await fire(90_000);
    expect(notice(ctx)).toContain(" · reset ");
    // Nothing more to say of it: no timer of the timeline's is left.
    expect(ctx.host!.state.get("timeline")).toMatchObject({ backgroundRefreshInMs: 0 });
    expect(pending()).not.toContain(1);
  });

  it("waits an hour at a time for a reset days off", async () => {
    const { ctx, fire } = clocked();
    await limitedUntil(ctx, NOW + 2.5 * 3_600_000);
    // The same wait twice in a row starts the timer twice.
    await fire(3_600_000);
    await fire(3_600_000);
    expect(notice(ctx)).toContain(" · resets ");
    await fire(1_800_000);
    expect(notice(ctx)).toContain(" · reset ");
  });
});

describe("the working row", () => {
  it("counts on when each second is timed as the last one was", async () => {
    const { ctx, fire } = clocked();
    await startRun(ctx, 5);
    await settle(ctx);
    for (const seconds of [6, 7, 8]) {
      await fire(1000);
      expect(await snapshot(ctx)).toContain(`Working for ${seconds}s`);
    }
  });
});
