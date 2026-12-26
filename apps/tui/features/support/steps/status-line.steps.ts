// Steps for tui/status-line.feature: an error stays on the status line until the user
// dismisses it, and the history lists the recent ones.
import { expect } from "bun:test";

import type { TuiSelectState } from "../../../src/host/composerState.ts";
import { step } from "../../steps.ts";
import { changes, ready, runAction, scm, setCheckout, settle, vcsStatus } from "../gitWorld.ts";
import { chooseCommand, clickText, palette } from "../threadUi.ts";
import { checkpoint, settle as settleThread, type ThreadWorld } from "../threadWorld.ts";
import { findObject, pressKey, typeText, type World } from "../world.ts";
import { turnMessages } from "./threadDomain.steps.ts";

/** The screen's last non-blank row: the status line. */
async function statusLine(ctx: World): Promise<string> {
  const screen = (await settle(ctx)).split("\n");
  return screen.findLast((line) => line.trim() !== "") ?? "";
}

step("pulling will fail with {string}", (ctx: World, reason: string) => {
  ctx.fake!.override("runGitPull", () => Promise.reject(new Error(reason)));
});

step("pulling will succeed", (ctx: World) => {
  ctx.fake!.override("runGitPull", () => Promise.resolve());
});

step("the user pulls the branch", async (ctx: World) => {
  await ready(ctx);
  // What the panel's Pull row and the palette's command both fire.
  ctx.host!.dispatch("git.pull");
  await settle(ctx);
});

step("the user submits an empty commit message", async (ctx: World) => {
  setCheckout(ctx, vcsStatus(changes("src/tax.ts")));
  await runAction(ctx, "Commit");
  ctx.host!.dispatch("git.commit", { message: "" });
  await settle(ctx);
});

step("the user rebinds the palette to {string}", async (ctx: World, chord: string) => {
  await ready(ctx);
  ctx.host!.dispatch("keymap.rebind", { action: "palette.open", chord });
  await settle(ctx);
});

step("the key hint row promises {string}", async (ctx: World, hint: string) => {
  await settle(ctx);
  expect((ctx.host!.state.get("statusRow") as { hint: string }).hint).toContain(hint);
});

step("the status line shows {string}", async (ctx: World, text: string) => {
  expect(await statusLine(ctx)).toContain(text);
});

step(
  "the status line shows {string} before {string}",
  async (ctx: World, first: string, second: string) => {
    const line = await statusLine(ctx);
    expect(line).toContain(first);
    expect(line).toContain(second);
    expect(line.indexOf(first)).toBeLessThan(line.indexOf(second));
  },
);

step("the status line no longer shows {string}", async (ctx: World, text: string) => {
  expect(await statusLine(ctx)).not.toContain(text);
});

step("the user clicks {string} on the status line", async (ctx: World, text: string) => {
  await clickText(ctx, text);
});

step("the user runs the palette command {string}", async (ctx: World, name: string) => {
  await chooseCommand(ctx, name);
});

step("the palette does not offer {string}", async (ctx: World, name: string) => {
  await pressKey(ctx, "Ctrl+K");
  expect(palette(ctx).open).toBe(true);
  await typeText(ctx, name);
  expect(palette(ctx).commands.map((command) => command.title)).not.toContain(name);
  await pressKey(ctx, "Esc");
});

step(
  "the picker {string} lists {string} then {string}",
  async (ctx: World, title: string, first: string, second: string) => {
    await settle(ctx);
    const select = ctx.host!.state.get("select") as TuiSelectState;
    expect(select.open).toBe(true);
    expect(select.title).toBe(title);
    expect(select.options.map((option) => option.label)).toEqual([first, second]);
  },
);

// Shared by every TUI scenario that copies a quoted string (status history, a git failure's command).
step("{string} is on the clipboard", async (ctx: World, text: string) => {
  await settle(ctx);
  expect(ctx.clipboard ?? []).toEqual([text]);
});

// --- reading a long error in full ----------------------------------------------------------

interface LongErrorWorld extends ThreadWorld {
  /** The error as the MC sent it. */
  refusal?: string;
  /** Numbers of the output lines that have been on screen. */
  seenLines?: Set<number>;
}

/** The text of the picker's rows as drawn, without its border and padding. */
async function pickerRows(ctx: World): Promise<string[]> {
  const screen = (await settle(ctx)).split("\n");
  const { x, y, width, height } = (
    findObject(ctx, "selectOverlay") as unknown as {
      renderable: { x: number; y: number; width: number; height: number };
    }
  ).renderable;
  return screen.slice(y + 1, y + height - 1).map((line) => line.slice(x + 2, x + width - 2).trim());
}

