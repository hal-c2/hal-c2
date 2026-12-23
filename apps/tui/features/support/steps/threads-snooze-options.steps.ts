// threads/snooze.feature's snooze options: the user's own snooze choices, kept
// by the MC in `settings.snoozeOptions`. The user edits them on the Snooze
// options page, and every snooze menu offers them; another device's change
// arrives as the MC's settings push.
import { expect } from "bun:test";
import { DEFAULT_SNOOZE_OPTIONS, ServerSettings, type SnoozeOption } from "@hal-c2/contracts";
import { parseSnoozeOption, snoozeOptionLabel } from "@hal-c2/client-runtime/state/thread-settled";
import { Schema } from "effect";

import { step } from "../../steps.ts";
import { ui } from "../environment.ts";
import {
  chooseRow,
  documentOf,
  fillField,
  fixture,
  mc,
  pageText,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { chooseMenuItem, contextMenu, openMenu, statusText } from "../threadUi.ts";
import { pressKey, settle, snapshot } from "../world.ts";

const decodeSettings = Schema.decodeSync(ServerSettings);

interface SnoozeWorld extends SettingsWorld {
  /** The option a scenario added to the defaults. */
  snoozeOption?: SnoozeOption;
  /** The options the user set, in their order. */
  snoozeOptionsSet?: ReadonlyArray<SnoozeOption>;
  /** The snooze menu's choices, as last opened. */
  snoozeChoices?: ReadonlyArray<Choice>;
}

interface Choice {
  readonly id: string;
  readonly label: string;
}

const WEEKDAYS = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];

const option = (text: string): SnoozeOption => {
  const parsed = parseSnoozeOption(text);
  if (parsed === null) throw new Error(`"${text}" is not a snooze option`);
  return parsed;
};

const optionId = (kept: SnoozeOption) =>
  kept.kind === "after" ? `after:${kept.minutes}` : `at:${kept.day}:${kept.time}`;

/** The Snooze options page, open on what the MC holds. */
async function openPage(ctx: SnoozeWorld): Promise<void> {
  await ui(ctx);
  fixture(ctx);
  ctx.host!.dispatch("section.open", { id: "snoozeOptions" });
  await settle(ctx);
  expect(sectionState(ctx).id).toBe("snoozeOptions");
}

/** Leave the settings page for the thread list. */
async function closePage(ctx: SnoozeWorld): Promise<void> {
  if (sectionState(ctx).id === null) return;
  await pressKey(ctx, "Escape");
  await settle(ctx);
}

/** The snooze submenu of "Refactor cart", as the thread menu shows it. */
async function openChoices(ctx: SnoozeWorld): Promise<ReadonlyArray<Choice>> {
  await closePage(ctx);
  await openMenu(ctx, "Refactor cart");
  await chooseMenuItem(ctx, "Snooze");
  await settle(ctx);
  const menu = contextMenu(ctx);
  expect(menu?.rows[0]).toMatchObject({ label: "Snooze Refactor cart until" });
  return menu!.rows
    .slice(1)
    .flatMap((row): Choice[] => (row.kind === "item" ? [{ id: row.id, label: row.label }] : []));
}

/**
 * The MC's settings document, pushed to the client as it does whenever any device changes
 * them; the client decodes it (what the document leaves out takes its default).
 */
function push(ctx: SnoozeWorld, settings: Record<string, unknown>): void {
  mc(ctx).emitServerSettings(decodeSettings(settings));
}

step(
  /^the local time is (Sunday|Monday|Tuesday|Wednesday|Thursday|Friday|Saturday) (\d{2}):(\d{2})$/,
  (ctx: SnoozeWorld, day: string, hours: string, minutes: string) => {
    // The week of 15 July 2026, the pinned day of the environment's clock (a Wednesday).
    const at = new Date(2026, 6, 12 + WEEKDAYS.indexOf(day), Number(hours), Number(minutes), 0);
    expect(WEEKDAYS[at.getDay()]).toBe(day);
    ctx.nowMs = at.getTime();
  },
);

// --- The user's own options -------------------------------------------------------

step(/^the user sets the snooze options to (.+)$/, async (ctx: SnoozeWorld, list: string) => {
  const wanted = [...list.matchAll(/"([^"]+)"/g)].map((match) => option(match[1]!));
  await openPage(ctx);
  // The page starts on the five defaults: each is changed to a wanted one, the rest removed.
  const held = DEFAULT_SNOOZE_OPTIONS.map(snoozeOptionLabel);
  expect(held.every((label) => pageText(ctx).includes(label))).toBe(true);
  for (const [index, label] of held.entries()) {
    await chooseRow(ctx, label);
    const next = wanted[index];
    await fillField(ctx, next ? snoozeOptionLabel(next) : "");
  }
  ctx.snoozeOptionsSet = wanted;
  expect(documentOf(ctx).settings.snoozeOptions).toEqual(wanted);
});

step(
  /^the user opens the snooze choices for "Refactor cart" on any device$/,
  async (ctx: SnoozeWorld) => {
    // The MC keeps them, so every device reads the same list; it tells each client.
    push(ctx, documentOf(ctx).settings);
    ctx.snoozeChoices = await openChoices(ctx);
  },
);

