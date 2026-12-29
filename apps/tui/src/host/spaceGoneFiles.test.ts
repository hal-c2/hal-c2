import { expect, test } from "bun:test";
import type { SpaceFilesListResult } from "@hal-c2/contracts";

import { createGoneFiles, goneFileKey, goneFileText } from "./spaceGoneFiles.ts";

const result = (...missing: Array<readonly [path: string, pageId: string]>) =>
  ({
    config: "default",
    files: [],
    spaceId: "ps1",
    missing: missing.map(([relativePath, pageId]) => ({
      relativePath,
      kind: "page",
      page: { spaceId: "ps1", pageId, title: `Page ${pageId}` },
    })),
  }) as unknown as SpaceFilesListResult;

test("a gone file's row leads back to its page, by the page and not the path", () => {
  const gone = createGoneFiles();
  gone.know("p1", result(["docs/a|b.md", "one"], ["docs/a|b.md", "two"]));
  const [first, second] = gone.of("p1");
  expect(goneFileKey("p1", first!)).not.toBe(goneFileKey("p1", second!));
  expect(gone.at(goneFileKey("p1", second!).slice("gone:".length))).toBe(second!);
  expect(gone.keyOf("p1", "page", "two")).toBe("gone:p1|two");
  expect(goneFileText(first!)).toBe("docs/a|b.md · gone, its page “Page one” is kept");
});

test("a row leads back to its page whatever its project's id holds", () => {
  const gone = createGoneFiles();
  gone.know("p", result(["a.md", "1|one"]));
  gone.know("p|1", result(["b.md", "two"]));
  expect(gone.at("p|1|two")?.relativePath).toBe("b.md");
  expect(gone.at("p|1|one")?.relativePath).toBe("a.md");
});

test("a file that came back, another project's and an older MC's list name none", () => {
  const gone = createGoneFiles();
  gone.know("p1", result(["a.md", "one"]));
  expect(gone.of("p2")).toEqual([]);
  expect(gone.keyOf("p2", "page", "one")).toBeNull();
  gone.know("p1", { config: "default", files: [], spaceId: null } as SpaceFilesListResult);
  expect(gone.of("p1")).toEqual([]);
  expect(gone.at("p1|one")).toBeUndefined();
});
