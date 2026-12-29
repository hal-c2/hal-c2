import type { ProjectEntry } from "@hal-c2/contracts";

import { pathLine } from "../controlCharacters.ts";
import type { PickRequest, PickUpdate } from "./composerState.ts";

// The "@" menu: the workspace's files and folders as the MC finds them, among what else a
// mention can name (a model, "@agent" on a page, another thread). The MC searches, so a large workspace is
// never listed whole.

type Option = PickRequest["options"][number];

/** How many files one search asks for. */
const LIMIT = 80;
/** The longest query the MC takes; a longer path is found by its end. */
const LONGEST_QUERY = 256;

const NOTHING_FOUND = "No matching files or folders.";
const CANNOT_SEARCH = "Can't search files right now.";

export interface MentionMenu {
  readonly pick: (request: PickRequest) => PickUpdate;
  readonly search: (query: string, limit: number) => Promise<ReadonlyArray<ProjectEntry>>;
  /** What is listed above the files for a search. */
  readonly above: (query: string) => ReadonlyArray<Option>;
  /** What is listed under the files, once they are found: a file typed fast is never lost to it. */
  readonly below: (query: string) => ReadonlyArray<Option>;
  /** Takes a file's mention (`@path`), or the value of an option from `above` or `below`. */
  readonly onChoose: (value: string) => void;
}

const fileOption = ({ path, kind }: ProjectEntry): Option => ({
  label: pathLine(kind === "directory" ? `${path}/` : path),
  value: `@${path}`,
});

/**
 * Opens the menu at once and asks for files with each search. An answer counts only while
 * the field still holds what was asked; until then the files found last are narrowed here,
 * so nothing is offered that does not match what is typed.
 */
export function openMentionMenu({ pick, search, above, below, onChoose }: MentionMenu): void {
  let query = "";
  let files: ReadonlyArray<Option> = [];
  // The search `files` answers, and one that found nothing: a name with nothing behind it.
  let answered: string | null = null;
  let deadEnd: string | null = null;
  let emptyText = NOTHING_FOUND;

  const listed = () => {
    const needle = query.toLowerCase();
    const found =
      answered === query
        ? files
        : files.filter(({ label }) => label.toLowerCase().includes(needle));
    const options = [...above(query), ...found, ...(answered === query ? below(query) : [])];
    const waiting = options.length === 0 && answered !== query;
    return { options, emptyText, ...(waiting ? { status: "loading" as const } : {}) };
  };
  const ask = (asked: string) => {
    const answer = (found: ReadonlyArray<ProjectEntry>, text: string) => {
      if (asked !== query) return;
      files = found.filter((entry) => entry.ignored !== true).map(fileOption);
      answered = asked;
      emptyText = text;
      deadEnd = listed().options.length === 0 ? asked : null;
      update(listed());
    };
    search(asked.slice(-LONGEST_QUERY), LIMIT).then(
      (found) => answer(found, NOTHING_FOUND),
      () => answer([], CANNOT_SEARCH),
    );
  };

  const update = pick({
    title: "files",
    searchable: true,
    listsOwn: true,
    ...listed(),
    // "@ " and "@someone said" are prose, not a file's name.
    leaves: (typed) =>
      /^\s/.test(typed) || (deadEnd !== null && /\s/.test(typed) && typed.startsWith(deadEnd)),
    onSearch: (typed) => {
      query = typed.trim();
      update(listed());
      if (answered !== query) ask(query);
    },
    onChoose,
  });
  ask(query);
}
