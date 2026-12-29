import { linkLabel } from "./fileMentions.ts";
import { oneLine, plainLines } from "./format.ts";

/** A `hal-c2://thread/<environment>/<thread>` link, as the desktop's `thread_link` writes it. */
export interface ThreadLink {
  /** The environment the thread lived on when the link was made; "" for the old form without one. */
  readonly environmentId: string;
  readonly threadId: string;
}

const decode = (part: string): string | null => {
  try {
    return decodeURIComponent(part);
  } catch {
    return null;
  }
};

/**
 * The thread a link names, or null when it is no thread link. The older
 * `threads/` spelling (old push alerts) still names its thread. This is more
 * lenient than the desktop's `open_link`, which wants both the environment and
 * the thread and takes ids raw: a link without an environment and
 * percent-encoded ids are accepted here too.
 */
export function parseThreadLink(url: string): ThreadLink | null {
  const match = /^hal-c2:\/\/threads?\/([^?#]*)$/.exec(url.trim());
  if (!match) return null;
  const parts = match[1]!
    .split("/")
    .filter((part) => part !== "")
    .map(decode);
  if (parts.some((part) => part === null || part === "")) return null;
  if (parts.length === 1) return { environmentId: "", threadId: parts[0]! };
  if (parts.length === 2) return { environmentId: parts[0]!, threadId: parts[1]! };
  return null;
}

/** The link the desktop's reader opens a thread by. */
export const threadLink = (environmentId: string, threadId: string): string =>
  `hal-c2://thread/${environmentId}/${threadId}`;

/** A thread as text that pastes back as one: its link, reading its title. */
export const threadReference = (title: string, environmentId: string, threadId: string): string =>
  `[${linkLabel(oneLine(plainLines(title)).trim()) || "Thread"}](${threadLink(environmentId, threadId)})`;

/** The thread that `text` is a reference to and nothing else, or null. */
export function parseThreadReference(text: string): ThreadLink | null {
  const match = /^\[(?:\\.|[^\\\]])+\]\((hal-c2:\/\/[^\s()]+)\)$/u.exec(text.trim());
  const link = match && parseThreadLink(match[1]!);
  return link && link.environmentId !== "" ? link : null;
}
