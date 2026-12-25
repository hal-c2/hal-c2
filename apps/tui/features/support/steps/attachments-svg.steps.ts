// composer/attachments.feature: scripts inside an attached SVG. The terminal is sent
// pixels: the TUI rasterizes a picture (librsvg through sharp, which has no script
// engine) before anything draws it, and hands the file itself to no other program.
// The draft and the message are where it draws one; its file viewer shows source.
import { expect } from "bun:test";
import * as NodeModule from "node:module";

import { decodeImage } from "@hal-c2/opentui-image";

import { createAttachmentImageCache } from "../../../src/attachmentImages.ts";
import { step } from "../../steps.ts";
import { thread } from "../fakeClient.ts";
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

interface SvgWorld extends ComposerWorld {
  drawn?: Uint8Array[];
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
    const cache = createAttachmentImageCache({
      fetcher: async () =>
        new Response(SVG, {
          headers: { "content-type": "image/svg+xml", "content-length": String(SVG.length) },
        }),
      decoder: (encoded) => decodeImage(encoded, { maxWidth: 720, maxHeight: 480 }),
    });
    // The terminal is read once, at launch: start the client again in one that draws.
    for (const cleanup of ctx.cleanups.splice(0).toReversed()) await cleanup();
    Object.assign(ctx, { app: undefined, host: undefined, fake: undefined });
    ctx.hostOptions = { ...ctx.hostOptions, inlineImages: "direct" };
    (ctx.localImages ??= new Map()).set(PATH, SVG);
    await openOnThread(ctx, thread(), {
      getAttachmentUrl: async () => "https://mc.example/attachments/diagram",
      getAttachmentImage: (attachmentId, url) => cache.load(attachmentId, url),
    });

    // The draft's chip.
    await pasteText(ctx, PATH);
    await settle(ctx);
    ctx.drawn = [composer(ctx).attachments[0]!.image!.source];

    // Sent, the MC's message carries it: drawn in the timeline, and full size from there.
    await pressKey(ctx, "Enter");
    await settle(ctx);
    const attachment = {
      type: "image",
      id: "diagram",
      name: "diagram.svg",
      mimeType: "image/svg+xml",
      sizeBytes: SVG.length,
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
