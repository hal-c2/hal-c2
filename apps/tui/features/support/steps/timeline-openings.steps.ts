// timeline/streaming.feature: what a turn says before the agent has shown anything of it, a
// paragraph that shows while the turn goes on, and a reply that ended without a word.
import { expect } from "bun:test";

import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";

import { PROVIDERS, thread } from "../fakeClient.ts";
import { step } from "../../steps.ts";
import { openThread } from "../threadWorld.ts";
import {
  addItem,
  currentRun,
  itemsOf,
  linesOf,
  messageItem,
  setItem,
  settleRun,
  startRun,
  sync,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { snapshot } from "../world.ts";
import { workingRow } from "./timeline-streaming.steps.ts";

const EMPTY = "(empty response)";
const PARAGRAPH = "The cart adds tax twice, once per line and once on the total.";

// --- a paragraph the agent stopped after ---------------------------------------------------

step("the agent has written a paragraph and stopped writing mid-turn", async (ctx: TurnWorld) => {
  await startRun(ctx, 30);
  // The MC holds the paragraph until it knows it is whole; the reply is there without it.
  await addItem(ctx, "assistant_message", {
    id: "paused",
    text: "",
    streaming: true,
    status: "running",
  });
  expect(await snapshot(ctx)).not.toContain(PARAGRAPH);
});

// The pause is the MC's to notice: it then sends the paragraph of a reply still being written.
step("about 800 milliseconds pass with nothing new", async (ctx: TurnWorld) => {
  await setItem(ctx, "paused", { text: PARAGRAPH, streaming: true });
});

step("the paragraph is shown while the turn is still running", async (ctx: TurnWorld) => {
  expect(linesOf(messageItem(ctx, "paused")).join(" ")).toContain(PARAGRAPH);
  const screen = await snapshot(ctx);
  expect(screen).toContain(PARAGRAPH);
  expect(await workingRow(ctx)).toStartWith("● Working for ");
});

// --- a reply without a word ----------------------------------------------------------------

/** A turn that ended with a reply of no text, with a call before it. */
async function endsWordless(ctx: TurnWorld, reply: string, call: Record<string, unknown>) {
  await startRun(ctx, 60);
  await addItem(ctx, "dynamic_tool", {
    id: `call:${reply}`,
    toolName: "show_page",
    input: {},
    ...call,
  });
  await addItem(ctx, "assistant_message", { id: reply, text: "", streaming: true });
  // One still being written is not called empty either.
  expect(await snapshot(ctx)).not.toContain(EMPTY);
  await setItem(ctx, reply, { streaming: false, status: "completed" });
  await settleRun(ctx, "completed", 30);
}

step(
  "the agent's run rendered a page preview and ended with a reply that has no text",
  (ctx: TurnWorld) =>
    endsWordless(ctx, "rendered", {
      mcpApp: {
        attachmentId: "page-1",
        server: "pages",
        tool: "show_page",
        resourceUri: "ui://pages/cart.html",
      },
    }),
);

step('the reply shows no "(empty response)"', async (ctx: TurnWorld) => {
  expect(await snapshot(ctx)).not.toContain(EMPTY);
  // Nor anything else that stands for its words: only when it was written, and its actions.
  const drawn = itemsOf(ctx, "message").find((item) => item.key === "rendered");
  expect(drawn).toBeDefined();
  expect(linesOf(drawn!)).toEqual([""]);
});

step(
  'a reply with no text in a run that rendered nothing still reads "(empty response)"',
  async (ctx: TurnWorld) => {
    await endsWordless(ctx, "wordless", { output: "done" });
    expect(linesOf(messageItem(ctx, "wordless"))[0]).toBe(EMPTY);
    expect((await snapshot(ctx)).split(EMPTY)).toHaveLength(2);
  },
);

// --- a run whose provider is still starting ------------------------------------------------

const RUN_WORDS = { starting: "● Starting Claude", unknown: "● Starting", thinking: "● Thinking" };
const session = { id: "session-1", driver: "claude", providerInstanceId: "claude" };

/** The live row without how long it has been going. */
const row = async (ctx: TurnWorld) => (await workingRow(ctx)).replace(/ · \d+s$/, "");

step(
  "a thread run is starting or running on Claude and its active attempt has no provider turn yet",
  async (ctx: TurnWorld) => {
    const claude = {
      ...PROVIDERS.find((entry) => entry.instanceId === "claude"),
      instanceId: "claude",
      driver: "claude",
      displayName: "Claude",
      enabled: true,
    };
    await openThread(
      ctx,
      { ...thread(), modelSelection: { instanceId: "claude", model: "opus" } } as never,
      {
        getServerConfig: async () =>
          ({ settings: DEFAULT_SERVER_SETTINGS, providers: [claude] }) as never,
      },
    );
    const fixture = await turns(ctx);
    fixture.providerSessions = [session];
    await startRun(ctx, 5, "starting");
    fixture.attempts = [{ id: "attempt-1", runId: currentRun(ctx), providerTurnId: null }];
    fixture.runs.at(-1)!.activeAttemptId = "attempt-1";
    await sync(ctx);
  },
);

step("the user views the live run row on desktop or mobile", async (ctx: TurnWorld) => {
  expect(await workingRow(ctx)).toMatch(/ · \d+s$/);
});

step(
  'the row says "Starting Claude" (or "Starting" when no provider session is known) instead of "Thinking"',
  async (ctx: TurnWorld) => {
    const fixture = ctx.turns!;
    const run = fixture.runs.at(-1)!;
    for (const status of ["starting", "running"]) {
      run.status = status;
      fixture.providerSessions = [session];
      await sync(ctx);
      expect(await row(ctx)).toBe(RUN_WORDS.starting);
      fixture.providerSessions = [];
      await sync(ctx);
      expect(await row(ctx)).toBe(RUN_WORDS.unknown);
    }
  },
);

step(
  'as soon as the provider emits its first turn update, the label changes to "Thinking"',
  async (ctx: TurnWorld) => {
    const fixture = ctx.turns!;
    fixture.providerSessions = [session];
    fixture.providerTurns = [{ id: "turn-1", runAttemptId: "attempt-1" }];
    await sync(ctx);
    expect(await row(ctx)).toBe(RUN_WORDS.thinking);
    // It thinks until it has something to show, and is at work from then on.
    await addItem(ctx, "command_execution", { input: "git status", status: "running" });
    expect(await workingRow(ctx)).toStartWith("● Working for ");
  },
);

step(
  "runs still preparing a workspace keep showing workspace setup instead",
  async (ctx: TurnWorld) => {
    const fixture = ctx.turns!;
    await settleRun(ctx, "completed", 5);
    await startRun(ctx, 5, "preparing");
    fixture.attempts!.push({ id: "attempt-2", runId: currentRun(ctx), providerTurnId: null });
    fixture.runs.at(-1)!.activeAttemptId = "attempt-2";
    await sync(ctx);
    expect(await row(ctx)).toBe("● Setting up");
    expect(await snapshot(ctx)).not.toContain("Starting");
  },
);
