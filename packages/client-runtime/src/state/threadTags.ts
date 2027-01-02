import type { OrchestrationV2ThreadShell, ServerSettings } from "@hal-c2/contracts";

/** What decides whether a thread is shown. */
export interface TaggableThread {
  readonly id: string;
  readonly tags?: ReadonlyArray<string> | undefined;
  readonly lineage?:
    | Pick<
        OrchestrationV2ThreadShell["lineage"],
        "parentThreadId" | "relationshipToParent" | "sideChat"
      >
    | undefined;
}

/** The tags a machine hides now; null while it hides none. */
export function hiddenTagsOf(
  settings: Pick<ServerSettings, "hiddenThreadTags" | "hideTaggedThreads">,
): ReadonlyArray<string> | null {
  return settings.hideTaggedThreads && settings.hiddenThreadTags.length > 0
    ? settings.hiddenThreadTags
    : null;
}

/** The thread a subagent or a side chat is shown under; null for a thread of its own. */
const shownUnder = ({ lineage }: TaggableThread): string | null =>
  lineage?.sideChat === true || lineage?.relationshipToParent === "subagent"
    ? lineage.parentThreadId
    : null;

/**
 * The one rule for which threads a client shows. A thread is judged by the tags its own
 * machine hides (`hiddenTags`, by `machineOf`), and what is under a hidden thread is hidden
 * with it. What cannot be judged stays hidden: a tagged thread of a machine whose settings are
 * not known yet (no entry), and, while any machine hides tags, a thread whose parent is not in
 * `threads`. Hiding too much while recording is fine; showing too much is not.
 *
 * It only decides what is displayed: drafts, sends and removals go by every thread. Gives back
 * `threads` itself when all of them are shown.
 */
export function visibleThreads<Thread extends TaggableThread>(
  threads: ReadonlyArray<Thread>,
  hiddenTags: ReadonlyMap<string, ReadonlyArray<string> | null>,
  machineOf: (thread: Thread) => string,
): ReadonlyArray<Thread> {
  const hiding = isHiding(hiddenTags);
  const tagHides = (thread: Thread): boolean => {
    if (!thread.tags?.length) return false;
    const hidden = hiddenTags.get(machineOf(thread));
    return hidden === undefined || (hidden?.some((tag) => thread.tags!.includes(tag)) ?? false);
  };
  // Nearly always: nobody tagged anything, or nothing tagged is hidden.
  if (!hiding && !threads.some(tagHides)) return threads;

  const byId = new Map<string, Thread>(threads.map((thread) => [thread.id, thread]));
  const judged = new Map<string, boolean>();
  const isHidden = (thread: Thread): boolean => {
    const known = judged.get(thread.id);
    if (known !== undefined) return known;
    // Two threads under each other cannot be judged.
    judged.set(thread.id, hiding);
    const under = shownUnder(thread);
    const parent = under === null ? undefined : byId.get(under);
    const hidden =
      tagHides(thread) || (under !== null && (parent === undefined ? hiding : isHidden(parent)));
    judged.set(thread.id, hidden);
    return hidden;
  };
  const visible = threads.filter((thread) => !isHidden(thread));
  return visible.length === threads.length ? threads : visible;
}

/** Whether any machine hides tags now, so that a thread nobody can judge stays hidden. */
export const isHiding = (hiddenTags: ReadonlyMap<string, ReadonlyArray<string> | null>): boolean =>
  [...hiddenTags.values()].some((tags) => tags !== null);
