// features/timeline/runs-and-queue.feature on the terminal client: how a message
// reached the agent, what a sent attachment shows, and the context window reading.
import { expect } from "bun:test";
import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";
import { decodeImage } from "@hal-c2/opentui-image";
import * as DateTime from "effect/DateTime";

import { step } from "../../steps.ts";
import { project, PROVIDERS, shell, thread } from "../fakeClient.ts";
import { findBar, findText, markedMatch, openSearchable, type FindWorld } from "../threadSearch.ts";
import { clickText, statusText } from "../threadUi.ts";
import {
  deferred,
  hostState,
  message,
  openThread,
  plain,
  recorded,
  settle,
  updateThread,
  type ThreadWorld,
} from "../threadWorld.ts";
import {
  addItem,
  currentRun,
  itemsOf,
  lastOf,
  linesOf,
  messageItem,
  NOW_MS,
  setItem,
  settleRun,
  startRun,
  shownItems,
  sync,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import {
  clickObject,
  findObject,
  geometry,
  pasteBytes,
  pasteText,
  pressKey,
  settle as settleWorld,
  snapshot,
  type World,
} from "../world.ts";
import type { TimelineLine } from "../../../src/host/timelineState.ts";
import { formatUpcomingTimestamp } from "../../../src/timestampFormat.ts";
import { PNG } from "./appearance.steps.ts";
import { callsTo, composer } from "./composer.steps.ts";
import { chooseInPicker, closeClient, runPaletteCommand, select } from "./controls.steps.ts";
import { steerInto } from "./queue-steer.steps.ts";
import { attachByPath, endUpload, holdUploads, type UploadWorld } from "./uploads.steps.ts";

// --- How a message reached the agent -------------------------------------------------

const INTENTS: Record<string, string> = {
  "queued behind the active turn": "queued_turn",
  "sent as a steer": "steer",
  "queued and later promoted to a steer": "promoted_queued_to_steer",
};

// The MC records the intent on the message's user_message turn item.
step(
  /^the user's message was (?!answered by an attempt)(.+)$/,
  async (ctx: TurnWorld, how: string) => {
    const inputIntent = INTENTS[how];
    if (!inputIntent) throw new Error(`unknown way a message reaches the agent: ${how}`);
    const run = await startRun(ctx);
    await addItem(ctx, "user_message", {
      id: `item:${run}`,
      messageId: `message:${run}`,
      text: "Add tax to the cart",
      inputIntent,
    });
  },
);

step("the message is marked {string}", async (ctx: TurnWorld, marker: string) => {
  // The row's own text: the screen wraps a long marker inside the bubble.
  const rows = itemsOf(ctx, "message").flatMap(linesOf);
  expect(rows).toContain(marker);
  expect((await snapshot(ctx)).replace(/[│╭╮╰╯─\s]+/g, " ")).toContain(marker.split(" ")[0]!);
});

// No intent marker row under the message (upstream #21474's queued case).
step("the message is not marked", async (ctx: TurnWorld) => {
  const rows = itemsOf(ctx, "message").flatMap(linesOf);
  for (const marker of [
    "Queued behind the active turn",
    "Steered the active turn",
    "Originally queued, then promoted to steer the active turn",
  ]) {
    expect(rows).not.toContain(marker);
  }
  expect(await snapshot(ctx)).not.toContain("Queued behind the active turn");
});

const WAITING_STEER = "Keep the old prices";

step(
  "the provider took the user's steer but the running turn has not read it",
  async (ctx: TurnWorld) => {
    const run = await startRun(ctx);
    await steerInto(ctx, WAITING_STEER, run, { steerWaiting: true });
  },
);

step("the message is marked as waiting for the agent to read it", async (ctx: TurnWorld) => {
  const waiting = "Waiting for the agent to read this steer";
  expect(linesOf(messageItem(ctx, `steer:${WAITING_STEER}`))).toContain(waiting);
  expect(linesOf(messageItem(ctx, `steer:${WAITING_STEER}`))).not.toContain(
    "Steered the active turn",
  );
  expect(await snapshot(ctx)).toContain(waiting);
});

step(
  "once the agent reads it the message is marked {string}",
  async (ctx: TurnWorld, marker: string) => {
    const steer = ctx.turns!.messages.find((message) => message.text === WAITING_STEER)!;
    delete steer.steerWaiting;
    await sync(ctx);
    expect(linesOf(messageItem(ctx, `steer:${WAITING_STEER}`))).toContain(marker);
    expect(await snapshot(ctx)).not.toContain("to read this steer");
  },
);

// --- Sent attachments ----------------------------------------------------------------

const address = (name: string) => `https://mc.example/attachments/${name}`;

/** How many addresses the MC has given out for an attachment (each is a new signed link). */
const issued = new WeakMap<object, number>();
const nextAddress = (ctx: ThreadWorld, name: string) => {
  const count = (issued.get(ctx) ?? 0) + 1;
  issued.set(ctx, count);
  return count === 1 ? address(name) : `${address(name)}?signature=${count}`;
};

async function sendImage(ctx: ThreadWorld, name: string) {
  await openThread(
    ctx,
    {
      ...thread(),
      messages: [
        message("m-1", "user", "Here it is", 1, {
          attachments: [
            { type: "image", id: `att-${name}`, name, mimeType: "image/png", sizeBytes: 2048 },
          ],
        } as never),
      ],
    } as never,
    { getAttachmentUrl: async () => nextAddress(ctx, name) },
  );
}

step("the user sent the image {string} with a message", sendImage);

step("the message shows the image {string} from its MC", async (ctx: ThreadWorld, name: string) => {
  const rows = itemsOf(ctx, "message").flatMap(linesOf);
  expect(rows.some((row) => row.startsWith(`▣ ${name} · 2 KB`))).toBe(true);
  // The label's row opens the address the MC gave it.
  const entry = itemsOf(ctx, "message")
    .flatMap((item) => item.lines)
    .find((candidate) => plain(candidate.text).includes(name));
  expect(entry).toMatchObject({ action: "link.open", payload: { url: address(name) } });
  expect(await snapshot(ctx)).toContain(`▣ ${name} · 2 KB`);
});

// --- A message of only images --------------------------------------------------------

/** What the agent received for it, which a thread imported from T3 Code holds as its text. */
const AGENT_PROMPT =
  "[User attached one or more files without additional text. Respond using the conversation context and the attached files.]";

interface WordlessWorld extends TurnWorld, FindWorld {
  /** The images it was sent with, and what stands before the prompt the agent received. */
  sent?: { names: ReadonlyArray<string>; prefix: string };
  /** Lets the previews load. */
  loadImages?: () => void;
}

/** The user sends only these images, as a run in this state. */
async function sendOnlyImages(ctx: WordlessWorld, status: string, queuePosition?: number) {
  const { names, prefix } = ctx.sent!;
  const run = await startRun(ctx, 0, status);
  const fixture = ctx.turns!;
  Object.assign(fixture.runs.at(-1)!, { queuePosition });
  Object.assign(fixture.messages.at(-1)!, {
    text: prefix + AGENT_PROMPT,
    attachments: names.map((name) => ({
      type: "image",
      id: `att-${name}`,
      name,
      mimeType: "image/png",
      sizeBytes: 2048,
    })),
  });
  await sync(ctx);
  return run;
}

step(
  /^the user sent ("[^"]*"(?: and "[^"]*")?)( with the ultrathink effort)? with no text$/,
  async (ctx: WordlessWorld, images: string, ultrathink?: string) => {
    await openForImages(ctx, images, ultrathink !== undefined);
    await sendOnlyImages(ctx, "running");
  },
);

