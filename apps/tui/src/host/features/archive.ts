import type { PickRequest, PickUpdate } from "../composerState.ts";
import { relativeTime } from "../../theme.ts";
import type { Feature, FeatureKit } from "./kit.ts";

const SORT = "__sort";
const TITLE = "archive";
type Order = "newest" | "oldest";

/**
 * The archive: archived threads leave the thread list, so this lists them in
 * a searchable picker, newest first (or oldest). Choosing one opens it, where
 * the palette's "Unarchive thread" and "Delete thread" apply to it. While it
 * is open it follows the shell, so a thread archived or deleted on another
 * device comes and goes without reopening it.
 */
export function createArchiveFeature(kit: FeatureKit): Feature {
  /** The open picker: its order, the shell it lists, and how to change it. */
  let open: { order: Order; shell: unknown; update: PickUpdate } | null = null;

  const archivedThreads = (order: Order) => {
    const shell = kit.store.getState().shell;
    return (shell?.threads ?? [])
      .filter((thread) => thread.archivedAt != null)
      .toSorted((left, right) => {
        const delta = Date.parse(right.archivedAt!) - Date.parse(left.archivedAt!);
        return order === "newest" ? delta : -delta;
      });
  };
  const options = (
    order: Order,
    archived: ReturnType<typeof archivedThreads>,
  ): PickRequest["options"] => {
    const shell = kit.store.getState().shell;
    const projectTitle = (id: string) =>
      shell?.projects.find((project) => project.id === id)?.title ?? id;
    return [
      {
        label: `Sort: ${order === "newest" ? "newest first" : "oldest first"}`,
        description: `Enter shows the ${order === "newest" ? "oldest" : "newest"} first.`,
        value: SORT,
      },
      ...archived.map((thread) => ({
        label: thread.title,
        description: `${projectTitle(thread.projectId)} · archived ${relativeTime(thread.archivedAt!, kit.nowMs())}`,
        value: thread.id as string,
      })),
    ];
  };

  const show = (order: Order) => {
    const archived = archivedThreads(order);
    if (archived.length === 0) {
      open = null;
      kit.status("No archived threads.", "info");
      return;
    }
    const update = kit.menu({
      title: TITLE,
      searchable: true,
      options: options(order, archived),
      // Open on the first thread, not the sort row.
      index: 1,
      onChoose: (value) => {
        open = null;
        if (value === SORT) {
          show(order === "newest" ? "oldest" : "newest");
          return;
        }
        kit.store.select({ kind: "thread", id: value });
        const palette = kit.keyName("palette.open");
        kit.status(
          `Archived thread open${palette === null ? "." : ` · ${palette} to unarchive or delete it.`}`,
          "info",
        );
      },
    });
    open = { order, shell: kit.store.getState().shell, update };
  };

  return {
    commands: () => [
      {
        id: "archive.open",
        title: "Open archived threads",
        keywords: "archive unarchive restore old",
        action: "archive.open",
      },
    ],
    dispatch: (action) => {
      if (action !== "archive.open") return false;
      show("newest");
      return true;
    },
    sync: () => {
      if (!open) return;
      const select = kit.state.get("select") as { open?: boolean; title?: string } | undefined;
      if (select?.open !== true || select.title !== TITLE) {
        open = null;
        return;
      }
      // Only a new shell can change what is archived.
      const shell = kit.store.getState().shell;
      if (shell === open.shell) return;
      open.shell = shell;
      open.update({ options: options(open.order, archivedThreads(open.order)) });
    },
  };
}
