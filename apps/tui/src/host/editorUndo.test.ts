import { afterEach, expect, it } from "bun:test";

import { testQml, type QmlTestApp } from "opentui-qml/testing";

import { drawnTypes } from "./drawnTypes.ts";

const apps: QmlTestApp[] = [];
afterEach(() => {
  for (const app of apps.splice(0)) app.destroy();
});

async function editor() {
  const app = await testQml(
    `import OpenTUI
     TextArea {
       focus: true; width: 40; height: 5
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
