// Options inside the palette's submenus, found from its search (navigation/command-palette.feature).
import { expect } from "bun:test";

import type { TuiPaletteState } from "../../../src/host/paletteState.ts";
import { currentColourTheme, setColourTheme } from "../../../src/theme.ts";
import { step } from "../../steps.ts";
import { project, shell } from "../fakeClient.ts";
import { pressKey, settle, snapshot, typeText, type World } from "../world.ts";

const palette = (ctx: World) => ctx.host!.state.get("palette") as TuiPaletteState;
const titles = (ctx: World) => palette(ctx).commands.map((command) => command.title);
/** The options offered beside the commands, which are named after the submenu they are in. */
const suggestions = (ctx: World) =>
  titles(ctx).filter((title) => /^(?:New thread in |Change theme: )(?!\.)/.test(title));

/** Projects enough, and themes enough, that a loose search would list more than three. */
async function offer(ctx: World): Promise<void> {
  ctx.cleanups.push(() => setColourTheme("terminal"));
  const { threads, projects } = shell();
  ctx.fake!.emitShell(
    shell(
      threads as never,
      [
        ...projects,
        ...["workshop", "shop", "shop-api", "shopfront", "docs"].map((title) => ({
          ...project,
          id: `p-${title}`,
          title,
          workspaceRoot: `/repo/${title}`,
        })),
      ] as never,
    ) as never,
  );
  const server = ctx.fake!.settings;
  server.environmentThemes = ["Dracula", "Nord dark", "Ayu dark"].map((name) => ({
    id: name.toLowerCase().replace(" ", "-"),
    name,
    appearance: "dark",
    canvas: "#282a36",
    accent: "#bd93f9",
  })) as never;
  server.emitEnvironmentThemes();
  await settle(ctx);
}

step("the user types {string} in the palette", async (ctx: World, query: string) => {
  await offer(ctx);
  await pressKey(ctx, "Ctrl+K");
  await typeText(ctx, query);
  await settle(ctx);
  expect(palette(ctx)).toMatchObject({ open: true, query });
});

step("{string} is suggested first", async (ctx: World, suggestion: string) => {
  expect(titles(ctx)[0]).toBe(suggestion);
  expect(await snapshot(ctx)).toContain(`▸ ${suggestion}`);
});

step("at most three suggestions are shown", async (ctx: World) => {
  const [first, ...rest] = suggestions(ctx);
  expect(rest.length).toBeLessThan(3);
  // "shop" is in the names of four projects, so the limit is what held one back.
  if (first === "New thread in shop") expect(rest).toHaveLength(2);
  // The first is highlighted: Enter does it, with no submenu in between.
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(palette(ctx).open).toBe(false);
  if (first === "New thread in shop") {
    expect(ctx.host!.state.get("newThread")).toMatchObject({ projectName: "shop" });
  } else {
    expect(currentColourTheme()).toContain("dracula");
  }
});

step("none of its themes are suggested", (ctx: World) => {
  expect(suggestions(ctx)).toEqual([]);
});

step("the palette shows the {string} submenu", async (ctx: World, title: string) => {
  await offer(ctx);
  await pressKey(ctx, "Ctrl+K");
  await typeText(ctx, title);
  expect(titles(ctx)[0]).toBe(title);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(palette(ctx)).toMatchObject({ open: true, submenu: title, query: "" });
  expect(titles(ctx)).toContain("workshop");
  expect(titles(ctx)).not.toContain("Add project");
  expect(await snapshot(ctx)).toContain(title);
});
