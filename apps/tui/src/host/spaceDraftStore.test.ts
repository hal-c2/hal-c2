import { afterEach, describe, expect, test } from "bun:test";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import { fileSpaceDrafts, spaceDraftId } from "./spaceDraftStore.ts";
import type { SpaceDraft } from "./spaceEdits.ts";

const folders: string[] = [];
const folder = () => {
  const dir = NodeFS.mkdtempSync(NodePath.join(NodeOS.tmpdir(), "tui-space-drafts-"));
  folders.push(dir);
  return NodePath.join(dir, "drafts");
};
afterEach(() => {
  for (const dir of folders.splice(0)) NodeFS.rmSync(dir, { recursive: true, force: true });
});

const draft = (text: string, at = 1_000): SpaceDraft => ({
  id: spaceDraftId(at),
  machineId: "m1",
  spaceId: "s1",
  pageId: "p1",
  blockId: "b1",
  field: { type: "cell", shown: [["Name"], ["Ada"]], row: 1, column: 0 },
  text,
});

describe("fileSpaceDrafts", () => {
  test("another client reads each draft whole, the oldest first, those of one moment in order", () => {
    const dir = folder();
    const kept = [draft("a"), draft("b"), draft("earlier", 10)];
    for (const one of kept) fileSpaceDrafts(dir).save(one);
    expect(fileSpaceDrafts(dir).list()).toEqual([kept[2]!, kept[0]!, kept[1]!]);
    expect(NodeFS.statSync(dir).mode & 0o777).toBe(0o700);
    expect(NodeFS.statSync(NodePath.join(dir, `${kept[0]!.id}.json`)).mode & 0o777).toBe(0o600);
  });

  test("a save that fails keeps the text the draft had, and leaves nothing behind", () => {
    const dir = folder();
    const first = draft("first");
    fileSpaceDrafts(dir).save(first);
    const full = fileSpaceDrafts(dir, (path) => {
      NodeFS.writeFileSync(path, '{"text":"ha');
      throw new Error("no space left");
    });
    expect(() => full.save({ ...first, text: "second" })).toThrow("no space left");
    expect(fileSpaceDrafts(dir).list()).toEqual([first]);
    expect(NodeFS.readdirSync(dir)).toHaveLength(1);
  });

  test("a file that is no draft is passed over, and an id is never a path", () => {
    const dir = folder();
    const store = fileSpaceDrafts(dir);
    const good = draft("good");
    store.save(good);
    NodeFS.writeFileSync(NodePath.join(dir, `${spaceDraftId(5)}.json`), "not json");
    const odd = { ...good, field: { type: "x" } };
    NodeFS.writeFileSync(NodePath.join(dir, `${spaceDraftId(6)}.json`), JSON.stringify(odd));
    expect(store.list()).toEqual([good]);
    const outside = NodePath.join(dir, "..", "mine.json");
    NodeFS.writeFileSync(outside, "{}");
    store.remove("../mine");
    expect(NodeFS.existsSync(outside)).toBe(true);
    expect(() => store.save({ ...good, id: "../mine" })).toThrow();
    store.remove(good.id);
    expect(store.list()).toEqual([]);
  });
});
