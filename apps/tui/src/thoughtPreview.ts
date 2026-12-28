/**
 * What finished reasoning is labelled by: its words alone, as the web's
 * remarkThoughtPreview reads them. Markup goes, a picture reads as its
 * description, a link as its text, HTML and link definitions as nothing, and
 * every run of whitespace is one space. Reasoning with no words reads
 * `fallback`.
 */
export function thoughtPreview(markdown: string, fallback: string): string {
  const codes: string[] = [];
  const words = markdown
    // Fenced code keeps its code, not its fences.
    .replace(/^ {0,3}(`{3,}[^`\n]*|~{3,}[^\n]*)$/gm, "")
    // Link definitions and HTML say nothing.
    .replace(/^ {0,3}\[[^\]\n]+\]:[^\n]*$/gm, "")
    .replace(/<[^>\n]+>/g, "")
    // A picture is its description; a link its text.
    .replace(/!\[([^\]\n]*)\]\([^)\n]*\)/g, "$1")
    .replace(/!\[([^\]\n]*)\]\[[^\]\n]*\]/g, "$1")
    .replace(/\[([^\]\n]*)\]\([^)\n]*\)/g, "$1")
    .replace(/\[([^\]\n]*)\]\[[^\]\n]*\]/g, "$1")
    // Block markers: headings, quotes, list bullets and numbers, rules, table pipes.
    .replace(/^ {0,3}#{1,6}[ \t]+/gm, "")
    .replace(/[ \t]+#+[ \t]*$/gm, "")
    .replace(/^ {0,3}(> ?)+/gm, "")
    .replace(/^[ \t]*([-*+]|\d+[.)])[ \t]+(\[[ xX]\][ \t]+)?/gm, "")
    .replace(/^ {0,3}([-*_])([ \t]*\1){2,}[ \t]*$/gm, "")
    .replace(/^[ \t]*\|?[ \t]*:?-+:?[ \t]*(\|[ \t]*:?-+:?[ \t]*)*\|?[ \t]*$/gm, "")
    .replace(/\|/g, " ")
    // Code spans are set aside so emphasis leaves `user_id_map` alone.
    .replace(/(`+)([^\n]*?[^`\n])\1(?!`)/g, (_, _ticks, code: string) => {
      codes.push(code);
      return `\uE000${codes.length - 1}\uE000`;
    })
    // Emphasis and strikethrough. As in remark, `_` never opens or closes
    // inside a word (snake_case), though `*` does (2*3*4 reads 234).
    .replace(/(\*\*|~~)(?=\S)([\s\S]*?\S)\1/g, "$2")
    .replace(/(?<![\p{L}\p{N}])__(?=\S)([\s\S]*?\S)__(?![\p{L}\p{N}])/gu, "$1")
    .replace(/\*(?=\S)([^*\n]*?\S)\*/g, "$1")
    .replace(/(?<![\p{L}\p{N}])_(?=\S)([^_\n]*?\S)_(?![\p{L}\p{N}])/gu, "$1")
    .replace(/\\([\\`*_{}[\]()#+\-.!|~>])/g, "$1")
    .replace(/\uE000(\d+)\uE000/g, (_, index: string) => codes[Number(index)]!)
    .replace(/\s+/g, " ")
    .trim();
  return words || fallback;
}

/** The most of a thought that is read for its first sentence. */
const THOUGHT_START = 2_000;

/** The first sentence of a thought, or its heading when it starts with one; null without words. */
export function firstSentence(markdown: string): string | null {
  for (const paragraph of markdown.slice(0, THOUGHT_START).split(/\n[ \t]*\n/)) {
    const words = thoughtPreview(paragraph, "");
    if (words !== "") return /^.*?(?:[.!?](?=\s)|[。！？])/.exec(words)?.[0] ?? words;
  }
  return null;
}
