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
import { shell, thread, withSelection } from "../../features/support/fakeClient.ts";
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
import { CONTINUE_PROMPT } from "../limitedThread.ts";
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

describe("a message and the resume of a limited thread", () => {
  /** Thread t1, stopped on a usage limit. */
  async function startLimited(): Promise<UploadWorld> {
    const ctx = await start();
    const [first] = shell().threads;
    const limited = {
      ...first!,
      lastErrorClass: "usage_limit",
      latestTurn: {
        turnId: "run-limit",
        state: "error",
        requestedAt: "2099-01-01T11:00:00.000Z",
        startedAt: "2099-01-01T11:00:00.000Z",
        completedAt: "2099-01-01T12:00:00.000Z",
        assistantMessageId: null,
      },
      session: { status: "error", lastError: "You've hit your usage limit" },
    };
    ctx.fake!.emitShell(shell([limited] as never));
    await settle(ctx);
    return ctx;
  }
  const resume = async (ctx: UploadWorld) => {
    ctx.host!.dispatch("composer.run.resume", { threadId: "t1", runId: "run-limit" });
    await settle(ctx);
  };

  it("goes on from the limit with the message that waits, not with a resume before it", async () => {
    const ctx = await startLimited();
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    await resume(ctx);
    expect(sent(ctx)).toEqual([]);
    expect(status(ctx)).toBe("The message waiting for this thread goes on from the limit.");
    await endUpload(ctx, done("pending-a"));
    expect(sent(ctx)).toEqual([["t1", "review this", ["pending-a"]]]);
  });

  it("can be resumed once the message that waited is taken back", async () => {
    const ctx = await startLimited();
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    await chooseCommand(ctx, "Take back the message being sent");
    await settle(ctx);
    await resume(ctx);
    expect(sent(ctx)).toEqual([["t1", CONTINUE_PROMPT, []]]);
  });

  it("does not send a message past a resume on its way", async () => {
    const ctx = await startLimited();
    const answer = Promise.withResolvers<undefined>();
    ctx.fake!.override("sendReply", () => answer.promise);
    await attachByPath(ctx, "design.pdf");
    ctx.held! += 1;
    await resume(ctx);
    await send(ctx, "review this");
    await endUpload(ctx, done("pending-a"));
    expect(sent(ctx)).toEqual([["t1", CONTINUE_PROMPT, []]]);
    expect([composer(ctx).text, names(ctx)]).toEqual(["review this", ["design.pdf"]]);
    ctx.held! -= 1;
    answer.resolve(undefined);
    await settle(ctx);
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(sent(ctx)).toEqual([
      ["t1", CONTINUE_PROMPT, []],
      ["t1", "review this", ["pending-a"]],
    ]);
  });
});

