// A hidden project default model (settings/project-defaults.feature, upstream #23615): what
// new threads, the project's settings page and a new scheduled task start on. The fake MC
// names each project's model as `HalC2.Settings.resolve/2` does; an older one names none,
// and the TUI works it out from the settings it reads.
import { expect } from "bun:test";
import {
  DEFAULT_SERVER_SETTINGS,
  type ModelSelection,
  type ServerProvider,
  type ServerSettings,
} from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { flattenModelOptions } from "../../../src/models.ts";
import { PROVIDERS, project, shell } from "../fakeClient.ts";
import { chooseRow, pageText, sectionState } from "../settingsWorld.ts";
import { settle } from "../world.ts";
import { composer } from "./composer.steps.ts";
import { newThread, restartClient, runPaletteCommand } from "./controls.steps.ts";
import type { ControlsWorld } from "./controls.steps.ts";

const MODELS: Record<string, ModelSelection> = {
  Sonnet: { instanceId: "claude", model: "sonnet" } as ModelSelection,
  Haiku: { instanceId: "claude", model: "haiku" } as ModelSelection,
};

// Opus is listed first: what a client that gave up on the hidden model would take.
const LISTED = PROVIDERS.filter(({ instanceId }) => instanceId === "claude").map((claude) => ({
  ...claude,
  models: [
    { slug: "opus", name: "Opus", isCustom: false, capabilities: null },
    { slug: "sonnet", name: "Sonnet", isCustom: false, capabilities: null },
    { slug: "haiku", name: "Haiku", isCustom: false, capabilities: null },
  ],
})) as unknown as ReadonlyArray<ServerProvider>;

interface Environment {
  readonly project: string;
  standard: ModelSelection | null;
  override: ModelSelection | null;
  hidden: string[];
}

const environments = new WeakMap<object, Environment>();

const settingsOf = (env: Environment): ServerSettings =>
  ({
    ...DEFAULT_SERVER_SETTINGS,
    defaultModelSelection: env.standard,
    projectSettingsOverrides: { [env.project]: { defaultModelSelection: env.override } },
    providerModelPreferences: { claude: { hiddenModels: env.hidden, modelOrder: [] } },
  }) as unknown as ServerSettings;

/** Open the client on the environment as it is now; an `older` MC names no model on its rows. */
async function open(ctx: ControlsWorld, env: Environment, older: boolean): Promise<void> {
  const shown = env.override && !env.hidden.includes(env.override.model) ? env.override : null;
  const row = {
    ...project,
    id: env.project,
    title: env.project,
    defaultModelSelection: null,
    ...(older ? {} : { newThreadModelSelection: shown ?? env.standard }),
  };
  await restartClient(ctx, {
    providers: LISTED,
    shellSnapshot: shell([] as never, [row] as never),
  });
  const fake = ctx.fake!;
  fake.override("listModels", async () => flattenModelOptions(LISTED));
  fake.override(
    "getServerConfig",
    async () => ({ settings: settingsOf(env), providers: LISTED }) as never,
  );
  fake.settings.on("scheduledTasks.list", () => ({ tasks: [] }));
  fake.settings.emitServerSettings(settingsOf(env));
  await settle(ctx);
}

/** Every place that starts work in the project starts it on `name`. */
async function expectDefault(ctx: ControlsWorld, env: Environment, name: string): Promise<void> {
  for (const older of [false, true]) {
    await open(ctx, env, older);

    await runPaletteCommand(ctx, `New thread in ${env.project}`);
    expect(newThread(ctx)).toMatchObject({ projectName: env.project });
    expect(composer(ctx).selectedModel).toBe(MODELS[name]!.model);

    await runPaletteCommand(ctx, "Scheduled Tasks");
    await chooseRow(ctx, "+ New task");
    expect(sectionState(ctx).title).toBe("scheduled tasks · new task");
    expect(pageText(ctx)).toMatch(new RegExp(`Model\\s+.*${name}`));

    // The page says the model its MC names, and does not guess for an older one.
    ctx.host!.dispatch("section.close");
    await runPaletteCommand(ctx, "Projects");
    await chooseRow(ctx, env.project);
    if (older) expect(pageText(ctx)).not.toContain("Default model");
    else expect(pageText(ctx)).toMatch(new RegExp(`Default model\\s+Claude · ${name}`));
  }
}

step("{string} uses the default model {string}", (ctx: ControlsWorld, _label: string, name) => {
  environments.set(ctx, { project: "shop", standard: MODELS[name]!, override: null, hidden: [] });
});

step(
  "{string} overrides its default model with {string}",
  async (ctx: ControlsWorld, title: string, name: string) => {
    const env = environments.get(ctx)!;
    expect(title).toBe(env.project);
    env.override = MODELS[name]!;
    await expectDefault(ctx, env, name);
  },
);

step("the user hides {string} in provider preferences", (ctx: ControlsWorld, name: string) => {
  environments.get(ctx)!.hidden.push(MODELS[name]!.model);
});

step(
  "new threads, project Settings, scheduled tasks and MC launches for {string} fall back to {string}",
  async (ctx: ControlsWorld, title: string, name: string) => {
    const env = environments.get(ctx)!;
    expect(title).toBe(env.project);
    await expectDefault(ctx, env, name);
  },
);

step(
  "unhiding {string} later makes {string}'s stored override active again",
  async (ctx: ControlsWorld, name: string, title: string) => {
    const env = environments.get(ctx)!;
    expect(title).toBe(env.project);
    // Nothing the client did above wrote over the project's own choice.
    expect(ctx.fake!.settings.callsTo("hal-c2.writeSettings")).toEqual([]);
    env.hidden = [];
    await expectDefault(ctx, env, name);
  },
);
