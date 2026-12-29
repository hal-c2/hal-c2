// features/providers/claude.feature on the terminal client: what the user picks for Claude
// and what the composer then says of it. A level Claude Code's own settings cap, a
// subagent's effort before and after Claude reports one, a custom model's thinking, the
// managed skill of a name others define too, and a /compact the usage limit stopped. The MC
// decides each fact (claude/provider.ex, claude/thread_runtime.ex); the fake sends it as the
// MC does and the steps read the screen and what the client sent.
import { expect } from "bun:test";
import { DEFAULT_SERVER_SETTINGS, type ServerProvider } from "@hal-c2/contracts";
import * as DateTime from "effect/DateTime";

import type { TuiAgentRow } from "../../../src/host/agentsState.ts";
import { step } from "../../steps.ts";
import { objectRows } from "../design.ts";
import { thread as baseThread } from "../fakeClient.ts";
import { chooseCommand } from "../threadUi.ts";
import { hostState, openThread, plain, recorded, settle, shownText } from "../threadWorld.ts";
import {
  addItem,
  itemsOf,
  lastOf,
  linesOf,
  messageItem,
  NOW_MS,
  setThread,
  startRun,
  sync,
  time,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { findObject, pressKey, snapshot, typeText } from "../world.ts";
import { openPanel, subagent } from "./agents.steps.ts";
import { composer } from "./composer.steps.ts";
import { chooseInPicker, select } from "./controls.steps.ts";
import { cardOf } from "./subagent-states.steps.ts";
import { CHILD, listChildThread } from "./timeline-subagents.steps.ts";

interface ChoiceWorld extends TurnWorld {
  /** The effort of the parent "t1", in a scenario about its subagent. */
  parentEffort?: string;
  /** When the limit that stopped the thread resets. */
  resetAt?: string;
  /** The managed copy of the skill, which the MC lists for the folder. */
  managed?: { readonly name: string; readonly description: string };
}

const OPUS = { instanceId: "claude", model: "claude-opus-4-7" };
const LEVELS = [
  ["low", "Low"],
  ["medium", "Medium"],
  ["high", "High"],
  ["xhigh", "Extra High"],
  ["max", "Max"],
] as const;

/** Claude's models as the MC lists them: Opus with its efforts, the levels past `cap` marked. */
const claude = (more: Record<string, unknown> = {}, cap?: string) => {
  const at = LEVELS.findIndex(([id]) => id === cap);
  const options = LEVELS.map(([id, label], index) => ({
    id,
    label: at >= 0 && index > at ? `${label} (capped to ${LEVELS[at]![1]})` : label,
    ...(id === "high" ? { isDefault: true } : {}),
  }));
  return [
    {
      instanceId: "claude",
      driver: "claudeAgent",
      displayName: "Claude",
      enabled: true,
      models: [
        {
          slug: OPUS.model,
          name: "Claude Opus 4.7",
          isCustom: false,
          capabilities: {
            optionDescriptors: [{ id: "effort", label: "Effort", type: "select", options }],
          },
        },
      ],
      ...more,
    },
  ] as unknown as ReadonlyArray<ServerProvider>;
};

/** The client open on a Claude thread of an MC that lists `providers`. */
async function openOnClaude(
  ctx: ChoiceWorld,
  providers: ReadonlyArray<ServerProvider>,
  modelSelection: Record<string, unknown> = OPUS,
) {
  // Ctrl+Shift+E reaches the app only from such a terminal.
  ctx.kittyKeyboard = true;
  await openThread(ctx, { ...baseThread(), modelSelection } as never, {
    providers,
    getServerConfig: async () => ({ settings: DEFAULT_SERVER_SETTINGS, providers }) as never,
  });
  await turns(ctx);
}

const effortChip = (ctx: ChoiceWorld) => shownText(findObject(ctx, "composerEffort").get("text"));

/** The model options the one message sent went out with. */
const sentOptions = (ctx: ChoiceWorld, nth = 0) => {
  const [, , , selection] = recorded(ctx, "sendReply")[nth]! as [
    unknown,
    string,
    unknown,
    { options?: ReadonlyArray<{ id: string; value: unknown }> } | undefined,
  ];
  return selection?.options ?? [];
};

async function send(ctx: ChoiceWorld, text: string) {
  await typeText(ctx, text);
  await pressKey(ctx, "Enter");
  await settle();
}

// --- An effort Claude Code's own settings cap ----------------------------------------------------

step("Claude Code's own settings cap the effort at {string}", (ctx: ChoiceWorld, cap: string) =>
  openOnClaude(ctx, claude({}, cap)),
);

step("the user opens the effort choices for a Claude model", async (ctx: ChoiceWorld) => {
  await pressKey(ctx, "Ctrl+Shift+E");
  await settle();
  expect(select(ctx)).toMatchObject({ open: true, title: "effort" });
});

step("{string} is marked as capped at {string}", async (ctx: ChoiceWorld, level: string) => {
  const marked = `${level} (capped to Extra High)`;
  // Only the level above the cap is marked.
  expect(select(ctx).options.map((option) => option.label)).toEqual([
    "Low",
    "Medium",
    "High",
    "Extra High",
    marked,
  ]);
  expect((await objectRows(ctx, "selectOverlay")).join("\n")).toContain(marked);
  await chooseInPicker(ctx, marked);
});

step(
  "a turn sent at {string} is shown as running at {string}",
  async (ctx: ChoiceWorld, level: string) => {
    await send(ctx, "Port the tests");
    // The user's own choice goes out; the MC keeps it with the run and Claude Code caps it.
    const options = [{ id: "effort", value: level.toLowerCase() }];
    expect(sentOptions(ctx)).toEqual(options);
    await setThread(ctx, { modelSelection: { ...OPUS, options } });
    await startRun(ctx, 5);
    expect(composer(ctx).effort).toBe("max");
    expect(effortChip(ctx)).toBe("effort Max → Extra High ▾");
    expect(await snapshot(ctx)).toContain("effort Max → Extra High ▾");
  },
);

// --- A subagent's own effort -----------------------------------------------------------------------

/** A thread's selection as the MC keeps it: a subagent's has no effort until Claude reports one. */
const runsAt = (effort?: string) => ({
  ...OPUS,
  ...(effort === undefined ? {} : { options: [{ id: "effort", value: effort }] }),
});

/** "t1", at `parent`, has a Claude subagent whose own thread runs at `effort`. */
async function withSubagent(
  ctx: ChoiceWorld,
  parent: string,
  fields: Record<string, unknown>,
  effort?: string,
) {
  await openOnClaude(ctx, claude(), runsAt(parent));
  await startRun(ctx, 60);
  await listChildThread(ctx, [{ ...CHILD, modelSelection: runsAt(effort) } as typeof CHILD]);
  const shared = {
    origin: "provider_native",
    driver: "claudeAgent",
    providerInstanceId: "claude",
    model: OPUS.model,
    childThreadId: CHILD.id,
    title: CHILD.title,
    prompt: CHILD.title,
    ...fields,
  };
  (await turns(ctx)).subagents.push(
    subagent({ id: "task-1", title: CHILD.title, child: CHILD.id }, shared),
  );
  await addItem(ctx, "subagent", { result: null, ...shared, id: "card-1", subagentId: "task-1" });
}

const subagentRow = (ctx: ChoiceWorld) => {
  const row = (hostState(ctx, "agents").rows as ReadonlyArray<TuiAgentRow>).find(
    (each) => each.title.trim() === CHILD.title,
  )!;
  return `${row.stateLabel}${row.meta}`;
};

step(
  "the agent of {string} starts a Claude subagent whose agent definition sets its own effort",
  (ctx: ChoiceWorld, id: string) => {
    expect(id).toBe("t1");
  },
);

step(
  "{string} runs with effort {string}",
  async (ctx: ChoiceWorld, _id: string, effort: string) => {
    await withSubagent(ctx, effort, { status: "running" });
    expect(effortChip(ctx)).toContain("High");
    // Beside its parent it names its model and no effort.
    expect(cardOf(ctx, CHILD.title)).not.toMatch(/High|Medium|Low/);
    await openPanel(ctx);
    expect(subagentRow(ctx)).toContain("Opus");
    expect(subagentRow(ctx)).not.toMatch(/High|Medium|Low/);
    await pressKey(ctx, "Esc");
  },
);

step("it shows no effort until Claude reports the one it uses", async (ctx: ChoiceWorld) => {
  expect(composer(ctx).selectedModel).toBe(OPUS.model);
  expect(composer(ctx).effort).toBeNull();
  expect(effortChip(ctx)).toContain("—");
  // Claude reports it: the MC keeps it as the subagent's thread's own.
  const reported = { modelSelection: runsAt("low") };
  const { threads, ...rest } = ctx.fake!.latestShell();
  ctx.fake!.emitShell({
    ...rest,
    threads: threads.map((row) => (row.id === CHILD.id ? { ...row, ...reported } : row)),
  } as never);
  ctx.fake!.emitThread({ ...baseThread(), ...CHILD, ...reported } as never);
  await settle();
  expect(composer(ctx).effort).toBe("low");
  expect(effortChip(ctx)).toContain("Low");
});

step(
  "a Claude subagent uses a different effort from its parent without an explicit effort in the Agent call",
  (ctx: ChoiceWorld) =>
    withSubagent(
      ctx,
      "high",
      { status: "completed", result: "No findings.", completedAt: time(NOW_MS - 10_000) },
      "medium",
    ),
);

step("the user inspects the completed subagent", openPanel);

step("its reported effort appears alongside its model", async (ctx: ChoiceWorld) => {
  expect(subagentRow(ctx)).toContain("Opus 4.7 · Medium");
  expect(await snapshot(ctx)).toContain("Opus 4.7 · Medium");
});

// --- A custom model's thinking ---------------------------------------------------------------------

const CUSTOM = { instanceId: "claude", model: "my-proxy-model" };

step("a custom Claude model is absent from the model catalogue", (ctx: ChoiceWorld) =>
  openOnClaude(
    ctx,
    claude({
      models: [
        {
          slug: CUSTOM.model,
          name: CUSTOM.model,
          isCustom: true,
          // Nothing says whether it thinks, so the MC sends no current value.
          capabilities: {
            optionDescriptors: [{ id: "thinking", label: "Thinking", type: "boolean" }],
          },
        },
      ],
    }),
    CUSTOM,
  ),
);

/** The options picker's one row, then chosen: it turns the setting over. */
async function turnThinking(ctx: ChoiceWorld, shown: string) {
  await chooseCommand(ctx, "Change model options");
  await settle();
  expect(select(ctx).options.map((option) => option.label)).toEqual([`Thinking: ${shown}`]);
  await chooseInPicker(ctx, `Thinking: ${shown}`);
}

step("the user explicitly enables or disables thinking", async (ctx: ChoiceWorld) => {
  // Not chosen, it is the model's own to decide: nothing is sent for it.
  await send(ctx, "As it comes");
  await turnThinking(ctx, "default");
  await send(ctx, "Think");
  await turnThinking(ctx, "on");
  await send(ctx, "Just do it");
});

step("Claude receives that choice", (ctx: ChoiceWorld) => {
  expect(recorded(ctx, "sendReply").map(([, text]) => text)).toEqual([
    "As it comes",
    "Think",
    "Just do it",
  ]);
  expect([0, 1, 2].map((nth) => sentOptions(ctx, nth))).toEqual([
    [],
    [{ id: "thinking", value: true }],
    [{ id: "thinking", value: false }],
  ]);
});

// --- Ultracode ------------------------------------------------------------------------------------

/** The models as the MC lists them (claude/provider.ex): Ultracode is a switch beside the effort. */
const withUltracode = (names: ReadonlyArray<readonly [name: string, ultracode: boolean]>) =>
  claude({
    models: names.map(([name, ultracode]) => ({
      slug: `claude-${name.toLowerCase().replaceAll(/[ .]/g, "-")}`,
      name: `Claude ${name}`,
      isCustom: false,
      capabilities: {
        optionDescriptors: [
          {
            id: "effort",
            label: "Reasoning",
            type: "select",
            options: LEVELS.map(([id, label]) => ({
              id,
              label,
              ...(id === "high" ? { isDefault: true } : {}),
            })),
          },
          { id: "fastMode", label: "Fast Mode", type: "boolean" },
          ...(ultracode ? [{ id: "ultracode", label: "Ultracode", type: "boolean" }] : []),
        ],
      },
    })),
  });

const optionLabels = (ctx: ChoiceWorld) => select(ctx).options.map((option) => option.label);

step(
  /^the user opens the options for ((?:Opus|Sonnet|Haiku) [\d.]+)$/,
  async (ctx: ChoiceWorld, name: string) => {
    const models = withUltracode([
      ["Opus 5.5", true],
      ["Sonnet 5.5", true],
      ["Haiku 5.5", true],
      ["Sonnet 5", false],
    ]);
    const { slug } = models[0]!.models.find((model) => model.name === `Claude ${name}`)!;
    await openOnClaude(ctx, models, { instanceId: "claude", model: slug });
    await chooseCommand(ctx, "Change model options");
    await settle();
  },
);

step("Ultracode can be turned on or off at every reasoning level", async (ctx: ChoiceWorld) => {
  expect(optionLabels(ctx)).toEqual(["Reasoning: High", "Fast Mode: off", "Ultracode: off"]);
  await pressKey(ctx, "Esc");
  let sent = 0;
  const expectSent = async (effort: string, ultracode: boolean) => {
    await send(ctx, `Message ${sent}`);
    const options = Object.fromEntries(
      sentOptions(ctx, sent++).map(({ id, value }) => [id, value]),
    );
    expect(options).toMatchObject({ effort, ultracode });
  };
  // The palette's command, which opened it the first time.
  const openOptions = async () => {
    ctx.host!.dispatch("composer.optionsPicker.toggle");
    await settle();
  };
  const turnOver = async (level: string, shown: string) => {
    await openOptions();
    expect(optionLabels(ctx)).toContain(`Reasoning: ${level}`);
    await chooseInPicker(ctx, `Ultracode: ${shown}`);
  };
  for (const [id, label] of LEVELS) {
    await openOptions();
    await chooseInPicker(
      ctx,
      optionLabels(ctx).find((row) => row.startsWith("Reasoning"))!,
    );
    await chooseInPicker(ctx, label);
    await turnOver(label, "off");
    await expectSent(id, true);
    await turnOver(label, "on");
    await expectSent(id, false);
  }
});

step("there is no Ultracode option", (ctx: ChoiceWorld) => {
  expect(optionLabels(ctx)).toEqual(["Reasoning: High", "Fast Mode: off"]);
});

// --- The managed skill -----------------------------------------------------------------------------

step(
  "Claude's system skills include a skill also defined by the user and project",
  async (ctx: ChoiceWorld) => {
    const cwd = "/workspace/project-one";
    ctx.managed = { name: "review", description: "Managed review" };
    const skill = (path: string, description: string) => ({
      name: "review",
      description,
      path: `${path}/.claude/skills/review/SKILL.md`,
      enabled: true,
    });
    await openOnClaude(
      ctx,
      claude({
        // The MC settles which one a folder gets; what the entry itself lists comes after it.
        skills: [skill("/home/ana", "My review")],
        workspaceSnapshots: [
          {
            cwd,
            checkedAt: "2026-09-23T08:00:00Z",
            slashCommands: [],
            skills: [skill("/etc/claude-code", ctx.managed.description)],
          },
        ],
      }),
    );
    ctx.fake!.emitThread({ ...ctx.thread!, worktreePath: cwd });
    await settle();
  },
);

step("the user chooses that skill in the composer", async (ctx: ChoiceWorld) => {
  await typeText(ctx, "Please ");
  // A key of its own, as typed: it opens the menu.
  await typeText(ctx, "$");
  await settle();
  expect(select(ctx)).toMatchObject({ open: true, title: "skills" });
});

step("the managed version is offered and used", async (ctx: ChoiceWorld) => {
  const { name, description } = ctx.managed!;
  expect(select(ctx).options.map((o) => [o.label, o.description])).toEqual([
    [`$${name}`, description],
  ]);
  expect((await objectRows(ctx, "selectOverlay")).join("\n")).toContain(description);
  await chooseInPicker(ctx, `$${name}`);
  await send(ctx, "this");
  expect(recorded(ctx, "sendReply").map(([, text]) => text)).toEqual([`Please $${name} this`]);
});

// --- Context use without a compaction point -------------------------------------------------------

step("Claude has automatic compaction turned off", (ctx: ChoiceWorld) =>
  openOnClaude(ctx, claude()),
);

step("the user checks context usage", async (ctx: ChoiceWorld) => {
  const fixture = await turns(ctx);
  fixture.thread = { ...fixture.thread, activeProviderThreadId: "provider-thread-1" };
  fixture.providerThreads = [
    {
      id: "provider-thread-1",
      driver: "claudeAgent",
      providerInstanceId: "claude",
      providerSessionId: null,
      nativeThreadRef: null,
      status: "idle",
      contextUsage: { usedTokens: 420_000, maxTokens: 1_000_000 },
      createdAt: time(NOW_MS - 3_600_000),
      updatedAt: time(NOW_MS),
    },
  ];
  await sync(ctx);
});

step(
  "the user sees the current usage without a predicted compaction point",
  async (ctx: ChoiceWorld) => {
    expect(plain(hostState(ctx, "timeline").context)).toBe("context  ▓▓▓░░░░░ 42% · 420k/1m");
    const screen = await snapshot(ctx);
    expect(screen).toContain("42% · 420k/1m");
    expect(screen).not.toContain("compacts");
  },
);

// --- A /compact the usage limit stopped ----------------------------------------------------------

const QUEUED = "Then run the tests";
const STOPPED = "Error during compaction: You've hit your session limit.";

step(
  "the user sent {string} to a Claude thread with a queued message after it",
  async (ctx: ChoiceWorld, command: string) => {
    await openOnClaude(ctx, claude());
    const fixture = await turns(ctx);
    await startRun(ctx, 60);
    fixture.messages.at(-1)!.text = command;
    await startRun(ctx, 30, "queued");
    fixture.messages.at(-1)!.text = QUEUED;
    await sync(ctx);
    expect(linesOf(messageItem(ctx, "message:run-2"))).toEqual(["⏸ queued", QUEUED]);
  },
);

step(
  "Claude stops the compaction because the usage limit was reached",
  async (ctx: ChoiceWorld) => {
    const fixture = await turns(ctx);
    const [compaction, queued] = fixture.runs;
    const at = time(NOW_MS - 5000);
    ctx.resetAt = new Date(NOW_MS + 3_600_000).toISOString();
    fixture.items.push({
      id: "compaction",
      threadId: "t1",
      runId: "run-1",
      nodeId: null,
      providerThreadId: null,
      providerTurnId: null,
      nativeItemRef: null,
      parentItemId: null,
      ordinal: 0,
      status: "failed",
      title: null,
      startedAt: at,
      completedAt: at,
      updatedAt: at,
      type: "error",
      failure: { class: "usage_limit", message: STOPPED, code: null, retryable: false },
    });
    Object.assign(compaction!, { status: "failed", completedAt: at });
    // What the MC does with a queue behind a limit: it waits for the reset.
    queued!.queueHeld = true;
    await sync(ctx);
    const shell = ctx.fake!.latestShell();
    ctx.fake!.emitShell({
      ...shell,
      threads: shell.threads.map((row) => ({
        ...row,
        session: { status: "error", lastError: STOPPED },
        latestTurn: ctx.thread!.latestTurn,
        modelSelection: OPUS,
        lastErrorClass: "usage_limit",
        usageLimitResetAt: ctx.resetAt,
        updatedAt: DateTime.formatIso(at),
      })),
    } as never);
    await settle();
  },
);

step("the turn ends failed on a usage limit", async (ctx: ChoiceWorld) => {
  expect(itemsOf(ctx, "notice")).toHaveLength(1);
  const [notice, ...offers] = linesOf(lastOf(ctx, "notice"));
  // As a limit, not a failed compaction: when it resets and how the thread goes on.
  expect(notice).toBe("⚠ Usage limit reached · resets 11:00 AM");
  expect(offers.join("\n")).toContain("Resume at the reset");
  const screen = await snapshot(ctx);
  expect(screen).toContain(notice!);
  expect(screen).not.toContain("Working");
});

step("the queued message stays held until the limit resets", async (ctx: ChoiceWorld) => {
  expect(linesOf(messageItem(ctx, "message:run-2"))).toEqual(["⏸ queued · held", QUEUED]);
  expect(await snapshot(ctx)).toContain("⏸ queued · held");
  // Nothing here sends it on: the MC starts it once the limit resets.
  expect(recorded(ctx, "sendReply")).toEqual([]);
  ctx.nowMs = Date.parse(ctx.resetAt!) + 1000;
  Object.assign(ctx.turns!.runs[1]!, {
    status: "running",
    queueHeld: false,
    startedAt: time(ctx.nowMs),
  });
  await sync(ctx);
  expect(linesOf(messageItem(ctx, "message:run-2")).join("\n")).not.toContain("queued");
});
