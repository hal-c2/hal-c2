// features/timeline/runs-and-queue.feature on the terminal client: where what a message was
// sent with stands, and what can be done with it. A video is a line that opens where it plays.
import { expect } from "bun:test";
import { decodeImage } from "@hal-c2/opentui-image";
import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

import { step } from "../../steps.ts";
import { thread } from "../fakeClient.ts";
import { clickText, statusText } from "../threadUi.ts";
import { hostState, message, openThread, plain, recorded, updateThread } from "../threadWorld.ts";
import type { TurnWorld } from "../turnWorld.ts";
import { findObject, geometry, pressKey, settle, snapshot, type World } from "../world.ts";
import type { TuiFilesState } from "../../../src/host/filesState.ts";
import type { TimelineItem, TimelineLine, TimelineState } from "../../../src/host/timelineState.ts";
import { PNG } from "./appearance.steps.ts";
import { openOnThread } from "./composer.steps.ts";
import { attachByPath, endUpload, holdUploads, type UploadWorld } from "./uploads.steps.ts";

interface Sent {
  readonly name: string;
  readonly mimeType: string;
  readonly sizeBytes?: number;
  readonly source?: object;
  /** What its machine serves for it. */
  readonly holds?: string | Uint8Array;
}

const typeOf = (name: string) =>
  ({ png: "image/png", mp4: "video/mp4", pdf: "application/pdf", m4a: "audio/mp4" })[
    name.split(".").at(-1)!
  ] ?? "text/plain";
const named = (name: string): Sent => ({ name, mimeType: typeOf(name) });

interface SentWorld extends TurnWorld {
  /** What the thread's machine serves, by attachment. */
  served?: Map<string, Sent["holds"]>;
}

/** The thread holds one message for each of `sent`, on a terminal that draws images. */
async function send(ctx: SentWorld, ...sent: Array<{ text: string; with: Sent[] }>) {
  const served = (ctx.served ??= new Map());
  for (const { name, holds = "x" } of sent.flatMap((one) => one.with))
    served.set(`att-${name}`, holds);
  const messages = sent.map(({ text, with: files }, at) =>
    message(`m-${at}`, "user", text, at, {
      attachments: files.map((file) => ({
        type: file.mimeType.startsWith("image/") ? "image" : "file",
        id: `att-${file.name}`,
        sizeBytes: 2048,
        ...file,
        holds: undefined,
      })),
    } as never),
  );
  if (!ctx.app) {
    ctx.hostOptions = { ...ctx.hostOptions, inlineImages: "direct", imageProtocol: "kitty" };
    await openThread(ctx, { ...thread(), messages: [] } as never, {
      getAttachmentUrl: async (id, file) =>
        `data:${file?.mimeType ?? ""};base64,${Buffer.from(served.get(id)!).toString("base64")}`,
      getAttachmentImage: async () => decodeImage(PNG),
    });
  }
  await updateThread(ctx, () => ({ messages }) as never);
  await settle(ctx);
}

const itemsOf = (ctx: World, kind: string) =>
  (hostState(ctx, "timeline") as TimelineState).items.filter((item) => item.kind === kind);
/** A line as it is drawn: its parts, when it has them. */
const drawn = (line: TimelineLine) =>
  (line.parts ?? [line]).map(({ text }) => plain(text)).join("");
const rows = (item: TimelineItem) => item.lines.map(drawn);
/** The item that shows `name`. */
function itemWith(ctx: World, name: string): TimelineItem {
  const found = itemsOf(ctx, "message").filter((item) =>
    item.lines.some(
      (line) => drawn(line).includes(name) || line.tiles?.some((tile) => tile.name === name),
    ),
  );
  expect(found.map(({ key }) => key)).toHaveLength(1);
  return found[0]!;
}

// --- Sent with text -------------------------------------------------------------------

const WORDS = "Here is the bug";

step(
  /^the user sent ("[^"]*"(?: and "[^"]*")?) with the text "Here is the bug"$/,
  async (ctx: SentWorld, media: string) => {
    const names = [...media.matchAll(/"([^"]*)"/g)].map((match) => match[1]!);
    await send(ctx, { text: WORDS, with: [...names, "steps.txt"].map(named) });
  },
);

