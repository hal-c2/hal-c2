// Steps for source-control/review-diffs.feature and checkpoint-diffs.feature: the diffs whose
// content is the MC's work (its own steps prove what they hold). Here the fake answers as the
// MC does, and the viewer must show those files, lines and counts, and say what is missing.
import { expect } from "bun:test";
import type { ReviewDiffFileStat, TurnId } from "@hal-c2/contracts";
import { CodeRenderable, type Renderable } from "@opentui/core";

import type { TuiFilesState } from "../../../src/host/filesState.ts";
import { step } from "../../steps.ts";
import { hostMode, ready, scm, setDetail, settle } from "../gitWorld.ts";
import { checkpoint, clickText, latestTurn, message, recorded } from "../threadWorld.ts";
import { findObject, pressKey, type World } from "../world.ts";
import { openFile } from "./files.steps.ts";
import { command, pick } from "./slice-repository.steps.ts";

interface DiffState {
  scopeLabel: string;
  focusPath: string | null;
  files: Array<{ key: string; path: string; body: string }>;
}
const diffState = (ctx: World) => ctx.host!.state.get("diff") as DiffState;
const shownPaths = (ctx: World) => diffState(ctx).files.map((file) => file.path);

/** The screen row naming `path` as the viewer's file headers do. */
const headerRow = (screen: string, path: string) =>
  screen.split("\n").find((row) => row.includes(`${path}  · `));

const edited = (path: string, hunk: string) =>
  [
    `diff --git a/${path} b/${path}`,
    "index 1111111..2222222 100644",
    `--- a/${path}`,
    `+++ b/${path}`,
    hunk,
    "",
  ].join("\n");

/** A new file's diff. Git ends a name that has a space with a tab. */
const added = (path: string, ...lines: string[]) =>
  [
    `diff --git a/${path} b/${path}`,
    "new file mode 100644",
    "index 0000000..2222222",
    "--- /dev/null",
    `+++ b/${path}${path.includes(" ") ? "\t" : ""}`,
    `@@ -0,0 +1${lines.length === 1 ? "" : `,${lines.length}`} @@`,
    ...lines.map((line) => `+${line}`),
    "",
  ].join("\n");

// --- the review of a working tree -------------------------------------------------------------

async function review(ctx: World): Promise<string> {
  await ready(ctx);
  await command(ctx, "Review uncommitted changes…");
  await pick(ctx, "Every change");
  const screen = await settle(ctx);
  expect(hostMode(ctx)).toBe("diff");
  return screen;
}

step("the user reviews the working tree", async (ctx: World) => {
  await review(ctx);
});

step("the user reviews changes", async (ctx: World) => {
  await review(ctx);
});

step("the user set git to suppress blank context lines in {string}", (ctx: World) => {
  scm(ctx);
});

step("{string} changed a line that follows a blank line", (ctx: World, path: string) => {
  // diff.suppressBlankEmpty: the blank context line is an empty row, not " ".
  ctx.fake!.server.reviewDiffs.set(
    "working-tree:all",
    edited(
      path,
      [
        "@@ -1,4 +1,4 @@",
        " const first = 1;",
        "",
        "-const tax = 0;",
        "+const tax = rate;",
        " const last = 2;",
      ].join("\n"),
    ),
  );
});

step("a checkout has tracked edits and both small and oversized untracked files", (ctx: World) => {
  scm(ctx);
  // The MC leaves the untracked files past its budget out, says so, and lists no files.
  ctx.fake!.server.reviewDiffs.set("working-tree:all", {
    diff:
      edited("src/cart.ts", "@@ -1 +1,2 @@\n export {};\n+const tax = 1;") +
      added("small.txt", "a small note"),
    truncated: true,
    files: null,
  });
});

step(
  "the ordinary changes appear with an omission notice for the oversized file",
  async (ctx: World) => {
    const screen = await settle(ctx);
    expect(shownPaths(ctx)).toEqual(["src/cart.ts", "small.txt"]);
    expect(screen).toContain("const tax = 1;");
    expect(screen).toContain("a small note");
    expect(screen).toContain("Some untracked files are left out (too large, or too many).");
  },
);

const stat = (
  path: string,
  changeType: ReviewDiffFileStat["changeType"],
  additions: number,
  deletions: number,
) => ({ path, previousPath: null, changeType, additions, deletions }) as ReviewDiffFileStat;

