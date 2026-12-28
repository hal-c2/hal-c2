// Files on messages, from the prompt to the MC: what a thread switch, a lost
// connection, a second message or a change of mind does to one on its way.
// Every order of these is covered without a host in outbox.test.ts.
import { afterEach, describe, expect, it } from "bun:test";

import {
  callsTo,
  composer,
  HOME,
  openOnThread,
  running,
  updateThread,
} from "../../features/support/steps/composer.steps.ts";
import {
  attachByPath,
  endUpload,
  holdUploads,
  type UploadWorld,
} from "../../features/support/steps/uploads.steps.ts";
import { shell, thread } from "../../features/support/fakeClient.ts";
import {
  activity,
  approvalRequest,
  clickText,
  hostState,
  questionRequest,
  timelineText,
} from "../../features/support/threadWorld.ts";
import { chooseCommand } from "../../features/support/threadUi.ts";
import { findObject, pressKey, settle, typeText } from "../../features/support/world.ts";
import { threadKey } from "./sidebarState.ts";

const worlds: UploadWorld[] = [];

afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

/** Thread t1 beside t2, with uploads that finish when a test says so. */
async function start(detail = thread()): Promise<UploadWorld> {
  const ctx = { tags: [], cleanups: [] } as unknown as UploadWorld;
  worlds.push(ctx);
  const [first] = shell().threads;
  await openOnThread(ctx, detail, {
    shellSnapshot: shell([first!, { ...first!, id: "t2" as never, title: "Thread two" }]),
  });
  holdUploads(ctx);
  return ctx;
}

async function send(ctx: UploadWorld, text: string) {
  await typeText(ctx, text);
  await pressKey(ctx, "Enter");
  await settle(ctx);
}

/** The connection is back; the next upload has begun, which `settle` would wait out. */
async function reconnect(ctx: UploadWorld, uploads: number) {
  ctx.held! += uploads;
  ctx.fake!.emitConnection("connected");
  while (ctx.heldUploads!.length < uploads)
    await new Promise<void>((resolve) => setImmediate(resolve));
  ctx.held! -= uploads;
  await settle(ctx);
}

const done = (id: string) => (upload: PromiseWithResolvers<string>) => upload.resolve(id);
const fails = (error: Error) => (upload: PromiseWithResolvers<string>) => upload.reject(error);
const disconnected = () => new Error("disconnected");

async function open(ctx: UploadWorld, threadId: string) {
  ctx.host!.dispatch("thread.open", { key: threadKey(threadId) });
  await settle(ctx);
  ctx.fake!.emitThread(ctx.fake!.currentThread(threadId) ?? { ...thread(), id: threadId as never });
  await settle(ctx);
}

/** The messages the MC was given: their thread, their words and the ids of their files. */
const sent = (ctx: UploadWorld) =>
  callsTo(ctx, "sendReply").map(({ args: [to, text, files] }) => [
    (to as { id: string }).id,
    text,
    ((files ?? []) as ReadonlyArray<{ id: string }>).map(({ id }) => id),
  ]);
const discarded = (ctx: UploadWorld) => callsTo(ctx, "discardUpload").map(({ args }) => args[1]);
const names = (ctx: UploadWorld) => composer(ctx).attachments.map(({ name }) => name);
const answerFiles = (ctx: UploadWorld) =>
  (hostState(ctx, "userInput").files as ReadonlyArray<{ text: string }>).map(({ text }) => text);
const status = (ctx: UploadWorld) => (hostState(ctx, "status") as { text: string }).text;

