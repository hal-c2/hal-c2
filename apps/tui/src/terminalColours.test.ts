import { describe, expect, it } from "bun:test";
import { RGBA } from "@opentui/core";

import { colourReply, terminalColours, watchOuterColours } from "./terminalColours.ts";

const own = { text: RGBA.fromHex("#102030"), bg: RGBA.fromHex("#fafafa") };
const left = { text: RGBA.defaultForeground(), bg: RGBA.defaultBackground() };
const colours = { text: [0x10, 0x20, 0x30], background: [0xfa, 0xfa, 0xfa] } as const;

describe("the colours the terminal is drawn with", () => {
  it("are the theme's where it has its own", () => {
    expect(terminalColours(own, { text: null, background: null, mode: "dark" })).toEqual(colours);
  });

  it("are the user's terminal's where the theme leaves them to it", () => {
    const outer = { text: [1, 2, 3], background: [4, 5, 6], mode: "light" } as const;
    expect(terminalColours(left, outer)).toEqual({ text: [1, 2, 3], background: [4, 5, 6] });
  });

  it("are black on white or the reverse for a terminal that says only light or dark", () => {
    const light = terminalColours(left, { text: null, background: null, mode: "light" });
    expect(light).toEqual({ text: [0, 0, 0], background: [255, 255, 255] });
    const dark = terminalColours(left, { text: null, background: null, mode: "dark" });
    expect(dark).toEqual({ text: [255, 255, 255], background: [0, 0, 0] });
  });

  it("are unknown when nothing says", () => {
    expect(terminalColours(left, { text: null, background: null, mode: null })).toBeNull();
    expect(terminalColours(left, null)).toBeNull();
  });
});

describe("answering a colour query", () => {
  it("gives the colour asked for", () => {
    expect(colourReply(11, "?", colours)).toBe("\x1b]11;rgb:fafa/fafa/fafa\x1b\\");
    expect(colourReply(10, "?", colours)).toBe("\x1b]10;rgb:1010/2020/3030\x1b\\");
  });

  it("gives both to a query for both, and leaves the cursor's", () => {
    expect(colourReply(10, "?;?;?", colours)).toBe(
      "\x1b]10;rgb:1010/2020/3030\x1b\\\x1b]11;rgb:fafa/fafa/fafa\x1b\\",
    );
  });

  it("repeats nothing of the output", () => {
    expect(colourReply(11, "rm -rf ~\r", colours)).toBe("");
    expect(colourReply(11, "?\r", colours)).toBe("");
    expect(colourReply(11, "?", null)).toBe("");
  });
});

describe("the user's own terminal", () => {
  it("is read from its answers, which the renderer still gets", () => {
    const outer = watchOuterColours();
    expect(outer.read("\x1b]10;rgb:00/80/ff\x07")).toBe(false);
    expect(outer.read("\x1b]11;rgb:ffff/8080/0000\x1b\\")).toBe(false);
    expect(outer.read("typed")).toBe(false);
    expect(outer.colours("dark")).toEqual({
      text: [0, 0x80, 0xff],
      background: [0xff, 0x80, 0],
      mode: "dark",
    });
  });
});