/** Outside any bubble, right over the one that holds the words, on the user's side. */
function standsAbove(ctx: World, name: string) {
  const media = itemWith(ctx, name);
  const bubble = itemWith(ctx, WORDS);
  expect(media).toMatchObject({ boxed: false, align: "right" });
  expect(bubble).toMatchObject({ boxed: true, align: "right" });
  expect(rows(bubble).join("\n")).not.toContain(name);
  const [over, under] = [media, bubble].map(({ key }) =>
    geometry(findObject(ctx, `timelineItem-${key}`)),
  );
  expect(under!.y).toBe(over!.y + over!.height);
  expect(under!.x + under!.width).toBe(over!.x + over!.width);
}

const tileOf = (ctx: World, name: string) => {
  expect(geometry(findObject(ctx, `attachmentImage-att-${name}`)).visible).toBe(true);
  return geometry(findObject(ctx, `imageTile-att-${name}`));
};

/** The height every image sent on its own has, in rows. */
const IMAGE_ROWS = 11;

/** As tall as any image, and twice as wide as it is tall like the picture. */
function inItsOwnShape(ctx: World, name: string) {
  const { width, height } = tileOf(ctx, name);
  expect(height).toBe(IMAGE_ROWS);
  expect((width * 18) / (height * 35)).toBeCloseTo(2, 1);
}

step(
  '{string} shows at a fixed height in its own proportions above the bubble holding "Here is the bug"',
  async (ctx: World, name: string) => {
    standsAbove(ctx, name);
    inItsOwnShape(ctx, name);
  },
);

step(
  'both images show as one collage above the bubble holding "Here is the bug"',
  async (ctx: World) => {
    standsAbove(ctx, "cart.png");
    expect(itemWith(ctx, "checkout.png")).toEqual(itemWith(ctx, "cart.png"));
    const [left, right] = ["cart.png", "checkout.png"].map((name) => tileOf(ctx, name));
    expect(right).toMatchObject({ y: left!.y, height: left!.height });
    expect(right!.x).toBe(left!.x + left!.width + 1);
  },
);

/** The line of a video: marked as one, and leading to where it plays, as the video it is. */
function showsVideo(ctx: World, name: string) {
  const line = itemWith(ctx, name).lines.find((one) => drawn(one).includes(name))!;
  expect(drawn(line)).toStartWith(`▶ ${name} · MP4 · 2 KB  data:video/mp4`);
  expect(line).toMatchObject({
    action: "link.open",
    payload: { url: expect.stringMatching(/^data:video\/mp4/) },
  });
}

step(
  '{string} shows as a video of its own above the bubble holding "Here is the bug"',
  async (ctx: World, name: string) => {
    standsAbove(ctx, name);
    showsVideo(ctx, name);
  },
);

step("files sent with the text stay inline in the bubble", async (ctx: World) => {
  const bubble = itemWith(ctx, "steps.txt");
  expect(bubble.key).toBe(itemWith(ctx, WORDS).key);
  expect(rows(bubble)[0]).toStartWith("▤ steps.txt · TXT · 2 KB");
});

// --- Sent on its own ------------------------------------------------------------------

/** Name over details, with a way to read it and one to keep it, and no bubble. */
async function showsCard(ctx: World, name: string, details: string) {
  const card = itemWith(ctx, name);
  expect(card).toMatchObject({ boxed: false, align: "right" });
  expect(rows(card)).toEqual([`▤ ${name}`, `  ${details} · Preview · ⤓ Download`]);
  const screen = await snapshot(ctx);
  expect(screen).toContain(`${details} · Preview · ⤓ Download`);
  // Every item of the message but its stamp is the card: no bubble with or without words.
  expect(itemsOf(ctx, "message").filter(({ boxed }) => boxed)).toEqual([]);
}

const viewer = (ctx: World) => hostState(ctx, "files") as TuiFilesState;

step("the user sent {string} of 2 MB with no text", async (ctx: SentWorld, name: string) => {
  const holds = Buffer.from([0x25, 0x50, 0x44, 0x46, 0, 0xff, 7]);
  await send(ctx, { text: "", with: [{ ...named(name), sizeBytes: 2 * 1024 * 1024, holds }] });
});

step(
  "the message shows a card for {string} with its icon, name, type and size and no text bubble",
  (ctx: World, name: string) => showsCard(ctx, name, "PDF · 2.0 MB"),
);

