// The model picker (composer/model-and-mode.feature): every saved custom model
// is offered (upstream #14961), and a draft's pick, sent or not, gives way to a later change
// made on another client (upstream #20886), and a
// provider's older models wait behind a "Show more" row (upstream #28076).
import { expect } from "bun:test";

import {
  DEFAULT_SERVER_SETTINGS,
  type OrchestrationThread,
  type ServerProvider,
} from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { PROVIDERS, project, shell, thread, withSelection } from "../fakeClient.ts";
import { shownText } from "../threadWorld.ts";
import { findObject, pressKey, resize, settle, type World } from "../world.ts";
import { callsTo, composer, typeIntoPrompt, updateThread } from "./composer.steps.ts";
import { chooseInPicker, restartClient, select, type ControlsWorld } from "./controls.steps.ts";

// --- Custom models (upstream #14961) -------------------------------------------

const customModels = (count: number) =>
  Array.from({ length: count }, (_, at) => ({
    slug: `custom-model-${at + 1}`,
    name: `Custom Model ${at + 1}`,
    isCustom: true,
    capabilities: null,
  }));

step(
  "the user has saved {int} custom models for Codex",
  async (ctx: ControlsWorld, count: number) => {
    const providers = PROVIDERS.map((provider) =>
      provider.instanceId === "codex"
        ? { ...provider, models: [...provider.models, ...customModels(count)] }
        : provider,
    ) as unknown as ReadonlyArray<ServerProvider>;
    await restartClient(ctx, { providers });
  },
);

step("all {int} custom models are offered", (ctx: World, count: number) => {
  const labels = select(ctx).options.map((option) => option.label);
  for (const model of customModels(count)) expect(labels).toContain(model.name);
});

step(
  /^a thread set to the (\d+)(?:st|nd|rd|th) custom model shows that model as chosen$/,
  async (ctx: World, nth: string) => {
    await pressKey(ctx, "Esc");
    await settle(ctx);
    const model = `custom-model-${nth}`;
    await updateThread(ctx, (detail) => ({
      ...detail,
      modelSelection: { instanceId: "codex", model } as never,
    }));
    expect(composer(ctx).selectedModel).toBe(model);
    expect(shownText(findObject(ctx, "composerModel").get("text"))).toBe(
      `model Custom Model ${nth} ▾`,
    );
  },
);

// --- A draft follows a change made elsewhere (upstream #20886) -----------------

/** The models the scenario names, as the fake MC lists them. */
const MODELS: Record<string, { instanceId: string; model: string; label: string }> = {
  "gpt-5": { instanceId: "codex", model: "gpt-5", label: "GPT-5" },
  "gpt-5-codex": { instanceId: "codex", model: "gpt-5-codex", label: "GPT-5 Codex" },
  "claude-opus": { instanceId: "claude", model: "opus", label: "Opus" },
};

const row = (id: string, title: string, updatedAt: string) => ({
  id,
  projectId: "p1",
  title,
  updatedAt,
  session: { status: "idle" },
  latestTurn: null,
});

/** Thread two sits below thread one; Alt+Down and Alt+Up move between them. */
async function switchTo(ctx: World, id: "t1" | "t2"): Promise<void> {
  await pressKey(ctx, id === "t2" ? "Alt+Down" : "Alt+Up");
  await settle(ctx);
  expect(composer(ctx).target).toBe(`thread:${id}`);
}

async function pickModel(ctx: World, name: string): Promise<void> {
  await pressKey(ctx, "Ctrl+Shift+M");
  await settle(ctx);
  expect(select(ctx)).toMatchObject({ open: true, kind: "model", status: "ready" });
  await chooseInPicker(ctx, MODELS[name]!.label);
  expect(composer(ctx).selectedModel).toBe(MODELS[name]!.model);
}