step(
  "the user queued {string} with no text and the ultrathink effort",
  async (ctx: WordlessWorld, name: string) => {
    await openForImages(ctx, `"${name}"`, true);
    ctx.loadImages!();
    await startRun(ctx);
    await sendOnlyImages(ctx, "queued", 1);
  },
);

step("the user edits the queued message", async (ctx: WordlessWorld) => {
  await clickText(ctx, "✎ Edit");
  await settleWorld(ctx);
});

const PREFIX = "Ultrathink:\n";

step(
  "the editor holds only the ultrathink prefix and {string}",
  async (ctx: WordlessWorld, name: string) => {
    const { text, attachments } = composer(ctx);
    expect(text).toBe(PREFIX);
    expect(attachments.map((entry) => entry.name)).toEqual([name]);
    expect(await snapshot(ctx)).toContain("editing queued message · Esc to cancel");
  },
);

step(
  "saving it with no words keeps it a message of only {string} with the ultrathink effort",
  async (ctx: WordlessWorld, name: string) => {
    await pressKey(ctx, "Enter");
    await settleWorld(ctx);
    // The text alone: its images are left as they are.
    const [saved, ...others] = callsTo(ctx, "editQueued");
    expect(others).toEqual([]);
    expect(saved!.args.slice(1)).toEqual([currentRun(ctx), "Ultrathink:"]);
    ctx.turns!.messages.at(-1)!.text = "Ultrathink:";
    await sync(ctx);
    await settleWorld(ctx);
    const queued = itemsOf(ctx, "message").at(-1)!;
    expect(queued.boxed).toBe(false);
    expect(linesOf(queued)).toEqual([expect.stringContaining("⏸ queued"), ""]);
    expect(geometry(findObject(ctx, `attachmentImage-att-${name}`)).visible).toBe(true);
  },
);

/** The images sent in this scenario load once it says so. */
async function openForImages(ctx: WordlessWorld, images: string, ultrathink: boolean) {
  const loaded = deferred();
  ctx.loadImages = loaded.resolve;
  ctx.hostOptions = { ...ctx.hostOptions, inlineImages: "direct", imageProtocol: "kitty" };
  await openSearchable(ctx, [], {
    // What its machine gives out can be read, as pasting a copied image does.
    getAttachmentUrl: async () => `data:image/png;base64,${Buffer.from(PNG).toString("base64")}`,
    getAttachmentImage: async () => {
      await loaded.promise;
      return decodeImage(PNG);
    },
  });
  ctx.sent = {
    names: [...images.matchAll(/"([^"]*)"/g)].map((match) => match[1]!),
    prefix: ultrathink ? PREFIX : "",
  };
}

