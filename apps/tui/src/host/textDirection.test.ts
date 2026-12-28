import { afterEach, describe, expect, it } from "bun:test";

import { THEME } from "../theme.ts";
import { chunk, inlineMarkdown, markdownBlockLines, plainText, styled } from "./styledText.ts";
import {
  drawnLabel,
  readsRtl,
  reorderedRows,
  setTerminalReorders,
  terminalReorders,
  visualRows,
} from "./textDirection.ts";

const parts = (markdown: string) => inlineMarkdown(markdown, THEME);
/** The rows `markdown` is drawn on, `room` cells wide. */
const rows = (markdown: string, room: number, rtl: boolean) =>
  visualRows({ chunks: parts(markdown) }, room, rtl).map((row) => plainText(styled(...row)));

describe("which way a block reads", () => {
  it.each([
    ["Run `npm test` before you push", false],
    ["StrictMode: يعيد الـ render مرتين", true],
    // A tie goes to the first word.
    ["שלום world", true],
    ["world שלום", false],
    // Code and links do not vote.
    ["`one` `two` `three` שלום", true],
    ["[one two three](https://a.example) שלום", true],
    ["[שלום](https://a.example)", true],
    // "index.ts" and "v1.2" do not end a sentence.
    ["Open index.ts in v1.2 now שלום עולם", false],
    ["שלום. עולם. This sentence has many more words than those.", true],
    ["12 + 30", false],
  ])("%s", (markdown, rtl) => {
    expect(readsRtl(parts(markdown))).toBe(rtl);
  });
});

describe("right-to-left text on a terminal's row", () => {
  afterEach(() => setTerminalReorders(false));

  // The letters stand for themselves: each row below is what the cells hold from left to right.
  it.each([
    ["אבג דהו", "והד גבא"],
    ["אבג foo bar דהו", "והד foo bar גבא"],
    ["אבג `f(x)` דהו", "והד f(x) גבא"],
    ["אבג `./a.sh` דהו", "והד ./a.sh גבא"],
    ["אבג (דהו)", "(והד) גבא"],
    ["אבג (foo) bar.", ".bar (foo) גבא"],
    ["אבג 12:30 דהו", "והד 12:30 גבא"],
    ["אבג 50% דהו", "והד 50% גבא"],
    // Arabic numbers keep their digits' order, the sign on their left.
    ["ابج 50% د", "د %50 جبا"],
    ["- אבג", "גבא -"],
  ])("%s", (markdown, drawn) => {
    expect(rows(markdown, 40, true).map((row) => row.trimStart())).toEqual([drawn]);
  });

  it("stands against the right edge", () => {
    expect(rows("אבג", 6, true)).toEqual(["   גבא"]);
  });

  it("breaks at spaces, and keeps an indent on its side", () => {
    expect(rows("  אבג דהו זחט", 9, true)).toEqual(["והד גבא  ", "      טחז"]);
    expect(rows("אבגדהוזחט", 4, true)).toEqual(["דגבא", "חזוה", "   ט"]);
  });

  it("turns only the right-to-left words of a line that reads left to right", () => {
    expect(rows("say אבג דהו (זחט) now", 40, false)).toEqual(["say (טחז) והד גבא now"]);
    expect(reorderedRows({ chunks: parts("say it") }, 40, false)).toBeNull();
  });

  it("keeps a table's bars where they are, each cell reading its own way", () => {
    const row = styled(chunk("│"), chunk("אבג  "), chunk("│"), chunk("foo  "), chunk("│"));
    expect(visualRows(row, 13, false, true).map((r) => plainText(styled(...r)))).toEqual([
      "│  גבא│foo  │",
    ]);
  });

  it("wraps a quote before it turns the words, so a phrase reads on from row to row", () => {
    const quote = styled(chunk("│ "), ...parts("say אבג דהו זחט now"));
    expect(visualRows(quote, 13, false).map((r) => plainText(styled(...r)))).toEqual([
      "│ say והד גבא",
      "טחז now",
    ]);
  });

  it("keeps each part's style", () => {
    const [row] = visualRows({ chunks: parts("אבג **דהו**") }, 7, true);
    expect(row!.map(({ text, attributes }) => [text, attributes ?? 0])).toEqual([
      ["והד", 1],
      [" גבא", 0],
    ]);
  });

  it("is only set against the edge where the terminal reorders text itself", () => {
    expect(terminalReorders({ VTE_VERSION: "7802" })).toBe(true);
    expect(terminalReorders({ TERM_PROGRAM: "ghostty" })).toBe(false);
    setTerminalReorders(true);
    expect(rows("אבג", 6, true)).toEqual(["   אבג"]);
    expect(reorderedRows({ chunks: parts("say אבג") }, 40, false)).toBeNull();
  });
});

describe("right-to-left words in a code block", () => {
  afterEach(() => setTerminalReorders(false));

  const drawn = (code: string) => {
    const line = markdownBlockLines(`\`\`\`js\n${code}\n\`\`\``, THEME).find(
      ({ text }) => plainText(text) === code,
    )!;
    // What copying gives, whatever is drawn.
    expect(line.code?.source).toBe(code);
    const rows = reorderedRows(line.text, 60, line.rtl ?? false) ?? [line.text.chunks];
    return rows.map((row) => plainText(styled(...row))).join("\n");
  };

  it.each([
    ['x = "שלום" + y', 'x = "םולש" + y'],
    ['x = "שלום" + 1', 'x = "םולש" + 1'],
    ['f("שלום", "עולם", 2)', 'f("םולש", "םלוע", 2)'],
    ["f('שלום עולם', `אבג`)", "f('םלוע םולש', `גבא`)"],
    // A quote inside the text itself, as in an acronym, goes with its words.
    ['// אמר "שלום" לי, צה"ל', '// ל"הצ ,יל "םולש" רמא'],
  ])("%s", (code, visual) => {
    expect(drawn(code)).toBe(visual);
    setTerminalReorders(true);
    expect(drawn(code)).toBe(code);
  });

  it("holds for inline code in a sentence that reads right to left", () => {
    expect(rows('אבג `f("שלום", 2)` דהו', 40, true)[0]!.trimStart()).toBe('והד f("םולש", 2) גבא');
  });
});

describe("a label, such as a thread's title", () => {
  it("reads its own way, and is cut at the end it is read to", () => {
    expect(drawnLabel("Fix the cart", 20)).toBe("Fix the cart");
    expect(drawnLabel("אבג דהו", 20)).toBe("והד גבא");
    expect(drawnLabel("אבג דהו", 6)).toBe("…ד גבא");
    expect(drawnLabel("אבג `a b` דהו", 20)).toBe("והד `a b` גבא");
  });
});