describe("a message that waits for its file", () => {
  it("goes to the thread it was written in after another one was opened", async () => {
    const ctx = await start();
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    await open(ctx, "t2");
    expect(timelineText(ctx).join("\n")).not.toContain("review this");
    await endUpload(ctx, done("pending-a"));
    expect(sent(ctx)).toEqual([["t1", "review this", ["pending-a"]]]);
  });

  it("comes back to that thread's draft, not to the one on screen", async () => {
    const ctx = await start();
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    await open(ctx, "t2");
    await endUpload(ctx, fails(new Error("The file is too large.")));
    expect([composer(ctx).text, names(ctx)]).toEqual(["", []]);
    expect(status(ctx)).toContain("Thread one");
    await open(ctx, "t1");
    expect([composer(ctx).text, names(ctx)]).toEqual(["review this", ["design.pdf"]]);
  });

  it("is followed by the next one, never overtaken by it", async () => {
    const ctx = await start();
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    await send(ctx, "and be quick");
    expect(sent(ctx)).toEqual([]);
    await endUpload(ctx, done("pending-a"));
    expect(sent(ctx)).toEqual([
      ["t1", "review this", ["pending-a"]],
      ["t1", "and be quick", []],
    ]);
  });

  it("uploads its file again when the connection was lost, and is sent once", async () => {
    const ctx = await start();
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    ctx.fake!.emitConnection("reconnecting");
    await endUpload(ctx, fails(disconnected()));
    expect(timelineText(ctx).join("\n")).toContain("review this");
    await reconnect(ctx, 1);
    expect(callsTo(ctx, "uploadFile")).toHaveLength(2);
    await endUpload(ctx, done("pending-b"));
    expect(sent(ctx)).toEqual([["t1", "review this", ["pending-b"]]]);
  });

  it("is asked again under the same ids when the MC's answer was lost", async () => {
    const ctx = await start();
    await attachByPath(ctx, "design.pdf");
    await endUpload(ctx, done("pending-a"));
    // It is on its way when the connection drops, so the MC may have it.
    const answer = Promise.withResolvers<undefined>();
    ctx.fake!.override("sendReply", () => answer.promise);
    ctx.held! += 1;
    await send(ctx, "review this");
    ctx.fake!.emitConnection("reconnecting");
    ctx.fake!.override("sendReply", async () => undefined);
    ctx.held! -= 1;
    answer.reject(disconnected());
    await settle(ctx);
    expect(callsTo(ctx, "sendReply")).toHaveLength(1);
    await reconnect(ctx, 0);
    const [first, second, ...more] = callsTo(ctx, "sendReply").map(({ args }) => args[7]);
    expect(first).toBeTruthy();
    expect(second).toEqual(first);
    expect(more).toEqual([]);
    expect(callsTo(ctx, "uploadFile")).toHaveLength(1);
  });

  it("comes back with its uploaded file when the MC refuses it", async () => {
    const ctx = await start();
    ctx.fake!.override("sendReply", () => Promise.reject(new Error("The thread is archived.")));
    await attachByPath(ctx, "design.pdf");
    await endUpload(ctx, done("pending-a"));
    await send(ctx, "review this");
    expect([composer(ctx).text, names(ctx)]).toEqual(["review this", ["design.pdf"]]);
    expect(composer(ctx).notice).toBe("Not sent: The thread is archived.");
    expect(discarded(ctx)).toEqual([]);
  });

  it("is taken back with everything it held", async () => {
    const ctx = await start();
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    await chooseCommand(ctx, "Take back the message being sent");
    await settle(ctx);
    expect([composer(ctx).text, names(ctx)]).toEqual(["review this", ["design.pdf"]]);
    expect(timelineText(ctx).join("\n")).not.toContain("review this");
    await endUpload(ctx, done("pending-a"));
    expect(sent(ctx)).toEqual([]);
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(sent(ctx)).toEqual([["t1", "review this", ["pending-a"]]]);
  });

  it("is taken back by a click on it in the conversation", async () => {
    const ctx = await start();
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    await clickText(ctx, "Take back");
    await settle(ctx);
    expect([composer(ctx).text, names(ctx)]).toEqual(["review this", ["design.pdf"]]);
    await endUpload(ctx, done("pending-a"));
    expect(sent(ctx)).toEqual([]);
  });

  it("does not decline waiting approvals before its file is there", async () => {
    const ctx = await start({
      ...running(thread()),
      activities: [approvalRequest("r1", "rm -rf build", 1)],
    } as never);
    ctx.host!.dispatch("approval.defer");
    await attachByPath(ctx, "design.pdf");
    ctx.host!.dispatch("composer.text.set", { text: "review this" });
    ctx.host!.dispatch("composer.submit");
    await settle(ctx);
    expect(callsTo(ctx, "approve")).toEqual([]);
    expect([composer(ctx).text, names(ctx)]).toEqual(["review this", ["design.pdf"]]);
    expect(composer(ctx).notice).toContain("Wait for attachments to finish uploading");
  });
});

describe("a file nobody holds any more", () => {
  it("is discarded on the MC when it is taken off the draft", async () => {
    const ctx = await start();
    await attachByPath(ctx, "design.pdf");
    await endUpload(ctx, done("pending-a"));
    ctx.host!.dispatch("composer.attachment.remove", { id: composer(ctx).attachments[0]!.id });
    await settle(ctx);
    expect(discarded(ctx)).toEqual(["pending-a"]);
  });

  it("is discarded once it arrives when it was taken off on its way", async () => {
    const ctx = await start();
    await attachByPath(ctx, "design.pdf");
    ctx.host!.dispatch("composer.attachment.remove", { id: composer(ctx).attachments[0]!.id });
    await settle(ctx);
    expect(discarded(ctx)).toEqual([]);
    await endUpload(ctx, done("pending-a"));
    expect(discarded(ctx)).toEqual(["pending-a"]);
  });
});

