import type { TuiClient } from "../connection.ts";
import { projectLabel } from "../orchestrationV2Adapter.ts";
import type { StatusKind } from "../store.ts";

/** What a project's checkouts need to be told apart: the shell's project rows. */
export interface CheckoutRow {
  readonly id: string;
  readonly title: string;
  readonly workspaceRoot: string;
  /** The machine's name, which two machines can share: `machineId` tells them apart. */
  readonly machine?: string | undefined;
  readonly machineId?: string | undefined;
  readonly repositoryIdentity?:
    | {
        readonly canonicalKey: string;
        readonly displayName?: string | undefined;
        readonly name?: string | undefined;
      }
    | null
    | undefined;
  readonly pinnedAt?: string | null | undefined;
  readonly archivedAt?: string | null | undefined;
}

/** The machine a thread is on, by its project; undefined on this one. */
export const threadMachineId = (
  shell: { readonly projects: ReadonlyArray<CheckoutRow> } | null | undefined,
  thread: { readonly projectId: string },
): string | undefined => shell?.projects.find(({ id }) => id === thread.projectId)?.machineId;

/**
 * The checkouts of one project: `target` and the rows, on any machine, with the
 * same repository identity. This is the desktop's default grouping ("repository"
 * in `logical_key`, apps/desktop/shell/src/sidebar_model.rs); the terminal has
 * no grouping setting. A row with no repository identity (or an empty key) is a
 * project of its own, never matched by title. The terminal lists one row per
 * machine (its project filter also one for them all, `projectScopes`); renaming and
 * removing act on all of them.
 */
export function checkoutsOf<T extends CheckoutRow>(projects: ReadonlyArray<T>, target: T): T[] {
  const key = target.repositoryIdentity?.canonicalKey;
  return projects.filter(
    (candidate) =>
      candidate.id === target.id || (!!key && candidate.repositoryIdentity?.canonicalKey === key),
  );
}

/** A project's checkouts together: pinned if any machine says so, archived only if every one does. */
const isPinned = (checkouts: ReadonlyArray<CheckoutRow>) => checkouts.some((row) => row.pinnedAt);
const isArchived = (checkouts: ReadonlyArray<CheckoutRow>) =>
  checkouts.every((row) => row.archivedAt);

/**
 * The projects as a picker offers them: `pickable` has the pinned ones first, each part in
 * the user's own order; `archived` ones are left out of it. Checkouts of one project (as
 * `checkoutsOf` tells them) go together, so every row of a pinned project is `pinned`.
 */
export function organizeProjects<T extends CheckoutRow>(
  projects: ReadonlyArray<T>,
): { readonly pickable: T[]; readonly pinned: ReadonlySet<string>; readonly archived: T[] } {
  const groups = Map.groupBy(projects, (row) => row.repositoryIdentity?.canonicalKey || row.id);
  const all = [...groups.values()];
  const pinned = new Set(all.filter(isPinned).flatMap((rows) => rows.map((row) => row.id)));
  const archived = new Set(all.filter(isArchived).flat());
  const open = projects.filter((row) => !archived.has(row));
  return {
    pickable: [
      ...open.filter((row) => pinned.has(row.id)),
      ...open.filter((row) => !pinned.has(row.id)),
    ],
    pinned,
    archived: projects.filter((row) => archived.has(row)),
  };
}

/** One line of the thread list's project filter, and the projects it lists threads of. */
export interface ProjectScope {
  readonly label: string;
  readonly ids: ReadonlyArray<string>;
  readonly checkouts: ReadonlyArray<CheckoutRow>;
}

/** The machines `checkouts` are on, by name: one per machine, though two may be called the same. */
export const machinesOf = (checkouts: ReadonlyArray<CheckoutRow>) => [
  ...new Map(checkouts.map((row) => [row.machineId ?? row.machine, row.machine])).values(),
];

/** The checkouts of each project that has several, by its first one's place in `projects`. */
const severalCheckouts = <T extends CheckoutRow>(projects: ReadonlyArray<T>): T[][] =>
  [...Map.groupBy(projects, (row) => row.repositoryIdentity?.canonicalKey || row.id).values()]
    // Folders of one machine are told apart by their titles.
    .filter((rows) => machinesOf(rows).length > 1);

