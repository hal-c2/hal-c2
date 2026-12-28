import { describe, expect, it } from "bun:test";
import * as DateTime from "effect/DateTime";

import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import {
  buildThreadReplyTurn,
  buildThreadCreationBootstrap,
  historyToPage,
  buildTuiRuntime,
  connectionWasLost,
  makeTuiClient,
  type TuiCreateThreadInput,
  type TuiRuntime,
} from "./connection.ts";
import { startFakeClusterMc } from "../features/support/fakeClusterMc.ts";
import { clientOver } from "../features/support/launchClient.ts";
import { manualClock, onClock } from "../features/support/manualClock.ts";
import {
  AttachmentUploadSigningKeyError,
  MessageId,
  ORCHESTRATION_V2_WS_METHODS,
  ProviderInstanceId,
  type ThreadId,
  WS_METHODS,
} from "@hal-c2/contracts";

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

describe("findThread", () => {
  // Waits of the client's cache, which are not retries.
  const CACHE_WAITS = [500, 10_000];

  const lookUp = (signal?: AbortSignal) => {
    const mc = startFakeClusterMc([
      {
        mc: "home@fake",
        environmentId: "env-home",
        label: "home",
        threads: [{ id: "t1", title: "One" }],
      },
    ]);
    mc.breakThread("t1", true);
    const clock = manualClock(() => 0.2, CACHE_WAITS);
    const runtime = buildTuiRuntime({
      origin: mc.origin,
      bearerToken: "x",
      mintSocketUrl: () => mc.mintSocketUrl(),
      logPath: NodePath.join(process.env.TMPDIR ?? NodeOS.tmpdir(), "tui-find-thread.log"),
      environmentId: "env-home",
      orchestrationProtocolVersion: 3,
    });
    const client = makeTuiClient(onClock(runtime, clock), mc.origin);
    const close = async () => {
      await client.dispose();
      mc.stop();
    };
    return { mc, clock, found: client.findThread(tid("t1"), "", signal), close };
  };

  it("Given the thread cannot be read at first, when it reads again, then the look-up is answered", async () => {
    const { mc, clock, found, close } = lookUp();
    try {
      await clock.waited(1);
      mc.breakThread("t1", false);
      clock.advance(30_000);
      expect(await found).toBe("open");
    } finally {
      await close();
    }
  });

  it("Given the thread cannot be read, when the look-up is given up, then nothing asks for it again", async () => {
    const stop = new AbortController();
    const { clock, found, close } = lookUp(stop.signal);
    try {
      await clock.waited(1);
      stop.abort(new Error("given up"));
      await expect(found).rejects.toThrow("given up");
      // The retry is interrupted in the runtime's own turn.
      await new Promise((resolve) => setImmediate(resolve));
      expect(clock.sleeping()).toBe(0);
    } finally {
      await close();
    }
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

describe("a file uploaded to the MC", () => {
  const file = { name: "design.pdf", mimeType: "application/pdf", sizeBytes: 3 };

  /** An MC that signs an address of its own and takes what is posted there with `status`. */
  async function upload(status: number, sign?: () => never, said: string | null = null) {
    const asked: unknown[] = [];
    const posted: unknown[] = [];
    await using server = Bun.serve({
      port: 0,
      fetch: async (request) => {
        posted.push([
          request.method,
          new URL(request.url).pathname,
          request.headers.get("content-type"),
          [...(await request.bytes())],
        ]);
        return new Response(said, { status });
      },
    });
    let reads = 0;
    let lost = false;
    const client = clientOver(
      {
        [WS_METHODS.attachmentsCreateUploadUrl]: (input: unknown) => {
          asked.push(input);
          sign?.();
          return { attachmentId: "pending-1", relativeUrl: "/uploads/signed", expiresAt: 0 };
        },
      },
      server.url.origin,
    );
    const result = await client
      .uploadFile(null, file, () => {
        reads += 1;
        return Promise.resolve(new Uint8Array([1, 2, 3]));
      })
      .catch((error: Error) => {
        lost = connectionWasLost(error);
        return error.message;
      });
    return { asked, posted, reads, result, lost };
  }

  it("Given the MC takes it, then its bytes go to the address the MC signed and its id is told", async () => {
    expect(await upload(204)).toEqual({
      asked: [{ type: "file", ...file }],
      posted: [["POST", "/uploads/signed", "application/pdf", [1, 2, 3]]],
      reads: 1,
      result: "pending-1",
      lost: false,
    });
  });

  it("Given the MC refuses its size, then it says why and the file is not read", async () => {
    const refused = await upload(204, () => {
      throw new AttachmentUploadSigningKeyError({ cause: "The file is larger than 50 MB." });
    });
    expect(refused).toMatchObject({
      posted: [],
      reads: 0,
      result: "The file is larger than 50 MB.",
      lost: false,
    });
  });

  it.each(["disconnected", "not connected"])(
    "Given the connection was lost under it (%s), then that is known",
    async (cause) => {
      const refused = await upload(204, () => {
        throw new AttachmentUploadSigningKeyError({ cause });
      });
      expect(refused).toMatchObject({ posted: [], reads: 0, result: cause, lost: true });
    },
  );

  it("Given the MC refuses its bytes, then the upload has failed", async () => {
    expect((await upload(413)).result).toBe("The MC refused the upload (413).");
    const refused = await upload(403, undefined, "The link is invalid or expired.");
    expect(refused).toMatchObject({ result: "The link is invalid or expired.", lost: false });
  });

  it("Given an answer with files, when it is sent, then each file is named under its question", async () => {
    const commands: unknown[] = [];
    const client = clientOver({
      [ORCHESTRATION_V2_WS_METHODS.dispatchCommand]: (command: unknown) => {
        commands.push(command);
        return {};
      },
    });
    const attached = { q1: [{ type: "file", id: "pending-1", ...file }] } as never;
    await client.respondUserInput(tid("t1"), "r1", { q1: "see the file" }, undefined, attached);
    expect(commands).toMatchObject([
      {
        type: "runtime-request.respond",
        requestId: "r1",
        answers: { q1: "see the file" },
        attachmentsByQuestionId: attached,
      },
    ]);
  });
});

describe("sendReply", () => {
  // The turn runs with the thread's own access and mode: a message that waited for its
  // files cannot bring back what the thread had when it was written.
  it("Given a thread as it was once, when a reply is sent, then it names no access or mode", async () => {
    const commands: Record<string, unknown>[] = [];
    const client = clientOver(
      {
        [ORCHESTRATION_V2_WS_METHODS.dispatchCommand]: (command: Record<string, unknown>) => {
          commands.push(command);
          return {};
        },
      },
      undefined,
      { serverResolvedCommandContext: true },
    );
    await client.sendReply(
      { id: tid("t1"), runtimeMode: "full-access", interactionMode: "plan" },
      "review this",
      [],
    );
    expect(commands).toMatchObject([
      { type: "message.dispatch", threadId: "t1", text: "review this" },
    ]);
    expect(Object.keys(commands[0]!)).not.toContain("runtimeMode");
    expect(Object.keys(commands[0]!)).not.toContain("interactionMode");
  });
});

describe("connectionWasLost", () => {
  const unavailable = Object.assign(new Error("laptop is not connected."), {
    name: "EnvironmentRpcUnavailableError",
  });

  it.each([
    ["there was no connection to ask over", unavailable, true],
    ["it went away under the request", new Error("disconnected"), true],
    [
      "a client says so in its own error",
      new Error("Sending failed", { cause: unavailable }),
      true,
    ],
    [
      "it went away under the request for an upload address",
      new AttachmentUploadSigningKeyError({ cause: "disconnected" }),
      true,
    ],
    [
      "the MC refused an upload address",
      new AttachmentUploadSigningKeyError({ cause: "The file is larger than 50 MB." }),
      false,
    ],
    ["the MC refused", new Error("The thread is archived."), false],
    ["something else was thrown", "disconnected", false],
  ])("Given %s", (_name, error, lost) => {
    expect(connectionWasLost(error)).toBe(lost);
  });
});
