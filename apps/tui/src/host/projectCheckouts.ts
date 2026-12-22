import type { TuiClient } from "../connection.ts";
import type { StatusKind } from "../store.ts";

/** What a project's checkouts need to be told apart: the shell's project rows. */
export interface CheckoutRow {
  readonly id: string;
  readonly title: string;
  readonly workspaceRoot: string;
  readonly machine?: string | undefined;
  readonly repositoryIdentity?: { readonly canonicalKey: string } | null | undefined;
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
