import { afterEach, beforeEach, expect, it } from "bun:test";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import { readUserConfig, resetKeymapFile, saveKeymapRebind } from "./userConfig.ts";

let dir: string;
const keymap = () => readUserConfig({ configDir: dir, warn: () => {} }).keymap;
beforeEach(() => {
  dir = NodeFS.mkdtempSync(NodePath.join(NodeOS.tmpdir(), "tui-config-"));
});
afterEach(() => NodeFS.rmSync(dir, { recursive: true, force: true }));

it("sets keymap.json aside, so the next start has the built-in keys", () => {
  saveKeymapRebind(dir, "palette.open", "ctrl+t");
  const mine = NodeFS.readFileSync(NodePath.join(dir, "keymap.json"), "utf8");
  expect(keymap()).toBeDefined();

  expect(resetKeymapFile(dir)).toBe("keymap.json.bak");
  expect(keymap()).toBeUndefined();
  expect(NodeFS.readFileSync(NodePath.join(dir, "keymap.json.bak"), "utf8")).toBe(mine);
});

it("keeps the keys set aside before when it sets newer ones aside", () => {
  const kept = [];
  for (const chord of ["ctrl+t", "ctrl+u", "ctrl+y"]) {
    saveKeymapRebind(dir, "palette.open", chord);
    const mine = NodeFS.readFileSync(NodePath.join(dir, "keymap.json"), "utf8");
    kept.push([resetKeymapFile(dir), mine]);
  }
  expect(kept.map(([name]) => name)).toEqual([
    "keymap.json.bak",
    "keymap.json.bak.2",
    "keymap.json.bak.3",
  ]);
  for (const [name, mine] of kept) {
    expect(NodeFS.readFileSync(NodePath.join(dir, name!), "utf8")).toBe(mine!);
  }
});

it("has nothing to set aside where there is no keymap.json", () => {
  expect(resetKeymapFile(dir)).toBeNull();
  expect(NodeFS.readdirSync(dir)).toEqual([]);
});
