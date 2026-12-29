// providers/codex.feature: how the terminal shows the end of a Codex turn. The MC settles what
// Codex left open (compactions, searches) with the turn and words a hook's stop as the run's
// "Interrupted" item (turn_writer.ex); the terminal shows what it projects.
import { expect } from "bun:test";
import * as DateTime from "effect/DateTime";

import { step } from "../../steps.ts";
import {
  deferred,
  openThread,
  settle,
  shownText,
  timelineText,
  updateThread,
} from "../threadWorld.ts";
import {
  addFileChange,
  addItem,
  itemsOf,
  linesOf,
  lastOf,
  NOW_MS,
  setItem,
  settleRun,
  startRun,
  sync,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { project, shell } from "../fakeClient.ts";
import { clickText } from "../threadUi.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import {
  chooseRow,
  connected,
  fixture,
  pageText,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { pressKey, snapshot, typeText } from "../world.ts";

interface CodexTurnWorld extends TurnWorld, SettingsWorld {
  openItem?: string;
  /** Read by the shared "it reads" step (timeline-tool-calls.steps.ts). */
  readsOnRow?: (label: string) => void;
  endsOpenCalls?: (ends: string) => Promise<void>;
  planLimit?: { code: string; message: string };
  codexAccount?: { status: string };
  goalText?: string;
  goalSent?: string;
  goalAfter?: { objective: string; status: string } | null;
  /** What the MC reports for the limit or refusal the thread shows. */
  stopMessage?: string;
  limitResetAt?: string;
  refusal?: { message: string; where: string };
}

// --- A hook that stops the turn -------------------------------------------------------------

/** The MC's wording of a hook's stop (thread_runtime.ex `hook_stop_reason`). */
const hookStop = (event: string, reason: string) => `${event} hook: ${reason}`;

async function codexEndsInterrupted(ctx: TurnWorld, message: string) {
  await turns(ctx);
  await startRun(ctx, 30);
  await addItem(ctx, "run_interrupt_result", { title: "Interrupted", message });
  await settleRun(ctx, "interrupted", 30);
}

step(
  "a Codex hook stops the running turn with the reason {string}",
  async (ctx: CodexTurnWorld, reason: string) => {
    ctx.stopMessage = hookStop("preCompact", reason);
  },
);

step("Codex ends the turn as interrupted", async (ctx: CodexTurnWorld) => {
  await codexEndsInterrupted(ctx, String(ctx.stopMessage));
});

step("the turn reads as stopped with {string}", async (ctx: CodexTurnWorld, reason: string) => {
  await openFold(ctx);
  expect(timelineText(ctx).join("\n")).toContain(reason);
  expect(await snapshot(ctx)).toContain(reason);
});

step("a Codex hook with an unfamiliar event name stops a run", async (ctx: CodexTurnWorld) => {
  await codexEndsInterrupted(ctx, hookStop("afterToolBatch", "Hold for review"));
});

step("the user sees the hook's stop reason", async (ctx: CodexTurnWorld) => {
  await openFold(ctx);
  expect(timelineText(ctx).join("\n")).toContain("Hold for review");
});

// --- What Codex never finished ----------------------------------------------------------------

/** What each ending leaves a call that was still open: the status the MC settles it with. */
const SETTLED: Record<string, { run: string; call: string }> = {
  completes: { run: "completed", call: "cancelled" },
  fails: { run: "failed", call: "failed" },
  "is stopped by the user": { run: "interrupted", call: "interrupted" },
};

/** The word the row shows for a call settled as `status`. */
const READS = { cancelled: "Stopped", failed: "Failed", interrupted: "Stopped" } as const;

async function startOpen(ctx: CodexTurnWorld, type: string, fields: Record<string, unknown>) {
  await turns(ctx);
  await startRun(ctx, 30);
  ctx.openItem = await addItem(ctx, type, { status: "running", ...fields });
  ctx.endsOpenCalls = (ends) => endTurn(ctx, ends);
  ctx.readsOnRow = (label) => expect(shownText(lastRow(ctx).text)).toContain(label);
}

async function endTurn(ctx: CodexTurnWorld, ends: string) {
  const settled = SETTLED[ends]!;
  await setItem(ctx, ctx.openItem!, { status: settled.call });
  await settleRun(ctx, settled.run, 30);
  ctx.settledAs = settled.call;
  await openFold(ctx);
}

/** A finished turn folds its work away; open it to read the calls. A stop's reason may wrap, so
 * the click goes to the words before it. */
async function openFold(ctx: TurnWorld) {
  const fold = shownText(lastOf(ctx, "fold").lines[0]!.text);
  if (fold.startsWith("▸ ")) await clickText(ctx, fold.slice(2).split(": ")[0]!);
}

const lastRow = (ctx: TurnWorld) => lastOf(ctx, "work").lines.at(-1)!;

step(
  "Codex started compacting the thread and never reported the compaction finished",
  (ctx: CodexTurnWorld) => startOpen(ctx, "compaction", { driver: "codex" }),
);

step(/^the turn (is stopped by the user|fails)$/, (ctx: CodexTurnWorld, ends: string) =>
  endTurn(ctx, ends),
);

step("the compaction no longer reads as running", async (ctx: CodexTurnWorld) => {
  expect(shownText(lastRow(ctx).text)).not.toContain("Running");
  expect(await snapshot(ctx)).not.toContain("Running");
});

step(
  /^(?:Codex|Claude|OpenCode|Kimi|Muse Code) started a web search but never reported its outcome$/,
  (ctx: CodexTurnWorld) => startOpen(ctx, "web_search", { patterns: ["tax rates"] }),
);

step(
  /^the search ends (cancelled|failed|interrupted)$/,
  async (ctx: CodexTurnWorld, status: keyof typeof READS) => {
    expect(ctx.settledAs).toBe(status);
    const row = shownText(lastRow(ctx).text);
    expect(row).not.toContain("Running");
    expect(row).toContain(READS[status]);
  },
);

// --- A ChatGPT plan limit ---------------------------------------------------------------------

const ADMIN_REQUEST =
  "I reached my workspace's limit for using ChatGPT in other apps (Codex). Could you increase it?";

/** The code ChatGPT gives each plan's limit, and the MC's words for it (sharing_limit.ex). */
const PLAN_LIMITS: Record<string, { code: string; message: string }> = {
  "a personal ChatGPT plan": {
    code: "subscription_sharing_usage_limit_exceeded",
    message:
      "Your ChatGPT usage limit was reached. Check ChatGPT Usage settings for your available allowance.",
  },
  "a ChatGPT Business workspace": {
    code: "subscription_sharing_workplace_individual_usage_limit_exceeded",
    message:
      "You reached your workspace's limit for using ChatGPT in other apps. Ask your workspace admin to increase it.",
  },
};

step(
  /^Codex is signed in with (a personal ChatGPT plan|a ChatGPT Business workspace)$/,
  (ctx: CodexTurnWorld, plan: string) => {
    ctx.planLimit = PLAN_LIMITS[plan]!;
  },
);

/** A turn of the open thread stops at the plan's limit. */
async function stopAtLimit(ctx: CodexTurnWorld) {
  const { code, message } = ctx.planLimit!;
  if (!ctx.thread) await updateThread(ctx, () => ({}));
  ctx.fake!.emitShell(
    shell(
      [
        {
          id: "t1",
          projectId: "p1",
          title: "Thread one",
          updatedAt: "2026-07-13T00:00:00.000Z",
          session: { status: "error", lastError: message },
          latestTurn: null,
          lastErrorClass: "usage_limit",
          lastErrorCode: code,
        },
      ] as never,
      [project] as never,
    ),
  );
  await settle();
}

step("a turn stops because the plan's limit for other apps is reached", stopAtLimit);

step(
  "the thread shows the ChatGPT limit with {string}",
  async (ctx: CodexTurnWorld, action: string) => {
    // The notice wraps at the pane's width; its lines are the timeline's own, unwrapped.
    const notice = itemsOf(ctx, "notice").flatMap(linesOf).join(" ");
    expect(notice).toContain(ctx.planLimit!.message);
    expect(notice).toContain(action);
    expect(await snapshot(ctx)).toContain(action);
    await clickText(ctx, action);
    expect(ctx.clipboard?.at(-1)).toBe(
      action === "Manage usage" ? "https://chatgpt.com/codex/settings/usage" : ADMIN_REQUEST,
    );
  },
);

step("a turn stopped at a ChatGPT Business workspace limit", async (ctx: CodexTurnWorld) => {
  ctx.planLimit = PLAN_LIMITS["a ChatGPT Business workspace"]!;
  await stopAtLimit(ctx);
});

step('the user chooses "Copy request for admin"', async (ctx: CodexTurnWorld) => {
  await clickText(ctx, "Copy request for admin");
});

step("the request for the admin is copied", (ctx: CodexTurnWorld) => {
  expect(ctx.clipboard).toEqual([ADMIN_REQUEST]);
});

// --- One patch, several files -------------------------------------------------------------------

/** What the MC keeps of a Codex patch (codex_steps.exs), with per-file headers. */
function patchDiff(edited: string, added: string, deleted: string, from: string, to: string) {
  return [
    `diff --git a/${edited} b/${edited}\n--- a/${edited}\n+++ b/${edited}\n@@ -1 +1 @@\n-a\n+b`,
    `diff --git a/${added} b/${added}\n--- /dev/null\n+++ b/${added}\n@@ -0,0 +1,2 @@\n+first\n+second`,
    `diff --git a/${deleted} b/${deleted}\n--- a/${deleted}\n+++ /dev/null\n@@ -1,1 +0,0 @@\n-gone`,
    `diff --git a/${from} b/${to}\n--- a/${from}\n+++ b/${to}\n@@ -1 +1 @@\n-c\n+d`,
  ].join("\n");
}

step(
  "Codex applies one patch that edits {string}, adds {string}, deletes {string} and renames {string} to {string}",
  async (
    ctx: CodexTurnWorld,
    edited: string,
    added: string,
    deleted: string,
    from: string,
    to: string,
  ) => {
    await turns(ctx);
    await startRun(ctx, 30);
    await addFileChange(ctx, patchDiff(edited, added, deleted, from, to), {
      fileName: edited,
      changes: [
        { operation: "update", path: edited },
        { operation: "add", path: added },
        { operation: "delete", path: deleted },
        { operation: "update", path: to, oldPath: from },
      ],
    });
    await settleRun(ctx, "completed", 30);
    await openFold(ctx);
  },
);

step(
  "the change in the timeline lists {string}, {string}, {string} and {string}",
  async (ctx: CodexTurnWorld, ...paths: string[]) => {
    const rows = lastOf(ctx, "work").lines.map((row) => shownText(row.text));
    for (const path of paths) expect(rows.filter((row) => row.includes(path))).toHaveLength(1);
    expect(await snapshot(ctx)).toContain(paths[3]!);
  },
);

step("the rename shows it came from {string}", (ctx: CodexTurnWorld, from: string) => {
  const rows = lastOf(ctx, "work").lines.map((row) => shownText(row.text));
  expect(rows.filter((row) => row.includes(`from ${from}`))).toHaveLength(1);
});

step("the change shows every file's diff", async (ctx: CodexTurnWorld) => {
  await clickText(ctx, "a.ts");
  await settle();
  const screen = await snapshot(ctx);
  for (const path of ["a.ts", "b.ts", "e.ts", "d.ts"]) expect(screen).toContain(path);
  for (const text of ["1 + b", "2 + second", "1 - gone", "1 - c"]) expect(screen).toContain(text);
});

// --- A model list that arrives late -------------------------------------------------------------

step("Codex's account check succeeds", (ctx: SettingsWorld) => {
  ctx.codexAccount = { status: "authenticated" };
});

step("Codex's model list does not arrive before the check's deadline", (ctx: SettingsWorld) => {
  // The MC keeps the last list it had and says the check ran late (codex_steps.exs).
  fixture(ctx).local.providers = [
    {
      instanceId: "codex",
      driver: "codex",
      displayName: "Codex",
      enabled: true,
      status: "warning",
      message: "Codex's model list did not arrive in time.",
      auth: ctx.codexAccount,
      models: [{ slug: "gpt-6-luna", name: "GPT-6 Luna", isCustom: false, capabilities: null }],
    },
  ];
});

step("the user opens the provider list", async (ctx: SettingsWorld) => {
  await connected(ctx);
  await runPaletteCommand(ctx, "Providers");
  expect(sectionState(ctx).id).toBe("providers");
});

step("Codex is shown as signed in with a warning", (ctx: SettingsWorld) => {
  expect(pageText(ctx)).toMatch(/Codex\s+on · signed in · ⚠ warning/);
});

step("the last model list Codex gave is still offered", async (ctx: SettingsWorld) => {
  await chooseRow(ctx, "Codex");
  expect(pageText(ctx)).toContain("Codex's model list did not arrive in time.");
  // The MC keeps the last list; the terminal only shows the warning, so it must not hide the entry.
  expect(fixture(ctx).local.providers).toMatchObject([{ models: [{ slug: "gpt-6-luna" }] }]);
});

// --- An image a tool call returns ---------------------------------------------------------------

const TOOL_IMAGE_LINK = "https://mc.example/attachments/att-tool-image";
const TOOL_IMAGE_DATA = "data:image/png;base64,iVBORw0KGgo";

step("a Codex tool call returns an image as embedded image data", async (ctx: CodexTurnWorld) => {
  // The MC saved the data as an attachment of the thread and listed it on the call, whose
  // output the wire leaves out: the item carries the attachment and not the data (codex_images_steps.exs).
  await openThread(ctx, undefined, { getAttachmentUrl: async () => TOOL_IMAGE_LINK });
  await turns(ctx);
  await startRun(ctx, 30);
  await addItem(ctx, "dynamic_tool", {
    toolName: "screenshot",
    input: { page: "home" },
    // The data rides along here only so "no image data text is shown" can fail: the MC
    // strips it, and the terminal must not show it even when an item still carries it.
    output: [{ type: "image", mimeType: "image/png", data: TOOL_IMAGE_DATA }],
    attachments: [
      {
        type: "image",
        id: "att-tool-image",
        name: "tool-image-1",
        mimeType: "image/png",
        sizeBytes: 70,
      },
    ],
  });
  await settleRun(ctx, "completed", 30);
  await openFold(ctx);
});

step("the user expands the tool call", async (ctx: CodexTurnWorld) => {
  await clickText(ctx, "screenshot");
});

step("the image is shown", async (ctx: CodexTurnWorld) => {
  const rows = lastOf(ctx, "work").lines.map((row) => shownText(row.text));
  expect(rows.filter((row) => row.startsWith("▣ tool-image-1"))).toHaveLength(1);
  // The image's row opens the address the MC gave it.
  const entry = lastOf(ctx, "work").lines.find((row) => shownText(row.text).startsWith("▣ "));
  expect(entry).toMatchObject({ action: "link.open", payload: { url: TOOL_IMAGE_LINK } });
  expect(await snapshot(ctx)).toContain("▣ tool-image-1");
});

step("no image data text is shown", async (ctx: CodexTurnWorld) => {
  expect(timelineText(ctx).join("\n")).not.toContain("base64");
  const screen = await snapshot(ctx);
  expect(screen).not.toContain("base64");
  expect(screen).not.toContain(TOOL_IMAGE_DATA);
});

// --- Codex's own goal -----------------------------------------------------------------------------

/** The provider thread as the MC keeps it, holding the goal Codex works toward (`/goal`). */
async function setGoal(ctx: CodexTurnWorld, objective: string, status: string) {
  const fixture = await turns(ctx);
  fixture.thread = { ...fixture.thread, activeProviderThreadId: "provider-thread-1" };
  const now = DateTime.makeUnsafe(new Date(NOW_MS));
  fixture.providerThreads = [
    {
      id: "provider-thread-1",
      driver: "codex",
      providerInstanceId: "codex",
      providerSessionId: null,
      nativeThreadRef: null,
      status: "idle",
      goal: { objective, status, tokensUsed: 0, tokenBudget: null, timeUsedSeconds: 0 },
      createdAt: now,
      updatedAt: now,
    },
  ];
  await sync(ctx);
}

/** What the goal becomes once the MC has run a `/goal` command on the one it had ("ship the fix"). */
function goalAfter(input: string) {
  const argument = input.replace(/^\/goal\s*/, "");
  if (argument === "clear") return null;
  if (argument === "pause") return { objective: "ship the fix", status: "paused" };
  if (argument === "") return { objective: "ship the fix", status: "active" };
  if (argument === "resume") return { objective: "ship the fix", status: "active" };
  return { objective: argument, status: "active" };
}

step(
  /^the user sends "(\/goal[^"]*)" in a Codex thread$/,
  async (ctx: CodexTurnWorld, input: string) => {
    await turns(ctx);
    // Pause, resume, clear and the bare command act on a goal the thread already has.
    const had = input !== "/goal ship the fix";
    await startRun(ctx, 30);
    await setGoal(ctx, "ship the fix", had && input === "/goal resume" ? "paused" : "active");
    const sent = deferred();
    ctx.fake!.override("sendReply", async (...args: unknown[]) => {
      ctx.goalSent = JSON.stringify(args);
      // The MC hands the command to Codex and keeps the run open while the goal is active.
      ctx.goalAfter = goalAfter(input);
      if (ctx.goalAfter) await setGoal(ctx, ctx.goalAfter.objective, ctx.goalAfter.status);
      else {
        (await turns(ctx)).providerThreads = [];
        await sync(ctx);
      }
      sent.resolve();
    });
    await typeText(ctx, input);
    await settle();
    await pressKey(ctx, "Enter");
    await settle();
    if (!ctx.goalSent) {
      // A "/" opens the command menu: the first Enter picks the command, the next sends it.
      await pressKey(ctx, "Enter");
    }
    await sent.promise;
  },
);

