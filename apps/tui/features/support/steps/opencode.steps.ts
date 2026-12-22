// features/providers/opencode.feature on the terminal client: what the TUI draws of what the
// MC already sends for OpenCode (the model list, its sub-providers, its tool reports).
import { expect } from "bun:test";

import type { ServerProvider } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { PROVIDERS, thread } from "../fakeClient.ts";
import { openThread, shownText } from "../threadWorld.ts";
import { addItem, setItem, setThread, startRun, turns } from "../turnWorld.ts";
import { findObject, pressKey, settle, snapshot, typeText, type World } from "../world.ts";
import { prepareHost } from "./composer.steps.ts";
import { openModelPicker, restartClient, select, type ControlsWorld } from "./controls.steps.ts";

// --- A model two providers offer (upstream #17424) -------------------------------------------

const PROVIDER_IDS: Record<string, string> = {
  "OpenCode Zen": "opencode-zen",
  OpenRouter: "openrouter",
  "OpenCode itself": "opencode",
  "OpenCode Go": "opencode-go",
};

interface SourceWorld extends ControlsWorld {
  /** The sub-provider the MC sent the model with. */
  subProvider?: string;
}

// The MC names a model's sub-provider after what the provider calls itself, or its id when it
// names nothing (the scenario's "(blank)").
step(
  /^OpenCode 2 is connected to (.+), which names itself "([^"]*)" and lists "Step 5 Preview Free"$/,
  async (ctx: SourceWorld, provider: string, name: string) => {
    ctx.subProvider = name === "(blank)" ? PROVIDER_IDS[provider]! : name;
    const opencode = {
      instanceId: "opencode",
      driver: "opencode",
      displayName: "OpenCode",
      enabled: true,
      models: [
        {
          slug: `${PROVIDER_IDS[provider]}/step-5-preview`,
          name: "Step 5 Preview Free",
          subProvider: ctx.subProvider,
          isCustom: false,
          capabilities: null,
        },
      ],
    };
    await restartClient(ctx, {
      providers: [...PROVIDERS, opencode] as unknown as ReadonlyArray<ServerProvider>,
    });
  },
);

step("{string} from it reads {string}", async (ctx: World, name: string, label: string) => {
  const row = select(ctx).options.filter((option) => option.label === name);
  expect(row.map((option) => option.description)).toEqual([label]);
  expect(await snapshot(ctx)).toContain(label);
});

step("searching the picker for {string} finds it", async (ctx: SourceWorld, search: string) => {
  // Start from a closed picker: the search is what finds the model, not the open list.
  await pressKey(ctx, "Esc");
  await settle(ctx);
  await openModelPicker(ctx);
  expect(select(ctx).searchable).toBe(true);
  await typeText(ctx, search);
  await settle(ctx);
  expect(select(ctx).query).toBe(search);
  const listed = select(ctx).options.map((option) => option.label);
  expect(listed).toEqual(["Step 5 Preview Free"]);
});

// --- A blank reasoning label shows Default ---------------------------------------------------

// What the MC sends for a model from a provider it knows no default variant for: the variant
// menu lists "default" (marked as the default, labelled "Default") and the model's current value
// is "default" (apps/server-ex/test/steps/providers/opencode_steps.exs).
const ACME = [
  {
    instanceId: "opencode",
    driver: "opencode",
    displayName: "OpenCode",
    enabled: true,
    models: [
      {
        slug: "acme/thing-1",
        name: "Acme/Thing 1",
        isCustom: false,
        capabilities: {
          optionDescriptors: [
            {
              id: "variant",
              label: "Reasoning",
              type: "select",
              currentValue: "default",
              options: [
                { id: "default", label: "Default", isDefault: true },
                { id: "low", label: "Low" },
                { id: "high", label: "High" },
              ],
            },
          ],
        },
      },
    ],
  },
] as unknown as ReadonlyArray<ServerProvider>;

step(
  "OpenCode reports a default variant its reasoning menu does not list",
  async (ctx: ControlsWorld) => {
    await restartClient(ctx, {
      providers: ACME,
      // No explicit choice is saved: the selection carries no options.
      detail: {
        ...thread(),
        modelSelection: { instanceId: "opencode", model: "acme/thing-1" },
      } as never,
    });
  },
);

step("no explicit choice is saved", async (ctx: ControlsWorld) => {
  expect(ctx.fake!.currentThread("t1")!.modelSelection).toEqual({
    instanceId: "opencode",
    model: "acme/thing-1",
  } as never);
});

