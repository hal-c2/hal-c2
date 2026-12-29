import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

import type { SidebarProjectSortOrder } from "@hal-c2/contracts";

/** How the folders can be ordered, in the picker's order. The first is the default. */
export const PROJECT_ORDERS: ReadonlyArray<{
  readonly value: SidebarProjectSortOrder;
  readonly label: string;
  readonly description: string;
}> = [
  { value: "manual", label: "My own order", description: "The order the projects have." },
  {
    value: "updated_at",
    label: "Last message",
    description: "The project you last wrote to first.",
  },
  { value: "created_at", label: "Newest thread", description: "The latest started thread first." },
];
export const DEFAULT_PROJECT_ORDER = PROJECT_ORDERS[0]!.value;

/** Whether the thread list has a folder per project, in which order, and which are closed. */
export interface ProjectFolders {
  readonly on: boolean;
  readonly order: SidebarProjectSortOrder;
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
  initial: ProjectFolders = { on: false, order: DEFAULT_PROJECT_ORDER, closed: [] },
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
 * Kept in a JSON file: on or off and the order for the device, the closed folders per environment, since a
 * project id means nothing to another MC.
 */
export function fileProjectFolders(path: string, environmentId: string): ProjectFoldersStore {
  const read = (): Omit<ProjectFolders, "closed"> & { closed: Record<string, unknown> } => {
    try {
      const { on, order, closed } = JSON.parse(NodeFS.readFileSync(path, "utf8")) ?? {};
      const known = typeof closed === "object" && closed !== null && !Array.isArray(closed);
      return {
        on: on === true,
        order: PROJECT_ORDERS.find(({ value }) => value === order)?.value ?? DEFAULT_PROJECT_ORDER,
        closed: known ? closed : {},
      };
    } catch {
      return { on: false, order: DEFAULT_PROJECT_ORDER, closed: {} };
    }
  };
  return {
    load: () => {
      const { closed, ...kept } = read();
      const ids = closed[environmentId];
      return {
        ...kept,
        closed: Array.isArray(ids) ? ids.filter((id) => typeof id === "string") : [],
      };
    },
    save: ({ closed, ...kept }) => {
      try {
        NodeFS.mkdirSync(NodePath.dirname(path), { recursive: true });
        const all = { ...kept, closed: { ...read().closed, [environmentId]: closed } };
        NodeFS.writeFileSync(path, `${JSON.stringify(all)}\n`);
      } catch {
        // The setting still holds for this run.
      }
    },
  };
}