const goalRow = (ctx: TurnWorld) => lastOf(ctx, "goal").lines.map((row) => shownText(row.text));

step("a Codex thread is working toward a goal", async (ctx: CodexTurnWorld) => {
  await turns(ctx);
  await startRun(ctx, 30);
  await setGoal(ctx, "ship the fix", "active");
});

step(
  "the run ends and Codex does not continue the goal within five seconds",
  async (ctx: CodexTurnWorld) => {
    // The MC pauses the goal as the run ends (goals.ex): the provider thread says so.
    await setGoal(ctx, "ship the fix", "paused");
    await settleRun(ctx, "completed", 30);
  },
);

step("the goal shows as paused", async (ctx: CodexTurnWorld) => {
  expect(goalRow(ctx)).toEqual(["◎ Goal paused · ship the fix"]);
  expect(await snapshot(ctx)).toContain("Goal paused · ship the fix");
});

step("a turn Codex starts for it later is stopped", async (ctx: CodexTurnWorld) => {
  await startRun(ctx, 5);
  await addItem(ctx, "run_interrupt_result", { title: "Interrupted", message: "Goal paused" });
  await settleRun(ctx, "interrupted", 5);
  expect(ctx.thread!.latestTurn).toMatchObject({ turnId: "run-2", state: "interrupted" });
  expect(goalRow(ctx)).toEqual(["◎ Goal paused · ship the fix"]);
});

