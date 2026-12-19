// The Background of settings/general.feature (@tui). The TUI gives each General row a
// page of its own, so the Background only connects the client, with one project for
// the rows a project can override. Each scenario opens its row's page from the palette.
import { step } from "../../steps.ts";
import { connected, fixture, type SettingsWorld } from "../settingsWorld.ts";

step("the user has opened the General settings", async (ctx: SettingsWorld) => {
  fixture(ctx).projects.push("api");
  await connected(ctx);
});
