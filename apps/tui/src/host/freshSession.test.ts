// "/clear": what keeps the next message fresh, and the ways back to the session as it is.
import { afterEach, describe, expect, it } from "bun:test";
import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";

import { thread } from "../../features/support/fakeClient.ts";
import { callsTo, composer } from "../../features/support/steps/composer.steps.ts";
import { chooseCommand } from "../../features/support/threadUi.ts";
import {
  approvalRequest,
  openThread,
  type ThreadWorld,
} from "../../features/support/threadWorld.ts";
import { pressKey, settle, typeText } from "../../features/support/world.ts";

const worlds: ThreadWorld[] = [];

afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

async function send(ctx: ThreadWorld, text: string) {
  await typeText(ctx, text);
  await settle(ctx);
  await pressKey(ctx, "Enter");
  await settle(ctx);
}

/** The thread open on an MC that can start fresh sessions, after "/clear". */
async function cleared(detail: object = {}): Promise<ThreadWorld> {
  const ctx = { tags: [], cleanups: [] } as unknown as ThreadWorld;
  worlds.push(ctx);
  await openThread(ctx, { ...thread(), ...detail } as never, {
    getServerConfig: async () =>
      ({
        settings: DEFAULT_SERVER_SETTINGS,
        environment: { capabilities: { threadFreshSessions: true } },
      }) as never,
  });
  await send(ctx, "/clear");
  expect(composer(ctx).freshNotice).not.toBeNull();
  return ctx;
}

const running = {
  session: { status: "running" },
  latestTurn: { turnId: "run-1", state: "running", requestedAt: null, startedAt: null },
};
const sent = (ctx: ThreadWorld) => callsTo(ctx, "sendReply").map((call) => call.args);

describe("the next message after /clear", () => {
  it("stays fresh when the MC refuses it, and is sent fresh again", async () => {
    const ctx = await cleared();
    ctx.fake!.override("sendReply", () => Promise.reject(new Error("a merge back is pending")));
    await send(ctx, "Start over");
    expect(composer(ctx).notice).toContain("a merge back is pending");
    expect(composer(ctx)).toMatchObject({ text: "Start over" });
    expect(composer(ctx).freshNotice).not.toBeNull();

    ctx.fake!.override("sendReply", () => Promise.resolve(undefined));
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(sent(ctx).map((args) => args[7])).toEqual([true, true]);
    expect(composer(ctx).freshNotice).toBeNull();

    await send(ctx, "And the tax line");
    expect(sent(ctx).at(-1)!.slice(6)).toEqual([undefined]);
  });

  it("waits for the running turn: what that asks stays to be answered, and it steers nothing", async () => {
    const ctx = await cleared({
      ...running,
      activities: [approvalRequest("ask-1", "rm -r dist", 1)],
    });
    await typeText(ctx, "Start over");
    ctx.host!.dispatch("composer.submit");
    await settle(ctx);
    expect(callsTo(ctx, "approve")).toEqual([]);
    expect(sent(ctx).map((args) => args.slice(6))).toEqual([[undefined, true]]);
  });
});

describe("going on in the session after all", () => {
  it("takes Esc on an empty prompt, and leaves the running turn alone", async () => {
    const ctx = await cleared(running);
    await typeText(ctx, "hm");
    await settle(ctx);
    await pressKey(ctx, "Escape");
    await settle(ctx);
    // The words first, as ever.
    expect(composer(ctx).text).toBe("");
    expect(composer(ctx).freshNotice).not.toBeNull();
    await pressKey(ctx, "Escape");
    await settle(ctx);
    expect(composer(ctx).freshNotice).toBeNull();
    expect(callsTo(ctx, "interrupt")).toEqual([]);
    await pressKey(ctx, "Escape");
    await settle(ctx);
    expect(callsTo(ctx, "interrupt")).toHaveLength(1);
  });

  it("is a command of the palette, with a message already typed", async () => {
    const ctx = await cleared();
    await typeText(ctx, "Carry on");
    await chooseCommand(ctx, "Continue the current session");
    expect(composer(ctx)).toMatchObject({ freshNotice: null, text: "Carry on" });
  });
});
