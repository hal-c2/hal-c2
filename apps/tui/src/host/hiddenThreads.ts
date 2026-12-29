// Threads the user hides by their tags (`hiddenThreadTags`, `hideTaggedThreads`) leave the list
// here, where it comes in, so no surface has to know of them. They keep running, and what is not
// display (drafts, sends, removals) goes by `wholeShell`.
import { hiddenTagsOf, isHiding, visibleThreads } from "@hal-c2/client-runtime/state/thread-tags";

import { machineOfProject } from "../clusterClient.ts";
import type { TuiClient } from "../connection.ts";
import type { TuiShellSnapshot } from "../orchestrationV2Adapter.ts";

type ShellListener = Parameters<TuiClient["subscribeShell"]>[0];

/** The list with the threads that are hidden too: for what is decided, never for what is shown. */
export const wholeShell = (shell: TuiShellSnapshot | null): TuiShellSnapshot | null =>
  shell?.whole ?? shell;

/**
 * Whether a thread may be named or opened. One the list lacks (older settled, deleted, on a
 * machine out of reach) may be one to hide, so while tags are hidden it may not.
 */
export const mayShow = (shell: TuiShellSnapshot | null, threadId: string): boolean =>
  !shell?.whole || shell.threads.some(({ id }) => id === threadId);

/** What is said in place of anything about a thread that may not be shown. */
export const NOT_SHOWN = "That thread is not shown while tagged threads are hidden.";

/**
 * `client`, with the threads its machines' settings hide left out of the list and of a pull
 * request's threads. It is decided once per change of the list or of those settings.
 */
export function hidingTaggedThreads(client: TuiClient): TuiClient {
  /** This MC's; undefined until it has said. The other machines' come with the list. */
  let ours: ReadonlyArray<string> | null | undefined;
  let last: TuiShellSnapshot | null = null;
  let shown: TuiShellSnapshot | null = null;
  const listeners = new Set<ShellListener>();
  let stop: (() => void) | null = null;

  const decide = (shell: TuiShellSnapshot): TuiShellSnapshot => {
    const hiddenTags = new Map<string, ReadonlyArray<string> | null>(
      (shell.machines ?? []).flatMap(({ id, hiddenTags }) =>
        hiddenTags === undefined ? [] : [[id, hiddenTags]],
      ),
    );
    if (ours !== undefined) hiddenTags.set("", ours);
    const threads = visibleThreads(shell.threads, hiddenTags, (thread) =>
      machineOfProject(thread.projectId),
    );
    if (threads === shell.threads && !isHiding(hiddenTags)) return shell;
    // How many older threads the MC left out says how many are hidden, and nobody can tell which.
    const { settledLeftOut: _, ...rest } = shell;
    return { ...rest, threads, whole: shell };
  };
  const tell = () => {
    if (last === null) return;
    shown = decide(last);
    for (const listener of listeners) listener(shown);
  };

  return {
    ...client,
    subscribeShell: (listener) => {
      listeners.add(listener);
      if (stop === null) {
        const stopSettings = client.subscribeServerSettings((settings) => {
          const next = hiddenTagsOf(settings);
          if (ours !== undefined && Bun.deepEquals(next, ours)) return;
          ours = next;
          tell();
        });
        const stopShell = client.subscribeShell((shell) => {
          last = shell;
          tell();
        });
        stop = () => {
          stopShell();
          stopSettings();
        };
      } else if (shown) listener(shown);
      return () => {
        listeners.delete(listener);
        if (listeners.size > 0) return;
        stop?.();
        stop = null;
      };
    },
    linkedThreads: async (ref) => {
      const answer = await client.linkedThreads(ref);
      return { ...answer, threads: answer.threads.filter(({ id }) => mayShow(shown, id)) };
    },
  };
}