// The MC names the thread from the title and first message a client gives it.
step(
  "the thread's generated title does not use the prompt the agent received for it",
  async (ctx: WordlessWorld) => {
    ctx.loadImages!();
    await pressKey(ctx, "Ctrl+N");
    for (const name of ctx.sent!.names) {
      ctx.fake!.workspaceFiles.set(name, PNG);
      ctx.host!.dispatch("composer.attach", { path: name });
    }
    await settleWorld(ctx);
    await pressKey(ctx, "Enter");
    await settleWorld(ctx);
    expect(callsTo(ctx, "createThread").map(({ args }) => args[0])).toEqual([
      expect.objectContaining({
        title: "Image attachment",
        firstMessage: "",
        attachments: [expect.objectContaining({ name: "cart.png" })],
      }),
    ]);
  },
);

/** The images asked for to paste, which name their thread; drawing them in the timeline does not. */
const readForPaste = (ctx: WordlessWorld) =>
  callsTo(ctx, "getAttachmentUrl").flatMap(({ args }) => (args.length === 3 ? [args] : []));

step("the user copies the message and pastes it into the composer", async (ctx: WordlessWorld) => {
  ctx.loadImages!();
  await runPaletteCommand(ctx, "Copy a message…");
  // It has no words, the prompt the agent got for it included, so its images name it.
  expect(select(ctx).options.map((option) => option.label)).toEqual(["cart.png"]);
  await chooseInPicker(ctx, "cart.png");
  expect(statusText(ctx)).toBe("Images copied: paste them in a prompt to attach them.");
  // Nothing is read from its machine until it is pasted.
  expect(readForPaste(ctx)).toEqual([]);
  await pasteText(ctx, ctx.clipboard!.at(-1)!);
});

step("the composer attaches {string}", async (ctx: WordlessWorld, name: string) => {
  const attached = () => composer(ctx).attachments.map((entry) => entry.name);
  expect(attached()).toEqual([name]);
  expect(composer(ctx).text).toBe("");
  expect(readForPaste(ctx)).toEqual([[`att-${name}`, undefined, thread().id]]);
  // Pasted again it is not there twice; once words are copied, the same text is only text.
  const images = ctx.clipboard!.at(-1)!;
  await pasteText(ctx, images);
  expect(attached()).toEqual([name]);
  await runPaletteCommand(ctx, "Copy thread link");
  expect(ctx.clipboard!.at(-1)).not.toBe(images);
  await pasteText(ctx, images);
  expect(attached()).toEqual([name]);
  expect(composer(ctx).text).toContain(images);
});

/** The boxes the message's images have on screen, loading or loaded, and nothing else in it. */
async function imageBoxes(ctx: WordlessWorld, status: "loading" | "ready") {
  const screen = await snapshot(ctx);
  const [sent] = itemsOf(ctx, "message");
  expect(sent).toMatchObject({ boxed: false, align: "right" });
  expect(linesOf(sent!)).toEqual([""]);
  const item = geometry(findObject(ctx, `timelineItem-${sent!.key}`));
  return ctx.sent!.names.map((name) => {
    // The name holds the place of an image on its way.
    expect(screen.includes(name)).toBe(status === "loading");
    const image = findObject(ctx, `attachmentImage-att-${name}`);
    expect(geometry(image).visible).toBe(status === "ready");
    if (status === "ready") expect(image.get("status")).toBe("ready");
    const box = geometry(findObject(ctx, `imageTile-att-${name}`));
    expect(box.height).toBe(item.height);
    return box;
  });
}

/** 384 pixels in the 18 × 35 cells the client takes a terminal to have. */
const IMAGE_ROWS = 11;

step(
  /^the message shows "([^"]*)" at a fixed height without a text bubble behind them$/,
  async (ctx: WordlessWorld, name: string) => {
    expect(ctx.sent!.names).toEqual([name]);
    const [loading] = await imageBoxes(ctx, "loading");
    expect(loading!.height).toBe(IMAGE_ROWS);
    ctx.loadImages!();
    await settleWorld(ctx);
    const [shown] = await imageBoxes(ctx, "ready");
    expect(shown!.height).toBe(IMAGE_ROWS);
    // Its own shape: twice as wide as it is tall.
    expect((shown!.width * 18) / (shown!.height * 35)).toBeCloseTo(2, 1);
    ctx.host!.dispatch("image.open", { id: `att-${name}` });
    expect(hostState(ctx, "imageViewer")).toMatchObject({ id: `att-${name}` });
    ctx.host!.dispatch("image.close");
  },
);

step(
  "the message shows both images side by side in one collage without a text bubble behind them",
  async (ctx: WordlessWorld) => {
    const loading = await imageBoxes(ctx, "loading");
    ctx.loadImages!();
    await settleWorld(ctx);
    const [left, right, ...more] = await imageBoxes(ctx, "ready");
    expect(more).toEqual([]);
    expect([left, right]).toEqual(loading);
    expect(right).toMatchObject({ y: left!.y, height: left!.height });
    expect(right!.x).toBe(left!.x + left!.width + 1);
    expect(Math.abs(right!.width - left!.width)).toBeLessThanOrEqual(1);
  },
);

