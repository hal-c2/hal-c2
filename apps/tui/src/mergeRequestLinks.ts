/** A line as a link names it, matched against the rows of the diff (`src/host/diffFocus.ts`). */
export type LinkedLine =
  /** GitLab's line code: the old and the new line number a row of the diff stands at. */
  | { readonly at: "code"; readonly old: number; readonly new: number }
  | { readonly at: "side"; readonly side: "old" | "new"; readonly line: number };

/** A link to the changes of a GitLab merge request, or to a file, line or commit of them. */
export interface MergeRequestChangesLink {
  readonly host: string;
  readonly repository: string;
  readonly number: number;
  readonly commit: string | null;
  /** The file's path, or the start of its SHA-1, which is how GitLab's anchors name one. */
  readonly file: string | null;
  readonly line: LinkedLine | null;
}

const LINE_CODE = /^([0-9a-f]{40})_(\d{1,9})_(\d{1,9})$/i;
const RAPID_LINE = /^line_([0-9a-f]{8,40})_([ARDL]?)(\d{1,9})$/i;
const FILE_ANCHOR = /^(?:diff-content-)?([0-9a-f]{40})$/i;

const anchor = (hash: string): Pick<MergeRequestChangesLink, "file" | "line"> | null => {
  const code = LINE_CODE.exec(hash);
  if (code) {
    return { file: code[1]!, line: { at: "code", old: Number(code[2]), new: Number(code[3]) } };
  }
  const rapid = RAPID_LINE.exec(hash);
  if (rapid) {
    // GitLab writes A and the new number for an added line. Any other line, one left as it was
    // too, is named by its old number (`id` in GitLab's `lib/gitlab/diff/line.rb`).
    const side = rapid[2]!.toUpperCase() === "A" ? "new" : "old";
    return { file: rapid[1]!, line: { at: "side", side, line: Number(rapid[3]) } };
  }
  const file = FILE_ANCHOR.exec(hash);
  return file ? { file: file[1]!, line: null } : null;
};

/**
 * What a GitLab link into a merge request's changes names; null for any other link, and for one
 * that names something the changes do not show (a comment, an older version of them).
 */
export function parseMergeRequestChangesLink(url: string): MergeRequestChangesLink | null {
  // Asked of every link in a conversation: most are turned away unread.
  if (!url.includes("/-/merge_requests/")) return null;
  const parsed = URL.parse(url);
  if (!parsed || !/^https?:$/.test(parsed.protocol)) return null;
  const path = /^\/([^/]+(?:\/[^/]+)+)\/-\/merge_requests\/([1-9]\d{0,8})(\/diffs)?\/?$/.exec(
    parsed.pathname,
  );
  if (!path) return null;
  const query = parsed.searchParams;
  // These compare versions of the merge request, whose lines are not those of its changes.
  if (query.has("diff_id") || query.has("start_sha")) return null;
  const commit = query.get("commit_id");
  if (commit !== null && !/^[0-9a-f]{7,64}$/i.test(commit)) return null;
  const hash = parsed.hash.slice(1);
  const named = anchor(hash);
  if (hash !== "" && !named) return null;
  const file = named?.file ?? (query.get("file") || null);
  if (!path[3] && !commit && !file) return null;
  return {
    host: parsed.hostname.toLowerCase(),
    repository: path[1]!,
    number: Number(path[2]),
    commit,
    file,
    line: named?.line ?? null,
  };
}