/**
 * What the checkouts of one project are called together: their title where they agree, else
 * the repository's name, so that one checkout of a folder in it does not name them all.
 */
function groupName(rows: ReadonlyArray<CheckoutRow>): string {
  const only = (names: ReadonlyArray<string | undefined>) => {
    const [first, ...rest] = names.filter((name) => !!name);
    return rest.every((name) => name!.toLowerCase() === first?.toLowerCase()) ? first : undefined;
  };
  return (
    only(rows.map((row) => row.title)) ??
    only(rows.map((row) => row.repositoryIdentity?.displayName)) ??
    only(rows.map((row) => row.repositoryIdentity?.name)) ??
    rows[0]!.title
  );
}

/**
 * What the thread list can be filtered to, in the order of `projects`: a project on several
 * machines is offered as one (`groupName`), with each checkout after it.
 */
export function projectScopes(projects: ReadonlyArray<CheckoutRow>): ProjectScope[] {
  const several = new Map(
    severalCheckouts(projects).flatMap((rows) => rows.map((row) => [row, rows] as const)),
  );
  const one = (row: CheckoutRow): ProjectScope => ({
    label: projectLabel(row),
    ids: [row.id],
    checkouts: [row],
  });
  return projects.flatMap((row) => {
    const rows = several.get(row);
    if (!rows) return [one(row)];
    if (rows[0] !== row) return [];
    return [
      { label: groupName(rows), ids: rows.map(({ id }) => id), checkouts: rows },
      ...rows.map(one),
    ];
  });
}

/** A project's folder in the thread list: its checkouts on every machine go together. */
export interface ProjectFolder {
  /** Its first checkout's project id. */
  readonly id: string;
  readonly title: string;
  readonly projectIds: ReadonlyArray<string>;
  /** Pinned and not archived: such a project keeps its folder with nothing in it. */
  readonly kept: boolean;
}

/**
 * A folder for each project `listed` lets through, in the order the pickers have them (the
 * pinned ones first), and the archived ones below. One checkout of several is named after
 * its machine too, as the project filter names it.
 */
export function projectFolders(
  projects: ReadonlyArray<CheckoutRow>,
  listed: (projectId: string) => boolean,
): ProjectFolder[] {
  const { pickable, pinned, archived } = organizeProjects(projects);
  const rows = [...pickable, ...archived].filter((row) => listed(row.id));
  const several = new Map(
    severalCheckouts(rows).flatMap((group) => group.map((row) => [row, group] as const)),
  );
  return rows.flatMap((row) => {
    const group = several.get(row);
    if (group && group[0] !== row) return [];
    return {
      id: row.id,
      title: group ? groupName(group) : projectLabel(row),
      projectIds: (group ?? [row]).map(({ id }) => id),
      kept: pinned.has(row.id) && !archived.includes(row),
    };
  });
}

/** What a filter of `ids` is called: a project once when every checkout of it is chosen. */
export function scopeNames(
  projects: ReadonlyArray<CheckoutRow>,
  ids: ReadonlyArray<string>,
): string[] {
  const several = severalCheckouts(projects);
  const names = new Map<string, string>();
  for (const id of ids) {
    const row = projects.find((project) => project.id === id);
    const rows = several.find((group) => group.some((one) => one.id === id));
    if (rows?.every((one) => ids.includes(one.id))) names.set(rows[0]!.id, groupName(rows));
    else names.set(id, projectLabel(row ?? { title: id }));
  }
  return [...names.values()];
}

/** Pin, archive or the way back, as a project's page and the palette offer it. */
export interface OrganizeAction {
  readonly id: "pin" | "archive";
  readonly label: "Pin" | "Unpin" | "Archive" | "Unarchive";
  readonly change: { readonly pinned: boolean } | { readonly archived: boolean };
  /** The checkouts it changes. */
  readonly checkouts: ReadonlyArray<CheckoutRow>;
}