step(
  "the prompt the agent received for them shows nowhere: not in the message, its queue preview or find in thread",
  async (ctx: WordlessWorld) => {
    const words = /attached one or more|without additional text|Ultrathink/i;
    expect(await snapshot(ctx)).not.toMatch(words);
    // Two more wait in the queue: their rows, and the list an edit is picked from.
    const runs = [await sendOnlyImages(ctx, "queued", 1), await sendOnlyImages(ctx, "queued", 2)];
    const waiting = itemsOf(ctx, "message").slice(1).map(linesOf);
    expect(waiting).toHaveLength(2);
    for (const rows of waiting) expect(rows).toEqual([expect.stringContaining("⏸ queued"), ""]);
    ctx.host!.dispatch("composer.queue.edit", undefined);
    await settleWorld(ctx);
    const names = ctx.sent!.names.join(", ");
    const picker = await snapshot(ctx);
    expect(picker).toContain(`1. ${names}`);
    expect(picker).toContain(`2. ${names}`);
    expect(picker).not.toMatch(words);
    await pressKey(ctx, "Escape");
    ctx.host!.dispatch("composer.queue.edit", { runId: runs[0] });
    await settleWorld(ctx);
    expect(composer(ctx).text).toBe(ctx.sent!.prefix);
    await pressKey(ctx, "Escape");
    // The MC counts what it stores, which for a message sent here is not the prompt.
    await pressKey(ctx, "Ctrl+X");
    await pressKey(ctx, "/");
    await findText(ctx, "additional text");
    expect(findBar(ctx)).toMatchObject({ count: "No matches" });
    expect(markedMatch(ctx)).toBeNull();
  },
);

// Upstream #33298. The second waits for its file, so the MC has none of its images yet.
step(
  "two queued messages each have several images and one is still being saved",
  async (ctx: WordlessWorld & UploadWorld) => {
    // The Background's client draws no images.
    await closeClient(ctx);
    await openForImages(ctx, '"cart.png" and "total.png"', false);
    ctx.loadImages!();
    await startRun(ctx);
    await sendOnlyImages(ctx, "queued", 1);
    // Pasted first: with an upload held, `settle` no longer waits for an image to be decoded.
    for (let pasted = 0; pasted < 3; pasted += 1) await pasteBytes(ctx, PNG, "image/png");
    holdUploads(ctx);
    await attachByPath(ctx, "schema.sql");
    expect(composer(ctx).attachments).toHaveLength(4);
    await pressKey(ctx, "Enter");
    await settleWorld(ctx);
    expect(callsTo(ctx, "sendReply")).toEqual([]);
  },
);

/** The images of the message on its way, as it draws them. */
const sendingTiles = (ctx: World) =>
  (itemsOf(ctx, "message").at(-1)!.lines as unknown as TimelineLine[]).flatMap(({ tiles }) => [
    ...(tiles ?? []),
  ]);

step(
  "the user opens an image from the message still being saved",
  async (ctx: WordlessWorld & UploadWorld) => {
    const tiles = sendingTiles(ctx);
    expect(tiles).toHaveLength(3);
    await clickObject(ctx, `imageTile-${tiles[1]!.id}`);
    expect(hostState(ctx, "mode")).toBe("imagePreview");
  },
);

step(
  "the viewer offers only images from that message",
  async (ctx: WordlessWorld & UploadWorld) => {
    const own = sendingTiles(ctx).map(({ id }) => id);
    const seen = async (at: number) => {
      await snapshot(ctx);
      expect(hostState(ctx, "imageViewer")).toMatchObject({
        id: own[at],
        position: `${at + 1} of 3`,
        note: null,
      });
      expect(findObject(ctx, "imageViewerImage").get("status")).toBe("ready");
    };
    await seen(1);
    await pressKey(ctx, "Right");
    await seen(2);
    // Saved while the viewer is open, it still steps through the same images.
    await endUpload(ctx, (upload) => upload.resolve("pending-schema"));
    expect(callsTo(ctx, "sendReply")).toHaveLength(1);
    await pressKey(ctx, "Right");
    await seen(0);
    // Its machine was never asked for what it did not have.
    const asked = callsTo(ctx, "getAttachmentUrl").map(({ args }) => args[0]);
    expect(asked.filter((id) => own.includes(String(id)))).toEqual([]);
    await pressKey(ctx, "Escape");
    expect(hostState(ctx, "imageViewer")).toBeNull();
  },
);

// The MC's links last an hour: once it is past, showing the thread asks for a new one.
step("more than an hour passes", async (ctx: ThreadWorld) => {
  ctx.nowMs = Date.now() + 61 * 60_000;
  await updateThread(ctx, () => ({}));
  await settle();
  await settle();
});

step(
  "the message shows the image {string} from a new address",
  async (ctx: ThreadWorld, name: string) => {
    const entry = itemsOf(ctx, "message")
      .flatMap((item) => item.lines)
      .find((candidate) => plain(candidate.text).includes(name));
    expect(entry).toMatchObject({
      action: "link.open",
      payload: { url: `${address(name)}?signature=2` },
    });
  },
);

step(
  /^the user sent the file "(.+)" of (\d+) MB with a message$/,
  async (ctx: ThreadWorld, name: string, megabytes: string) => {
    await openThread(ctx, {
      ...thread(),
      messages: [
        message("m-1", "user", "Here it is", 1, {
          attachments: [
            {
              type: "file",
              id: `att-${name.replace(/\W/g, "")}`,
              name,
              mimeType: "application/pdf",
              sizeBytes: Number(megabytes) * 1024 * 1024,
            },
          ],
        } as never),
      ],
    } as never);
  },
);

step(
  "the message shows {string} with its kind and size",
  async (ctx: ThreadWorld, name: string) => {
    const rows = itemsOf(ctx, "message").flatMap(linesOf);
    expect(rows.some((row) => row === `▤ ${name} · PDF · 2.0 MB  link unavailable`)).toBe(true);
    expect(await snapshot(ctx)).toContain(`▤ ${name} · PDF · 2.0 MB`);
  },
);

