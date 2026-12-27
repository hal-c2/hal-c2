// Steps for the auto-settle rows of settings/general.feature (@tui): the
// Auto-settle page sets when the MC settles threads on its own, for the
// environment or for one project.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import {
  chooseRow,
  documentOf,
  fillField,
  openSection,
  pageText,
  paneWords,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { pressKey, settle } from "../world.ts";

const DAYS = "Days of inactivity before auto-settle";
const words = (text: string) => text.replace(/\s+/g, " ");

// The Background connected the client (settings-general-background.steps.ts); the page
// opens here, after the MC's settings are what the scenario says.
step('"Auto-settle inactive threads" is off', async (ctx: SettingsWorld) => {
  documentOf(ctx).settings = { sidebarAutoSettleAfterDays: null };
  await runPaletteCommand(ctx, "Auto-settle threads");
  expect(sectionState(ctx).id).toBe("autoSettle");
  expect(words(pageText(ctx))).toContain("Auto-settle inactive threads Off");
});

step('"Keep threads with a PR" is not shown', (ctx: SettingsWorld) => {
  expect(pageText(ctx)).not.toContain("Keep threads with a PR");
});

step(/^the user turns (?:inactive settling|it) on$/, async (ctx: SettingsWorld) => {
  await chooseRow(ctx, "Auto-settle inactive threads");
  expect(words(pageText(ctx))).toContain("Auto-settle inactive threads On");
});

step('"Keep threads with a PR" is shown and off', (ctx: SettingsWorld) => {
  expect(words(pageText(ctx))).toContain("Keep threads with a PR Off");
});

step("a project can override it", async (ctx: SettingsWorld) => {
  await chooseRow(ctx, "Applies to");
  expect(words(pageText(ctx))).toContain("Applies to api");
  await chooseRow(ctx, "Keep threads with a PR");
  expect(
    (documentOf(ctx).settings.projectSettingsOverrides as Record<string, unknown>).api,
  ).toEqual({ sidebarAutoSettleKeepPullRequests: true });
  expect(words(pageText(ctx))).toContain("Keep threads with a PR On · this project");
  // The way back: the project follows the environment again.
  await chooseRow(ctx, "Clear project override: Keeping threads with a PR");
  expect(documentOf(ctx).settings.projectSettingsOverrides).toEqual({ api: {} });
  expect(words(pageText(ctx))).toContain("Keep threads with a PR Off");
});

step("the number of days before settling is shown with its default", (ctx: SettingsWorld) => {
  expect(documentOf(ctx).settings.sidebarAutoSettleAfterDays).toBe(3);
  expect(words(pageText(ctx))).toContain("Days of inactivity before auto-settle 3 days");
});

step("the user can change the number of days", async (ctx: SettingsWorld) => {
  await chooseRow(ctx, "Days of inactivity before auto-settle");
  await fillField(ctx, "10");
  expect(documentOf(ctx).settings.sidebarAutoSettleAfterDays).toBe(10);
  expect(words(pageText(ctx))).toContain("Days of inactivity before auto-settle 10 days");
  // Not a number of days: nothing is stored.
  await chooseRow(ctx, "Days of inactivity before auto-settle");
  await fillField(ctx, "91");
  expect(documentOf(ctx).settings.sidebarAutoSettleAfterDays).toBe(10);
});

/** The page's one-line field as drawn: its label and what is typed in it. */
const fieldText = async (ctx: SettingsWorld) =>
  /Days of inactivity, 1 to 90 ▸ (\d*)/.exec(await paneWords(ctx))?.[1];

step("the user has partly edited a delay of 14 days", async (ctx: SettingsWorld) => {
  documentOf(ctx).settings = { sidebarAutoSettleAfterDays: 14 };
  await openSection(ctx, "autoSettle");
  await chooseRow(ctx, DAYS);
  // "14" with its last digit gone and another typed: a delay the MC would take.
  await pressKey(ctx, "Backspace");
  await ctx.app!.typeText("0");
  expect(await fieldText(ctx)).toBe("10");
});

step("Settings stays open with the delay restored to 14 days", async (ctx: SettingsWorld) => {
  await settle(ctx);
  expect(sectionState(ctx)).toMatchObject({ open: true, id: "autoSettle", input: null });
  expect(await paneWords(ctx)).toContain(`${DAYS} 14 days`);
  expect(documentOf(ctx).settings.sidebarAutoSettleAfterDays).toBe(14);
  // The edit is gone from the field too, not kept for the next time it opens.
  await chooseRow(ctx, DAYS);
  expect(await fieldText(ctx)).toBe("14");
});