/** The thread's own row now runs `name`, as when a turn ran on it or another client changed it. */
function runThreadOn(ctx: World, id: string, name: string): void {
  const { instanceId, model } = MODELS[name]!;
  const current = ctx.fake!.currentThread(id)!;
  ctx.fake!.emitThread(
    withSelection(current, {
      modelSelection: { instanceId, model },
    } as unknown as Partial<OrchestrationThread>),
  );
}

step(
  "the user picked {string} in the draft of a thread on this client",
  async (ctx: ControlsWorld, name: string) => {
    await restartClient(ctx);
    ctx.fake!.emitShell(
      shell([
        row("t1", "Thread one", "2026-07-13T00:00:02.000Z"),
        row("t2", "Thread two", "2026-07-13T00:00:01.000Z"),
      ] as never),
    );
    ctx.fake!.emitThread({ ...thread(), id: "t2", title: "Thread two" } as never);
    await settle(ctx);
    // Thread two holds a pick its thread has not taken.
    await switchTo(ctx, "t2");
    await pickModel(ctx, "gpt-5-codex");
    await switchTo(ctx, "t1");
    // Here, a pick is taken by the thread, then another is left unsent.
    await pickModel(ctx, "gpt-5-codex");
    runThreadOn(ctx, "t1", "gpt-5-codex");
    await settle(ctx);
    await pickModel(ctx, name);
  },
);

step("then changed the thread to {string} on another client", async (ctx: World, name: string) => {
  // The user is in thread two when the change comes.
  await switchTo(ctx, "t2");
  runThreadOn(ctx, "t1", name);
  await settle(ctx);
});

step("the user returns to the thread here", async (ctx: World) => {
  await switchTo(ctx, "t1");
});

step("the draft is on {string}", (ctx: World, name: string) => {
  const { instanceId, model } = MODELS[name]!;
  expect(composer(ctx)).toMatchObject({ selectedInstanceId: instanceId, selectedModel: model });
});

step("an unsent pick in another thread's draft is kept", async (ctx: World) => {
  await switchTo(ctx, "t2");
  expect(composer(ctx).selectedModel).toBe("gpt-5-codex");
});

// --- Older models (upstream #28076) --------------------------------------------

const codexModel = (slug: string, name: string, isLegacy = false) => ({
  slug,
  name,
  isCustom: false,
  capabilities: null,
  ...(isLegacy ? { isLegacy: true } : {}),
});

const CURRENT = ["GPT-6", "GPT-6 Mini"];
const OLDER = ["GPT-4.1", "GPT-4o", "o3"];

const labels = (ctx: World) => select(ctx).options.map((option) => option.label);

/** A short terminal, so the picker cannot hold the five models and the two other rows. */
const SHORT_ROWS = 12;

step("Codex lists two current models and three it calls legacy", async (ctx: ControlsWorld) => {
  const providers = PROVIDERS.map((provider) =>
    provider.instanceId === "codex"
      ? {
          ...provider,
          models: [
            codexModel("gpt-6", "GPT-6"),
            codexModel("gpt-6-mini", "GPT-6 Mini"),
            codexModel("gpt-4.1", "GPT-4.1", true),
            codexModel("gpt-4o", "GPT-4o", true),
            codexModel("o3", "o3", true),
          ],
        }
      : provider,
  ) as unknown as ReadonlyArray<ServerProvider>;
  await restartClient(ctx, {
    providers,
    detail: { ...thread(), modelSelection: { instanceId: "codex", model: "gpt-6" } } as never,
  });
  await resize(ctx, ctx.columns ?? 100, SHORT_ROWS);
  await settle(ctx);
});

step(
  "the user chooses {string} at the end of Codex's models",
  async (ctx: World, label: string) => {
    await pressKey(ctx, "Ctrl+Shift+M");
    await settle(ctx);
    expect(select(ctx)).toMatchObject({ open: true, kind: "model", status: "ready" });
    // The older models are folded behind the row that ends Codex's models.
    expect(labels(ctx)).toEqual([...CURRENT, label, "Opus"]);
    expect(select(ctx).options[CURRENT.length]!.description).toContain("Codex");
    await chooseInPicker(ctx, label);
  },
);

