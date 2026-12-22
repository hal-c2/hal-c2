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
 * `threads/` spelling (old push alerts) and links without an environment
 * still name their thread, as on the desktop. Ids may be percent-encoded.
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
