// Steps for settings/providers-panel.feature (@shared): what the Providers and Default
// model pages keep of what the user set or typed while saves are out, fail, or another
// client saves too. The fake MC holds the settings document by revision, as the MC does;
// a stored secret reaches the client as a name without its value.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { FALLBACK_PROVIDERS, SOL } from "../fallbackWorld.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import {
  chooseRow,
  connected,
  documentOf,
  fillField,
  fixture,
  mc,
  pageText,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { statusText } from "../threadUi.ts";
import { findObject, pressKey, settle } from "../world.ts";

type Json = Record<string, any>;

interface ProviderEditsWorld extends SettingsWorld {
  /** The save the scenario keeps out until its answer matters. */
  heldSave?: { arrived: Promise<void>; release: (error?: Error) => void };
  /** The instance the scenario edits, as the list names it. */
  instance?: { id: string; label: string };
}

const CODEX = { id: "codex", label: "Codex" };
const STORED_KEY = { name: "API_KEY", sensitive: true, value: "", valueRedacted: true };
const PATH = "/opt/custom/bin/codex";

const pageWords = (ctx: SettingsWorld) => pageText(ctx).replace(/\s+/g, " ");
const instanceIn = (ctx: SettingsWorld, id: string): Json =>
  documentOf(ctx).settings.providerInstances?.[id] ?? {};
const modelsIn = (ctx: SettingsWorld): string[] =>
  (instanceIn(ctx, "codex").config?.customModels ?? []).map((model: any) =>
    typeof model === "string" ? model : model.slug,
  );

/** The machine lists these providers. */
function listProviders(ctx: SettingsWorld, providers: ReadonlyArray<unknown>): void {
  fixture(ctx).local.providers = [...providers];
  mc(ctx).emitProviders(providers);
}

/** Another client saves: the MC takes it, and tells every client that follows its settings. */
async function saveElsewhere(ctx: SettingsWorld, change: (settings: Json) => Json): Promise<void> {
  const document = documentOf(ctx);
  document.settings = change(structuredClone(document.settings));
  document.version += 1;
  mc(ctx).emitServerSettings(document.settings as never);
  await settle(ctx);
}

/** The settings as the scenario finds them, and the open page showing them. */
const given = (ctx: SettingsWorld, instances: Json) =>
  saveElsewhere(ctx, (settings) => ({ ...settings, providerInstances: instances }));

step(
  "the user has opened the Providers settings for the environment {string}",
  async (ctx: ProviderEditsWorld, label: string) => {
    fixture(ctx).local.label = label;
    documentOf(ctx).settings = { theme: "kept" };
    listProviders(ctx, FALLBACK_PROVIDERS);
    ctx.instance = CODEX;
    await connected(ctx);
    await runPaletteCommand(ctx, "Providers");
    expect(sectionState(ctx).id).toBe("providers");
  },
);

// --- The default model ------------------------------------------------------------------------

step("the user set the default model's effort to High in Settings", async (ctx: SettingsWorld) => {
  documentOf(ctx).settings.defaultModelSelection = SOL;
  await runPaletteCommand(ctx, "Default model");
  await chooseRow(ctx, "Effort");
  await chooseRow(ctx, "High");
  expect(documentOf(ctx).settings.defaultModelSelection).toEqual({
    ...SOL,
    options: [{ id: "reasoningEffort", value: "high" }],
  });
});

step("the user chooses the same model again", async (ctx: SettingsWorld) => {
  await chooseRow(ctx, "Default model");
  await chooseRow(ctx, "GPT-6.1 Sol");
});

step("its effort remains High", async (ctx: SettingsWorld) => {
  expect(pageWords(ctx)).toMatch(/Default model .*GPT-6\.1 Sol/);
  expect(pageWords(ctx)).toMatch(/Effort .*High/);
  expect(documentOf(ctx).settings.defaultModelSelection.options).toEqual([
    { id: "reasoningEffort", value: "high" },
  ]);
  expect(documentOf(ctx).settings.theme).toBe("kept");
});

// --- Variables ----------------------------------------------------------------------------------

step('the instance keeps "API_KEY" as a stored secret', async (ctx: ProviderEditsWorld) => {
  await given(ctx, { codex: { driver: "codex", environment: [STORED_KEY] } });
  await chooseRow(ctx, "Codex");
  await chooseRow(ctx, "API_KEY");
});

step(
  /^the user tries to (rename it to "OPENAI_KEY"|make it plain text) without entering a new value$/,
  async (ctx: ProviderEditsWorld, change: string) => {
    if (change.startsWith("rename")) {
      await chooseRow(ctx, "Rename");
      await fillField(ctx, "OPENAI_KEY");
    } else {
      await chooseRow(ctx, "Kept as a secret");
    }
  },
);