step(
  "the three older models are listed in place and the row reads {string}",
  (ctx: World, label: string) => {
    const picker = select(ctx);
    expect(picker).toMatchObject({ open: true, kind: "model" });
    expect(labels(ctx)).toEqual([...CURRENT, ...OLDER, label, "Opus"]);
    // The highlight stays on the row the user chose.
    expect(picker.options[picker.index]!.label).toBe(label);
  },
);

step("the list scrolls inside the picker", async (ctx: World) => {
  const shown = () => select(ctx).rows.map((row) => row.index);
  // Not every row fits: the window follows the highlight.
  expect(shown().length).toBeLessThan(select(ctx).options.length);
  expect(shown()).toContain(select(ctx).index);
  while (select(ctx).index > 0) {
    await pressKey(ctx, "Up");
    await settle(ctx);
  }
  expect(shown()).toContain(0);
  expect(shown()).not.toContain(select(ctx).options.length - 1);
});

// --- What the composer shows is what runs ---------------------------------------

interface SelectionWorld extends ControlsWorld {
  /** A change another client made that the MC holds and this client has not heard. */
  movedElsewhere?: OrchestrationThread;
  /** Model saves the MC has been asked for and not yet answered, oldest first. */
  heldSaves?: Array<() => Promise<void>>;
}

/** The MC's refusal of a pick made against a revision the thread has moved on from. */
const selectionStale = (now: OrchestrationThread) => {
  const message = "This thread changed elsewhere. Check it and send again.";
  return Object.assign(new Error(message), {
    cause: {
      message,
      detail: {
        code: "selection-stale",
        selectionRevision: now.selectionRevision,
        modelSelection: now.modelSelection,
      },
    },
  });
};

const selectionOf = (name: string) => {
  const { instanceId, model } = MODELS[name]!;
  return { instanceId, model };
};

step("a thread runs on {string} here", async (ctx: ControlsWorld, name: string) => {
  await restartClient(ctx, {
    detail: { ...thread(), modelSelection: selectionOf(name) } as never,
  });
  expect(composer(ctx).selectedModel).toBe(MODELS[name]!.model);
});

step(
  "a thread runs on {string} on an MC that keeps no selection revision",
  async (ctx: ControlsWorld, name: string) => {
    const { selectionRevision: _none, ...detail } = thread();
    await restartClient(ctx, {
      detail: { ...detail, modelSelection: selectionOf(name) } as never,
    });
    expect(ctx.fake!.currentThread("t1")?.selectionRevision).toBeUndefined();
    expect(composer(ctx).selectedModel).toBe(MODELS[name]!.model);
  },
);

step(
  "the thread is set to {string} before the message goes with that pick",
  async (ctx: World, name: string) => {
    await settle(ctx);
    const calls = ctx.fake!.calls.filter(
      (call) => call.method === "setThreadModel" || call.method === "sendReply",
    );
    expect(calls.map((call) => call.method)).toEqual(["setThreadModel", "sendReply"]);
    expect(calls[0]!.args[1]).toMatchObject(selectionOf(name));
    expect(calls[1]!.args[3]).toMatchObject(selectionOf(name));
    // No revision to send against.
    expect(calls[1]!.args[5]).toBeUndefined();
    expect(ctx.fake!.currentThread("t1")?.modelSelection).toMatchObject(selectionOf(name));
  },
);

step("the composer shows {string}, the thread's own now", (ctx: World, name: string) => {
  expect(composer(ctx).selectedModel).toBe(MODELS[name]!.model);
});

step("the user picked {string} for its next turn", (ctx: World, name: string) =>
  pickModel(ctx, name),
);

