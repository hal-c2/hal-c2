// providers/codex.feature: how the terminal shows the end of a Codex turn. The MC settles what
// Codex left open (compactions, searches) with the turn and words a hook's stop as the run's
// "Interrupted" item (turn_writer.ex); the terminal shows what it projects.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { shownText, timelineText } from "../threadWorld.ts";
import {
  addItem,
  lastOf,
  setItem,
  settleRun,
  startRun,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { clickText } from "../threadUi.ts";
import { snapshot } from "../world.ts";

interface CodexTurnWorld extends TurnWorld {
  openItem?: string;
  /** Read by the shared "it reads" step (timeline-tool-calls.steps.ts). */
  readsOnRow?: (label: string) => void;
  endsOpenCalls?: (ends: string) => Promise<void>;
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
