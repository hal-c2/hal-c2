import { afterEach, expect, it } from "bun:test";

import type { TextareaRenderable } from "@opentui/core";
import { testQml, type QmlTestApp } from "opentui-qml/testing";

import { drawnTypes } from "./drawnTypes.ts";
import { forgetUndo } from "./editorUndo.ts";
import { editAtPromptCursor } from "./promptCursor.ts";
import { nestItem } from "./promptLists.ts";

const apps: QmlTestApp[] = [];
afterEach(() => {
  for (const app of apps.splice(0)) app.destroy();
});

async function editor() {
  const app = await testQml(
    `import OpenTUI
     TextArea {
       objectName: "composerInput"; focus: true; width: 40; height: 5
       property string told: ""
       onTextEdited: (text) => told = text
       keyBindings: [
         { name: "z", ctrl: true, action: "undo" },
         { name: "r", ctrl: true, action: "redo" },
         { name: "return", action: "newline" }
       ]
     }`,
    { width: 40, height: 5, types: drawnTypes },
  );
  apps.push(app);
  const press = (key: string) => app.pressKey(key, { ctrl: true });
  return {
    app,
    undo: () => press("z"),
    redo: () => press("r"),
    /** The text on screen, once its owner was told the same. */
    text: async () => {
      const shown = (await app.snapshot())
        .split("\n")
        .map((line) => line.trimEnd())
        .join("\n")
        .trimEnd();
      expect(app.root.get("text")).toBe(app.root.get("told"));
      expect(String(app.root.get("text")).trimEnd()).toBe(shown);
      return app.root.get("text");
    },
  };
}

it("undoes a run of typing, a paste and a new line one at a time, and redoes them", async () => {
  const { app, undo, redo, text } = await editor();
  await app.typeText("fix ");
  await app.paste("the tax line");
  await app.typeText(" today");
  await app.pressEnter();
  await app.typeText("please");
  const states = [
    "fix the tax line today\nplease",
    "fix the tax line today\n",
    "fix the tax line today",
    "fix the tax line",
    "fix ",
    "",
  ];
  expect(await text()).toBe(states[0]!);
  for (const state of states.slice(1)) {
    await undo();
    expect(await text()).toBe(state);
  }
  await undo();
  expect(await text()).toBe("");
  for (const state of states.toReversed().slice(1)) {
    await redo();
    expect(await text()).toBe(state);
  }
});

it("keeps erasing, and typing at another place, as actions of their own", async () => {
  const { app, undo, redo, text } = await editor();
  await app.typeText("one two");
  for (let i = 0; i < 3; i += 1) await app.pressKey("BACKSPACE");
  await app.typeText("six");
  await app.pressKey("HOME");
  await app.typeText("a ");
  expect(await text()).toBe("a one six");
  await undo();
  expect(await text()).toBe("one six");
  await undo();
  expect(await text()).toBe("one ");
  await undo();
  expect(await text()).toBe("one two");
  // Typing after an undo leaves nothing to redo.
  await app.typeText("!");
  await redo();
  expect(await text()).toBe("one two!");
});

it("forgets what was done to a text that was replaced", async () => {
  const { app, undo } = await editor();
  await app.typeText("sent");
  app.root.set("text", "another draft");
  await undo();
  expect(app.root.get("text")).toBe("another draft");
  expect(await app.snapshot()).toContain("another draft");
});

it("forgets on request what was done to a text that stays", async () => {
  const { app, undo, text } = await editor();
  await app.typeText("the same words");
  forgetUndo((app.root as unknown as { renderable: TextareaRenderable }).renderable);
  await undo();
  expect(await text()).toBe("the same words");
});

it("takes back an edit of the lines in one step, the caret staying in its word", async () => {
  const { app, undo, redo, text } = await editor();
  // Wide characters: the caret counts cells, the text does not.
  await app.typeText("1. 日本");
  await app.pressEnter();
  await app.typeText("2. 東京 station");
  for (let at = 0; at < 3; at += 1) await app.pressKey("ARROW_LEFT");
  expect(editAtPromptCursor(app.root, nestItem)).toBe(true);
  await app.typeText("|");
  expect(await text()).toBe("1. 日本\n   1. 東京 stat|ion");
  await undo();
  await undo();
  expect(await text()).toBe("1. 日本\n2. 東京 station");
  await redo();
  expect(await text()).toBe("1. 日本\n   1. 東京 station");
});

it("leaves the prompt alone when there is nothing to nest, or text is selected", async () => {
  const { app, text } = await editor();
  await app.typeText("plain");
  expect(editAtPromptCursor(app.root, nestItem)).toBe(false);
  app.root.set("text", "1. a\n2. b");
  const field = (app.root as unknown as { renderable: TextareaRenderable }).renderable;
  field.gotoBufferEnd();
  field.selectAll();
  expect(editAtPromptCursor(app.root, nestItem)).toBe(false);
  expect(app.root.get("text")).toBe("1. a\n2. b");
});