step("a Codex thread is working toward {string}", async (ctx: CodexTurnWorld, goal: string) => {
  await turns(ctx);
  await setGoal(ctx, goal, "active");
});

step(
  /^the user sends "(\/goal)" with an objective of ([\d,]+) characters$/,
  async (ctx: CodexTurnWorld, command: string, count: string) => {
    const size = Number(count.replaceAll(",", ""));
    const text = `${command} ${"é".repeat(size)}`;
    ctx.goalText = text;
    const grouped = size.toLocaleString("en-US");
    // The MC refuses it before Codex is asked: the message stays, its run fails, the goal stays.
    const refused = deferred();
    ctx.fake!.override("sendReply", async () => {
      await startRun(ctx, 1);
      ctx.turns!.messages.at(-1)!.text = text;
      await addItem(ctx, "error", {
        status: "failed",
        failure: {
          class: "provider_error",
          code: null,
          retryable: false,
          message: `The goal objective has ${grouped} characters; Codex takes at most 4,000. Shorten it and send /goal again. The current goal was not changed.`,
        },
      });
      await settleRun(ctx, "failed", 1);
      refused.resolve();
    });
    await typeText(ctx, text);
    await settle();
    await pressKey(ctx, "Enter");
    await refused.promise;
  },
);

step(
  /^the turn fails saying the objective has ([\d,]+) characters and must be at most ([\d,]+)$/,
  async (ctx: CodexTurnWorld, count: string, max: string) => {
    expect(ctx.thread!.latestTurn).toMatchObject({ state: "error" });
    const shown = itemsOf(ctx, "work").flatMap(linesOf).join(" ").replace(/\s+/g, " ");
    expect(shown).toContain(`The goal objective has ${count} characters`);
    expect(shown).toContain(`at most ${max}`);
    expect((await snapshot(ctx)).replace(/\s+/g, " ")).toContain(`has ${count} characters`);
  },
);

