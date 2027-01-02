import type { ThreadPullRequestLink } from "@hal-c2/contracts";

import { sigil } from "../linkNames.ts";
import { ansi, type Palette } from "../theme.ts";

type Links = ReadonlyArray<ThreadPullRequestLink> | undefined;

/** The one pull request that stands for a thread: the last still open, else the one linked last. */
export function pullRequestOf(links: Links): ThreadPullRequestLink | undefined {
  // A layer the user took off a stack is kept only so that it stays off.
  const shown = (links ?? []).filter(({ source }) => source !== "stack-dismissed");
  return shown.findLast(({ snapshot }) => snapshot?.state === "open") ?? shown.at(-1);
}

const wordOf = (snapshot: ThreadPullRequestLink["snapshot"]) => {
  if (!snapshot) return "";
  if (snapshot.state !== "open") return ` ${snapshot.state}`;
  return snapshot.isDraft ? " draft" : snapshot.mergeQueue ? " queued" : " open";
};

/** "#42 draft" for the thread's row in the list, in its state's colour; null without one. */
export function pullRequestMark(links: Links, palette: Palette) {
  const link = pullRequestOf(links);
  if (!link) return null;
  const word = wordOf(link.snapshot);
  return {
    text: `${sigil(link.url)}${link.number}${word}`,
    fg: word === " open" ? palette.success : word === " merged" ? ansi("magenta") : palette.dim,
  };
}