step("changes include an untracked file and a deleted file", (ctx: World) => {
  scm(ctx);
  // The MC cuts a patch at its size limit, mid-line, yet lists every changed file.
  const whole =
    edited("src/big.ts", "@@ -1 +1,3 @@\n export {};\n+const one = 1;\n+const two = 2;") +
    edited("src/bigger.ts", "@@ -1,9 +1,9 @@\n const kept = 1;\n-const old = 1;\n+const ne");
  ctx.fake!.server.reviewDiffs.set("working-tree:all", {
    diff: `${whole.trimEnd()}\n\n[truncated]`,
    truncated: true,
    files: [
      stat("src/big.ts", "change", 2, 0),
      stat("src/bigger.ts", "change", 7, 7),
      stat("src/zz-gone.ts", "deleted", 0, 3),
      stat("src/zz-new.ts", "new", 1, 0),
    ],
  });
});

step("the user opens Changes before either patch loads", async (ctx: World) => {
  await review(ctx);
});

step("the files already show as added and deleted respectively", async (ctx: World) => {
  const screen = await settle(ctx);
  expect(shownPaths(ctx)).toEqual(["src/big.ts", "src/bigger.ts"]);
  expect(headerRow(screen, "src/zz-new.ts")).toContain("src/zz-new.ts  · added  · +1 -0");
  expect(headerRow(screen, "src/zz-gone.ts")).toContain("src/zz-gone.ts  · deleted  · +0 -3");
  expect(screen).toContain("4 files");
  // The lines before the cut still draw, and the viewer says the rest are missing.
  expect(screen).toContain("const two = 2;");
  expect(screen).toContain("const kept = 1;");
  expect(screen).not.toContain("[truncated]");
  expect(screen).toContain("Too large to show whole: the last changes have no lines.");
});

// --- a moved submodule ------------------------------------------------------------------------

const FROM = "1f0c1c3bb1d1d2a5cbf7d90ab0f4b5a5b3a4c001";
const TO = "9ae2d7e64b0a4c12c2c3f1f5b7c8d9e0f1a2b002";

/** Room for a whole commit id on its line. */
function wide(ctx: World): void {
  ctx.columns = 140;
  scm(ctx);
}

/** The entry the MC makes git write whatever `diff.submodule` says. */
const moved = (path: string) =>
  [
    `diff --git a/${path} b/${path}`,
    "index 1f0c1c3..9ae2d7e 160000",
    `--- a/${path}`,
    `+++ b/${path}`,
    "@@ -1 +1 @@",
    `-Subproject commit ${FROM}`,
    `+Subproject commit ${TO}`,
    "",
  ].join("\n");

step("the user set git to show submodule changes as a log of their commits in {string}", wide);

step("the user set git to show submodule changes as a log of their commits", wide);

step("the submodule {string} now points at another commit", (ctx: World, path: string) => {
  ctx.fake!.server.reviewDiffs.set("working-tree:all", moved(path));
});

step(
  "turn {int} moved the submodule {string} to another commit",
  (ctx: World, turn: number, path: string) => {
    scm(ctx).diffs.set(String(turn), moved(path));
  },
);

step("{string} has an entry showing its old and new commit", async (ctx: World, path: string) => {
  const screen = await settle(ctx);
  expect(shownPaths(ctx)).toEqual([path]);
  expect(findObject(ctx, `diffBody-${path}`).get("visible")).toBe(true);
  const rows = screen.split("\n");
  expect(rows.some((row) => row.includes(path))).toBe(true);
  expect(rows.some((row) => /- Subproject commit/.test(row) && row.includes(FROM))).toBe(true);
  expect(rows.some((row) => /\+ Subproject commit/.test(row) && row.includes(TO))).toBe(true);
});

// --- what a turn's diff holds -----------------------------------------------------------------

