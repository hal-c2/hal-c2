import { describe, expect, it } from "bun:test";

import { powershellScopes, readShell } from "../shellScript.ts";
import { THEME } from "../theme.ts";
import { breakWords, callDetailRows, callInputRows } from "./callInput.ts";
import { createCodeColours, readWithTreeSitter } from "./codeColours.ts";

const colours = createCodeColours();

/** What an opened call shows of its input once its colours are read, without the indent. */
async function shown(item: Record<string, unknown>, width = 400, row = "") {
  callInputRows(item, width, colours.lines, THEME, row);
  await colours.settled();
  return callInputRows(item, width, colours.lines, THEME, row);
}
const text = (rows: Awaited<ReturnType<typeof shown>>) =>
  rows
    .map((row) =>
      row.chunks
        .map((part) => part.text)
        .join("")
        .slice(4),
    )
    .join("\n");

const command = (input: string) => ({ type: "command_execution", input });
const tool = (input: unknown) => ({ type: "dynamic_tool", input });

describe("callInputRows", () => {
  it.each([
    `echo "unclosed`,
    "cat <<EOF\nno end",
    "cat <<A <<'B C'\none\nA\ntwo\nB C\nls",
    `bash -c 'bash -c "python3 -c \\"import re\\""' && X=1 Y="2 3" ls`,
    "bash -c '\nls\n\n'",
    'for f in *.ts; do echo "$f" `pwd` $(ls) ${X:-1} \\\n  2>&1; done # end',
    `pwsh -Command '@"\nhi\n"@ | Out-Null'`,
    "echo 界é👩‍💻 | tr a b",
  ])("shows a command as it ran: %j", async (input) => {
    expect(text(await shown(command(input)))).toBe(input);
  });

  it.each([
    '{"n": 12345678901234567890, "n": 1e999, "a": [[[[{}]]]]}',
    '{"broken": "\\"',
    `${"[".repeat(300)}${"]".repeat(300)}`,
    "[1, 2",
  ])("shows a text input as it is: %j", async (input) => {
    expect(text(await shown(tool(input), 800))).toBe(input);
  });

  it("shows nothing where the row says it all", async () => {
    expect(await shown(command("bun test cart-1"), 400, "⌘ bun test cart-1 ✓")).toEqual([]);
    expect(await shown(command(" \n"))).toEqual([]);
    expect(await shown(tool({}))).toEqual([]);
    expect(await shown(tool(" "))).toEqual([]);
  });

  it("shows a plain command its row had to clip", async () => {
    const row = "⌘ bun test ca… ✗ exit 1";
    expect(text(await shown(command("bun test cart-1"), 400, row))).toBe("bun test cart-1");
  });

  it("stops a huge input at 200 rows and says there is more", async () => {
    const rows = await shown(tool({ text: "word ".repeat(50_000) }), 60);
    expect(rows).toHaveLength(201);
    expect(text(rows)).toEndWith("… more lines");
  });
});

describe("callDetailRows", () => {
  const details = (value: unknown) =>
    text(
      callDetailRows(
        { type: "dynamic_tool", input: {}, details: value },
        400,
        undefined,
        THEME,
      ) as Awaited<ReturnType<typeof shown>>,
    );

  it.each([
    [42, "42"],
    [0, "0"],
    [false, "false"],
    ["two words", "two words"],
    [{ n: 1 }, '{"n":1}'],
  ])("shows whatever a tool gave as its details: %j", (value, said) => {
    expect(details(value)).toBe(said);
  });

  it("shows nothing for a call without any", () => {
    expect(details(undefined)).toBe("");
    expect(details(null)).toBe("");
  });
});

describe("breakWords", () => {
  it("loses nothing and splits only a word wider than a row", () => {
    const line = "  one two   threethreethree four";
    const rows = breakWords(line, 8, 99);
    expect(rows.join("")).toBe(line);
    expect(rows).toEqual(["  one ", "two   ", "threethr", "eethree ", "four"]);
  });
});

describe("shell and PowerShell scopes", () => {
  // Quadratic reading takes these minutes, not milliseconds.
  it.each(['"\\"', "$", "<<a ", "<<a\n", "a=", "'", "<#", '@"\n', "a-"])(
    "reads %j repeated in one pass",
    async (piece) => {
      const hostile = piece.repeat(Math.ceil((64 * 1024) / piece.length));
      const started = performance.now();
      const { scopes } = readShell(hostile);
      powershellScopes(hostile);
      await readWithTreeSitter(`"\\${hostile}`, "json");
      expect(performance.now() - started).toBeLessThan(2000);
      // Each scope starts where the one before it ended or later.
      expect(scopes.every(([start], at) => at === 0 || start >= scopes[at - 1]![1])).toBe(true);
    },
  );
});