step("the message stays in the thread", (ctx: CodexTurnWorld) => {
  expect(
    ctx.thread!.messages.filter((message) => message.role === "user").map((m) => m.text),
  ).toContain(ctx.goalText as string);
});

step("the thread is still working toward {string}", (ctx: CodexTurnWorld, goal: string) => {
  expect(goalRow(ctx)).toEqual([`◎ Goal active · ${goal}`]);
});

// --- A limit or a refusal the MC reports on the thread ---------------------------------------------

/** The thread's shell row as the MC projects it once its latest run stopped with `extra`. */
async function stopThread(ctx: CodexTurnWorld, message: string, extra: Record<string, unknown>) {
  if (!ctx.thread) await updateThread(ctx, () => ({}));
  ctx.fake!.emitShell(
    shell(
      [
        {
          id: "t1",
          projectId: "p1",
          title: "Thread one",
          updatedAt: "2026-07-13T00:00:00.000Z",
          session: { status: "error", lastError: message },
          latestTurn: null,
          ...extra,
        },
      ] as never,
      [project] as never,
    ),
  );
  await settle();
}

const noticeText = (ctx: TurnWorld) => itemsOf(ctx, "notice").flatMap(linesOf).join(" ");

// A sharing limit Codex reported as a stream disconnect: the MC fails the run as a usage limit
// with ChatGPT's code and no reset (sharing_limit.ex), so the thread is limited, not failed.
step("a turn stops with {string}", async (ctx: CodexTurnWorld, _codexMessage: string) => {
  const { code, message } = ctx.planLimit!;
  await stopThread(ctx, message, { lastErrorClass: "usage_limit", lastErrorCode: code });
});

