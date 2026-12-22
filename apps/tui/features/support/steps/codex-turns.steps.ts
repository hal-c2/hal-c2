// providers/codex.feature: how the terminal shows the end of a Codex turn. The MC settles what
// Codex left open (compactions, searches) with the turn and words a hook's stop as the run's
// "Interrupted" item (turn_writer.ex); the terminal shows what it projects.
import { expect } from "bun:test";
import * as DateTime from "effect/DateTime";

import { step } from "../../steps.ts";
import {
  deferred,
  hostState,
  openThread,
  recorded,
  settle,
  shownText,
  timelineText,
  updateThread,
} from "../threadWorld.ts";
import {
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

/** A finished turn folds its work away; open it to read the calls. */
async function openFold(ctx: TurnWorld) {
  const fold = shownText(lastOf(ctx, "fold").lines[0]!.text);
  if (fold.startsWith("▸ ")) await clickText(ctx, fold.slice(2));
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

step("Codex started a web search but never reported its outcome", (ctx: CodexTurnWorld) =>
  startOpen(ctx, "web_search", { patterns: ["tax rates"] }),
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

step(
  "a turn stops because the plan's limit for other apps is reached",
  async (ctx: CodexTurnWorld) => {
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
  },
);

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
      action === "Manage usage"
        ? "https://chatgpt.com/codex/settings/usage"
        : "I reached my workspace's limit for using ChatGPT in other apps (Codex). Could you increase it?",
    );
  },
);

// --- One patch, several files -------------------------------------------------------------------

/** What the MC projects for a Codex patch (codex_steps.exs): per-file headers in `diffStr`. */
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
    await addItem(ctx, "file_change", {
      fileName: edited,
      changes: [
        { operation: "update", path: edited },
        { operation: "add", path: added },
        { operation: "delete", path: deleted },
        { operation: "update", path: to, oldPath: from },
      ],
      diffStr: patchDiff(edited, added, deleted, from, to),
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
  // The MC saved the data as an attachment of the thread and listed it in the call's output,
  // so the item carries the attachment's id and not the data (codex_images_steps.exs).
  await openThread(ctx, undefined, { getAttachmentUrl: async () => TOOL_IMAGE_LINK });
  await turns(ctx);
  await startRun(ctx, 30);
  await addItem(ctx, "dynamic_tool", {
    toolName: "screenshot",
    input: { page: "home" },
    output: [
      { type: "text", text: "Took a screenshot" },
      // The data rides along here only so "no image data text is shown" can fail: the MC
      // strips it, and the terminal must not show it even when an item still carries it.
      { type: "image", id: "att-tool-image", mimeType: "image/png", data: TOOL_IMAGE_DATA },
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
  expect(rows.filter((row) => row.startsWith("▣ image-1.png"))).toHaveLength(1);
  // The image's row opens the address the MC gave it.
  const entry = lastOf(ctx, "work").lines.find((row) => shownText(row.text).startsWith("▣ "));
  expect(entry).toMatchObject({ action: "link.open", payload: { url: TOOL_IMAGE_LINK } });
  expect(await snapshot(ctx)).toContain("▣ image-1.png");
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
