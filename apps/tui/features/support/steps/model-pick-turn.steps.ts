// A model picked in the composer is saved when it is made, so a turn that starts any other
// way runs on it (composer/model-and-mode.feature, upstream #31739). The fake MC starts such
// a turn the way the MC does (#3379): on the thread's saved selection, with no message
// carrying a pick. What the TUI owns, and what these steps check, is that the pick reached
// the thread (`thread.model-selection.set` against the revision it was picked on).
import { expect } from "bun:test";

import {
  DEFAULT_SERVER_SETTINGS,
  type ModelSelection,
  type ServerProvider,
} from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { PROVIDERS, thread } from "../fakeClient.ts";
import { settle, type World } from "../world.ts";
import { callsTo, composer } from "./composer.steps.ts";
import {
  chooseInPicker,
  openModelPicker,
  restartClient,
  type ControlsWorld,
} from "./controls.steps.ts";

interface TurnWorld extends ControlsWorld {
  /** The model the thread's next turn would start on, once a step starts one. */
  turnModel?: ModelSelection;
}

const modelNamed = (model: string) => ({
  slug: model,
  name: model.replace(/^gpt-/, "GPT-"),
  isCustom: false,
  capabilities: null,
});

/** A model of another account, which a message can name (composer/context-references.feature). */
const OPUS_5_5 = {
  slug: "claude-opus-5-5",
  name: "Opus 5.5",
  isCustom: false,
  capabilities: null,
};

/** The fake MC's Codex account with the models the scenario names, beside Claude's. */
const providersWith = (...models: string[]): ReadonlyArray<ServerProvider> =>
  PROVIDERS.map((provider) =>
    provider.instanceId === "codex"
      ? { ...provider, models: [...provider.models, ...models.map(modelNamed)] }
      : { ...provider, models: [...provider.models, OPUS_5_5] },
  ) as unknown as ReadonlyArray<ServerProvider>;

step("the thread runs on {string}", async (ctx: TurnWorld, model: string) => {
  const providers = providersWith("gpt-5.4", "gpt-5.5");
  await restartClient(ctx, {
    detail: { ...thread(), modelSelection: { instanceId: "codex", model } } as never,
    providers,
    getServerConfig: async () => ({ settings: DEFAULT_SERVER_SETTINGS, providers }) as never,
  });
  expect(composer(ctx).selectedModel).toBe(model);
});

step(
  "the user picks {string} in the composer without sending",
  async (ctx: TurnWorld, model: string) => {
    await openModelPicker(ctx);
    await chooseInPicker(ctx, modelNamed(model).name);
    await settle(ctx);
    expect(composer(ctx).selectedModel).toBe(model);
  },
);

const startsTurn = async (ctx: TurnWorld) => {
  await settle(ctx);
  ctx.turnModel = ctx.fake!.currentThread("t1")!.modelSelection;
};

step("the user answers the agent's question", startsTurn);
step("another agent sends a message to the thread", startsTurn);

step("that turn runs on {string}", (ctx: TurnWorld, model: string) => {
  expect(ctx.turnModel).toMatchObject({ instanceId: "codex", model });
  // Saved when picked, against the revision the thread was on, and never sent with a message.
  const saved = callsTo(ctx, "setThreadModel");
  expect(saved).toHaveLength(1);
  expect(saved[0]!.args[1]).toMatchObject({ instanceId: "codex", model });
  expect(saved[0]!.args[2]).toBe(0);
  expect(callsTo(ctx, "sendReply")).toHaveLength(0);
});
