import { afterEach, describe, expect, it } from "bun:test";

import { CodeRenderable, RGBA, StyledText, type Renderable } from "@opentui/core";
import { testQml, type QmlTestApp } from "opentui-qml/testing";

import { TerminalBytes } from "../../features/support/terminalBytes.ts";
import { findObject } from "../../features/support/world.ts";
import { drawnTypes } from "./drawnTypes.ts";

// Every pattern here is about control characters.
/* oxlint-disable no-control-regex */

const DIRTY = "one \x1b[31mtwo\x1b[0m\x07 \x1b]0;stolen\x07three \x9d0;stolen\x9cfour";
const DRAWN = "one two three four";
const CLEAN = "日本 e\u0301 👩\u200d💻 ok";

const apps: QmlTestApp[] = [];
afterEach(() => {
  for (const app of apps.splice(0)) app.destroy();
});

const highlighters = (of: Renderable): CodeRenderable[] =>
  of
    .getChildren()
    .flatMap((child) => [
      ...(child instanceof CodeRenderable ? [child] : []),
      ...highlighters(child as Renderable),
    ]);

/** Draw `body` with `text` in its context; answers the screen and the bytes the terminal got. */
async function draw(body: string, context: Record<string, unknown>, types = drawnTypes) {
  const terminal = new TerminalBytes(60, 8);
  const app = await testQml(
    `import OpenTUI\nItem { width: 60; height: 8; flexDirection: "column"; ${body} }`,
    {
      width: 60,
      height: 8,
      context,
      types,
      renderer: { stdout: terminal, bufferedOutput: "stdout" },
    },
  );
  apps.push(app);
  await app.renderOnce();
  // Markdown and code show their text once it is coloured, which is off the frame.
  await Promise.all(highlighters(app.renderer.root).map((code) => code.highlightingDone));
  await app.renderOnce();
  return { app, screen: app.captureCharFrame(), written: terminal.written };
}

/** The bytes without the one bell OpenTUI writes itself, which ends the cursor's colour. */
const fromTexts = (written: string) => written.replace(/\x1b\]12;[^\x07]*\x07/g, "");

function expectClean(written: string) {
  expect(written).not.toContain("stolen");
  expect(written).not.toContain("\x1b[31m");
  expect(fromTexts(written)).not.toMatch(/[\x07\x80-\x9f]/);
}

const KINDS: Record<string, string> = {
  Text: `Text { text: value }`,
  Label: `Label { text: value }`,
  Markdown: `Markdown { width: 60; height: 4; text: value }`,
  Code: `Code { width: 60; height: 4; text: value }`,
  ListView: `ListView { width: 60; height: 4; model: [{ name: value, description: value }] }`,
  TabBar: `TabBar { width: 60; tabWidth: 40; model: [{ name: value, description: value }] }`,
  Rectangle: `Rectangle { width: 40; height: 3; border.width: 1; title: value; bottomTitle: value }`,
  Diff: `Diff { width: 60; height: 4; diff: "--- a/x\\n+++ b/x\\n@@ -1 +1 @@\\n-old\\n+" + value + "\\n" }`,
  TextTable: `TextTable { width: 60; model: [["head"], [value]] }`,
  "a TextInput's placeholder": `TextInput { width: 40; placeholderText: value }`,
  "a TextArea's placeholder": `TextArea { width: 40; height: 2; placeholderText: value }`,
};