/** Turn `turn` changed `files`, the turns before it `earlier`: the timeline and its diffs. */
function turnChanged(
  ctx: World,
  turn: number,
  files: Record<string, string>,
  earlier: Record<string, string> = {},
): void {
  const state = scm(ctx);
  const row = (path: string) => ({ path, additions: 1, deletions: 0 });
  state.diffs.set(String(turn), Object.values(files).join(""));
  state.diffs.set("all", [...Object.values(earlier), ...Object.values(files)].join(""));
  if (turn > 1) state.diffs.set(String(turn - 1), Object.values(earlier).join(""));
  setDetail(ctx, {
    ...state.detail,
    latestTurn: latestTurn(`turn-${turn}`, 0, 30, "done"),
    messages: [
      message("ask", "user", "Make the change", 0, { turnId: `turn-${turn}` as TurnId }),
      message("done", "assistant", "Done.", 30, { turnId: `turn-${turn}` as TurnId }),
    ],
    checkpoints: [
      ...(turn > 1 ? [checkpoint(turn - 1, Object.keys(earlier).map(row), 0, null)] : []),
      checkpoint(turn, Object.keys(files).map(row), 30, "done"),
    ],
  });
}

/** Open the latest turn's diff from its changed files in the timeline. */
async function openFromTimeline(ctx: World, text = "▸ diff"): Promise<void> {
  await ready(ctx);
  await clickText(ctx, text);
  await settle(ctx);
  expect(hostMode(ctx)).toBe("diff");
}

const onlyTurn = (ctx: World, turn: number) => {
  expect(recorded(ctx, "getTurnDiff").at(-1)).toEqual(["t1", turn]);
  expect(diffState(ctx).scopeLabel).toBe(`turn ${turn}`);
};

step(
  "the user opens the change to {string} at the repository root from a turn",
  async (ctx: World, path: string) => {
    turnChanged(ctx, 2, {
      "src/cart.ts": edited("src/cart.ts", "@@ -1 +1,2 @@\n export {};\n+const tax = 1;"),
      [path]: added(path, "the agent was here"),
    });
    await openFromTimeline(ctx, path);
  },
);

step("the diff reveals {string} including its leading space", async (ctx: World, path: string) => {
  const screen = await settle(ctx);
  onlyTurn(ctx, 2);
  // The one file the user chose, not the whole turn.
  expect(diffState(ctx).focusPath).toBe(path);
  expect(shownPaths(ctx)).toEqual([path]);
  expect(findObject(ctx, `diffBody-${path}`).get("visible")).toBe(true);
  expect(screen).toContain("the agent was here");
  expect(screen).not.toContain("const tax = 1;");
});

step("the previous turn added a file on branch A", (ctx: World) => {
  scm(ctx);
});

step("the agent switches to branch B and edits a file there", async (ctx: World) => {
  turnChanged(
    ctx,
    2,
    { "src/cart.ts": edited("src/cart.ts", "@@ -1 +1,2 @@\n cart on B\n+the agent was here") },
    { "a.ts": added("a.ts", "only on A") },
  );
  await openFromTimeline(ctx);
});

step(
  "the diff compares the edit with B and omits the disappearance of A's file",
  async (ctx: World) => {
    const screen = await settle(ctx);
    onlyTurn(ctx, 2);
    expect(shownPaths(ctx)).toEqual(["src/cart.ts"]);
    expect(screen).toMatch(/1\s+cart on B/);
    expect(screen).toMatch(/2 \+ the agent was here/);
    expect(screen).not.toContain("a.ts");
  },
);

step("a turn fetches and fast-forwards to an upstream commit", (ctx: World) => {
  turnChanged(
    ctx,
    2,
    { "notes.md": added("notes.md", "the agent was here") },
    { "upstream.ts": added("upstream.ts", "a colleague's work") },
  );
});

step("the user opens the turn diff", async (ctx: World) => {
  await openFromTimeline(ctx);
});

step("the upstream commit's files do not appear as agent edits", async (ctx: World) => {
  const screen = await settle(ctx);
  onlyTurn(ctx, 2);
  expect(shownPaths(ctx)).toEqual(["notes.md"]);
  expect(screen).toContain("the agent was here");
  expect(screen).not.toContain("upstream.ts");
});

step("the agent commits a new file and pushes it", (ctx: World) => {
  scm(ctx);
});

step(
  "the agent fetches a remote branch containing that commit in the same turn",
  async (ctx: World) => {
    turnChanged(ctx, 1, { "new.ts": added("new.ts", "the agent was here") });
    await openFromTimeline(ctx);
  },
);

step("the turn diff still includes the new file", async (ctx: World) => {
  const screen = await settle(ctx);
  onlyTurn(ctx, 1);
  expect(shownPaths(ctx)).toEqual(["new.ts"]);
  expect(headerRow(screen, "new.ts")).toContain("new.ts  · added");
  expect(screen).toMatch(/1 \+ the agent was here/);
});

