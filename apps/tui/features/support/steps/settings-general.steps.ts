// Steps for settings/general.feature (@tui): the General rows each have their
// own page in the TUI, opened from the palette. "Pull request wakes" is a row
// on its page; the user presses Enter on it and the page writes the fake MC's
// settings document, which these steps read back.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import {
  chooseRow,
  connected,
  documentOf,
  pageText,
  paneWords,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";

const words = (text: string) => text.replace(/\s+/g, " ");

step("the user has opened the General settings", async (ctx: SettingsWorld) => {
  await connected(ctx);
});

step('"Pull request wakes" is on', async (ctx: SettingsWorld) => {
  // The MC stores no value until the user changes it, and no value means on.
  expect(documentOf(ctx).settings.pullRequestWakesEnabled).toBeUndefined();
  await runPaletteCommand(ctx, "Pull request wakes");
  expect(sectionState(ctx).id).toBe("pullRequestWakes");
  expect(words(pageText(ctx))).toContain("Pull request wakes On");
});

step(/^the user turns "Pull request wakes" (on|off)$/, async (ctx: SettingsWorld, turn: string) => {
  await chooseRow(ctx, "Pull request wakes");
  const screen = await paneWords(ctx);
  expect(screen).toContain(`Pull request wakes ${turn === "on" ? "On" : "Off"}`);
  expect(screen).toContain(
    turn === "on" ? "A thread's agent is woken" : "No thread is woken for its pull requests",
  );
});

step(
  /^the MC keeps pull request wakes (on|off) for the environment$/,
  (ctx: SettingsWorld, turn: string) => {
    const document = documentOf(ctx);
    expect(document.settings.pullRequestWakesEnabled).toBe(turn === "on");
    // One write per press: nothing else in the document changed.
    expect(document.writes.at(-1)).toEqual(document.settings);
    expect(Object.keys(document.settings)).toEqual(["pullRequestWakesEnabled"]);
  },
);
