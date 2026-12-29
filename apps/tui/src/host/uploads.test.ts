// Files on messages, from the prompt to the MC: what a thread switch, a lost
// connection, a second message or a change of mind does to one on its way.
// Every order of these is covered without a host in outbox.test.ts.
import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";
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
import {
  findObject,
  pressKey,
  settle,
  typeText,
  type World,
} from "../../features/support/world.ts";
import { CONTINUE_PROMPT } from "../limitedThread.ts";
import { threadKey } from "./sidebarState.ts";

const worlds: UploadWorld[] = [];

afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

const threads = () => {
  const [first] = shell().threads;
  return [first!, { ...first!, id: "t2" as never, title: "Thread two" }];
};

/** Thread t1 beside t2, with uploads that finish when a test says so. */
async function start(
  detail = thread(),
  options: World["hostOptions"] = {},
  shellSnapshot = shell(threads()),
  before = (_ctx: UploadWorld) => {},
  client: Parameters<typeof openOnThread>[2] = {},
): Promise<UploadWorld> {
  const ctx = { tags: [], cleanups: [] } as unknown as UploadWorld;
  worlds.push(ctx);
  ctx.prepare = () => {
    ctx.hostOptions = { ...ctx.hostOptions, ...options };
    before(ctx);
  };
  await openOnThread(ctx, detail, { shellSnapshot, ...client });
  holdUploads(ctx);
  return ctx;
}

async function send(ctx: UploadWorld, text: string) {
  await typeText(ctx, text);
  await pressKey(ctx, "Enter");
  await settle(ctx);
}

