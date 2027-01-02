// Threads the user hides by their tags (`hiddenThreadTags`, `hideTaggedThreads`) leave the list
// here, where it comes in, so no surface has to know of them. They keep running, and what is not
// display (drafts, sends, removals) goes by `wholeShell`.
import { hiddenTagsOf, isHiding, visibleThreads } from "@hal-c2/client-runtime/state/thread-tags";

import { machineOfProject } from "../clusterClient.ts";
import type { TuiClient } from "../connection.ts";
import { oneLine, plainLines } from "../format.ts";
import {
  type TuiShellSnapshot,
  type TuiSubagent,
  type TuiThreadExtras,
  withWhatIsAsked,
} from "../orchestrationV2Adapter.ts";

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

/** How much of a long title tells it: one that is cut short somewhere still has this much. */
const TELLING = 24;
const titlesHidden = new WeakMap<TuiShellSnapshot, ReadonlyArray<string>>();
/** The titles that may not be read anywhere now, as far as they tell. */
const hiddenTitles = (shell: TuiShellSnapshot): ReadonlyArray<string> => {
  const known = titlesHidden.get(shell);
  if (known) return known;
  const shown = new Set<string>(shell.threads.map(({ id }) => id));
  const titles = (shell.whole?.threads ?? []).flatMap(({ id, title }) => {
    const told = shown.has(id) ? "" : oneLine(plainLines(title)).trim().slice(0, TELLING).trim();
    return told === "" ? [] : [told];
  });
  titlesHidden.set(shell, titles);
  return titles;
};
const WORD = /[\p{L}\p{N}]/u;

/** What stands for a text that names a hidden thread. */
export const UNSAID = "About a thread that is not shown.";

/**
 * A text someone else wrote (an MC's refusal, how an action ended) as it may be read now: one
 * that has a hidden thread's title in it is replaced whole. For the few texts that name threads
 * without saying which; whatever knows its thread asks `mayShow`.
 */
export function sayable(shell: TuiShellSnapshot | null, text: string): string {
  if (!shell?.whole || text === "") return text;
  const line = oneLine(plainLines(text));
  const names = (title: string) => {
    for (let at = line.indexOf(title); at >= 0; at = line.indexOf(title, at + 1)) {
      // A short title is part of many a word.
      const apart = (char: string | undefined) => char === undefined || !WORD.test(char);
      if (apart(line[at - 1]) && (title.length >= TELLING - 1 || apart(line[at + title.length])))
        return true;
    }
    return false;
  };
  return hiddenTitles(shell).some(names) ? UNSAID : text;
}

type Thread = NonNullable<ReturnType<TuiClient["peekThread"]>>;
type Row = Thread["activities"][number];
const unnamed = new WeakMap<Row, Row>();

/** The row of a subagent that is not shown: that it worked and how it ended, in no words of its own. */
const withoutWords = (row: Row): Row => {
  let bare = unnamed.get(row);
  if (!bare) {
    const { icon, status, statusLabel, childThreadId, model } = row.payload as Record<
      string,
      unknown
    >;
    const kept = { title: "Subagent", icon, status, statusLabel, childThreadId, model };
    bare = { ...row, summary: "Subagent", payload: kept } as unknown as Row;
    unnamed.set(row, bare);
  }
  return bare;
};

/**
 * A thread that is shown, without what it says of a subagent that is not: its title, what it was
 * asked and what it said, the branch and folder named after that, and the work it is waited on
 * for. That it worked, and how it ended, stays. The messages and the agent's own calls are the
 * conversation's, and stay as they are. `left` gets the id of each thread left out this way.
 */
