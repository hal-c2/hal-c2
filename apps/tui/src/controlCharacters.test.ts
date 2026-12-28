import { describe, expect, it } from "bun:test";

import { RGBA, StyledText, type TextChunk } from "@opentui/core";

import {
  hasControls,
  printable,
  printableChunks,
  printableContent,
  printableEntity,
  printableSource,
} from "./controlCharacters.ts";

const RED = RGBA.fromHex("#ff0000");
const BLUE = RGBA.fromHex("#0000ff");
const chunk = (text: string, fg = RED): TextChunk => ({ __isChunk: true, text, fg });
const texts = (chunks: TextChunk[]) => chunks.map((part) => part.text);

describe("printable", () => {
  it.each([
    ["a colour", "a\x1b[31mb\x1b[0mc", "abc"],
    ["a colour with colons", "a\x1b[38:2::1:2:3mb", "ab"],
    ["a cursor move", "a\x1b[2;5Hb", "ab"],
    ["a cursor move by a fraction", "a\x1b[1.5Ab", "ab"],
    ["a private mode", "a\x1b[?25lb", "ab"],
    ["a one-character CSI", "a\x9b31mb", "ab"],
    ["a title ended by a bell", "a\x1b]0;title\x07b", "ab"],
    ["a title ended by ESC \\", "a\x1b]0;title\x1b\\b", "ab"],
    ["a title ended by its C1 end", "a\x9d0;title\x9cb", "ab"],
    ["a link", "a\x1b]8;;https://x.example\x1b\\b\x1b]8;;\x1b\\c", "abc"],
    ["a clipboard write", "a\x1b]52;c;c3RvbGVu\x07b", "ab"],
    ["a device string", "a\x1bP+q544e\x1b\\b", "ab"],
    ["an application string", "a\x1b_Gf=100;AAAA\x1b\\b", "ab"],
    ["a privacy message", "a\x1b^secret\x1b\\b", "ab"],
    ["a start of string", "a\x1bXsecret\x1b\\b", "ab"],
    ["a title over two lines", "a\x1b]0;ti\ntle\x07b", "ab"],
    ["a title that never ends", "a\x1b]0;title\nb", "a\nb"],
    ["a title broken off by a colour", "a\x1b]0;title\x1b[31mb", "ab"],
    ["a charset", "a\x1b(Bb", "ab"],
    ["a reset", "a\x1bcb", "ab"],
    ["a sequence cut short", "ab\x1b[3", "ab"],
    ["an escape alone", "ab\x1b", "ab"],
    ["a bell, a backspace and a delete", "a\x07\x08\x7fb", "ab"],
    ["C1 controls", "a\x80\x85\x88b", "ab"],
    ["line breaks of every kind", "a\r\nb\rc\nd", "a\nb\nc\nd"],
  ])("takes %s out", (_name, raw, drawn) => {
    expect(printable(raw)).toBe(drawn);
    expect(hasControls(printable(raw))).toBe(false);
  });

  it("leaves every other text as it is", () => {
    for (const text of [
      "",
      "plain [31m text ]0;title",
      "a\tb\n\tc\n",
      "日本語 e\u0301 👩\u200d💻 \u00a0 \u2028 🇮🇸 ﷺ",
    ]) {
      expect(printable(text)).toBe(text);
    }
  });

  it("leaves nothing of a sequence that arrives in two pieces, wherever it is cut", () => {
    const whole = "one \x1b[1;31mtwo\x1b[0m \x1b]0;title\x07three\x1b]8;;https://x\x1b\\ four";
    for (let cut = 0; cut <= whole.length; cut += 1) {
      const first = whole.slice(0, cut);
      expect(hasControls(printable(first))).toBe(false);
      expect(printable(first + whole.slice(cut))).toBe("one two three four");
    }
  });

  it("reads a long run of unfinished sequences in linear time", () => {
    const starts = "\x1b]".repeat(200_000);
    const began = performance.now();
    expect(printable(starts)).toBe("");
    // Quadratic would be minutes.
    expect(performance.now() - began).toBeLessThan(5_000);
  });
});

describe("printableSource", () => {
  it("keeps a sequence's line breaks, so line numbers still fit", () => {
    expect(printableSource("a\x1b]0;ti\ntle\x07b\r\nc")).toBe("a\ntleb\nc");
    const clean = "a\n\tb\n";
    expect(printableSource(clean)).toBe(clean);
  });
});

describe("printableChunks", () => {
  it("keeps the colours of what is left of a sequence split over chunks", () => {
    const out = printableChunks([
      chunk("one \x1b]0;ti"),
      chunk("", BLUE),
      chunk("tl", BLUE),
      chunk("e\x07 two", BLUE),
      chunk("\x1b[3"),
      chunk("1m three"),
    ]);
    expect(texts(out)).toEqual(["one ", "", "", " two", "", " three"]);
    expect(out.map((part) => part.fg)).toEqual([RED, BLUE, BLUE, BLUE, RED, RED]);
  });

  it("cuts several sequences out of one chunk", () => {
    expect(texts(printableChunks([chunk("a\x1b[1mb\x07c\r\nd"), chunk("e\x1bcf")]))).toEqual([
      "abc\nd",
      "ef",
    ]);
  });

  it("drops a link whose address holds a control character, not its text", () => {
    const link = { url: "https://x.example/\x07\x1b]0;title\x07" };
    const kept = { url: "https://x.example/" };
    const out = printableChunks([
      { ...chunk("bad"), link },
      { ...chunk("good"), link: kept },
    ]);
    expect(texts(out)).toEqual(["bad", "good"]);
    expect(out.map((part) => part.link)).toEqual([undefined, kept]);
  });

  it("hands clean styled text back as the same object", () => {
    const clean = new StyledText([chunk("a"), chunk("日本", BLUE)]);
    expect(printableContent(clean)).toBe(clean);
    const dirty = printableContent(new StyledText([chunk("a\x07")])) as StyledText;
    expect(texts(dirty.chunks)).toEqual(["a"]);
  });
});

describe("printableEntity", () => {
  it("cleans every text of an entity, and only makes what it changed", () => {
    const steps = [{ text: "clean" }];
    const at = new Date(0);
    const entity = { id: "i", steps, at, count: 2, failure: { message: "no\x1b[31mpe\x07" } };
    const drawn = printableEntity(entity);
    expect(drawn).toEqual({ ...entity, failure: { message: "nope" } });
    expect(drawn.steps).toBe(steps);
    expect(drawn.at).toBe(at);
    expect(entity.failure.message).toContain("\x1b");
  });

  it("reads an entity once: the same object gives the same answer", () => {
    const clean = { text: "clean" };
    expect(printableEntity(clean)).toBe(clean);
    let reads = 0;
    const dirty = Object.defineProperty({} as { text: string }, "text", {
      enumerable: true,
      get: () => {
        reads += 1;
        return "a\x07";
      },
    });
    const first = printableEntity(dirty);
    const after = reads;
    expect(printableEntity(dirty)).toBe(first);
    expect(reads).toBe(after);
  });

  it("leaves a file change's source alone", () => {
    const change = { diffStr: "+a\x07\n", path: "a\x07" };
    expect(printableEntity(change)).toEqual({ diffStr: "+a\x07\n", path: "a" });
  });
});
