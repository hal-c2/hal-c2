import { describe, expect, it } from "bun:test";
import * as XtermHeadless from "@xterm/headless";

import { cancelBrokenOff, splitUnfinished, trimHistory } from "./terminalSequences.ts";

const screenOf = async (...writes: ReadonlyArray<string>) => {
  const term = new XtermHeadless.Terminal({
    cols: 80,
    rows: 6,
    allowProposedApi: true,
    logLevel: "off",
  });
  for (const data of writes) await new Promise<void>((done) => term.write(data, done));
  const rows = Array.from({ length: 6 }, (_, y) =>
    term.buffer.active.getLine(y)!.translateToString(true),
  );
  term.dispose();
  return rows.join("\n").trimEnd();
};

/** What a client writes for `data` arriving in these pieces. */
const pieces = (...arrived: ReadonlyArray<string>) => {
  const writes: string[] = [];
  let held = "";
  for (const data of arrived) {
    const [ready, rest] = splitUnfinished(held + data);
    held = rest;
    writes.push(cancelBrokenOff(ready));
  }
  return { writes, held };
};

// Every kind of sequence, its ends and what breaks it off, with text around it.
const OUTPUT = [
  "start ",
  "\x1b[1;31mred\x1b[0m ",
  "\x1b]0;a title\x07bell ",
  "\x1b]2;another title\x1b\\st ",
  "\x9d2;c1 title\x9cc1 ",
  "\x1bPq#0;2;0;0;0\x1b\\dcs ",
  "\x1b_apc text\x07 still\x1b\\apc ",
  "\x1b(Bcharset ",
  "\x9b1mbold\x9b0m ",
  "\x1b[31\x18cancelled ",
  "\x1b]0;broken off\x1b[4mline\x1b[m ",
  "\x1b[31é build done ",
  "\x1b[é ",
  "\x1b(é ",
  "😀 end",
].join("");
const SHOWN =
  "start red bell st c1 dcs apc charset bold cancelled line é build done é é 😀 end".replace(
    /(.{80})/u,
    "$1\n",
  );

describe("output in pieces", () => {
  it("shows what a program printed past an unfinished sequence", async () => {
    const { writes, held } = pieces("\x1b[31é build done");
    expect(held).toBe("");
    expect(await screenOf(...writes)).toBe("é build done");
  });

  it("reads the same cut anywhere", async () => {
    const whole = await screenOf(...pieces(OUTPUT).writes);
    expect(whole).toBe(SHOWN);
    for (let at = 1; at < OUTPUT.length; at += 1) {
      const { writes, held } = pieces(OUTPUT.slice(0, at), OUTPUT.slice(at));
      expect(held).toBe("");
      expect(await screenOf(...writes)).toBe(whole);
    }
  });

  it("reads the same a character at a time", async () => {
    expect(await screenOf(...pieces(...OUTPUT.split("")).writes)).toBe(SHOWN);
  });

  it("does not wait forever for the end of a long one", () => {
    const image = `\x1bPq${"~".repeat(8000)}`;
    expect(splitUnfinished(image)).toEqual([image, ""]);
  });
});

describe("trimming history", () => {
  it("leaves a history that fits as it is", () => {
    expect(trimHistory("\x1b]0;half", 100)).toBe("\x1b]0;half");
  });

  it("starts outside any sequence wherever the limit cuts", async () => {
    const words = SHOWN.replace("\n", "");
    for (let limit = 1; limit < OUTPUT.length; limit += 1) {
      const trimmed = trimHistory(OUTPUT, limit);
      expect(trimmed.length).toBeLessThanOrEqual(limit);
      expect(OUTPUT.endsWith(trimmed)).toBe(true);
      const screen = (await screenOf(...pieces(trimmed).writes)).replace("\n", "");
      expect(words.endsWith(screen)).toBe(true);
    }
  });

  it("keeps the kind of a sequence the history ends inside, for its end to come", async () => {
    const history = `before\x1b]0;${"long title ".repeat(20)}`;
    const { writes } = pieces(trimHistory(history, 30), "the rest\x07OK");
    expect(await screenOf(...writes)).toBe("OK");
  });

  it("does not start with half a character", () => {
    expect(trimHistory("a😀b", 2)).toBe("b");
  });

  it("takes time in line with a history of many megabytes", () => {
    const history = `\x1b]0;${"t".repeat(8 << 20)}`;
    expect(trimHistory(history, 100)).toBe("\x1b]");
    expect(trimHistory(`${"x".repeat(8 << 20)}OK`, 2)).toBe("OK");
  });
});
