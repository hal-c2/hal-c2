import type { TuiClient } from "../connection.ts";

/** What the workspace has for a link whose path is no file there. */
export type LinkedFile =
  | { readonly kind: "one"; readonly path: string }
  | { readonly kind: "many" }
  | { readonly kind: "none" };

/** The longest query the MC searches for. */
const MAX_QUERY = 256;

/**
 * The one file of the workspace `cwd` whose path ends in `path`, for a link that misses:
 * agents cite files from a package's folder (`src/a.ts` for `packages/core/src/a.ts`). One
 * search, so only for a link the user opened. Several such files are `many`, never a guess;
 * a full path, or one that leaves the workspace, names no other file.
 */
export async function findLinkedFile(
  client: Partial<Pick<TuiClient, "searchFiles">>,
  cwd: string,
  path: string,
): Promise<LinkedFile> {
  const none = { kind: "none" } as const;
  if (!client.searchFiles || path.length > MAX_QUERY) return none;
  if (/^(?:[\\/~]|[A-Za-z]:)/.test(path) || path.split("/").includes("..")) return none;
  const { paths, truncated } = await client.searchFiles(cwd, path);
  const ending = paths.filter((entry) => entry.endsWith(`/${path}`));
  if (ending.length > 1) return { kind: "many" };
  // The best matches come first, those holding the whole path before looser ones: when the
  // last one still holds it, more of them were cut off and none is known to be the only one.
  const query = path.replace(/^\.+/, "").toLowerCase();
  if (truncated && paths.at(-1)?.toLowerCase().includes(query)) return none;
  return ending.length === 1 ? { kind: "one", path: ending[0]! } : none;
}