// A kind a newer environment added: the projection carries it with its name and nothing else we use.
step(
  "the message carries an attachment of a kind a newer environment added",
  async (ctx: ThreadWorld) => {
    await openThread(ctx, {
      ...thread(),
      messages: [
        message("m-1", "user", "Here it is", 1, {
          attachments: [
            {
              type: "hologram",
              id: "att-holo",
              name: "scan.holo",
              mimeType: "x/holo",
              sizeBytes: 4096,
            },
          ],
        } as never),
      ],
    } as never);
  },
);

step("the message lists the attachment by its name", async (ctx: ThreadWorld) => {
  const rows = itemsOf(ctx, "message").flatMap(linesOf);
  expect(rows.some((row) => row.includes("scan.holo"))).toBe(true);
  expect(await snapshot(ctx)).toContain("scan.holo");
});

step("there is nothing to open", async (ctx: ThreadWorld) => {
  const entry = itemsOf(ctx, "message")
    .flatMap((item) => item.lines)
    .find((candidate) => plain(candidate.text).includes("scan.holo"));
  expect(entry).toMatchObject({
    action: null,
    payload: null,
    image: null,
    parts: null,
    right: null,
  });
  // A click on its name opens nothing.
  const before = ctx.dispatched?.length ?? 0;
  await clickText(ctx, "scan.holo");
  expect(ctx.dispatched?.slice(before) ?? []).toEqual([]);
  expect(recorded(ctx, "getAttachmentUrl")).toEqual([]);
});

// The size a sent attachment reads, for a file and for an image alike.
const SIZED = new WeakMap<object, number>();

step("an attachment of {int} bytes", async (ctx: ThreadWorld, bytes: number) => {
  SIZED.set(ctx, bytes);
  // The composer Background opened the thread (`thread()`) without a thread world.
  ctx.thread ??= thread();
  await updateThread(ctx, () => ({
    messages: [
      message("m-1", "user", "Here they are", 1, {
        attachments: [
          {
            type: "file",
            id: "att-f",
            name: "a.pdf",
            mimeType: "application/pdf",
            sizeBytes: bytes,
          },
          { type: "image", id: "att-i", name: "a.png", mimeType: "image/png", sizeBytes: bytes },
        ],
      } as never),
    ],
  }));
});

step("its size reads {string}", async (ctx: ThreadWorld, size: string) => {
  expect(SIZED.has(ctx)).toBe(true);
  const rows = itemsOf(ctx, "message").flatMap(linesOf);
  expect(rows.some((row) => row.startsWith(`▤ a.pdf · PDF · ${size}`))).toBe(true);
  expect(rows.some((row) => row.startsWith(`▣ a.png · ${size}`))).toBe(true);
  expect(await snapshot(ctx)).toContain(`· ${size}`);
});

// --- A thread's error ----------------------------------------------------------------

/** The shell row of the open thread reports `error` as why its latest run failed. */
const showError = (ctx: ThreadWorld, error: string, extra: Record<string, unknown> = {}) =>
  showRow(ctx, { session: { status: "error", lastError: error }, latestTurn: null, ...extra });

/** The open thread's shell row, with these fields. */
async function showRow(ctx: ThreadWorld, fields: Record<string, unknown>) {
  if (!ctx.thread) await updateThread(ctx, () => ({}));
  ctx.fake!.emitShell(
    shell(
      [
        {
          id: "t1",
          projectId: "p1",
          title: ctx.threadTitle ?? "Thread one",
          updatedAt: "2026-07-13T00:00:00.000Z",
          ...fields,
        },
      ] as never,
      [{ ...project, title: ctx.projectTitle ?? project.title }] as never,
    ),
  );
  await settle();
  await snapshot(ctx);
}

step("the thread shows the error {string}", (ctx: ThreadWorld, error: string) =>
  showError(ctx, error),
);

step("the user dismisses the error", async (ctx: ThreadWorld) => {
  await clickText(ctx, "dismiss");
});

step("the error is hidden for this thread", async (ctx: ThreadWorld) => {
  expect(await snapshot(ctx)).not.toContain("Rate limited");
  // The way back stays on screen.
  await clickText(ctx, "error hidden");
  expect(await snapshot(ctx)).toContain("Rate limited");
  await clickText(ctx, "dismiss");
});

step("a different error on the same thread is still shown", async (ctx: ThreadWorld) => {
  await showError(ctx, "Connection lost");
  expect(await snapshot(ctx)).toContain("Connection lost");
});

/** The thread's second run, ended in `state`. */
const laterRun = (state: "error" | "completed") => ({
  turnId: "run-2",
  state,
  requestedAt: "2026-07-13T00:00:00.000Z",
  startedAt: "2026-07-13T00:00:00.000Z",
  completedAt: "2026-07-13T00:00:05.000Z",
  assistantMessageId: null,
});

step("a later run of the thread fails with {string}", async (ctx: ThreadWorld, error: string) => {
  await showError(ctx, error, { latestTurn: laterRun("error") });
});

// The MC's row once a later run completes: the failed run's error is gone.
step("a later run of the thread completes", async (ctx: ThreadWorld) => {
  await showError(ctx, "Rate limited", {
    session: { status: "ready", lastError: null },
    latestTurn: laterRun("completed"),
  });
});