describe("what a message that waits was sent with", () => {
  const mode = async (ctx: UploadWorld, next: "plan" | "default") => {
    ctx.host!.dispatch("composer.interactionMode.set", { mode: next });
    await settle(ctx);
  };
  const pick = async (ctx: UploadWorld, model: string) => {
    ctx.host!.dispatch("composer.model.select", { instanceId: "codex", model });
    await settle(ctx);
  };
  /**
   * What the MC was asked, in its order. A message names no mode: its turn runs in the
   * one the thread was last given.
   */
  const asked = (ctx: UploadWorld) =>
    ctx.fake!.calls.flatMap(({ method, args }): unknown[] => {
      if (method === "sendReply") {
        const [to, text, , selection] = args as [{ interactionMode: string }, string, 0, any];
        return [[text, to.interactionMode, selection?.model ?? null]];
      }
      if (method === "setInteractionMode") return [`mode ${args[1]}`];
      if (method === "setRuntimeMode") return [`access ${args[1]}`];
      if (method === "setThreadModel") return [`model ${(args[1] as { model: string }).model}`];
      return [];
    });
  const kept = (ctx: UploadWorld, threadId = "t1") => {
    const now = ctx.fake!.currentThread(threadId)!;
    return [now.interactionMode, now.modelSelection.model];
  };
  const planned = () => ({ ...thread(), interactionMode: "plan" as const });

  it("goes in Plan when the user switched to Build while its file uploaded", async () => {
    const ctx = await start(planned());
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    await mode(ctx, "default");
    expect(composer(ctx).interactionModeLabel).toBe("Build");
    expect(asked(ctx)).toEqual([]);
    await endUpload(ctx, done("pending-a"));
    expect(asked(ctx)).toEqual([["review this", "plan", null], "mode default"]);
    expect(composer(ctx).interactionModeLabel).toBe("Build");
    expect(kept(ctx)[0]).toBe("default");
  });

  it("goes in its mode and on its model also when asked again after a lost connection", async () => {
    const ctx = await start(planned());
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    ctx.fake!.override("sendReply", async () => {
      ctx.fake!.emitConnection("reconnecting");
      throw disconnected();
    });
    await endUpload(ctx, done("pending-a"));
    await mode(ctx, "default");
    await pick(ctx, "gpt-5-codex");
    expect(asked(ctx)).toEqual([["review this", "plan", null]]);
    ctx.fake!.override("sendReply", async () => undefined);
    await reconnect(ctx, 0);
    expect(asked(ctx)).toEqual([
      ["review this", "plan", null],
      ["review this", "plan", null],
      "model gpt-5-codex",
      "mode default",
    ]);
    expect(composer(ctx).interactionModeLabel).toBe("Build");
    expect(kept(ctx)).toEqual(["default", "gpt-5-codex"]);
  });

  it("goes in its own mode, as does each one behind it", async () => {
    const ctx = await start(planned());
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "plan it");
    await mode(ctx, "default");
    await send(ctx, "build it");
    await mode(ctx, "plan");
    await endUpload(ctx, done("pending-a"));
    expect(asked(ctx)).toEqual([
      ["plan it", "plan", null],
      "mode default",
      ["build it", "default", null],
      "mode plan",
    ]);
    expect([composer(ctx).interactionModeLabel, kept(ctx)[0]]).toEqual(["Plan", "plan"]);
  });

  it("goes in Plan while another thread is open, whose own mode is left alone", async () => {
    const ctx = await start(planned());
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    await mode(ctx, "default");
    await open(ctx, "t2");
    await endUpload(ctx, done("pending-a"));
    expect(asked(ctx)).toEqual([["review this", "plan", null], "mode default"]);
    expect(callsTo(ctx, "setInteractionMode").map(({ args }) => args[0])).toEqual(["t1"]);
    await open(ctx, "t1");
    expect(composer(ctx).interactionModeLabel).toBe("Build");
  });

  it("leaves the switch standing when it is taken back", async () => {
    const ctx = await start(planned());
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    await mode(ctx, "default");
    await chooseCommand(ctx, "Take back the message being sent");
    await settle(ctx);
    expect(asked(ctx)).toEqual(["mode default"]);
    expect([composer(ctx).interactionModeLabel, kept(ctx)[0]]).toEqual(["Build", "default"]);
  });

  it("comes back when the thread was switched to Build elsewhere", async () => {
    const ctx = await start(planned());
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    await updateThread(ctx, (now) => withSelection(now, { interactionMode: "default" }));
    await endUpload(ctx, done("pending-a"));
    expect(asked(ctx)).toEqual([]);
    expect(composer(ctx).text).toBe("review this");
    expect(composer(ctx).notice).toBe(
      "Not sent: This thread is in Build mode now. Check it and send again.",
    );
    expect(composer(ctx).interactionModeLabel).toBe("Build");
  });

  it("goes on the model shown at Enter, and one picked since stands for the next", async () => {
    const ctx = await start();
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    await pick(ctx, "gpt-5-codex");
    expect(asked(ctx)).toEqual([]);
    await endUpload(ctx, done("pending-a"));
    expect(asked(ctx)).toEqual([["review this", "default", null], "model gpt-5-codex"]);
    expect(composer(ctx).selectedModel).toBe("gpt-5-codex");
    expect(kept(ctx)[1]).toBe("gpt-5-codex");
  });

  it("carries the user's pick, not a later one, against the revision it was made on", async () => {
    // An MC that kept the pick to itself: its save was lost, so only the message has it.
    const ctx = await start();
    ctx.fake!.override("setThreadModel", () => Promise.reject(new Error("no")));
    await pick(ctx, "gpt-5-codex");
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    await pick(ctx, "gpt-5");
    await endUpload(ctx, done("pending-a"));
    const [reply] = callsTo(ctx, "sendReply");
    expect(reply!.args[3]).toMatchObject({ model: "gpt-5-codex" });
    expect(reply!.args[5]).toBe(0);
    expect(composer(ctx).selectedModel).toBe("gpt-5");
  });

  it("comes back when the thread moved to another model elsewhere", async () => {
    const ctx = await start();
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    await updateThread(ctx, (now) =>
      withSelection(now, { modelSelection: { ...now.modelSelection, model: "gpt-5-codex" } }),
    );
    await endUpload(ctx, done("pending-a"));
    expect(asked(ctx)).toEqual([]);
    expect(composer(ctx).text).toBe("review this");
    expect(composer(ctx).notice).toContain("This thread moved to");
  });

  it("never gives the thread back the access it had", async () => {
    const ctx = await start();
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    ctx.host!.dispatch("composer.runtimeMode.set", { mode: "approval-required" });
    await settle(ctx);
    // Lowered at once, not after the message as a mode or a model is.
    expect(asked(ctx)).toEqual(["access approval-required"]);
    await open(ctx, "t2");
    await endUpload(ctx, done("pending-a"));
    expect(asked(ctx)).toEqual(["access approval-required", ["review this", "default", null]]);
    expect(ctx.fake!.currentThread("t1")!.runtimeMode).toBe("approval-required");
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
