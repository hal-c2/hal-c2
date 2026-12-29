import type { FilesystemBrowseEntry } from "@hal-c2/contracts";
import {
  canNavigateUp,
  getBrowseDirectoryPath,
  getBrowseLeafPathSegment,
  getBrowseParentPath,
  hasTrailingPathSeparator,
  isFilesystemBrowseQuery,
} from "./projects.ts";

export function getFilesystemBrowsePath(query: string, platform = "", enabled = true) {
  const isBrowsing = enabled && isFilesystemBrowseQuery(query, platform);
  const directoryPath = isBrowsing ? getBrowseDirectoryPath(query) : "";
  const filterQuery =
    isBrowsing && !hasTrailingPathSeparator(query) ? getBrowseLeafPathSegment(query) : "";
  const parentPath = isBrowsing ? getBrowseParentPath(directoryPath) : null;

  return {
    isBrowsing,
    directoryPath,
    filterQuery,
    parentPath,
    canBrowseUp: isBrowsing && canNavigateUp(directoryPath),
  };
}

/** 0 starts with the query, 1 has it, 2 has its letters in that order; null is no match. */
function matchRank(name: string, query: string): number | null {
  const at = name.indexOf(query);
  if (at >= 0) return at === 0 ? 0 : 1;
  let next = 0;
  for (const letter of name) if (letter === query[next]) next += 1;
  return next === query.length ? 2 : null;
}

/**
 * The folders the query finds, the best matches first and each kind in the order given.
 * `leading` are those that start with it, which is what a completion can go by. A query of
 * a hidden folder (".con") goes by the start alone.
 */
export function filterFilesystemBrowseEntries(
  entries: ReadonlyArray<FilesystemBrowseEntry>,
  query: string,
) {
  // macOS stores names decomposed (NFD), while typed text is composed (NFC).
  const composedQuery = query.normalize("NFC");
  const lowerQuery = query.toLowerCase();
  const lowerComposedQuery = composedQuery.toLowerCase();
  const showHidden = query.startsWith(".");
  const ranked: FilesystemBrowseEntry[][] = [[], [], []];
  for (const entry of entries) {
    if (!showHidden && entry.name.startsWith(".")) continue;
    const rank = entry.name.toLowerCase().startsWith(lowerQuery)
      ? 0
      : matchRank(entry.name.normalize("NFC").toLowerCase(), lowerComposedQuery);
    if (rank !== null && (rank === 0 || !showHidden)) ranked[rank]!.push(entry);
  }
  const visibleEntries = ranked.flat();
  const literal = visibleEntries.find((entry) => entry.name === query);
  // Linux keeps both spellings as folders of their own: two that match are told apart by neither.
  const composed = visibleEntries.filter((entry) => entry.name.normalize("NFC") === composedQuery);
  const exactEntry =
    query.length > 0 ? (literal ?? (composed.length === 1 ? composed[0]! : null)) : null;

  return { visibleEntries, leading: ranked[0]!, exactEntry };
}
