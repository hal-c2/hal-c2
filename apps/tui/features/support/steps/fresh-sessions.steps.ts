// threads/fresh-sessions.feature on the terminal client: "/clear" in the composer, the notice
// that the next message starts over, and the divider above it in the history.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { statusText } from "../threadUi.ts";
import { shell } from "../fakeClient.ts";
import { hostState, plain } from "../threadWorld.ts";
import { settleRun, startRun, sync, type TurnWorld } from "../turnWorld.ts";
import {
  clickObject,
  findObject,
  geometry,
  pressKey,
  settle,
  snapshot,
  typeText,
} from "../world.ts";
import { callsTo, composer } from "./composer.steps.ts";

const NOTICE = "The next message starts a fresh session";

const select = (ctx: TurnWorld) => hostState(ctx, "select");
const labels = (ctx: TurnWorld): string[] =>
  select(ctx).options.map((option: { label: string }) => option.label);

async function send(ctx: TurnWorld, text: string) {
  await typeText(ctx, text);
  await settle(ctx);
  // The command menu takes the first Enter: Esc leaves the words as typed.
  if (select(ctx).open) await pressKey(ctx, "Escape");
  expect(composer(ctx).text).toBe(text);
  await pressKey(ctx, "Enter");
  await settle(ctx);
}

/** Whether each message sent so far asked for a fresh session. */
const sentFresh = (ctx: TurnWorld) =>
  callsTo(ctx, "sendReply").map(({ args }) => [args[1], args[8] === true]);

const saysFresh = async (ctx: TurnWorld) => {
  expect(composer(ctx).freshNotice).toBe(NOTICE);
  expect(await snapshot(ctx)).toContain(`${NOTICE} ×`);
  // Answered here: nothing went to the agent, and the prompt is clear for the message.
  expect(composer(ctx).text).toBe("");
  expect(callsTo(ctx, "sendReply")).toEqual([]);
};

const saysNothing = async (ctx: TurnWorld) => {
  expect(composer(ctx).freshNotice).toBeNull();
  expect(geometry(findObject(ctx, "composerFresh")).visible).toBe(false);
  expect(await snapshot(ctx)).not.toContain(NOTICE);
};

step("the user sends {string} in {string}", async (ctx: TurnWorld, text: string, title: string) => {
  expect(ctx.thread!.title).toBe(title);
  await send(ctx, text);
});

step("the composer says the next message starts a fresh session", saysFresh);

step("it starts a fresh session", async (ctx: TurnWorld) => {
  const sent = callsTo(ctx, "sendReply").at(-1)!;
  expect(sent.args[8]).toBe(true);
  expect(statusText(ctx)).toBe("Reply sent.");
  // Only this message: the one after it goes on in the session it started.
  await saysNothing(ctx);
  // As the MC tells it: an earlier turn, and the run of this message, which started fresh.
  await startRun(ctx, 120);
  await settleRun(ctx, "completed", 60);
  await startRun(ctx);
  const { runs, messages } = ctx.turns!;
  runs.at(-1)!.freshSession = true;
  messages.at(-1)!.text = sent.args[1];
  messages.at(-1)!.freshSession = true;
  await sync(ctx);
});

step("the history shows a {string} divider above it", async (ctx: TurnWorld, title: string) => {
  const sent = String(callsTo(ctx, "sendReply").at(-1)!.args[1]);
  const items = hostState(ctx, "timeline").items as ReadonlyArray<{
    readonly lines: ReadonlyArray<{ readonly text: Parameters<typeof plain>[0] }>;
  }>;
  const drawn = items.map((item) => item.lines.map((line) => plain(line.text)).join("\n"));
  const dividers = drawn.flatMap((text, index) => (text.includes(` ${title} `) ? [index] : []));
  // One, right above the message, and none above the turn before.
  expect(dividers).toEqual([drawn.indexOf(sent) - 1]);
  const rows = (await snapshot(ctx)).split("\n");
  const divider = rows.findIndex((row) => row.includes(`─ ${title} ─`));
  expect(divider).toBeGreaterThan(rows.findIndex((row) => row.includes("Add tax to the cart")));
  expect(divider).toBeLessThan(rows.findIndex((row) => row.includes(sent)));
});

step("the user sent {string} in {string}", async (ctx: TurnWorld, text: string, title: string) => {
  expect(ctx.thread!.title).toBe(title);
  await send(ctx, text);
  await saysFresh(ctx);
});

step("the user dismisses the notice that the next message starts fresh", (ctx: TurnWorld) =>
  clickObject(ctx, "composerFreshDismiss"),
);

step("the next message continues the current session", async (ctx: TurnWorld) => {
  await saysNothing(ctx);
  await send(ctx, "Carry on with the tax line");
  expect(sentFresh(ctx)).toEqual([["Carry on with the tax line", false]]);
});

step(
  "the user types {string} in the composer of {string}",
  async (ctx: TurnWorld, text: string, title: string) => {
    expect(ctx.thread!.title).toBe(title);
    // Key by key: the "/" opens the menu, and what follows searches it.
    for (const key of text) {
      await typeText(ctx, key);
      await settle(ctx);
    }
  },
);

step("the suggestions show one {string}, which starts a fresh session", async (ctx, label) => {
  expect(select(ctx)).toMatchObject({ open: true, title: "commands" });
  expect(labels(ctx)).toEqual([label]);
  expect(await snapshot(ctx)).toContain("Start a fresh session with the next message");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  await saysFresh(ctx);
});

// Another machine of the cluster, whose MC is older than this one and says nothing of it.
step("{string} is on an MC that does not report fresh sessions", async (ctx, title) => {
  expect(ctx.thread!.title).toBe(title);
  const current = shell();
  ctx.fake!.emitShell({
    ...current,
    machines: [
      { id: "env-here", label: "here", online: true },
      { id: "env-desk", label: "desk", online: true },
    ],
    threads: current.threads.map((thread) => ({ ...thread, title, machine: "desk" })),
  } as never);
  await settle(ctx);
});

step('the user types "/" in the composer', async (ctx: TurnWorld) => {
  await typeText(ctx, "/");
  await settle(ctx);
});

step("{string} is not among the suggestions", async (ctx: TurnWorld, label: string) => {
  // The provider's other command is there, so the menu is what was read.
  expect(select(ctx)).toMatchObject({ open: true, title: "commands" });
  expect(labels(ctx)).toContain("/review");
  expect(labels(ctx)).not.toContain(label);
});
