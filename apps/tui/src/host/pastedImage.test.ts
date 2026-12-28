// An image is read while the user goes on typing: neither what they typed nor
// what they pasted may be lost or moved by how long that takes, or by a failure.
import { afterEach, describe, expect, it } from "bun:test";

import {
  callsTo,
  composer,
  finishImage,
  holdImages,
  openOnThread,
  PNG,
  typeIntoPrompt,
  type ComposerWorld,
} from "../../features/support/steps/composer.steps.ts";
import { statusText } from "../../features/support/threadUi.ts";
import { findObject, pasteText, pressKey, settle, typeText } from "../../features/support/world.ts";

const worlds: ComposerWorld[] = [];

afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

async function openPrompt(text: string, left: number): Promise<ComposerWorld> {
  const ctx = { tags: [], cleanups: [] } as unknown as ComposerWorld;
  worlds.push(ctx);
  await openOnThread(ctx);
  ctx.fake!.workspaceFiles.set("shot.png", PNG);
  await typeIntoPrompt(ctx, text);
  for (let step = 0; step < left; step += 1) await pressKey(ctx, "Left");
  return ctx;
}

const promptText = (ctx: ComposerWorld) => findObject(ctx, "composerInput").get("text");
const images = (ctx: ComposerWorld) => composer(ctx).attachments.map((image) => image.name);

describe("an image path pasted in the middle of the prompt", () => {
  it("leaves the words around it at the cursor, where typing goes on", async () => {
    const ctx = await openPrompt("please  now", 4);
    holdImages(ctx);
    await pasteText(ctx, "check ./shot.png the red box");
    await typeText(ctx, "!");
    await finishImage(ctx);
    expect(images(ctx)).toEqual(["shot.png"]);
    expect(promptText(ctx)).toBe("please check the red box! now");
  });

  it("goes back where it was pasted when the image can't be read", async () => {
    const ctx = await openPrompt("please  now", 4);
    ctx.fake!.workspaceFiles.set("shot.png", new TextEncoder().encode("not an image"));
    holdImages(ctx);
    await pasteText(ctx, "check ./shot.png the red box");
    await typeText(ctx, "!");
    await finishImage(ctx);
    expect(images(ctx)).toEqual([]);
    expect(promptText(ctx)).toBe("please check ./shot.png the red box! now");
  });

  it("stays as text, and says why, in a format no provider reads", async () => {
    const ctx = await openPrompt("see ", 0);
    await pasteText(ctx, "scan.tiff");
    expect(images(ctx)).toEqual([]);
    expect(promptText(ctx)).toBe("see scan.tiff");
    expect(statusText(ctx)).toContain("'scan.tiff' is not a supported image type.");
  });
});

it("a message sent while its image is read waits for it", async () => {
  const ctx = await openPrompt("look", 0);
  holdImages(ctx);
  await pasteText(ctx, "shot.png");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "sendReply")).toEqual([]);
  expect(promptText(ctx)).toBe("look");
  await finishImage(ctx);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "sendReply")).toHaveLength(1);
  expect(promptText(ctx)).toBe("");
});
