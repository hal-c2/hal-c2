// composer/question-answers.feature: a half-written answer whose thread is not open while
// another client answers. The thread and its row are the MC's own, through the adapter.
import { expect } from "bun:test";

import type { OrchestrationV2ShellSnapshot } from "@hal-c2/contracts";

import { presentTuiShell } from "../../../src/orchestrationV2Adapter.ts";
import { step } from "../../steps.ts";
import { thread as baseThread } from "../fakeClient.ts";
import { selectThread } from "../threadUi.ts";
import { hostState, recorded, settle } from "../threadWorld.ts";
import {
  addItem,
  mcThreadRow,
  NOW_MS,
  setRequest,
  startRun,
  time,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { boot, snapshot, typeText } from "../world.ts";
import type { ComposerWorld } from "./composer.steps.ts";
import { attachByPath } from "./uploads.steps.ts";

interface HeldWorld extends TurnWorld, ComposerWorld {
  /** What a client that left before the answer took with it. */
  leftWith?: ReturnType<NonNullable<TurnWorld["host"]>["kept"]>;
}

const REQUEST = "request-database";
const OTHER = { id: "t2", title: "Docs" };

const ask = (ctx: HeldWorld, question: string, initialAnswer?: string) =>
  addItem(ctx, "user_input_request", {
    requestId: REQUEST,
    status: "waiting",
    questions: [
      {
        id: "q1",
        header: "Question",
        question,
        options: ["Postgres", "SQLite"].map((label) => ({ label, description: label })),
        ...(initialAnswer !== undefined && { initialAnswer }),
      },
    ],
  });

/** What the client still holds for questions: the texts, then the names of the files. */
const written = (ctx: HeldWorld) => {
  const held = [...ctx.host!.kept().answers.values()];
  return [
    ...held.flatMap(({ typed }) => Object.values(typed)),
    ...held.flatMap(({ files }) => Object.values(files).flat()).map(({ name }) => name),
  ];
};

/** The MC's rows: the asking thread with what it waits on now, and the other thread. */
async function sendRows(ctx: HeldWorld) {
  const asked = ctx.turns!.requests.find((request) => request.status === "pending");
  const row = mcThreadRow(ctx, {
    pendingRuntimeRequest: asked
      ? { id: asked.id, kind: asked.kind, createdAt: asked.createdAt }
      : null,
  });
  const listed = ctx.fake!.latestShell();
  ctx.fake!.emitShell({
    ...listed,
    threads: presentTuiShell({
      snapshotSequence: 1,
      projects: [],
      threads: [row, { ...row, ...OTHER, pendingRuntimeRequest: null }],
      archivedThreads: [],
    } as unknown as OrchestrationV2ShellSnapshot).threads,
  } as typeof listed);
  await settle();
}

step(
  "the user typed an answer and attached a file to {string} without sending",
  async (ctx: HeldWorld, question: string) => {
    await startRun(ctx, 30);
    await ask(ctx, question);
    await sendRows(ctx);
    expect(hostState(ctx, "userInput").question).toBe(question);
    await typeText(ctx, "Use Postgres");
    await attachByPath(ctx, "schema.sql");
    const screen = await snapshot(ctx);
    expect(screen).toContain("Use Postgres");
    expect(screen).toContain("× schema.sql");
    expect(recorded(ctx, "uploadFile")).toHaveLength(1);
  },
);

step("the user opened another thread", async (ctx: HeldWorld) => {
  await selectThread(ctx, OTHER.title);
  ctx.fake!.emitThread({ ...baseThread(), ...OTHER } as never);
  await settle();
  expect(await snapshot(ctx)).not.toContain("Use Postgres");
  // Still wanted: the question waits.
  ctx.leftWith = ctx.host!.kept();
  expect(written(ctx)).toEqual(["Use Postgres", "schema.sql"]);
  expect(recorded(ctx, "discardUpload")).toEqual([]);
});

step("another client answers the question", async (ctx: HeldWorld) => {
  await setRequest(ctx, REQUEST, { status: "resolved", resolvedAt: time(NOW_MS) });
  await sendRows(ctx);
  // The thread it now reads for how the question ended.
  ctx.fake!.emitThread(ctx.thread!);
  await settle();
});

step("the typed answer and the file are gone, after a restart too", async (ctx: HeldWorld) => {
  expect(recorded(ctx, "respondUserInput")).toEqual([]);
  expect(written(ctx)).toEqual([]);
  expect(recorded(ctx, "discardUpload")).toHaveLength(1);
  // A client that left before the answer finds out when it comes back.
  ctx.app!.destroy();
  ctx.host!.destroy();
  delete ctx.app;
  delete ctx.host;
  ctx.hostOptions = { ...ctx.hostOptions, kept: ctx.leftWith! };
  await boot(ctx);
  expect(written(ctx)).toEqual(["Use Postgres", "schema.sql"]);
  ctx.fake!.connect();
  await sendRows(ctx);
  ctx.fake!.emitThread(ctx.thread!);
  await settle();
  expect(written(ctx)).toEqual([]);
});

step(
  "when the agent asks a new question it starts from its suggested answer",
  async (ctx: HeldWorld) => {
    await selectThread(ctx, ctx.thread!.title);
    // The provider gives the new one the id of the one that is over.
    const fixture = await turns(ctx);
    fixture.requests.length = 0;
    fixture.items.length = 0;
    await ask(ctx, "Any notes?", "No notes");
    await sendRows(ctx);
    const { question, customAnswer, files } = hostState(ctx, "userInput");
    expect({ question, customAnswer, files: [...files] }).toEqual({
      question: "Any notes?",
      customAnswer: "No notes",
      files: [],
    });
    const screen = await snapshot(ctx);
    expect(screen).toContain("No notes");
    expect(screen).not.toContain("Use Postgres");
    expect(screen).not.toContain("schema.sql");
  },
);