function withoutHidden(
  shell: TuiShellSnapshot | null,
  thread: Thread,
  left: Set<string> = new Set(),
): Thread {
  left.clear();
  if (!shell?.whole) return thread;
  const shown = new Set<string>(shell.threads.map(({ id }) => id));
  const hidden = (id: unknown): boolean => {
    if (typeof id !== "string" || shown.has(id)) return false;
    left.add(id);
    return true;
  };
  const { subagents = [], pendingBackgroundTasks: tasks } = thread as Thread & TuiThreadExtras;
  const gone = new Set(
    subagents.flatMap(({ id, childThreadId, otherTaskIds = [] }) =>
      hidden(childThreadId) ? [id, ...otherTaskIds] : [],
    ),
  );
  // The news of several tasks goes by the first one's thread, and has the answers of them all.
  const tells = (payload: Record<string, unknown> | null) => {
    const item = payload?.["turnItem"] as
      | { readonly source?: { readonly taskIds?: ReadonlyArray<string> } }
      | undefined;
    return item?.source?.taskIds?.some((id) => gone.has(id)) === true;
  };
  return {
    ...thread,
    activities: thread.activities.map((row) => {
      const payload = row.payload as Record<string, unknown> | null;
      return hidden(payload?.["childThreadId"]) || tells(payload) ? withoutWords(row) : row;
    }),
    ...(subagents.length > 0
      ? {
          subagents: subagents.map((agent): TuiSubagent => {
            if (gone.has(agent.id)) {
              const { workflow: _, checkout: __, ...rest } = agent;
              return { ...rest, title: null, prompt: "", progress: null, result: null };
            }
            const { workflow } = agent;
            if (!workflow?.agents.some((member) => hidden(member.childThreadId))) return agent;
            const agents = workflow.agents.map((member) =>
              hidden(member.childThreadId) ? { ...member, label: "Subagent" } : member,
            );
            return { ...agent, workflow: { ...workflow, agents } };
          }),
        }
      : {}),
    ...(tasks
      ? {
          pendingBackgroundTasks: tasks.map((task) => {
            if (!gone.has(task.subagentId ?? "") && !gone.has(task.startedBy ?? "")) return task;
            const { command: _, description: __, ...rest } = task;
            return rest;
          }),
        }
      : {}),
  };
}

/** What is said in place of anything about a thread that may not be shown. */
export const NOT_SHOWN = "That thread is not shown while tagged threads are hidden.";

/**
 * What a change of the list changed of what may be named: "less" when something a page, a menu
 * or an overlay may have on screen may not be named any more, "more" when something may be again,
 * else null. What a surface does not draw from the list itself goes by this, never by every list.
 */
export function namingChange(
  before: TuiShellSnapshot | null,
  after: TuiShellSnapshot | null,
): "less" | "more" | null {
  if (before === null || after === null || (!before.whole && !after.whole)) return null;
  if (!before.whole) return "less";
  if (!after.whole) return "more";
  const idsOf = (shell: TuiShellSnapshot) => new Set<string>(shell.threads.map(({ id }) => id));
  const [was, is] = [idsOf(before), idsOf(after)];
  // A thread that is new, or gone altogether, is no news of hiding.
  if (after.whole.threads.some(({ id }) => was.has(id) && !is.has(id))) return "less";
  return before.whole.threads.some(({ id }) => is.has(id) && !was.has(id)) ? "more" : null;
}

/** What is known while tags are hidden and no list has come: that nothing can be judged. */
const NO_LIST_YET: TuiShellSnapshot = (() => {
  const whole = { threads: [], projects: [] } as unknown as TuiShellSnapshot;
  return { ...whole, whole };
})();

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
    const said = withWhatIsAsked(threads);
    if (threads === shell.threads && !isHiding(hiddenTags))
      return said === threads ? shell : { ...shell, threads: said };
    // How many older threads the MC left out says how many are hidden, and nobody can tell which.
    const { settledLeftOut: _, ...rest } = shell;
    return { ...rest, threads: said, whole: shell };
  };
  /** The threads read through here, which name their subagents by what each was asked and said. */
  const reading = new Set<{
    readonly again: () => void;
    /** The threads whose words were left out of it as last given. */
    readonly left: ReadonlySet<string>;
  }>();
  /** What those threads are judged by: the list, or before the first that there is none. */
  let judged: TuiShellSnapshot | null = null;
  const tell = () => {
    const before = judged;
    if (last !== null) {
      shown = decide(last);
      for (const listener of listeners) listener(shown);
    }
    judged = shown ?? (ours ? NO_LIST_YET : null);
    const named =
      before === null || judged === null
        ? (before ?? judged)?.whole !== undefined
        : namingChange(before, judged) !== null;
    // A thread can tell of a new subagent before the list has it: nobody could judge it then.
    for (const { again, left } of reading)
      if (named || [...left].some((id) => mayShow(judged, id))) again();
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
    subscribeThread: (threadId, onThread, options) => {
      let held: Parameters<typeof onThread> | null = null;
      const left = new Set<string>();
      const again = () => {
        if (held) onThread(withoutHidden(judged, held[0], left), held[1]);
      };
      const entry = { again, left };
      reading.add(entry);
      const stopThread = client.subscribeThread(
        threadId,
        (...next) => {
          held = next;
          again();
        },
        options,
      );
      return () => {
        reading.delete(entry);
        stopThread();
      };
    },
    peekThread: (threadId) => {
      const thread = client.peekThread(threadId);
      return thread && withoutHidden(judged, thread);
    },
    linkedThreads: async (ref) => {
      const answer = await client.linkedThreads(ref);
      return { ...answer, threads: answer.threads.filter(({ id }) => mayShow(shown, id)) };
    },
  };
}