step("the thread is marked limited, not failed", async (ctx: CodexTurnWorld) => {
  const notice = noticeText(ctx);
  expect(notice).toContain(`⚠ ${ctx.planLimit!.message}`);
  expect(notice).not.toContain("✖");
  expect(await snapshot(ctx)).toContain("⚠ Your ChatGPT usage limit was reached");
});

step(
  "without a reset time from the sharing limit, the user is offered a manual retry",
  async (ctx: CodexTurnWorld) => {
    const notice = noticeText(ctx);
    expect(notice).not.toContain("reset");
    expect(notice).toContain("Manage usage");
    expect(await snapshot(ctx)).not.toContain("reset");
  },
);

step(
  "an ordinary Codex usage reset is not taken as the sharing limit's reset",
  async (ctx: CodexTurnWorld) => {
    // The account's own limits update; the thread's row still has no reset of its own.
    const { code, message } = ctx.planLimit!;
    await stopThread(ctx, message, { lastErrorClass: "usage_limit", lastErrorCode: code });
    expect(await snapshot(ctx)).not.toContain("reset");
    expect(noticeText(ctx)).not.toContain("reset");
  },
);

// A proxied limit: Codex's local retry time reaches the thread as the failure's reset.
step(
  "the proxy omits the reset from its limits but Codex reports a local retry time",
  (ctx: CodexTurnWorld) => {
    // "Nov 11th, 2033 3:37 PM" in Asia/Dhaka, the first minute after it (codex_steps.exs).
    ctx.limitResetAt = "2033-11-11T09:38:00.000Z";
  },
);

