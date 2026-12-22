// Steps for the refused-host notice in settings/agent-sandbox.feature (@tui): the notice names
// the key that allows the host (^X w), and the key sends the same `sandbox-host.allow` the
// desktop's Allow does. The thread is the projection the MC sends (turnWorld.ts).
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { recorded } from "../threadWorld.ts";
import { addItem, setItem, startRun, type TurnWorld } from "../turnWorld.ts";
import { pressKey, settle, snapshot } from "../world.ts";

const refusals = new WeakMap<TurnWorld, string>();
const refusalOf = (ctx: TurnWorld) => refusals.get(ctx)!;

step(
  "the sandbox refused the agent {string} in a turn that is working",
  async (ctx: TurnWorld, host: string) => {
    await startRun(ctx);
    const id = await addItem(ctx, "system_notice", {
      message: `The agent sandbox refused ${host}`,
      sandboxHost: host,
      actions: ["allowHost"],
    });
    refusals.set(ctx, id);
  },
);

step(
  "the turn shows that the sandbox refused {string}, offering to allow it",
  async (ctx: TurnWorld, host: string) => {
    const shown = await snapshot(ctx);
    expect(shown).toContain(`The agent sandbox refused ${host}`);
    expect(shown).toContain("^X w allows it");
  },
);

step("the user allows {string} from the thread", async (ctx: TurnWorld) => {
  await pressKey(ctx, "Ctrl+X");
  await pressKey(ctx, "w");
  await settle(ctx);
});

step("the thread's MC is asked to allow the refused host", (ctx: TurnWorld) => {
  expect(recorded(ctx, "allowSandboxHost")).toEqual([["t1", refusalOf(ctx)]]);
});

step("the MC allows {string}", async (ctx: TurnWorld, host: string) => {
  await setItem(ctx, refusalOf(ctx), {
    allowed: true,
    actions: [],
    message: `Allowed ${host} for this project, from the thread's next turn`,
  });
});

step(
  "the notice says {string} is allowed from the thread's next turn, offering nothing more",
  async (ctx: TurnWorld, host: string) => {
    const shown = await snapshot(ctx);
    expect(shown).toContain(`Allowed ${host} for this`);
    expect(shown).not.toContain("^X w allows");
    // Nothing is left to allow: the key only says so.
    await pressKey(ctx, "Ctrl+X");
    await pressKey(ctx, "w");
    await settle(ctx);
    expect(recorded(ctx, "allowSandboxHost")).toHaveLength(1);
  },
);
