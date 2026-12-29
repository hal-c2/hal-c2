// composer/drafting-and-sending.feature: sending a follow-up and going on in a fresh new
// thread, from the leader, the palette and the shortcut the user saved for every client.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { statusText } from "../threadUi.ts";
import { fakeClient } from "../fakeClient.ts";
import { pressKey, settle } from "../world.ts";
import {
  callsTo,
  composer,
  type ComposerWorld,
  openOnThread,
  running,
  typeIntoPrompt,
  updateThread,
} from "./composer.steps.ts";
import { newThread, runPaletteCommand } from "./controls.steps.ts";

const FOLLOW_UP = "Also check the docs";

step("the user has written a follow-up in an existing thread", async (ctx: ComposerWorld) => {
  await openOnThread(ctx);
  await typeIntoPrompt(ctx, FOLLOW_UP);
});

step("the user uses Send and Start New Thread", async (ctx: ComposerWorld) => {
  await pressKey(ctx, "Ctrl+X");
  await pressKey(ctx, "u");
  await settle(ctx);
});

/** What the MC was asked to send, without the thread as it was at the time. */
const sent = (ctx: ComposerWorld) =>
  callsTo(ctx, "sendReply").map(({ args: [thread, text, , , , , mode] }) => [
    (thread as { id: string }).id,
    text,
    mode,
  ]);

/** Back to the thread, with `text` in its prompt. */
async function writeAgain(ctx: ComposerWorld, text: string): Promise<void> {
  await pressKey(ctx, "Esc");
  await settle(ctx);
  expect(newThread(ctx)).toBeNull();
  // The one that was sent left its prompt.
  expect(composer(ctx).text).toBe("");
  await typeIntoPrompt(ctx, text);
}

step(
  "the message is sent as usual, queued or steered while a turn runs",
  async (ctx: ComposerWorld) => {
    // As Enter sends it: whether it steers or waits is then the MC's to say.
    expect(sent(ctx)).toEqual([["t1", FOLLOW_UP, undefined]]);
    await writeAgain(ctx, "Then the changelog");
    await updateThread(ctx, running);
    await runPaletteCommand(ctx, "Send and start a new thread");
    expect(sent(ctx).slice(1)).toEqual([["t1", "Then the changelog", undefined]]);
    await writeAgain(ctx, "And the tests");
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(sent(ctx).slice(2)).toEqual([["t1", "And the tests", undefined]]);
    expect(newThread(ctx)).toBeNull();

    // The shortcut saved for every client is the same command here.
    ctx.fake!.settings.keybindingRules = [{ key: "alt+j", command: "composer.sendBackground" }];
    ctx.fake!.settings.emitKeybindings();
    await typeIntoPrompt(ctx, "Last of all");
    await pressKey(ctx, "Alt+j");
    await settle(ctx);
    expect(sent(ctx).slice(3)).toEqual([["t1", "Last of all", undefined]]);
    expect(callsTo(ctx, "interrupt")).toEqual([]);
  },
);

step("a fresh composer opens for new work", async (ctx: ComposerWorld) => {
  const project = fakeClient().currentThread("t1")?.projectId ?? "p1";
  expect(newThread(ctx)).toMatchObject({ projectKey: `local:${project}` });
  expect(ctx.host!.state.get("mode")).toBe("newThread");
  expect(composer(ctx).text).toBe("");
  expect(callsTo(ctx, "createThread")).toEqual([]);
  // The prompt has the keys: what is typed now is the new thread's.
  await typeIntoPrompt(ctx, "Something else");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "createThread").map(({ args }) => args[0])).toMatchObject([
    { firstMessage: "Something else", projectId: project },
  ]);
  expect(statusText(ctx)).not.toMatch(/not sent|failed/i);
});
