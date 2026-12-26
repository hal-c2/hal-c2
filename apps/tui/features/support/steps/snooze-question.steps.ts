// threads/snooze.feature: a thread waiting for an answer to a question can be snoozed.
// The MC takes the snooze (only an approval or a queued run refuses it) and keeps the
// question pending on the thread's row with the time it was asked, before the snooze
// (`Settlement.snoozed?/2`); the client must keep such a row on the snoozed shelf.
import { expect } from "bun:test";
import * as DateTime from "effect/DateTime";

import { step } from "../../steps.ts";
import { change, flush, threadNamed, ui } from "../environment.ts";
import { thread as baseThread } from "../fakeClient.ts";
import { at, hostState, questionRequest, recorded } from "../threadWorld.ts";
import {
  chooseMenuItem,
  contextMenu,
  listedRow,
  openMenu,
  selectThread,
  sidebar,
} from "../threadUi.ts";
import { pressKey, settle, snapshot, type World } from "../world.ts";
import { ago, rowFromMc } from "./threads-lifecycle.steps.ts";

const REQUEST = "request-database";
const QUESTION = "Which database should the cart use?";

/** The MC's row of `title` while the question asked five minutes ago waits. */
function askingRow(ctx: World, title: string, snooze: { until: string; at: string } | null): void {
  change(ctx, () => {
    Object.assign(
      threadNamed(ctx, title),
      rowFromMc(ctx, title, {
        latestRunRequestedAt: ago(ctx, 600),
        latestRunStartedAt: ago(ctx, 599),
        latestUserMessageAt: ago(ctx, 600),
        pendingRuntimeRequest: { id: REQUEST, kind: "user_input", createdAt: ago(ctx, 300) },
        snoozedUntil: snooze && DateTime.makeUnsafe(snooze.until),
        snoozedAt: snooze && DateTime.makeUnsafe(snooze.at),
      }),
    );
  });
}

step("the user snoozes {string} until tomorrow", async (ctx: World, title: string) => {
  await ui(ctx);
  expect(threadNamed(ctx, title).hasPendingUserInput).toBe(true);
  askingRow(ctx, title, null);
  await flush(ctx);
  ctx.fake!.override("snoozeThread", async (id: string, until: string) => {
    expect(id).toBe(threadNamed(ctx, title).id);
    askingRow(ctx, title, { until, at: new Date(ctx.nowMs!).toISOString() });
  });
  await openMenu(ctx, title);
  await chooseMenuItem(ctx, "Snooze");
  await flush(ctx);
  const tomorrow = contextMenu(ctx)!.rows.find(
    (row) => row.kind === "item" && row.label.startsWith("Tomorrow"),
  );
  await chooseMenuItem(ctx, (tomorrow as { label: string }).label);
  await flush(ctx);
});

step("{string} is snoozed", async (ctx: World, title: string) => {
  const [call, ...more] = recorded(ctx, "snoozeThread");
  expect(more).toEqual([]);
  const wake = new Date(call![1] as string);
  const today = new Date(ctx.nowMs!);
  expect(wake.getDate()).toBe(today.getDate() + 1);
  // It left the active threads for the snoozed shelf (the open thread shows there even
  // while the shelf is closed).
  expect(listedRow(ctx, title)!.thread.section).toBe("snoozed");
  expect(await snapshot(ctx)).toMatch(/Snoozed\W+1\b/);
});

step("the question can still be answered from the thread", async (ctx: World) => {
  const title = "Refactor cart";
  await selectThread(ctx, title);
  const row = threadNamed(ctx, title);
  ctx.fake!.emitThread({
    ...baseThread(),
    id: row.id,
    title,
    activities: [
      questionRequest(
        REQUEST,
        [{ id: "database", question: QUESTION, options: ["Postgres", "SQLite"] }],
        1,
      ),
    ],
    latestTurn: {
      turnId: "run-1",
      state: "running",
      requestedAt: at(0),
      startedAt: at(0),
      completedAt: null,
      assistantMessageId: null,
    },
  } as never);
  await settle(ctx);
  expect(hostState(ctx, "mode")).toBe("userInput");
  expect(await snapshot(ctx)).toContain(QUESTION);
  await pressKey(ctx, "Down");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(recorded(ctx, "respondUserInput")).toEqual([[row.id, REQUEST, { database: "SQLite" }]]);
});
