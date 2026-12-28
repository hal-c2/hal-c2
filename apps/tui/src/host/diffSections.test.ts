import { expect, it } from "bun:test";

import { createDiffSections, diffSections } from "./diffSections.ts";

const section = (path: string, line: string) =>
  [
    `diff --git a/${path} b/${path}`,
    `--- a/${path}`,
    `+++ b/${path}`,
    "@@ -1 +1 @@",
    "-old",
    `+${line}`,
    "",
  ].join("\n");

it("gives each section of one file its own key, and never a real file's", () => {
  const sections = diffSections(
    section("a.ts", "one") + section("a.ts", "two") + section("a.ts#2", "x") + section("b.ts", "y"),
  );
  expect(sections.map(({ key, path, repeated }) => ({ key, path, repeated }))).toEqual([
    { key: "a.ts", path: "a.ts", repeated: true },
    { key: "a.ts#3", path: "a.ts", repeated: true },
    { key: "a.ts#2", path: "a.ts#2", repeated: false },
    { key: "b.ts", path: "b.ts", repeated: false },
  ]);
});

it("splits a diff once for as long as it is the one shown", () => {
  const split: string[] = [];
  const sections = createDiffSections((diff) => {
    split.push(diff);
    return diffSections(diff);
  });
  const diff = section("a.ts", "one");
  expect(sections.of(diff)).toBe(sections.of(diff));
  sections.of(section("b.ts", "two"));
  sections.of(diff);
  sections.forget();
  sections.of(diff);
  expect(split).toEqual([diff, section("b.ts", "two"), diff, diff]);
});
