// Backlog slice: the images an agent opened, below its folded work and stepped through in the
// viewer (features/timeline/tool-calls.feature).
import { expect } from "bun:test";
import { decodeImage } from "@hal-c2/opentui-image";

import { step } from "../../steps.ts";
import { clickText, hostState, openThread, settle } from "../threadWorld.ts";
import {
  addItem,
  itemsOf,
  linesOf,
  settleRun,
  startRun,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { findObject, geometry, pressKey, snapshot } from "../world.ts";
import { PNG } from "./appearance.steps.ts";

interface ImagesWorld extends TurnWorld {
  /** The images the agent opened, by path, in order. */
  opened?: ReadonlyArray<string>;
  /** Images that never load. */
  broken?: ReadonlySet<string>;
}

const idOf = (path: string) => `att-${path}`;

async function openedByAgent(
  ctx: ImagesWorld,
  paths: ReadonlyArray<string>,
  broken: ReadonlyArray<string> = [],
) {
  const lost = new Set(broken.map(idOf));
  ctx.rows = 60;
  ctx.hostOptions = { ...ctx.hostOptions, inlineImages: "direct", imageProtocol: "kitty" };
  await openThread(ctx, undefined, {
    getAttachmentUrl: async (id) => `http://mc.test/${id}`,
    getAttachmentImage: async (id) => (lost.has(id) ? null : decodeImage(PNG)),
  });
  await turns(ctx);
  await startRun(ctx);
  ctx.opened = paths;
  for (const path of paths) await addView(ctx, path);
}

const addView = (ctx: ImagesWorld, path: string) =>
  addItem(ctx, "dynamic_tool", {
    id: `view-${path}`,
    toolName: "Read",
    input: { file_path: path },
    viewedImagePath: path,
    attachments: [
      { type: "image", id: idOf(path), name: "tool-image-1", mimeType: "image/png", sizeBytes: 0 },
    ],
  });

const boxOf = (ctx: ImagesWorld, objectName: string) => {
  const { x, y } = (
    findObject(ctx, objectName) as unknown as { renderable: { x: number; y: number } }
  ).renderable;
  return { ...geometry(findObject(ctx, objectName)), x, y };
};

/** The image the viewer has drawn, by its title, and its place as the screen says it. */
async function shownInViewer(ctx: ImagesWorld) {
  await settle();
  const screen = await snapshot(ctx);
  const viewer = hostState(ctx, "imageViewer");
  expect(geometry(findObject(ctx, "imageViewer")).visible).toBe(true);
  expect(screen).toContain(viewer.title);
  if (viewer.position) expect(screen).toContain(` ← ${viewer.position} → `);
  return { title: viewer.title, position: viewer.position };
}

async function clickObject(ctx: ImagesWorld, objectName: string) {
  await snapshot(ctx);
  const { x, y } = boxOf(ctx, objectName);
  await ctx.app!.click(x + 1, y);
  await settle();
}

step(
  "the agent opened {string} and {string} during the turn",
  async (ctx: ImagesWorld, first: string, second: string) => {
    await openedByAgent(ctx, [first, second]);
  },
);

step("the turn's work is folded", async (ctx: ImagesWorld) => {
  await addItem(ctx, "assistant_message", {
    id: "said",
    text: "I examined the mockups.",
    streaming: false,
  });
  await settleRun(ctx, "completed", 60);
  await ctx.host!.settled();
  expect(itemsOf(ctx, "work")).toEqual([]);
  expect(linesOf(itemsOf(ctx, "fold").at(-1)!)[0]).toStartWith("▸ Worked for");
});

step(
  "thumbnails of both images show below the work, in the order they were opened",
  async (ctx: ImagesWorld) => {
    await settle();
    const screen = (await snapshot(ctx)).split("\n");
    const fold = screen.findIndex((row) => row.includes("▸ Worked for"));
    const reply = screen.findIndex((row) => row.includes("I examined the mockups."));
    const [first, second] = ctx.opened!.map((path) => {
      const image = boxOf(ctx, `attachmentImage-${idOf(path)}`);
      expect(image.visible).toBe(true);
      expect(image.width).toBeGreaterThan(4);
      expect(image.y).toBeGreaterThan(fold);
      expect(image.y + image.height).toBeLessThanOrEqual(reply);
      return image;
    });
    expect(first!.y).toBe(second!.y);
    expect(first!.x + first!.width).toBeLessThanOrEqual(second!.x);
    // Opened, the work shows its calls, and the images are theirs again.
    const key = itemsOf(ctx, "fold").at(-1)!.key;
    ctx.host!.dispatch("timeline.fold.toggle", { id: key });
    expect(linesOf(itemsOf(ctx, "fold").at(-1)!)).toHaveLength(1);
    ctx.host!.dispatch("timeline.fold.toggle", { id: key });
  },
);

step("the user opens a thumbnail", async (ctx: ImagesWorld) => {
  await clickObject(ctx, `attachmentImage-${idOf(ctx.opened![1]!)}`);
});

step("the image is shown full size", async (ctx: ImagesWorld) => {
  expect(await shownInViewer(ctx)).toEqual({ title: ctx.opened![1]!, position: "2 of 2" });
  const { columns, rows } = hostState(ctx, "imageViewer");
  const layout = hostState(ctx, "layout");
  expect(columns === layout.chatWidth - 4 || rows === layout.panesRows - 4).toBe(true);
  expect(geometry(findObject(ctx, "imageViewerImage"))).toMatchObject({
    visible: true,
    width: columns,
    height: rows,
  });
});

const FOUR = ["shots/one.png", "shots/two.png", "shots/three.png", "shots/four.png"];

step("the agent viewed four images in one step", async (ctx: ImagesWorld) => {
  // The third cannot be loaded: it keeps its place, and the ones past it stay in reach.
  await openedByAgent(ctx, FOUR, [FOUR[2]!]);
});

/** Opens the group's calls, and the call that viewed `path`, whose image is then clicked. */
async function openFromCall(ctx: ImagesWorld, path: string) {
  await clickText(ctx, "previous tool calls");
  await settle();
  ctx.host!.dispatch("command.toggle", { id: `view-${path}` });
  await settle();
  await ctx.host!.settled();
  await clickObject(ctx, `attachmentImage-${idOf(path)}`);
}

step("the user opens the second", async (ctx: ImagesWorld) => {
  await openFromCall(ctx, ctx.opened![1]!);
});

step(
  "the viewer shows it as {int} of {int}",
  async (ctx: ImagesWorld, place: number, all: number) => {
    expect(await shownInViewer(ctx)).toEqual({
      title: ctx.opened![place - 1]!,
      position: `${place} of ${all}`,
    });
  },
);

step(
  "the user can step to the next and previous images with the arrow keys or the buttons",
  async (ctx: ImagesWorld) => {
    const at = (place: number) => ({ title: FOUR[place - 1]!, position: `${place} of 4` });
    const ways = [
      { next: () => pressKey(ctx, "Right"), previous: () => pressKey(ctx, "Left") },
      {
        next: () => clickObject(ctx, "imageViewerNext"),
        previous: () => clickObject(ctx, "imageViewerPrevious"),
      },
    ];
    for (const { next, previous } of ways) {
      await next();
      expect(await shownInViewer(ctx)).toEqual(at(3));
      await ctx.host!.settled();
      expect(await snapshot(ctx)).toContain("This image could not be loaded");
      await next();
      expect(await shownInViewer(ctx)).toEqual(at(4));
      await ctx.host!.settled();
      expect(await snapshot(ctx)).not.toMatch(/could not be loaded|Loading image/);
      expect(geometry(findObject(ctx, "imageViewerImage")).visible).toBe(true);
      // Past the last is the first, and back.
      await next();
      expect(await shownInViewer(ctx)).toEqual(at(1));
      await previous();
      await previous();
      await previous();
      expect(await shownInViewer(ctx)).toEqual(at(2));
    }
    await pressKey(ctx, "Escape");
    await settle();
    expect(hostState(ctx, "imageViewer")).toBeNull();
  },
);

step("a group of tool calls viewed three images", async (ctx: ImagesWorld) => {
  await openedByAgent(ctx, FOUR.slice(0, 3));
});

step("the user opens the second from its expanded call", async (ctx: ImagesWorld) => {
  await openFromCall(ctx, ctx.opened![1]!);
  expect(await shownInViewer(ctx)).toEqual({ title: FOUR[1]!, position: "2 of 3" });
});

step("the user can go back to the first or forward to the third", async (ctx: ImagesWorld) => {
  await pressKey(ctx, "Left");
  expect(await shownInViewer(ctx)).toEqual({ title: FOUR[0]!, position: "1 of 3" });
  await pressKey(ctx, "Right");
  await pressKey(ctx, "Right");
  expect(await shownInViewer(ctx)).toEqual({ title: FOUR[2]!, position: "3 of 3" });
});
