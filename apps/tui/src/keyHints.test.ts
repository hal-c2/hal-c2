// A chord written into text the user reads goes stale when keymap.json or the
// client rebinds it: the host names keys through `keyNameOf` (keymap.ts). This
// reads the string literals of the client's sources and fails on a hard-coded one.
import { describe, expect, it } from "bun:test";
import { Glob } from "bun";
import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

const ROOT = NodePath.resolve(import.meta.dir, "..");

/** "^K", "^↑", "^PageDown", "^X a", "Ctrl+Enter", "Alt+R", "Shift+Tab". */
const CHORD = /\^(?:[A-Z↑↓←→⇧]|PageUp|PageDown|PgUp|PgDn|End|Home|Enter)|\b(?:Ctrl|Alt|Shift)\+/;

/** keymap.ts is the reference itself; the rest say why the chord is not a binding. */
const ALLOWED: ReadonlyArray<readonly [file: string, literal: string]> = [
  // An example of what to type, not a key the client answers to.
  ["src/host/features/keys.ts", "A chord, like Ctrl+T"],
];

/** The string and template literals of a TypeScript or QML source; comments are skipped. */
export function stringLiterals(source: string): string[] {
  const found: string[] = [];
  let index = 0;
  let previous = "";
  while (index < source.length) {
    const char = source[index]!;
    const next = source[index + 1];
    if (char === "/" && next === "/") {
      const end = source.indexOf("\n", index);
      index = end < 0 ? source.length : end;
      continue;
    }
    if (char === "/" && next === "*") {
      const end = source.indexOf("*/", index + 2);
      index = end < 0 ? source.length : end + 2;
      continue;
    }
    // A regex literal, told from a division by what comes before it.
    const regex = char === "/" && /[(,=:[!&|?{};]|^$/.test(previous);
    if (regex || char === '"' || char === "'" || char === "`") {
      const quote = regex ? "/" : char;
      let end = index + 1;
      let inClass = false;
      for (; end < source.length; end += 1) {
        if (source[end] === "\\") end += 1;
        else if (regex && source[end] === "[") inClass = true;
        else if (regex && source[end] === "]") inClass = false;
        else if (source[end] === quote && !inClass) break;
        else if (source[end] === "\n" && quote !== "`") break;
      }
      if (!regex) found.push(source.slice(index + 1, end));
      index = end + 1;
      previous = quote;
      continue;
    }
    if (!/\s/.test(char)) previous = char;
    index += 1;
  }
  return found;
}

describe("hard-coded keys", () => {
  it("reads strings and skips comments and regexes", () => {
    const source = `// "^A"\n/* '^B' */ const a = "one ^C"; const b = /"/; const c = \`two ${"${a}"}\`;`;
    expect(stringLiterals(source)).toEqual(["one ^C", "two ${a}"]);
  });

  it("finds none in text the user can read", () => {
    const files = [
      ...new Glob("src/**/*.ts").scanSync({ cwd: ROOT }),
      ...new Glob("qml/**/*.qml").scanSync({ cwd: ROOT }),
    ].filter((file) => !file.endsWith(".test.ts") && file !== "src/keymap.ts");
    expect(files.length).toBeGreaterThan(100);
    const offenders = files.toSorted().flatMap((file) =>
      stringLiterals(NodeFS.readFileSync(NodePath.join(ROOT, file), "utf8"))
        .filter((literal) => CHORD.test(literal))
        .filter((literal) => !ALLOWED.some(([f, l]) => f === file && l === literal))
        .map((literal) => `${file}: ${literal}`),
    );
    expect(offenders).toEqual([]);
  });
});
