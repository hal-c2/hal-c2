// navigation/welcome-wizard.feature, "One Welcome page": the page a new installation opens on,
// driven by keys. The fake MC has the machine's agents and their sessions; what a sign-in or
// an import changes there is told the way the MC tells it.
import { expect } from "bun:test";
import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";

import { memoryWelcome, type WelcomeStore } from "../../../src/host/welcomeSetting.ts";
import { step } from "../../steps.ts";
import { shell } from "../fakeClient.ts";
import {
  chooseRow,
  mc,
  pageText,
  paneText,
  sectionState,
  selectRow,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { statusText } from "../threadUi.ts";
import { boot, pressKey, settle, useClient } from "../world.ts";
import { runPaletteCommand } from "./controls.steps.ts";

interface WelcomeWorld extends SettingsWorld {
  welcome?: WelcomeStore;
  /** The MC's provider entries, as its next answer or push tells them. */
  providers?: Array<Record<string, unknown>>;
}

const agent = (driver: string, over: Record<string, unknown> = {}) => ({
  instanceId: driver,
  driver,
  enabled: true,
  installed: true,
  status: "ready",
  auth: { status: "authenticated" },
  models: [],
  ...over,
});
const missing = (driver: string) =>
  agent(driver, { installed: false, status: "error", auth: { status: "unknown" } });
const signedOut = { status: "error", auth: { status: "unauthenticated" } };

/** What the MC lists of the agents it always lists, when none of them is installed. */
const NOT_INSTALLED = ["antigravity", "claudeAgent", "codex"].map(missing);

/** An installation nobody used yet, on a computer with these agents. */
function fresh(ctx: WelcomeWorld, providers: Array<Record<string, unknown>>): void {
  const fake = ctx.fake ?? useClient(ctx);
  ctx.welcome = memoryWelcome();
  ctx.hostOptions = { ...ctx.hostOptions, welcome: ctx.welcome };
  ctx.providers = providers;
  fake.override("getServerConfig", (async () => ({
    settings: DEFAULT_SERVER_SETTINGS,
    providers: ctx.providers,
    cwd: "/home/user",
    environment: {
      environmentId: "env-local",
      label: "desk",
      serverVersion: "1.4.0",
      platform: { os: "linux", arch: "x64" },
      capabilities: {},
    },
  })) as never);
  mc(ctx).on("server.refreshProviders", () => ({ providers: ctx.providers }));
  mc(ctx).on("agentSessions.scan", () => ({ candidates: [], truncated: false }));
}

async function open(ctx: WelcomeWorld): Promise<void> {
  await boot(ctx);
  await settle(ctx);
  // Nothing yet says whether this workspace holds work.
  expect(sectionState(ctx).open).toBe(false);
  ctx.fake!.emitConnection("connected");
  await settle(ctx);
  expect(sectionState(ctx).open).toBe(false);
  ctx.fake!.emitShell(shell([], []));
  await settle(ctx);
}

const onWelcome = (ctx: WelcomeWorld) => {
  expect(sectionState(ctx).id).toBe("welcome");
  expect(ctx.host!.state.get("mode")).toBe("section");
};

const lineOf = (ctx: WelcomeWorld, label: string): string => {
  const line = sectionState(ctx).lines.find((each) => each.includes(label));
  if (line === undefined) throw new Error(`no "${label}" on the page:\n${pageText(ctx)}`);
  return line.trim().replace(/\s+/g, " ");
};

// ── The agents ────────────────────────────────────────────────────────────────

step(
  "a fresh installation where Codex is signed in, Claude needs a sign-in and Cursor needs an update",
  (ctx: WelcomeWorld) =>
    fresh(ctx, [
      missing("antigravity"),
      agent("codex"),
      agent("claudeAgent", signedOut),
      agent("cursor", {
        versionAdvisory: {
          status: "behind_latest",
          currentVersion: "1.0.0",
          latestVersion: "1.1.0",
          canUpdate: true,
        },
      }),
    ]),
);

step("a fresh installation with no agent installed", (ctx: WelcomeWorld) =>
  fresh(ctx, NOT_INSTALLED),
);

step("the user opens HAL-C2", open);

step(
  "the Welcome page lists Codex as {string}, Claude with {string} and Cursor with {string}",
  async (ctx: WelcomeWorld, ready: string, signIn: string, update: string) => {
    onWelcome(ctx);
    expect(lineOf(ctx, "Codex")).toBe(`Codex ${ready}`);
    expect(lineOf(ctx, "Claude")).toBe(`Claude ${signIn}`);
    expect(lineOf(ctx, "Cursor")).toBe(`Cursor 1.0.0 → 1.1.0 · ${update}`);
    // As drawn, too, and not only as the host words it.
    const drawn = await paneText(ctx);
    for (const word of [ready, signIn, update]) expect(drawn).toContain(word);
  },
);

step("no step about connecting other computers is shown", (ctx: WelcomeWorld) => {
  const text = pageText(ctx);
  expect(text).not.toMatch(/computers|pair|connect|another machine|\bNext\b|\bstep \d/i);
  // One page: the agents and the projects, and the two ways on from it.
  expect(sectionState(ctx).lines.filter((line) => /^(Agents on|Your )/.test(line.trim()))).toEqual([
    expect.stringContaining("Agents on desk"),
    expect.stringContaining("Your projects"),
  ]);
});

step("the Welcome page is open", async (ctx: WelcomeWorld) => {
  fresh(ctx, [missing("antigravity"), agent("codex"), missing("claudeAgent")]);
  await open(ctx);
  onWelcome(ctx);
});

step('the user chooses "Add more agents"', async (ctx: WelcomeWorld) => {
  await chooseRow(ctx, "Add more agents");
});

/** The rows between "Add more agents" and "Check again", in order. */
const offered = (ctx: WelcomeWorld): string[] => {
  const lines = sectionState(ctx).lines.map((line) => line.trim());
  const from = lines.findIndex((line) => line.includes("Add more agents"));
  const to = lines.findIndex((line) => line.startsWith("Check again"));
  expect(from).toBeGreaterThan(-1);
  expect(to).toBeGreaterThan(from);
  return lines.slice(from + 1, to).map((line) => line.split(/\s{2,}/)[0]!);
};

step(
  "every agent not found on this computer is listed A to Z with the ACP Registry",
  (ctx: WelcomeWorld) => {
    // Codex is the one this computer has.
    expect(offered(ctx)).toEqual([
      "ACP Registry",
      "Antigravity",
      "Claude",
      "Cursor",
      "Grok",
      "Muse Code",
      "OpenCode",
      "Pi",
    ]);
  },
);

step("no agent is featured above the others", (ctx: WelcomeWorld) => {
  const agents = offered(ctx).slice(1);
  expect(agents).toEqual(agents.toSorted((a, b) => a.localeCompare(b)));
  expect(new Set(agents).size).toBe(agents.length);
  expect(pageText(ctx)).not.toMatch(/recommended|popular|featured/i);
});

step("the Welcome page already lists the agents the user can add", (ctx: WelcomeWorld) => {
  onWelcome(ctx);
  expect(offered(ctx)).toEqual([
    "ACP Registry",
    "Antigravity",
    "Claude",
    "Codex",
    "Cursor",
    "Grok",
    "Muse Code",
    "OpenCode",
    "Pi",
  ]);
  expect(lineOf(ctx, "Claude")).toBe("Claude Install");
});

// ── Start ─────────────────────────────────────────────────────────────────────

step("the Welcome page is open and no agent is ready yet", async (ctx: WelcomeWorld) => {
  fresh(ctx, [missing("antigravity"), missing("codex"), agent("claudeAgent", signedOut)]);
  await open(ctx);
  onWelcome(ctx);
});

const WAITS = "Start waits for one ready agent";
const startLine = (ctx: WelcomeWorld) =>
  sectionState(ctx)
    .lines.map((line) => line.trim().replace(/\s+/g, " "))
    .filter((line) => line === "Start" || line === WAITS);

step("Start is not available", async (ctx: WelcomeWorld) => {
  expect(startLine(ctx)).toEqual([WAITS]);
  expect(lineOf(ctx, "Start without an agent")).toBe("Start without an agent");
  // Choosing it anyway does nothing.
  await chooseRow(ctx, "waits for one ready agent");
  onWelcome(ctx);
  expect(ctx.welcome!.isFresh()).toBe(true);
});

step("the user signs in to Claude from the page", async (ctx: WelcomeWorld) => {
  await chooseRow(ctx, "Claude");
  // The command runs in a terminal of HAL-C2, with the account's own environment.
  const [terminal] = [...ctx.fake!.terminals.values()];
  expect(terminal?.attach).toMatchObject({ cwd: "/home/user", providerInstanceId: "claudeAgent" });
  expect(terminal!.writes.join("")).toContain("claude auth login && exit");
  expect(startLine(ctx)).toEqual([WAITS]);
  // The user signs in, and the shell leaves.
  const { threadId, terminalId } = terminal!;
  ctx.fake!.emitTerminalMetadata({
    type: "upsert",
    terminal: { threadId, terminalId, status: "running" },
  } as never);
  ctx.providers = [missing("antigravity"), missing("codex"), agent("claudeAgent")];
  ctx.fake!.emitTerminalMetadata({ type: "remove", threadId, terminalId } as never);
  await settle(ctx);
});

step("Start is available", async (ctx: WelcomeWorld) => {
  onWelcome(ctx);
  expect(lineOf(ctx, "Claude")).toBe("Claude Ready");
  expect(startLine(ctx)).toEqual(["Start"]);
});

step(
  "{string} was available all along",
  // Its row was there while nothing was ready ("Start is not available" saw it); it works.
  async (ctx: WelcomeWorld, label: string) => {
    ctx.fake!.settings.emitProviders([missing("codex"), agent("claudeAgent", signedOut)]);
    await settle(ctx);
    expect(startLine(ctx)).toEqual([WAITS]);
    await chooseRow(ctx, label);
    expect(sectionState(ctx).open).toBe(false);
    expect(ctx.welcome!.isFresh()).toBe(false);
  },
);

// ── The projects ──────────────────────────────────────────────────────────────

const recently = () => new Date(Date.now() - 86_400_000).toISOString();
const RECENT = [
  { path: "/work/site", title: "site", sources: ["claudeAgent"], threadCount: 3 },
  { path: "/work/api", title: "api", sources: ["codex"], threadCount: 4 },
  { path: "/work/bot", title: "bot", sources: ["pi"], threadCount: 5 },
];

step("Claude Code, Codex and Pi have recent projects on this computer", (ctx: WelcomeWorld) => {
  fresh(ctx, [agent("claudeAgent"), agent("codex"), agent("pi")]);
  mc(ctx).on("agentSessions.scan", () => ({
    candidates: [
      ...RECENT.map((each) => ({
        ...each,
        lastActiveAt: recently(),
        git: { branch: "main" },
      })),
      // Not recent, so the checkbox leaves it out and "Review all" has it.
      {
        path: "/work/old",
        title: "old",
        sources: ["codex"],
        threadCount: 9,
        lastActiveAt: "2020-01-01T00:00:00Z",
        git: { branch: "main" },
      },
    ],
    truncated: false,
  }));
  mc(ctx).on("projects.mutate", () => ({}));
  mc(ctx).on("agentSessions.import", (payload) => {
    const found = RECENT.find(({ path }) => path === payload.expectedWorkspaceRoot)!;
    return { importedCount: found.threadCount, createdCount: found.threadCount, skippedCount: 0 };
  });
});

const imported = (ctx: WelcomeWorld) =>
  mc(ctx)
    .callsTo("agentSessions.import")
    .map((call) => call.payload as { projectId: string; expectedWorkspaceRoot: string });

step("the user leaves {string} checked and starts", async (ctx: WelcomeWorld, checkbox: string) => {
  await open(ctx);
  onWelcome(ctx);
  expect(pageText(ctx)).toContain(`[x] ${checkbox}`);
  await selectRow(ctx, checkbox);
  expect(imported(ctx)).toEqual([]);
  // "Start", not "Start without an agent" below it.
  for (let guard = 0; sectionState(ctx).selectedId !== "start" && guard < 20; guard += 1) {
    await pressKey(ctx, "Down");
    await settle(ctx);
  }
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(sectionState(ctx).open).toBe(false);
});

step("those projects and their threads are imported", (ctx: WelcomeWorld) => {
  const created = new Map(
    mc(ctx)
      .callsTo("projects.mutate")
      .map(({ payload }) => {
        const made = payload as { type: string; projectId: string; workspaceRoot: string };
        expect(made.type).toBe("project.create");
        return [made.workspaceRoot, made.projectId] as const;
      }),
  );
  expect([...created.keys()]).toEqual(RECENT.map(({ path }) => path));
  expect(imported(ctx)).toEqual(
    RECENT.map(({ path }) => ({ projectId: created.get(path)!, expectedWorkspaceRoot: path })),
  );
  // Told where the user went on to.
  expect(statusText(ctx)).toBe("Imported 12 new threads from 3 projects.");
});

step(
  "{string} lets the user pick from everything found instead",
  async (ctx: WelcomeWorld, label: string) => {
    await runPaletteCommand(ctx, "Welcome page");
    onWelcome(ctx);
    await chooseRow(ctx, label);
    expect(sectionState(ctx).id).toBe("agentImport");
    // The import is over; what this computer has is read anew.
    await chooseRow(ctx, "Scan again");
    for (const title of [...RECENT.map((each) => each.title), "old"]) {
      expect(pageText(ctx)).toMatch(new RegExp(`\\[[x ]\\] ${title}\\b`));
    }
    await chooseRow(ctx, "[ ] old");
    expect(pageText(ctx)).toContain("[x] old");
    await chooseRow(ctx, "[x] site");
    expect(pageText(ctx)).toContain("Import 3 projects");
    // Back to the page it was opened from.
    await pressKey(ctx, "Escape");
    await settle(ctx);
    onWelcome(ctx);
  },
);

// ── Again ─────────────────────────────────────────────────────────────────────

step("the user finished first run", async (ctx: WelcomeWorld) => {
  fresh(ctx, [agent("codex"), agent("claudeAgent", signedOut), missing("antigravity")]);
  ctx.welcome!.markDone();
  await open(ctx);
  expect(sectionState(ctx).open).toBe(false);
});

step("the user opens the Welcome page from Settings, About", async (ctx: WelcomeWorld) => {
  await runPaletteCommand(ctx, "Updates");
  expect(sectionState(ctx).id).toBe("updates");
  expect(sectionState(ctx).lines.map((line) => line.trim())).toContain("About");
  await chooseRow(ctx, "Welcome page");
});

step("the Welcome page is shown with this computer's agents", (ctx: WelcomeWorld) => {
  onWelcome(ctx);
  expect(pageText(ctx)).toContain("Agents on desk");
  expect(lineOf(ctx, "Codex")).toBe("Codex Ready");
  expect(lineOf(ctx, "Claude")).toBe("Claude Sign in");
});