step("the user cannot until they enter a new value", async (ctx: ProviderEditsWorld) => {
  expect(sectionState(ctx).input?.label).toContain("New value for");
  await fillField(ctx, "");
  expect(documentOf(ctx).writes).toEqual([]);
  expect(sectionState(ctx).rows.find((row) => row.id === "variable-sensitive")?.text).toContain(
    "yes",
  );
});

step(
  "the user is told to enter a new value to rename it or make it plain text",
  (ctx: ProviderEditsWorld) => {
    const told = "Enter a new value to rename it or make it plain text.";
    expect(statusText(ctx)).toBe(told);
    expect(pageWords(ctx)).toContain(told);
  },
);

step('"API_KEY" still holds its stored value', async (ctx: ProviderEditsWorld) => {
  // An empty value typed over it is no new value either.
  await chooseRow(ctx, "Value");
  await fillField(ctx, "");
  expect(documentOf(ctx).writes).toEqual([]);
  expect(instanceIn(ctx, "codex").environment).toEqual([STORED_KEY]);
  await pressKey(ctx, "Escape");
  await settle(ctx);
  expect(pageWords(ctx)).toMatch(/API_KEY .*set/);
  expect(pageWords(ctx)).not.toContain("OPENAI_KEY");
});

step(
  "the user is typing a new environment variable {string} on the instance",
  async (ctx: ProviderEditsWorld, name: string) => {
    await chooseRow(ctx, "Codex");
    await chooseRow(ctx, "Add a variable");
    await fillField(ctx, name);
    await ctx.app!.typeText("https://api.ex");
    await settle(ctx);
  },
);

step(
  "another client saves the variable {string} on the same instance",
  async (ctx: ProviderEditsWorld, name: string) => {
    await given(ctx, {
      codex: { driver: "codex", environment: [{ name, value: "theirs", sensitive: false }] },
    });
  },
);

step(
  "the row {string} still holds what the user typed",
  async (ctx: ProviderEditsWorld, name: string) => {
    expect(sectionState(ctx).rows.map((row) => row.id)).toContain(`env-${name}`);
    expect(field(ctx)).toEqual({ label: name, text: "https://api.ex" });
    // Once the user is done, both clients' variables are kept.
    await ctx.app!.typeText("ample");
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(instanceIn(ctx, "codex").environment).toMatchObject([
      { name: "TOKEN", value: "theirs" },
      { name, value: "https://api.example", sensitive: false },
    ]);
  },
);

// --- Resetting and deleting ---------------------------------------------------------------------

