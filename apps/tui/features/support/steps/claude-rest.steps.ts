// features/providers/claude.feature on the terminal client, the rest: the plan the Providers
// page names, the monthly spending window on the limits page, the context meter's compaction
// point, Claude's goal as a row of the timeline, the refusal of /goal pause and resume, a
// proxy's cooldown on a thread's error, and the notice that Claude's settings limited Full
// access. The fake MC sends what the MC's Claude runtime emits (claude/thread_runtime.ex,
// claude/provider.ex, provider_usage_limits/claude.ex); the steps check what the TUI shows
// and sends.
import { expect } from "bun:test";
import { ProviderInstanceId } from "@hal-c2/contracts";
import * as DateTime from "effect/DateTime";

import { step } from "../../steps.ts";
import { project, shell } from "../fakeClient.ts";
import {
  chooseRow,
  connected,
  fixture,
  pageText,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import {
  deferred,
  hostState,
  plain,
  clickText,
  recorded,
  settle,
  updateThread,
} from "../threadWorld.ts";
import {
  addItem,
  itemsOf,
  linesOf,
  NOW_MS,
  settleRun,
  startRun,
  sync,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { pressKey, snapshot, typeText, type World } from "../world.ts";
import { runPaletteCommand } from "./controls.steps.ts";

interface ClaudeRestWorld extends TurnWorld, SettingsWorld {
  subscription?: string;
  compactAt?: number;
  proxyResetAt?: string | null;
  goalSent?: string;
  /** The goal as the MC keeps it once the command ran. */
  goalCommand?: string;
}

const time = (ms: number) => DateTime.makeUnsafe(new Date(ms));
const iso = (ms: number) => new Date(ms).toISOString();

// --- The plan the account is on ---------------------------------------------------------------

/** What the MC calls each subscription `claude auth status` reports (claude/provider.ex). */
// The label the MC's usage probe puts on `auth` for each subscription id `initialize` reports
// (HalC2.ProviderUsageLimits.Claude.account/2, tested in provider_usage_limits_test.exs).
const PLANS: Record<string, string> = {
  claude_max_5x_subscription: "Claude Max Subscription",
  max5: "Claude Max Subscription",
  claude_max_20x_subscription: "Claude Ultra Subscription",
  max20: "Claude Ultra Subscription",
  max: "Claude Max Subscription",
};

const claudeEntry = (extra: Record<string, unknown>) => ({
  instanceId: ProviderInstanceId.make("claudeAgent"),
  driver: "claudeAgent",
  displayName: "Claude",
  enabled: true,
  installed: true,
  status: "ready",
  models: [],
  ...extra,
});

step(
  "the Claude CLI is signed in with the {string} subscription",
  (ctx: ClaudeRestWorld, subscription: string) => {
    ctx.subscription = subscription;
  },
);

step("Claude's usage has been checked", async (ctx: ClaudeRestWorld) => {
  const label = PLANS[ctx.subscription!];
  expect(label, `no plan for ${ctx.subscription}`).toBeDefined();
  fixture(ctx).local.providers = [
    claudeEntry({ auth: { status: "authenticated", type: ctx.subscription, label } }),
  ] as never;
  await connected(ctx);
  await runPaletteCommand(ctx, "Providers");
  expect(sectionState(ctx).id).toBe("providers");
  await chooseRow(ctx, "Claude");
});

step("Claude shows the plan as {string}", (ctx: ClaudeRestWorld, plan: string) => {
  expect(pageText(ctx)).toContain(`Plan: ${plan}`);
});

// --- The monthly spending limit -----------------------------------------------------------------

step("the Claude account has a monthly spending limit, 40 percent used", (ctx: ClaudeRestWorld) => {
  ctx.nowMs = Date.parse("2026-09-23T10:00:00.000Z");
  fixture(ctx);
  ctx.fake!.settings.usageLimits = {
    sources: [],
    providers: [
      claudeEntry({
        auth: { status: "authenticated", email: "me@example.com" },
        usageLimits: {
          checkedAt: iso(ctx.nowMs),
          windows: [
            {
              id: "monthly",
              kind: "monthly",
              label: "Monthly",
              usedPercent: 40,
              resetsAt: "2026-10-01T00:00:00.000Z",
            },
          ],
        },
      }),
    ] as never,
  };
});

step("the user opens the limits view", async (ctx: ClaudeRestWorld) => {
  await connected(ctx);
  await runPaletteCommand(ctx, "Usage limits");
  expect(sectionState(ctx).id).toBe("usageLimits");
});

step(
  "Claude shows a monthly window at 40 percent with its reset date",
  async (ctx: ClaudeRestWorld) => {
    // The page counts what is left, and says when the window resets (here in 7d 14h).
    const lines = sectionState(ctx).lines.map((line) => line.trim());
    expect(lines).toContain("Claude · 1 account");
    expect(lines).toContain("Monthly: 60% left");
    expect(lines).toContain("Claude · 60% left · resets in 7d 14h");
    expect(await snapshot(ctx)).toContain("Monthly: 60% left");
  },
);

// --- The context meter --------------------------------------------------------------------------

/** Claude's provider thread with the context it used: the MC compacts 33,000 before `compactAt`. */
async function reportClaudeUsage(ctx: TurnWorld, compactAt: number | null) {
  const fixture = await turns(ctx);
  fixture.thread = { ...fixture.thread, activeProviderThreadId: "provider-thread-1" };
  fixture.providerThreads = [
    {
      id: "provider-thread-1",
      driver: "claudeAgent",
      providerInstanceId: "claudeAgent",
      providerSessionId: null,
      nativeThreadRef: null,
      status: "idle",
      contextUsage: {
        usedTokens: 120_000,
        maxTokens: 1_000_000,
        ...(compactAt === null ? {} : { autoCompactThreshold: compactAt - 33_000 }),
      },
      createdAt: time(NOW_MS - 3_600_000),
      updatedAt: time(NOW_MS),
    },
  ];
  await sync(ctx);
}

const meter = (ctx: World) => plain(hostState(ctx, "timeline").context);

step(
  /^Claude is set to compact the conversation at ([\d,]+) tokens on a model with a larger window$/,
  async (ctx: ClaudeRestWorld, size: string) => {
    ctx.compactAt = Number(size.replaceAll(",", ""));
    await turns(ctx);
  },
);

step("the user looks at the context meter", async (ctx: ClaudeRestWorld) => {
  await reportClaudeUsage(ctx, ctx.compactAt!);
});

step(
  /^it says the conversation compacts at about ([\d,]+) tokens$/,
  async (ctx: ClaudeRestWorld, size: string) => {
    const at = Number(size.replaceAll(",", ""));
    expect(at).toBe(ctx.compactAt! - 33_000);
    expect(meter(ctx)).toBe(`context  ▓░░░░░░░ 12% · 120k/1m · compacts ~${at / 1000}k`);
    expect(await snapshot(ctx)).toContain(`compacts ~${at / 1000}k`);
  },
);

step(
  "Auto-compact after is blank and CLAUDE_CODE_AUTO_COMPACT_WINDOW is {int}",
  async (ctx: ClaudeRestWorld, size: number) => {
    ctx.compactAt = size;
    await turns(ctx);
  },
);

step("the user checks Claude's context meter", async (ctx: ClaudeRestWorld) => {
  await reportClaudeUsage(ctx, ctx.compactAt!);
});

step(
  "the compaction marker uses the {int} token window",
  async (ctx: ClaudeRestWorld, size: number) => {
    expect(size).toBe(ctx.compactAt!);
    expect(meter(ctx)).toEndWith(`· compacts ~${(size - 33_000) / 1000}k`);
    expect(await snapshot(ctx)).toContain(`compacts ~${(size - 33_000) / 1000}k`);
  },
);

step("CLAUDE_CODE_AUTO_COMPACT_WINDOW is {int}", async (ctx: ClaudeRestWorld, size: number) => {
  ctx.compactAt = size;
  await turns(ctx);
});

step(
  "the user sets Auto-compact after to {int} and starts Claude",
  async (ctx: ClaudeRestWorld, size: number) => {
    // The window is the instance's own setting; Claude starts with it and the MC reports it.
    ctx.compactAt = size;
    await reportClaudeUsage(ctx, size);
  },
);

step(
  "Claude and the context meter both use {int} tokens",
  async (ctx: ClaudeRestWorld, size: number) => {
    expect(meter(ctx)).toEndWith(`· compacts ~${(size - 33_000) / 1000}k`);
    expect(await snapshot(ctx)).toContain(`compacts ~${(size - 33_000) / 1000}k`);
  },
);

// --- Claude's goal ------------------------------------------------------------------------------

const BASE = { id: "provider-thread-1", driver: "claudeAgent", providerInstanceId: "claudeAgent" };

/** The provider thread as the MC keeps it, holding the goal Claude works toward. */
async function setGoal(ctx: TurnWorld, goal: Record<string, unknown> | null) {
  const fixture = await turns(ctx);
  fixture.thread = { ...fixture.thread, activeProviderThreadId: BASE.id };
  fixture.providerThreads = [
    {
      ...BASE,
      providerSessionId: null,
      nativeThreadRef: null,
      status: "idle",
      ...(goal === null ? {} : { goal }),
      createdAt: time(NOW_MS),
      updatedAt: time(NOW_MS),
    },
  ];
  await sync(ctx);
}

const goalRow = (ctx: TurnWorld) => itemsOf(ctx, "goal").flatMap(linesOf);

/** Type a command into the prompt and send it; the MC's answer is the override's. */
async function sendCommand(ctx: ClaudeRestWorld, input: string, answer: () => Promise<void>) {
  const sent = deferred();
  ctx.fake!.override("sendReply", async (...args: unknown[]) => {
    ctx.goalSent = JSON.stringify(args);
    await answer();
    sent.resolve();
  });
  await typeText(ctx, input);
  await settle();
  await pressKey(ctx, "Enter");
  await settle();
  // A "/" opens the command menu: the first Enter picks the command, the next sends it.
  if (!ctx.goalSent) await pressKey(ctx, "Enter");
  await sent.promise;
  await settle();
}

const OBJECTIVE = "make the tests pass";

step(
  'the user sends "/goal" with an objective in a Claude thread',
  async (ctx: ClaudeRestWorld) => {
    await openClaudeThread(ctx);
    await sendCommand(ctx, `/goal ${OBJECTIVE}`, async () => {
      // Claude's answer to /goal names the goal; its Stop hook then checks it once.
      await setGoal(ctx, {
        objective: OBJECTIVE,
        status: "active",
        checks: 1,
        lastCheck: "the tests still fail",
      });
    });
  },
);

step(
  "the goal's state and the number of checks show in the thread",
  async (ctx: ClaudeRestWorld) => {
    expect(ctx.goalSent).toContain(`/goal ${OBJECTIVE}`);
    expect(goalRow(ctx)).toEqual([`◎ Goal active · ${OBJECTIVE} · 1 check`]);
    expect(await snapshot(ctx)).toContain(`Goal active · ${OBJECTIVE} · 1 check`);
  },
);

step(
  "the goal shows complete only when Claude ends the turn normally",
  async (ctx: ClaudeRestWorld) => {
    // A Stop hook of the user's ends the turn first: Claude never ran the goal's check.
    await settleRun(ctx, "completed", 30);
    expect(goalRow(ctx)).toEqual([`◎ Goal active · ${OBJECTIVE} · 1 check`]);
    await setGoal(ctx, { objective: OBJECTIVE, status: "complete", checks: 1 });
    expect(goalRow(ctx)).toEqual([`◎ Goal complete · ${OBJECTIVE} · 1 check`]);
  },
);

const SURVEY = "survey the repo in the background";

/** A Claude thread whose run is working, as `openClaudeThread` of claude.steps.ts leaves it. */
async function openClaudeThread(ctx: ClaudeRestWorld) {
  await turns(ctx);
  await updateThread(ctx, () => ({
    modelSelection: {
      instanceId: ProviderInstanceId.make("claudeAgent"),
      model: "claude-opus-5-5",
    },
  }));
  await startRun(ctx, 30);
}

step('a Claude thread is working on a "/goal" objective', async (ctx: ClaudeRestWorld) => {
  await openClaudeThread(ctx);
  await setGoal(ctx, { objective: SURVEY, status: "active", checks: 0 });
});

step("Claude has a subagent running in the background", async (ctx: ClaudeRestWorld) => {
  await addItem(ctx, "subagent", {
    subagentId: "task-1",
    origin: "provider_native",
    driver: "claudeAgent",
    providerInstanceId: "claudeAgent",
    childThreadId: null,
    title: "Survey",
    prompt: SURVEY,
    status: "running",
    result: null,
  });
});

step("the main turn ends normally", async (ctx: ClaudeRestWorld) => {
  await settleRun(ctx, "completed", 30);
});

step("the goal is still shown as active", async (ctx: ClaudeRestWorld) => {
  expect(goalRow(ctx)).toEqual([`◎ Goal active · ${SURVEY} · 0 checks`]);
  expect(await snapshot(ctx)).toContain(`Goal active · ${SURVEY}`);
});

step(
  "it shows complete only after a later turn ends normally with no subagent running",
  async (ctx: ClaudeRestWorld) => {
    const fixture = await turns(ctx);
    const subagent = fixture.items.find((item) => item.type === "subagent")!;
    await startRun(ctx, 10);
    await addItem(ctx, "subagent", { ...subagent, id: subagent.id, status: "completed" });
    await settleRun(ctx, "completed", 10);
    await setGoal(ctx, { objective: SURVEY, status: "complete", checks: 0 });
    expect(goalRow(ctx)).toEqual([`◎ Goal complete · ${SURVEY} · 0 checks`]);
  },
);

// --- /goal pause and /goal resume ---------------------------------------------------------------

const REFUSAL = "Claude goals cannot be paused or resumed. Send /goal clear to remove the goal.";

step(
  /^the user sends "(\/goal (?:pause|resume))" in a Claude thread$/,
  async (ctx: ClaudeRestWorld, command: string) => {
    await openClaudeThread(ctx);
    await settleRun(ctx, "completed", 30);
    ctx.goalCommand = command;
    await sendCommand(ctx, command, async () => {
      // The MC refuses it before Claude is asked: the run fails and no goal is set.
      await startRun(ctx, 1);
      await addItem(ctx, "error", {
        status: "failed",
        failure: {
          class: "provider_error",
          code: "goal_unsupported",
          retryable: false,
          message: REFUSAL,
        },
      });
      await settleRun(ctx, "failed", 1);
    });
  },
);

step(
  "the command is refused, saying Claude cannot pause or resume a goal",
  async (ctx: ClaudeRestWorld) => {
    expect(ctx.goalSent).toContain(ctx.goalCommand!);
    expect(await snapshot(ctx)).toContain("Claude goals cannot be paused or resumed");
  },
);

step("no goal named {string} is set", (ctx: ClaudeRestWorld, word: string) => {
  expect(ctx.goalCommand).toEndWith(word);
  expect(goalRow(ctx)).toEqual([]);
});

// --- A proxy's cooldown --------------------------------------------------------------------------

/** The thread's shell row as the MC keeps it once a usage limit ended the turn. */
async function limitReached(ctx: ClaudeRestWorld, resetAt: string | null) {
  ctx.nowMs = NOW_MS;
  await updateThread(ctx, () => ({}));
  ctx.fake!.emitShell(
    shell(
      [
        {
          id: "t1",
          projectId: "p1",
          title: "Thread one",
          updatedAt: "2026-07-13T00:00:00.000Z",
          session: {
            status: "error",
            lastError: "API Error: Request rejected (429) · All credentials are cooling down",
          },
          latestTurn: null,
          lastErrorClass: "usage_limit",
          ...(resetAt === null ? {} : { usageLimitResetAt: resetAt }),
        },
      ] as never,
      [project] as never,
    ),
  );
  await settle();
  await snapshot(ctx);
}

step(
  "a proxy reports that all credentials are cooling down with a reset only inside the last credential error",
  (ctx: ClaudeRestWorld) => {
    // The MC reads only the outer reset: the nested one is not the pool's.
    ctx.proxyResetAt = null;
  },
);

step("Claude reports that limit", (ctx: ClaudeRestWorld) => limitReached(ctx, ctx.proxyResetAt!));

step(
  "Claude reports that all credentials are cooling down for 5 minutes with a nested last error resetting in an hour",
  (ctx: ClaudeRestWorld) => limitReached(ctx, iso(NOW_MS + 5 * 60_000)),
);

step("the pool's reset time remains unknown", async (ctx: ClaudeRestWorld) => {
  const [notice] = itemsOf(ctx, "notice");
  expect(linesOf(notice!).join("\n")).toBe("⚠ Usage limit reached");
  expect(await snapshot(ctx)).not.toContain("retry at");
});

step("the pool's cooldown ends in 5 minutes", async (ctx: ClaudeRestWorld) => {
  const [notice] = itemsOf(ctx, "notice");
  expect(linesOf(notice!).join("\n")).toMatch(/^⚠ Usage limit reached · retry at 9\/23 10:05 AM/);
  expect(await snapshot(ctx)).toContain("retry at 9/23 10:05 AM");
});

// --- Full access that Claude's settings limited ---------------------------------------------------

step(
  "the project's or the managed Claude settings restrict bypassing permissions",
  async (ctx: ClaudeRestWorld) => {
    await turns(ctx);
  },
);

step(
  "a Claude thread in Full access wants to run a tool those settings guard",
  async (ctx: ClaudeRestWorld) => {
    await updateThread(ctx, () => ({
      runtimeMode: "full-access",
      modelSelection: {
        instanceId: ProviderInstanceId.make("claudeAgent"),
        model: "claude-opus-5-5",
      },
    }));
    await startRun(ctx, 30);
    // The MC says once why Full access asks (thread_runtime.ex @bypass_notices), then Claude asks.
    await addItem(ctx, "system_notice", {
      nativeItemRef: { nativeId: "bypass-disabled" },
      message:
        "Claude's settings turn off bypassing permissions here, so this Full access thread asks before the tools they guard run.",
    });
    await addItem(ctx, "approval_request", {
      requestId: "request-1",
      requestKind: "command",
      prompt: "rm -rf build",
    });
  },
);

step("the user is asked for permission", async (ctx: ClaudeRestWorld) => {
  const approvals = hostState(ctx, "approvals");
  expect(approvals.count).toBe(1);
  expect(approvals.items[0].label).toBe("command: rm -rf build");
  expect(await snapshot(ctx)).toContain("command: rm -rf build");
  expect(recorded(ctx, "approve")).toEqual([]);
});

step("the thread says Claude's settings limited Full access", async (ctx: ClaudeRestWorld) => {
  // The MC's notice is a work row, folded behind the approval's; the user opens the fold.
  await clickText(ctx, "previous tool call");
  await settle();
  expect((await snapshot(ctx)).replace(/[│\s]+/g, " ")).toContain(
    "Claude's settings turn off bypassing permissions",
  );
});
