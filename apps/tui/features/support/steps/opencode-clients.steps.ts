// providers/opencode.feature, as the terminal shows it: a resumed OpenCode call reports
// apart from the call before it (upstream #36386), and OpenCode's saved models stay on
// offer while a cold startup probe lists none (upstream #33640).
import { expect } from "bun:test";

import type { ServerProvider } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { PROVIDERS } from "../fakeClient.ts";
import { hostState, settle } from "../threadWorld.ts";
import {
  addItem,
  setItem,
  settleRun,
  startRun,
  sync,
  turns,
  NOW_MS,
  type TurnWorld,
} from "../turnWorld.ts";
import { pressKey, snapshot } from "../world.ts";
import * as DateTime from "effect/DateTime";
import { callsTo, composer, typeIntoPrompt } from "./composer.steps.ts";
import { chooseInPicker, openModelPicker, restartClient, select } from "./controls.steps.ts";

// --- A resumed call gets its own completion report (upstream #36386) ------------------

/** Each OpenCode call to the child and the answer it ends with. */
const CALLS = [
  { id: "call-1", result: "First answer." },
  { id: "task-2", result: "Second answer." },
] as const;

const at = (secondsAgo: number) => DateTime.makeUnsafe(new Date(NOW_MS - secondsAgo * 1000));

/** A call to the child, running, as the MC's projection and the run's item hold it. */
async function callChild(ctx: TurnWorld, id: string, secondsAgo: number): Promise<void> {
  const fixture = await turns(ctx);
  fixture.subagents.push({
    id,
    threadId: "t1",
    runId: null,
    parentNodeId: "node-1",
    origin: "provider_native",
    createdBy: "agent",
    driver: "opencode",
    providerInstanceId: "opencode",
    providerThreadId: null,
    childThreadId: null,
    nativeTaskRef: { nativeId: id },
    prompt: "Check the cart totals",
    title: "Cart check",
    model: null,
    status: "running",
    result: null,
    progress: null,
    startedAt: at(secondsAgo),
    completedAt: null,
    updatedAt: at(secondsAgo),
  });
  await addItem(ctx, "subagent", {
    id: `turn-item:subagent:${id}`,
    subagentId: id,
    origin: "provider_native",
    driver: "opencode",
    providerInstanceId: "opencode",
    childThreadId: null,
    title: "Cart check",
    prompt: "Check the cart totals",
    result: null,
    status: "running",
  });
}

step(
  "the completion report for an earlier call to the same child was lost",
  async (ctx: TurnWorld) => {
    await startRun(ctx, 30);
    await callChild(ctx, "call-1", 30);
    // The parent resumes the same child: a second call, its own report still to come.
    await startRun(ctx, 10);
    await callChild(ctx, "task-2", 10);
    await pressKey(ctx, "Ctrl+X");
    await pressKey(ctx, "a");
    await settle();
    expect(hostState(ctx, "layout").rightPanel).toMatchObject({ kind: "agents", visible: true });
    const rows = hostState(ctx, "agents").rows as ReadonlyArray<{ stateLabel: string }>;
    expect(rows.map((row) => row.stateLabel)).toEqual(["Working", "Working"]);
  },
);

step("the resumed child reports its result", async (ctx: TurnWorld) => {
  const fixture = await turns(ctx);
  for (const { id, result } of CALLS) {
    const entry = fixture.subagents.findIndex((subagent) => subagent.id === id);
    fixture.subagents[entry] = {
      ...fixture.subagents[entry],
      status: "completed",
      result,
      completedAt: at(2),
      updatedAt: at(2),
    };
    await setItem(ctx, `turn-item:subagent:${id}`, { status: "completed", result });
  }
  await sync(ctx);
  await settleRun(ctx, "completed", 12);
});

step(
  "both calls leave the running list and the resumed call shows its own result",
  async (ctx: TurnWorld) => {
    await settle();
    // Neither call is still working in the agents panel, and each ends with its own answer.
    const agents = hostState(ctx, "agents");
    expect(agents.live).toBe(false);
    expect(
      (agents.rows as ReadonlyArray<{ stateLabel: string; activity: string }>).map((row) => [
        row.stateLabel,
        row.activity,
      ]),
    ).toEqual(CALLS.map(({ result }) => ["Completed", result]));
    const screen = await snapshot(ctx);
    for (const { result } of CALLS) expect(screen).toContain(result);
  },
);

// --- Cached models through an empty startup probe (upstream #33640) -------------------

/** The models OpenCode listed before the MC restarted. */
const SAVED = [
  { slug: "openai/gpt-5", name: "OpenAI/GPT-5" },
  { slug: "anthropic/claude-sonnet-4", name: "Anthropic/Claude Sonnet 4" },
] as const;

const STILL_PROBING =
  "OpenCode has not listed its models yet. The models it listed before are offered meanwhile.";

const openCode = (fields: Record<string, unknown>) =>
  [
    ...PROVIDERS,
    {
      instanceId: "opencode",
      driver: "opencode",
      displayName: "OpenCode",
      enabled: true,
      installed: true,
      status: "ready",
      models: SAVED.map(({ slug, name }) => ({ slug, name, isCustom: false, capabilities: null })),
      ...fields,
    },
  ] as unknown as ReadonlyArray<ServerProvider>;

step("the MC restarts with a saved list of OpenCode models", async (ctx: TurnWorld) => {
  await restartClient(ctx as never, { providers: openCode({}) });
});

step("OpenCode is running but reports no models yet", async (ctx: TurnWorld) => {
  // The MC keeps offering the saved list and says why OpenCode is limited.
  await restartClient(ctx as never, {
    providers: openCode({ status: "warning", message: STILL_PROBING }),
  });
});

step("the user can still choose the saved models", async (ctx: TurnWorld) => {
  await openModelPicker(ctx);
  const offered = select(ctx)
    .options.filter((option) => option.description === "OpenCode")
    .map((option) => option.label);
  expect(offered).toEqual(SAVED.map(({ name }) => name));
  for (const { slug, name } of SAVED) {
    if (!select(ctx).open) await openModelPicker(ctx);
    await chooseInPicker(ctx, name);
    expect(composer(ctx)).toMatchObject({ selectedInstanceId: "opencode", selectedModel: slug });
  }
  // A turn runs on the last one chosen.
  await typeIntoPrompt(ctx, "Add tax to the cart");
  await pressKey(ctx, "Enter");
  await settle();
  const sent = callsTo(ctx, "sendReply");
  expect(sent).toHaveLength(1);
  expect(sent[0]!.args[3]).toMatchObject({
    instanceId: "opencode",
    model: "anthropic/claude-sonnet-4",
  });
});
