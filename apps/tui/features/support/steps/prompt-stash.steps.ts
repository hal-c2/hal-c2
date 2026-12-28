// composer/editors-and-keys.feature: prompts set aside and brought back, with another window of
// this device (a second store on the same folder) at work beside this one.
//
// The TUI saves a stashed prompt as a whole, images included, under a name nothing lists, and
// then gives it its own: no window ever has a half-saved entry to write back. So "saw a prompt
// before its image finished saving" is a look at the folder in the middle of the save, and "the
// pending entry" is what a failed save leaves behind: both have to be nothing.
import { expect } from "bun:test";
import * as NodeFS from "node:fs";

import {
  filePromptStash,
  type PromptStashStore,
  type StashedPrompt,
} from "../../../src/host/promptStash.ts";
import { step } from "../../steps.ts";
import { chooseCommand, statusText } from "../threadUi.ts";
import { pasteBytes, pressKey, settle, type World } from "../world.ts";
import { expectDraft } from "./composer-drafts.steps.ts";
import {
  callsTo,
  composer,
  type ComposerWorld,
  finishImage,
  holdImages,
  PNG,
  typeIntoPrompt,
} from "./composer.steps.ts";
import { chooseInPicker, restartClient } from "./controls.steps.ts";

interface StashWorld extends ComposerWorld {
  otherWindow?: PromptStashStore;
  /** What the other window listed each time this one wrote a file of the stash. */
  seenMidSave?: Array<ReadonlyArray<StashedPrompt>>;
}

const TEXT = "Match this mockup";
const IMAGE = "clipboard-image-1.png";
const OTHERS = "Another window's prompt";

const images = (ctx: World) => composer(ctx).attachments.map(({ name }) => name);
const texts = (store: PromptStashStore) => store.list().map(({ content }) => content.text);

/** A prompt with no images, as the other window sets it aside. */
const addOther = (ctx: StashWorld, text: string) =>
  ctx.otherWindow!.add(
    { stashedAt: Date.now(), environmentId: null, content: { text }, images: [] },
    [],
  );

const pressStash = async (ctx: World) => {
  await pressKey(ctx, "Ctrl+S");
  await settle(ctx);
};

const draftWithImage = async (ctx: StashWorld) => {
  ctx.otherWindow = filePromptStash(ctx.stashDir!);
  await pasteBytes(ctx, PNG, "image/png");
  await settle(ctx);
  await typeIntoPrompt(ctx, TEXT);
  expect(images(ctx)).toEqual([IMAGE]);
};

/** The stashed image is the one that was pasted, byte for byte. */
const expectStashedWhole = (ctx: StashWorld) => {
  const entry = ctx.otherWindow!.list().find(({ content }) => content.text === TEXT);
  expect(entry?.images).toEqual([{ name: IMAGE, mimeType: "image/png" }]);
  expect(Uint8Array.from(ctx.otherWindow!.image(entry!.id, 0))).toEqual(PNG);
};

const restore = async (ctx: StashWorld) => {
  // An empty prompt has nothing to set aside: the key lists the stash.
  await pressStash(ctx);
  await chooseInPicker(ctx, TEXT);
  expectDraft(ctx, TEXT);
  expect(images(ctx)).toEqual([IMAGE]);
  expect(texts(ctx.otherWindow!)).not.toContain(TEXT);
  // Its bytes came back, not only its chip.
  await pressKey(ctx, "Enter");
  await settle(ctx);
  const [sent] = callsTo(ctx, "sendReply");
  expect(sent!.args[1]).toBe(TEXT);
  expect(JSON.stringify(sent!.args)).toContain(Buffer.from(PNG).toString("base64"));
};

step(
  "another window saw a stashed prompt before its image finished saving",
  async (ctx: StashWorld) => {
    await draftWithImage(ctx);
    addOther(ctx, OTHERS);
    const seen: NonNullable<StashWorld["seenMidSave"]> = (ctx.seenMidSave = []);
    ctx.writeStash = (path, data) => {
      seen.push(ctx.otherWindow!.list());
      NodeFS.writeFileSync(path, data);
      seen.push(ctx.otherWindow!.list());
    };
    await pressStash(ctx);
    delete ctx.writeStash;
    expect(statusText(ctx)).toBe("Stashed the prompt.");
    expectDraft(ctx, "");
    expect(images(ctx)).toEqual([]);
    // Before and after the image, then before and after the rest.
    expect(seen.map((list) => list.map(({ content }) => content.text))).toEqual(
      Array.from({ length: 4 }, () => [OTHERS]),
    );
    expectStashedWhole(ctx);
  },
);

