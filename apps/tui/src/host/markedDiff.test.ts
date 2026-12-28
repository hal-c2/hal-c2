import { afterEach, describe, expect, it } from "bun:test";

import { RGBA } from "@opentui/core";
import { testQml, type QmlTestApp } from "opentui-qml/testing";

import { findObject, type World } from "../../features/support/world.ts";
import { drawnTypes } from "./drawnTypes.ts";

const PATCH = [
  "--- a/x",
  "+++ b/x",
  "@@ -7,4 +7,4 @@",
  ` a long line ${"that wraps ".repeat(8)}`,
  "-old eight",
  "+new eight",
  " nine",
  " ten",
  "",
].join("\n");

let app: QmlTestApp | null = null;
afterEach(() => {
  app?.destroy();
  app = null;
});

async function draw(view: "unified" | "split") {
  app = await testQml(
    `import OpenTUI
     Item { width: 60; height: 20; Diff {
       objectName: "diff"; width: 60; text: patch; view: "${view}"; wrapMode: "word"
       showLineNumbers: true; markSide: "new"; markLine: 8; markColor: accent
     } }`,
    {
      width: 60,
      height: 20,
      context: { patch: PATCH, accent: RGBA.fromHex("#00ffff") },
      types: drawnTypes,
    },
  );
  return findObject({ app } as unknown as World, "diff") as unknown as {
    markSide: string;
    markLine: number;
    view: string;
    set(name: string, value: unknown): void;
    call(name: string): number;
  };
}

/** The screen's rows with the pointer, and where the first of them is. */
async function marked() {
  for (let i = 0; i < 3; i += 1) {
    await new Promise((resolve) => setImmediate(resolve));
    await app!.renderOnce();
  }
  const rows = app!.captureCharFrame().split("\n");
  return {
    rows: rows.filter((row) => row.includes("▸")),
    at: rows.findIndex((row) => row.includes("▸")),
  };
}

describe("a marked line of a diff", () => {
  it("is found below rows that wrap, and its row is the one it is drawn at", async () => {
    const diff = await draw("unified");
    const { rows, at } = await marked();
    expect(rows).toEqual([expect.stringMatching(/8▸\+ new eight/)]);
    expect(at).toBeGreaterThan(2);
    expect(diff.call("markedRow")).toBe(at);
  });

  it("moves with the mark, leaving the sign it stood on", async () => {
    const diff = await draw("unified");
    await marked();
    diff.set("markSide", "old");
    expect((await marked()).rows).toEqual([expect.stringMatching(/8▸- old eight/)]);
    expect(app!.captureCharFrame()).toMatch(/8 \+ new eight/);
    diff.set("markSide", "new");
    diff.set("markLine", 9);
    expect((await marked()).rows).toEqual([expect.stringMatching(/9▸ {2}nine/)]);
    diff.set("markLine", 0);
    expect((await marked()).rows).toEqual([]);
    expect(diff.call("markedRow")).toBe(-1);
  });

  it("stays on its line when the view changes, on the side it names", async () => {
    const diff = await draw("unified");
    await marked();
    diff.set("view", "split");
    expect((await marked()).rows).toEqual([expect.stringMatching(/old eight .*8▸\+ new eight/)]);
    diff.set("markSide", "old");
    const { rows, at } = await marked();
    expect(rows).toEqual([expect.stringMatching(/8▸- old eight .*8 \+ new eight/)]);
    expect(diff.call("markedRow")).toBe(at);
  });
});
