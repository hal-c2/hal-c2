// Favourite and hidden models follow the environment (providers/models.feature):
// the environment keeps them (`ServerSettings.favorites`, `providerModelPreferences`),
// the model picker follows what the MC pushes, and the TUI writes its own choices
// through `hal-c2.updateModelPreferences`. The fake MC applies each change the way the
// real one does and pushes the settings to everyone following them.
import { expect } from "bun:test";

import {
  DEFAULT_SERVER_SETTINGS,
  type ModelPreferenceChange,
  type ServerProvider,
  type ServerSettings,
} from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { flattenModelOptions } from "../../../src/models.ts";
import { PROVIDERS } from "../fakeClient.ts";
import { pressKey, settle, snapshot, type World } from "../world.ts";
import { openModelPicker, restartClient, select, type ControlsWorld } from "./controls.steps.ts";

const METHOD = "hal-c2.updateModelPreferences";

interface Environment {
  favorites: Array<{ provider: string; model: string }>;
  hidden: string[];
  /** How often the TUI read the provider list or config since the picker opened. */
  reads: number;
}

const environments = new WeakMap<World, Environment>();
const environment = (ctx: World) => environments.get(ctx)!;

const SLUGS: Record<string, { provider: string; model: string }> = {
  Opus: { provider: "claude", model: "opus" },
  Haiku: { provider: "claude", model: "haiku" },
};

const settingsOf = (env: Environment): ServerSettings =>
  ({
    ...DEFAULT_SERVER_SETTINGS,
    favorites: env.favorites,
    providerModelPreferences: { claude: { hiddenModels: env.hidden, modelOrder: [] } },
  }) as unknown as ServerSettings;

/** What the MC does with one change, as `HalC2.Settings.ModelPreferences` does. */
function apply(env: Environment, change: ModelPreferenceChange) {
  if (change.type === "favorite") {
    env.favorites = env.favorites.filter(
      (entry) => !(entry.provider === change.provider && entry.model === change.model),
    );
    if (change.favorite) env.favorites.push({ provider: change.provider, model: change.model });
  } else if (change.type === "hidden") {
    env.hidden = env.hidden.filter((model) => model !== change.model);
    if (change.hidden) env.hidden.push(change.model);
  }
}

/** Another client's change: applied, then pushed to everyone who follows the settings. */
function elsewhere(ctx: World, changes: ReadonlyArray<ModelPreferenceChange>) {
  const env = environment(ctx);
  for (const change of changes) apply(env, change);
  ctx.fake!.settings.emitServerSettings(settingsOf(env));
}

step(
  "the desktop and the phone are connected to the same environment",
  async (ctx: ControlsWorld) => {
    const providers = PROVIDERS.map((provider) =>
      provider.instanceId === "claude"
        ? {
            ...provider,
            models: [
              ...provider.models,
              { slug: "haiku", name: "Haiku", isCustom: false, capabilities: null },
            ],
          }
        : provider,
    ) as unknown as ReadonlyArray<ServerProvider>;
    await restartClient(ctx, { providers });
    const env: Environment = { favorites: [], hidden: [], reads: 0 };
    environments.set(ctx, env);
    const fake = ctx.fake!;
    fake.settings.on(METHOD, (payload: { changes: ModelPreferenceChange[] }) => {
      for (const change of payload.changes) apply(env, change);
      fake.settings.emitServerSettings(settingsOf(env));
      return { version: 1 };
    });
    // What the environment answers, counted: the picker must follow without asking again.
    fake.override("listModels", async () => {
      env.reads += 1;
      return flattenModelOptions(providers);
    });
    fake.override("getServerConfig", async () => {
      env.reads += 1;
      return { settings: settingsOf(env), providers } as never;
    });
    // The phone is the terminal: its model picker is open while the desktop changes things.
    await openModelPicker(ctx);
    env.reads = 0;
  },
);

step(
  "the user favourites {string} and hides {string} on the desktop",
  async (ctx: World, favourite: string, hidden: string) => {
    const [one, other] = [SLUGS[favourite]!, SLUGS[hidden]!];
    elsewhere(ctx, [
      { type: "favorite", provider: one.provider, model: one.model, favorite: true } as never,
      { type: "hidden", provider: other.provider, model: other.model, hidden: true } as never,
    ]);
    await settle(ctx);
  },
);

step(
  `the phone's model picker lists {string} as a favourite and leaves {string} out, without reloading`,
  async (ctx: World, favourite: string, hidden: string) => {
    const open = select(ctx);
    expect(open).toMatchObject({ open: true, kind: "model" });
    // The favourite leads the list, marked; the hidden model is not one of the rows.
    expect(open.options[0]?.label).toBe(`★ ${favourite}`);
    expect(open.options.map((option) => option.label)).not.toContain(hidden);
    expect(open.options.map((option) => option.label)).not.toContain(`★ ${hidden}`);
    const text = await snapshot(ctx);
    expect(text).toContain(`★ ${favourite}`);
    expect(text).not.toContain(hidden);
    // The picker followed the pushed settings; the TUI read neither the models nor the config.
    expect(environment(ctx).reads).toBe(0);
  },
);

step("the user shows {string} again on the phone", async (ctx: World, model: string) => {
  const to = async (label: string) => {
    const target = select(ctx).options.findIndex((option) => option.label === label);
    expect(target).toBeGreaterThanOrEqual(0);
    while (select(ctx).index !== target) {
      await pressKey(ctx, select(ctx).index < target ? "Down" : "Up");
      await settle(ctx);
    }
  };
  // The hidden models wait behind their own row, which lists them in place.
  await to("Show hidden models");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  await to(model);
  expect(select(ctx).options[select(ctx).index]?.description).toContain("hidden");
  await pressKey(ctx, "Ctrl+D");
  await settle(ctx);
});

step("the desktop offers {string} again", async (ctx: World, model: string) => {
  const env = environment(ctx);
  const slug = SLUGS[model]!;
  // The desktop reads the environment's settings: the model is no longer hidden there ...
  expect(env.hidden).not.toContain(slug.model);
  const sent = ctx
    .fake!.settings.callsTo(METHOD)
    .flatMap((call) => (call.payload as { changes: ModelPreferenceChange[] }).changes);
  expect(sent as unknown[]).toEqual([
    { type: "hidden", provider: slug.provider, model: slug.model, hidden: false },
  ]);
  // ... and the phone's own picker lists it again, the favourite still first.
  const labels = select(ctx).options.map((option) => option.label);
  expect(labels).toContain(model);
  expect(labels[0]).toBe("★ Opus");
});
