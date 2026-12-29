// mc/orchestration/launching-threads.feature: a launched thread's title when its first message
// is the user's, typed in the terminal. The MC refines a launch title on a first message that
// brings none of its own (`HalC2.Orchestration`), so the terminal's part is to send the words
// alone and to keep showing the title until the MC sends the refined one.
import { expect } from "bun:test";

import { buildThreadReplyTurn } from "../../../src/connection.ts";
import { step } from "../../steps.ts";
import { shell, thread } from "../fakeClient.ts";
import { listedRow } from "../threadUi.ts";
import { pressKey, settle, snapshot, type World } from "../world.ts";
import {
  callsTo,
  composer,
  openOnThread,
  typeIntoPrompt,
  type ComposerWorld,
} from "./composer.steps.ts";

const REFINED = "Retry failed webhook deliveries with backoff";

interface LaunchWorld extends ComposerWorld {
  launched?: { title: string; said?: string };
}

const row = (id: string, title: string) => {
  const listed = shell().threads[0]!;
  return { ...listed, id, title } as never;
};

/** `title` names the thread in the list and above its open conversation. */
export async function showsTitle(ctx: World, title: string): Promise<void> {
  await settle(ctx);
  expect(listedRow(ctx, title)).toBeDefined();
  // The open thread's title is the top line of its panel.
  expect((await snapshot(ctx)).split("\n")[1]).toContain(title);
}

step("the agent launched an empty thread titled {string}", async (ctx: LaunchWorld, title) => {
  ctx.launched = { title };
  const detail = { ...thread(), title, messages: [], activities: [], session: null } as never;
  await openOnThread(ctx, detail, { detail, shellSnapshot: shell([row("t1", title)]) });
  expect(composer(ctx).target).toBe("thread:t1");
  await showsTitle(ctx, title);
});

step("the user first sends {string}", async (ctx: LaunchWorld, text: string) => {
  ctx.launched!.said = text;
  await typeIntoPrompt(ctx, text);
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step("the thread keeps {string} while the title is refined", async (ctx: LaunchWorld, title) => {
  // Nothing on this side renames it, and the message does not stand in for its title.
  expect(callsTo(ctx, "renameThread")).toEqual([]);
  await showsTitle(ctx, title);
  ctx.fake!.emitShell(shell([row("t1", REFINED)]));
  ctx.fake!.emitThread({ ...ctx.fake!.currentThread("t1")!, title: REFINED as never });
  await showsTitle(ctx, REFINED);
});

step("the title model receives that title along with the first message", (ctx: LaunchWorld) => {
  // The MC gives the model the thread's own title and the message; a title sent along with
  // the message would take its place, and a new thread would leave the launched one empty.
  expect(callsTo(ctx, "createThread")).toEqual([]);
  const sends = callsTo(ctx, "sendReply");
  expect(sends).toHaveLength(1);
  const [to, text, attachments] = sends[0]!.args as [never, string, never];
  const turn = buildThreadReplyTurn({ thread: to, messageId: "m1" as never, text, attachments });
  expect(turn).toMatchObject({ threadId: "t1", message: { text: ctx.launched!.said } });
  expect(Object.keys(turn).filter((key) => /title/i.test(key))).toEqual([]);
});