/** A file picked in `detail`'s thread, still being opened until `finish`. */
async function opening(detail = thread(), before = async (_ctx: UploadWorld) => {}) {
  const opened = Promise.withResolvers<void>();
  const ctx = await start(detail, {
    openLocalFile: async () => {
      await opened.promise;
      return { sizeBytes: 3, mimeType: "application/x-sql", read: async () => new Uint8Array(3) };
    },
  });
  await before(ctx);
  ctx.held = (ctx.held ?? 0) + 1;
  ctx.host!.dispatch("composer.attach", { path: `${HOME}/schema.sql` });
  const finish = async () => {
    ctx.held! -= 1;
    opened.resolve();
    await settle(ctx);
  };
  return { ctx, finish };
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

/** Delete thread t1. The list still names it, as one from before the deletion does. */
async function deleteThread(ctx: UploadWorld) {
  ctx.host!.dispatch("thread.delete", { key: threadKey("t1") });
  ctx.host!.dispatch("thread.delete.confirm");
  await settle(ctx);
  expect(callsTo(ctx, "deleteThread")).toHaveLength(1);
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

/** After "/clear", a message is on its way to thread t1 while its file uploads. */
async function clearedAndSent(detail = thread()): Promise<UploadWorld> {
  const ctx = await start(detail, undefined, undefined, undefined, {
    getServerConfig: async () =>
      ({
        settings: DEFAULT_SERVER_SETTINGS,
        environment: { capabilities: { threadFreshSessions: true } },
      }) as never,
  });
  await send(ctx, "/clear");
  expect(composer(ctx).freshNotice).not.toBeNull();
  await attachByPath(ctx, "design.pdf");
  await send(ctx, "start over");
  // The mark went with the message: the next one goes on in the session it starts.
  expect(composer(ctx).freshNotice).toBeNull();
  return ctx;
}
const sentFresh = (ctx: UploadWorld) =>
  callsTo(ctx, "sendReply").map(({ args }) => [args[1], args[8] === true]);

describe("a message after /clear that waits for its file", () => {
  it("starts the fresh session, and the one behind it goes on there", async () => {
    const ctx = await clearedAndSent();
    await send(ctx, "and be quick");
    expect(sentFresh(ctx)).toEqual([]);
    await endUpload(ctx, done("pending-a"));
    expect(sentFresh(ctx)).toEqual([
      ["start over", true],
      ["and be quick", false],
    ]);
  });

  it("gives the fresh start back with the words when the upload fails", async () => {
    const ctx = await clearedAndSent();
    await endUpload(ctx, fails(new Error("The file is too large.")));
    expect(composer(ctx).text).toBe("start over");
    expect(composer(ctx).freshNotice).not.toBeNull();
  });
});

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

  /** On its way when the connection drops: the MC may have it. */
  const loseAnswer = async (ctx: UploadWorld, method: "sendReply" | "createThread") => {
    ctx.fake!.override(method, async () => {
      ctx.fake!.emitConnection("reconnecting");
      throw disconnected();
    });
  };
  const elsewhere = (ctx: UploadWorld) =>
    updateThread(ctx, (now) =>
      withSelection(now, {
        interactionMode: "plan",
        modelSelection: { ...now.modelSelection, model: "gpt-5-codex" },
      }),
    );

  it("is settled by the MC when its answer was lost, whatever its thread was changed to", async () => {
    const ctx = await start();
    await attachByPath(ctx, "design.pdf");
    await endUpload(ctx, done("pending-a"));
    await loseAnswer(ctx, "sendReply");
    await send(ctx, "review this");
    await elsewhere(ctx);
    ctx.fake!.override("sendReply", async () => undefined);
    await reconnect(ctx, 0);
    const [first, second, ...more] = callsTo(ctx, "sendReply").map(({ args }) => args);
    expect(second).toEqual(first!);
    expect(more).toEqual([]);
    expect([composer(ctx).text, names(ctx)]).toEqual(["", []]);
    expect(composer(ctx).notice).toBeFalsy();
  });

  it("comes back once when the MC never had it and refuses it now", async () => {
    const ctx = await start();
    await attachByPath(ctx, "design.pdf");
    await endUpload(ctx, done("pending-a"));
    await loseAnswer(ctx, "sendReply");
    await send(ctx, "review this");
    await elsewhere(ctx);
    ctx.fake!.override("sendReply", () => Promise.reject(new Error("The model has changed.")));
    await reconnect(ctx, 0);
    expect(callsTo(ctx, "sendReply")).toHaveLength(2);
    expect([composer(ctx).text, names(ctx)]).toEqual(["review this", ["design.pdf"]]);
    expect(composer(ctx).notice).toBe("Not sent: The model has changed.");
  });

  it("is asked about again after another environment was shown, as the same command", async () => {
    const first = await start();
    await attachByPath(first, "design.pdf");
    await endUpload(first, done("pending-a"));
    await loseAnswer(first, "sendReply");
    await send(first, "review this");
    await send(first, "and be quick");
    const kept = first.host!.kept();

    const back = await start(thread(), { kept });
    await settle(back);
    const again = callsTo(back, "sendReply").map(({ args }) => args);
    expect(again).toEqual(callsTo(first, "sendReply").map(({ args }) => args));
    expect(callsTo(back, "uploadFile")).toEqual([]);
    expect(discarded(back)).toEqual([]);
    // The one behind it was never asked for: nothing sends it unseen.
    expect([composer(back).text, names(back)]).toEqual(["and be quick", []]);
  });

  it("comes back to its draft on return when the MC refuses it then", async () => {
    const first = await start();
    await attachByPath(first, "design.pdf");
    await endUpload(first, done("pending-a"));
    await loseAnswer(first, "sendReply");
    await send(first, "review this");
    const kept = first.host!.kept();
    // Until the MC has said, it is no draft.
    expect(kept.composer.drafts.size).toBe(0);

    const back = await start(thread(), { kept }, undefined, (ctx) =>
      ctx.fake!.override("sendReply", () => Promise.reject(new Error("The thread is archived."))),
    );
    expect(callsTo(back, "sendReply")).toHaveLength(1);
    expect([composer(back).text, names(back)]).toEqual(["review this", ["design.pdf"]]);
  });

  it("waits, kept, until the machine that was asked is listed again", async () => {
    const machines = [
      { id: "home", label: "desk" },
      { id: "m2", label: "laptop" },
    ];
    const [here, away] = threads();
    const cluster = {
      ...shell([{ ...here!, machine: "laptop" }, away!] as never),
      machines,
    } as never as ReturnType<typeof shell>;
    const first = await start(thread(), {}, cluster);
    await attachByPath(first, "design.pdf");
    await endUpload(first, done("pending-a"));
    await loseAnswer(first, "sendReply");
    await send(first, "review this");
    const kept = first.host!.kept();
    expect(kept.composer.unsettled).toMatchObject([{ machine: "m2" }]);

    const alone = { ...shell([away!]), machines: machines.slice(0, 1) } as never;
    const back = await start({ ...thread(), id: "t2" as never }, { kept }, alone);
    await settle(back);
    expect(callsTo(back, "sendReply")).toEqual([]);
    expect(back.host!.kept().composer.unsettled).toEqual(kept.composer.unsettled);
    back.fake!.emitShell(cluster);
    await settle(back);
    expect(callsTo(back, "sendReply").map(({ args }) => args[7])).toEqual(
      callsTo(first, "sendReply").map(({ args }) => args[7]),
    );
    expect(back.host!.kept().composer.unsettled).toEqual([]);
  });

  it("uploads its file to the machine its thread has moved to, and goes with that", async () => {
    const machines = [
      { id: "home", label: "desk" },
      { id: "m2", label: "laptop" },
    ];
    const listed = (machine: string) =>
      ({
        ...shell(threads().map((entry) => ({ ...entry, machine })) as never),
        machines,
      }) as never as ReturnType<typeof shell>;
    const ctx = await start(thread(), {}, listed("desk"));
    await attachByPath(ctx, "design.pdf");
    await attachByPath(ctx, "notes.pdf");
    await send(ctx, "review this");
    await endUpload(ctx, done("pending-a"));
    ctx.held! += 2;
    ctx.fake!.emitShell(listed("laptop"));
    while (ctx.heldUploads!.length < 3) await new Promise<void>((next) => setImmediate(next));
    ctx.held! -= 2;
    // The one still going to the old machine is of no use to the new one.
    await endUpload(ctx, done("pending-old"));
    expect(sent(ctx)).toEqual([]);
    await endUpload(ctx, done("pending-b"));
    await endUpload(ctx, done("pending-c"));
    expect(sent(ctx)).toEqual([["t1", "review this", ["pending-b", "pending-c"]]]);
    expect(callsTo(ctx, "uploadFile").map(({ args }) => args[0])).toEqual([
      "home",
      "home",
      "m2",
      "m2",
    ]);
    expect(discarded(ctx).toSorted()).toEqual(["pending-a", "pending-old"]);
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
  /** What the MC was asked, in its order; each message with the mode it names. */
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
    expect(asked(ctx)).toEqual(["mode default"]);
    await endUpload(ctx, done("pending-a"));
    expect(asked(ctx)).toEqual(["mode default", ["review this", "plan", "gpt-5"]]);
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
    expect(asked(ctx)).toEqual([["review this", "plan", "gpt-5"], "mode default"]);
    ctx.fake!.override("sendReply", async () => undefined);
    await reconnect(ctx, 0);
    expect(asked(ctx)).toEqual([
      ["review this", "plan", "gpt-5"],
      "mode default",
      ["review this", "plan", "gpt-5"],
      "model gpt-5-codex",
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
      "mode default",
      "mode plan",
      ["plan it", "plan", "gpt-5"],
      ["build it", "default", "gpt-5"],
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
    expect(asked(ctx)).toEqual(["mode default", ["review this", "plan", "gpt-5"]]);
    expect(callsTo(ctx, "setInteractionMode").map(({ args }) => args[0])).toEqual(["t1"]);
    await open(ctx, "t1");
    expect(composer(ctx).interactionModeLabel).toBe("Build");
  });

  it("starts its fresh session in Plan when the user switched to Build meanwhile", async () => {
    const ctx = await clearedAndSent(planned());
    await mode(ctx, "default");
    await endUpload(ctx, done("pending-a"));
    expect(asked(ctx)).toEqual(["mode default", ["start over", "plan", "gpt-5"]]);
    expect(sentFresh(ctx)).toEqual([["start over", true]]);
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

  it("goes in Plan when the thread was switched to Build elsewhere", async () => {
    const ctx = await start(planned());
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    await updateThread(ctx, (now) => withSelection(now, { interactionMode: "default" }));
    await endUpload(ctx, done("pending-a"));
    expect(asked(ctx)).toEqual([["review this", "plan", "gpt-5"]]);
    expect(composer(ctx).interactionModeLabel).toBe("Build");
  });

  it("goes on the model shown at Enter, and one picked since stands for the next", async () => {
    const ctx = await start();
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    await pick(ctx, "gpt-5-codex");
    expect(asked(ctx)).toEqual([]);
    await endUpload(ctx, done("pending-a"));
    expect(asked(ctx)).toEqual([["review this", "default", "gpt-5"], "model gpt-5-codex"]);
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
    // Lowered at once, not after the message as a model is.
    expect(asked(ctx)).toEqual(["access approval-required"]);
    await open(ctx, "t2");
    await endUpload(ctx, done("pending-a"));
    expect(asked(ctx)).toEqual(["access approval-required", ["review this", "default", "gpt-5"]]);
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

  it("is discarded with the message that waits for it when its thread is deleted", async () => {
    const ctx = await start();
    await attachByPath(ctx, "design.pdf");
    await send(ctx, "review this");
    await deleteThread(ctx);
    await endUpload(ctx, done("pending-a"));
    expect(discarded(ctx)).toEqual(["pending-a"]);
    expect(sent(ctx)).toEqual([]);
    await open(ctx, "t1");
    expect([composer(ctx).text, names(ctx)]).toEqual(["", []]);
  });

  it("is not staged once it was read when its thread is deleted meanwhile", async () => {
    const { ctx, finish } = await opening();
    ctx.fake!.override("uploadFile", async () => "pending");
    await deleteThread(ctx);
    await finish();
    expect(callsTo(ctx, "uploadFile")).toEqual([]);
    await open(ctx, "t1");
    expect(names(ctx)).toEqual([]);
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

  it("is asked for again after another environment was shown, as the same thread", async () => {
    const first = await start();
    await pressKey(first, "Ctrl+N");
    await settle(first);
    await attachByPath(first, "design.pdf");
    await endUpload(first, done("pending-a"));
    first.fake!.override("createThread", async () => {
      // The draft is busy until the MC has answered, which `settle` would wait out.
      first.held! += 1;
      first.fake!.emitConnection("reconnecting");
      throw disconnected();
    });
    await send(first, "review this");
    const kept = first.host!.kept();
    expect(kept.composer).toMatchObject({ newDraft: null, unsent: null });
    expect(kept.composer.drafts.size).toBe(0);

    const back = await start(thread(), { kept });
    await settle(back);
    const again = callsTo(back, "createThread").map(({ args }) => args);
    expect(again).toHaveLength(1);
    expect(again).toEqual(callsTo(first, "createThread").map(({ args }) => args));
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

describe("a file picked for a new thread", () => {
  it("does not go to the next draft, begun while it was opened", async () => {
    const newThread = async (ctx: UploadWorld) => {
      ctx.host!.dispatch("thread.new");
      await settle(ctx);
    };
    const { ctx, finish } = await opening(thread(), newThread);
    ctx.fake!.override("uploadFile", async () => "pending");
    ctx.host!.dispatch("newThread.cancel");
    await newThread(ctx);
    await finish();
    expect(names(ctx)).toEqual([]);
    expect(callsTo(ctx, "uploadFile")).toEqual([]);
    expect(status(ctx)).toBe("schema.sql was not attached: its draft is not open any more.");
  });
});

describe("the files of an answer", () => {
  const asking = (
    questions: Parameters<typeof questionRequest>[1],
    requestId = "req-1",
    detail = thread(),
  ) => ({
    ...running(detail),
    activities: [questionRequest(requestId, questions, 1)],
  });
  const one = [{ id: "q1", question: "Which?", options: ["A", "B"] }];
  const two = [
    { id: "q1", question: "Which database?", options: ["A", "B"] },
    { id: "q2", question: "Which cache?", options: ["C", "D"] },
  ];
  const answers = (ctx: UploadWorld) =>
    callsTo(ctx, "respondUserInput").map(({ args }) => [
      args[2],
      Object.fromEntries(
        Object.entries((args[4] ?? {}) as Record<string, Array<{ id: string }>>).map(
          ([question, files]) => [question, files.map(({ id }) => id)],
        ),
      ),
    ]);

  it("are only the ones picked for that question, not for the one asked since", async () => {
    const { ctx, finish } = await opening(asking(one) as never);
    await updateThread(ctx, (detail) => asking(one, "req-2", detail) as never);
    await finish();
    expect([answerFiles(ctx), names(ctx)]).toEqual([[], []]);
    expect(status(ctx)).toBe("schema.sql was not attached: its question is not open any more.");
    expect(callsTo(ctx, "uploadFile")).toEqual([]);
  });

  it("are not put on the next question of the same request", async () => {
    const { ctx, finish } = await opening(asking(two) as never);
    ctx.host!.dispatch("userInput.skip", { delta: 1 });
    await finish();
    expect(answerFiles(ctx)).toEqual([]);
    ctx.host!.dispatch("userInput.skip", { delta: -1 });
    await settle(ctx);
    expect(answerFiles(ctx)).toEqual([]);
  });

  it("do not go to the draft of another thread opened meanwhile", async () => {
    const { ctx, finish } = await opening(asking(one) as never);
    await open(ctx, "t2");
    await finish();
    expect(names(ctx)).toEqual([]);
    expect(callsTo(ctx, "uploadFile")).toEqual([]);
    expect(status(ctx)).toContain("was not attached");
  });

  it("stay as they are while the answer is being sent", async () => {
    const ctx = await start(asking(one) as never);
    await attachByPath(ctx, "schema.sql");
    await endUpload(ctx, done("pending-s"));
    const answer = Promise.withResolvers<void>();
    ctx.fake!.override("respondUserInput", () => answer.promise as never);
    ctx.held! += 1;
    await send(ctx, "this one");
    const { files } = hostState(ctx, "userInput") as { files: Array<{ id: string }> };
    ctx.host!.dispatch("composer.attachment.remove", { id: files[0]!.id });
    ctx.host!.dispatch("composer.attachment.remove");
    await attachByPath(ctx, "more.sql");
    expect(answerFiles(ctx)).toEqual(["× schema.sql"]);
    expect(discarded(ctx)).toEqual([]);
    expect(status(ctx)).toContain("The answer is being sent.");
    ctx.held! -= 1;
    answer.reject(new Error("no"));
    await settle(ctx);
    // Refused: the answer is the user's again.
    ctx.host!.dispatch("composer.attachment.remove", { id: files[0]!.id });
    await settle(ctx);
    expect(answerFiles(ctx)).toEqual([]);
  });

  it("are counted together over the questions of a request", async () => {
    const ctx = await start(asking(two) as never);
    // Their uploads stay under way: each that ended would draw all the files again.
    ctx.held = (ctx.held ?? 0) + 1;
    for (let at = 0; at < 100; at += 1) {
      ctx.localFiles!.set(`${HOME}/f${at}.sql`, new Uint8Array(1));
      ctx.host!.dispatch("composer.attach", { path: `${HOME}/f${at}.sql` });
    }
    await settle(ctx);
    expect(answerFiles(ctx)).toHaveLength(100);
    ctx.host!.dispatch("userInput.skip", { delta: 1 });
    await attachByPath(ctx, "one-more.sql");
    expect(answerFiles(ctx)).toEqual([]);
    expect(status(ctx)).toBe("An answer can have up to 100 files.");
  }, 30_000);

  it("are an answer by themselves", async () => {
    const ctx = await start(asking(one) as never);
    await attachByPath(ctx, "schema.sql");
    await endUpload(ctx, done("pending-s"));
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(answers(ctx)).toEqual([[{ q1: "" }, { q1: ["pending-s"] }]]);
  });

  it("go with the option the user moved to", async () => {
    const ctx = await start(asking(one) as never);
    await attachByPath(ctx, "schema.sql");
    await endUpload(ctx, done("pending-s"));
    await pressKey(ctx, "Down");
    await pressKey(ctx, "Down");
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(answers(ctx)).toEqual([[{ q1: "B" }, { q1: ["pending-s"] }]]);
  });

  it("answer a question that takes several options without any", async () => {
    const ctx = await start(asking([{ ...one[0]!, multiSelect: true }]) as never);
    await attachByPath(ctx, "schema.sql");
    await endUpload(ctx, done("pending-s"));
    ctx.host!.dispatch("userInput.submit");
    await settle(ctx);
    expect(answers(ctx)).toEqual([[{ q1: [] }, { q1: ["pending-s"] }]]);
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
