// mc/orchestration/agent-session-import.feature, the TUI's side: the import page driven
// by keys, on the real client of a real MC (support/realMc.ts) whose Claude Code and
// Codex homes are fixtures and whose Claude is the MC tests' fake. What the page says is
// checked against the page; what the import left behind, against the MC.
import { expect } from "bun:test";
import { fetchRemoteEnvironmentDescriptor } from "@hal-c2/client-runtime/environment";
import { remoteHttpClientLayer } from "@hal-c2/client-runtime/rpc";
import * as Effect from "effect/Effect";
import * as NodeCrypto from "node:crypto";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import { buildTuiRuntime, makeTuiClient, type TuiClient } from "../../../src/connection.ts";
import { threadKey } from "../../../src/host/sidebarState.ts";
import { makeHttpSocketTicketMinter } from "../../../src/socketTicket.ts";
import { step } from "../../steps.ts";
import { startRealMc, type RealMc } from "../realMc.ts";
import { chooseRow, pageText, sectionState } from "../settingsWorld.ts";
import { boot, pressKey, settle, type World } from "../world.ts";

const FAKE_CLAUDE = NodePath.resolve(
  import.meta.dir,
  "../../../../server-ex/test/support/fake_claude.py",
);

interface ImportWorld extends World {
  mc: RealMc;
  real: TuiClient;
  /** The user's home as the MC sees it: the transcripts and the folders they ran in. */
  agentHome: string;
  /** The one session the retry and counting scenarios follow. */
  sessionId: string;
  /** The checkouts the worktree scenarios made. */
  repo: string;
  trees: string[];
  /** What the first import left, by thread id. */
  firstPaths: Record<string, string | null>;
}

// ── Fixtures ──────────────────────────────────────────────────────────────────

const now = () => Math.floor(Date.now() / 1000);

function mkdir(ctx: ImportWorld, path: string) {
  const full = NodePath.join(ctx.agentHome, path);
  NodeFS.mkdirSync(full, { recursive: true });
  return NodeFS.realpathSync(full);
}

function repository(ctx: ImportWorld, path: string) {
  const main = mkdir(ctx, path);
  const git = NodePath.join(main, ".git");
  NodeFS.mkdirSync(git);
  NodeFS.writeFileSync(NodePath.join(git, "config"), "[core]\n\tbare = false\n");
  NodeFS.writeFileSync(NodePath.join(git, "HEAD"), "ref: refs/heads/main\n");
  return main;
}

function linkedWorktree(ctx: ImportWorld, main: string, name: string, branch: string) {
  const tree = mkdir(ctx, `code/${name}`);
  const admin = NodePath.join(main, ".git/worktrees", name);
  NodeFS.mkdirSync(admin, { recursive: true });
  NodeFS.writeFileSync(NodePath.join(admin, "commondir"), "../..\n");
  NodeFS.writeFileSync(NodePath.join(admin, "HEAD"), `ref: refs/heads/${branch}\n`);
  NodeFS.writeFileSync(NodePath.join(admin, "gitdir"), `${tree}/.git\n`);
  NodeFS.writeFileSync(NodePath.join(tree, ".git"), `gitdir: ${admin}\n`);
  return tree;
}

const record = (role: "user" | "assistant", text: string) => ({
  type: role,
  timestamp: new Date().toISOString(),
  message: { role, content: text },
});

const lines = (records: ReadonlyArray<object>) =>
  records.map((each) => `${JSON.stringify(each)}\n`).join("");

let written = 0;
const transcripts = new Map<string, string>();