// --- a dialect read as its language ------------------------------------------------------------

/** What a file of each language holds, and the words its grammar tells apart. */
const DIALECTS: Record<string, { lines: string[]; words: Record<string, Scope> }> = {
  Assembly: {
    lines: ["global _start ; the entry", "_start:", "  mov eax, 60"],
    words: { "; the entry": "comment", global: "function", "60": "number", mov: "function" },
  },
  Lua: {
    lines: ["-- the player", "local function hit(by)", "  return 60", "end"],
    words: { "-- the player": "comment", local: "keyword", hit: "function", "60": "number" },
  },
  XML: {
    lines: ["<!-- the page -->", '<xsl:template match="cart">', "</xsl:template>"],
    words: { "<!-- the page -->": "comment", "xsl:template": "keyword", cart: "string" },
  },
};
type Scope = "comment" | "function" | "keyword" | "number" | "string";

/** The colours `Diff` and `Code` give a scope (opentui-qml's default syntax style). */
const SCOPE_COLOURS: Record<Scope, string> = {
  comment: "#7f848e",
  function: "#61afef",
  keyword: "#c678dd",
  number: "#d19a66",
  string: "#98c379",
};

interface DialectWorld extends World {
  /** The language's words and the colours they had, in the diff and in the opened file. */
  coloured?: Array<{ where: string; words: Record<string, string | undefined> }>;
  dialect?: string;
}

const dialectOf = (path: string) =>
  /\.luau$/.test(path) ? "Lua" : /\.xslt?$/.test(path) ? "XML" : "Assembly";

/** The colour of each word on screen once the highlighter has read `objectName`'s code. */
async function wordColours(ctx: World, objectName: string, words: ReadonlyArray<string>) {
  await settle(ctx);
  const code = findObject(ctx, objectName) as unknown as { renderable: Renderable };
  const drawn = [code.renderable];
  for (const each of drawn) {
    drawn.push(...each.getChildren());
    if (each instanceof CodeRenderable) await each.highlightingDone;
  }
  await settle(ctx);
  const spans = ctx.app!.setup.captureSpans().lines.flatMap((line) => line.spans);
  return Object.fromEntries(
    words.map((word) => {
      const [r, g, b] = spans.find((span) => span.text.trim() === word)?.fg.toInts() ?? [];
      const hex = [r, g, b].map((part) => (part ?? 0).toString(16).padStart(2, "0")).join("");
      return [word, r === undefined ? undefined : `#${hex}`];
    }),
  );
}

step("the diff changes {string}", (ctx: DialectWorld, path: string) => {
  scm(ctx);
  ctx.dialect = dialectOf(path);
  const { lines } = DIALECTS[ctx.dialect]!;
  ctx.fake!.server.reviewDiffs.set("working-tree:all", added(path, ...lines));
  ctx.fake!.override("listEntries", async () => [{ path, kind: "file" }] as never);
  ctx.fake!.override("readFile", async () => ({
    contents: `${lines.join("\n")}\n`,
    truncated: false,
  }));
});

step(
  "the user reviews the working tree or opens {string}",
  async (ctx: DialectWorld, path: string) => {
    const words = Object.keys(DIALECTS[ctx.dialect!]!.words);
    expect(headerRow(await review(ctx), path)).toBeDefined();
    const inDiff = await wordColours(ctx, `diffBody-${diffState(ctx).files[0]!.key}`, words);
    await pressKey(ctx, "Esc");
    expect(hostMode(ctx)).not.toBe("diff");
    await openFile(ctx, path);
    expect((ctx.host!.state.get("files") as TuiFilesState).viewer).toMatchObject({ path });
    ctx.coloured = [
      { where: "the diff", words: inDiff },
      { where: "the opened file", words: await wordColours(ctx, "fileViewerCode", words) },
    ];
  },
);

step("the file is shown with the highlighting of {word}", (ctx: DialectWorld, language: string) => {
  const { words } = DIALECTS[language]!;
  const expected = Object.fromEntries(
    Object.entries(words).map(([word, scope]) => [word, SCOPE_COLOURS[scope]]),
  );
  expect(ctx.coloured).toEqual([
    { where: "the diff", words: expected },
    { where: "the opened file", words: expected },
  ]);
});