// The MC refuses a message picked against an older revision, as it does: the
// rpc.error's detail names the thread's selection now.
step(
  "another client has moved the thread to {string}, which this client has not heard yet",
  (ctx: SelectionWorld, name: string) => {
    const moved = withSelection(ctx.fake!.currentThread("t1")!, {
      modelSelection: selectionOf(name),
    } as unknown as Partial<OrchestrationThread>);
    ctx.movedElsewhere = moved;
    ctx.fake!.override("sendReply", async (...args) => {
      const base = args[5];
      if (base !== undefined && base !== moved.selectionRevision) throw selectionStale(moved);
    });
    // A pick saved when it is made is refused the same way.
    ctx.fake!.override("setThreadModel", async (_threadId, _selection, base) => {
      if (base !== undefined && base !== moved.selectionRevision) throw selectionStale(moved);
      return moved.selectionRevision;
    });
  },
);

// A pick is saved when it is made (upstream #31739), against the revision it was made on.
step("the user picks {string} for its next turn", async (ctx: World, name: string) => {
  // No check that the composer shows it: a pick the MC refuses is gone once it answers.
  await pressKey(ctx, "Ctrl+Shift+M");
  await settle(ctx);
  await chooseInPicker(ctx, MODELS[name]!.label);
});

// A slow link (LAN, Tailscale): each save waits for the scenario to answer it, as the MC
// does, refusing one made against a revision the thread has moved on from.
step("the thread's MC is slow to answer a model change", (ctx: SelectionWorld) => {
  ctx.heldSaves = [];
  ctx.fake!.override("setThreadModel", (threadId, selection, base) => {
    const { promise, resolve, reject } = Promise.withResolvers<number | undefined>();
    ctx.held = (ctx.held ?? 0) + 1;
    ctx.heldSaves!.push(async () => {
      ctx.held! -= 1;
      const now = ctx.fake!.currentThread(threadId)!;
      if (base !== undefined && base !== now.selectionRevision) reject(selectionStale(now));
      else {
        const next = withSelection(now, {
          modelSelection: selection,
        } as unknown as Partial<OrchestrationThread>);
        ctx.fake!.emitThread(next);
        resolve(next.selectionRevision);
      }
      await settle(ctx);
    });
    return promise;
  });
});

step(
  "the user picks {string} and then low effort before the first is saved",
  async (ctx: SelectionWorld, name: string) => {
    await pickModel(ctx, name);
    await pressKey(ctx, "Ctrl+Shift+E");
    await chooseInPicker(ctx, "Low");
    expect(composer(ctx)).toMatchObject({ selectedModel: MODELS[name]!.model, effort: "low" });
    // The second pick waits for the first's answer rather than racing it.
    expect(ctx.heldSaves).toHaveLength(1);
  },
);

step(
  "each pick is saved against the revision the one before it made",
  async (ctx: SelectionWorld) => {
    await ctx.heldSaves!.shift()!();
    expect(ctx.heldSaves).toHaveLength(1);
    await ctx.heldSaves!.shift()!();
    const saved = callsTo(ctx, "setThreadModel");
    expect(saved.map((call) => call.args[2])).toEqual([0, 1]);
    expect(saved[1]!.args[1]).toMatchObject({
      ...selectionOf("gpt-5-codex"),
      options: [{ id: "reasoningEffort", value: "low" }],
    });
  },
);

step(
  "nothing says the thread moved elsewhere, and the composer shows {string} at low effort",
  async (ctx: World, name: string) => {
    await settle(ctx);
    expect(ctx.host!.state.get("status")).not.toMatchObject({ kind: "warning" });
    expect(composer(ctx)).toMatchObject({ selectedModel: MODELS[name]!.model, effort: "low" });
    expect(ctx.fake!.currentThread("t1")!.modelSelection).toMatchObject(selectionOf(name));
  },
);

step(
  "nothing is sent on the user's behalf and {string} stays in the prompt",
  async (ctx: World, text: string) => {
    await settle(ctx);
    // The pick was saved when made (against revision 0, moving the thread to 1); the
    // one message then went with it against 1 and was refused, and nothing else
    // changed the thread for the user.
    const saved = callsTo(ctx, "setThreadModel");
    expect(saved).toHaveLength(1);
    expect(saved[0]!.args[1]).toMatchObject(selectionOf("gpt-5-codex"));
    expect(saved[0]!.args[2]).toBe(0);
    const sent = callsTo(ctx, "sendReply");
    expect(sent).toHaveLength(1);
    expect(sent[0]!.args[3]).toMatchObject(selectionOf("gpt-5-codex"));
    expect(sent[0]!.args[5]).toBe(1);
    expect(composer(ctx).text).toBe(text);
  },
);