step("the thread reaches that limit", async (ctx: CodexTurnWorld) => {
  await stopThread(ctx, "You've hit your usage limit", {
    lastErrorClass: "usage_limit",
    usageLimitResetAt: ctx.limitResetAt,
  });
});

step(
  "the user can resume at the reported time interpreted in Codex's time zone",
  async (ctx: CodexTurnWorld) => {
    const [banner] = itemsOf(ctx, "notice");
    const line = linesOf(banner!)[0]!;
    // The reset is shown in the terminal's own zone, as the day and minute it names.
    // 3:37 PM in Dhaka is 09:37Z; Codex drops the seconds, so the MC resets at the minute after.
    expect(line).toMatch(/^⚠ Usage limit reached · resets .*:38/);
    expect(await snapshot(ctx)).toMatch(/Usage limit reached · resets .*:38/);
  },
);

// A managed access policy refuses the thread's settings: the failure explains, not "retry".
const MANAGED_REFUSAL =
  "its managed requirements policy does not allow `sandbox_mode` `DangerFullAccess`, which this thread's access mode uses. Switch the thread to an access mode the policy allows.";

step(
  "a managed Codex policy forbids the thread's approval policy or sandbox mode",
  async (ctx: CodexTurnWorld) => {
    await turns(ctx);
  },
);