step("the MC refused to rewind the thread with:", async (ctx: LongErrorWorld, message: string) => {
  ctx.refusal = message;
  await ready(ctx);
  // Two finished turns: the second message has a checkpoint before it to rewind to.
  ctx.fake!.emitThread({
    ...scm(ctx).detail,
    messages: [1, 2].flatMap(turnMessages),
    checkpoints: [1, 2].map((turn) =>
      checkpoint(turn, ["src/tax.ts"], turn * 100 + 50, `a${turn}`),
    ),
  });
  await settleThread();
  ctx.fake!.override("revertCheckpoint", () => Promise.reject(new Error(message)));
  await chooseCommand(ctx, "Edit from a message…");
  // Enter picks the message, and again confirms.
  await pressKey(ctx, "Enter");
  await pressKey(ctx, "Enter");
  await settleThread();
});

/** The highlighted entry's text as the picker shows it, paged through to the end. */
async function wholeDetail(ctx: World): Promise<string[]> {
  const lines: string[] = [];
  for (let page = 0; page < 40; page += 1) {
    const rows = await pickerRows(ctx);
    // The text starts under the entry's time.
    const shown = rows.slice(rows.findIndex((row) => /\d:\d\d:\d\d/.test(row)) + 1);
    const at = /^(\d+)–(\d+) of (\d+)/.exec(shown.at(-1) ?? "");
    if (!at) return shown;
    const [from, to, total] = [Number(at[1]), Number(at[2]), Number(at[3])];
    lines.splice(from - 1, to - from + 1, ...shown.slice(0, to - from + 1));
    if (to === total) return lines;
    await pressKey(ctx, "PageDown");
  }
  throw new Error("the end of the error never came on screen");
}

step(
  "the picker shows the whole error, each of its lines starting a row",
  async (ctx: LongErrorWorld) => {
    const rows = await wholeDetail(ctx);
    const lines = `rewind failed: ${ctx.refusal}`.split("\n");
    // Wrapped at spaces, so the rows read back as the message with its breaks as spaces.
    expect(rows.join(" ").trim()).toBe(lines.join(" "));
    for (const line of lines.slice(1)) {
      expect(rows.some((row) => row.startsWith(line.slice(0, 20)))).toBe(true);
    }
  },
);

step("pulling will fail with {int} lines of output", (ctx: World, count: number) => {
  const output = Array.from({ length: count }, (_, at) => `output line ${at + 1};`).join("\n");
  ctx.fake!.override("runGitPull", () => Promise.reject(new Error(output)));
});

/** Which output lines the picker's rows below the list show. */
async function outputLines(ctx: World): Promise<number[]> {
  return (await pickerRows(ctx)).flatMap((row) => {
    const found = /(?:^|: )output line (\d+);$/.exec(row);
    // The list's own row is the whole output cut to one line.
    return found && !row.startsWith("▸") ? [Number(found[1])] : [];
  });
}

step(
  "the picker shows line {int} of the output but not line {int}",
  async (ctx: LongErrorWorld, shown: number, hidden: number) => {
    const lines = await outputLines(ctx);
    expect(lines).toContain(shown);
    expect(lines).not.toContain(hidden);
    ctx.seenLines ??= new Set(lines);
  },
);

step("the user pages down to the end of the error", async (ctx: LongErrorWorld) => {
  for (let page = 0; page < 40; page += 1) {
    await pressKey(ctx, "PageDown");
    const lines = await outputLines(ctx);
    for (const line of lines) ctx.seenLines!.add(line);
    if (lines.includes(40)) return;
  }
});

step("every line of the output was on screen on the way", (ctx: LongErrorWorld) => {
  expect([...ctx.seenLines!].toSorted((a, b) => a - b)).toEqual(
    Array.from({ length: 40 }, (_, at) => at + 1),
  );
});

step("the picker no longer shows line {int} of the output", async (ctx: World, line: number) => {
  expect(await outputLines(ctx)).not.toContain(line);
});

step("the user turns the wheel down over the picker", async (ctx: World) => {
  await settle(ctx);
  const { x, y } = (
    findObject(ctx, "selectOverlay") as unknown as { renderable: { x: number; y: number } }
  ).renderable;
  await ctx.app!.mockMouse.scroll(x + 2, y + 2, "down");
});

step("pulling will fail with coloured output", (ctx: World) => {
  const output = "\x1b[31mremote refused\x1b[0m\x07\x1b]0;title\x07\r\n\x9b2Jtry again";
  ctx.fake!.override("runGitPull", () => Promise.reject(new Error(output)));
});

step("the screen reads {string} with no control characters", async (ctx: World, text: string) => {
  const screen = await settle(ctx);
  expect(screen).toContain(text);
  expect(screen.replaceAll("\n", "")).not.toMatch(/[\p{Cc}]|\[31m|\]0;title/u);
});
