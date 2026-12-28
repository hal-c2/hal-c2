import { describe, expect, it } from "bun:test";

import { filterFilesystemBrowseEntries, getFilesystemBrowsePath } from "./filesystem.ts";

describe("filesystem browse model", () => {
  it("derives the browse target and navigation state", () => {
    expect(getFilesystemBrowsePath("~/projects/hal-c2")).toEqual({
      isBrowsing: true,
      directoryPath: "~/projects/",
      filterQuery: "hal-c2",
      parentPath: "~/",
      canBrowseUp: true,
    });
    expect(getFilesystemBrowsePath("C:\\Users\\test", "MacIntel").isBrowsing).toBe(false);
    expect(getFilesystemBrowsePath("~/projects/", "", false).isBrowsing).toBe(false);
  });

  it("filters names, hidden directories, and exact matches consistently", () => {
    const entries = [
      { name: ".config", fullPath: "/Users/test/.config" },
      { name: "Code", fullPath: "/Users/test/Code" },
      { name: "codething", fullPath: "/Users/test/codething" },
    ];

    expect(filterFilesystemBrowseEntries(entries, "co")).toEqual({
      visibleEntries: entries.slice(1, 3),
      exactEntry: null,
    });
    expect(filterFilesystemBrowseEntries(entries, "").visibleEntries).toEqual(entries.slice(1));
    expect(filterFilesystemBrowseEntries(entries, ".").visibleEntries).toEqual(entries.slice(0, 1));
    expect(filterFilesystemBrowseEntries(entries, "Code").exactEntry).toEqual(entries[1]);
  });

  it("matches folder names stored decomposed, as macOS stores them", () => {
    const decomposed = { name: "De\u0301veloppement", fullPath: "/Users/me/De\u0301veloppement" };
    expect(filterFilesystemBrowseEntries([decomposed], "d\u00e9v")).toEqual({
      visibleEntries: [decomposed],
      exactEntry: null,
    });
    expect(filterFilesystemBrowseEntries([decomposed], "D\u00e9veloppement").exactEntry).toBe(
      decomposed,
    );
    const composed = { name: "D\u00e9veloppement", fullPath: "/home/me/D\u00e9veloppement" };
    expect(
      filterFilesystemBrowseEntries([decomposed, composed], "D\u00e9veloppement").exactEntry,
    ).toBe(composed);
    // Two spellings of the typed name, neither typed exactly: neither is picked.
    const angstroms = [
      { name: "\u212B", fullPath: "/home/me/\u212B" },
      { name: "A\u030A", fullPath: "/home/me/A\u030A" },
    ];
    expect(filterFilesystemBrowseEntries(angstroms, "\u00C5").exactEntry).toBeNull();
  });
});
