import { afterEach, describe, expect, it } from "bun:test";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import { fileWelcome, WELCOME_FILE } from "./welcomeSetting.ts";

const made: string[] = [];
const folder = () => {
  const dir = NodeFS.mkdtempSync(NodePath.join(NodeOS.tmpdir(), "tui-welcome-"));
  made.push(dir);
  return dir;
};
afterEach(() => {
  for (const dir of made.splice(0)) NodeFS.rmSync(dir, { recursive: true, force: true });
});

describe("the mark of the Welcome page", () => {
  it("is kept for the next start, in a folder it makes", () => {
    const path = NodePath.join(folder(), "config", WELCOME_FILE);
    const store = fileWelcome(path);
    expect(store.isFresh()).toBe(true);
    store.markDone();
    expect(store.isFresh()).toBe(false);
    expect(fileWelcome(path).isFresh()).toBe(false);
  });

  it("takes a file it cannot make sense of, or cannot reach, for a device in use", () => {
    const dir = folder();
    const path = NodePath.join(dir, WELCOME_FILE);
    NodeFS.writeFileSync(path, "{ not json");
    expect(fileWelcome(path).isFresh()).toBe(false);
    // A file where the folder should be: neither there nor missing.
    expect(fileWelcome(NodePath.join(path, WELCOME_FILE)).isFresh()).toBe(false);
  });

  it("holds for the run when it cannot be written", () => {
    const dir = folder();
    // The folder's own name is taken by a link to nowhere.
    NodeFS.symlinkSync(NodePath.join(dir, "gone", "deeper"), NodePath.join(dir, "config"));
    const store = fileWelcome(NodePath.join(dir, "config", WELCOME_FILE));
    expect(store.isFresh()).toBe(true);
    expect(() => store.markDone()).not.toThrow();
    expect(store.isFresh()).toBe(false);
  });
});