/**
 * What the user can do with the project of `checkouts`, where `keeps` tells whether a
 * checkout's MC keeps pins and archives. One that does is enough to pin; an MC that does
 * not would never let the project be archived, so then it is not offered.
 */
export function organizeActions<T extends CheckoutRow>(
  checkouts: ReadonlyArray<T>,
  keeps: (checkout: T) => boolean,
): OrganizeAction[] {
  const able = checkouts.filter(keeps);
  const pinned = isPinned(checkouts);
  const archived = isArchived(checkouts);
  const pin: OrganizeAction = {
    id: "pin",
    label: pinned ? "Unpin" : "Pin",
    change: { pinned: !pinned },
    checkouts: able.filter((row) => !!row.pinnedAt === pinned),
  };
  const archive: OrganizeAction = {
    id: "archive",
    label: archived ? "Unarchive" : "Archive",
    change: { archived: !archived },
    checkouts: able.filter((row) => !!row.archivedAt === archived),
  };
  const offered = able.length < checkouts.length ? [pin] : [pin, archive];
  return offered.filter((action) => action.checkouts.length > 0);
}

/**
 * How to pin or unpin a project, by the id of any checkout of it; null where no MC of it
 * keeps pins, or there is no such project.
 */
export type ProjectPinning = (
  projectId: string,
) => { readonly label: OrganizeAction["label"]; readonly run: () => void } | null;

interface Say {
  readonly client: TuiClient;
  readonly status: (text: string, kind?: StatusKind) => void;
}

/** The checkout's machine, named only when the project spans several. */
const where = (checkout: CheckoutRow, several: boolean) =>
  several && checkout.machine ? ` on ${checkout.machine}` : "";

/**
 * Give every checkout of the project the title `title` (one `project.update`
 * each, stopping at the first the MC refuses and naming its machine). An empty
 * title changes nothing and says so.
 */
export async function renameCheckouts(
  { client, status }: Say,
  checkouts: ReadonlyArray<CheckoutRow>,
  title: string,
  errorText: (error: unknown) => string,
): Promise<void> {
  if (title === "") {
    status("Project title cannot be empty.", "warning");
    return;
  }
  const several = checkouts.length > 1;
  for (const checkout of checkouts) {
    if (checkout.title === title) continue;
    try {
      await client.updateProject(checkout.id as never, { title });
    } catch (error) {
      status(`Rename failed${where(checkout, several)}: ${errorText(error)}`, "error");
      return;
    }
  }
  status(`Project renamed to ${title}.`, "success");
}

/** Do `action` on each of its checkouts, stopping at the first the MC refuses and naming its machine. */
export async function organizeCheckouts(
  { client, status }: Say,
  { label, change, checkouts }: OrganizeAction,
  title: string,
  errorText: (error: unknown) => string,
): Promise<void> {
  for (const checkout of checkouts) {
    try {
      await client.updateProject(checkout.id as never, change);
    } catch (error) {
      const machine = where(checkout, checkouts.length > 1);
      status(`${label} failed${machine}: ${errorText(error)}`, "error");
      return;
    }
  }
  const done = { Pin: "pinned", Unpin: "unpinned", Archive: "archived", Unarchive: "unarchived" };
  status(`Project ${title} ${done[label]}.`, "success");
}

/** Remove every checkout from HAL-C2 (one `project.delete` each); no folder is touched. */
export async function removeCheckouts(
  { client, status }: Say,
  checkouts: ReadonlyArray<CheckoutRow>,
  title: string,
  errorText: (error: unknown) => string,
): Promise<void> {
  const several = checkouts.length > 1;
  for (const checkout of checkouts) {
    try {
      await client.deleteProject(checkout.id as never);
    } catch (error) {
      status(`Failed to remove project${where(checkout, several)}: ${errorText(error)}`, "error");
      return;
    }
  }
  status(
    several
      ? `Removed ${title} everywhere; its folders are untouched.`
      : `Removed ${title}; ${checkouts[0]!.workspaceRoot} is untouched.`,
    "success",
  );
}
