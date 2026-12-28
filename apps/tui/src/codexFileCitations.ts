import { decodeEntities } from "./host/styledText.ts";
import { mapProseLines, codeSpans } from "./timelineLinks.ts";

const DIRECTIVE = ":codex-file-citation";
/** Its attributes may hold a `}` between quotes. */
const CITATION = /(?<![\w:]):codex-file-citation\{((?:"[^"\n]*"|'[^'\n]*'|[^}"'\n])*)\}/g;
const ATTRIBUTE = /([\w-]+)=(?:"([^"\n]*)"|'([^'\n]*)'|([^\s"']+))/g;

/** Markdown for a link to `path` at `line`, which reads the file's name and opens that path. */
function citationLink(path: string, line: number | null): string {
  const name =
    path
      .replace(/[\\/]+$/, "")
      .split(/[\\/]/)
      .at(-1) || path;
  const destination = (/^[A-Za-z]:\\/.test(path) ? path.replaceAll("\\", "/") : path)
    .replaceAll("%", "%25")
    .replaceAll("#", "%23")
    .replaceAll("?", "%3F")
    .replaceAll("\\", "%5C")
    .replaceAll("<", "%3C")
    .replaceAll(">", "%3E")
    // Markdown reads `&copy;` in a destination as ©, so the file's own `&` is written out.
    .replaceAll("&", "&amp;");
  const label = name.replace(/[\\[\]*_`<&~]/g, "\\$&");
  return `[${label}](<${destination}${line === null ? "" : `#L${line}`}>)`;
}

/**
 * A reply with the files Codex cites (`:codex-file-citation{path="a.ts" line_range_start="7"}`)
 * as Markdown links, so they are drawn, copied, quoted and opened as any link to a file is.
 * One in code, or with no path, stays as it was written.
 */
export function withCodexFileCitations(markdown: string): string {
  if (!markdown.includes(DIRECTIVE)) return markdown;
  return mapProseLines(markdown, (line) => {
    if (!line.includes(DIRECTIVE)) return line;
    const code = codeSpans(line);
    return line.replace(CITATION, (whole: string, attributes: string, at: number) => {
      if (code.some((span) => span.start <= at && at < span.end)) return whole;
      const given = new Map(
        [...attributes.matchAll(ATTRIBUTE)].map((match) => [
          match[1]!,
          decodeEntities(match[2] ?? match[3] ?? match[4]!).trim(),
        ]),
      );
      const path = given.get("path");
      if (!path) return whole;
      const start = Number(given.get("line_range_start"));
      return citationLink(path, Number.isSafeInteger(start) && start > 0 ? start : null);
    });
  });
}