describe("a new thread's first message with a file", () => {
  it("makes the thread once the file has uploaded", async () => {
    const ctx = await start();
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    expect(callsTo(ctx, "createThread")).toEqual([]);
    await endUpload(ctx, done("pending-a"));
    expect(callsTo(ctx, "createThread").map(({ args }) => args[0])).toMatchObject([
      { firstMessage: "review this", attachments: [{ type: "file", id: "pending-a" }] },
    ]);
  });

  it("comes back with Esc while its file uploads", async () => {
    const ctx = await start();
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    await pressKey(ctx, "Escape");
    await settle(ctx);
    expect(findObject(ctx, "composerInput").get("text")).toBe("review this");
    expect(names(ctx)).toEqual(["design.pdf"]);
    await endUpload(ctx, done("pending-a"));
    expect(callsTo(ctx, "createThread")).toEqual([]);
  });

  it("is back in its draft when the upload fails", async () => {
    const ctx = await start();
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    await endUpload(ctx, fails(new Error("The file is too large.")));
    expect(callsTo(ctx, "createThread")).toEqual([]);
    expect(findObject(ctx, "composerInput").get("text")).toBe("review this");
    expect(names(ctx)).toEqual(["design.pdf"]);
  });
});

describe("what cannot be undone waits for its files first", () => {
  it("an answer is refused while its file uploads, then names it under its question", async () => {
    const ctx = await start();
    await updateThread(ctx, (detail) => ({
      ...running(detail),
      activities: [
        questionRequest("req-1", [{ id: "q1", question: "Which?", options: ["A", "B"] }], 1),
      ],
    }));
    await attachByPath(ctx, "schema.sql");
    expect(answerFiles(ctx)).toEqual(["× schema.sql · uploading"]);
    await send(ctx, "this one");
    expect(callsTo(ctx, "respondUserInput")).toEqual([]);
    expect(status(ctx)).toContain("Wait for attachments to finish uploading");
    await endUpload(ctx, done("pending-s"));
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(callsTo(ctx, "respondUserInput").map(({ args }) => args)).toMatchObject([
      ["t1", "req-1", { q1: "this one" }, undefined, { q1: [{ type: "file", id: "pending-s" }] }],
    ]);
    // Answered: the answer has the file, and the draft behind it never did.
    await updateThread(ctx, (detail) => ({
      ...detail,
      activities: [
        ...detail.activities,
        activity("act-resolved", 3, {
          tone: "info",
          kind: "user-input.resolved",
          summary: "User input resolved",
          payload: { requestId: "req-1", requestStatus: "resolved" },
        }),
      ],
    }));
    expect(names(ctx)).toEqual([]);
  });

  it("a queued message's edit is saved with its file once that is there", async () => {
    const ctx = await start(running(thread()));
    await updateThread(ctx, (detail) => ({
      ...detail,
      messages: [
        ...detail.messages,
        {
          id: "queued-a",
          role: "user",
          text: "fix typo",
          turnId: null,
          streaming: false,
          createdAt: detail.createdAt,
          updatedAt: detail.createdAt,
          queued: { runId: "run-a", position: 1, held: false },
        } as never,
      ],
    }));
    ctx.host!.dispatch("composer.queue.edit", { runId: "run-a" });
    await settle(ctx);
    await attachByPath(ctx, "design.pdf");
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(callsTo(ctx, "editQueued")).toEqual([]);
    await endUpload(ctx, done("pending-a"));
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(JSON.stringify(callsTo(ctx, "editQueued").map(({ args }) => args))).toContain(
      '"id":"pending-a"',
    );
    expect(callsTo(ctx, "editQueued")).toHaveLength(1);
  });
});

describe("a path that is no file", () => {
  it("is refused by name and uploads nothing", async () => {
    const ctx = await start();
    ctx.host!.dispatch("composer.attach", { path: `${HOME}/gone.pdf` });
    await settle(ctx);
    expect(status(ctx)).toBe("gone.pdf could not be read.");
    expect(callsTo(ctx, "uploadFile")).toEqual([]);
  });
});
