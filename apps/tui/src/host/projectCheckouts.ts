import type { TuiClient } from "../connection.ts";
import type { StatusKind } from "../store.ts";

/** What a project's checkouts need to be told apart: the shell's project rows. */
export interface CheckoutRow {
  readonly id: string;
  readonly title: string;
  readonly workspaceRoot: string;
  readonly machine?: string | undefined;
  readonly repositoryIdentity?: { readonly canonicalKey: string } | null | undefined;
  readonly pinnedAt?: string | null | undefined;
  readonly archivedAt?: string | null | undefined;
}

/**
 * The checkouts of one project: `target` and the rows, on any machine, with the
 * same repository identity. This is the desktop's default grouping ("repository"
 * in `logical_key`, apps/desktop/shell/src/sidebar_model.rs); the terminal has
 * no grouping setting. A row with no repository identity (or an empty key) is a
 * project of its own, never matched by title. The terminal lists one row per
 * machine; renaming and removing act on all of them.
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
