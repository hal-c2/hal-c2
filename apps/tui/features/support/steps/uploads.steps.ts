// Files on messages and answers: read on this machine, uploaded to the MC that
// runs the thread, and named by the message that waited for them.
import { expect } from "bun:test";

import type { TuiComposerState } from "../../../src/host/composerState.ts";
import { step } from "../../steps.ts";
import { chooseCommand } from "../threadUi.ts";
import {
  clickText,
  hostState,
  recorded,
  timelineText,
  updateThread,
  type ThreadWorld,
} from "../threadWorld.ts";
import { pressKey, settle, snapshot, typeText, type World } from "../world.ts";
import { noteOnAuth } from "./approvals.steps.ts";
import { HOME, type ComposerWorld } from "./composer.steps.ts";

export interface UploadWorld extends ComposerWorld {
  /** Uploads a step holds open, oldest first. */
  heldUploads?: Array<PromiseWithResolvers<string>>;
}

const draft = (ctx: World) => hostState(ctx, "composer") as TuiComposerState;
const fileNamed = (name: string) => ({
  type: "file",
  name,
  mimeType: name.endsWith(".pdf") ? "application/pdf" : "application/x-sql",
  sizeBytes: `contents of ${name}`.length,
});

/** Uploads wait for `finishUpload` or `failUpload` from here on. */
export function holdUploads(ctx: UploadWorld): void {
  const held = (ctx.heldUploads = [] as Array<PromiseWithResolvers<string>>);
  ctx.fake!.override("uploadFile", () => {
    const upload = Promise.withResolvers<string>();
    held.push(upload);
    // `settle` does not wait for what a step holds.
    ctx.held = (ctx.held ?? 0) + 1;
    return upload.promise;
  });
}

export async function endUpload(
  ctx: UploadWorld,
  end: (upload: PromiseWithResolvers<string>) => void,
) {
  end(ctx.heldUploads!.shift()!);
  ctx.held = ctx.held! - 1;
  await settle(ctx);
}

/** As the user does it: "Attach a file…", then the file's path on this machine. */
export async function attachByPath(ctx: ComposerWorld, name: string): Promise<void> {
  ctx.localFiles!.set(`${HOME}/${name}`, Buffer.from(`contents of ${name}`));
  // An open question keeps ^K for its answer; the palette is behind ^X there.
  if (hostState(ctx, "mode") === "userInput") {
    await pressKey(ctx, "Ctrl+X");
    await typeText(ctx, "k");
  }
  await chooseCommand(ctx, "Attach a file…");
  await typeText(ctx, `~/${name}`);
  await pressKey(ctx, "Enter");
  await settle(ctx);
}

async function attachUploading(ctx: UploadWorld, name: string) {
  holdUploads(ctx);
  await attachByPath(ctx, name);
  expect(draft(ctx).attachments.map((file) => file.name)).toEqual([name]);
  expect(await snapshot(ctx)).toContain(`⇡ ${name}`);
  expect(ctx.heldUploads).toHaveLength(1);
}

async function sendWaiting(ctx: UploadWorld, text: string) {
  await typeText(ctx, text);
  await pressKey(ctx, "Enter");
  await settle(ctx);
}

const isWaiting = (ctx: World, text: string, name: string) => {
  const lines = timelineText(ctx).join("\n");
  expect(lines).toContain(text);
  expect(lines).toContain(name);
  expect(draft(ctx).text).toBe("");
  expect(draft(ctx).attachments).toEqual([]);
  expect(recorded(ctx, "sendReply")).toEqual([]);
};

step("{string} is still uploading in the draft", attachUploading);

step(
  "{string} shows in the thread at once and the composer clears",
  async (ctx: World, text: string) => {
    isWaiting(ctx, text, "design.pdf");
    expect(await snapshot(ctx)).toContain(text);
  },
);

step("the turn starts once {string} has uploaded", async (ctx: UploadWorld, name: string) => {
  await endUpload(ctx, (upload) => upload.resolve("pending-design"));
  const sent = recorded(ctx, "sendReply");
  expect(sent).toHaveLength(1);
  const [thread, text, attachments] = sent[0]!;
  expect(thread).toMatchObject({ id: "t1" });
  expect(text).toBe("review this");
  expect(attachments).toEqual([{ ...fileNamed(name), id: "pending-design" }]);
  // The message took the upload: nothing is left to discard.
  expect(recorded(ctx, "discardUpload")).toEqual([]);
});

