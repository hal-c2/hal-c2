// composer/attachments.feature: scripts inside an attached SVG. The terminal is sent
// pixels: the TUI rasterizes a picture (librsvg through sharp, which has no script
// engine) before anything draws it, and hands the file itself to no other program.
// The draft and the message are where it draws one; its file viewer shows source.
// How an SVG is attached, and one that cannot be drawn, are here too.
import { expect } from "bun:test";
import * as NodeModule from "node:module";

import { decodeImage } from "@hal-c2/opentui-image";

import { createAttachmentImageCache } from "../../../src/attachmentImages.ts";
import { step } from "../../steps.ts";
import { fakeClient, thread } from "../fakeClient.ts";
import { itemsOf } from "../turnWorld.ts";
import { hostState, plain, recorded, type ThreadWorld } from "../threadWorld.ts";
import { findObject, pasteText, pressKey, settle, snapshot } from "../world.ts";
import { composer, openOnThread, type ComposerWorld } from "./composer.steps.ts";

const sharp = NodeModule.createRequire(import.meta.resolve("@hal-c2/opentui-image"))("sharp");

// Green as drawn; either script, run, would repaint it red.
const RED = "document.querySelector('rect').setAttribute('fill','#f00')";
const SVG = new TextEncoder().encode(
  `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64" onload="${RED}">` +
    `<rect width="64" height="64" fill="#0f0"/><script>${RED}</script></svg>`,
);
const PATH = "/pictures/diagram.svg";
const URL_AT_MC = "https://mc.example/attachments/diagram";

interface SvgWorld extends ComposerWorld {
  drawn?: Uint8Array[];
}

/** The client again, in a terminal that draws pictures, with `svg` on disk and at the MC. */
async function reopenDrawing(
  ctx: SvgWorld,
  svg: Uint8Array,
  options: Parameters<typeof fakeClient>[0] = {},
): Promise<void> {
  const cache = createAttachmentImageCache({
    fetcher: async () =>
      new Response(svg as Uint8Array<ArrayBuffer>, {
        headers: { "content-type": "image/svg+xml", "content-length": String(svg.length) },
      }),
    decoder: (encoded) => decodeImage(encoded, { maxWidth: 720, maxHeight: 480 }),
  });
  // The terminal is read once, at launch: start the client again in one that draws.
  for (const cleanup of ctx.cleanups.splice(0).toReversed()) await cleanup();
  Object.assign(ctx, { app: undefined, host: undefined, fake: undefined });
  ctx.hostOptions = { ...ctx.hostOptions, inlineImages: "direct" };
  (ctx.localImages ??= new Map()).set(PATH, svg);
  await openOnThread(ctx, thread(), {
    getAttachmentUrl: async () => URL_AT_MC,
    getAttachmentImage: (attachmentId, url) => cache.load(attachmentId, url),
    ...options,
  });
}

/** The MC's message with the sent SVG on it. */
function showSent(ctx: SvgWorld, name: string, svg: Uint8Array) {
  const attachment = {
    type: "image",
    id: "diagram",
    name,
    mimeType: "image/svg+xml",
    sizeBytes: svg.length,
  };
  ctx.fake!.emitThread({
    ...thread(),
    messages: [
      {
        id: "m1",
        role: "user",
        text: "look",
        attachments: [attachment],
        turnId: null,
        streaming: false,
        createdAt: "2026-01-01T00:00:01.000Z",
        updatedAt: "2026-01-01T00:00:01.000Z",
      },
    ],
  } as never);
  return attachment;
}

/** The picture a QML object draws, which must be a raster of the file as written. */
async function expectStill(source: unknown): Promise<void> {
  const bytes = source as Uint8Array;
  expect([...bytes.subarray(0, 4)]).toEqual([0x89, 0x50, 0x4e, 0x47]);
  const { data } = await sharp(bytes).raw().toBuffer({ resolveWithObject: true });
  expect([...data.subarray(0, 3)]).toEqual([0, 255, 0]);
}

step("{string} holds a script", (ctx: SvgWorld, name: string) => {
  expect(PATH.endsWith(`/${name}`)).toBe(true);
});

