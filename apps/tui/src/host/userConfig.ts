import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

import { rebindFile, resolveKeymapFile } from "../keymap.ts";

/** What the user's shell config directory adds to the QML shell at start. */
export interface TuiUserConfig {
  /** Extra plugin files (`HAL_C2_TUI_PLUGINS` entries ending in `.qml`). */
  readonly plugins: ReadonlyArray<string>;
  readonly pluginDirs: ReadonlyArray<string>;
  /** `keymap.json`: overrides merged into the shell's `Keymap`s. */
  readonly keymap: Record<string, unknown> | undefined;
}

/** Write a key given in the client into `<configDir>/keymap.json` (created when missing). */
export function saveKeymapRebind(configDir: string, action: string, chord: string): void {
  const path = NodePath.join(configDir, KEYMAP_FILE);
  const next = rebindFile(readKeymapFile(path) ?? {}, action, chord);
  NodeFS.mkdirSync(configDir, { recursive: true });
  NodeFS.writeFileSync(path, `${JSON.stringify(next, null, 2)}\n`);
}

/**
 * Set `<configDir>/keymap.json` aside as `keymap.json.bak`, so the next start has only
 * the built-in keys. Copies set aside before are kept: the next is `keymap.json.bak.2`.
 * Answers the copy's name; null when there was no file.
 */
export function resetKeymapFile(configDir: string): string | null {
  const path = NodePath.join(configDir, KEYMAP_FILE);
  if (!NodeFS.existsSync(path)) return null;
  let copy = `${KEYMAP_FILE}.bak`;
  for (let n = 2; NodeFS.existsSync(NodePath.join(configDir, copy)); n++) {
    copy = `${KEYMAP_FILE}.bak.${n}`;
  }
  NodeFS.renameSync(path, NodePath.join(configDir, copy));
  return copy;
}

export const KEYMAP_FILE = "keymap.json";
export const PLUGINS_DIR = "plugins";

/**
 * Read `<configDir>/keymap.json` and the plugin locations: `<configDir>/plugins`
 * when it exists, plus `pluginPaths` (a path-list of `.qml` files and
 * directories, from `HAL_C2_TUI_PLUGINS`). A named directory that does not exist
 * is skipped with a warning; a keymap file that is not valid JSON throws, so
 * the client stops before it takes over the terminal.
 */
export function readUserConfig(input: {
  readonly configDir: string;
  readonly pluginPaths?: string | undefined;
  readonly warn: (message: string) => void;
}): TuiUserConfig {
  const plugins: string[] = [];
  const pluginDirs: string[] = [];
  const defaultDir = NodePath.join(input.configDir, PLUGINS_DIR);
  if (isDirectory(defaultDir)) pluginDirs.push(defaultDir);
  for (const entry of (input.pluginPaths ?? "").split(NodePath.delimiter)) {
    if (entry.trim() === "") continue;
    const path = NodePath.resolve(entry);
    if (path.endsWith(".qml")) plugins.push(path);
    else if (isDirectory(path)) pluginDirs.push(path);
    else input.warn(`plugin directory "${path}" does not exist; skipped`);
  }
  const file = readKeymapFile(NodePath.join(input.configDir, KEYMAP_FILE));
  const resolved = file ? resolveKeymapFile(file) : undefined;
  for (const conflict of resolved?.conflicts ?? []) input.warn(conflict);
  return { plugins, pluginDirs, keymap: resolved?.keymap };
}

function isDirectory(path: string): boolean {
  try {
    return NodeFS.statSync(path).isDirectory();
  } catch {
    return false;
  }
}

function readKeymapFile(path: string): Record<string, unknown> | undefined {
  let text: string;
  try {
    text = NodeFS.readFileSync(path, "utf8");
  } catch {
    return undefined;
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(text);
  } catch (error) {
    throw new Error(
      `keymap file ${path} is not valid JSON: ${error instanceof Error ? error.message : String(error)}`,
      { cause: error },
    );
  }
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
    throw new Error(`keymap file ${path} must hold a JSON object of key → action`);
  }
  return parsed as Record<string, unknown>;
}
