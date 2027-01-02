// features/timeline/plans-and-subagents.feature: what a subagent is described with (its state,
// account, model, effort, speed and workspace), how its reports are previewed, and how its end
// and the commands left running read. The MC's records are set; the steps read the screen.
import { expect } from "bun:test";

import type { ModelSelection, ServerProvider } from "@hal-c2/contracts";

import type { TuiAgentRow } from "../../../src/host/agentsState.ts";
import { step } from "../../steps.ts";
import { vcsStatus } from "../gitWorld.ts";
import { clickText, hostState, openThread, plain, settle } from "../threadWorld.ts";
import {
  addCommand,
  addItem,
  itemsOf,
  lastOf,
  linesOf,
  NOW_MS,
  setItem,
  setThread,
  settleRun,
  startRun,
  sync,
  time,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { pressKey, resize, snapshot } from "../world.ts";
import { openPanel, subagent } from "./agents.steps.ts";
import { ago, setSubagent, shownLines } from "./subagent-states.steps.ts";
import { CHILD, listChildThread, startNotifiedRun, SUBAGENT } from "./timeline-subagents.steps.ts";

const agentRows = (ctx: TurnWorld): ReadonlyArray<TuiAgentRow> => hostState(ctx, "agents").rows;

/** The agents panel's lines, as the screen has them inside its border. */
async function panelLines(ctx: TurnWorld): Promise<string[]> {
  const drawn = (await snapshot(ctx)).split("\n");
  const top = drawn.findIndex((line) => line.includes("│ Agents"));
  if (top < 0) throw new Error(`the agents panel is not drawn:\n${drawn.join("\n")}`);
  const left = drawn[top]!.indexOf("│ Agents");
  const end = drawn.findIndex((line, at) => at > top && line[left] === "╰");
  return drawn.slice(top, end).map((line) => line.slice(left + 2, -2).trimEnd());
}

/** The drawn lines of the worker `title`: its title line and those under it. */
async function drawnWorker(ctx: TurnWorld, title: string): Promise<string[]> {
  const lines = await panelLines(ctx);
  const row = agentRows(ctx).find((each) => each.title.trim() === title);
  const at = lines.findIndex((line) => line.includes(` ${title}`) && !line.includes("Agents"));
  if (!row || at < 0) throw new Error(`"${title}" is not in the panel:\n${lines.join("\n")}`);
  return lines.slice(at, at + row.lines).map((line) => line.trim());
}

const settledPanel = async (ctx: TurnWorld) => {
  if (hostState(ctx, "layout").rightPanel.kind !== "agents") await openPanel(ctx);
};

// --- status, account, model and workspace -----------------------------------------------------

const provider = (driver: string, instanceId: string, displayName: string) =>
  ({ driver, instanceId, displayName, enabled: true, models: [] }) as unknown as ServerProvider;

const REPORT =
  "Reading the tax code of every country the shop sells to, then the ones it ships through, before the rates";

step("a thread has delegated to subagents", async (ctx: TurnWorld) => {
  ctx.columns = 130;
  ctx.rows = 50;
  await listChildThread(ctx, [
    { id: "thread-tax", title: "Tax tests", branch: "task/tax" },
    { id: "thread-docs", title: "Docs" },
    { id: "thread-new", title: "Changelog" },
  ] as never);
  (await turns(ctx)).subagents.push(
    subagent(
      { id: "tax", title: "Tax tests", child: "thread-tax" },
      {
        driver: "claudeAgent",
        providerInstanceId: "claude-work",
        model: "claude-opus-4-7",
        startedAt: ago(184),
        progress: REPORT,
        checkout: { worktreePath: "/work/trees/shop-tax", branch: "task/tmp" },
      },
    ),
    subagent(
      { id: "docs", title: "Docs", child: "thread-docs" },
      {
        status: "completed",
        startedAt: ago(100),
        completedAt: ago(25),
        result: "Docs updated",
        // In its parent's own checkout.
        checkout: { worktreePath: null, branch: "main" },
      },
    ),
    // Its worktree is still being made: where it works is not known yet.
    subagent(
      { id: "new", title: "Changelog", child: "thread-new" },
      { driver: "claudeAgent", providerInstanceId: "claude-mail", startedAt: ago(4) },
    ),
  );
  // Two Claude accounts, one going by its email, and one Codex.
  ctx.host!.dispatch("composer.providers.changed", [
    provider("claudeAgent", "claude-work", "Work"),
    provider("claudeAgent", "claude-mail", "someone@example.com"),
    provider("codex", "codex", "Codex"),
  ]);
  await sync(ctx);
});

step("the user opens the subagent list or a subagent card", openPanel);

step(
  "each shows its status and elapsed time, its provider, account and model, and its workspace when that differs from the parent",
  async (ctx: TurnWorld) => {
    const tax = await drawnWorker(ctx, "Tax tests");
    expect(tax[0]).toMatch(/^● Tax tests +3m 04s$/);
    expect(tax.slice(1, 3)).toEqual(["Working · Claude · Work", "Opus 4.7"]);
    // Where it works leads what it is doing, by the branch its thread is on now.
    expect(tax[3]).toStartWith("⎇ task/tax · Reading");

    const docs = await drawnWorker(ctx, "Docs");
    expect(docs[0]).toMatch(/^✓ Docs +1m 15s$/);
    // The only Codex account needs no name, nor does its parent's checkout.
    expect(docs.slice(1)).toEqual(["Completed · Codex", "GPT-5.5", "Docs updated"]);

    const changelog = await drawnWorker(ctx, "Changelog");
    expect(changelog[0]).toMatch(/^● Changelog +4s$/);
    expect(changelog.join("\n")).toContain("claude-mail");
    expect(await snapshot(ctx)).not.toContain("someone@example.com");
    expect(changelog.join("\n")).not.toMatch(/⎇|\bin /);

    // A worktree with no branch goes by its folder.
    await setSubagent(ctx, "docs", {
      checkout: { worktreePath: "/work/trees/shop-docs", branch: null },
    });
    const shell = ctx.fake!.latestShell();
    ctx.fake!.emitShell({
      ...shell,
      threads: shell.threads.map((each) =>
        each.id === "thread-docs" ? { ...each, branch: null } : each,
      ),
    } as never);
    await settle();
    expect((await drawnWorker(ctx, "Docs")).slice(3).join(" ")).toBe("in shop-docs · Docs updated");
  },
);

step(
  "progress or result takes up to three lines without hiding the status",
  async (ctx: TurnWorld) => {
    const [, status, model, ...words] = await drawnWorker(ctx, "Tax tests");
    expect([status, model]).toEqual(["Working · Claude · Work", "Opus 4.7"]);
    expect(words).toHaveLength(3);
    expect(words[2]).toEndWith("…");
    expect(`⎇ task/tax · ${REPORT}`).toStartWith(words.join(" ").slice(0, -1));
    // Where the panel is short of lines, the words give theirs up and every state stays.
    await resize(ctx, 130, 24);
    await settle();
    for (const title of ["Tax tests", "Changelog", "Docs"])
      expect((await drawnWorker(ctx, title))[1]).toMatch(/^(Working|Completed) · /);
  },
);

// --- effort and speed -------------------------------------------------------------------------

/** A subagent on `model`, whose own thread runs what `selection` says. */
async function listSubagent(
  ctx: TurnWorld,
  model: string,
  selection: ModelSelection,
  fields: Record<string, unknown> = {},
) {
  ctx.columns = 130;
  await listChildThread(ctx, [{ ...CHILD, modelSelection: selection } as typeof CHILD]);
  await startRun(ctx, 60);
  const shared = { driver: "codex", providerInstanceId: "codex", ...fields };
  (await turns(ctx)).subagents.push(
    subagent({ id: "task-1", title: CHILD.title, child: CHILD.id }, { model, ...shared }),
  );
  await addItem(ctx, "subagent", { ...SUBAGENT, ...shared, status: "running", result: null });
}

const selectionOf = (
  model: string,
  options: Record<string, string | boolean>,
  instance = "codex",
) =>
  ({
    instanceId: instance,
    model,
    options: Object.entries(options).map(([id, value]) => ({ id, value })),
  }) as unknown as ModelSelection;

/** The subagent's own thread says another model or effort now. */
async function runsNow(ctx: TurnWorld, selection: ModelSelection) {
  const shell = ctx.fake!.latestShell();
  ctx.fake!.emitShell({
    ...shell,
    threads: shell.threads.map((each) =>
      each.id === CHILD.id ? { ...each, modelSelection: selection } : each,
    ),
  } as never);
  await settle();
}

/** What the panel and the card in the timeline say of the subagent beside its title. */
async function details(ctx: TurnWorld) {
  await settledPanel(ctx);
  const [, ...lines] = await drawnWorker(ctx, CHILD.title);
  const card = shownLines(ctx).find((line) => line.includes(CHILD.title))!;
  return { panel: lines.join(" · "), card };
}

const TIERS: Record<string, string> = {
  Fast: "priority",
  Ultrafast: "ultrafast",
  Standard: "default",
};

step(
  "a subagent ran on a model with the saved effort {string} and speed {string}",
  (ctx: TurnWorld, effort: string, speed: string) =>
    listSubagent(
      ctx,
      "gpt-5.5",
      selectionOf("gpt-5.5", { reasoningEffort: effort, serviceTier: TIERS[speed]! }),
    ),
);

step("the user looks at the subagent's details", settledPanel);

const MARKERS: Record<string, string> = { "one bolt": " ↯", "two bolts": " ↯↯", none: "" };

step(
  "they show the effort {string} followed by the speed marker {string}",
  async (ctx: TurnWorld, effort: string, marker: string) => {
    const shown = effort[0]!.toUpperCase() + effort.slice(1);
    const { panel, card } = await details(ctx);
    expect(panel).toMatch(new RegExp(`· ${shown}${MARKERS[marker]}( ·|$)`));
    expect(card).toContain(`${shown} effort${MARKERS[marker]} · gpt-5.5`);
  },
);

step("a provider's own subagent runs with no saved effort", (ctx: TurnWorld) =>
  listSubagent(ctx, "gpt-5.5", selectionOf("gpt-5.5", {}), { origin: "provider_native" }),
);

step("its provider reports no effort for the model it runs on", async (ctx: TurnWorld) => {
  // The model has a default, which nobody said this subagent runs at.
  ctx.host!.dispatch("composer.providers.changed", [
    {
      ...provider("codex", "codex", "Codex"),
      models: [
        {
          slug: "gpt-5.5",
          name: "GPT-5.5",
          isCustom: false,
          capabilities: {
            optionDescriptors: [
              {
                id: "reasoningEffort",
                label: "Reasoning",
                type: "select",
                options: [{ id: "medium", label: "Medium", isDefault: true }],
                currentValue: "medium",
              },
            ],
          },
        },
      ],
    },
  ]);
  await settle();
});

const NO_EFFORT = /low|medium|high|effort|↯/i;

step("no effort is shown, not the model's default", async (ctx: TurnWorld) => {
  const { panel, card } = await details(ctx);
  expect(panel).toStartWith("Working · Codex · GPT-5.5");
  expect(`${panel}\n${card}`).not.toMatch(NO_EFFORT);
});

step(
  "an effort the provider reports for another model is not shown either",
  async (ctx: TurnWorld) => {
    await runsNow(ctx, selectionOf("gpt-5.4", { reasoningEffort: "high" }));
    const { panel, card } = await details(ctx);
    expect(`${panel}\n${card}`).not.toMatch(NO_EFFORT);
    // The same report for the model it runs on is.
    await runsNow(ctx, selectionOf("gpt-5.5", { reasoningEffort: "high" }));
    const reported = await details(ctx);
    expect(reported.panel).toContain("GPT-5.5 · High");
    expect(reported.card).toContain("High effort");
  },
);

step("a Claude thread runs at high effort", async (ctx: TurnWorld) => {
  ctx.columns = 130;
  await turns(ctx);
  const selection = selectionOf("claude-sonnet-4-6", { effort: "high" }, "claudeAgent");
  await setThread(ctx, { modelSelection: selection });
});

step(
  "Claude starts a subagent on a model alias such as {string}",
  async (ctx: TurnWorld, alias: string) => {
    const claude = { driver: "claudeAgent", providerInstanceId: "claudeAgent" };
    const native = { ...claude, origin: "provider_native" };
    // Its launch names no effort, which is nobody's to guess until Claude's transcript says it.
    await listSubagent(ctx, alias, selectionOf(alias, {}, "claudeAgent"), native);
    const before = await details(ctx);
    expect(`${before.panel}\n${before.card}`).not.toMatch(NO_EFFORT);
    await runsNow(ctx, selectionOf(alias, { effort: "high" }, "claudeAgent"));
  },
);

const showsEffort = async (ctx: TurnWorld, effort: string) => {
  const { panel, card } = await details(ctx);
  expect(panel).toMatch(new RegExp(`· ${effort}( ·|$)`));
  expect(card).toContain(`${effort} effort`);
};

step("the subagent's details show the effort {string}, not the model's default", showsEffort);

step(
  "the effort stays when the subagent later reports its model under another name",
  async (ctx: TurnWorld) => {
    await runsNow(ctx, selectionOf("claude-opus-4-6", { effort: "high" }, "claudeAgent"));
    await showsEffort(ctx, "High");
    // Another family is another model, whose effort is not this subagent's.
    await runsNow(ctx, selectionOf("claude-haiku-4-5", { effort: "high" }, "claudeAgent"));
    const { panel, card } = await details(ctx);
    expect(`${panel}\n${card}`).not.toMatch(NO_EFFORT);
  },
);

// --- a preview of what it reported --------------------------------------------------------------

const EMOJI = "😀";

/** The subagent at work, reporting `progress` on its card and in the panel. */
async function reports(ctx: TurnWorld, progress: string) {
  ctx.columns = 130;
  const { subagents } = await turns(ctx);
  if (subagents.length === 0) {
    await listSubagent(ctx, "gpt-5.5", selectionOf("gpt-5.5", {}));
    await setSubagent(ctx, "task-1", { model: null });
  }
  await setSubagent(ctx, "task-1", { progress });
  const card = (await turns(ctx)).items.find((item) => item.type === "subagent")!;
  await setItem(ctx, card.id as string, { progress });
}

/** The report as each place previews it: the card in the timeline, and the panel's lines. */
async function previews(ctx: TurnWorld) {
  const { card } = await details(ctx);
  const [, , ...lines] = await drawnWorker(ctx, CHILD.title);
  const screen = await snapshot(ctx);
  expect(screen).not.toContain("\uFFFD");
  expect(screen).toContain(card);
  return { card: card.split("  ").at(-1)!, panel: lines.join("") };
}

step(
  "a subagent that reported 300 characters of progress with an emoji at the 280th",
  (ctx: TurnWorld) => reports(ctx, `${"a".repeat(279)}${EMOJI}${"b".repeat(20)}`),
);

step("the user reads the subagent's preview", async (ctx: TurnWorld) => {
  await previews(ctx);
});

step(
  "the preview is cut before the emoji and ends in {string}",
  async (ctx: TurnWorld, mark: string) => {
    const cut = await previews(ctx);
    for (const place of ["card", "panel"] as const) {
      const kept = cut[place].length - mark.length;
      expect(cut[place]).toBe("a".repeat(kept) + mark);
      // A terminal cuts long before the 280th: with the emoji across that very place, it goes whole.
      await reports(ctx, `${"a".repeat(kept - 1)}${EMOJI}${"b".repeat(20)}`);
      expect((await previews(ctx))[place]).toBe("a".repeat(kept - 1) + mark);
      // One place earlier it fits, and what follows it is cut.
      await reports(ctx, `${"a".repeat(kept - 2)}${EMOJI}${"b".repeat(20)}`);
      expect((await previews(ctx))[place]).toBe("a".repeat(kept - 2) + EMOJI + mark);
    }
  },
);

/** A result and the words of it, as upstream's own cases have them. */
const MARKDOWN = [
  ["![screenshot](screenshots/shot.png) Verified", "screenshot Verified"],
  ["See [docs](https://en.wikipedia.org/wiki/T3_(protocol))", "See docs"],
  ["Wrote [report](outputs/report%20(final).md) twice", "Wrote report twice"],
  ["Wrote [report](outputs/report\\(final.md)", "Wrote report"],
] as const;

step(
  "a subagent's result contains a Markdown image or a Markdown link whose URL contains parentheses",
  (ctx: TurnWorld) => reports(ctx, "Reading"),
);

step("the timeline shows the one-line subagent preview", async (ctx: TurnWorld) => {
  expect((await previews(ctx)).card).toBe("Reading");
});

step(
  /^it strips the leading image "!" marker and the full parenthesised link URL without leaving stray "\)" characters$/,
  async (ctx: TurnWorld) => {
    const card = (await turns(ctx)).items.find((item) => item.type === "subagent")!.id as string;
    for (const [result, words] of MARKDOWN) {
      await setSubagent(ctx, "task-1", { status: "completed", result, completedAt: ago(0) });
      await setItem(ctx, card, { status: "completed", result, completedAt: ago(0) });
      expect(await previews(ctx)).toEqual({ card: words, panel: words });
    }
    // The notice of its end previews the same result.
    await startNotifiedRun(ctx, "<delegated_task_result/>", {
      source: { kind: "delegated_task", taskIds: ["task-1"] },
      outcome: "completed",
      summary: `${CHILD.title} finished`,
      workerThreadId: CHILD.id,
      workerTitle: CHILD.title,
      detail: MARKDOWN[1][0],
    });
    const notice = shownLines(ctx).find((line) => line.includes(`${CHILD.title} finished`));
    expect(notice).toEndWith("  See docs");
  },
);

// --- a finished task's notification -----------------------------------------------------------

const OUTCOMES = [
  ["completed", "finished", "✓ Completed", "12 tests added"],
  ["failed", "failed", "✗ Failed", "The tests do not compile"],
  ["cancelled", "stopped", "− Stopped", "Stopped by the user"],
  ["updated", "updated", "− Updated", "Half of the tests are in"],
] as const;

step("a delegated task finished", async (ctx: TurnWorld) => {
  ctx.columns = 160;
  ctx.rows = 50;
  await listChildThread(ctx, [
    { ...CHILD, modelSelection: selectionOf("gpt-5.5", { reasoningEffort: "high" }) } as never,
  ]);
  (await turns(ctx)).subagents.push(
    subagent(
      { id: "task-1", title: CHILD.title, child: CHILD.id },
      { status: "completed", result: "12 tests added", completedAt: ago(5) },
    ),
  );
});

/** The timeline's lines naming the worker, with every settled turn's fold open. */
async function reportLines(ctx: TurnWorld) {
  const closed = () => shownLines(ctx).find((line) => line.startsWith("▸ "));
  for (let label = closed(); label; label = closed()) await clickText(ctx, label);
  return shownLines(ctx).filter((line) => line.includes(CHILD.title));
}

step("the notification appears in the parent thread", async (ctx: TurnWorld) => {
  for (const [outcome, word, , detail] of OUTCOMES) {
    await startNotifiedRun(ctx, `<delegated_task_result taskId="task-1"/>`, {
      source: { kind: "delegated_task", taskIds: ["task-1"] },
      outcome,
      summary: `${CHILD.title} ${word}`,
      workerThreadId: CHILD.id,
      workerTitle: CHILD.title,
      detail,
    });
    await settleRun(ctx, "completed", 1);
  }
});

step(
  "it shows the subagent's card with the outcome at that time (finished, failed, stopped or updated)",
  async (ctx: TurnWorld) => {
    const cards = OUTCOMES.map(
      ([, word, mark, detail]) =>
        `◈ ${CHILD.title} ${word} ${mark}  ${detail} · gpt-5.5 · High effort`,
    );
    expect(await reportLines(ctx)).toEqual(cards);
    // What becomes of the subagent later is no news of what these told.
    await setSubagent(ctx, "task-1", { status: "failed", result: "Out of memory" });
    expect(await reportLines(ctx)).toEqual(cards);
    const screen = await snapshot(ctx);
    for (const card of cards) expect(screen).toContain(card.slice(0, 40));
  },
);

step("selecting it opens the child thread", async (ctx: TurnWorld) => {
  await clickText(ctx, `${CHILD.title} finished`);
  await settle();
  expect(hostState(ctx, "page").threadId).toBe(CHILD.id);
});

// --- a command left running -------------------------------------------------------------------

interface CommandWorld extends TurnWorld {
  /** Read by the shared "it reads" step (timeline-tool-calls.steps.ts). */
  readsOnRow?: (text: string) => void;
}

const commandLines = (ctx: TurnWorld) => linesOf(lastOf(ctx, "background"));

step("Codex runs {string} as a background command", async (ctx: CommandWorld, command: string) => {
  await startRun(ctx, 300);
  await addItem(ctx, "command_execution", {
    id: "command",
    status: "running",
    input: command,
    startedAt: time(NOW_MS - 120_000),
  });
  await settleRun(ctx, "completed", 250);
  await setItem(ctx, "command", { status: "running", completedAt: null });
  ctx.readsOnRow = (text) => {
    const named = text.replace(/^Running /, "");
    expect(commandLines(ctx)).toEqual([`● Running: ${named} · 2m`]);
  };
});

step("the user looks at the running command", async (ctx: TurnWorld) => {
  expect(await snapshot(ctx)).toContain("Running: ");
});

step("its details show the script with its line breaks", async (ctx: CommandWorld) => {
  // The scenario's command says all of itself on its row; one of three lines opens.
  const script = ["bun test cart", "for f in *.ts; do", '  echo "$f"', "done"];
  const quoted = script.join("\n").replace(/["$]/g, "\\$&");
  await setItem(ctx, "command", { input: `/bin/zsh -lc "${quoted}"` });
  expect(commandLines(ctx)).toEqual(["● Running: bun test cart · 2m ▸ details"]);
  await clickText(ctx, "▸ details");
  await settle();
  expect(commandLines(ctx)).toEqual([
    "● Running: bun test cart · 2m ▾ hide details",
    ...script.map((line) => `    ${line}`),
    "    ↑ Go to where it was started",
  ]);
  const screen = await snapshot(ctx);
  for (const line of script) expect(screen).toContain(line);
  expect(screen).not.toContain("zsh");
});

// --- many agents beside the workspace's own controls --------------------------------------------

const DOZENS = 36;

step("a thread with dozens of previous agents", async (ctx: TurnWorld) => {
  ctx.columns = 130;
  await openThread(ctx, undefined, { vcsStatus: vcsStatus({ refName: "feature/tax" }) });
  const { subagents } = await turns(ctx);
  for (let n = 1; n <= DOZENS; n += 1)
    subagents.push(
      subagent(
        { id: `agent-${n}`, title: `Agent ${n}`, child: `thread-agent-${n}` },
        { status: "completed", result: `Part ${n} done`, completedAt: ago(n) },
      ),
    );
  await sync(ctx);
  expect(await snapshot(ctx)).not.toContain("Agent 1");
});

step("the user expands the previous agents or asks to see more", openPanel);

step("the lineage grows", async (ctx: TurnWorld) => {
  const first = await panelLines(ctx);
  expect(first.join("\n")).toContain("Agent 1 ");
  expect(first.join("\n")).toMatch(/↓ \d+ more/);
  // On past the last one shown, more of them come.
  for (let n = 1; n < DOZENS; n += 1) await pressKey(ctx, "Down");
  await settle();
  const last = await panelLines(ctx);
  expect(last.join("\n")).toContain(`Agent ${DOZENS} `);
  expect(last.join("\n")).toMatch(/↑ \d+ more/);
});

step("the workspace selector and git actions stay available", async (ctx: TurnWorld) => {
  const screen = await snapshot(ctx);
  // Under the prompt, where the thread works; then the actions on that checkout.
  expect(screen).toMatch(/Local checkout +branch feature\/tax/);
  expect(screen).toContain("Send ⏎");
  await pressKey(ctx, "Ctrl+L");
  await settle();
  const git = await snapshot(ctx);
  expect(hostState(ctx, "mode")).toBe("panel");
  expect(git).toContain("│ Source Control");
  expect(git).toContain("on feature/tax");
  expect(hostState(ctx, "git").actions.length).toBeGreaterThan(0);
  expect(git).toContain(`▸ ${hostState(ctx, "git").actions[0].label}`);
  expect(git).toMatch(/Local checkout +branch feature\/tax/);
});

// --- a task list's update beside a running command -----------------------------------------------

step(
  "the agent updated its task list with {string} in progress and then started a command",
  async (ctx: TurnWorld, task: string) => {
    await startRun(ctx, 30);
    const plan = {
      kind: "todo_list",
      steps: [
        { id: "s1", text: "Read the cart", status: "completed" },
        { id: "s2", text: task, status: "running" },
      ],
    };
    (await turns(ctx)).plans.push({ id: "plan-1", threadId: "t1", runId: "run-1", ...plan });
    // The MC's item runs for as long as the list has a step to go.
    await addItem(ctx, "todo_list", { ...plan, planId: "plan-1", status: "running" });
    await addCommand(ctx, 1, "running");
    await clickText(ctx, "previous tool call");
  },
);

const workLines = (ctx: TurnWorld) =>
  itemsOf(ctx, "work").flatMap((item) => item.lines.map((line) => plain(line.text)));

step("the task list update is shown at rest", async (ctx: TurnWorld) => {
  const update = workLines(ctx).find((line) => line.includes("Updated plan"));
  expect(update).toBe("• Updated plan  1/2 done");
  expect(await snapshot(ctx)).toContain("• Updated plan ");
});

step("only the command is shown as running", async (ctx: TurnWorld) => {
  const running = workLines(ctx).filter((line) => /⟳|Running/.test(line));
  expect(running).toEqual(["$ Ran command ⟳ Running  bun test cart-1"]);
});