step(
  "the user sent {string} while {string} was uploading",
  async (ctx: UploadWorld, text: string, name: string) => {
    await attachUploading(ctx, name);
    await sendWaiting(ctx, text);
    isWaiting(ctx, text, name);
  },
);

step("the upload of {string} fails", async (ctx: UploadWorld) => {
  await endUpload(ctx, (upload) => upload.reject(new Error("The file is too large.")));
});

step(
  "the composer holds {string} and {string} with a way to retry it",
  async (ctx: UploadWorld, text: string, name: string) => {
    expect(draft(ctx).text).toBe(text);
    expect(draft(ctx).attachments.map((file) => file.name)).toEqual([name]);
    expect(timelineText(ctx).join("\n")).not.toContain(text);
    const screen = await snapshot(ctx);
    expect(screen).toContain(`↻ ${name}`);
    // The reason, which wraps on this screen.
    expect(draft(ctx).notice).toBe(
      `Not sent: ${name} was not uploaded: The file is too large. ↻ uploads it again.`,
    );
    // It is tried again from its chip, and the draft can then be sent.
    await clickText(ctx, `↻ ${name}`);
    await settle(ctx);
    expect(recorded(ctx, "uploadFile")).toHaveLength(2);
    expect(await snapshot(ctx)).toContain(`⇡ ${name}`);
    await endUpload(ctx, (upload) => upload.resolve("pending-again"));
    expect(await snapshot(ctx)).toContain(`× ${name}`);
  },
);

// The upload that arrived after the message came back does not send it either.
step("no turn starts", (ctx: World) => {
  expect(recorded(ctx, "sendReply")).toEqual([]);
  expect(recorded(ctx, "createThread")).toEqual([]);
});

// --- files on an answer -------------------------------------------------------------

const AUTH_COMMENT = "src/auth.ts L10-14";

step(
  "the user attached {string} and a review comment on {string} lines {int} to {int} to that answer",
  async (
    ctx: ThreadWorld & ComposerWorld,
    name: string,
    path: string,
    first: number,
    last: number,
  ) => {
    expect(`${path} L${first}-${last}`).toBe(AUTH_COMMENT);
    await attachByPath(ctx, name);
    await noteOnAuth(ctx);
    // Both are with the question, and neither is in the draft behind it.
    expect(hostState(ctx, "mode")).toBe("userInput");
    const screen = await snapshot(ctx);
    expect(screen).toContain(`× ${name}`);
    expect(screen).toContain(`▪ ${AUTH_COMMENT}`);
    expect(draft(ctx).attachments).toEqual([]);
    expect(draft(ctx).contexts).toEqual([]);
  },
);

step(
  "the thread's draft holds {string}, {string} and the review comment on {string} lines {int} to {int}",
  async (ctx: World, text: string, name: string, path: string, first: number, last: number) => {
    expect(draft(ctx).text).toContain(text);
    expect(draft(ctx).attachments.map((file) => file.name)).toEqual([name]);
    expect(draft(ctx).contexts.map(({ label }) => label)).toEqual([`${path} L${first}-${last}`]);
    // The file moved with its upload: it was sent once, and the MC still has it.
    expect(recorded(ctx, "uploadFile").map(([, file]) => file)).toEqual([
      { name, mimeType: fileNamed(name).mimeType, sizeBytes: fileNamed(name).sizeBytes },
    ]);
    expect(recorded(ctx, "discardUpload")).toEqual([]);
    const screen = await snapshot(ctx);
    for (const chip of [name, `${path} L${first}-${last}`]) expect(screen).toContain(chip);
  },
);

step("the question's answer no longer holds them", async (ctx: ThreadWorld) => {
  expect(hostState(ctx, "userInput").pending).toBe(false);
  // Shown once more under the same request, its answer starts empty.
  await updateThread(ctx, ({ activities }) => ({
    activities: activities.filter(({ id }) => id !== "act-closed"),
  }));
  const { pending, customAnswer, files, comments } = hostState(ctx, "userInput");
  expect({ pending, customAnswer, files, comments }).toEqual({
    pending: true,
    customAnswer: "",
    files: [],
    comments: [],
  });
});
