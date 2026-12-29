// timeline/runs-and-queue.feature: what an automation or another agent wrote into the thread
// is one line until it is opened. The messages are the ones the MC sends (turnWorld.ts), so
// who sent one is read where the client reads it: `scheduledTaskId`, `createdBy`,
// `senderThreadId`.
import { expect } from "bun:test";

import type { ScheduledTask } from "@hal-c2/contracts";

import { IMAGES_COPIED } from "../../../src/host/copiedImages.ts";
import { step } from "../../steps.ts";
import { thread as baseThread } from "../fakeClient.ts";
import { mc, sectionState } from "../settingsWorld.ts";
import { findBar, markedMatch, openSearchable, type FindWorld } from "../threadSearch.ts";
import { click, clickText, palette, statusText } from "../threadUi.ts";
import { hostState } from "../threadWorld.ts";
import {
  addItem,
  linesOf,
  messageItem,
  NOW_MS,
  settleRun,
  startRun,
  sync,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { pressKey, settle, snapshot } from "../world.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import { adopt, queueRun } from "./queue-steer.steps.ts";

interface OthersWorld extends TurnWorld, FindWorld {
  /** The message someone else sent: its id, every line of it, and its one line when folded. */
  sent?: {
    readonly id: string;
    readonly text: string;
    readonly label: string;
    /** What stays of the line over the opened message, when its first line stood in it. */
    readonly name?: string;
  };
}

const TASK_ID = "task-1";
const REVIEW = { id: "thread-review", title: "Review the 2.4 notes" };
const PROMPT = [
  "Look at open pull requests.",
  "Give each a reviewer,",
  "then check the label events.",
].join("\n");

const task = (title: string) =>
  ({
    id: TASK_ID,
    title,
    prompt: PROMPT,
    enabled: true,
    schedule: { type: "fixed_time", timeOfDay: "09:00" },
    projectId: "p1",
    threadId: null,
    workspaceStrategy: { type: "root" },
    modelSelection: { instanceId: "codex", model: "gpt-5" },
    runtimeMode: "full-access",
    interactionMode: "default",
    nextRunAt: "2099-01-01T09:00:00.000Z",
    lastRunStatus: "succeeded",
    lastRunError: null,
  }) as unknown as ScheduledTask;

/** The MC's scheduled tasks, told to whoever asks. */
function scheduled(ctx: OthersWorld, tasks: ScheduledTask[]): void {
  const server = mc(ctx);
  server.on("scheduledTasks.list", () => ({ tasks }));
  server.onScheduledTasksSubscribe = (environmentId) =>
    server.emitScheduledTasks(tasks, environmentId);
}

/** The user's own turn, and then a message with these fields in a turn of its own. */
async function sentInto(
  ctx: OthersWorld,
  text: string,
  fields: object,
  label: string,
  name = label,
) {
  const fixture = await turns(ctx);
  await startRun(ctx, 600);
  await addItem(ctx, "assistant_message", { text: "The cart adds tax now." });
  await addItem(ctx, "checkpoint", { files: [] });
  await settleRun(ctx, "completed", 30);
  const run = await startRun(ctx, 120, "running");
  const id = `message:${run}`;
  Object.assign(fixture.messages.at(-1)!, { text, creationSource: "mcp", ...fields });
  await addItem(ctx, "assistant_message", { text: "Looking now." });
  await settleRun(ctx, "completed", 60);
  ctx.sent = { id, text, label, name };
}

const byAutomation = (ctx: OthersWorld, text: string, label: string) =>
  sentInto(ctx, text, { createdBy: "system", scheduledTaskId: TASK_ID }, label);

/** The thread whose agent sent a message, in the list and ready to be opened. */
async function listReview(ctx: OthersWorld): Promise<void> {
  await turns(ctx);
  const shell = ctx.fake!.latestShell();
  ctx.fake!.emitShell({
    ...shell,
    threads: [...shell.threads, { ...shell.threads[0]!, ...REVIEW }],
  } as never);
  ctx.fake!.emitThread({ ...baseThread(), ...REVIEW } as never);
  await settle(ctx);
}

const byReviewer = (ctx: OthersWorld, text: string) =>
  sentInto(
    ctx,
    text,
    { createdBy: "agent", senderThreadId: REVIEW.id },
    `${REVIEW.title} · ${text.split("\n")[0]}`,
    REVIEW.title,
  );

// --- folded ---------------------------------------------------------------------------------

/** The message is its one line, on the screen as in the state, and nothing else of it shows. */
async function expectFolded(ctx: OthersWorld): Promise<void> {
  const { id, text, label } = ctx.sent!;
  const bubble = messageItem(ctx, id);
  expect(linesOf(bubble)).toEqual([`▸ ${label}`]);
  expect(bubble).toMatchObject({ boxed: true, align: "right" });
  const screen = await snapshot(ctx);
  expect(screen.split("\n").filter((row) => row.includes(`▸ ${label}`))).toHaveLength(1);
  for (const line of text.split("\n").slice(1)) expect(screen).not.toContain(line);
  // The user's own message is still there, whole.
  expect(linesOf(messageItem(ctx, "message:run-1"))).toContain("Add tax to the cart");
  expect(screen).toContain("Add tax to the cart");
}

/** A click on what the opened message offers, not on the same words under a reply. */
async function clickOffered(ctx: OthersWorld, offer: string): Promise<void> {
  const rows = (await snapshot(ctx)).split("\n");
  const top = rows.findIndex((row) => row.includes(`▾ ${ctx.sent!.name}`));
  const y = rows.findIndex((row, index) => index > top && row.includes(offer));
  expect(Math.min(top, y), `"${offer}" is not offered:\n${rows.join("\n")}`).toBeGreaterThan(-1);
  await click(ctx, { x: Bun.stringWidth(rows[y]!.slice(0, rows[y]!.indexOf(offer))) + 1, y });
  await settle(ctx);
}

/** The message under its line, whole. */
async function expectOpened(ctx: OthersWorld): Promise<string> {
  const { id, text, name } = ctx.sent!;
  const lines = linesOf(messageItem(ctx, id));
  expect(lines.slice(0, 1)).toEqual([`▾ ${name}`]);
  // Its line says who sent it, and nothing else does.
  expect(lines.filter((line) => /↩ from|Sent by/.test(line))).toEqual([]);
  const screen = await snapshot(ctx);
  for (const line of text.split("\n")) expect(screen).toContain(line);
  return screen;
}

step("the scheduled task {string} sent its prompt into the thread", sentByTask);
async function sentByTask(ctx: OthersWorld, title: string) {
  await turns(ctx);
  scheduled(ctx, [task(title)]);
  await byAutomation(ctx, PROMPT, `Automation · ${title}`);
}

step(
  "a scheduled task since deleted, with {string} first sent its prompt into the thread",
  async (ctx: OthersWorld, first: string) => {
    await turns(ctx);
    scheduled(ctx, []);
    // The title it had is gone with it. Its words are drawn as text, whatever they hold.
    await byAutomation(
      ctx,
      `\n\u001b[2J${first}\u0007\nand close what is done.`,
      `Automation · ${first}`,
    );
    ctx.sent = { ...ctx.sent!, text: `${first}\nand close what is done.` };
  },
);

step(
  "the agent of the thread {string} sent {string} and more lines into the thread",
  async (ctx: OthersWorld, title: string, first: string) => {
    expect(title).toBe(REVIEW.title);
    await listReview(ctx);
    await byReviewer(ctx, `${first}\nThe date is wrong.\nA link is dead.`);
  },
);

step(
  "an agent whose thread is not known sent {string} and more lines into the thread",
  (ctx: OthersWorld, first: string) =>
    sentInto(
      ctx,
      `${first}\nThe date is wrong.\nA link is dead.`,
      { createdBy: "agent", senderThreadId: "thread-gone" },
      `Agent · ${first}`,
    ),
);

step(
  "the message is a one-line bubble reading {string} and {string}",
  async (ctx: OthersWorld, name: string, detail: string) => {
    expect(ctx.sent!.label).toBe(`${name} · ${detail}`);
    await expectFolded(ctx);
  },
);

// --- opened ---------------------------------------------------------------------------------

step("the user opens the folded message", async (ctx: OthersWorld) => {
  await clickText(ctx, `▸ ${ctx.sent!.label}`);
  await settle(ctx);
});

step("the whole prompt is shown", async (ctx: OthersWorld) => {
  await expectOpened(ctx);
  // It stays open while the agent goes on: a new piece redraws the timeline.
  await addItem(ctx, "assistant_message", { text: "Two are waiting." });
  await expectOpened(ctx);
});

/** Back from the page an action opened, to the thread. */
async function back(ctx: OthersWorld): Promise<void> {
  for (let i = 0; i < 3 && hostState(ctx, "mode") === "section"; i += 1) {
    await pressKey(ctx, "Esc");
    await settle(ctx);
  }
  expect(hostState(ctx, "mode")).not.toBe("section");
}

step(
  "the user can open the automation, see when it ran, edit from here and copy the prompt",
  async (ctx: OthersWorld) => {
    const { id, text, label } = ctx.sent!;
    const time = new Date(NOW_MS - 120_000);
    const stamp = `${time.getHours() % 12 || 12}:${String(time.getMinutes()).padStart(2, "0")} AM`;
    const screen = await snapshot(ctx);
    expect(screen).toContain("Open automation · ⧉ Copy · ✎ Edit from here");
    const under = screen.slice(screen.indexOf("Open automation"));
    expect(under.split("\n").slice(0, 4).join("\n")).toContain(stamp);

    const copied = async (act: () => Promise<void>) => {
      ctx.clipboard!.length = 0;
      await act();
      await settle(ctx);
      expect(ctx.clipboard).toEqual([text]);
    };
    const editor = async (act: () => Promise<void>) => {
      await act();
      await settle(ctx);
      expect(hostState(ctx, "mode")).toBe("section");
      expect(sectionState(ctx).title).toBe("scheduled tasks · PR dispatcher");
      await back(ctx);
    };
    await copied(() => clickOffered(ctx, "⧉ Copy"));
    await editor(() => clickOffered(ctx, "Open automation"));
    // The same with the keys alone.
    await copied(() => runPaletteCommand(ctx, `Copy message: ${label}`));
    await editor(() => runPaletteCommand(ctx, `Open automation: ${label}`));

    // Editing asks first, about this message, and touches nothing until it is confirmed.
    await clickOffered(ctx, "✎ Edit from here");
    expect(hostState(ctx, "revert")).toMatchObject({ open: true, confirming: 2 });
    expect(await snapshot(ctx)).toContain("rewind to before message 2");
    expect(messageItem(ctx, id)).toBeDefined();
    await pressKey(ctx, "Esc");
    await settle(ctx);
    expect(hostState(ctx, "revert")).toMatchObject({ open: false });
    expect(ctx.fake!.calls.map(({ method }) => method)).not.toContain("revertCheckpoint");
  },
);

step("opening it again folds it back to one line", async (ctx: OthersWorld) => {
  const { label } = ctx.sent!;
  await clickText(ctx, `▾ ${label}`);
  await settle(ctx);
  await expectFolded(ctx);
  // With the keys: open it from the list of such messages, and fold it again.
  await runPaletteCommand(ctx, "Open a message from an automation or agent…");
  expect(palette(ctx).commands.map((command) => command.title)).toEqual([label]);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  await expectOpened(ctx);
  await runPaletteCommand(ctx, `Fold message: ${label}`);
  await settle(ctx);
  await expectFolded(ctx);
});

step(
  "the agent of {string} sent a message into the thread",
  async (ctx: OthersWorld, title: string) => {
    expect(title).toBe(REVIEW.title);
    await listReview(ctx);
    await byReviewer(ctx, "The notes are read.\nThe date is wrong.\nA link is dead.");
  },
);

step(
  "the whole message is shown with its time, a copy action and {string}",
  async (ctx: OthersWorld, open: string) => {
    const screen = await expectOpened(ctx);
    expect(screen).toContain(`${open} · ⧉ Copy`);
    expect(screen).not.toContain("Open automation");
    // Editing from it would take the other agent's words for the user's.
    expect(linesOf(messageItem(ctx, ctx.sent!.id)).join("\n")).not.toContain("Edit from here");
    expect(screen.slice(screen.indexOf(`${open} ·`))).toContain("9:58 AM");
    await clickOffered(ctx, "⧉ Copy");
    expect(ctx.clipboard).toEqual([ctx.sent!.text]);

    // Without words it is its images that are copied, to attach again when pasted.
    const image = { type: "image", id: "att-cart", name: "cart.png", mimeType: "image/png" };
    Object.assign(
      ctx.turns!.messages.find(({ id }) => id === ctx.sent!.id)!,
      {
        text: "",
        attachments: [{ ...image, sizeBytes: 2048 }],
      },
    );
    await sync(ctx);
    await settle(ctx);
    ctx.clipboard!.length = 0;
    await clickOffered(ctx, "✓ Copied");
    expect(ctx.clipboard).toEqual(["![cart.png](attachment:att-cart)"]);
    expect(statusText(ctx)).toBe(IMAGES_COPIED);
  },
);

step("{string} opens {string}", async (ctx: OthersWorld, open: string, title: string) => {
  await clickOffered(ctx, open);
  expect(hostState(ctx, "page")).toMatchObject({ threadId: REVIEW.id, title });
});

// --- found ----------------------------------------------------------------------------------

step(
  "a folded automation message whose prompt mentions {string}",
  async (ctx: OthersWorld, words: string) => {
    expect(PROMPT).toContain(words);
    await openSearchable(ctx, []);
    await sentByTask(ctx, "PR dispatcher");
    await expectFolded(ctx);
  },
);

step(
  "a folded message from another agent mentions {string}",
  async (ctx: OthersWorld, words: string) => {
    await openSearchable(ctx, []);
    await listReview(ctx);
    await byReviewer(ctx, `Review notes:\nThe date is wrong.\nThat is a ${words}.`);
    await expectFolded(ctx);
  },
);

step("the message opens with the match shown", async (ctx: OthersWorld) => {
  await expectOpened(ctx);
  expect(findBar(ctx)!.count).toBe("1/1");
  const { query } = ctx.asked!.at(-1) as { query: string };
  expect(markedMatch(ctx)?.text).toBe(query);
});

// --- not folded -----------------------------------------------------------------------------

step(
  "a message from before automations were marked starts {string}",
  async (ctx: OthersWorld, prefix: string) => {
    await turns(ctx);
    scheduled(ctx, []);
    await sentInto(ctx, `${prefix}\n\n${PROMPT}`, { createdBy: "agent" }, "");
    const first = PROMPT.split("\n")[0]!;
    ctx.sent = { ...ctx.sent!, text: PROMPT, label: `Automation · ${first}`, name: "Automation" };
    ctx.toOpen = `▸ ${ctx.sent!.label}`;
    await expectFolded(ctx);
  },
);

step("the prompt is shown without that prefix", async (ctx: OthersWorld) => {
  expect(await expectOpened(ctx)).not.toContain("Triggered by schedule task");
  await clickOffered(ctx, "⧉ Copy");
  expect(ctx.clipboard).toEqual([PROMPT]);
});

// --- in the queue ---------------------------------------------------------------------------

/** Behind the running turn, the message this sender queued as a run of its own. */
async function queued(ctx: OthersWorld, text: string, fields: object, label: string, name = label) {
  await adopt(ctx);
  await startRun(ctx, 60);
  const run = await queueRun(ctx, text, 1, 20);
  const fixture = await turns(ctx);
  Object.assign(
    fixture.messages.find((message) => message.runId === run)!,
    fields,
  );
  await sync(ctx);
  ctx.sent = { id: `message:${run}`, text, label, name };
}

step("an automation queued {string}", async (ctx: OthersWorld, text: string) => {
  await adopt(ctx);
  scheduled(ctx, [task("PR dispatcher")]);
  const fields = { createdBy: "system", creationSource: "server", scheduledTaskId: TASK_ID };
  await queued(ctx, text, fields, "Automation · PR dispatcher");
});

step("the agent of another thread queued {string}", async (ctx: OthersWorld, text: string) => {
  await adopt(ctx);
  await listReview(ctx);
  const fields = { createdBy: "agent", creationSource: "mcp", senderThreadId: REVIEW.id };
  await queued(ctx, text, fields, `${REVIEW.title} · ${text}`, REVIEW.title);
});

step("HAL-C2 itself queued {string}", (ctx: OthersWorld, text: string) =>
  queued(ctx, text, { createdBy: "system", creationSource: "server" }, ""),
);

/** One line under the queue's own, which keeps its controls; opened, `offer` is there too. */
async function expectQueuedFold(ctx: OthersWorld, offer: string): Promise<void> {
  const { id, label } = ctx.sent!;
  const shown = messageItem(ctx, id);
  expect(shown.lines).toHaveLength(2);
  expect(linesOf(shown)[1]).toBe(`▸ ${label}`);
  const row = (await snapshot(ctx)).split("\n").find((line) => line.includes("⏸ queued"));
  for (const control of ["Send now", "Edit", "Remove"]) expect(row).toContain(control);
  await clickText(ctx, `▸ ${label}`);
  await settle(ctx);
  // A message that waits has no turn to edit from.
  expect(await snapshot(ctx)).not.toContain("Edit from here");
  await clickOffered(ctx, offer);
}

step(
  "the queued {string} is folded to one line naming the automation, and can open it",
  async (ctx: OthersWorld, text: string) => {
    expect(ctx.sent!.text).toBe(text);
    await expectQueuedFold(ctx, "Open automation");
    expect(sectionState(ctx).title).toBe("scheduled tasks · PR dispatcher");
  },
);

step(
  "the queued {string} is folded to one line naming that thread, and can open it",
  async (ctx: OthersWorld, text: string) => {
    expect(ctx.sent!.text).toBe(text);
    await expectQueuedFold(ctx, "Open thread");
    expect(hostState(ctx, "page")).toMatchObject({ threadId: REVIEW.id, title: REVIEW.title });
  },
);

step("the queued {string} says {string}", async (ctx: OthersWorld, text: string, says: string) => {
  const lines = linesOf(messageItem(ctx, ctx.sent!.id));
  expect(lines).toContain(says);
  expect(lines).toContain(text);
  expect(await snapshot(ctx)).toContain(says);
});

/** The screen row of a queued message's own words, in its bubble. */
const queuedRow = (screen: string, text: string) =>
  screen.split("\n").findIndex((row) => new RegExp(`│ ${text} +│`).test(row));

step("the user rests on {string} in the queue", async (ctx: OthersWorld, text: string) => {
  const screen = await snapshot(ctx);
  const y = queuedRow(screen, text);
  expect(y).toBeGreaterThan(0);
  const row = screen.split("\n")[y]!;
  await ctx.app!.mockMouse.moveTo(Bun.stringWidth(row.slice(0, row.indexOf(`│ ${text} `))) + 2, y);
  await settle(ctx);
});

step("the user sees when {string} was queued", async (ctx: OthersWorld, text: string) => {
  const { createdAt } = ctx.fake!.currentThread("t1")!.messages.find((m) => m.text === text)!;
  const at = new Date(createdAt);
  const time = `${at.getHours() % 12 || 12}:${String(at.getMinutes()).padStart(2, "0")} ${at.getHours() < 12 ? "AM" : "PM"}`;
  const screen = await snapshot(ctx);
  // Right under its bubble.
  expect(screen.split("\n")[queuedRow(screen, text) + 2]).toContain(time);
});