step("the card opens the file's preview and offers to download it", async (ctx: SentWorld) => {
  // Nothing of it was fetched to show the card.
  expect(recorded(ctx, "getAttachmentUrl")).toEqual([]);
  await clickText(ctx, "Preview");
  await settle(ctx);
  expect(viewer(ctx)).toMatchObject({ open: true, title: "attachment · report.pdf", project: "" });
  // No terminal shows a PDF: its preview says so and where to go instead.
  expect(await snapshot(ctx)).toContain("Download it instead.");
  await pressKey(ctx, "Escape");
  expect(viewer(ctx).open).toBe(false);
  await clickText(ctx, "⤓ Download");
  await settle(ctx);
  const saved = NodePath.join(ctx.downloadsDir!, "report.pdf");
  expect(statusText(ctx)).toContain(`Downloaded to ${saved}`);
  expect([...NodeFS.readFileSync(saved)]).toEqual([0x25, 0x50, 0x44, 0x46, 0, 0xff, 7]);
  const asked = { fileName: "report.pdf", mimeType: "application/pdf" };
  expect(recorded(ctx, "getAttachmentUrl")).toEqual([
    ["att-report.pdf", asked],
    ["att-report.pdf", asked],
  ]);
});

step("a file sent with text still shows inline in its bubble", async (ctx: SentWorld) => {
  await send(ctx, { text: WORDS, with: [named("report.pdf")] });
  const bubble = itemWith(ctx, "report.pdf");
  expect(bubble.boxed).toBe(true);
  expect(rows(bubble)).toEqual([
    expect.stringMatching(/^▤ report\.pdf · PDF · 2 KB {2}data:/),
    "",
    WORDS,
  ]);
});

const ALONE: Record<string, Sent> = {
  "a long paste that became an attachment": {
    ...named("pasted-text.txt"),
    source: { _tag: "pasted-text" },
  },
  "a voice note": named("voice-note.m4a"),
  "a snapshot taken with the desktop": {
    ...named("snapshot.png"),
    source: { kind: "snap-shot", capturedAt: "", appName: "Shop", windowTitle: "Cart" },
  },
};

step(
  /^the user sent (a long paste that became an attachment|a voice note|a snapshot taken with the desktop) with no text$/,
  (ctx: SentWorld, what: string) => send(ctx, { text: "", with: [ALONE[what]!] }),
);

step(
  "the user sent {string} that is still uploading with no text",
  async (ctx: UploadWorld, name: string) => {
    await openOnThread(ctx, { ...thread(), messages: [] } as never);
    holdUploads(ctx);
    await attachByPath(ctx, name);
    await pressKey(ctx, "Enter");
    await settle(ctx);
  },
);

step('the message shows it as "Pasted text", not its file name', async (ctx: World) => {
  await showsCard(ctx, "Pasted text", "TXT · 2 KB");
  expect(await snapshot(ctx)).not.toContain("pasted-text");
});

step("the message shows the voice note in a bubble of its own", async (ctx: World) => {
  const [note, ...more] = itemsOf(ctx, "message").filter(({ boxed }) => boxed);
  expect(more).toEqual([]);
  expect(rows(note!)).toEqual([expect.stringMatching(/^♪ voice-note\.m4a · M4A · 2 KB {2}data:/)]);
  expect(note!.lines[0]).toMatchObject({ action: "link.open" });
});

// A terminal draws every image with square corners: a snapshot is drawn as the others are.
step(
  "the message shows the snapshot in its own proportions, rounded like other images",
  async (ctx: SentWorld) => {
    expect(itemWith(ctx, "snapshot.png")).toMatchObject({ boxed: false, align: "right" });
    inItsOwnShape(ctx, "snapshot.png");
    const snapshotBox = tileOf(ctx, "snapshot.png");
    await send(ctx, { text: "", with: [named("cart.png")] });
    expect(tileOf(ctx, "cart.png")).toEqual(snapshotBox);
  },
);

step(
  'the message shows "Sending…" on the card where its type and size go, without buttons',
  async (ctx: UploadWorld) => {
    const card = itemWith(ctx, "▤ report.pdf");
    expect(card.boxed).toBe(false);
    expect(rows(card).slice(-2)).toEqual(["▤ report.pdf", "  Sending…"]);
    for (const { action, parts } of card.lines.slice(-2)) {
      expect(action).toBeNull();
      expect((parts ?? []).filter((part) => part.action !== "")).toEqual([]);
    }
    const screen = await snapshot(ctx);
    expect(screen).toContain("  Sending…");
    expect(screen).not.toMatch(/Preview|Download/);
    // It goes with the message once the file is there.
    await endUpload(ctx, (upload) => upload.resolve("pending-report"));
    expect(recorded(ctx, "sendReply")).toHaveLength(1);
  },
);