step(
  "the user sees its picture in the draft, the message or the file viewer",
  async (ctx: SvgWorld) => {
    await reopenDrawing(ctx, SVG);

    // The draft's chip.
    await pasteText(ctx, PATH);
    await settle(ctx);
    ctx.drawn = [composer(ctx).attachments[0]!.image!.source];

    // Sent, the MC's message carries it: drawn in the timeline, and full size from there.
    await pressKey(ctx, "Enter");
    await settle(ctx);
    const attachment = showSent(ctx, "diagram.svg", SVG);
    await settle(ctx);
    await snapshot(ctx);
    ctx.drawn.push(findObject(ctx, "attachmentImage-diagram").get("source") as Uint8Array);
    ctx.host!.dispatch("image.open", { id: attachment.id });
    await settle(ctx);
    await snapshot(ctx);
    ctx.drawn.push(findObject(ctx, "imageViewerImage").get("source") as Uint8Array);
  },
);

step("the script does not run", async (ctx: SvgWorld) => {
  await snapshot(ctx);
  for (const source of ctx.drawn!) await expectStill(source);
  expect(ctx.drawn).toHaveLength(3);
  expect(ctx.editorRuns).toEqual([]);
});

// --- Attached by its path -------------------------------------------------------------

step(
  /^the user (chooses|pastes|drops) "diagram\.svg" to attach$/,
  async (ctx: SvgWorld, way: string) => {
    await reopenDrawing(ctx, SVG, {
      listEntries: async () => [{ path: "diagram.svg", kind: "file" }] as never,
    });
    if (way === "chooses") {
      // Out of the file browser, from the workspace.
      ctx.fake!.workspaceFiles.set("diagram.svg", SVG);
      ctx.host!.dispatch("files.attach");
      await settle(ctx);
      await pressKey(ctx, "Enter");
      await settle(ctx);
      expect(hostState(ctx as ThreadWorld, "files").open).toBe(false);
    } else {
      // A file dropped on a terminal arrives as a paste of its quoted path.
      await pasteText(ctx, way === "drops" ? `'${PATH}' ` : PATH);
      await settle(ctx);
    }
  },
);

step(
  "{string} is attached as a file showing a picture of the drawing",
  async (ctx: SvgWorld, name: string) => {
    const [chip, ...more] = composer(ctx).attachments;
    expect(more).toEqual([]);
    expect(chip!.name).toBe(name);
    await expectStill(chip!.image!.source);
    expect(composer(ctx).text).toBe("");
    expect(await snapshot(ctx)).toContain("× diagram.svg");
  },
);

/** What was sent with the message: the MC saves it, and hands the agent an SVG's path. */
const sentAttachments = (ctx: SvgWorld) =>
  recorded(ctx, "sendReply").map((args) => args[2] as { dataUrl: string }[]);

// The MC's half (the path it gives the agent) is its own run of this scenario.
step("the agent receives its saved path", async (ctx: SvgWorld) => {
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(sentAttachments(ctx)).toEqual([
    [
      {
        type: "image",
        name: "diagram.svg",
        mimeType: "image/svg+xml",
        sizeBytes: SVG.length,
        dataUrl: `data:image/svg+xml;base64,${Buffer.from(SVG).toString("base64")}`,
      },
    ],
  ] as never);
});

// --- One that cannot be drawn ---------------------------------------------------------

const BROKEN = new TextEncoder().encode("<svg xmlns='http://www.w3.org/2000/svg'><rect");

step(
  "the picture of the attached {string} cannot be drawn",
  async (ctx: SvgWorld, name: string) => {
    await reopenDrawing(ctx, BROKEN);
    ctx.localImages!.set(`/pictures/${name}`, BROKEN);
    await pasteText(ctx, `/pictures/${name}`);
    await settle(ctx);
  },
);

step("{string} shows as a file that still opens", async (ctx: SvgWorld, name: string) => {
  // In the draft: its name, and no picture.
  expect([...composer(ctx).attachments]).toMatchObject([{ name, image: null }]);
  expect(await snapshot(ctx)).toContain(`× ${name}`);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(sentAttachments(ctx)).toMatchObject([[{ name, sizeBytes: BROKEN.length }]]);
  // In the message: its name opens the file at the MC.
  showSent(ctx, name, BROKEN);
  await settle(ctx);
  const rows = itemsOf(ctx as ThreadWorld, "message").flatMap((item) => item.lines);
  expect(rows.find((row) => plain(row.text).includes(name))).toMatchObject({
    action: "link.open",
    payload: { url: URL_AT_MC },
  });
  expect(rows.some((row) => (row as { image?: unknown }).image)).toBe(false);
  expect(await snapshot(ctx)).toContain(`▣ ${name}`);
});