step(
  /^Codex refuses to (start a turn|open the session) with a constraint error for that setting$/,
  async (ctx: CodexTurnWorld, where: string) => {
    ctx.refusal = { message: MANAGED_REFUSAL, where };
    if (where === "open the session") {
      // No run starts: the thread's session carries the failure.
      await stopThread(ctx, MANAGED_REFUSAL, {});
      return;
    }
    await startRun(ctx, 1);
    await addItem(ctx, "error", {
      status: "failed",
      failure: { class: "provider_error", code: null, retryable: false, message: MANAGED_REFUSAL },
    });
    await settleRun(ctx, "failed", 1);
  },
);

const refusalShown = async (ctx: CodexTurnWorld) => {
  const rows =
    ctx.refusal!.where === "open the session"
      ? noticeText(ctx)
      : itemsOf(ctx, "work").flatMap(linesOf).join(" ");
  return { rows: rows.replace(/\s+/g, " "), screen: (await snapshot(ctx)).replace(/\s+/g, " ") };
};

step(
  "the turn fails naming the managed policy, the rejected setting and value, and advising another access mode",
  async (ctx: CodexTurnWorld) => {
    const { rows, screen } = await refusalShown(ctx);
    // The pane wraps the text beside the sidebar, so the screen is read for its first words.
    expect(rows).toContain(MANAGED_REFUSAL);
    expect(screen).toContain("its managed requirements policy");
    for (const shown of [rows, screen]) expect(shown).not.toMatch(/retry/i);
  },
);

step(
  "the error hides the requirement file path and the allowed-values list",
  async (ctx: CodexTurnWorld) => {
    const { rows, screen } = await refusalShown(ctx);
    for (const shown of [rows, screen]) {
      expect(shown).not.toContain("requirements.toml");
      expect(shown).not.toContain("ReadOnly");
      expect(shown).not.toContain("allowed set");
    }
  },
);

step("the thread uses Codex's goal for it", async (ctx: CodexTurnWorld) => {
  // The command went to the MC as typed, not as an ordinary message to the agent.
  expect(ctx.goalSent).toContain("/goal");
  if (ctx.goalAfter) {
    const { objective, status } = ctx.goalAfter;
    expect(goalRow(ctx)).toEqual([`◎ Goal ${status} · ${objective}`]);
    expect(await snapshot(ctx)).toContain(`Goal ${status} · ${objective}`);
  } else {
    expect(itemsOf(ctx, "goal")).toEqual([]);
    expect(await snapshot(ctx)).not.toContain("Goal ");
  }
});

step(
  "while a goal is active, Codex's follow-up turns stay in the same run and the thread stays Working",
  async (ctx: CodexTurnWorld) => {
    if (ctx.goalAfter?.status !== "active") return;
    expect(ctx.thread!.latestTurn).toMatchObject({ turnId: "run-1", state: "running" });
    expect(await snapshot(ctx)).toContain("Working");
  },
);