step(
  "the composer shows {string} once the change arrives",
  async (ctx: SelectionWorld, name: string) => {
    ctx.fake!.emitThread(ctx.movedElsewhere!);
    await settle(ctx);
    expect(composer(ctx)).toMatchObject({
      selectedInstanceId: MODELS[name]!.instanceId,
      selectedModel: MODELS[name]!.model,
    });
  },
);

step("the user sends {string} without picking a model", async (ctx: World, text: string) => {
  await typeIntoPrompt(ctx, text);
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step(
  "the message names no model, so the turn runs on {string}",
  (ctx: SelectionWorld, name: string) => {
    const sent = callsTo(ctx, "sendReply");
    expect(sent).toHaveLength(1);
    expect(sent[0]!.args[3]).toBeUndefined();
    expect(sent[0]!.args[5]).toBeUndefined();
    // The MC runs the turn on the thread's own selection, which moved.
    expect(ctx.movedElsewhere!.modelSelection).toMatchObject(selectionOf(name));
  },
);

step("the user changes the thread's access to Supervised", async (ctx: World) => {
  await pressKey(ctx, "Ctrl+O");
  await settle(ctx);
  expect(select(ctx).kind).toBe("runtime");
  await chooseInPicker(ctx, "Supervised");
  expect(ctx.fake!.currentThread("t1")?.runtimeMode).toBe("approval-required");
});

step("the composer still shows {string}", (ctx: World, name: string) => {
  expect(composer(ctx).selectedModel).toBe(MODELS[name]!.model);
});

step("a change made on another client after it replaces the pick", async (ctx: World) => {
  runThreadOn(ctx, "t1", "claude-opus");
  await settle(ctx);
  expect(composer(ctx)).toMatchObject({ selectedInstanceId: "claude", selectedModel: "opus" });
});

// A cluster: thread one lives on an MC that keeps no selection revision, thread two on
// one that does. The composer talks to both through one client.
step(
  "one thread is on an MC that keeps no selection revision and another on one that does",
  async (ctx: ControlsWorld) => {
    const { selectionRevision: _none, ...older } = thread();
    await restartClient(ctx, { detail: older as never });
    ctx.fake!.emitShell(
      shell([
        row("t1", "Thread one", "2026-07-13T00:00:02.000Z"),
        row("t2", "Thread two", "2026-07-13T00:00:01.000Z"),
      ] as never),
    );
    ctx.fake!.emitThread({ ...thread(), id: "t2", title: "Thread two" } as never);
    await settle(ctx);
    expect(ctx.fake!.currentThread("t1")?.selectionRevision).toBeUndefined();
    expect(ctx.fake!.currentThread("t2")?.selectionRevision).toBe(0);
  },
);

step("the user changed the first thread's access to Supervised", async (ctx: World) => {
  await pressKey(ctx, "Ctrl+O");
  await settle(ctx);
  await chooseInPicker(ctx, "Supervised");
  // Its MC moved the thread and, keeping no revision, named none.
  expect(ctx.fake!.currentThread("t1")?.runtimeMode).toBe("approval-required");
});

step(
  "the user picked {string} for the second thread's next turn",
  async (ctx: World, name: string) => {
    await switchTo(ctx, "t2");
    await pickModel(ctx, name);
  },
);

step(
  "the second thread's MC answers an access change to it without moving the thread",
  async (ctx: World) => {
    // The pick's own save moved the thread on; the access change must not.
    const before = ctx.fake!.currentThread("t2")?.selectionRevision;
    ctx.fake!.override("setRuntimeMode", async () => undefined);
    await pressKey(ctx, "Ctrl+O");
    await settle(ctx);
    await chooseInPicker(ctx, "Supervised");
    expect(callsTo(ctx, "setRuntimeMode").map((call) => call.args[0])).toEqual(["t1", "t2"]);
    expect(ctx.fake!.currentThread("t2")?.selectionRevision).toBe(before);
  },
);

step(
  "a change made on another client to the second thread replaces the pick",
  async (ctx: World) => {
    runThreadOn(ctx, "t2", "claude-opus");
    await settle(ctx);
    expect(composer(ctx)).toMatchObject({ selectedInstanceId: "claude", selectedModel: "opus" });
  },
);

// --- A new thread's defaults come from the machine that owns the project ---------

interface DefaultsWorld extends ControlsWorld {
  /** This machine's own settings for new threads. */
  localDefaults?: { modelSelection: { instanceId: string; model: string }; runtimeMode: string };
}

step(
  "this machine starts new threads on {string} with full access",
  (ctx: DefaultsWorld, name: string) => {
    ctx.localDefaults = { modelSelection: selectionOf(name), runtimeMode: "full-access" };
  },
);

step(
  "the project's machine starts new threads there on {string} with Supervised access",
  async (ctx: DefaultsWorld, name: string) => {
    const local = ctx.localDefaults!;
    await restartClient(ctx, {
      shellSnapshot: shell(undefined, [
        {
          ...project,
          defaultModelSelection: local.modelSelection,
          newThreadModelSelection: selectionOf(name),
          newThreadRuntimeMode: "approval-required",
        },
      ] as never),
      getServerConfig: async () =>
        ({
          settings: {
            ...DEFAULT_SERVER_SETTINGS,
            defaultModelSelection: local.modelSelection,
            defaultRuntimeMode: local.runtimeMode,
          },
          providers: PROVIDERS,
        }) as never,
    });
  },
);

step("the user starts a new thread in the project", async (ctx: World) => {
  await pressKey(ctx, "Ctrl+N");
  await settle(ctx);
  expect(composer(ctx).routeKind).toBe("draft");
});

step("the draft is on {string} with Supervised access", (ctx: World, name: string) => {
  expect(composer(ctx)).toMatchObject({
    selectedInstanceId: MODELS[name]!.instanceId,
    selectedModel: MODELS[name]!.model,
    runtimeMode: "approval-required",
    runtimeModeLabel: "Supervised",
  });
});

// --- The version an alias runs ------------------------------------------------

/** Claude's models the scenario names; it adds each in turn. */
const offeredByClaude: Array<{ slug: string; name: string; resolvedModel?: string }> = [];

async function offerClaude(ctx: ControlsWorld, model: (typeof offeredByClaude)[number]) {
  offeredByClaude.push(model);
  const models = offeredByClaude.map((entry) => ({
    ...entry,
    isCustom: false,
    capabilities: null,
  }));
  const providers = PROVIDERS.map((provider) =>
    provider.instanceId === "claude" ? { ...provider, models } : provider,
  ) as unknown as ReadonlyArray<ServerProvider>;
  await restartClient(ctx, { providers });
}

step(
  "Claude offers {string} as an alias that runs {string}",
  async (ctx: ControlsWorld, name: string, version: string) => {
    offeredByClaude.length = 0;
    await offerClaude(ctx, { slug: name.toLowerCase(), name, resolvedModel: version });
  },
);

step("Claude offers {string} by its own id", (ctx: ControlsWorld, name: string) =>
  offerClaude(ctx, { slug: "claude-sonnet-4-6", name }),
);

const detailOf = (ctx: World, label: string) =>
  select(ctx).options.find((option) => option.label === label)?.description;

step("{string} is listed as running {string}", (ctx: World, label: string, version: string) => {
  expect(detailOf(ctx, label)).toBe(`Claude · ${version}`);
});

step("{string} is listed without another version", (ctx: World, label: string) => {
  expect(detailOf(ctx, label)).toBe("Claude");
});
