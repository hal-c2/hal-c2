// Settings search (features/settings/search-and-navigation.feature): in the terminal the
// command palette finds each settings page by its name and its keywords.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { connected, fixture, mc, paneWords, sectionState } from "../settingsWorld.ts";
import { palette } from "../threadUi.ts";
import { pressKey, settle, type World } from "../world.ts";

step(
  "the user searches settings for {string} and opens Scheduled tasks",
  async (ctx: World, query: string) => {
    fixture(ctx);
    mc(ctx).on("scheduledTasks.list", () => ({ tasks: [] }));
    await connected(ctx);
    await pressKey(ctx, "Ctrl+K");
    await ctx.app!.typeText(query);
    const screen = await settle(ctx);
    expect(screen).toContain("Scheduled Tasks");
    const { commands, index } = palette(ctx);
    const wanted = commands.findIndex((command) => command.title === "Scheduled Tasks");
    expect(wanted, "the search does not list Scheduled Tasks").toBeGreaterThanOrEqual(0);
    for (let at = index; at < wanted; at += 1) await pressKey(ctx, "Down");
    await pressKey(ctx, "Enter");
    await settle(ctx);
  },
);

step("the user reaches the scheduled tasks settings", async (ctx: World) => {
  expect(sectionState(ctx)).toMatchObject({ open: true, id: "scheduledTasks" });
  expect(await paneWords(ctx)).toContain("New task");
});
