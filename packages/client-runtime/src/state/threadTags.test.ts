import { describe, expect, it } from "@hal-c2/shared/testing";

import { hiddenTagsOf, type TaggableThread, visibleThreads } from "./threadTags.ts";

const HERE = "";
const LAPTOP = "env-laptop";
interface Row extends TaggableThread {
  readonly machine: string;
}
const row = (id: string, fields: Partial<Row> = {}): Row => ({ id, machine: HERE, ...fields });
const under = (
  parentThreadId: string,
  relationshipToParent: "fork" | "subagent",
  side = false,
) => ({
  lineage: { parentThreadId, relationshipToParent, ...(side ? { sideChat: true } : {}) } as never,
});
type Hidden = ReadonlyArray<string> | null;
const shown = (rows: Row[], hidden: Array<[string, Hidden]>) =>
  visibleThreads(rows, new Map(hidden), ({ machine }) => machine).map(({ id }) => id);

describe("visibleThreads", () => {
  it("shows the very list it was given while nothing is hidden", () => {
    const rows = [row("a", { tags: ["demo"] }), row("lost", under("gone", "subagent"))];
    for (const hidden of [null, ["other"]] as Hidden[]) {
      const list = hidden === null ? rows : rows.slice(0, 1);
      expect(visibleThreads(list, new Map([[HERE, hidden]]), () => HERE)).toBe(list);
    }
  });

  it("hides a tagged thread with what is under it at any depth, and not its forks", () => {
    const rows = [
      row("deep", under("worker", "subagent")),
      row("worker", under("a", "subagent")),
      row("aside", under("a", "fork", true)),
      row("fork", under("a", "fork")),
      row("a", { tags: ["x", "demo"] }),
      row("Demo", { tags: ["Demo"] }),
    ];
    expect(shown(rows, [[HERE, ["demo"]]])).toEqual(["fork", "Demo"]);
  });

  it("hides a tagged child of a thread that is shown", () => {
    const rows = [row("a"), row("aside", { ...under("a", "fork", true), tags: ["demo"] })];
    expect(shown(rows, [[HERE, ["demo"]]])).toEqual(["a"]);
  });

  it("judges a thread by its own machine, and what is under it by its parent's", () => {
    const rows = [
      row("ours", { tags: ["demo"] }),
      row("theirs", { tags: ["demo"], machine: LAPTOP }),
      row("worker", under("theirs", "subagent")),
    ];
    const hidden = (here: Hidden, laptop: Hidden) =>
      shown(rows, [
        [HERE, here],
        [LAPTOP, laptop],
      ]);
    expect(hidden(["demo"], null)).toEqual(["theirs", "worker"]);
    expect(hidden(null, ["demo"])).toEqual(["ours"]);
  });

  it("hides what it cannot judge while any machine hides tags", () => {
    const rows = [
      row("a"),
      row("orphan", under("gone", "subagent")),
      row("fork", under("gone", "fork")),
      row("loop", under("loop", "subagent")),
    ];
    expect(shown(rows, [[HERE, null]])).toEqual(["a", "orphan", "fork", "loop"]);
    expect(
      shown(rows, [
        [HERE, null],
        [LAPTOP, ["demo"]],
      ]),
    ).toEqual(["a", "fork"]);
  });

  it("hides the tagged threads of a machine that has not said what it hides", () => {
    const rows = [row("a"), row("b", { tags: ["x"] }), row("worker", under("b", "subagent"))];
    expect(shown(rows, [])).toEqual(["a"]);
  });
});

it("a machine hides its tags only while hiding is on and it has some", () => {
  const tags = (hideTaggedThreads: boolean, hiddenThreadTags: string[]) =>
    hiddenTagsOf({ hideTaggedThreads, hiddenThreadTags });
  expect(tags(true, ["demo"])).toEqual(["demo"]);
  expect(tags(false, ["demo"])).toBeNull();
  expect(tags(true, [])).toBeNull();
});
