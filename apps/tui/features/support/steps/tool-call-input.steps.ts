// What an opened call was given, in the colours of its language (features/timeline/tool-calls.feature).
import { expect } from "bun:test";
import type { RGBA } from "@opentui/core";

import { setColourTheme, THEME } from "../../../src/theme.ts";
import { step } from "../../steps.ts";
import { clickText, plain, settle } from "../threadWorld.ts";
import {
  addItem,
  itemsOf,
  lastOf,
  linesOf,
  settleRun,
  startRun,
  type ShownLine,
  type TurnWorld,
} from "../turnWorld.ts";
import { pressKey, snapshot } from "../world.ts";
import {
  openFold,
  resultParts,
  returnedRows,
  servesReturned,
  type ReturnsWorld,
} from "./timeline-tool-calls.steps.ts";
import type { RevealWorld } from "./tool-call-reveal.steps.ts";

// --- a tool's input -------------------------------------------------------------------------

step("a tool call whose input is valid JSON", async (ctx: ReturnsWorld) => {
  await startRun(ctx);
  servesReturned(ctx, { given: "done", words: "done" });
  const input = { issue: "cart tax", votes: 1.5, open: true };
  await addItem(ctx, "dynamic_tool", { id: "given", toolName: "browser.capture", input });
});

step("the input is highlighted for the current theme", async (ctx: ReturnsWorld) => {
  ctx.cleanups.push(() => setColourTheme("terminal"));
  expect(returnedRows(ctx, "browser.capture")[0]).toBe(
    '{"issue":"cart tax","votes":1.5,"open":true}',
  );
  for (const theme of ["terminal", "gruvbox"]) {
    ctx.host!.dispatch("theme.set", { id: theme });
    await settle();
    expect(resultParts(ctx, "browser.capture")).toEqual([
      ["{", THEME.text],
      [`"issue"`, THEME.type],
      [":", THEME.text],
      [`"cart tax"`, THEME.string],
      [",", THEME.text],
      [`"votes"`, THEME.type],
      [":", THEME.text],
      ["1.5", THEME.number],
      [",", THEME.text],
      [`"open"`, THEME.type],
      [":", THEME.text],
      ["true", THEME.number],
      ["}", THEME.text],
      // What it returned stays muted below it.
      ["done", THEME.dim],
    ]);
  }
});

step("an input that is not JSON shows as plain text", async (ctx: ReturnsWorld) => {
  const input = '{"issue": "cart';
  await addItem(ctx, "dynamic_tool", { id: "words", toolName: "browser.read", input });
  await clickText(ctx, "browser.read");
  await settle();
  expect(resultParts(ctx, "browser.read")).toEqual([
    [input, THEME.dim],
    ["done", THEME.dim],
  ]);
});

// --- a command, as it ran -------------------------------------------------------------------

/** Each command, and what its row says of it. */
const CHAINED = ["cd apps/tui && bun test --bail 1 # quick", "cd apps/tui"] as const;
const HEREDOC = ["python3 - <<'EOF'\nimport os\nEOF\necho ok", "python3 - <<"] as const;
const WRAPPED = [`/bin/bash -lc 'bun -e "const n = 1" && echo $HOME'`, "bun -e"] as const;

/** The agent runs `command` after a word of its own, so its row stands alone. */
async function runs(ctx: ReturnsWorld, command: string) {
  const { length } = Object.keys((ctx.returned ??= {}));
  const id = `shell-${length + 1}`;
  servesReturned(ctx, { [id]: "ok" });
  await addItem(ctx, "assistant_message", { text: `Step ${length + 1}.` });
  await addItem(ctx, "command_execution", { id, input: command, output: "", exitCode: 0 });
}

/** The lines under the call whose row says `label`, without what it returned. */
function given(ctx: TurnWorld, label: string): ShownLine[] {
  const call = itemsOf(ctx, "work").find((item) => plain(item.lines[0]!.text).includes(label));
  expect(call).toBeDefined();
  const [, ...below] = call!.lines;
  expect(plain(below.at(-1)!.text)).toBe("    ok");
  return below.slice(0, -1);
}

const textOf = (lines: ReadonlyArray<ShownLine>) =>
  lines.map((row) => plain(row.text).slice(4)).join("\n");

