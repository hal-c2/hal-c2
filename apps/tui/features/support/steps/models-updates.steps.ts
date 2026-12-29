// What the model picker learns from the MC while the client runs (providers/models.feature):
// the models an update of the provider's CLI brings, and the ones published since the MC
// last read its manifest. The MC's own scenarios say what it sends.
import { expect } from "bun:test";

import { DEFAULT_SERVER_SETTINGS, type ServerProvider } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { PROVIDERS } from "../fakeClient.ts";
import { mc, pageText, sectionState } from "../settingsWorld.ts";
import { clickText } from "../threadWorld.ts";
import { pressKey, settle, snapshot, typeText } from "../world.ts";
import { callsTo, composer } from "./composer.steps.ts";
import {
  chooseInPicker,
  openModelPicker,
  restartClient,
  select,
  type ControlsWorld,
} from "./controls.steps.ts";

type Providers = ReadonlyArray<ServerProvider>;

/** The fake client's providers, Codex with `more`. */
const withCodex = (more: Record<string, unknown>): Providers =>
  PROVIDERS.map((provider) =>
    provider.instanceId === "codex" ? { ...provider, ...more } : provider,
  ) as Providers;

/** The client opened again on an MC with these providers and capabilities. */
async function openOn(
  ctx: ControlsWorld,
  providers: Providers,
  capabilities: Readonly<Record<string, boolean>> = {},
): Promise<void> {
  await restartClient(ctx, {
    providers,
    getServerConfig: async () =>
      ({
        settings: DEFAULT_SERVER_SETTINGS,
        providers,
        environment: { capabilities },
      }) as never,
  });
  mc(ctx).on("hal-c2.readSettings", () => ({ settings: {}, version: 1 }));
}

const labels = (ctx: ControlsWorld) => select(ctx).options.map((option) => option.label);

// --- A model the installed CLI is too old for ---------------------------------------------------

const NOVA = "GPT Nova";

step(
  "the manifest lists a current Codex model that needs Codex {string} or newer",
  (ctx: ControlsWorld, minVersion: string) =>
    openOn(
      ctx,
      withCodex({ updateRequiredModels: [{ slug: "gpt-nova", name: NOVA, minVersion }] }),
    ),
);

step("the installed Codex is older and does not offer it", async (ctx: ControlsWorld) => {
  const codex = (await ctx.fake!.client.getServerConfig()).providers.find(
    (provider) => provider.instanceId === "codex",
  )!;
  expect(codex.models.map((model) => model.slug)).not.toContain("gpt-nova");
});

step("the user opens the model picker for Codex", async (ctx: ControlsWorld) => {
  await openModelPicker(ctx);
  await typeText(ctx, "codex");
  await settle(ctx);
});

step("the model is not offered", (ctx: ControlsWorld) => {
  const { options } = select(ctx);
  expect(labels(ctx)).toContain("GPT-5 Codex");
  // Its one row is what an update brings, no model to pick.
  expect(
    options.filter(({ label }) => label === NOVA).map(({ description }) => description),
  ).toEqual([expect.stringMatching(/^update Codex to /)]);
});

step(
  /^the picker says to update Codex to v([\d.]+) or newer to use it, with a way to the provider's settings$/,
  async (ctx: ControlsWorld, version: string) => {
    const said = `update Codex to v${version} or newer to use it · settings ▸`;
    const model = composer(ctx).selectedModel;
    const opensCodex = async () => {
      await settle(ctx);
      expect(select(ctx).open).toBe(false);
      expect(sectionState(ctx).id).toBe("providers");
      // The page is on Codex's own settings, not on the list of providers.
      expect(pageText(ctx)).toContain("Codex");
      expect(pageText(ctx)).not.toContain("Claude");
      // It is no pick: the thread keeps its model.
      expect(composer(ctx).selectedModel).toBe(model);
      expect(callsTo(ctx, "setThreadModelSelection")).toEqual([]);
      while (sectionState(ctx).open) await pressKey(ctx, "Esc");
    };
    const screen = await snapshot(ctx);
    expect(screen).toContain(NOVA);
    expect(screen).toContain(said);
    await chooseInPicker(ctx, NOVA);
    await opensCodex();
    // And by mouse.
    await openModelPicker(ctx);
    await clickText(ctx, NOVA);
    await opensCodex();
  },
);

// --- A model published since the MC read its manifest -------------------------------------------

const PUBLISHED = { slug: "gpt-6", name: "GPT-6", isCustom: false, capabilities: null };

const checks = (ctx: ControlsWorld) =>
  mc(ctx)
    .callsTo("server.refreshProviders")
    .map(({ payload }) => payload);

step("the MC fetched its model manifest more than five minutes ago", async (ctx: ControlsWorld) => {
  // An MC that cannot check for models alone would read every provider again: it is not asked.
  await openOn(ctx, PROVIDERS);
  await openModelPicker(ctx);
  expect(checks(ctx)).toEqual([]);
  await openOn(ctx, PROVIDERS, { modelCatalogRefresh: true });
});

step("a new model has been published since", (ctx: ControlsWorld) => {
  mc(ctx).on("server.refreshProviders", () => ({ providers: [] }));
  expect(checks(ctx)).toEqual([]);
});

step("the MC fetches the manifest again", (ctx: ControlsWorld) => {
  expect(checks(ctx)).toEqual([{ modelCatalogOnly: true }]);
});

step("the open picker lists the new model without being reopened", async (ctx: ControlsWorld) => {
  expect(select(ctx).open).toBe(true);
  expect(labels(ctx)).not.toContain(PUBLISHED.name);
  // The user is on their way down the list when the models come.
  await pressKey(ctx, "Down");
  await settle(ctx);
  const on = labels(ctx)[select(ctx).index];
  const codex = PROVIDERS[0]!;
  mc(ctx).emitProviders(withCodex({ models: [PUBLISHED, ...codex.models] }));
  expect(await snapshot(ctx)).toContain(PUBLISHED.name);
  expect(select(ctx).open).toBe(true);
  expect(labels(ctx)).toContain(PUBLISHED.name);
  expect(labels(ctx)[select(ctx).index]).toBe(on);
  await chooseInPicker(ctx, PUBLISHED.name);
  expect(composer(ctx).selectedModel).toBe(PUBLISHED.slug);
});
