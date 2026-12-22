// "Sending…" belongs to the thread whose message is on its way, not to whichever
// thread the user looks at while it is.
import { afterEach, describe, expect, it } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";

import { shell, thread } from "../../features/support/fakeClient.ts";
import {
  callsTo,
  composer,
  openOnThread,
  typeIntoPrompt,
  type ComposerWorld,
} from "../../features/support/steps/composer.steps.ts";
import { findObject, geometry, pressKey, settle, snapshot } from "../../features/support/world.ts";

const TWO_THREADS = [
  {
    id: "t1",
    projectId: "p1",
    title: "Thread A",
    updatedAt: "2026-07-13T00:00:02.000Z",
    session: { status: "idle" },
    latestTurn: null,
  },
  {
    id: "t2",
    projectId: "p1",
    title: "Thread B",
    updatedAt: "2026-07-13T00:00:01.000Z",
    session: { status: "idle" },
    latestTurn: null,
  },
];

const worlds: ComposerWorld[] = [];

afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

const sendingShown = async (ctx: ComposerWorld) =>
  geometry(findObject(ctx, "sendingIndicator")).visible &&
  (await snapshot(ctx)).includes("Sending…");

describe("the timeline's Sending…", () => {
  it("shows on the thread that is sending, not on another the user opens meanwhile", async () => {
    const ctx = { tags: [], cleanups: [] } as unknown as ComposerWorld;
    worlds.push(ctx);
    await openOnThread(ctx);
    ctx.fake!.emitShell(shell(TWO_THREADS as never));
    ctx.fake!.emitThread({
      ...thread(),
      id: "t2",
      title: "Thread B",
    } as unknown as OrchestrationThread);
    await settle(ctx);
    expect(composer(ctx).target).toBe("thread:t1");

    // The MC has not taken the message yet.
    let release!: () => void;
    const answered = new Promise<void>((resolve) => {
      release = resolve;
    });
    ctx.cleanups.push(() => release());
    ctx.fake!.override("sendReply", () => answered.then(() => undefined));
    await typeIntoPrompt(ctx, "Fix the failing test");
    ctx.held = (ctx.held ?? 0) + 1;
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(callsTo(ctx, "sendReply")).toHaveLength(1);
    expect(await sendingShown(ctx)).toBe(true);

    await pressKey(ctx, "Alt+Down");
    await settle(ctx);
    expect(composer(ctx).target).toBe("thread:t2");
    expect(await sendingShown(ctx)).toBe(false);

    await pressKey(ctx, "Alt+Up");
    await settle(ctx);
    expect(composer(ctx).target).toBe("thread:t1");
    expect(await sendingShown(ctx)).toBe(true);

    release();
    ctx.held -= 1;
    await settle(ctx);
    expect(await sendingShown(ctx)).toBe(false);
  });
});
