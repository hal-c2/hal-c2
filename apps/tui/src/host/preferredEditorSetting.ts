import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

/** The editor files open in when none is named, by its `EDITORS` id; null before one is picked. */
export interface PreferredEditorStore {
  readonly load: () => string | null;
  readonly save: (editor: string) => void;
}

export const PREFERRED_EDITOR_FILE = "preferred-editor.json";

/** Kept only while the client runs (the default, and what tests use). */
export function memoryPreferredEditor(initial: string | null = null): PreferredEditorStore {
  let current = initial;
  return {
    load: () => current,
    save: (editor) => {
      current = editor;
    },
  };
}

/** Kept in a JSON file; a missing or unreadable one is no choice. */
export function filePreferredEditor(path: string): PreferredEditorStore {
  // What was picked holds for this run also when the file cannot be written.
  let picked: string | null = null;
  return {
    load: () => {
      if (picked !== null) return picked;
      try {
        const kept: unknown = JSON.parse(NodeFS.readFileSync(path, "utf8"));
        return typeof kept === "string" ? kept : null;
      } catch {
        return null;
      }
    },
    save: (editor) => {
      picked = editor;
      try {
        NodeFS.mkdirSync(NodePath.dirname(path), { recursive: true });
        NodeFS.writeFileSync(path, `${JSON.stringify(editor)}\n`);
      } catch {}
    },
  };
}
