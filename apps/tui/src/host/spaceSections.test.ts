import { describe, expect, it } from "bun:test";

import type { SpaceBlock } from "@hal-c2/contracts";

import { pageSections } from "./spaceSections.ts";

/** Blocks from a line each: `<id` opens a section, `<id!` one written open, `>id` ends one. */
const page = (...ids: string[]) =>
  ids.map(
    (id) =>
      ({
        id: id.replace(/[<>!]/g, ""),
        kind: id.startsWith("<") ? "details" : id.startsWith(">") ? "details_end" : "paragraph",
        text: id,
        ...(id.endsWith("!") ? { marker: "<details open><summary>" } : {}),
      }) as unknown as SpaceBlock,
  );
const hidden = (blocks: SpaceBlock[], chosen: Array<[string, boolean]> = []) => [
  ...pageSections(blocks, new Map(chosen)).hidden,
];

describe("pageSections", () => {
  it("hides what is inside a closed section, its end too", () => {
    const blocks = page("before", "<a", "one", ">aEnd", "after");
    expect(hidden(blocks)).toEqual(["one", "aEnd"]);
    expect(hidden(blocks, [["a", true]])).toEqual([]);
    expect(hidden(page("<a!", "one", ">aEnd"))).toEqual([]);
    expect(hidden(page("<a!", "one", ">aEnd"), [["a", false]])).toEqual(["one", "aEnd"]);
  });

  it("keeps a closed section closed inside an open one, and hides all of a closed one", () => {
    const blocks = page("<a", "one", "<b!", "two", ">bEnd", "three", ">aEnd", "after");
    expect(hidden(blocks)).toEqual(["one", "b", "two", "bEnd", "three", "aEnd"]);
    expect(
      hidden(blocks, [
        ["a", true],
        ["b", false],
      ]),
    ).toEqual(["two", "bEnd"]);
  });

  it("hides nothing for an opening without its end, or an end alone", () => {
    expect(hidden(page("<a", "one"))).toEqual([]);
    expect(hidden(page("one", ">aEnd", "two"))).toEqual([]);
    // The end closes the nearer opening; the one left open is no section.
    expect(hidden(page("<a", "one", "<b", "two", ">bEnd", "three"))).toEqual(["two", "bEnd"]);
  });

  it("names the sections around a block, the nearest first", () => {
    const sections = pageSections(
      page("<a", "one", "<b", "two", ">bEnd", ">aEnd", "after"),
      new Map(),
    );
    const around = (id: string) => sections.around(id).map((section) => section.id);
    expect(around("two")).toEqual(["b", "a"]);
    expect(around("b")).toEqual(["a"]);
    expect(around("bEnd")).toEqual(["a"]);
    expect(around("a")).toEqual([]);
    expect(around("after")).toEqual([]);
  });
});
