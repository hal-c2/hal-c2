import { describe, expect, it } from "bun:test";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import { defaultThemeToApply, fileColourTheme } from "./colourThemeSetting.ts";

const nightfall = { id: "nightfall" };
const BASE = {
  defaultTheme: "nightfall",
  defaultThemeSetAt: "2026-08-28T00:00:00Z",
  applied: null,
  published: [nightfall],
};
const generation = "nightfall@2026-08-28T00:00:00Z";

describe("defaultThemeToApply", () => {
  it("applies a set once", () => {
    expect(defaultThemeToApply(BASE)).toEqual({ theme: nightfall, generation });
    expect(defaultThemeToApply({ ...BASE, applied: generation })).toBeNull();
  });

  it("applies the same theme again when it is set again", () => {
    const again = { ...BASE, defaultThemeSetAt: "2026-08-29T00:00:00Z", applied: generation };
    expect(defaultThemeToApply(again)?.generation).toBe("nightfall@2026-08-29T00:00:00Z");
  });

  it("applies once per theme when no set time is recorded", () => {
    const untimed = { ...BASE, defaultThemeSetAt: "" };
    expect(defaultThemeToApply(untimed)?.generation).toBe("nightfall");
    expect(defaultThemeToApply({ ...untimed, applied: "nightfall" })).toBeNull();
  });

  it("leaves the client alone for a cleared or unpublished theme", () => {
    expect(defaultThemeToApply({ ...BASE, defaultTheme: "" })).toBeNull();
    expect(defaultThemeToApply({ ...BASE, published: [] })).toBeNull();
  });
});

describe("fileColourTheme", () => {
  const scratch = () => NodeFS.mkdtempSync(NodePath.join(NodeOS.tmpdir(), "tui-theme-"));

  it("keeps the pick, and what was applied per environment, across restarts", () => {
    const path = NodePath.join(scratch(), "nested", "colour-theme.json");
    fileColourTheme(path, "env-1").save({ pick: "gruvbox", applied: generation });
    expect(fileColourTheme(path, "env-1").load()).toEqual({
      pick: "gruvbox",
      applied: generation,
    });
    expect(fileColourTheme(path, "env-2").load()).toEqual({ pick: "gruvbox", applied: null });
    fileColourTheme(path, "env-2").save({ pick: "solarized", applied: "other" });
    expect(fileColourTheme(path, "env-1").load()).toEqual({
      pick: "solarized",
      applied: generation,
    });
  });

  it("holds the choice for the run when the file cannot be read or written", () => {
    const dir = scratch();
    // A directory where the file should be.
    const store = fileColourTheme(dir, "env-1");
    expect(store.load()).toEqual({ pick: null, applied: null });
    store.save({ pick: "gruvbox", applied: generation });
    expect(store.load()).toEqual({ pick: "gruvbox", applied: generation });
  });
});
