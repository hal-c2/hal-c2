import { describe, expect, it } from "bun:test";
import * as DateTime from "effect/DateTime";

import {
  buildThreadReplyTurn,
  buildThreadCreationBootstrap,
  historyToPage,
  makeTuiClient,
  type TuiCreateThreadInput,
  type TuiRuntime,
} from "./connection.ts";
import { MessageId, ProviderInstanceId, type ThreadId } from "@hal-c2/contracts";

// A fake runtime that just counts runFork calls. Each cold warm-thread scope does
// one runFork(Effect.scoped(...)); reuse does none; eviction does one more
// (Fiber.interrupt). The follower's runFork happens inside ref.then (the ref
// promise never resolves here), so it doesn't fire synchronously — which lets us
// count warm-scope starts/evictions deterministically.
function fakeRuntime() {
  let forks = 0;
  const runtime = {
    runFork: () => {
      forks += 1;
      return { id: forks };
    },
    runSync: () => "linux",
    runPromise: async () => undefined,
    dispose: async () => {},
  } as unknown as TuiRuntime;
  return { runtime, forks: () => forks };
}

const tid = (id: string) => id as unknown as ThreadId;

describe("makeTuiClient warm thread registry", () => {
  it("Given a thread is subscribed twice, when re-selected, then it reuses the warm ref (no new scope)", () => {
    const f = fakeRuntime();
    const client = makeTuiClient(f.runtime);
    client.subscribeThread(tid("A"), () => {});
    client.subscribeThread(tid("A"), () => {}); // re-select A
    client.subscribeThread(tid("B"), () => {});
    // A started one scope, B started one — the re-select added none.
    expect(f.forks()).toBe(2);
  });

  it("Given more than the warm cap distinct threads, when exceeding it, then the LRU is evicted", () => {
    const f = fakeRuntime();
    const client = makeTuiClient(f.runtime);
    // 9 distinct threads, cap is 8 → the 9th evicts the LRU (one extra interrupt fork).
    for (let i = 0; i < 9; i++) client.subscribeThread(tid(`T${i}`), () => {});
    expect(f.forks()).toBe(10); // 9 warm scopes + 1 eviction interrupt
  });

  it("Given no data has streamed, when peeked, then peekThread is null (no crash)", () => {
    const f = fakeRuntime();
    const client = makeTuiClient(f.runtime);
    client.subscribeThread(tid("A"), () => {});
    expect(client.peekThread(tid("A"))).toBeNull();
  });
});

describe("the paging state of a thread", () => {
  const history = {
    hasMoreHistory: true,
    loading: false,
    error: null,
    partialRun: { runId: "run-2", missingItems: 450 },
  } as unknown as Parameters<typeof historyToPage>[0];
  const runs = (status: string) =>
    [
      { id: "run-2", status, startedAt: DateTime.makeUnsafe("2026-12-28T09:00:00.000Z") },
    ] as unknown as Parameters<typeof historyToPage>[1];

  it("Given history that starts inside a turn, then it says which one, since when and how much is missing", () => {
    expect(historyToPage(history, runs("completed")).partialTurn).toEqual({
      turnId: "run-2",
      missing: 450,
      startedAt: "2026-12-28T09:00:00.000Z",
    });
  });

  it("Given the turn was rolled back, then there is nothing of it to load", () => {
    expect(historyToPage(history, runs("rolled_back")).partialTurn).toBeNull();
  });
});

