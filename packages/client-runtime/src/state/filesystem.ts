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

export function filterFilesystemBrowseEntries(
  entries: ReadonlyArray<FilesystemBrowseEntry>,
  query: string,
) {
  // macOS stores names decomposed (NFD), while typed text is composed (NFC).
  const composedQuery = query.normalize("NFC");
  const lowerQuery = query.toLowerCase();
  const lowerComposedQuery = composedQuery.toLowerCase();
  const showHidden = query.startsWith(".");
  const visibleEntries = entries.filter(
    (entry) =>
      (entry.name.toLowerCase().startsWith(lowerQuery) ||
        entry.name.normalize("NFC").toLowerCase().startsWith(lowerComposedQuery)) &&
      (showHidden || !entry.name.startsWith(".")),
  );
  const literal = visibleEntries.find((entry) => entry.name === query);
  // Linux keeps both spellings as folders of their own: two that match are told apart by neither.
  const composed = visibleEntries.filter((entry) => entry.name.normalize("NFC") === composedQuery);
  const exactEntry =
    query.length > 0 ? (literal ?? (composed.length === 1 ? composed[0]! : null)) : null;

  return { visibleEntries, exactEntry };
}