step("the thread shows no error", async (ctx: ThreadWorld) => {
  const screen = await snapshot(ctx);
  expect(screen).not.toContain("Rate limited");
  expect(screen).not.toContain("error hidden");
});

step("the thread shows {string} as its error", async (ctx: ThreadWorld, error: string) => {
  const screen = await snapshot(ctx);
  expect(screen).toContain(error);
  expect(screen).not.toContain("error hidden");
});

// --- A usage limit -------------------------------------------------------------------

step(
  "the provider stopped the turn at its usage limit, resetting at the top of an hour",
  async (ctx: ThreadWorld) => {
    const reset = new Date(Math.ceil((Date.now() + 60_000) / 3_600_000) * 3_600_000);
    await showError(ctx, "You've hit your usage limit", {
      lastErrorClass: "usage_limit",
      usageLimitResetAt: reset.toISOString(),
    });
  },
);

step("the timeline shows one warning line naming when to retry", async (ctx: ThreadWorld) => {
  const [banner, ...rest] = itemsOf(ctx, "notice");
  expect(rest).toEqual([]);
  expect(linesOf(banner!)).toHaveLength(1);
  expect(linesOf(banner!)[0]).toMatch(/^⚠ Usage limit reached · resets .*:00/);
  expect(await snapshot(ctx)).toContain("Usage limit reached · resets");
});

// --- A steer restarts the run --------------------------------------------------------

step("the agent finished its reply", async (ctx: TurnWorld) => {
  await startRun(ctx);
  await addItem(ctx, "assistant_message", { id: "reply-1", text: "The cart total is done." });
});

step("the agent is in the middle of its reply", async (ctx: TurnWorld) => {
  await startRun(ctx);
  await addItem(ctx, "assistant_message", {
    id: "reply-1",
    text: "The cart total is half wri",
    status: "running",
    streaming: true,
  });
});

step(/^the user's steer restarts the run(?: before the turn closed)?$/, async (ctx: TurnWorld) => {
  // The MC marks the run the steer interrupted with the steer's run, which starts next.
  const interrupted = currentRun(ctx);
  await settleRun(ctx, "interrupted", 5);
  await setItem(ctx, "reply-1", { streaming: false });
  const steer = await startRun(ctx);
  const fixture = await turns(ctx);
  const run = fixture.runs.find((entry) => entry.id === interrupted)!;
  run.steeredByRunId = steer;
  await addItem(ctx, "user_message", {
    id: "steer-1",
    messageId: `message:${steer}`,
    text: "Add tax to the cart",
    inputIntent: "steer",
  });
  await addItem(ctx, "assistant_message", { id: "reply-2", text: "Tax added.", status: "running" });
});

step("the run ends interrupted without a steer", async (ctx: TurnWorld) => {
  // A crash, an MC restart or an import stops the reply; no stop request, no steer.
  await settleRun(ctx, "interrupted", 5);
  await setItem(ctx, "reply-1", { streaming: false });
  await startRun(ctx);
  await addItem(ctx, "assistant_message", { id: "reply-2", text: "Tax added.", status: "running" });
});

step("what the agent had written is not folded as cut off", async (ctx: TurnWorld) => {
  const screen = await snapshot(ctx);
  expect(screen).toContain("half wri");
  expect(screen).not.toContain("Cut off by a steer");
});

step("the finished reply stays visible as the turn's answer", async (ctx: TurnWorld) => {
  expect(await snapshot(ctx)).toContain("The cart total is done.");
});

step("it is not folded away as partial output", (ctx: TurnWorld) => {
  expect(itemsOf(ctx, "message").flatMap(linesOf).join("\n")).toContain("The cart total is done.");
  expect(shownItems(ctx).flatMap(linesOf).join("\n")).not.toContain("Cut off by a steer");
});

step(
  "what the agent had written is folded under {string}",
  async (ctx: TurnWorld, label: string) => {
    const screen = await snapshot(ctx);
    expect(screen).toContain(label);
    expect(screen).not.toContain("half wri");
    await clickText(ctx, label);
    expect(await snapshot(ctx)).toContain("half wri");
  },
);

// --- The context window reading ------------------------------------------------------

step(
  /^the agent has used ([\d,]+) tokens (of .+)$/,
  async (ctx: TurnWorld, tokens: string, window: string) => {
    const fixture = await turns(ctx);
    const maxTokens = /^of a ([\d,]+) token window$/.exec(window)?.[1];
    fixture.thread = { ...fixture.thread, activeProviderThreadId: "provider-thread-1" };
    fixture.providerThreads = [
      {
        id: "provider-thread-1",
        driver: "codex",
        providerInstanceId: "codex",
        providerSessionId: null,
        nativeThreadRef: null,
        status: "idle",
        contextUsage: {
          usedTokens: Number(tokens.replaceAll(",", "")),
          ...(maxTokens && { maxTokens: Number(maxTokens.replaceAll(",", "")) }),
        },
        createdAt: DateTime.makeUnsafe(new Date(NOW_MS - 3_600_000)),
        updatedAt: DateTime.makeUnsafe(new Date(NOW_MS)),
      },
    ];
    await sync(ctx);
  },
);

// --- A diff's compact counts -----------------------------------------------------------

