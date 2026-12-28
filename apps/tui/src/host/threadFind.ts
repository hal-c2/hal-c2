import type {
  OrchestrationV2SearchThreadInput,
  OrchestrationV2SearchThreadResult,
  OrchestrationV2ThreadFindMatch,
} from "@hal-c2/contracts";

// Find in the open thread. The MC finds the text (how many matches the whole thread has, and
// where one of them is) and the timeline shows the place; this is what the bar knows between
// the two. It waits for one search at a time: presses of next made meanwhile go with the next
// one, and an answer to a search it no longer waits for is dropped.

/** How long typing waits before it is searched for. */
export const FIND_TYPING_MS = 120;
/** The least time between counts of a thread that is being written. */
export const FIND_RECOUNT_MS = 1000;
/** The longest text the MC looks for. */
const QUERY_MAX = 200;

/** `Shell.state.threadFind` while the bar is open. */
export interface ThreadFindState {
  /** Changes each time the bar opens, which empties its field. */
  readonly seq: number;
  /** "3/12", "No matches", or "" until the text is searched for. */
  readonly count: string;
  readonly error: string;
}

export interface ThreadFindOptions {
  readonly search: (
    input: OrchestrationV2SearchThreadInput,
  ) => Promise<OrchestrationV2SearchThreadResult>;
  /** Run once after `ms`; returns the cancel. */
  readonly after: (ms: number, run: () => void) => () => void;
  /** Mark this match of `query` in the timeline, and go to it unless `stay`; null marks none. */
  readonly show: (
    match: (OrchestrationV2ThreadFindMatch & { readonly query: string }) | null,
    stay: boolean,
  ) => void;
  readonly publish: (state: ThreadFindState | null) => void;
}

export interface ThreadFind {
  /** The thread the bar is open on. */
  readonly threadId: () => string | null;
  /** Opens the bar on a thread, empty; one open on it already keeps its text. */
  readonly open: (threadId: string) => void;
  readonly close: () => void;
  /** The field holds `text` now. */
  readonly typed: (text: string) => void;
  /** To the next match (1) or the one before (-1). */
  readonly step: (by: 1 | -1) => void;
  /** The thread changed: it is counted again, staying on the selected match. */
  readonly threadChanged: () => void;
}

export function createThreadFind(options: ThreadFindOptions): ThreadFind {
  let threadId: string | null = null;
  let seq = 0;
  let query = "";
  let found: OrchestrationV2SearchThreadResult | null = null;
  let error = "";
  /** The search whose answer is waited for, by its number. */
  let out: number | null = null;
  let asked = 0;
  /** Presses of next, less those of previous, that no search carries yet. */
  let presses = 0;
  let changed = false;
  let stopTyping: (() => void) | null = null;
  let stopRecount: (() => void) | null = null;

  const publish = () =>
    options.publish(
      threadId === null
        ? null
        : {
            seq,
            count: !found
              ? ""
              : found.totalMatches === 0
                ? "No matches"
                : `${found.activeIndex + 1}/${found.totalMatches}`,
            error,
          },
    );

  /** Nothing is known of the text any more, nor waited for. */
  const forget = () => {
    stopTyping?.();
    stopRecount?.();
    stopTyping = stopRecount = null;
    if (found?.match) options.show(null, true);
    found = null;
    error = "";
    out = null;
    presses = 0;
    changed = false;
  };

  /** Asks for the match `offset` after the selected one, or after the first with none selected. */
  const ask = (offset: number, stay: boolean) => {
    const number = ++asked;
    const text = query;
    const match = found?.match;
    out = number;
    changed = false;
    options
      .search({
        threadId,
        query,
        offset,
        ...(match ? { start: { entryId: match.entryId, occurrence: match.occurrence } } : {}),
      } as OrchestrationV2SearchThreadInput)
      .then(
        (answer) => {
          if (out !== number) return;
          out = null;
          error = "";
          found = answer;
          if (answer.totalMatches === 0) presses = 0;
          options.show(answer.match ? { ...answer.match, query: text } : null, stay);
          if (presses !== 0) sendPresses();
          else if (changed) recountSoon();
          publish();
        },
        (cause: unknown) => {
          if (out !== number) return;
          out = null;
          // Next tries again, rather than going on from presses nobody remembers making.
          presses = 0;
          const message = cause instanceof Error ? cause.message : String(cause);
          // An MC refuses a method it does not have by its name.
          error = message.includes("is not served")
            ? "Update the MC to find text in a thread."
            : message;
          publish();
        },
      );
  };

  const sendPresses = () => {
    const by = presses;
    presses = 0;
    ask(by, false);
  };

  const recountSoon = () => {
    stopRecount ??= options.after(FIND_RECOUNT_MS, () => {
      stopRecount = null;
      if (changed && out === null && stopTyping === null) ask(0, true);
    });
  };

  return {
    threadId: () => threadId,
    open: (id) => {
      if (id === threadId) return;
      forget();
      threadId = id;
      query = "";
      seq += 1;
      publish();
    },
    close: () => {
      if (threadId === null) return;
      forget();
      threadId = null;
      publish();
    },
    typed: (text) => {
      const next = text.trim().slice(0, QUERY_MAX).trim();
      if (threadId === null || next === query) return;
      forget();
      query = next;
      if (query !== "") {
        stopTyping = options.after(FIND_TYPING_MS, () => {
          stopTyping = null;
          sendPresses();
        });
      }
      publish();
    },
    step: (by) => {
      if (threadId === null || query === "") return;
      presses += by;
      if (out !== null) return;
      if (stopTyping) {
        stopTyping();
        stopTyping = null;
      } else if (!found) {
        // The last search failed: the same one again.
        presses = 0;
      }
      sendPresses();
    },
    threadChanged: () => {
      if (threadId === null || query === "") return;
      changed = true;
      if (out === null && stopTyping === null) recountSoon();
    },
  };
}