step("the reasoning label reads Default rather than blank", async (ctx: World) => {
  expect(shownText(findObject(ctx, "composerEffort").get("text"))).toBe("effort Default ▾");
  expect(await snapshot(ctx)).toContain("effort Default");
  // The picker lists it by the same name.
  await pressKey(ctx, "Ctrl+Shift+E");
  await settle(ctx);
  const picker = select(ctx);
  expect(picker).toMatchObject({ open: true, kind: "reasoning" });
  expect(picker.options.map((option) => option.label)).toContain("Default");
  expect(picker.options[picker.index]!.label).toBe("Default");
  await pressKey(ctx, "Esc");
});

// --- A resumed call (upstream #36430) ---------------------------------------------------------

const CALLS = [
  { id: "call-1", ref: "call-1", result: "First answer." },
  { id: "task-2", ref: "task-2", result: "Second answer." },
] as const;

const callRow = async (ctx: World, id: string) => {
  const fixture = await turns(ctx as never);
  const item = fixture.items.find((entry) => entry.id === id)!;
  return item;
};

// The MC keeps the lost first call's subagent running and starts the resumed one beside it.
step(
  "the completion report for an earlier call to the same child was lost",
  async (ctx: ControlsWorld) => {
    prepareHost(ctx as never);
    await openThread(ctx as never, undefined, { providers: PROVIDERS });
    await setThread(ctx as never, {
      modelSelection: { instanceId: "opencode", model: "m" },
    });
    await startRun(ctx as never);
    for (const call of CALLS) {
      await addItem(ctx as never, "subagent", {
        id: call.id,
        subagentId: call.id,
        origin: "provider_native",
        driver: "opencode",
        providerInstanceId: "opencode",
        childThreadId: null,
        title: `Call ${call.id}`,
        prompt: "do the work",
        status: "running",
        result: null,
      });
    }
    expect(await snapshot(ctx)).toContain("Working");
  },
);

step("the resumed child reports its result", async (ctx: ControlsWorld) => {
  for (const call of CALLS) {
    await setItem(ctx as never, call.id, { status: "completed", result: call.result });
  }
});

step(
  "both calls leave the running list and the resumed call shows its own result",
  async (ctx: ControlsWorld) => {
    const screen = await snapshot(ctx);
    for (const call of CALLS) {
      const item = await callRow(ctx, call.id);
      expect(item.status).toBe("completed");
      expect(item.result).toBe(call.result);
      const row = screen.split("\n").find((line) => line.includes(`Call ${call.id}`)) ?? "";
      expect(row).not.toContain("Working");
    }
    // The timeline folds the earlier call into "+1 previous tool call"; the resumed one's row
    // carries its own answer, finished.
    const row = screen.split("\n").find((line) => line.includes("Call task-2")) ?? "";
    expect(row).toContain("Completed");
    expect(row).toContain("Second answer.");
    expect(row).not.toContain("First answer.");
  },
);

// --- Cached models through an empty startup probe (upstream #33640) --------------------------

const SAVED = ["anthropic/claude-sonnet-4", "openai/gpt-5"];

// The MC answers a cold probe with the models it saved, status "warning" and a message, and
// the TUI only has to list them: it holds no model list of its own.
step("the MC restarts with a saved list of OpenCode models", (ctx: ControlsWorld) => {
  (ctx as { saved?: string[] }).saved = SAVED;
});

step("OpenCode is running but reports no models yet", async (ctx: ControlsWorld) => {
  const opencode = {
    instanceId: "opencode",
    driver: "opencode",
    displayName: "OpenCode",
    enabled: true,
    status: "warning",
    message: "OpenCode has not listed its models yet",
    models: SAVED.map((slug) => ({
      slug,
      name: slug.split("/")[1]!,
      subProvider: slug.split("/")[0]!,
      isCustom: false,
      capabilities: null,
    })),
  };
  await restartClient(ctx, {
    providers: [...PROVIDERS, opencode] as unknown as ReadonlyArray<ServerProvider>,
  });
});

step("the user can still choose the saved models", async (ctx: ControlsWorld) => {
  await openModelPicker(ctx);
  const labels = select(ctx).options.map((option) => option.label);
  for (const slug of SAVED) expect(labels).toContain(slug.split("/")[1]!);
  const screen = await snapshot(ctx);
  for (const slug of SAVED) expect(screen).toContain(slug.split("/")[1]!);
  // Choosing one sends it.
  const index = select(ctx).options.findIndex((option) => option.label === "gpt-5");
  expect(index).toBeGreaterThanOrEqual(0);
  for (let i = select(ctx).index; i < index; i += 1) await pressKey(ctx, "Down");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(ctx.fake!.currentThread("t1")!.modelSelection).toMatchObject({
    instanceId: "opencode",
    model: "openai/gpt-5",
  });
});