/** One Claude Code (or Codex) transcript of a session run in `cwd`, `age` seconds old. */
function session(
  ctx: ImportWorld,
  cwd: string,
  options: { age?: number; source?: "codex"; empty?: boolean } = {},
) {
  const id = NodeCrypto.randomUUID();
  const n = ++written;
  const codex = options.source === "codex";
  const file = NodePath.join(
    ctx.agentHome,
    codex ? ".codex/sessions/2026/09/20" : `.claude/projects/p${n}`,
    codex ? `rollout-${n}.jsonl` : `${id}.jsonl`,
  );
  const records = codex
    ? [
        { type: "session_meta", payload: { id, cwd, source: "cli" } },
        { type: "turn_context", payload: { model: "gpt-5.4" } },
      ]
    : [
        { type: "system", cwd, sessionId: id },
        ...(options.empty
          ? []
          : [record("user", "Fix the login bug"), record("assistant", "Fixed it.")]),
      ];
  NodeFS.mkdirSync(NodePath.dirname(file), { recursive: true });
  NodeFS.writeFileSync(file, lines(records));
  const at = now() - (options.age ?? 60);
  NodeFS.utimesSync(file, at, at);
  transcripts.set(id, file);
  return id;
}

// ── The MC ────────────────────────────────────────────────────────────────────

const elixir = (value: string) => `Base.decode64!("${Buffer.from(value).toString("base64")}")`;

interface ImportedThread {
  readonly id: string;
  readonly worktreePath: string | null;
  readonly branch: string | null;
  readonly texts: string[];
  /** What the import certified the transcript as, if it did. */
  readonly record: string | null;
  readonly cwds: string[];
}

/** Every imported thread the MC holds, by its stream. */
async function importedThreads(ctx: ImportWorld, sessionIds: ReadonlyArray<string>) {
  const ids = sessionIds.map((id) => elixir(`import:claudeAgent:${id}`)).join(", ");
  return (await ctx.mc.eval(`
    for id <- [${ids}],
        thread = HalC2.Streams.read(id, &HalC2.StreamState.get(&1, "thread"))[id],
        thread != nil do
      pt = HalC2.Orchestration.Entities.provider_thread_id("claudeAgent", id)
      %{
        id: id,
        worktreePath: thread["worktreePath"],
        branch: thread["branch"],
        texts:
          HalC2.Streams.read(id, &HalC2.StreamState.list(&1, "message"))
          |> Enum.sort_by(& &1["id"])
          |> Enum.map(& &1["text"]),
        record: (HalC2.Streams.get(id, "provider-thread", pt) || %{})["importedTranscript"],
        cwds:
          for(s <- HalC2.Streams.read(id, &HalC2.StreamState.list(&1, "provider-session")), do: s["cwd"])
      }
    end
  `)) as ImportedThread[];
}

/** The session's import saved its messages, but its completion was never recorded. */
async function uncertify(ctx: ImportWorld, sessionId: string) {
  await ctx.mc.eval(`
    id = ${elixir(`import:claudeAgent:${sessionId}`)}
    pt = HalC2.Orchestration.Entities.provider_thread_id("claudeAgent", id)
    current = HalC2.Streams.get(id, "provider-thread", pt)

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [
        {"provider-thread", pt, HalC2.Patch.diff(current, Map.delete(current, "importedTranscript"))}
      ])

    true
  `);
}

step("Claude Code and Codex transcripts exist on this machine", async (ctx: ImportWorld) => {
  const agentHome = NodeFS.realpathSync(
    NodeFS.mkdtempSync(NodePath.join(process.env.TMPDIR ?? NodeOS.tmpdir(), "tui-agents-")),
  );
  ctx.cleanups.push(() => NodeFS.rmSync(agentHome, { recursive: true, force: true }));
  ctx.agentHome = agentHome;

  const mc = await startRealMc({
    env: {
      CLAUDE_CONFIG_DIR: NodePath.join(agentHome, ".claude"),
      CODEX_HOME: NodePath.join(agentHome, ".codex"),
    },
  });
  ctx.mc = mc;
  ctx.cleanups.push(() => mc.stop());
  const argvLog = NodePath.join(mc.home, "claude-argv.jsonl");
  await mc.eval(`
    Application.put_env(:hal_c2, :agent_sessions_home, ${elixir(agentHome)})

    Application.put_env(:hal_c2, :claude_command, [
      "env",
      "FAKE_CLAUDE_ARGV_LOG=" <> ${elixir(argvLog)},
      "python3",
      "-u",
      ${elixir(FAKE_CLAUDE)}
    ])

    true
  `);

  const descriptor = await Effect.runPromise(
    fetchRemoteEnvironmentDescriptor({ httpBaseUrl: mc.origin }).pipe(
      Effect.provide(remoteHttpClientLayer(globalThis.fetch)),
    ),
  );
  const real = makeTuiClient(
    buildTuiRuntime({
      origin: mc.origin,
      bearerToken: mc.accessToken,
      mintSocketUrl: makeHttpSocketTicketMinter({
        origin: mc.origin,
        bearerToken: mc.accessToken,
      }),
      logPath: NodePath.join(mc.home, "client.log"),
      reconnectDelay: "10 millis",
      environmentId: descriptor.environmentId,
      orchestrationProtocolVersion: descriptor.orchestrationProtocolVersion,
    }),
    mc.origin,
  );
  ctx.cleanups.push(() => real.dispose());
  ctx.real = real;
  ctx.hostClient = real;
});

