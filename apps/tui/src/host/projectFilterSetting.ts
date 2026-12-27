import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

/** The projects the thread list was last filtered to, by id; empty lists every project. */
export interface ProjectFilterStore {
  readonly load: () => ReadonlyArray<string>;
  readonly save: (projectIds: ReadonlyArray<string>) => void;
}

export const PROJECT_FILTER_FILE = "project-filter.json";

/** Kept only while the client runs (the default). */
export function memoryProjectFilter(initial: ReadonlyArray<string> = []): ProjectFilterStore {
  let current = initial;
  return {
    load: () => current,
    save: (projectIds) => {
      current = projectIds;
    },
  };
}

/** Kept in a JSON file, per environment: a project id means nothing to another MC. */
export function fileProjectFilter(path: string, environmentId: string): ProjectFilterStore {
  const read = (): Record<string, unknown> => {
    try {
      const value: unknown = JSON.parse(NodeFS.readFileSync(path, "utf8"));
      return typeof value === "object" && value !== null ? (value as Record<string, unknown>) : {};
    } catch {
      return {};
    }
  };
  return {
    load: () => {
      const saved = read()[environmentId];
      return Array.isArray(saved) ? saved.filter((id) => typeof id === "string") : [];
    },
    save: (projectIds) => {
      try {
        NodeFS.mkdirSync(NodePath.dirname(path), { recursive: true });
        const all = { ...read(), [environmentId]: projectIds };
        NodeFS.writeFileSync(path, `${JSON.stringify(all)}\n`);
      } catch {
        // The filter still holds for this run.
      }
    },
  };
}