describe("new-thread bootstrap", () => {
  const input = {
    projectId: "p1",
    projectCwd: "/workspace/project-one",
    title: "Create safely",
    modelSelection: { instanceId: "codex", model: "gpt-5" },
    firstMessage: "Create safely",
    attachments: [],
    runtimeMode: "full-access",
    interactionMode: "default",
    branch: "main",
    worktreePath: null,
    createWorktree: true,
    startFromOrigin: true,
  } as unknown as TuiCreateThreadInput;

  it("Given a new worktree, when building the first turn, then thread creation and worktree preparation share one bootstrap", () => {
    const bootstrap = buildThreadCreationBootstrap(
      input,
      "2026-07-15T12:00:00.000Z",
      "hal-c2/1234abcd",
    );

    expect(bootstrap).toMatchObject({
      createThread: {
        projectId: "p1",
        branch: "main",
        worktreePath: null,
      },
      prepareWorktree: {
        projectCwd: "/workspace/project-one",
        baseBranch: "main",
        branch: "hal-c2/1234abcd",
        startFromOrigin: true,
      },
      runSetupScript: true,
    });
  });

  it("Given the current workspace, when building the first turn, then no worktree is prepared", () => {
    const bootstrap = buildThreadCreationBootstrap(
      { ...input, createWorktree: false, worktreePath: "/workspace/current" },
      "2026-07-15T12:00:00.000Z",
      null,
    );

    expect(bootstrap.createThread?.worktreePath).toBe("/workspace/current");
    expect(bootstrap.prepareWorktree).toBeUndefined();
    expect(bootstrap.runSetupScript).toBeUndefined();
  });

  it("Given a folder whose name ends in a space, when building the first turn, then it is sent exactly", () => {
    const at = "2026-07-15T12:00:00.000Z";
    const prepared = buildThreadCreationBootstrap(
      { ...input, projectCwd: "/workspace/notes " },
      at,
      "hal-c2/1234abcd",
    );
    const current = buildThreadCreationBootstrap(
      { ...input, createWorktree: false, worktreePath: "/workspace/notes " },
      at,
      null,
    );

    expect(prepared.prepareWorktree?.projectCwd).toBe("/workspace/notes ");
    expect(current.createThread?.worktreePath).toBe("/workspace/notes ");
  });
});

describe("reply turn model selection", () => {
  it("Given the composer changes model and effort, then the next turn explicitly carries both", () => {
    const modelSelection = {
      instanceId: ProviderInstanceId.make("codex"),
      model: "gpt-5.1",
      options: [{ id: "reasoningEffort", value: "high" }],
    } as const;
    const turn = buildThreadReplyTurn({
      thread: {
        id: tid("A"),
        runtimeMode: "full-access",
        interactionMode: "default",
      },
      messageId: MessageId.make("message-1"),
      text: "Use this model",
      attachments: [],
      modelSelection,
    });

    expect(turn.modelSelection).toEqual(modelSelection);
    expect(turn).not.toHaveProperty("freshSession");
  });

  it("Given a message that starts a fresh session, then the turn says so", () => {
    const turn = buildThreadReplyTurn({
      thread: { id: tid("A"), runtimeMode: "full-access", interactionMode: "default" },
      messageId: MessageId.make("message-1"),
      text: "Start over",
      attachments: [],
      freshSession: true,
    });
    expect(turn).toMatchObject({ freshSession: true });
  });
});

describe("a file the MC could not read", () => {
  const readRefusedWith = (error: unknown) =>
    makeTuiClient({ runPromise: () => Promise.reject(error) } as unknown as TuiRuntime).readFile(
      "/repo",
      "a.md",
    );
  const refused = (failure: string, message: string) =>
    Object.assign(new Error(message), { _tag: "ProjectReadFileError", failure });

  it.each([
    ["operation_failed", "Could not read '/repo/a.md': enoent"],
    ["operation_failed", "Could not read '/repo/a.md/b': enotdir"],
  ])("Given %s, %s, when read, then there is no such file", async (failure, message) => {
    expect(await readRefusedWith(refused(failure, message))).toBeNull();
  });

  it.each([
    ["operation_failed", "Could not read '/repo/a.md': eacces"],
    ["operation_failed", "Could not read '/repo/a.md'."],
    ["path_not_file", "'odd: enoent' is not a file."],
    ["workspace_path_outside_root", "'../a.md' is outside the workspace."],
  ])("Given %s, %s, when read, then it says so", async (failure, message) => {
    await expect(readRefusedWith(refused(failure, message))).rejects.toThrow(message);
  });

  it("Given its machine cannot be reached, when read, then it says so", async () => {
    const reason = "MC unavailable: noconnection";
    await expect(readRefusedWith(new Error(reason))).rejects.toThrow(reason);
  });
});
