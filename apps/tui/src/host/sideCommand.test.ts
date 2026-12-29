// "/side" and "/btw" typed on an MC that has no side chats.
import { afterEach, expect, it } from "bun:test";
import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";

import { PROVIDERS, thread } from "../../features/support/fakeClient.ts";
import { callsTo, composer } from "../../features/support/steps/composer.steps.ts";
import { statusText } from "../../features/support/threadUi.ts";
import { openThread, type ThreadWorld } from "../../features/support/threadWorld.ts";
import { pressKey, settle, typeText } from "../../features/support/world.ts";

const worlds: ThreadWorld[] = [];
afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

/** Sends `text` where the MC is an older one and the thread's provider has a command "/btw". */
async function send(text: string): Promise<ThreadWorld> {
  const ctx = { tags: [], cleanups: [] } as unknown as ThreadWorld;
  worlds.push(ctx);
  const slashCommands = [{ name: "btw", description: "Ask on the side" }];
  await openThread(ctx, thread() as never, {
    getServerConfig: async () =>
      ({
        settings: DEFAULT_SERVER_SETTINGS,
        providers: PROVIDERS.map((provider) => ({ ...provider, slashCommands })),
        environment: { capabilities: {} },
      }) as never,
  });
  await typeText(ctx, text);
  await settle(ctx);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  return ctx;
}

it("is refused, and never a message to the thread", async () => {
  const ctx = await send("/side why add clamp?");
  expect(callsTo(ctx, "sendReply")).toEqual([]);
  expect(statusText(ctx)).toMatch(
    /^No side chat: .* needs an update before it can have side chats\.$/,
  );
  expect(composer(ctx).text).toBe("/side why add clamp?");
});

it("is the provider's where it has a command of that name", async () => {
  const ctx = await send("/btw why add clamp?");
  expect(callsTo(ctx, "sendReply").map(({ args }) => args[1])).toEqual(["/btw why add clamp?"]);
});
