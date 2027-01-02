// providers/antigravity.feature (@shared): Settings → Providers' page of an Antigravity
// instance, its access by API key and its runtime, and an edit's approval in the conversation.
import { expect } from "bun:test";

import type { ServerProvider } from "@hal-c2/contracts";

import { effortReadout, flattenModelOptions } from "../../../src/models.ts";
import { step } from "../../steps.ts";
import {
  chooseRow,
  fixture,
  mc,
  openSection,
  pageText,
  paneWords,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { PROVIDERS, thread } from "../fakeClient.ts";
import { contextMenu } from "../threadUi.ts";
import { hostState, plain, shownText } from "../threadWorld.ts";
import { addFileChange, addItem, itemsOf, startRun, type TurnWorld } from "../turnWorld.ts";
import { findObject, pressKey, settle, snapshot, typeText, type World } from "../world.ts";
import { callsTo, composer } from "./composer.steps.ts";
import {
  chooseInPicker,
  openModelPicker,
  restartClient,
  runPaletteCommand,
  select,
  type ControlsWorld,
} from "./controls.steps.ts";

const METHODS: Record<string, string> = {
  "Gemini API key": "gemini-api-key",
  "Agent Platform": "agent-platform",
};
const page = (ctx: SettingsWorld) => pageText(ctx).replace(/\s+/g, " ");
const row = (ctx: SettingsWorld, id: string) =>
  sectionState(ctx).rows.find((candidate) => candidate.id === id)?.text;

/** An Antigravity instance as the MC's entry gives it, before its account is known. */
const instance = (fields: object = {}) => ({
  instanceId: "antigravity",
  driver: "antigravity",
  displayName: "Antigravity",
  enabled: true,
  installed: true,
  setup: { canAuthenticate: true, canInstall: true },
  models: [],
  ...fields,
});

step("Antigravity is enabled on that environment", (ctx: SettingsWorld) => {
  fixture(ctx).local.providers = [instance()];
});

// --- access by an API key -------------------------------------------------------------------

/** The instance's entry in the MC's words for access by `method` (`HalC2.Acp.Antigravity`). */
function usesKey(ctx: SettingsWorld, method: string) {
  const entry = instance({
    status: "warning",
    message: `Antigravity is installed. Connect with ${method} to load models.`,
    auth: { status: "unknown", type: METHODS[method], label: method },
  }) as Record<string, unknown>;
  fixture(ctx).local.providers = [entry];
  let tell: (state: never) => void = () => {};
  mc(ctx).providerAuth = (_instanceId, onState) => {
    tell = onState;
    return () => {};
  };
  mc(ctx).on("provider.auth.start", () => {
    Object.assign(entry, {
      status: "ready",
      auth: { ...(entry.auth as object), status: "authenticated" },
    });
    delete entry.message;
    tell({ phase: "succeeded", message: "Connected to Antigravity." } as never);
    return { flowId: "flow-1" };
  });
  mc(ctx).on("provider.auth.logout", () => {
    Object.assign(entry, {
      status: "warning",
      message: `Connect with ${method} to use Antigravity and load models.`,
      auth: { ...(entry.auth as object), status: "unauthenticated" },
    });
    return {};
  });
}

step(
  /^the Antigravity instance uses (Gemini API key|Agent Platform) and has not connected yet$/,
  usesKey,
);
step("the Antigravity instance uses a Gemini API key", (ctx: SettingsWorld) =>
  usesKey(ctx, "Gemini API key"),
);

async function openSetup(ctx: SettingsWorld) {
  await openSection(ctx, "providers");
  await chooseRow(ctx, "Antigravity");
}
step("the user opens its setup", openSetup);

/** The setup names `method` as the way in and has a "Connect", with no word of Google. */
async function offersConnect(ctx: SettingsWorld, method: string) {
  expect(page(ctx)).toMatch(new RegExp(`Connect with ${method} to (use Antigravity|load models)`));
  expect(row(ctx, "connect-antigravity")).toMatch(new RegExp(`Connect +with ${method}`));
  expect(await paneWords(ctx)).toContain(`Connect with ${method}`);
  for (const words of ["Google", "Sign in"]) expect(page(ctx)).not.toContain(words);
}

step(
  /^it describes access by (Gemini API key|Agent Platform) and offers "Connect"$/,
  async (ctx: SettingsWorld, method: string) => {
    await offersConnect(ctx, method);
    await chooseRow(ctx, "Connect");
    expect(
      mc(ctx)
        .callsTo("provider.auth.start")
        .map(({ payload }) => payload),
    ).toEqual([{ instanceId: "antigravity" }]);
  },
);

step('it does not mention Google account access or offer "Sign in"', async (ctx: SettingsWorld) => {
  await chooseRow(ctx, "Sign out");
  await pressKey(ctx, "y");
  await settle(ctx);
  // As before it connected (`offersConnect`), once it is signed out again.
  for (const words of ["Google", "Sign in"]) expect(page(ctx)).not.toContain(words);
  expect(row(ctx, "connect-antigravity")).toContain("Connect");
});

step("its authentication is cleared", async (ctx: SettingsWorld) => {
  await openSetup(ctx);
  await chooseRow(ctx, "Connect");
  expect(row(ctx, "connect-antigravity")).toBeUndefined();
  await chooseRow(ctx, "Sign out");
  expect(mc(ctx).callsTo("provider.auth.logout")).toEqual([]);
  await pressKey(ctx, "y");
  await settle(ctx);
  expect(mc(ctx).callsTo("provider.auth.logout")).toHaveLength(1);
});

step('it still describes access by Gemini API key and offers "Connect"', (ctx: SettingsWorld) =>
  offersConnect(ctx, "Gemini API key"),
);

// --- the runtime ----------------------------------------------------------------------------

step(
  "the MC has not yet reported whether the Antigravity runtime is installed",
  (ctx: SettingsWorld) => {
    fixture(ctx).local.providers = [instance({ installed: false })];
    // Followed, and nothing said of it yet.
    mc(ctx).providerInstall = () => () => {};
    mc(ctx).on("provider.install.start", () => ({}));
  },
);

step("the user opens Antigravity's provider settings", openSetup);

step("the runtime reads {string}", async (ctx: SettingsWorld, words: string) => {
  expect(row(ctx, "runtime-install")).toContain(words);
  expect(await paneWords(ctx)).toContain(words);
  expect(page(ctx)).not.toContain("not installed");
});

step("the user can install the runtime", async (ctx: SettingsWorld) => {
  await chooseRow(ctx, "Install the runtime");
  expect(
    mc(ctx)
      .callsTo("provider.install.start")
      .map(({ payload }) => payload),
  ).toEqual([{ instanceId: "antigravity" }]);
});

// --- an edit's approval ---------------------------------------------------------------------

/** The call of an edit and its approval, as the MC sends them; `placed` with its counts and diff. */
async function askToEdit(ctx: TurnWorld, file: string, placed: boolean) {
  await startRun(ctx);
  const change = { id: "edit", fileName: file, status: "waiting" };
  if (placed) await addFileChange(ctx, "-const fee = 1;\n+const fee = 2;", change);
  else await addItem(ctx, "file_change", change);
  await addItem(ctx, "approval_request", {
    id: "asked",
    status: "waiting",
    requestId: "request-1",
    requestKind: "file-change",
    prompt: `Edit ${file}`,
  });
}

step(
  "Antigravity asks to edit {string} with text that matches no whole lines of the file",
  (ctx: TurnWorld, file: string) => askToEdit(ctx, file, false),
);

step("the approval is shown", async (ctx: TurnWorld) => {
  expect(hostState(ctx, "approvals").title).toBe("File change approval");
  expect(await snapshot(ctx)).toContain("Edit src/cart.ts");
});

step("it shows no inline preview of the edit", async (ctx: TurnWorld) => {
  const rows = itemsOf(ctx, "work").flatMap((item) => item.lines);
  expect(rows.length).toBeGreaterThan(0);
  expect(rows.map((row) => row.action)).not.toContain("diff.item");
  expect(rows.map((row) => plain(row.text)).join("\n")).not.toMatch(/[+-]\d/);
});

// --- thinking levels ------------------------------------------------------------------------

/** What Antigravity reports for each model: its own levels, and the one it is on by default. */
const LEVELS: Record<string, { slug: string; levels: string[]; own: string }> = {
  "Claude Opus 5.5": { slug: "claude-opus-5-5", levels: ["low", "high"], own: "low" },
  "Gemini 3.8 Flash": { slug: "gemini-3.8-flash", levels: ["low", "medium", "high"], own: "high" },
};
const named = (level: string) => level[0]!.toUpperCase() + level.slice(1);

/** The MC's entry for the account's models (`HalC2.Acp.Antigravity.Session.models/2`). */
const withLevels = () =>
  instance({
    status: "ready",
    auth: { status: "authenticated", type: "oauth-personal", label: "Google account" },
    models: Object.entries(LEVELS).map(([name, { slug, levels, own }]) => ({
      slug,
      name,
      isCustom: false,
      capabilities: {
        optionDescriptors: [
          {
            id: "thinking_level",
            label: "Thinking Level",
            type: "select",
            role: "reasoning",
            currentValue: own,
            options: levels.map((id) => ({
              id,
              label: named(id),
              ...(id === own ? { isDefault: true } : {}),
            })),
          },
        ],
      },
    })),
  }) as unknown as ServerProvider;

interface LevelWorld extends ControlsWorld {
  picked?: (typeof LEVELS)[string];
}
const effortText = (ctx: World) => shownText(findObject(ctx, "composerEffort").get("text"));

/** The options of the message a send of `text` asks the MC for. */
async function optionsSent(ctx: LevelWorld, text: string) {
  const before = callsTo(ctx, "sendReply").length;
  await typeText(ctx, text);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  const sent = callsTo(ctx, "sendReply").slice(before);
  return sent.map(({ args }) => (args[3] as { options?: unknown } | undefined)?.options);
}

step("the user picks the Antigravity model {string}", async (ctx: LevelWorld, name: string) => {
  await restartClient(ctx, { providers: [...PROVIDERS, withLevels()] });
  await openModelPicker(ctx);
  await chooseInPicker(ctx, name);
  ctx.picked = LEVELS[name]!;
  expect(composer(ctx).selectedModel).toBe(ctx.picked.slug);
});

step(
  "the thinking levels offered are the ones Antigravity reports for {string}",
  async (ctx: LevelWorld, name: string) => {
    await pressKey(ctx, "Ctrl+Shift+E");
    await settle(ctx);
    expect(select(ctx).options.map(({ label }) => label)).toEqual(LEVELS[name]!.levels.map(named));
    await pressKey(ctx, "Esc");
    await settle(ctx);
  },
);

step("{string} is selected until the user picks another", async (ctx: LevelWorld, own: string) => {
  expect(composer(ctx).effort).toBe(ctx.picked!.own);
  expect(effortText(ctx)).toBe(`effort ${own} ▾`);
  const other = ctx.picked!.levels.find((level) => level !== ctx.picked!.own)!;
  await pressKey(ctx, "Ctrl+Shift+E");
  await settle(ctx);
  await chooseInPicker(ctx, named(other));
  expect(effortText(ctx)).toBe(`effort ${named(other)} ▾`);
});

step("the turn runs with the thinking level the user picked", async (ctx: LevelWorld) => {
  const other = ctx.picked!.levels.find((level) => level !== ctx.picked!.own)!;
  expect(await optionsSent(ctx, "hello")).toEqual([[{ id: "thinking_level", value: other }]]);
});

step(
  "an Antigravity thread on {string} with the thinking level {string}",
  async (ctx: LevelWorld, name: string, level: string) => {
    ctx.picked = LEVELS[name]!;
    const modelSelection = {
      instanceId: "antigravity",
      model: ctx.picked.slug,
      options: [{ id: "thinking_level", value: level.toLowerCase() }],
    };
    await restartClient(ctx, {
      providers: [...PROVIDERS, withLevels()],
      detail: { ...thread(), modelSelection } as never,
    });
    const shell = ctx.fake!.latestShell();
    ctx.fake!.emitShell({
      ...shell,
      threads: shell.threads.map((row) => ({ ...row, modelSelection })),
    } as never);
    await settle(ctx);
  },
);

step(
  "the composer shows {string} the way it shows other providers' effort",
  async (ctx: LevelWorld, level: string) => {
    expect(effortText(ctx)).toBe(`effort ${level} ▾`);
    // The bars Settings can show it as, which only an effort has.
    const selection = { instanceId: "antigravity", model: ctx.picked!.slug } as never;
    const options = flattenModelOptions([withLevels()]);
    expect(effortReadout(options, selection, level.toLowerCase()).bars).toEqual({
      count: 3,
      filled: 3,
    });
  },
);

step("the effort shortcut changes the thinking level", async (ctx: LevelWorld) => {
  await pressKey(ctx, "Ctrl+Shift+E");
  await settle(ctx);
  await chooseInPicker(ctx, "Low");
  expect(composer(ctx).effort).toBe("low");
  expect(await optionsSent(ctx, "hello")).toEqual([[{ id: "thinking_level", value: "low" }]]);
});

step("the thread details name the thinking level as its effort", async (ctx: LevelWorld) => {
  await runPaletteCommand(ctx, "Thread details");
  const lines = contextMenu(ctx)!.rows.flatMap((row) =>
    row.kind === "item" ? [row.label.trim()] : [],
  );
  expect(lines).toContain("Effort: High");
  expect(await snapshot(ctx)).toContain("Effort: High");
});
