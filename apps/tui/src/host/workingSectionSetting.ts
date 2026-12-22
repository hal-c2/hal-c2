import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

/**
 * Whether this device folds busy threads into the Working section: the other clients'
 * `sidebarWorkingShelfEnabled`, a per-device setting that is on until the user turns it off.
 */
export interface WorkingSectionStore {
  readonly load: () => boolean;
  readonly save: (on: boolean) => void;
}

export const WORKING_SECTION_FILE = "working-section.json";

/** Kept only while the client runs (the default, and what tests use). */
export function memoryWorkingSection(initial = true): WorkingSectionStore {
  let current = initial;
  return {
    load: () => current,
    save: (on) => {
      current = on;
    },
  };
}

/** Kept in a JSON file; a missing or unreadable one leaves the section on. */
export function fileWorkingSection(path: string): WorkingSectionStore {
  return {
    load: () => {
      try {
        return JSON.parse(NodeFS.readFileSync(path, "utf8")) !== false;
      } catch {
        return true;
      }
    },
    save: (on) => {
      try {
        NodeFS.mkdirSync(NodePath.dirname(path), { recursive: true });
        NodeFS.writeFileSync(path, `${JSON.stringify(on)}\n`);
      } catch {
        // The setting still holds for this run.
      }
    },
  };
}
