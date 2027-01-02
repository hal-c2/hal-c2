// features/timeline/plans-and-subagents.feature: what the timeline marks beside the
// conversation. A model or effort that changed, a turn HAL-C2 resumed after a restart, a
// handoff that comes with the next message, and the effort a finished task ran with.
import { expect } from "bun:test";
import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";

import type { TuiAgentRow } from "../../../src/host/agentsState.ts";
import { HANDOFF_PENDING } from "../../../src/timelineMarks.ts";
import { step } from "../../steps.ts";
import { ENVIRONMENT_ID } from "../environment.ts";
import { PROVIDERS, thread as baseThread } from "../fakeClient.ts";
import { chooseCommand } from "../threadUi.ts";
import { clickText, hostState, openThread, recorded } from "../threadWorld.ts";
import {
  addItem,
  itemsOf,
  lastOf,
  linesOf,
  messageItem,
  putCommands,
  setItem,
  settleRun,
  shownItems,
  startRun,
  sync,
  time,
  NOW_MS,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { snapshot } from "../world.ts";
import { openPanel, subagent } from "./agents.steps.ts";
import { prepareHost } from "./composer.steps.ts";
import { chooseInPicker, openModelPicker } from "./controls.steps.ts";
import { reading } from "./timeline-folds.steps.ts";
import { CHILD, listChildThread, startNotifiedRun } from "./timeline-subagents.steps.ts";

/** The words of a mark across the timeline, without the rule it sits in. */
const wordsOf = (item: Parameters<typeof linesOf>[0]) =>
  linesOf(item).join("").replace(/─/g, "").trim();
const marks = (ctx: TurnWorld) => itemsOf(ctx, "notice").map(wordsOf);

// --- a change of model or effort ---------------------------------------------------------

/** What the MC writes on the message's turn item (selection_change.ex) for each next message. */
const CHANGES: Record<string, string> = {
  "Sonnet 5.5 at High effort": "Opus 5.5 → Sonnet 5.5",
  "Opus 5.5 at Low effort": "High → Low",
  "Sonnet 5.5 at Medium effort": "Opus 5.5 High → Sonnet 5.5 Medium",
};

const sendWith = async (ctx: TurnWorld, selectionChange?: string) => {
  const run = await startRun(ctx, 30);
  await addItem(ctx, "user_message", {
    messageId: `message:${run}`,
    inputIntent: "turn_start",
    ...(selectionChange && { selectionChange }),
  });
};

step("the thread's last message was sent with Opus 5.5 at High effort", async (ctx: TurnWorld) => {
  await sendWith(ctx);
  await settleRun(ctx, "completed", 5);
  expect(marks(ctx)).toEqual([]);
});

step(
  new RegExp(`^the user sends the next message with (${Object.keys(CHANGES).join("|")})$`),
  (ctx: TurnWorld, next: string) => sendWith(ctx, CHANGES[next]!),
);

step("the timeline marks {string} above that message", async (ctx: TurnWorld, marker: string) => {
  const items = shownItems(ctx);
  const at = items.indexOf(messageItem(ctx, "message:run-2"));
  expect(wordsOf(items[at - 1]!)).toBe(marker);
  expect(marks(ctx)).toEqual([marker]);
  expect(await snapshot(ctx)).toContain(` ${marker} `);
});

// --- a turn HAL-C2 resumed ---------------------------------------------------------------

const RESUME = "Continue where you left off. Your last turn was cut short.";
const RESUMED: Record<string, { summary: string; prompt: string }> = {
  "the agent's turn": { summary: "HAL-C2 restarted and resumed this turn", prompt: RESUME },
  "only the agent's background work": {
    summary: "HAL-C2 restarted and stopped background work",
    prompt: "HAL-C2 restarted, which ended background work: bun run dev",
  },
};

step(
  new RegExp(
    `^(${Object.keys(RESUMED).join("|")}) was cut off when the MC stopped and continuing after restarts is on$`,
  ),
  async (ctx: TurnWorld & { resumed?: string }, work: string) => {
    ctx.resumed = work;
    await startRun(ctx, 60);
    await settleRun(ctx, work === "the agent's turn" ? "interrupted" : "completed", 10);
  },
);

step(
  "the MC starts again and resumes the thread",
  async (ctx: TurnWorld & { resumed?: string }) => {
    const { summary, prompt } = RESUMED[ctx.resumed!]!;
    // recovery.ex continuation_command.
    await startNotifiedRun(ctx, prompt, {
      source: { kind: "system" },
      outcome: "updated",
      summary,
    });
    Object.assign((await turns(ctx)).messages.at(-1)!, {
      createdBy: "agent",
      creationSource: "server",
    });
    await sync(ctx);
  },
);

step(
  "the timeline says {string} instead of showing a message of the user's",
  async (ctx: TurnWorld, summary: string) => {
    const screen = await snapshot(ctx);
    expect(screen).toContain(summary);
    expect(screen).not.toContain("↩");
    // Only what the user sent themselves.
    expect(itemsOf(ctx, "message").map((item) => item.key)).toEqual(["message:run-1"]);
  },
);

step(
  "opening the notice shows the prompt the agent received",
  async (ctx: TurnWorld & { resumed?: string }) => {
    const { summary, prompt } = RESUMED[ctx.resumed!]!;
    const start = prompt.slice(0, 40);
    expect(await snapshot(ctx)).not.toContain(start);
    await clickText(ctx, summary);
    expect(await snapshot(ctx)).toContain(start);
    await clickText(ctx, summary);
    expect(await snapshot(ctx)).not.toContain(start);
    // And from the keyboard, there and back.
    await chooseCommand(ctx, "Show what HAL-C2 told the agent");
    expect(await snapshot(ctx)).toContain(start);
    await chooseCommand(ctx, "Fold what HAL-C2 told the agent");
    expect(await snapshot(ctx)).not.toContain(start);
  },
);

step(
  "a thread saved the prompt that resumed it after a restart as a user message",
  async (ctx: TurnWorld) => {
    await startRun(ctx, 60);
    Object.assign((await turns(ctx)).messages.at(-1)!, {
      text: RESUME,
      createdBy: "agent",
      creationSource: "server",
    });
    await settleRun(ctx, "completed", 5);
    await startRun(ctx, 30);
    Object.assign((await turns(ctx)).messages.at(-1)!, {
      text: "The tax tests are done",
      createdBy: "agent",
      creationSource: "server",
      senderThreadId: "thread-elsewhere",
    });
    await sync(ctx);
  },
);

step("the user reads the thread", (ctx: TurnWorld) => {
  expect(hostState(ctx, "page").threadId).toBe("t1");
});

// The terminal words both on the message's first line: "↩ from HAL-C2", "▸ Agent · …".
step("the message says {string}", async (ctx: TurnWorld, words: string) => {
  expect(words).toBe("Sent by HAL-C2");
  expect(linesOf(messageItem(ctx, "message:run-1"))[0]).toBe("↩ from HAL-C2");
  expect(await snapshot(ctx)).toContain("↩ from HAL-C2");
});

step(
  "a message another agent sent to the thread still says {string}",
  (ctx: TurnWorld, words: string) => {
    expect(words).toBe("Sent by another agent");
    expect(linesOf(messageItem(ctx, "message:run-2"))).toEqual([
      "▸ Agent · The tax tests are done",
    ]);
  },
);

// --- a handoff to come -------------------------------------------------------------------

/** The thread, on Codex, with the MC's accounts to pick from. */
export const openWithModels = async (ctx: TurnWorld) => {
  prepareHost(ctx);
  await openThread(ctx, baseThread(), {
    providers: PROVIDERS,
    getServerConfig: async () =>
      ({
        settings: DEFAULT_SERVER_SETTINGS,
        providers: PROVIDERS,
        environment: { environmentId: ENVIRONMENT_ID },
      }) as never,
  });
  await turns(ctx);
  await sync(ctx);
};

const ranOnCodex = async (ctx: TurnWorld) => {
  await openWithModels(ctx);
  await startRun(ctx, 30);
  await settleRun(ctx, "completed", 5);
};

const pick = async (ctx: TurnWorld, model: string) => {
  await openModelPicker(ctx);
  await chooseInPicker(ctx, model);
};

const pendingMarks = (ctx: TurnWorld) =>
  marks(ctx).filter((words) => words === HANDOFF_PENDING).length;

const expectPending = async (ctx: TurnWorld) => {
  expect(pendingMarks(ctx)).toBe(1);
  // Below everything that ran: it is what comes next.
  expect(wordsOf(shownItems(ctx).at(-1)!)).toBe(HANDOFF_PENDING);
  expect((await snapshot(ctx)).split(HANDOFF_PENDING)).toHaveLength(2);
};

const expectNone = async (ctx: TurnWorld) => {
  expect(pendingMarks(ctx)).toBe(0);
  expect(await snapshot(ctx)).not.toContain(HANDOFF_PENDING);
};

step("the thread has run on Codex", ranOnCodex);
step("no message has been sent on the thread", openWithModels);

step("the loaded part of the thread's timeline holds only tool calls", async (ctx: TurnWorld) => {
  await ranOnCodex(ctx);
  await putCommands(ctx, 1, 2);
  (await turns(ctx)).messages.length = 0;
  await sync(ctx);
  expect(itemsOf(ctx, "message")).toEqual([]);
  await expectNone(ctx);
});

step("the user picks a Claude model in the composer", (ctx: TurnWorld) => pick(ctx, "Opus"));
step("the user picks the Codex model again", (ctx: TurnWorld) => pick(ctx, "GPT-5"));
step("the user switches the thread to another provider", (ctx: TurnWorld) => pick(ctx, "Opus"));

step(
  "the timeline marks {string} before the next message is sent",
  async (ctx: TurnWorld, marker: string) => {
    expect(marker).toBe(HANDOFF_PENDING);
    await expectPending(ctx);
    expect(recorded(ctx, "sendReply")).toEqual([]);
  },
);

step("the mark is gone", expectNone);

step("the timeline does not mark {string}", async (ctx: TurnWorld, marker: string) => {
  expect(marker).toBe(HANDOFF_PENDING);
  await expectNone(ctx);
});

// As a Given it is a thread that ran on Codex with a Claude model picked since.
step(`the timeline marks "${HANDOFF_PENDING}"`, async (ctx: TurnWorld) => {
  if (!ctx.turns) {
    await ranOnCodex(ctx);
    await pick(ctx, "Opus");
  }
  await expectPending(ctx);
});

step("the user sends the next message and the handoff starts", async (ctx: TurnWorld) => {
  // The MC takes the pick with the message: the run is the new provider's before it starts.
  ctx.thread = {
    ...ctx.thread!,
    modelSelection: { instanceId: "claude", model: "opus" } as never,
  };
  await startRun(ctx, 0, "starting");
  await addItem(ctx, "handoff", {
    id: "handoff",
    status: "running",
    contextHandoffId: "handoff-1",
    fromProviderThreadIds: [],
    toProviderThreadId: "provider-thread-2",
    fromProviderInstanceIds: ["codex"],
    toProviderInstanceId: "claude",
    strategy: "full_thread_summary",
    summary: "Cart tax so far",
  });
});

step(
  "the handoff's row is shown and {string} is gone, before the new provider starts",
  async (ctx: TurnWorld, marker: string) => {
    expect(marker).toBe(HANDOFF_PENDING);
    expect(ctx.turns!.runs.at(-1)!.startedAt).toBeNull();
    expect((await snapshot(ctx)).split("Context handoff")).toHaveLength(2);
    await expectNone(ctx);
    await setItem(ctx, "handoff", { status: "completed" });
    await expectNone(ctx);
  },
);

// --- where a handoff stands ----------------------------------------------------------------

const HANDOFF = {
  contextHandoffId: "handoff-1",
  fromProviderThreadIds: [],
  toProviderThreadId: "provider-thread-2",
  fromProviderInstanceIds: ["codex"],
  toProviderInstanceId: "codex",
  strategy: "full_thread_summary",
  summary: "Cart tax so far",
};
const HANDOFF_ROW = "• Context handoff ✓";

/** The rows as they read down the screen, each by its first line of words, without its time. */
const readsAs = (ctx: TurnWorld): string[] =>
  reading(ctx).map((row) => row.replace(/ for \d.*$/, "").replace(/ {2,}.*$/, ""));

step(
  "the user's message was answered by an attempt that was superseded and handed off its context",
  async (ctx: TurnWorld) => {
    await startRun(ctx, 30);
    await addItem(ctx, "command_execution", { input: "bun test cart" });
    await addItem(ctx, "handoff", { id: "handoff", ...HANDOFF });
    await addItem(ctx, "command_execution", { input: "bun test tax" });
    await addItem(ctx, "assistant_message", { id: "answer", text: "The cart shows tax." });
    await settleRun(ctx, "completed", 5);
  },
);

step("the user's message comes before the superseded attempt's fold", (ctx: TurnWorld) => {
  const rows = readsAs(ctx);
  expect(rows[0]).toContain("Add tax to the cart");
  expect(rows[1]).toBe("▸ Worked");
});

step("the context handoff is shown outside the fold", async (ctx: TurnWorld) => {
  expect(readsAs(ctx).slice(1)).toEqual(["▸ Worked", HANDOFF_ROW, "The cart shows tax."]);
  expect(await snapshot(ctx)).toContain(HANDOFF_ROW);
});

step("the fold starts at the attempt's first output", async (ctx: TurnWorld) => {
  await clickText(ctx, "▸ Worked");
  // Opened, it holds the attempt's work, still under the message and before the handoff.
  const rows = readsAs(ctx);
  expect(rows[0]).toContain("Add tax to the cart");
  expect(rows[1]).toBe("▾ Worked");
  expect(rows[2]).toBe("▸ Ran 2 commands");
  expect(rows.at(-2)).toBe(HANDOFF_ROW);
});

step(
  "the provider's conversation of the thread can no longer be resumed",
  async (ctx: TurnWorld) => {
    await startRun(ctx, 120);
    await addItem(ctx, "command_execution", { input: "bun test cart" });
    await addItem(ctx, "error", { failure: { class: "provider", message: "Codex went away" } });
    await settleRun(ctx, "failed", 5);
  },
);

// As the MC sends it (`Handoff.mark/5`): the message's place and the new run's id, written
// once the resume failed, after the message was.
step("the user sends the next message", async (ctx: TurnWorld) => {
  const run = await startRun(ctx, 30);
  const fixture = ctx.turns!;
  await addItem(ctx, "user_message", {
    id: `turn-item:user:message:${run}`,
    messageId: `message:${run}`,
    inputIntent: "turn_start",
  });
  fixture.attempts = [{ id: "attempt-2", runId: run, providerTurnId: "turn-2" }];
  fixture.runs.at(-1)!.activeAttemptId = "attempt-2";
  await addItem(ctx, "handoff", {
    id: `turn-item:handoff:${run}`,
    ordinal: fixture.items.at(-1)!.ordinal,
    ...HANDOFF,
    summary: undefined,
  });
});

const expectAboveMessage = (ctx: TurnWorld) => {
  const rows = readsAs(ctx);
  const at = rows.lastIndexOf(HANDOFF_ROW);
  // On a row of its own, under what the last turn left and right above the message.
  expect(rows[at - 1]).toBe("✗ Error ✗ Failed");
  expect(rows[at + 1]).toContain("Add tax to the cart");
};

step("the thread marks {string} above it", async (ctx: TurnWorld, marker: string) => {
  expectAboveMessage(ctx);
  expect(await snapshot(ctx)).toContain(marker);
  // The mark is no output of the agent's: it has yet to show any.
  expect(await snapshot(ctx)).toContain("Thinking");
});

step("the agent continues from a summary of the thread", async (ctx: TurnWorld) => {
  await addItem(ctx, "command_execution", { input: "bun test tax" });
  await addItem(ctx, "assistant_message", { id: "answer", text: "The cart shows tax." });
  await settleRun(ctx, "completed", 20);
  // The turn that took it settles as any other, its fold below the message.
  expectAboveMessage(ctx);
  expect(readsAs(ctx).slice(-2)).toEqual(["▸ Worked", "The cart shows tax."]);
});

// --- a finished task's effort --------------------------------------------------------------

step("a delegated task finished before the user opened the thread", async (ctx: TurnWorld) => {
  await listChildThread(ctx, [
    {
      ...CHILD,
      modelSelection: {
        instanceId: "codex",
        model: "gpt-5.5",
        options: [{ id: "reasoningEffort", value: "high" }],
      },
    } as typeof CHILD,
  ]);
  (await turns(ctx)).subagents.push(
    subagent(
      { id: "task-1", title: CHILD.title, child: CHILD.id },
      { status: "completed", result: "12 tests added", completedAt: time(NOW_MS - 60_000) },
    ),
  );
  await sync(ctx);
});

step("the user inspects the subagent's lineage", openPanel);

step("its model appears with the effort chosen for that task", async (ctx: TurnWorld) => {
  const row = (hostState(ctx, "agents").rows as ReadonlyArray<TuiAgentRow>).find(
    (each) => each.title.trim() === CHILD.title,
  )!;
  expect(`${row.stateLabel}${row.meta}`).toContain("GPT-5.5 · High");
  expect(await snapshot(ctx)).toContain("GPT-5.5 · High");
});

// --- the names of background subagents -----------------------------------------------------

/** What each description is and the name it reads; a command keeps its own words, path and all. */
const DESCRIBED = [
  ["local_agent", "/root/cart/review_tax_rules", "Review Tax Rules"],
  ["local_agent", "Subagent: Check the docs", "Check the docs"],
  ["local_bash", "/root/bin/watch_docs", "/root/bin/watch_docs"],
] as const;

step(
  'a subagent description containing a filesystem path or a "Subagent:" prefix',
  async (ctx: TurnWorld) => {
    const fixture = await turns(ctx);
    fixture.thread = { ...fixture.thread, activeProviderThreadId: "provider-thread-1" };
    fixture.providerThreads = [
      {
        id: "provider-thread-1",
        driver: "claude",
        providerInstanceId: "claude",
        providerSessionId: null,
        nativeThreadRef: null,
        status: "idle",
        pendingBackgroundTasks: DESCRIBED.map(([taskType, description], index) => ({
          taskId: `task-${index}`,
          taskType,
          description,
        })),
        createdAt: time(0),
        updatedAt: time(0),
      },
    ];
  },
);

step("it is listed as pending background work", async (ctx: TurnWorld) => {
  await startRun(ctx, 30);
});

step("the label is a clean display name", async (ctx: TurnWorld) => {
  // Beside the running turn, then as what the finished turn waits on.
  expect(linesOf(lastOf(ctx, "background"))).toEqual([
    "◌ Background work · 3 running",
    ...DESCRIBED.map(([type, , name]) => `  ${type} · ${name}`),
  ]);
  await settleRun(ctx, "completed", 10);
  expect(linesOf(lastOf(ctx, "background"))).toEqual([
    "◌ Waiting on 2 background tasks · Review Tax Rules, Check the docs",
    "● Running: /root/bin/watch_docs",
  ]);
  const screen = await snapshot(ctx);
  expect(screen).toContain("· Review Tax Rules,");
  expect(screen).toContain("│ Check the docs ");
  expect(screen).not.toContain("Subagent:");
});