describe("the types that draw text", () => {
  for (const [name, body] of Object.entries(KINDS)) {
    it(`${name}: draws the words and sends the terminal no control character`, async () => {
      const { screen, written, app } = await draw(body, { value: DIRTY });
      expect(app.warnings).toEqual([]);
      expect(screen).toContain(DRAWN);
      expectClean(written);
    });

    it(`${name}: draws clean text as OpenTUI does`, async () => {
      const ours = await draw(body, { value: CLEAN });
      const theirs = await draw(body, { value: CLEAN }, {});
      expect(ours.screen).toContain("ok");
      expect(ours.screen).toBe(theirs.screen);
      expect(ours.written).toBe(theirs.written);
    });
  }

  for (const type of ["AsciiText", "BigText"]) {
    it(`${type}: draws only the letters of its words`, async () => {
      const body = `${type} { font: "tiny"; text: value }`;
      const { app, screen, written } = await draw(body, { value: "H\x1b]0;stolen\x07I" });
      expect(app.warnings).toEqual([]);
      expect(screen.trim()).not.toBe("");
      expect(screen).toBe((await draw(body, { value: "HI" })).screen);
      expectClean(written);
    });
  }

  it("keeps the colours the TUI gives its own spans", async () => {
    const red = RGBA.fromHex("#ff0000");
    const value = new StyledText([
      { __isChunk: true, text: "plain \x1b[3" },
      { __isChunk: true, text: "2mred\x07", fg: red },
    ]);
    const { written, screen } = await draw(`Text { text: value }`, { value });
    expect(screen).toContain("plain red");
    expect(written).toContain("\x1b[38;2;255;0;0m");
    expect(written).not.toContain("\x1b[32m");
    expect(fromTexts(written)).not.toContain("\x07");
  });

  it("cleans a text set again later", async () => {
    const { app } = await draw(`Text { id: label; objectName: "label"; text: "first" }`, {});
    findObject({ app } as never, "label").set("text", DIRTY);
    await app.renderOnce();
    expect(app.captureCharFrame()).toContain(DRAWN);
  });
});

describe("a masked field", () => {
  const masked = `TextInput { objectName: "field"; width: 12; height: 1; focus: true; masked: hidden; text: value }`;

  for (const [name, value, dots] of [
    ["its spaces too", "se cr et ", 9],
    ["characters two cells wide", "日本e\u0301x", 6],
    // OpenTUI cuts the line short by the characters it measures as nothing.
    ["control characters", "a\x1b[31mb\x07cd", 8],
  ] as const) {
    it(`draws a dot for each cell, ${name}, and keeps the value`, async () => {
      const { app, screen, written } = await draw(masked, { value, hidden: true });
      expect(screen.split("\n")[0]!.trimEnd()).toBe("•".repeat(dots));
      expect(fromTexts(written)).not.toMatch(/se cr|日|\[31mb|cd/);
      expect(findObject({ app } as never, "field").get("text")).toBe(value);
    });
  }

  it("is typed into, erased and undone like any other", async () => {
    const { app } = await draw(masked, { value: "", hidden: true });
    const field = findObject({ app } as never, "field");
    await app.typeText("sesame-street-42");
    expect(app.captureCharFrame()).not.toMatch(/[a-z0-9]/);
    expect(field.get("text")).toBe("sesame-street-42");
    app.pressKey("BACKSPACE");
    await app.renderOnce();
    expect(field.get("text")).toBe("sesame-street-4");
    expect(app.captureCharFrame()).not.toMatch(/[a-z0-9]/);
  });

  it("shows its text once it is not masked, and its placeholder while it is empty", async () => {
    expect((await draw(masked, { value: "sesame", hidden: false })).screen).toContain("sesame");
    const empty = `TextInput { width: 12; height: 1; masked: true; placeholderText: "The key" }`;
    expect((await draw(empty, {})).screen).toContain("The key");
  });
});

describe("a text field's own value", () => {
  for (const type of ["TextInput", "TextField", "TextArea"]) {
    it(`${type}: pictures its control characters and keeps the value`, async () => {
      // OpenTUI measures a control character as no cells but draws it in one, so the line's
      // last characters fall off its end, one for each: here they are spaces.
      const value = "a\x1b[31mb\x07c\x7fd   ";
      const { app, screen, written } = await draw(
        `${type} { objectName: "field"; width: 40; height: 1; text: value }`,
        { value },
      );
      expect(screen).toContain("a␛[31mb␇c␡d");
      expect(fromTexts(written)).not.toContain("\x07");
      expect(written).not.toContain("a\x1b[31m");
      const field = findObject({ app } as never, "field");
      expect(field.get("plainText") ?? field.get("text")).toBe(value);
    });

    it(`${type}: draws clean text as OpenTUI does`, async () => {
      const body = `${type} { width: 40; height: 1; text: value }`;
      const ours = await draw(body, { value: CLEAN });
      const theirs = await draw(body, { value: CLEAN }, {});
      expect(ours.screen).toContain("ok");
      expect(ours.written).toBe(theirs.written);
    });
  }
});