/** The colour each of `words` is drawn in under the call `label` is on, where it is a part alone. */
function expectColours(ctx: TurnWorld, label: string, words: Record<string, RGBA>) {
  const parts = given(ctx, label).flatMap((row) => row.text.chunks);
  for (const [word, colour] of Object.entries(words)) {
    const part = parts.find(({ text }) => text.trim() === word);
    expect([word, part?.fg]).toEqual([word, colour]);
  }
}

async function opens(ctx: ReturnsWorld, label: string) {
  await clickText(ctx, label);
  await settle();
  await ctx.host!.settled();
}

step(
  "a command row with a chained command, or a script inside a heredoc or a shell wrapper",
  async (ctx: RevealWorld) => {
    ctx.rows = 60;
    await startRun(ctx);
    for (const [command] of [CHAINED, HEREDOC, WRAPPED]) await runs(ctx, command);
    ctx.expands = [CHAINED, HEREDOC, WRAPPED].map(([, label]) => label);
  },
);

step(
  "the command shows as it ran, wrapper included, with the shell's syntax highlighted",
  async (ctx: ReturnsWorld) => {
    for (const [command, label] of [CHAINED, HEREDOC, WRAPPED])
      expect(textOf(given(ctx, label))).toBe(command);
    expectColours(ctx, CHAINED[1], {
      cd: THEME.function,
      bun: THEME.function,
      "--bail": THEME.type,
      "1": THEME.number,
      "# quick": THEME.faint,
    });
    expectColours(ctx, HEREDOC[1], { python3: THEME.function, echo: THEME.function });
    expectColours(ctx, WRAPPED[1], { "/bin/bash": THEME.function, "-lc": THEME.type });
    expect(await snapshot(ctx)).toContain(WRAPPED[0]);
  },
);

step("a script inside it is highlighted in its own language", async (ctx: ReturnsWorld) => {
  // Python and JavaScript colour these as keywords; the shell knows neither.
  await ctx.host!.settled();
  expectColours(ctx, HEREDOC[1], { import: THEME.keyword });
  expectColours(ctx, WRAPPED[1], { const: THEME.keyword });
  expectColours(ctx, WRAPPED[1], { echo: THEME.function, $HOME: THEME.type });
});

step("a PowerShell command is highlighted as PowerShell", async (ctx: ReturnsWorld) => {
  const command = "pwsh -Command 'Get-ChildItem -Path $env:HOME'";
  await runs(ctx, command);
  await opens(ctx, "pwsh -Command");
  expect(textOf(given(ctx, "pwsh -Command"))).toBe(command);
  expectColours(ctx, "pwsh -Command", {
    "Get-ChildItem": THEME.function,
    "-Path": THEME.type,
    "$env:HOME": THEME.type,
  });
});

step(
  "words wrap whole, control characters show as visible symbols, and a blank command gets no blank label",
  async (ctx: ReturnsWorld) => {
    const words = Array.from({ length: 40 }, (_, n) => `src/cart-${n + 1}.test.ts`);
    await runs(ctx, `wc ${words.join(" ")} | tail`);
    await opens(ctx, "wc src/cart-1");
    const rows = textOf(given(ctx, "wc src/cart-1")).split("\n");
    expect(rows.length).toBeGreaterThan(2);
    expect(rows.flatMap((row) => row.trim().split(" "))).toEqual(["wc", ...words, "|", "tail"]);

    await runs(ctx, "printf '\u001b[31mred\u0007\u007f'");
    await opens(ctx, "printf");
    expect(textOf(given(ctx, "printf"))).toBe("printf '␛[31mred␇␡'");
    expect(await snapshot(ctx)).toContain("printf '␛[31mred␇␡'");

    // Alone in its row, then in an opened group, where a command stands as it was typed.
    await runs(ctx, "  \n ");
    expect(plain(lastOf(ctx, "work").lines[0]!.text)).toContain("Ran command");
    await settleRun(ctx, "completed", 30);
    // The turn's heading stays in place, so its last work is further down.
    await openFold(ctx);
    await pressKey(ctx, "Ctrl+End");
    await opens(ctx, "Ran 2 commands");
    const labels = itemsOf(ctx, "work").flatMap((item) => linesOf(item));
    expect(labels.filter((row) => /^\$ +(?:✓|$)/.test(row))).toEqual([]);
    expect(labels.some((row) => row.startsWith("$ Ran command"))).toBe(true);
  },
);
