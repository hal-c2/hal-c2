// providers/codex.feature: the Codex account and model rows the terminal shows. The service
// tiers come from the MC as a model's "serviceTier" option (codex/provider.ex), shown in the
// composer's options list like any other; the account rows are the Providers page's
// (host/sections/providers.ts).
import { expect } from "bun:test";
import type { ServerProvider } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { thread } from "../fakeClient.ts";
import {
  chooseRow,
  connected,
  documentOf,
  fixture,
  mc,
  pageText,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { settle, type World } from "../world.ts";
import { chooseInPicker, restartClient, runPaletteCommand, select } from "./controls.steps.ts";

interface CodexAccountWorld extends World {
  /** The service tier choices a model offers, as the MC words them. */
  tiers?: ReadonlyArray<{ id: string; label: string; description?: string; isDefault?: boolean }>;
  /** Codex's own config names this tier, which the MC shows as the model's selected one. */
  configuredTier?: string;
}

const STANDARD = { id: "default", label: "Standard", isDefault: true };

const codexWith = (models: ReadonlyArray<{ slug: string; tiers: unknown[]; current: string }>) =>
  [
    {
      instanceId: "codex",
      driver: "codex",
      displayName: "Codex",
      enabled: true,
      models: models.map((model) => ({
        slug: model.slug,
        name: model.slug,
        isCustom: false,
        capabilities: {
          optionDescriptors: [
            {
              id: "serviceTier",
              label: "Service Tier",
              type: "select",
              options: model.tiers,
              currentValue: model.current,
            },
          ],
        },
      })),
    },
  ] as unknown as ReadonlyArray<ServerProvider>;

const runningOn = (slug: string) => ({
  ...thread(),
  modelSelection: { instanceId: "codex", model: slug },
});

/** The service tier row of the options list, then its choices, open. */
async function openServiceTierChoices(ctx: World): Promise<void> {
  await runPaletteCommand(ctx, "Change model options");
  const row = select(ctx).options.find((option) => option.label.startsWith("Service Tier:"));
  expect(row).toBeDefined();
  await chooseInPicker(ctx, row!.label);
  expect(select(ctx).title).toBe("service tier");
}

step(
  "the selected Codex model lists the {string} service tier",
  async (ctx: CodexAccountWorld, id: string) => {
    ctx.tiers = [
      STANDARD,
      // The MC puts its own words on Ultrafast (@tier_descriptions in codex/provider.ex).
      { id, label: "Ultrafast", description: "Even faster, more expensive" },
    ];
    await restartClient(ctx, {
      providers: codexWith([{ slug: "gpt-6-luna", tiers: [...ctx.tiers], current: "default" }]),
      detail: runningOn("gpt-6-luna") as never,
    });
  },
);

step("the user opens the service tier choices", async (ctx: CodexAccountWorld) => {
  await openServiceTierChoices(ctx);
});

step(
  "{string} is offered with the description {string}",
  (ctx: CodexAccountWorld, label: string, description: string) => {
    expect(select(ctx).options).toContainEqual(expect.objectContaining({ label, description }));
  },
);

step("Codex's global config sets the service tier to fast", async (ctx: CodexAccountWorld) => {
  ctx.configuredTier = "fast";
  const fast = { id: "fast", label: "Fast" };
  // The MC selects the configured tier on a model that offers it and leaves the others' own.
  await restartClient(ctx, {
    providers: codexWith([
      { slug: "gpt-6-luna", tiers: [STANDARD, fast], current: "fast" },
      { slug: "gpt-6-sol", tiers: [STANDARD], current: "default" },
    ]),
    detail: runningOn("gpt-6-luna") as never,
  });
});

step(
  "the user opens the service tier choices for a model that offers Fast",
  async (ctx: CodexAccountWorld) => {
    await openServiceTierChoices(ctx);
  },
);

step("Fast is shown as selected", (ctx: CodexAccountWorld) => {
  const picker = select(ctx);
  expect(picker.options[picker.index]?.label).toBe("Fast");
});

step("a model that does not offer Fast keeps its own default", async (ctx: CodexAccountWorld) => {
  const providers = codexWith([
    {
      slug: "gpt-6-luna",
      tiers: [STANDARD, { id: "fast", label: "Fast" }],
      current: "fast",
    },
    { slug: "gpt-6-sol", tiers: [STANDARD], current: "default" },
  ]);
  await restartClient(ctx, { providers, detail: runningOn("gpt-6-sol") as never });
  await runPaletteCommand(ctx, "Change model options");
  await settle(ctx);
  expect(select(ctx).options.map((option) => option.label)).toContain("Service Tier: Standard");
});

// --- The ChatGPT account on the Providers page ----------------------------------------------------

const EMAIL = "me@example.com";
/** What the MC tells a user who signed in for the first time (codex/chatgpt.ex `@first`). */
const FIRST =
  "Signed in with ChatGPT. Using Codex counts against your ChatGPT plan's usage limits.";

/** Codex as the MC lists it, signed in with a ChatGPT account or not. */
function codexEntry(signedIn: boolean) {
  return [
    {
      instanceId: "codex",
      driver: "codex",
      displayName: "Codex",
      enabled: true,
      auth: signedIn
        ? { status: "authenticated", type: "chatgpt", email: EMAIL, label: "ChatGPT Plus" }
        : { status: "unauthenticated" },
      models: [],
    },
  ];
}

/** The instance's login source as the MC reads it (`ChatGpt.managed?/1`): its own entry first. */
const setupMode = (ctx: SettingsWorld) => {
  const settings = documentOf(ctx).settings as {
    providerInstances?: { codex?: { config?: { setupMode?: string } } };
    providers?: { codex?: { setupMode?: string } };
  };
  return (
    settings.providerInstances?.codex?.config?.setupMode ?? settings.providers?.codex?.setupMode
  );
};

async function openCodexPage(ctx: SettingsWorld): Promise<void> {
  await connected(ctx);
  await runPaletteCommand(ctx, "Providers");
  expect(sectionState(ctx).id).toBe("providers");
  await chooseRow(ctx, "Codex");
}

step(
  /^(?:Codex is connected with a ChatGPT account|a Codex instance whose ChatGPT account was connected through HAL-C2)$/,
  (ctx: SettingsWorld) => {
    fixture(ctx).local.providers = codexEntry(true);
    documentOf(ctx).settings = { providers: { codex: { setupMode: "managed" } } };
  },
);

step("the account's email is not shown", async (ctx: SettingsWorld) => {
  await openCodexPage(ctx);
  expect(pageText(ctx)).toContain("Account");
  expect(pageText(ctx)).not.toContain(EMAIL);
});

step("the user asks to show it", async (ctx: SettingsWorld) => {
  await chooseRow(ctx, "Account");
});

step("the email is shown", (ctx: SettingsWorld) => {
  expect(pageText(ctx)).toContain(EMAIL);
});

step("the user has never connected a ChatGPT account", (ctx: SettingsWorld) => {
  fixture(ctx).local.providers = codexEntry(false);
  // The MC starts the sign-in, shows OpenAI's link, and tells the user what it counts against
  // once the sign-in succeeds.
  const watchers = new Set<(state: never) => void>();
  mc(ctx).on("provider.auth.start", () => {
    for (const push of watchers) {
      push({
        instanceId: "codex",
        phase: "waiting",
        authorizationUrl: "https://auth.openai.com/x",
      } as never);
      push({ instanceId: "codex", phase: "succeeded", message: FIRST } as never);
    }
    return {};
  });
  mc(ctx).providerAuth = (_instanceId, onState) => {
    watchers.add(onState);
    return () => watchers.delete(onState);
  };
});

step("the user connects one", async (ctx: SettingsWorld) => {
  await openCodexPage(ctx);
  await chooseRow(ctx, "Connect ChatGPT");
});

step(
  "HAL-C2 explains that using Codex counts against the ChatGPT plan's usage",
  (ctx: SettingsWorld) => {
    expect(setupMode(ctx)).toBe("managed");
    expect(pageText(ctx).replace(/\s+/g, " ")).toContain(
      "counts against your ChatGPT plan's usage",
    );
  },
);

step("its account is remembered but no longer signed in", (ctx: SettingsWorld) => {
  fixture(ctx).local.providers = codexEntry(false);
});

step(
  "the user chooses to use the existing Codex CLI in its provider settings",
  async (ctx: SettingsWorld) => {
    await openCodexPage(ctx);
    await chooseRow(ctx, "Use the Codex CLI's login");
  },
);

step("the instance uses the Codex CLI's own login from then on", (ctx: SettingsWorld) => {
  expect(setupMode(ctx)).toBe("existing");
});