// ── The page ──────────────────────────────────────────────────────────────────

/** Settings, then `i`, as a user gets there; resolves once the scan answered. */
async function openImport(ctx: ImportWorld) {
  await boot(ctx);
  let unsubscribe = () => {};
  await new Promise<void>((resolve) => {
    unsubscribe = ctx.real.subscribeConnection((phase) => {
      if (phase === "connected") resolve();
    });
  });
  unsubscribe();
  await settle(ctx);
  ctx.host!.dispatch("settings.open");
  await settle(ctx);
  await pressKey(ctx, "i");
  await settle(ctx);
  expect(sectionState(ctx).id).toBe("agentImport");
}

/**
 * Waits for the threads to reach the thread list, as the user sees them before going on.
 * The MC writes a thread's row a moment after its import, and an import run before
 * that takes the session for a new one.
 */
async function listed(ctx: ImportWorld, sessionIds: ReadonlyArray<string>) {
  let unsubscribe = () => {};
  await new Promise<void>((resolve) => {
    unsubscribe = ctx.real.subscribeShell((shell) => {
      const ids = new Set<string>(shell.threads.map((thread) => thread.id));
      if (sessionIds.every((id) => ids.has(`import:claudeAgent:${id}`))) resolve();
    });
  });
  unsubscribe();
}

/** Back to a fresh list of what the machine has, after an import's summary. */
async function scanAgain(ctx: ImportWorld) {
  await chooseRow(ctx, "Scan again");
}

/** Tick the project (unless it already is) and import it. */
async function importProject(ctx: ImportWorld, title = "app") {
  expect(pageText(ctx)).toMatch(new RegExp(`\\[[x ]\\] ${title}\\b`));
  if (!pageText(ctx).includes(`[x] ${title}`)) await chooseRow(ctx, `[ ] ${title}`);
  await chooseRow(ctx, "Import 1 project");
  expect(pageText(ctx)).not.toContain("Importing");
}

// ── Retrying a partial import ─────────────────────────────────────────────────

async function partialImport(ctx: ImportWorld) {
  const app = mkdir(ctx, "code/app");
  ctx.sessionId = session(ctx, app);
  await openImport(ctx);
  await importProject(ctx);
  expect(pageText(ctx)).toContain("Imported 1 new thread.");
  await listed(ctx, [ctx.sessionId]);
  await uncertify(ctx, ctx.sessionId);
  expect((await importedThreads(ctx, [ctx.sessionId]))[0]?.record).toBeNull();
}

step(
  "a native session import saved its messages but failed before recording completion",
  partialImport,
);
step("an import saved its messages but failed before recording completion", partialImport);

step("the session gains messages and the user retries the import", async (ctx: ImportWorld) => {
  NodeFS.appendFileSync(
    transcripts.get(ctx.sessionId)!,
    lines([record("user", "Also add a test"), record("assistant", "Added one.")]),
  );
  await scanAgain(ctx);
  await importProject(ctx);
});

