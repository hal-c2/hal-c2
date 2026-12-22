// Steps for the idle compaction scenarios of providers/claude.feature (@shared): the
// user picks when idle Claude threads compact (Settings' "Compact idle Claude threads"
// page, and a Claude instance's own choice on Providers), and the timeline shows what
// the MC then does. The fake MC below decides as `HalC2.Claude.IdleCompaction` does,
// from the settings document the terminal wrote, so a picker that saves nothing fails.
import { expect } from "bun:test";
import * as DateTime from "effect/DateTime";

import { threadKey } from "../../../src/host/sidebarState.ts";
import { step } from "../../steps.ts";
import { PROVIDERS, shell, thread as baseThread } from "../fakeClient.ts";
import {
  chooseRow,
  documentOf,
  fixture,
  pageText,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { clickText, hostState, openThread, plain, timelineText } from "../threadWorld.ts";
import {
  addItem,
  lastOf,
  linesOf,
  NOW_MS,
  setThread,
  settleRun,
  startRun,
  sync,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { findObject, pressKey, settle, snapshot } from "../world.ts";
import { runPaletteCommand } from "./controls.steps.ts";

type IdleWorld = TurnWorld &
  SettingsWorld & {
    /** Each instance's thread, by the name the scenario gives the instance. */
    idleThreads?: Map<
      string,
      { thread: NonNullable<TurnWorld["thread"]>; turns: NonNullable<TurnWorld["turns"]> }
    >;
  };

const words = (text: string) => text.replace(/\s+/g, " ");

/** The scenario's words for the three choices, as the settings document stores them. */
const MODE: Record<string, string> = {
  "When you return": "onReturn",
  "Before the cache expires": "beforeCacheExpires",
  Never: "off",
};

// The MC's rule (IdleCompaction.global/1 and mode/2): an instance's own choice, else
// the global one, else the old on/off switch, else "When you return".
const globalMode = (settings: Record<string, any>): string =>
  settings.idleCompaction ??
  (settings.compactIdleThreads === true ? "beforeCacheExpires" : "onReturn");
const modeOf = (settings: Record<string, any>, instanceId: string): string => {
  const own = settings.providerInstances?.[instanceId]?.config?.idleCompaction;
  return own && own !== "default" ? own : globalMode(settings);
};

const INSTANCE_FIELD = {
  key: "idleCompaction",
  label: "Compact idle threads",
  type: "choice",
  description:
    "Overrides the global Compact idle Claude threads setting for this instance: when a long idle thread compacts its history, so the next message costs less.",
  default: "default",
  options: [
    { value: "default", label: "Use the global setting" },
    { value: "onReturn", label: "When you return" },
    { value: "beforeCacheExpires", label: "Before the cache expires (beta)" },
    { value: "off", label: "Never" },
  ],
  order: 4,
};
const instanceId = (name: string) => `claude-${name.toLowerCase()}`;
const NAMES = ["Work", "Personal"];

/** The terminal connected to an MC whose settings read as it serves them (both keys present). */
async function connectedWithThread(ctx: IdleWorld): Promise<void> {
  if (!ctx.app) await openThread(ctx, undefined, { providers: PROVIDERS });
  const document = documentOf(ctx);
  document.settings = {
    idleCompaction: "onReturn",
    compactIdleThreads: false,
    ...document.settings,
  };
  fixture(ctx);
}

const closeSettings = async (ctx: IdleWorld) => {
  for (
    let guard = 0;
    guard < 4 && ["section", "settings"].includes(ctx.host!.state.get("mode") as string);
    guard += 1
  ) {
    await pressKey(ctx, "Escape");
    await settle(ctx);
  }
};

step("idle Claude threads are set to compact {string}", async (ctx: IdleWorld, when: string) => {
  await connectedWithThread(ctx);
  await runPaletteCommand(ctx, "Compact idle Claude threads");
  expect(sectionState(ctx).id).toBe("idleCompaction");
  const row = "Compact idle Claude threads";
  for (let guard = 0; guard < 3 && !words(pageText(ctx)).includes(`${row} ${when}`); guard += 1) {
    await chooseRow(ctx, row);
  }
  expect(words(pageText(ctx))).toContain(`${row} ${when}`);
  expect(pageText(ctx)).toContain("overrides this");
  expect(documentOf(ctx).settings.idleCompaction).toBe(MODE[when]);
  await closeSettings(ctx);
});

// --- compacted before the cache expires ----------------------------------------------------

const contextUsed = async (ctx: IdleWorld, usedTokens: number) => {
  const fixture = await turns(ctx);
  fixture.thread = { ...fixture.thread, activeProviderThreadId: "provider-thread-1" };
  fixture.providerThreads = [
    {
      id: "provider-thread-1",
      driver: "claudeAgent",
      providerInstanceId: "claudeAgent",
      providerSessionId: null,
      nativeThreadRef: null,
      status: "idle",
      contextUsage: { usedTokens, maxTokens: 200_000 },
      createdAt: DateTime.makeUnsafe(new Date(NOW_MS - 3_600_000)),
      updatedAt: DateTime.makeUnsafe(new Date(NOW_MS)),
    },
  ];
  await sync(ctx);
};

step(
  "a Claude thread finished a turn and Claude reported its prompt cache lasts an hour",
  async (ctx: IdleWorld) => {
    await setThread(ctx, {
      modelSelection: { instanceId: "claudeAgent", model: "claude-opus-5-5" },
    });
    await startRun(ctx, 3_600);
    await addItem(ctx, "assistant_message", { text: "Tax is added to the cart." });
    await settleRun(ctx, "completed", 60);
    await contextUsed(ctx, 140_000);
    // The hour Claude reported is the MC's to time; the scenario's 58 minutes fall inside it.
    expect(plain(hostState(ctx, "timeline").context)).toContain("140k/200k");
  },
);

// The MC compacts a thread idle for 58 minutes of an hour's cache only when set to
// "Before the cache expires": it sends "/compact" as HAL-C2, and the summary is what is left.
step("the thread has been idle for 58 minutes", async (ctx: IdleWorld) => {
  if (globalMode(documentOf(ctx).settings) !== "beforeCacheExpires") return;
  const fixture = await turns(ctx);
  const run = await startRun(ctx);
  const message = fixture.messages.find((entry) => entry.runId === run)!;
  Object.assign(message, { text: "/compact", createdBy: "system", creationSource: "server" });
  await addItem(ctx, "compaction", { driver: "claudeAgent" });
  await settleRun(ctx, "completed", 20);
  await contextUsed(ctx, 1_500);
});

step("the thread is compacted with a message sent by HAL-C2", async (ctx: IdleWorld) => {
  const lines = timelineText(ctx);
  const compact = lines.indexOf("/compact");
  expect(compact, lines.join("\n")).toBeGreaterThanOrEqual(0);
  expect(lines.slice(0, compact)).toContain("↩ from HAL-C2");
  // The settled turn folds its work; opening the fold shows the compaction.
  const fold = linesOf(lastOf(ctx, "fold"))[0]!;
  if (fold.startsWith("▸ ")) await clickText(ctx, fold.slice(2));
  const screen = await snapshot(ctx);
  expect(screen).toContain("↩ from HAL-C2");
  expect(screen).toContain("Context compacted");
});

step("the user's next message only reprocesses the summary", async (ctx: IdleWorld) => {
  const reading = plain(hostState(ctx, "timeline").context);
  const used = /([\d.]+)(k?)\/200k/.exec(reading);
  expect(used, reading).not.toBeNull();
  expect(Number(used![1]) * (used![2] === "k" ? 1000 : 1)).toBeLessThan(2_000);
});

// --- an instance's own choice ---------------------------------------------------------------

/** Two Claude instances on the MC, each declaring its idle compaction field. */
function withInstances(ctx: IdleWorld): void {
  const document = documentOf(ctx);
  if (document.settings.providerInstances?.[instanceId("Work")]) return;
  document.settings = {
    ...document.settings,
    providerInstances: Object.fromEntries(
      NAMES.map((name) => [
        instanceId(name),
        { driver: "claudeAgent", enabled: true, displayName: `Claude (${name})`, config: {} },
      ]),
    ),
  };
  const providers = NAMES.map((name) => ({
    instanceId: instanceId(name),
    driver: "claudeAgent",
    displayName: `Claude (${name})`,
    enabled: true,
    instanceSettings: [INSTANCE_FIELD],
  }));
  ctx.fake!.override("getServerConfig", (async () => ({
    settings: {},
    providers,
    environment: {
      environmentId: "env-local",
      label: "This machine",
      serverVersion: "1.4.0",
      capabilities: {},
    },
  })) as never);
}

async function openInstance(ctx: IdleWorld, name: string): Promise<void> {
  await connectedWithThread(ctx);
  withInstances(ctx);
  await runPaletteCommand(ctx, "Providers");
  expect(sectionState(ctx).id).toBe("providers");
  await chooseRow(ctx, `Claude (${name})`);
  expect(pageText(ctx)).toContain(`Claude (${name})`);
}

step(
  "the Claude instance {string} is set to compact idle threads {string}",
  async (ctx: IdleWorld, name: string, when: string) => {
    await openInstance(ctx, name);
    const row = "Compact idle threads";
    for (let guard = 0; guard < 4 && !words(pageText(ctx)).includes(`${row} ${when}`); guard += 1) {
      await chooseRow(ctx, row);
    }
    expect(words(pageText(ctx))).toContain(`${row} ${when}`);
    expect(documentOf(ctx).settings.providerInstances[instanceId(name)].config.idleCompaction).toBe(
      MODE[when],
    );
    await closeSettings(ctx);
  },
);

step("the Claude instance {string} uses the default", async (ctx: IdleWorld, name: string) => {
  await openInstance(ctx, name);
  const text = words(pageText(ctx));
  expect(text).toContain("Compact idle threads Use the global setting");
  expect(text).toContain("Overrides the global Compact idle Claude threads setting");
  expect(documentOf(ctx).settings.providerInstances[instanceId(name)].config.idleCompaction).toBe(
    undefined,
  );
  await closeSettings(ctx);
});

// A thread on each instance is resumed with a long, old conversation: Claude asks whether to
// compact first, which the MC answers "continue" for an instance set never to compact.
step("long idle threads on each instance are resumed", async (ctx: IdleWorld) => {
  const settings = documentOf(ctx).settings;
  const saved = (ctx.idleThreads ??= new Map());
  for (const [index, name] of NAMES.entries()) {
    ctx.thread = { ...baseThread(), id: `t${index + 1}`, title: name } as NonNullable<
      TurnWorld["thread"]
    >;
    delete ctx.turns;
    await setThread(ctx, {
      modelSelection: { instanceId: instanceId(name), model: "claude-opus-5-5" },
    });
    await startRun(ctx, 60);
    if (modeOf(settings, instanceId(name)) === "off") {
      await addItem(ctx, "assistant_message", { text: "resume continue" });
      await settleRun(ctx, "completed", 10);
    } else {
      await addItem(ctx, "user_input_request", {
        requestId: `resume-${index + 1}`,
        status: "waiting",
        questions: [
          {
            id: "resume",
            header: "Resume",
            question: "Compact this idle conversation?",
            options: ["Compact", "Continue"].map((label) => ({ label, description: label })),
          },
        ],
      });
    }
    saved.set(name, { thread: ctx.thread!, turns: ctx.turns! });
  }
  ctx.fake!.emitShell(
    shell(
      NAMES.map((name, index) => ({
        id: `t${index + 1}`,
        projectId: baseThread().projectId,
        title: name,
        updatedAt: "2026-07-13T00:00:00.000Z",
        session: { status: "idle" },
        latestTurn: null,
      })) as never,
    ),
  );
  await settle(ctx);
});

async function showThread(ctx: IdleWorld, name: string): Promise<void> {
  const shown = ctx.idleThreads!.get(name)!;
  ctx.thread = shown.thread;
  ctx.turns = shown.turns;
  ctx.host!.dispatch("thread.open", { key: threadKey(shown.thread.id) });
  await settle(ctx);
  await sync(ctx);
  expect(plain(hostState(ctx, "timeline").header?.text)).toContain(name);
}

step("the {string} thread is not offered compaction", async (ctx: IdleWorld, name: string) => {
  await showThread(ctx, name);
  expect(timelineText(ctx)).toContain("resume continue");
  expect(hostState(ctx, "mode")).not.toBe("userInput");
  expect(await snapshot(ctx)).not.toContain("Compact this idle conversation?");
});

step(
  "the {string} thread is offered compaction on the next send",
  async (ctx: IdleWorld, name: string) => {
    await showThread(ctx, name);
    expect(hostState(ctx, "mode")).toBe("userInput");
    expect(findObject(ctx, "pendingUserInput").get("visible")).toBe(true);
    expect(await snapshot(ctx)).toContain("Compact this idle conversation?");
  },
);
