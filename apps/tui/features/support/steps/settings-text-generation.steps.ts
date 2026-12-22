// Steps for the title instructions scenario of mc/orchestration/text-generation.feature
// (@tui): the Text generation page stores them where the MC's title writer reads them
// (`threadTitleInstructions`), for the environment or one project.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import {
  chooseRow,
  connected,
  documentOf,
  fillField,
  pageText,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";

const words = (text: string) => text.replace(/\s+/g, " ");
const INSTRUCTIONS = "Start with the ticket number";

step(
  "the user sets thread title instructions in the text generation settings",
  async (ctx: SettingsWorld) => {
    await connected(ctx);
    await runPaletteCommand(ctx, "Text generation");
    expect(sectionState(ctx).id).toBe("textGeneration");
    expect(words(pageText(ctx))).toContain("Thread title instructions None");
    await chooseRow(ctx, "Thread title instructions");
    await fillField(ctx, INSTRUCTIONS);
  },
);

// The MC hands the stored value to its title writer for new and regenerated titles
// (the @mc scenario "Thread title instructions are given to the title writer").
step("new and regenerated titles follow them", (ctx: SettingsWorld) => {
  expect(documentOf(ctx).settings.threadTitleInstructions).toBe(INSTRUCTIONS);
  expect(words(pageText(ctx))).toContain(`Thread title instructions ${INSTRUCTIONS}`);
});

step(
  "a project can override them, and restoring defaults clears them",
  async (ctx: SettingsWorld) => {
    await chooseRow(ctx, "Applies to");
    expect(words(pageText(ctx))).toContain("Applies to demo");
    // Nothing set for the project yet: it follows the environment.
    expect(words(pageText(ctx))).toContain(`Thread title instructions ${INSTRUCTIONS}`);
    await chooseRow(ctx, "Thread title instructions");
    await fillField(ctx, "Keep it under six words");
    const settings = documentOf(ctx).settings;
    expect(settings.projectSettingsOverrides).toEqual({
      demo: { threadTitleInstructions: "Keep it under six words" },
    });
    expect(settings.threadTitleInstructions).toBe(INSTRUCTIONS);
    expect(words(pageText(ctx))).toContain(
      "Thread title instructions Keep it under six words · this project",
    );
    // The way back: the project follows the environment again.
    await chooseRow(ctx, "Restore defaults");
    expect(documentOf(ctx).settings.projectSettingsOverrides).toEqual({ demo: {} });
    expect(words(pageText(ctx))).toContain(`Thread title instructions ${INSTRUCTIONS}`);
    // And the environment's own are cleared.
    await chooseRow(ctx, "Applies to");
    expect(words(pageText(ctx))).toContain("Applies to Every project");
    await chooseRow(ctx, "Restore defaults");
    expect("threadTitleInstructions" in documentOf(ctx).settings).toBe(false);
    expect(words(pageText(ctx))).toContain("Thread title instructions None");
  },
);
