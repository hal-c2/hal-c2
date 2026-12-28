import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

/** Whether the thread list has a folder per project, and which of them are closed. */
export interface ProjectFolders {
  readonly on: boolean;
  /** The projects whose folders are closed, by id. */
  readonly closed: ReadonlyArray<string>;
}

/**
 * Where this device keeps "Boring sidebar (group by project)": off until the user turns it
 * on. What is closed stays known while it is off.
 */
export interface ProjectFoldersStore {
  readonly load: () => ProjectFolders;
  readonly save: (folders: ProjectFolders) => void;
}

export const PROJECT_FOLDERS_FILE = "project-folders.json";

/** Kept only while the client runs (the default). */
export function memoryProjectFolders(
  initial: ProjectFolders = { on: false, closed: [] },
): ProjectFoldersStore {
  let current = initial;
  return {
    load: () => current,
    save: (folders) => {
      current = folders;
    },
  };
}

/**
 * Kept in a JSON file: on or off for the device, the closed folders per environment, since a
 * project id means nothing to another MC.
 */
export function fileProjectFolders(path: string, environmentId: string): ProjectFoldersStore {
  const read = (): { on: boolean; closed: Record<string, unknown> } => {
    try {
      const { on, closed } = JSON.parse(NodeFS.readFileSync(path, "utf8")) ?? {};
      const known = typeof closed === "object" && closed !== null && !Array.isArray(closed);
      return { on: on === true, closed: known ? closed : {} };
    } catch {
      return { on: false, closed: {} };
    }
  };
  return {
    load: () => {
      const { on, closed } = read();
      const ids = closed[environmentId];
      return { on, closed: Array.isArray(ids) ? ids.filter((id) => typeof id === "string") : [] };
    },
    save: ({ on, closed }) => {
      try {
        NodeFS.mkdirSync(NodePath.dirname(path), { recursive: true });
        const all = { on, closed: { ...read().closed, [environmentId]: closed } };
        NodeFS.writeFileSync(path, `${JSON.stringify(all)}\n`);
      } catch {
        // The setting still holds for this run.
      }
    },
  };
}
