// The TUI's steps for "Edit from a message" (features/timeline/checkpoints.feature)
// and the half-written answer that survives leaving the thread
// (features/timeline/approvals-and-questions.feature).
import { expect } from "bun:test";
import { diffCheckpoints } from "@hal-c2/client-runtime/state/thread-checkpoints";
import { createComputed, createRoot } from "opentui-qml";

import { step } from "../../steps.ts";
import { PROVIDERS } from "../fakeClient.ts";
import { chooseCommand, selectThread } from "../threadUi.ts";
import { findObject, pressKey, settle as settleHost, snapshot, typeText } from "../world.ts";
import {
  deferred,
  hostState,
  latestTurn,
  questionRequest,
  recorded,
  settle,
  timelineText,
  updateThread,
  type ThreadWorld,
} from "../threadWorld.ts";
import {
  addItem,
  currentRun,
  projection,
  settleRun,
  startRun,
  sync,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { PNG } from "./composer.steps.ts";

interface RewindWorld extends ThreadWorld {
  /** How many images the second message carries (default one). */
  messageImages?: number;
  /** What the composer held before the step under test. */
  draftBefore?: string;
}

const composer = (ctx: ThreadWorld) =>
  hostState(ctx, "composer") as { text: string; attachments: Array<{ name: string }> };

// --- the three finished turns, as the domain Background draws them -----------------

/** The thread's second message carries images the environment still holds. */
async function giveSecondMessageImages(ctx: RewindWorld): Promise<void> {
  const count = ctx.messageImages ?? 1;
  const attachments = Array.from({ length: count }, (_, index) => ({
    type: "image" as const,
    id: `img-${index + 1}`,
    name: count === 1 ? "error.png" : `error-${index + 1}.png`,
    mimeType: "image/png",
    sizeBytes: PNG.byteLength,
  }));
  await updateThread(ctx, (detail) => ({
    messages: detail.messages.map((entry) =>
      entry.id === "u2" ? ({ ...entry, attachments } as never) : entry,
    ),
  }));
  const url = `data:image/png;base64,${Buffer.from(PNG).toString("base64")}`;
  ctx.fake!.override("getAttachmentUrl", async () => url);
}

/** The environment's rollback: the later turns leave the thread, as the MC drops them. */
function rollbackDropsLaterTurns(ctx: RewindWorld): void {
  ctx.respond!.revertCheckpoint = async (_thread, turnCount) => {
    await updateThread(ctx, (detail) => ({
      latestTurn: latestTurn(
        `turn-${turnCount}`,
        turnCount * 100,
        turnCount * 100 + 50,
        `a${turnCount}`,
      ),
      messages: detail.messages.filter((entry) => {
        const turn = Number(/\d+/.exec(entry.id)?.[0] ?? 0);
        return turn <= turnCount;
      }),
      checkpoints: detail.checkpoints.filter((entry) => entry.checkpointTurnCount <= turnCount),
    }));
  };
}

/** Open the picker on the second message (the newest is picked at first). */
async function pickSecondMessage(ctx: RewindWorld): Promise<void> {
  await giveSecondMessageImages(ctx);
  rollbackDropsLaterTurns(ctx);
  await chooseCommand(ctx, "Edit from a message…");
  expect(findObject(ctx, "revertPicker").get("visible")).toBe(true);
  await pressKey(ctx, "Up");
  expect(await snapshot(ctx)).toContain("▸ 2 · Request 2");
  await pressKey(ctx, "Enter");
  await settle();
}

/**
 * Wait for the rewind's own end: the host sets "Rewound to before message N." (or
 * "rewind failed: …") once the images are in the composer. A failure rejects with its status.
 */
async function rewindEnded(ctx: RewindWorld): Promise<void> {
  const ended = deferred();
  const dispose = createRoot((disposeRoot) => {
    createComputed(() => {
      const { text } = ctx.host!.state.get("status") as { text: string };
      if (text.startsWith("Rewound to before")) ended.resolve();
      else if (text.startsWith("rewind failed")) ended.reject(new Error(text));
    });
    return disposeRoot;
  });
  try {
    await ended.promise;
  } finally {
    dispose();
  }
}

// --- editing from a message -------------------------------------------------------------

step("the composer holds the draft {string}", async (ctx: RewindWorld, text: string) => {
  ctx.host!.dispatch("composer.text.set", { text });
  await settle();
  expect(composer(ctx).text).toBe(text);
  ctx.draftBefore = text;
});

step(
  "the user edits from the second message and reverts the files too",
  async (ctx: RewindWorld) => {
    await pickSecondMessage(ctx);
    // The question names what comes back, and the files go with it unless Tab keeps them.
    expect(hostState(ctx, "revert")).toMatchObject({ open: true, confirming: 2 });
    expect(await snapshot(ctx)).toContain("rewind to before message 2 and revert its files?");
    await pressKey(ctx, "Enter");
    await rewindEnded(ctx);
  },
);

step("the conversation rewinds to before the second message", async (ctx: RewindWorld) => {
  // Turn 1 is the last checkpoint before the message; its files come back too.
  expect(recorded(ctx, "revertCheckpoint")).toEqual([["t1", 1, true]]);
  expect(findObject(ctx, "revertPicker").get("visible")).toBe(false);
  // The timeline, not the screen: the draft now holds the second message's prompt.
  const shown = timelineText(ctx).join("\n");
  expect(shown).toContain("Request 1");
  expect(shown).toContain("Answer 1");
  for (const gone of ["Request 2", "Answer 2", "Request 3", "Answer 3"]) {
    expect(shown).not.toContain(gone);
  }
});

step(
  "the second message's prompt and attachments are added to the draft",
  async (ctx: RewindWorld) => {
    await rewindEnded(ctx);
    // What the draft held stays; the message's prompt follows after a blank line.
    expect(composer(ctx).text).toBe(`${ctx.draftBefore}\n\nRequest 2`);
    expect(composer(ctx).attachments.map((image) => image.name)).toEqual(["error.png"]);
  },
);

step("the user starts editing from the second message", async (ctx: RewindWorld) => {
  await pickSecondMessage(ctx);
  expect(hostState(ctx, "revert")).toMatchObject({ open: true, confirming: 2 });
  expect(recorded(ctx, "revertCheckpoint")).toEqual([]);
});

step("the agent starts another turn", async (ctx: RewindWorld) => {
  // A fourth turn, from another client or a queued message, while the question is open.
  await updateThread(ctx, () => ({
    session: { status: "running" } as never,
    latestTurn: latestTurn("turn-4", 400),
  }));
  expect(hostState(ctx, "revert")).toMatchObject({ open: true, confirming: 2 });
});

step("the user confirms the rewind", async (ctx: RewindWorld) => {
  await pressKey(ctx, "Enter");
  await settle();
  await settle();
});

step("the conversation and the workspace are unchanged", async (ctx: RewindWorld) => {
  expect(findObject(ctx, "revertPicker").get("visible")).toBe(false);
  // Nothing was sent, so the files were not touched and no turn left the thread.
  expect(recorded(ctx, "revertCheckpoint")).toEqual([]);
  const shown = timelineText(ctx).join("\n");
  for (const kept of ["Request 1", "Answer 1", "Request 2", "Answer 2", "Request 3", "Answer 3"]) {
    expect(shown).toContain(kept);
  }
  // The prompt gained nothing from the message.
  expect(composer(ctx).text).toBe(ctx.draftBefore ?? "");
  expect(composer(ctx).attachments).toEqual([]);
});

// --- editing after an earlier rewind ----------------------------------------------------

interface RerunWorld extends RewindWorld, TurnWorld {
  /** The run whose files the workspace holds. */
  workspaceOf?: string;
}

/** A finished turn that asked `request`, with its checkpoint. */
async function finishedTurn(ctx: RerunWorld, request: string, secondsAgo: number) {
  const run = await startRun(ctx, secondsAgo);
  (await turns(ctx)).messages.at(-1)!.text = request;
  await addItem(ctx, "assistant_message", { id: `reply:${run}`, text: `Done: ${request}` });
  await addItem(ctx, "checkpoint", { files: [] });
  await settleRun(ctx, "completed", 10);
  ctx.workspaceOf = run;
}

/** The MC's rollback: later runs are only marked, and stay in the thread the client holds. */
async function rollBack(ctx: RerunWorld, turnCount: number, restoreFiles: boolean) {
  const target = diffCheckpoints(projection(ctx))[turnCount - 1]!;
  const { runs, checkpoints } = await turns(ctx);
  for (const run of runs) {
    if (Number(run.ordinal) <= target.appRunOrdinal!) continue;
    run.status = "rolled_back";
    for (const checkpoint of checkpoints)
      if (checkpoint.runId === run.id) checkpoint.status = "stale";
  }
  if (restoreFiles) ctx.workspaceOf = target.runId as string;
  await sync(ctx);
}

step(
  "the thread was rewound to turn 1 and has since run turns 2 and 3 again",
  async (ctx: RerunWorld) => {
    await finishedTurn(ctx, "First request", 500);
    await finishedTurn(ctx, "Old second request", 400);
    await finishedTurn(ctx, "Old third request", 300);
    await rollBack(ctx, 1, true);
    await finishedTurn(ctx, "New second request", 200);
    await finishedTurn(ctx, "New third request", 100);
    expect(currentRun(ctx)).toBe("run-5");
    ctx.respond!.revertCheckpoint = (_thread, turnCount, restoreFiles) =>
      rollBack(ctx, turnCount, restoreFiles === true);
  },
);

step("the user edits from the third message and reverts the files too", async (ctx: RerunWorld) => {
  await chooseCommand(ctx, "Edit from a message…");
  const screen = await snapshot(ctx);
  expect(screen).toContain("▸ 3 · New third request");
  await pressKey(ctx, "Enter");
  expect(await snapshot(ctx)).toContain("rewind to before message 3 and revert its files?");
  await pressKey(ctx, "Enter");
  await rewindEnded(ctx);
});

step("the conversation rewinds to the end of the new turn 2", async (ctx: RerunWorld) => {
  expect(recorded(ctx, "revertCheckpoint")).toEqual([["t1", 2, true]]);
  const shown = timelineText(ctx).join("\n");
  for (const kept of ["First request", "New second request"]) {
    expect(shown).toContain(kept);
    expect(shown).toContain(`Done: ${kept}`);
  }
  for (const gone of ["Old second request", "Old third request", "New third request"])
    expect(shown).not.toContain(gone);
  // The prompt is back to be edited.
  expect(composer(ctx).text).toBe("New third request");
});

step("the workspace matches the end of the new turn 2", (ctx: RerunWorld) => {
  // The second run of the thread as it reads now is its fourth: the one after the rewind.
  expect(ctx.workspaceOf).toBe("run-4");
});

// --- the client explains why it cannot rewind -------------------------------------------

step("the provider cannot rewind its history", async (ctx: RewindWorld) => {
  ctx.fake!.override(
    "getServerConfig",
    async () =>
      ({
        settings: {},
        providers: PROVIDERS.map((provider) => ({
          ...provider,
          supportsConversationRollback: false,
        })),
      }) as never,
  );
  ctx.host!.dispatch("composer.providers.reload");
  await settle();
});

step("the message's attachments are still preparing", async (ctx: RewindWorld) => {
  // An image the composer is still reading: its file never arrives during the scenario.
  const slow = deferred<never>();
  ctx.fake!.override("readFileBase64", () => slow.promise);
  ctx.cleanups.push(() => slow.reject(new Error("scenario over")));
  ctx.host!.dispatch("composer.attach", { path: "slow.png" });
  await settle();
  expect(hostState(ctx, "status").text).toBe("Adding slow.png…");
});

step("the composer has no room for the attachments", async (ctx: RewindWorld) => {
  // A prompt holds 100 images at most: one is there, and the message brings all 100.
  ctx.fake!.workspaceFiles.set("logo.png", PNG);
  ctx.host!.dispatch("composer.attach", { path: "logo.png" });
  await settleHost(ctx);
  expect(composer(ctx).attachments).toHaveLength(1);
  ctx.messageImages = 100;
});

step("the user edits from the second message", async (ctx: RewindWorld) => {
  await pickSecondMessage(ctx);
});

// --- a half-written answer ----------------------------------------------------------------

step(
  "the agent asks {string} and the user has typed {string} without sending it",
  async (ctx: RewindWorld, question: string, typed: string) => {
    await updateThread(ctx, () => ({
      activities: [
        questionRequest(
          "req-1",
          [{ id: "q1", header: "Question", question, options: ["Postgres", "SQLite"] }],
          1,
        ),
      ],
    }));
    await typeText(ctx, typed);
    await settle();
    expect(hostState(ctx, "userInput")).toMatchObject({ pending: true, customAnswer: typed });
    expect(await snapshot(ctx)).toContain(question);
  },
);

step("the user opens a new thread and comes back", async (ctx: RewindWorld) => {
  // A new thread is started from its form, and opens once the environment lists it.
  ctx.host!.dispatch("thread.new");
  await settleHost(ctx);
  expect(hostState(ctx, "page")).toMatchObject({ kind: "draft" });
  await typeText(ctx, "hello");
  await pressKey(ctx, "Enter");
  await settleHost(ctx);
  expect(recorded(ctx, "createThread")).toHaveLength(1);
  const listed = ctx.fake!.latestShell();
  ctx.fake!.emitShell({
    ...listed,
    threads: [...listed.threads, { ...listed.threads[0]!, id: "t-new", title: "Thread two" }],
  } as never);
  await settleHost(ctx);
  await selectThread(ctx, "Thread two");
  await settleHost(ctx);
  expect(hostState(ctx, "page")).toMatchObject({ kind: "thread", threadId: "t-new" });
  await selectThread(ctx, "Thread one");
  await settleHost(ctx);
  expect(hostState(ctx, "page")).toMatchObject({ kind: "thread", threadId: "t1" });
});

step(
  "the answer still reads {string} on the same question",
  async (ctx: RewindWorld, typed: string) => {
    expect(hostState(ctx, "userInput")).toMatchObject({ pending: true, customAnswer: typed });
    expect(findObject(ctx, "userInputAnswer").get("text")).toBe(typed);
    expect(await snapshot(ctx)).toContain("Which database?");
    // Nothing was sent meanwhile.
    expect(recorded(ctx, "respondUserInput")).toEqual([]);
  },
);