step("the choices offered are exactly those three, soonest first", async (ctx: SnoozeWorld) => {
  const choices = ctx.snoozeChoices!;
  // On Wednesday at 10:00: today at 12:00, Thursday at 21:00, then Monday at 18:00.
  expect(choices.map((choice) => choice.id)).toEqual([
    "after:120",
    "at:tomorrow:21:00",
    "at:monday:18:00",
  ]);
  expect(choices.map((choice) => choice.label.split(" · ")[0])).toEqual([
    "In 2 hours",
    "Tomorrow",
    "Next week",
  ]);
  expect(await snapshot(ctx)).toContain("In 2 hours");
});

step("the user resets the snooze options", async (ctx: SnoozeWorld) => {
  await pressKey(ctx, "Escape");
  await openPage(ctx);
  await chooseRow(ctx, "Reset to the defaults");
  // No list is the defaults: the key is gone from the MC's document.
  expect("snoozeOptions" in documentOf(ctx).settings).toBe(false);
  expect(statusText(ctx)).toBe("Snooze options reset to the defaults.");
});

step("the five default choices are offered again", async (ctx: SnoozeWorld) => {
  push(ctx, documentOf(ctx).settings);
  const choices = await openChoices(ctx);
  // Wednesday at 10:00: every default is still ahead.
  expect(choices.map((choice) => choice.id)).toEqual(DEFAULT_SNOOZE_OPTIONS.map(optionId));
});

// --- The cap --------------------------------------------------------------------------

step("the user has 8 snooze options", async (ctx: SnoozeWorld) => {
  const eight = [1, 2, 3, 4, 5, 6, 7, 8].map((hours) => option(`In ${hours} hours`));
  fixture(ctx);
  documentOf(ctx).settings.snoozeOptions = eight;
  await openPage(ctx);
  expect(pageText(ctx)).toContain("8 of 8");
});

step("the user tries to add another snooze option", async (ctx: SnoozeWorld) => {
  await chooseRow(ctx, "Add a snooze option");
});

step("the option is not added", (ctx: SnoozeWorld) => {
  // Refused before anything is asked or written.
  expect(sectionState(ctx).input).toBeNull();
  expect(statusText(ctx)).toBe("No more than 8 snooze options can be kept.");
  expect(documentOf(ctx).writes).toEqual([]);
  expect(documentOf(ctx).settings.snoozeOptions).toHaveLength(8);
});

// --- The last option ------------------------------------------------------------------

const LAST = "At least one snooze option must be kept; reset them to bring back the defaults.";

step(/^the only snooze option is "([^"]+)"$/, async (ctx: SnoozeWorld, text: string) => {
  fixture(ctx);
  documentOf(ctx).settings.snoozeOptions = [option(text)];
  await openPage(ctx);
  expect(pageText(ctx)).toContain("1 of 8");
});

step(/^the user removes the snooze option "([^"]+)"$/, async (ctx: SnoozeWorld, text: string) => {
  await chooseRow(ctx, snoozeOptionLabel(option(text)));
  await fillField(ctx, "");
});

step("the user is told at least one snooze option must be kept", (ctx: SnoozeWorld) => {
  expect(statusText(ctx)).toBe(LAST);
});

step(/^"([^"]+)" is still the only snooze option$/, (ctx: SnoozeWorld, text: string) => {
  // Refused before anything is written.
  expect(documentOf(ctx).writes).toEqual([]);
  expect(documentOf(ctx).settings.snoozeOptions).toEqual([option(text)]);
  expect(pageText(ctx)).toContain(snoozeOptionLabel(option(text)));
  expect(pageText(ctx)).toContain("1 of 8");
});

// --- What each choice is called ------------------------------------------------------

step(/^the snooze options include "([^"]+)"$/, async (ctx: SnoozeWorld, text: string) => {
  const added = option(text);
  const options = DEFAULT_SNOOZE_OPTIONS.some((kept) => optionId(kept) === optionId(added))
    ? DEFAULT_SNOOZE_OPTIONS
    : [...DEFAULT_SNOOZE_OPTIONS, added];
  ctx.snoozeOption = added;
  await ui(ctx);
  push(ctx, { snoozeOptions: options });
});

step("the user opens the snooze choices", async (ctx: SnoozeWorld) => {
  ctx.snoozeChoices = await openChoices(ctx);
});

step(/^the choice reads "([^"]+)"$/, async (ctx: SnoozeWorld, label: string) => {
  const choices = ctx.snoozeChoices!;
  const choice = choices.find((candidate) => candidate.id === optionId(ctx.snoozeOption!));
  expect(choice?.label.split(" · ")[0]).toBe(label);
  expect(await snapshot(ctx)).toContain(choice!.label);
});

step("the choice is not offered", (ctx: SnoozeWorld) => {
  const choices = ctx.snoozeChoices!;
  expect(choices.length).toBeGreaterThan(0);
  expect(choices.map((choice) => choice.id)).not.toContain(optionId(ctx.snoozeOption!));
});

step("only one choice wakes the thread at 18:00", (ctx: SnoozeWorld) => {
  const choices = ctx.snoozeChoices!;
  // A choice for later today shows just its time; 18:00 as this clock writes it.
  const evening = new Date(ctx.nowMs!);
  evening.setHours(18, 0, 0, 0);
  const at = evening.toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" });
  expect(choices.filter((choice) => choice.label.endsWith(` · ${at}`))).toHaveLength(1);
});