// --- TypeScript -----------------------------------------------------------------------

const CODE = "export const clamp = (value: number) => value;";

step(
  "the user sent {string} with the type {string}",
  (ctx: SentWorld, name: string, mimeType: string) =>
    send(
      ctx,
      { text: "", with: [{ name, mimeType, holds: CODE }] },
      { text: "", with: [named("demo.mp4")] },
    ),
);

step(
  "the message shows {string} as a code file with a text preview",
  async (ctx: SentWorld, name: string) => {
    const card = itemWith(ctx, name);
    expect(rows(card)).toEqual([`▤ ${name}`, "  TS · 2 KB · Preview · ⤓ Download"]);
    await clickText(ctx, "Preview");
    await settle(ctx);
    expect(viewer(ctx).viewer).toMatchObject({ path: name, filetype: "typescript", text: CODE });
    expect(await snapshot(ctx)).toContain("export const clamp");
    // Its machine serves it as the text it is.
    expect(recorded(ctx, "getAttachmentUrl")).toContainEqual([
      `att-${name}`,
      { fileName: name, mimeType: "text/plain" },
    ]);
    await pressKey(ctx, "Escape");
  },
);

step("a sent {string} still shows as a video", async (ctx: World, name: string) => {
  expect(itemWith(ctx, name).boxed).toBe(false);
  showsVideo(ctx, name);
});

// --- Hundreds of images -----------------------------------------------------------------

interface ManyWorld extends SentWorld {
  addresses?: { readonly asked: string[]; open: number; most: number };
  many?: number;
}

step(
  "the thread {string} on a remote machine has {int} images",
  (ctx: ManyWorld, _title: string, count: number) => {
    ctx.many = count;
    ctx.addresses = { asked: [], open: 0, most: 0 };
  },
);

/** `the user opens "Screenshots"` (files.steps.ts), in a scenario that gave the thread its images. */
export const manyImagesOpener = (ctx: ManyWorld, title: string): (() => Promise<void>) | null =>
  ctx.addresses ? () => openWithImages(ctx, title) : null;

async function openWithImages(ctx: ManyWorld, title: string): Promise<void> {
  const addresses = ctx.addresses!;
  ctx.hostOptions = { ...ctx.hostOptions, inlineImages: "direct", imageProtocol: "kitty" };
  const messages = Array.from({ length: ctx.many! }, (_, at) =>
    message(`m-${at}`, "user", "", at, {
      attachments: [
        { type: "image", id: `att-${at}`, name: `${at}.png`, mimeType: "image/png", sizeBytes: 9 },
      ],
    } as never),
  );
  await openThread(ctx, { ...thread(), title, messages } as never, {
    getAttachmentUrl: async (id) => {
      addresses.asked.push(id);
      addresses.open += 1;
      addresses.most = Math.max(addresses.most, addresses.open);
      // The machine is far away: every other ask that is going to come has come by then.
      await new Promise((resolve) => setImmediate(resolve));
      addresses.open -= 1;
      return `https://far.example/${id}`;
    },
    getAttachmentImage: async () => decodeImage(PNG),
  });
}

step(
  "at most {int} image addresses are asked of that machine at once",
  async (ctx: ManyWorld, most: number) => {
    await settle(ctx);
    const { asked, most: together } = ctx.addresses!;
    expect(together).toBe(most);
    // The client keeps the end of a long thread drawn, which is still far more than that.
    expect(asked.length).toBeGreaterThan(10 * most);
    expect(new Set(asked).size).toBe(asked.length);
  },
);

step("the images on screen are shown as their addresses arrive", (ctx: ManyWorld) => {
  // The thread opens at its end: what is there was asked for before all that is above it.
  const last = ctx.many! - 1;
  expect(ctx.addresses!.asked.slice(0, 6)).toEqual(
    Array.from({ length: 6 }, (_, at) => `att-${last - at}`),
  );
  const [tile] = itemWith(ctx, `${last}.png`).lines.flatMap((line) => line.tiles ?? []);
  expect(tile).toMatchObject({ name: `${last}.png` });
  expect(tile!.source).not.toBeNull();
});
