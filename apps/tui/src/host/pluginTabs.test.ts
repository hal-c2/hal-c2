import { describe, expect, it } from "bun:test";
import type { PluginEntry } from "@hal-c2/contracts";

import { groupPages, type PageRow, type PageTab } from "./pluginTabs.ts";
import type { Machine } from "./sections/shared.ts";

/** What a machine's page is: its version and text, no text while it is on its way. */
const row = (id: string, version: string, text: string | null): PageRow => ({
  machine: { id, label: id } as Machine,
  plugin: { id: "audit", version } as PluginEntry,
  page: { id: "reviews", title: "Reviews", qml: "ui/Reviews.qml" },
  served: text === null ? null : { text, digest: text },
});

const listed = (tabs: ReadonlyArray<PageTab>) =>
  tabs.map((tab) => `${tab.key} ${tab.machines.map((machine) => machine.id).join()}`);

describe("the tabs of a plugin page", () => {
  it("are told apart by number when machines served different pages for one version", () => {
    const one = groupPages([row("a", "1", "A"), row("b", "1", "B")], [], "");
    expect(listed(one)).toEqual(["audit/reviews@1 a", "audit/reviews@1#2 b"]);
    expect(one.map((tab) => tab.title)).toEqual(["Reviews · a", "Reviews · b"]);
  });

  it("stay the same ones when a machine goes", () => {
    const before = groupPages([row("a", "1", "A"), row("b", "1", "B")], [], "");
    expect(listed(groupPages([row("b", "1", "B")], before, ""))).toEqual(["audit/reviews@1#2 b"]);
  });

  it("never hand their key to a page that is not theirs", () => {
    // Someone reading a's page must not find c's in its place.
    const before = groupPages([row("a", "1", "A")], [], "");
    expect(listed(groupPages([row("c", "1", "C")], before, "audit/reviews@1"))).toEqual([
      "audit/reviews@1#2 c",
    ]);
  });

  it("stay while a machine that had its own sends its page for a new revision", () => {
    const before = groupPages([row("a", "1", "A"), row("b", "1", "B")], [], "");
    expect(listed(groupPages([row("a", "1", "A"), row("b", "1", null)], before, ""))).toEqual([
      "audit/reviews@1 a",
      "audit/reviews@1#2 b",
    ]);
  });

  it("stay for a selected machine that updates to the version another one shows", () => {
    const before = groupPages([row("a", "2", "A"), row("b", "1", "B")], [], "");
    const updating = [row("a", "2", "A"), row("b", "2", null)];
    expect(listed(groupPages(updating, before, "audit/reviews@1"))).toEqual([
      "audit/reviews@2 a",
      "audit/reviews@2#2 b",
    ]);
    // Nobody looks at it: it waits, and joins the other when the same comes.
    expect(listed(groupPages(updating, before, ""))).toEqual(["audit/reviews@2 a"]);
  });
});