step("the changed session is skipped and remains unconfirmed", async (ctx: ImportWorld) => {
  expect(pageText(ctx)).toContain("1 session could not be imported.");
  expect(pageText(ctx)).not.toContain("Imported");
  expect(pageText(ctx)).not.toContain("already imported");
  const [thread] = await importedThreads(ctx, [ctx.sessionId]);
  expect(thread?.record).toBeNull();
  expect(thread?.texts).toEqual(["Fix the login bug", "Fixed it."]);
});

step("the user retries with identical message counts, roles and text", async (ctx: ImportWorld) => {
  await scanAgain(ctx);
  await importProject(ctx);
});

step("the session is marked imported and each message appears once", async (ctx: ImportWorld) => {
  expect(pageText(ctx)).toContain("Everything was already imported: 1 session.");
  expect(pageText(ctx)).not.toContain("could not be imported");
  const [thread] = await importedThreads(ctx, [ctx.sessionId]);
  const info = NodeFS.statSync(transcripts.get(ctx.sessionId)!);
  expect(thread?.record).toStartWith(`${info.size}:`);
  expect(thread?.texts).toEqual(["Fix the login bug", "Fixed it."]);
});

// ── Older sessions of worktrees ───────────────────────────────────────────────

const olderSessions = new WeakMap<object, { newer: string[]; older: string[] }>();

step(
  "the newest native sessions were imported from worktrees of the project",
  async (ctx: ImportWorld) => {
    ctx.repo = repository(ctx, "code/app");
    ctx.trees = ["app-a", "app-b"].map((name) =>
      linkedWorktree(ctx, ctx.repo, name, `feature-${name}`),
    );
    const newer = ctx.trees.map((tree, i) => session(ctx, tree, { age: 60 + i }));
    const older = [0, 1].map((i) => session(ctx, ctx.repo, { age: 3600 + i }));
    olderSessions.set(ctx.mc, { newer, older });
    await ctx.mc.eval("Application.put_env(:hal_c2, :agent_sessions_max_imports, 2)");
    await openImport(ctx);
    await importProject(ctx);
    expect(pageText(ctx)).toContain("Imported 2 new threads.");
    expect(pageText(ctx)).toContain("2 sessions could not be imported.");
    await listed(ctx, newer);
    ctx.firstPaths = Object.fromEntries(
      (await importedThreads(ctx, [...newer, ...older])).map((t) => [t.id, t.worktreePath]),
    );
    expect(Object.values(ctx.firstPaths).toSorted()).toEqual(ctx.trees.toSorted());
  },
);

step("the user imports another batch for the project", async (ctx: ImportWorld) => {
  await scanAgain(ctx);
  await importProject(ctx);
});

step(
  "older sessions are reached and the earlier imports keep their worktree directories",
  async (ctx: ImportWorld) => {
    expect(pageText(ctx)).toContain("Imported 2 new threads.");
    expect(pageText(ctx)).toContain("2 sessions were already imported.");
    expect(pageText(ctx)).not.toContain("could not be imported");
    const { newer, older } = olderSessions.get(ctx.mc)!;
    const threads = await importedThreads(ctx, [...newer, ...older]);
    expect(threads).toHaveLength(4);
    for (const thread of threads) {
      expect(thread.worktreePath).toBe(ctx.firstPaths[thread.id] ?? null);
    }
  },
);

// ── Resuming in a linked worktree ─────────────────────────────────────────────

step("the welcome count includes a session from a linked worktree", async (ctx: ImportWorld) => {
  ctx.repo = repository(ctx, "code/app");
  ctx.trees = [linkedWorktree(ctx, ctx.repo, "app-feature", "feature")];
  ctx.sessionId = session(ctx, ctx.trees[0]!);
  await openImport(ctx);
  expect(pageText(ctx)).toMatch(/\] app\b.*1 session · Claude Code/);
  expect(pageText(ctx)).toContain("0 of 1 selected");
});

