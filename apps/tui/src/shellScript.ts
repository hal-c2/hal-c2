// Shell and PowerShell as the scopes the code colours draw by (OpenTUI ships no grammar for
// either), and the scripts a command carries inside it: a heredoc's body, and what a wrapper
// or an interpreter was given with `-c`. Commands are the agent's, of any size, so each
// pattern reads a character a fixed number of times.
import type { SimpleHighlight } from "@opentui/core";

/** A script inside a command: where its text is, and the fence name of its language. */
export interface InnerScript {
  readonly start: number;
  readonly end: number;
  readonly info: string;
}

const KEYWORDS = new Set(
  "if then elif else fi for while until do done case esac in function select time { } [[ ]] !".split(
    " ",
  ),
);

/** The languages of the programs that run a script they are given. */
const INTERPRETERS: ReadonlyArray<readonly [RegExp, string]> = [
  [/^(?:ba|z|da|k)?sh$/, "bash"],
  [/^(?:pwsh|powershell)$/, "powershell"],
  [/^python[\d.]*$/, "python"],
  [/^(?:node|bun|deno)$/, "javascript"],
  [/^elixir$/, "elixir"],
];

/** The language `word` runs, whatever folder it is in. */
function interpreted(word: string): string | null {
  const name = word.replace(/^.*[\\/]/s, "").replace(/\.exe$/i, "");
  return INTERPRETERS.find(([names]) => names.test(name.toLowerCase()))?.[1] ?? null;
}

/** The flags that take a script: `-c`, `-lc`, `-e`, `--eval`, PowerShell's `-Command`. */
const TAKES_SCRIPT = /^(?:-[a-z]*[ce]|--eval|-command)$/i;

const TOKEN = new RegExp(
  [
    String.raw`(?<space>[ \t\r]+|\\\n)`,
    String.raw`(?<newline>\n)`,
    String.raw`(?<heredoc><<-?[ \t]*(?:'[^'\n]*'|"[^"\n]*"|[\w.-]+))`,
    String.raw`(?<string>\$?'[^']*'?|"[^"\\]*(?:\\[^][^"\\]*)*"?)`,
    String.raw`(?<variable>\$(?:\w+|\{[^}\n]*\}?|[@*#?$!-]))`,
    String.raw`(?<operator>[|&;<>()\x60]+)`,
    String.raw`(?<word>(?:[^\s'"$|&;<>()\\\x60]|\\[^\n])+)`,
    String.raw`(?<other>[^])`,
  ].join("|"),
  "gy",
);

