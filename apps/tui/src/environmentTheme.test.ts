import { describe, expect, test } from "bun:test";

import { canonicalColor, derivePalette, environmentThemePalette } from "./environmentTheme.ts";

// The desktop's `derive` (apps/desktop/shell/src/controllers/theme/color.rs) over
// packages/qml/themes.json, for the roles the TUI paints with: the desktop's own output.
const DESKTOP = {
  "#101418 #3b82f6": {
    canvas: "#101418",
    text: "#e1f0ff",
    textMuted: "#98a3ae",
    border: "#253a5c",
    accent: "#3b82f6",
    sidebarRowSelected: "#28354a",
    messageAction: "#b977e6",
    errorForeground: "#fbd0e8",
    warning: "#f59e0b",
    success: "#00bc7d",
  },
  "#fafafa #3b82f6": {
    canvas: "#fafafa",
    text: "#0c1626",
    textMuted: "#5f6670",
    border: "#bad4ff",
    accent: "#3b82f6",
    sidebarRowSelected: "#bdcde8",
    messageAction: "#a05fcb",
    errorForeground: "#9d174d",
    warning: "#f59e0b",
    success: "#00bc7d",
  },
  "#1e1b2e #f59e0b": {
    canvas: "#1e1b2e",
    text: "#feebd6",
    textMuted: "#b0a29b",
    border: "#5a4122",
    accent: "#f59e0b",
    sidebarRowSelected: "#4e3e2c",
    messageAction: "#bbd55e",
    errorForeground: "#fbd0e8",
    warning: "#f59e0b",
    success: "#00bc7d",
  },
  "#fdf6e3 #268bd2": {
    canvas: "#fdf6e3",
    text: "#071725",
    textMuted: "#5d6568",
    border: "#b5d3ed",
    accent: "#268bd2",
    sidebarRowSelected: "#b9cbdc",
    messageAction: "#856ec1",
    errorForeground: "#9d174d",
    warning: "#f59e0b",
    success: "#00bc7d",
  },
  // A grey accent takes the canvas's hue.
  "#282828 #888888": {
    canvas: "#282828",
    text: "#eeeeee",
    textMuted: "#a9a9a9",
    border: "#525252",
    accent: "#888888",
    sidebarRowSelected: "#4e4c47",
    messageAction: "#87a481",
    errorForeground: "#fbd0e8",
    warning: "#f59e0b",
    success: "#00bc7d",
  },
};

describe("derivePalette", () => {
  for (const [seeds, roles] of Object.entries(DESKTOP)) {
    test(`grows the desktop's palette from ${seeds}`, () => {
      const [canvas, accent] = seeds.split(" ") as [string, string];
      expect(derivePalette(canvas, accent)).toMatchObject(roles);
    });
  }

  test("short hex seeds are spelled out", () => {
    expect(derivePalette("#fff", "#38f")).toMatchObject({ canvas: "#ffffff", accent: "#3388ff" });
  });

  test("seeds that are not colours grow nothing", () => {
    expect(derivePalette("nothing", "#3b82f6")).toBeNull();
    expect(derivePalette("#101418", "red")).toBeNull();
  });
});

describe("environmentThemePalette", () => {
  test("maps the grown palette onto the TUI's roles", () => {
    expect(
      environmentThemePalette({ appearance: "dark", canvas: "#101418", accent: "#3b82f6" }),
    ).toEqual({
      text: "#e1f0ff",
      bg: "#101418",
      dim: "#98a3ae",
      faint: "#253a5c",
      accent: "#3b82f6",
      error: "#fbd0e8",
      success: "#00bc7d",
      warning: "#f59e0b",
      selectedBg: "#28354a",
      keyword: "#b977e6",
      string: "#00bc7d",
      number: "#f59e0b",
      function: "#3b82f6",
      type: "#3b82f6",
    });
  });

  test("a theme's own colours are laid over its seeds", () => {
    const palette = environmentThemePalette({
      appearance: "dark",
      canvas: "#101418",
      accent: "#3b82f6",
      colors: { text: "#ffffff", border: "oklch(0.5 0 0)", textMuted: "not a colour" },
    });
    expect(palette).toMatchObject({ text: "#ffffff", faint: "#636363", dim: "#98a3ae" });
  });

  test("a theme without seeds is its colours over the defaults of its appearance", () => {
    const palette = environmentThemePalette({
      appearance: "light",
      colors: { canvas: "#fdf6e3", accent: "#268bd2" },
    });
    expect(palette.bg).toBe("#fdf6e3");
    expect(palette.accent).toBe("#268bd2");
    // The rest is the light defaults'.
    expect(palette.error).toBe("#9d174d");
    expect(palette.text).toBe(canonicalColor("oklch(0.325698 0.116116 325.037)")!);
  });
});