step(
  "the user imports the repository's sessions and continues that thread",
  async (ctx: ImportWorld) => {
    await importProject(ctx);
    expect(pageText(ctx)).toContain("Imported 1 new thread.");
    const threadId = `import:claudeAgent:${ctx.sessionId}`;
    // The turn's end as the shell tells it.
    let unsubscribe = () => {};
    const ended = new Promise<string>((resolve) => {
      unsubscribe = ctx.real.subscribeShell((shell) => {
        const turn = shell.threads.find((t) => t.id === threadId)?.latestTurn;
        if (turn && turn.state !== "running") resolve(turn.state);
      });
    });
    ctx.host!.dispatch("thread.open", { key: threadKey(threadId) });
    // The thread's history comes over the socket; sending waits for it to show.
    while (!(await settle(ctx)).includes("Fixed it.")) {
      await new Promise((resolve) => setImmediate(resolve));
    }
    ctx.host!.dispatch("composer.focus");
    await ctx.app!.typeText("Now add a test");
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(await ended).toBe("completed");
    unsubscribe();
  },
);

step("the agent resumes in the linked worktree where the session ran", async (ctx: ImportWorld) => {
  const [thread] = await importedThreads(ctx, [ctx.sessionId]);
  expect(thread).toMatchObject({ worktreePath: ctx.trees[0], branch: "feature" });
  expect(thread!.texts).toContain("Now add a test");
  const starts = NodeFS.readFileSync(NodePath.join(ctx.mc.home, "claude-argv.jsonl"), "utf8")
    .trim()
    .split("\n")
    .map((line) => JSON.parse(line) as string[]);
  expect(starts).toHaveLength(1);
  const at = starts[0]!.indexOf("--resume");
  expect(starts[0]![at + 1]).toBe(ctx.sessionId);
  expect(thread!.cwds.length).toBeGreaterThan(0);
  expect(new Set(thread!.cwds)).toEqual(new Set([ctx.trees[0]!]));
});

// ── Counting ──────────────────────────────────────────────────────────────────

step(
  "one session was imported before and another has an existing thread needing repair",
  async (ctx: ImportWorld) => {
    const app = mkdir(ctx, "code/app");
    const sessions = [0, 1].map((i) => session(ctx, app, { age: 600 + i }));
    const repair = sessions[1];
    ctx.sessionId = repair!;
    await openImport(ctx);
    await importProject(ctx);
    expect(pageText(ctx)).toContain("Imported 2 new threads.");
    await listed(ctx, sessions);
    await uncertify(ctx, ctx.sessionId);
  },
);

step("the user imports both alongside one new session", async (ctx: ImportWorld) => {
  session(ctx, mkdir(ctx, "code/app"));
  await scanAgain(ctx);
  await importProject(ctx);
});

step("the import reports one new thread", (ctx: ImportWorld) => {
  expect(pageText(ctx)).toContain("Imported 1 new thread.");
  expect(pageText(ctx)).toContain("2 sessions were already imported.");
  expect(pageText(ctx)).not.toContain("could not be imported");
});

// ── Unused sessions ───────────────────────────────────────────────────────────

step(
  "a hundred recent transcripts contain only metadata and an older one contains a conversation",
  (ctx: ImportWorld) => {
    const app = mkdir(ctx, "code/app");
    for (let i = 0; i < 100; i += 1) session(ctx, app, { source: "codex", age: 60 + i });
    ctx.sessionId = session(ctx, app, { age: 24 * 3600 });
  },
);

step("the user imports the project's sessions", async (ctx: ImportWorld) => {
  await openImport(ctx);
  await importProject(ctx);
});

step("the conversation imports with no skipped or failed sessions", async (ctx: ImportWorld) => {
  expect(pageText(ctx)).toContain("Imported 1 new thread.");
  expect(pageText(ctx)).not.toContain("could not be imported");
  const [thread] = await importedThreads(ctx, [ctx.sessionId]);
  expect(thread?.texts).toEqual(["Fix the login bug", "Fixed it."]);
});
