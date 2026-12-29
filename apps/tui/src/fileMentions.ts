// A file mention as a message carries it: a Markdown link whose label is the file's name and
// whose address is its path, the same form the desktop sends
// (apps/desktop/shell/src/composer_model.rs). The prompt shows it as `@path`. Pure.

/** A name as a link's label, with what Markdown would read as markup escaped. */
export const linkLabel = (name: string): string =>
  // A run of underscores inside a word emphasizes nothing and is left as it is.
  name.replace(/[\\[\]*`~]|(?<![\p{L}\p{N}_])_+|_+(?![\p{L}\p{N}_])/gu, (run) =>
    run.replace(/./gu, "\\$&"),
  );

/** `path` as the desktop writes it: every byte that could end or change an address is encoded. */
const linkAddress = (path: string): string =>
  encodeURIComponent(path)
    .replace(/%(2F|3A|40|24|26|2B|2C|3B|3D)/g, (code) => decodeURIComponent(code))
    .replace(/[()]/g, (bracket) => (bracket === "(" ? "%28" : "%29"));

export const fileLink = (path: string): string =>
  `[${linkLabel(path.slice(path.lastIndexOf("/") + 1))}](${linkAddress(path)})`;

/** `text` with each `@path` of `references` as its file's link. */
export function withFileLinks(text: string, references: ReadonlyArray<string> = []): string {
  if (references.length === 0) return text;
  const paths = [...references]
    .sort((a, b) => b.length - a.length)
    .map((path) => path.replace(/[\\^$.*+?()[\]{}|/]/g, "\\$&"));
  return text.replace(
    // `@src/a.ts.` ends a sentence; `@src/a.tsx` and `@src/a` name other files.
    new RegExp(`(?<=^|\\s)@(${paths.join("|")})(?![\\p{L}\\p{N}_/-]|\\.[\\p{L}\\p{N}])`, "gu"),
    (_mention, path: string) => fileLink(path),
  );
}

/**
 * A message's text as the prompt shows it, its file links as `@path` again, with the paths
 * they name. A link that is not a file's as `fileLink` writes it stays as it was sent.
 */
export function withoutFileLinks(text: string): {
  readonly text: string;
  readonly references: ReadonlyArray<string>;
} {
  const references = new Set<string>();
  const typed = text.replace(
    /(?<=^|\s)\[(?:\\.|[^\]\\\n])*\]\(([^()\s]+)\)/gu,
    (link, address: string) => {
      if (/^(?:[a-z][a-z0-9+.-]*:|\/|#)/i.test(address)) return link;
      let path: string;
      try {
        path = decodeURIComponent(address);
      } catch {
        return link;
      }
      if (fileLink(path) !== link) return link;
      references.add(path);
      return `@${path}`;
    },
  );
  const paths = [...references];
  // What follows a mention may read as more of its path: then the links stay.
  return withFileLinks(typed, paths) === text
    ? { text: typed, references: paths }
    : { text, references: [] };
}