step("that window saves a stash change after the image is ready", (ctx: StashWorld) => {
  // From what it saw: its own prompt goes, another comes.
  ctx.otherWindow!.remove(ctx.seenMidSave![0]![0]!.id);
  addOther(ctx, "A later prompt");
  expect(texts(ctx.otherWindow!).toSorted()).toEqual(["A later prompt", TEXT]);
});

step(
  "restoring the prompt after a restart still brings back its image",
  async (ctx: StashWorld) => {
    // The restart ends the scenario's first client, whose folder would go with it.
    const kept = `${ctx.stashDir!}-kept`;
    NodeFS.renameSync(ctx.stashDir!, kept);
    await restartClient(ctx);
    NodeFS.renameSync(kept, ctx.stashDir!);
    expectDraft(ctx, "");
    await restore(ctx);
    expect(texts(ctx.otherWindow!)).toEqual(["A later prompt"]);
  },
);

step("the final save of a stashed image failed", async (ctx: StashWorld) => {
  await draftWithImage(ctx);
  ctx.writeStash = (path, data) => {
    // The disk fills up halfway through the image.
    NodeFS.writeFileSync(path, (data as Uint8Array).slice(0, 8));
    throw new Error("no space left on device");
  };
  await pressStash(ctx);
  delete ctx.writeStash;
  expect(statusText(ctx)).toBe("Could not stash this prompt: no space left on device");
});

step("another window writes the pending stash entry", (ctx: StashWorld) => {
  // The failed save left it nothing to write back, listed or not.
  expect(NodeFS.readdirSync(ctx.stashDir!)).toEqual([]);
  addOther(ctx, OTHERS);
});

step("the original window can still restore the image", async (ctx: StashWorld) => {
  // It never left the prompt, and once there is room it goes to the stash and back.
  expectDraft(ctx, TEXT);
  expect(images(ctx)).toEqual([IMAGE]);
  await pressStash(ctx);
  expect(statusText(ctx)).toBe("Stashed the prompt.");
  expectDraft(ctx, "");
  expectStashedWhole(ctx);
  await restore(ctx);
  expect(texts(ctx.otherWindow!)).toEqual([OTHERS]);
});

step("a draft has text and a pasted image still being compressed", async (ctx: StashWorld) => {
  ctx.otherWindow = filePromptStash(ctx.stashDir!);
  holdImages(ctx);
  await pasteBytes(ctx, PNG, "image/png");
  await typeIntoPrompt(ctx, TEXT);
  expect(images(ctx)).toEqual([]);
});

step("the user tries to stash it", pressStash);

step(
  "the draft stays intact and the user is asked to stash again after compression",
  async (ctx: StashWorld) => {
    expect(statusText(ctx)).toBe("Still adding an image. Stash again once it is attached.");
    expectDraft(ctx, TEXT);
    expect(ctx.otherWindow!.list()).toEqual([]);
    // The palette's command asks for the same.
    await chooseCommand(ctx, "Stash this prompt");
    expect(ctx.otherWindow!.list()).toEqual([]);
    await finishImage(ctx);
    expect(images(ctx)).toEqual([IMAGE]);
    expectDraft(ctx, TEXT);
    await pressStash(ctx);
    expectDraft(ctx, "");
    expectStashedWhole(ctx);
    await restore(ctx);
  },
);

step("the user stashes the prompt of {string}", async (ctx: StashWorld, _page: string) => {
  const { text, target } = composer(ctx);
  expect(target).toStartWith("page:");
  await pressStash(ctx);
  expectDraft(ctx, "");
  expect(texts(filePromptStash(ctx.stashDir!))).toEqual([text]);
});

step("the user brings {string} back from the stash", async (ctx: StashWorld, words: string) => {
  await pressStash(ctx);
  await chooseInPicker(ctx, words);
  expect(filePromptStash(ctx.stashDir!).list()).toEqual([]);
});