step(/^a diff adds ([\d,]+) lines$/, async (ctx: TurnWorld, lines: string) => {
  const additions = Number(lines.replaceAll(",", ""));
  await startRun(ctx);
  await addItem(ctx, "file_change", { fileName: "src/cart.ts" });
  await addItem(ctx, "assistant_message", { text: "Done." });
  await addItem(ctx, "checkpoint", {
    checkpointId: "checkpoint",
    scopeId: "scope-1",
    files: [{ path: "src/cart.ts", kind: "modified", additions, deletions: 0 }],
  });
  await settleRun(ctx, "completed", 30);
});

step("its summary and file row read {string}", async (ctx: TurnWorld, reading: string) => {
  const lines = linesOf(lastOf(ctx, "files"));
  // The summary line and the one file's row both carry the compact count.
  expect(lines[0]).toContain(reading);
  expect(lines.find((line) => line.includes("cart.ts"))).toContain(reading);
  expect(await snapshot(ctx)).toContain(reading);
});

step("the context window reads {string}", async (ctx: TurnWorld, reading: string) => {
  expect(plain(hostState(ctx, "timeline").context)).toContain(reading);
  expect(await snapshot(ctx)).toContain(reading);
});

// --- A stopped limited thread resumes at the reset ------------------------------------

step(
  "a connected environment with the thread {string} on Claude",
  async (ctx: ThreadWorld, title: string) => {
    ctx.threadTitle = title;
    const [codex, claude] = PROVIDERS;
    // Its MC can start fresh sessions, and Claude brings a "/clear" of its own.
    const slashCommands = [
      { name: "clear", description: "Clear the conversation" },
      { name: "review", description: "Review the working tree" },
    ];
    await openThread(
      ctx,
      { ...thread(), title, modelSelection: { instanceId: "claude", model: "opus" } } as never,
      {
        getServerConfig: async () =>
          ({
            settings: DEFAULT_SERVER_SETTINGS,
            providers: [codex, { ...claude, slashCommands }],
            environment: {
              environmentId: "env-here",
              capabilities: { threadFreshSessions: true },
            },
          }) as never,
      },
    );
  },
);

/** 14:00 today, local time: the reset the scenario names. */
const resetAtTwo = () => {
  const reset = new Date();
  reset.setHours(14, 0, 0, 0);
  return reset;
};

step(
  "the user stopped {string} after it stopped on a usage limit that resets at {word}",
  async (ctx: ThreadWorld, _title: string, time: string) => {
    expect(time).toBe("14:00");
    const reset = resetAtTwo();
    // The MC's row for the stopped run: it ended before the reset, which is still to come.
    await showError(ctx, "You've hit your usage limit", {
      lastErrorClass: "usage_limit",
      usageLimitResetAt: reset.toISOString(),
      latestTurn: {
        turnId: "run-limit",
        state: "interrupted",
        requestedAt: new Date(reset.getTime() - 7_200_000).toISOString(),
        startedAt: new Date(reset.getTime() - 7_200_000).toISOString(),
        completedAt: new Date(reset.getTime() - 3_600_000).toISOString(),
        assistantMessageId: null,
      },
    });
    ctx.limitReset = reset.toISOString();
  },
);

step("the user chooses to resume at the reset", async (ctx: ThreadWorld) => {
  expect(await snapshot(ctx)).toContain("Resume at the reset");
  await clickText(ctx, "Resume at the reset");
  await settleWorld(ctx);
});

step(
  "{string} continues on its own at {word}",
  async (ctx: ThreadWorld, _title: string, time: string) => {
    expect(time).toBe("14:00");
    // What the MC expects: this run, this reset, auto-resume on.
    expect(callsTo(ctx, "setLimitRecovery").map((call) => call.args)).toEqual([
      ["t1", { runId: "run-limit", resetAt: ctx.limitReset, autoResume: true }],
    ]);
    // The MC arms it and the row says so.
    await showError(ctx, "You've hit your usage limit", {
      lastErrorClass: "usage_limit",
      usageLimitResetAt: ctx.limitReset,
      limitRecovery: { runId: "run-limit", resetAt: ctx.limitReset, autoResume: true },
      latestTurn: {
        turnId: "run-limit",
        state: "interrupted",
        requestedAt: ctx.limitReset,
        startedAt: ctx.limitReset,
        completedAt: new Date(Date.parse(ctx.limitReset!) - 3_600_000).toISOString(),
        assistantMessageId: null,
      },
    });
    const screen = await snapshot(ctx);
    expect(screen).toContain("Usage limit reached · Resumes ");
    expect(screen).toContain(formatUpcomingTimestamp(ctx.limitReset!, "locale", Date.now()));
    expect(screen).not.toContain("⧉ Resume at the reset");
  },
);

// --- A scheduled resume is cancelled ---------------------------------------------------

/** The MC's row once it has armed the resume, or dropped it again. */
const showLimitRow = (ctx: ThreadWorld, armed: boolean) =>
  showError(ctx, "You've hit your usage limit", {
    lastErrorClass: "usage_limit",
    usageLimitResetAt: ctx.limitReset,
    ...(armed
      ? { limitRecovery: { runId: "run-limit", resetAt: ctx.limitReset, autoResume: true } }
      : {}),
    latestTurn: {
      turnId: "run-limit",
      state: "interrupted",
      requestedAt: ctx.limitReset,
      startedAt: ctx.limitReset,
      completedAt: new Date(Date.parse(ctx.limitReset!) - 3_600_000).toISOString(),
      assistantMessageId: null,
    },
  });

