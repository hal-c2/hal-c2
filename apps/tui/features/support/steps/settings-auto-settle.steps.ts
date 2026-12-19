// Steps for the auto-settle rows of settings/general.feature (@tui): the
// Auto-settle page sets when the MC settles threads on its own, for the
// environment or for one project.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { settle } from "../world.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import {
  chooseRow,
  connected,
  documentOf,
  fillField,
  fixture,
  pageText,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";

const words = (text: string) => text.replace(/\s+/g, " ");

async function openAutoSettle(ctx: SettingsWorld): Promise<void> {
  fixture(ctx).projects.push("api");
  await connected(ctx);
  await runPaletteCommand(ctx, "Auto-settle threads");
  expect(sectionState(ctx).id).toBe("autoSettle");
}

step("the user has opened the General settings", openAutoSettle);

step('"Auto-settle inactive threads" is off', async (ctx: SettingsWorld) => {
  documentOf(ctx).settings = { sidebarAutoSettleAfterDays: null };
  // The page read the MC's settings before this scenario changed them.
  ctx.host!.dispatch("section.open", { id: "autoSettle" });
  await settle(ctx);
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
