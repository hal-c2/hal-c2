import type { PullRequestListEntry } from "@hal-c2/contracts";

import type { PullRequestListing } from "../featureClient.ts";
import { sigil } from "../linkNames.ts";
import type { PickRequest, PickUpdate } from "./composerState.ts";

// The "#" menu: the open pull requests of the project's repositories, last updated first.

type Option = PickRequest["options"][number];

const numbered = (entry: PullRequestListEntry): string => `${sigil(entry.url)}${entry.number}`;

/** `entries` as the menu lists them. Two hosts can each have an `acme/app` with a #12. */
export function pullRequestOptions(
  entries: ReadonlyArray<PullRequestListEntry>,
): ReadonlyArray<Option> {
  const place = (entry: PullRequestListEntry) => `${entry.host}/${entry.repository}`;
  const several = new Set(entries.map(place)).size > 1;
  return entries
    .toSorted((a, b) => Date.parse(b.updatedAt) - Date.parse(a.updatedAt))
    .map((entry) => ({
      label: `${numbered(entry)} ${entry.title}`,
      description: several ? place(entry) : entry.headBranch,
      value: `[${numbered(entry)}](${entry.url})`,
    }));
}

/** Opens the menu at once and lists the pull requests when they arrive. */
export function openPullRequestMenu(menu: {
  readonly pick: (request: PickRequest) => PickUpdate;
  readonly list: () => Promise<PullRequestListing>;
  /** Takes a link to the chosen pull request, as the message carries it. */
  readonly onChoose: (link: string) => void;
}): void {
  const update = menu.pick({
    title: "pull requests",
    searchable: true,
    status: "loading",
    options: [],
    noMatchText: "No matching pull requests.",
    // "# Heading" and "#tag " are prose: a search is one word.
    leaves: (query) => /[\s#]/.test(query),
    onChoose: menu.onChoose,
  });
  const listed = (options: ReadonlyArray<Option>, emptyText: string) =>
    update({ options, emptyText });
  menu.list().then(
    ({ entries, errors }) =>
      listed(
        pullRequestOptions(entries),
        errors.length > 0 ? "Can't list pull requests right now." : "No open pull requests.",
      ),
    () => listed([], "Can't list pull requests right now."),
  );
}
