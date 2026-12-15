// providers/codex.feature: Codex's service tiers in the terminal. The MC turns
// Codex's model list into a `serviceTier` select (HalC2.Codex.Provider
// service_tier/1): Standard first, each tier with its own words, and the tier
// Codex's own config sets marked as the model's default (with_configured_tier/2).
// The composer's option list opens the tier's choices like any other select.
import { expect } from "bun:test";

import type { ServerProvider } from "@hal-c2/contracts";

import type { TuiComposerState, TuiSelectState } from "../../../src/host/composerState.ts";
import { step } from "../../steps.ts";
import { objectRows } from "../design.ts";
import { thread } from "../fakeClient.ts";
import { chooseCommand } from "../threadUi.ts";
import { openThread, type ThreadWorld } from "../threadWorld.ts";
import { pressKey, settle, type World } from "../world.ts";
import { chooseInPicker } from "./controls.steps.ts";

const composer = (ctx: World) => ctx.host!.state.get("composer") as TuiComposerState;
const select = (ctx: World) => ctx.host!.state.get("select") as TuiSelectState;

interface Tier {
  readonly id: string;
  readonly label: string;
  readonly description?: string;
}

const STANDARD: Tier = { id: "default", label: "Standard" };
const FAST: Tier = { id: "fast", label: "Fast", description: "Faster, uses more of the plan" };
const ULTRAFAST: Tier = {
  id: "ultrafast",
  label: "Ultrafast",
  description: "Even faster, more expensive",
};
const FLEX: Tier = { id: "flex", label: "Flex", description: "Slower, costs less" };

/** A `serviceTier` select as the MC sends it, `chosen` its default and current value. */
const serviceTier = (tiers: ReadonlyArray<Tier>, chosen: string) => ({
  id: "serviceTier",
  label: "Service Tier",
  type: "select",
  options: tiers.map((tier) => ({
    id: tier.id,
    label: tier.label,
    ...(tier.description ? { description: tier.description } : {}),
    ...(tier.id === chosen ? { isDefault: true } : {}),
  })),
  currentValue: chosen,
});

const codexModel = (slug: string, name: string, tiers: ReadonlyArray<Tier>, chosen: string) => ({
  slug,
  name,
  isCustom: false,
  capabilities: { optionDescriptors: [serviceTier(tiers, chosen)] },
});

const codex = (models: ReadonlyArray<unknown>) =>
  [
    {
      instanceId: "codex",
      driver: "codex",
      displayName: "Codex",
      enabled: true,
      installed: true,
      status: "ready",
      auth: { status: "authenticated" },
      models,
    },
  ] as unknown as ReadonlyArray<ServerProvider>;

/** Open the thread on `model` with Codex listing `models`. */
async function openOn(ctx: ThreadWorld, model: string, models: ReadonlyArray<unknown>) {
  const detail = { ...thread(), modelSelection: { instanceId: "codex", model } };
  await openThread(ctx, detail as never, { providers: codex(models) });
}

/** The service tier's choices, opened from the composer's option list. */
async function openTiers(ctx: World) {
  await chooseCommand(ctx, "Change model options");
  await settle(ctx);
  expect(select(ctx)).toMatchObject({ open: true, title: "options" });
  const row = select(ctx).options.find((option) => option.label.startsWith("Service Tier: "));
  expect(
    row,
    select(ctx)
      .options.map((option) => option.label)
      .join("\n"),
  ).toBeDefined();
  await chooseInPicker(ctx, row!.label);
  expect(select(ctx)).toMatchObject({ open: true, title: "service tier" });
}

// --- Ultrafast --------------------------------------------------------------------------

step(
  "the selected Codex model lists the {string} service tier",
  async (ctx: ThreadWorld, tier: string) => {
    expect(tier).toBe(ULTRAFAST.id);
    await openOn(ctx, "gpt-5.5", [
      codexModel("gpt-5.5", "GPT-5.5", [STANDARD, FAST, ULTRAFAST], STANDARD.id),
    ]);
  },
);

step("the user opens the service tier choices", (ctx: World) => openTiers(ctx));

step(
  "{string} is offered with the description {string}",
  async (ctx: World, label: string, description: string) => {
    const offered = select(ctx).options.find((option) => option.label === label);
    expect(offered).toMatchObject({ label, description });
    // As drawn: the tier's name over its words.
    while (select(ctx).options[select(ctx).index]?.label !== label) {
      await pressKey(ctx, "Down");
      await settle(ctx);
    }
    const drawn = (await objectRows(ctx, "selectOverlay")).join("\n");
    expect(drawn).toContain(label);
    expect(drawn).toContain(description);
  },
);

// --- A tier Codex's own config sets --------------------------------------------------

// The MC read `service_tier = "fast"` from Codex's config: the model that offers Fast
// has it as its default, and one that does not keeps its own (Flex here).
step("Codex's global config sets the service tier to fast", async (ctx: ThreadWorld) => {
  await openOn(ctx, "gpt-5.5", [
    codexModel("gpt-5.5", "GPT-5.5", [STANDARD, FAST], FAST.id),
    codexModel("gpt-5.4-mini", "GPT-5.4 Mini", [STANDARD, FLEX], FLEX.id),
  ]);
});

step("the user opens the service tier choices for a model that offers Fast", async (ctx: World) => {
  expect(composer(ctx).selectedModel).toBe("gpt-5.5");
  await openTiers(ctx);
});

step("Fast is shown as selected", async (ctx: World) => {
  // The tier's choices open on Fast, and the option list names it.
  expect(select(ctx).options[select(ctx).index]?.label).toBe("Fast");
  await pressKey(ctx, "Esc");
  await chooseCommand(ctx, "Change model options");
  expect(select(ctx).options.map((option) => option.label)).toContain("Service Tier: Fast");
  await pressKey(ctx, "Esc");
  expect(composer(ctx).options.find((option) => option.id === "serviceTier")?.value).toBe("fast");
});

step("a model that does not offer Fast keeps its own default", async (ctx: World) => {
  await chooseCommand(ctx, "Change model");
  await settle(ctx);
  await chooseInPicker(ctx, "GPT-5.4 Mini");
  expect(composer(ctx).selectedModel).toBe("gpt-5.4-mini");
  await openTiers(ctx);
  expect(select(ctx).options.map((option) => option.label)).toEqual(["Standard", "Flex"]);
  expect(select(ctx).options[select(ctx).index]?.label).toBe("Flex");
  await pressKey(ctx, "Esc");
  expect(composer(ctx).options.find((option) => option.id === "serviceTier")?.value).toBe("flex");
});