/** Reads a shell command once: its scopes, and the scripts inside it. */
export function readShell(text: string): {
  readonly scopes: SimpleHighlight[];
  readonly scripts: ReadonlyArray<InnerScript>;
} {
  const scopes: SimpleHighlight[] = [];
  const scripts: InnerScript[] = [];
  /** The next word is a command's name; what the command runs; its last word was `-c`. */
  let names = true;
  let runs: string | null = null;
  let takesScript = false;
  /** The word goes on from the text before it, so it is no word of its own. */
  let joined = false;
  /** Heredocs opened on this line, whose bodies start on the next. */
  let opened: Array<{ readonly end: string; readonly info: string | null }> = [];
  let at = 0;
  const upTo = (end: number, scope: string | null) => {
    if (scope) scopes.push([at, end, scope]);
    at = end;
  };
  while (at < text.length) {
    TOKEN.lastIndex = at;
    const { 0: token, groups } = TOKEN.exec(text)!;
    const end = at + token.length;
    const starts = !joined;
    joined = false;
    if (groups!.space) at = end;
    else if (groups!.newline) {
      at = end;
      for (const { end: last, info } of opened) {
        const start = at;
        while (at < text.length) {
          const eol = text.indexOf("\n", at);
          const stop = eol < 0 ? text.length : eol;
          const ends = text.slice(at, stop).trim() === last;
          if (ends && info && at > start) scripts.push({ start, end: at - 1, info });
          else if (ends && at > start) scopes.push([start, at - 1, "string"]);
          if (ends) scopes.push([at, stop, "label"]);
          at = Math.min(text.length, stop + 1);
          if (ends) break;
        }
      }
      opened = [];
      names = true;
      runs = null;
      takesScript = false;
    } else if (groups!.heredoc) {
      opened.push({
        end: token.replace(/^<<-?[ \t]*/, "").replace(/^(['"])(.*)\1$/s, "$2"),
        info: runs,
      });
      upTo(end, "label");
    } else if (groups!.string) {
      const quote = token.startsWith("$") ? 2 : 1;
      const closed = token.length > quote && token.at(-1) === token[quote - 1];
      const inner = { start: at + quote, end: closed ? end - 1 : end };
      if (starts && names) runs = interpreted(text.slice(inner.start, inner.end));
      if (starts && takesScript && runs && inner.end > inner.start)
        scripts.push({ ...inner, info: runs });
      joined = true;
      // What a variable is set to is no name: the command's is still to come.
      if (starts) names = false;
      takesScript = false;
      upTo(end, "string");
    } else if (groups!.variable) {
      joined = true;
      if (starts) names = false;
      upTo(end, "attribute");
    } else if (groups!.operator) {
      // A redirect goes on with the same command; anything else starts the next.
      if (!/^&?[<>]+&?$/.test(token)) {
        names = true;
        runs = null;
        takesScript = false;
      }
      upTo(end, null);
    } else if (groups!.word) {
      if (starts && token.startsWith("#")) {
        const eol = text.indexOf("\n", at);
        upTo(eol < 0 ? text.length : eol, "comment");
        continue;
      }
      joined = true;
      if (!starts) upTo(end, null);
      else if (names && KEYWORDS.has(token)) upTo(end, "keyword");
      else if (names && /^\w+=/.test(token)) {
        upTo(at + token.indexOf("="), "attribute");
        at = end;
      } else if (names) {
        names = false;
        runs = interpreted(token);
        upTo(end, "function");
      } else {
        // `sudo bash`, `mise exec -- python`: one command runs another.
        runs ??= interpreted(token);
        takesScript = TAKES_SCRIPT.test(token);
        upTo(end, token.startsWith("-") ? "attribute" : /^\d+$/.test(token) ? "number" : null);
      }
    } else upTo(end, null);
  }
  return { scopes, scripts };
}

const POWERSHELL = new RegExp(
  [
    String.raw`(?<comment><#[^]*?(?:#>|$)|(?<![\w\x60])#[^\n]*)`,
    String.raw`(?<string>@'\n[^]*?(?:\n'@|$)|@"\n[^]*?(?:\n"@|$)|'[^']*'?|"[^"\x60]*(?:\x60[^][^"\x60]*)*"?)`,
    String.raw`(?<attribute>\$(?:\{[^}\n]*\}?|[\w:]+)|(?<![\w-])-[A-Za-z]\w*)`,
    String.raw`(?<keyword>\b(?:if|else|elseif|foreach|for|while|do|switch|function|param|return|try|catch|finally|throw|in|begin|process|end)\b(?!-))`,
    String.raw`(?<function>\b[A-Za-z]+-[A-Za-z]+\b)`,
    String.raw`(?<number>\b\d+(?:\.\d+)?\b)`,
    String.raw`\w+`,
  ].join("|"),
  "gi",
);

/** PowerShell's scopes: its cmdlets, parameters, variables, strings and words. */
export const powershellScopes = (text: string): SimpleHighlight[] =>
  [...text.matchAll(POWERSHELL)].flatMap(({ 0: token, index, groups }): SimpleHighlight[] => {
    const scope = Object.keys(groups!).find((name) => groups![name] !== undefined);
    return scope ? [[index, index + token.length, scope]] : [];
  });