step(
  /^the (built-in|custom) "([^"]+)" has the binary path "([^"]+)"$/,
  async (ctx: ProviderEditsWorld, kind: string, name: string, binaryPath: string) => {
    ctx.instance = kind === "custom" ? { id: "codex_work", label: name } : CODEX;
    listProviders(ctx, [
      ...FALLBACK_PROVIDERS,
      { ...FALLBACK_PROVIDERS[0], instanceId: "codex_work", displayName: "Codex Work" },
    ]);
    await given(ctx, { [ctx.instance.id]: { driver: "codex", config: { binaryPath } } });
  },
);

step(/^the user chooses to (reset|delete) it$/, async (ctx: ProviderEditsWorld, action: string) => {
  await chooseRow(ctx, ctx.instance!.label);
  await chooseRow(ctx, action === "reset" ? "Reset to defaults" : "Delete this instance");
});

step(
  "the user is asked to confirm that its saved settings, the binary path included, will be removed",
  (ctx: ProviderEditsWorld) => {
    const question = sectionState(ctx).confirm?.lines.join(" ") ?? "";
    expect(question).toContain(ctx.instance!.label);
    expect(question).toContain(
      "Its saved settings, including any custom binary path, will be removed.",
    );
    expect(documentOf(ctx).writes).toEqual([]);
  },
);

step(
  /^the (?:built-in|custom) "[^"]+" keeps the binary path "([^"]+)"$/,
  async (ctx: ProviderEditsWorld, path: string) => {
    expect(sectionState(ctx).confirm).toBeNull();
    expect(documentOf(ctx).writes).toEqual([]);
    expect(instanceIn(ctx, ctx.instance!.id).config).toEqual({ binaryPath: path });
  },
);

step(
  "Antigravity, which is off by default, is turned on and edited",
  async (ctx: ProviderEditsWorld) => {
    ctx.instance = { id: "antigravity", label: "Antigravity" };
    listProviders(ctx, [
      {
        instanceId: "antigravity",
        driver: "antigravity",
        displayName: "Antigravity",
        enabled: true,
      },
    ]);
    await given(ctx, {
      antigravity: { driver: "antigravity", enabled: true, config: { binaryPath: PATH } },
    });
  },
);

step("the confirmation says Antigravity will be turned off", (ctx: ProviderEditsWorld) => {
  expect(sectionState(ctx).confirm?.lines.join(" ")).toContain(
    "Antigravity is off by default, so it will be turned off.",
  );
});

// --- Custom models ------------------------------------------------------------------------------

/** Hold the next save of the settings until the scenario releases it. */
function holdSave(ctx: ProviderEditsWorld): Promise<void> {
  ctx.heldSave = mc(ctx).hold("hal-c2.writeSettings");
  ctx.held = (ctx.held ?? 0) + 1;
  return ctx.heldSave.arrived;
}

/** The MC takes the held save, and the page its answer. */
async function releaseSave(ctx: ProviderEditsWorld): Promise<void> {
  ctx.held = (ctx.held ?? 1) - 1;
  ctx.heldSave!.release();
  await settle(ctx);
}

/** What the open one-line field asks for, and the text typed into it. */
const field = (ctx: ProviderEditsWorld) => ({
  label: sectionState(ctx).input?.label,
  text: findObject(ctx, "settingsSectionField").get("text"),
});

async function addModel(ctx: SettingsWorld, slug: string): Promise<void> {
  await chooseRow(ctx, "Add a custom model");
  await fillField(ctx, slug);
}

step(
  "the user renamed a custom model and the settings update has not arrived yet",
  async (ctx: ProviderEditsWorld) => {
    await given(ctx, {
      codex: { driver: "codex", config: { customModels: [{ slug: "first", name: "First" }] } },
    });
    await chooseRow(ctx, "Codex");
    await chooseRow(ctx, "First");
    await chooseRow(ctx, "Name");
    const arrived = holdSave(ctx);
    await fillField(ctx, "Renamed");
    await arrived;
  },
);

step(
  "the user saves another custom model on the same provider",
  async (ctx: ProviderEditsWorld) => {
    await addModel(ctx, "second");
    ctx.heldSave!.release();
    await settle(ctx);
  },
);

step("both the new name and the added model are saved", async (ctx: ProviderEditsWorld) => {
  await settle(ctx);
  expect(instanceIn(ctx, "codex").config.customModels).toEqual([
    { slug: "first", name: "Renamed" },
    "second",
  ]);
  expect(pageWords(ctx)).toContain("Renamed");
  expect(pageWords(ctx)).toContain("second");
  expect(pageWords(ctx)).not.toContain("saving…");
});

step(
  "the user cancelled a pending addition and began entering another model",
  async (ctx: ProviderEditsWorld) => {
    await chooseRow(ctx, "Codex");
    const arrived = holdSave(ctx);
    await addModel(ctx, "earlier");
    await arrived;
    await chooseRow(ctx, "Add a custom model");
    await ctx.app!.typeText("never");
    await pressKey(ctx, "Escape");
    await chooseRow(ctx, "Add a custom model");
    await ctx.app!.typeText("another-mod");
    await settle(ctx);
  },
);

step("the earlier save finishes", async (ctx: ProviderEditsWorld) => {
  await releaseSave(ctx);
  expect(modelsIn(ctx)).toEqual(["earlier"]);
});

step("the new draft remains open and unchanged", async (ctx: ProviderEditsWorld) => {
  expect(field(ctx)).toEqual({ label: "Model slug", text: "another-mod" });
  await ctx.app!.typeText("el");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(modelsIn(ctx)).toEqual(["earlier", "another-model"]);
});

step("the user adds {string} and saving fails", async (ctx: ProviderEditsWorld, slug: string) => {
  await chooseRow(ctx, "Codex");
  documentOf(ctx).refuseWrites = "the disk is full";
  await addModel(ctx, slug);
});

step(
  "the draft still contains {string} ready to retry",
  async (ctx: ProviderEditsWorld, slug: string) => {
    expect(pageWords(ctx)).toMatch(new RegExp(`${slug} .*not saved: the disk is full`));
    expect(modelsIn(ctx)).toEqual([]);
    documentOf(ctx).refuseWrites = null;
    await chooseRow(ctx, slug);
    await chooseRow(ctx, "Save again");
    expect(modelsIn(ctx)).toEqual([slug]);
    expect(pageWords(ctx)).not.toContain("not saved");
  },
);