// --- A usage limit that resets at 3 pm ---------------------------------------------------

/** 3 pm today, local time; the scenario's own clock starts an hour before it. */
const THREE_PM = new Date().setHours(15, 0, 0, 0);
const AN_HOUR_BEFORE = THREE_PM - 3_600_000;

step(
  "the thread stopped because the provider's usage limit was reached",
  async (ctx: ThreadWorld) => {
    await updateThread(ctx, () => ({}));
    ctx.nowMs = AN_HOUR_BEFORE; // opening the thread put the real clock back
    ctx.limitReset = new Date(THREE_PM).toISOString();
  },
);

step(/^the limit resets at 3 pm$/, async (ctx: ThreadWorld) => {
  await showLimitRow(ctx, false);
  expect(await snapshot(ctx)).toContain("Usage limit reached · resets ");
});

/** What the thread's one limit line offers now, in the words a click reaches. */
async function offers(ctx: ThreadWorld, armed: boolean) {
  const screen = await snapshot(ctx);
  expect(screen.includes("Usage limit reached · Resumes ")).toBe(armed);
  expect(screen.includes("⧉ Resumes on its own · cancel")).toBe(armed);
  expect(screen.includes("⧉ Resume at the reset")).toBe(!armed);
  if (armed) {
    expect(screen).toContain(
      `Resumes ${formatUpcomingTimestamp(ctx.limitReset!, "locale", AN_HOUR_BEFORE)}`,
    );
  }
}

step("the user chooses to resume at reset", async (ctx: ThreadWorld) => {
  await offers(ctx, false);
  await clickText(ctx, "Resume at the reset");
  await settleWorld(ctx);
});

step("the user cancels the auto-resume", async (ctx: ThreadWorld) => {
  // The setting that resumes limited threads had the MC arm it.
  await showLimitRow(ctx, true);
  await offers(ctx, true);
  await clickText(ctx, "· cancel");
  await settleWorld(ctx);
});

/** The one thing asked of the MC: this run, at this reset, resumed or not. */
const askedToResume = (ctx: ThreadWorld, autoResume: boolean) =>
  expect(callsTo(ctx, "setLimitRecovery").map((call) => call.args)).toEqual([
    ["t1", { runId: "run-limit", resetAt: ctx.limitReset, autoResume }],
  ]);

step("the thread continues at 3 pm", async (ctx: ThreadWorld) => {
  askedToResume(ctx, true);
  expect(statusText(ctx)).toBe("Saved: resume at the reset.");
  await showLimitRow(ctx, true);
  await offers(ctx, true);
  // At 3 pm the MC starts the run; the client asks for nothing more, and the limit is gone.
  ctx.nowMs = THREE_PM + 1000;
  await showRow(ctx, {
    session: { status: "running", lastError: null },
    latestTurn: {
      turnId: "run-resumed",
      state: "running",
      requestedAt: ctx.limitReset,
      startedAt: ctx.limitReset,
      completedAt: null,
      assistantMessageId: null,
    },
  });
  expect(await snapshot(ctx)).not.toContain("Usage limit reached");
  askedToResume(ctx, true);
  expect(callsTo(ctx, "resumeRun")).toEqual([]);
});

step("the thread waits for the user after 3 pm", async (ctx: ThreadWorld) => {
  askedToResume(ctx, false);
  expect(statusText(ctx)).toBe("Saved: no resume at the reset.");
  await showLimitRow(ctx, false);
  await offers(ctx, false);
  // Past the reset nothing starts on its own, and the line no longer promises it.
  ctx.nowMs = THREE_PM + 1000;
  await updateThread(ctx, (thread) => ({ ...thread, updatedAt: ctx.limitReset! }));
  const screen = await snapshot(ctx);
  expect(screen).toContain("Usage limit reached · reset ");
  expect(screen).not.toContain("Resumes ");
  askedToResume(ctx, false);
  expect(callsTo(ctx, "resumeRun")).toEqual([]);
});

step("the user chose to resume at the reset", async (ctx: ThreadWorld) => {
  await clickText(ctx, "Resume at the reset");
  await settleWorld(ctx);
  await showLimitRow(ctx, true);
  expect(await snapshot(ctx)).toContain("· cancel");
  ctx.fake!.calls.length = 0;
});

step("the user cancels the scheduled resume", async (ctx: ThreadWorld) => {
  await clickText(ctx, "· cancel");
  await settleWorld(ctx);
});

step(
  "{string} does not continue at {word}",
  async (ctx: ThreadWorld, _title: string, time: string) => {
    expect(time).toBe("14:00");
    // The MC is told to stop resuming this run at this reset.
    expect(callsTo(ctx, "setLimitRecovery").map((call) => call.args)).toEqual([
      ["t1", { runId: "run-limit", resetAt: ctx.limitReset, autoResume: false }],
    ]);
    expect(statusText(ctx)).toBe("Saved: no resume at the reset.");
    // The MC drops it, and the line goes back to offering the resume.
    await showLimitRow(ctx, false);
    const screen = await snapshot(ctx);
    expect(screen).toContain("Resume at the reset");
    expect(screen).not.toContain("Resumes ");
  },
);
