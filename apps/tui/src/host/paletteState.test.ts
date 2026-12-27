import { describe, expect, it } from "bun:test";
import { createPropertyMap } from "opentui-qml";

import {
  createPalette,
  suggestOptions,
  type PaletteCommand,
  type PaletteContext,
  type TuiPaletteState,
} from "./paletteState.ts";

const option = (title: string) => ({ title, action: "pick", payload: { id: title } });
const command = (title: string, options: string[]): PaletteCommand => ({
  id: title,
  title,
  action: "open",
  options: () => options.map(option),
});
const suggested = (query: string, ...commands: PaletteCommand[]) =>
  suggestOptions(commands, query).map(({ title }) => title);

describe("suggestions from inside the palette's lists", () => {
  const newIn = command("New thread in...", ["domain", "shop-api", "shop", "new"]);
  const theme = command("Change theme", ["Solarized dark", "Gruvbox dark", "Nord", "Theme park"]);

  it("puts the option named exactly before the ones that only contain the name", () => {
    expect(suggested("shop", newIn)).toEqual(["New thread in shop", "New thread in shop-api"]);
  });

  it("takes the command's words and the option's in any order", () => {
    expect(suggested("dark theme sol", theme)).toEqual(["Change theme: Solarized dark"]);
    expect(suggested("Change theme: nord", theme)).toEqual(["Change theme: Nord"]);
  });

  it("suggests nothing for a query that only names the command", () => {
    // "in" is also inside "domain", and "theme" starts "Theme park".
    for (const query of ["new", "new thread in", "New thread in ", "thread"]) {
      expect(suggested(query, newIn)).toEqual([]);
    }
    expect(suggested("theme", theme)).toEqual([]);
  });

  it("finds an option named like the command after its whole name", () => {
    expect(suggested("new thread in new", newIn)).toEqual(["New thread in new"]);
  });

  it("shows three at most, over every command", () => {
    expect(suggested("d", newIn, theme)).toHaveLength(3);
  });
});

function open(extra: PaletteCommand[] = []) {
  const state = createPropertyMap();
  const ran: Array<[string, unknown]> = [];
  let mode = "compose";
  const palette = createPalette({
    state,
    mode: () => mode as never,
    setMode: (next) => (mode = next),
    context: () =>
      ({ projects: [option("shop"), option("docs")], threadId: null }) as unknown as PaletteContext,
    extraCommands: () => extra,
    run: (action, payload) => ran.push([action, payload]),
  });
  const shown = () => state.get("palette") as TuiPaletteState;
  palette.dispatch("palette.open");
  return {
    ran,
    shown,
    dispatch: palette.dispatch,
    type: (query: string) => palette.dispatch("palette.query.set", { query }),
    titles: () => shown().commands.map(({ title }) => title),
  };
}

describe("a list inside the palette", () => {
  const into = () => {
    const palette = open();
    palette.dispatch("palette.run", { id: "new-in" });
    return palette;
  };

  it("stays in the palette, and running a row acts on it", () => {
    const palette = into();
    expect(palette.shown()).toMatchObject({ open: true, submenu: "New thread in...", query: "" });
    expect(palette.titles()).toEqual(["shop", "docs"]);
    palette.dispatch("palette.run", { index: 1 });
    expect(palette.ran).toEqual([["pick", { id: "docs" }]]);
    expect(palette.shown().open).toBe(false);
  });

  it("is left with Backspace only while nothing is typed", () => {
    const palette = into();
    palette.type("sh");
    expect(palette.dispatch("palette.submenu.leave")).toBe(false);
    palette.type("");
    expect(palette.dispatch("palette.submenu.leave")).toBe(true);
    expect(palette.shown()).toMatchObject({ open: true, submenu: "" });
    expect(palette.titles()).toContain("New thread");
    expect(palette.dispatch("palette.submenu.leave")).toBe(false);
  });

  it("is left with Esc first, then the palette is", () => {
    const palette = into();
    palette.dispatch("palette.back");
    expect(palette.shown()).toMatchObject({ open: true, submenu: "" });
    palette.dispatch("palette.back");
    expect(palette.shown().open).toBe(false);
  });

  it("is forgotten when the palette closes", () => {
    const palette = into();
    palette.dispatch("palette.close");
    palette.dispatch("palette.open");
    expect(palette.shown().submenu).toBe("");
  });
});

it("a command named by the query stays ahead of the suggestions, one matched by a keyword does not", () => {
  const palette = open([
    { id: "a", title: "Shop settings", action: "a" },
    { id: "b", title: "Settings", keywords: "shop", action: "b" },
  ]);
  palette.type("shop");
  expect(palette.titles()).toEqual(["Shop settings", "New thread in shop", "Settings"]);
});
