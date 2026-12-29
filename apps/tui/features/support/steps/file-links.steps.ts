// features/timeline/markdown.feature on the terminal client: the links in a reply that name
// files. A file's chip opens the file viewer when clicked; a web link is the terminal's.
import { expect } from "bun:test";
import * as NodePath from "node:path";
import { TextAttributes } from "@opentui/core";

import type { TuiFilesState } from "../../../src/host/filesState.ts";
import { chipFile } from "../../../src/host/styledText.ts";
import { THEME } from "../../../src/theme.ts";
import { step } from "../../steps.ts";
import { cellAt, expectColour, rectOf, regionRows, textAt } from "../design.ts";
import { clickText, recorded } from "../threadWorld.ts";
import {
  addItem,
  linesOf,
  messageItem,
  setThread,
  startRun,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { project } from "../fakeClient.ts";
import { ENVIRONMENT_ID } from "../environment.ts";
import { resize, settle as settleUi, snapshot } from "../world.ts";
import { threadOpens } from "./thread-deletion.steps.ts";
import type { ThreadsWorld } from "./threads.steps.ts";

const FILES: Record<string, string> = { "data/q3.csv": "Region,Total\nNorth,12\nSouth,30\n" };

interface LinkedWorld extends TurnWorld {
  /** The only files on disk, by full path; without it every file is there. */
  onDisk?: ReadonlyArray<string>;
  /** What the link on screen reads, when it is not a file's. */
  linkWords?: string;
}

const textOf = (path: string) =>
  Array.from({ length: 80 }, (_, at) => `${path} line ${at + 1}`).join("\n");

/** A reply on screen, in a project whose files read as `FILES` or as their own path. */
async function answer(ctx: LinkedWorld, text: string) {
  await turns(ctx);
  ctx.fake!.override("readFile", async (cwd: string, path: string) => {
    const there = ctx.onDisk?.includes(NodePath.posix.resolve(cwd, path)) ?? true;
    const contents = FILES[path] ?? (ctx.onDisk ? textOf(path) : `the text of ${path}`);
    return there ? { contents, truncated: false } : null;
  });
  // As the MC finds files: by any part of their path in the workspace.
  ctx.fake!.override("searchFiles", async (cwd: string, query: string) => ({
    paths: (ctx.onDisk ?? [])
      .filter((path) => path.startsWith(`${cwd}/`))
      .map((path) => path.slice(cwd.length + 1))
      .filter((path) => path.toLowerCase().includes(query.toLowerCase())),
    truncated: false,
  }));
  await startRun(ctx, 5);
  await addItem(ctx, "assistant_message", { id: "cite", text, streaming: false });
  await settleUi(ctx);
}

const chunksOf = (ctx: TurnWorld) =>
  messageItem(ctx, "cite").lines.flatMap((line) => line.text.chunks);
const viewer = (ctx: TurnWorld) => (ctx.host!.state.get("files") as TuiFilesState).viewer;

step(
  /^the agent's reply holds "(\[[^\]]*(?:\][^\]]*)?\]\([^"]+\))"$/,
  async (ctx: TurnWorld, link: string) => answer(ctx, `See ${link} and [the site](https://a.dev).`),
);

const cellOf = async (ctx: TurnWorld, text: string) => {
  const { x, y } = await textAt(ctx, text);
  return (await cellAt(ctx, x, y)).span;
};

const labelOf = (path: string) =>
  path.endsWith("考試.pdf") ? "exam" : path.slice(path.lastIndexOf("/") + 1);

step(
  "it is shown as a file chip for {string}, not as a web link",
  async (ctx: TurnWorld, path: string) => {
    const label = labelOf(path);
    const chips = chunksOf(ctx).filter((part) => chipFile(part));
    expect(chips.map((part) => [part.text, chipFile(part), part.link])).toEqual([
      [label, { path, line: null }, undefined],
    ]);
    // A web link beside it is underlined; the chip only has the accent colour.
    const [chip, web] = [await cellOf(ctx, label), await cellOf(ctx, "the site")];
    expectColour(chip.fg, THEME.accent);
    expect(chip.attributes & TextAttributes.UNDERLINE).toBe(0);
    expect(web.attributes & TextAttributes.UNDERLINE).toBe(TextAttributes.UNDERLINE);
    // The words around the chip open nothing, and the chip opens its file.
    await clickText(ctx, "See ");
    expect(viewer(ctx)).toBeNull();
    await clickText(ctx, label);
    expect(viewer(ctx)).toMatchObject({ path });
    expect(await snapshot(ctx)).toContain("the text of");
  },
);

step("it is not shown as a file chip", async (ctx: TurnWorld) => {
  const written = chunksOf(ctx).find((part) => part.text === "write");
  expect(written).toBeDefined();
  expect(chipFile(written!)).toBeNull();
  await clickText(ctx, "write");
  expect(viewer(ctx)).toBeNull();
});

const SENTENCE =
  "Totals are in [the site](https://a.dev), rounded by `roundToCent`, and tested in [cart.test.ts](src/cart.test.ts).";
const PLAIN = "Totals are in the site, rounded by roundToCent, and tested in cart.test.ts.";

step(
  "the agent's reply ends a sentence with a file chip followed by a full stop",
  // The same words without a link or code follow, to compare where they wrap.
  async (ctx: TurnWorld) => answer(ctx, `${SENTENCE}\n\n${PLAIN}`),
);

/** The rows the sentence takes on screen, and those of the same words as plain text. */
async function sentenceRows(ctx: TurnWorld): Promise<[string[], string[]]> {
  const drawn = await regionRows(ctx, rectOf(ctx, "timelineColumn"));
  const rows = drawn.map((row) => row.trim());
  const take = (from: number) => {
    const at = rows.findIndex((row, index) => index >= from && row.startsWith("Totals are"));
    const end = rows.indexOf("", at);
    return { taken: rows.slice(at, end), end };
  };
  const sentence = take(0);
  return [sentence.taken, take(sentence.end).taken];
}

const wraps = new WeakMap<object, Array<[string[], string[]]>>();

step("the chip reaches the end of a line", async (ctx: TurnWorld) => {
  const seen: Array<[string[], string[]]> = [];
  // One cell at a time: at one of the widths the chip fits and its full stop does not.
  for (let columns = 100; columns >= 76; columns -= 1) {
    await resize(ctx, columns, 40);
    seen.push(await sentenceRows(ctx));
  }
  wraps.set(ctx, seen);
});

step(
  "the full stop wraps with the chip and is never alone at the start of a line",
  (ctx: TurnWorld) => {
    const rows = wraps.get(ctx)!.map(([lines]) => lines);
    const lengths = new Set(rows.map((lines) => lines.length));
    expect(lengths.size).toBeGreaterThan(1);
    for (const lines of rows) {
      expect(lines.at(-1)).toMatch(/[a-z]\.$/);
      expect(lines.filter((line) => /^[.,]/.test(line))).toEqual([]);
    }
  },
);

step("ordinary links and code in the reply wrap as before", (ctx: TurnWorld) => {
  for (const [styled, plain] of wraps.get(ctx)!) expect(styled).toEqual(plain);
});

step("the agent's reply links to {string} in the workspace", async (ctx: TurnWorld, path: string) =>
  answer(ctx, `The totals are in [the file](${path}).`),
);

step("the user opens it", (ctx: TurnWorld) => clickText(ctx, ctx.toOpen ?? "the file"));

step("{string} opens in the file viewer as a table", async (ctx: TurnWorld, path: string) => {
  expect(viewer(ctx)).toMatchObject({ path });
  const screen = await snapshot(ctx);
  expect(screen).toMatch(/│Region +│Total +│/);
  expect(screen).toMatch(/│South +│30 +│/);
  expect(screen).not.toContain("Region,Total");
});

// --- what a link's path means ------------------------------------------------------------

const ROOT = project.workspaceRoot;
const onDisk = (ctx: LinkedWorld, ...paths: string[]) => {
  ctx.onDisk = paths.map((path) => `${ROOT}/${path}`);
};

step("the thread's workspace has only {string}", (ctx: LinkedWorld, path: string) =>
  onDisk(ctx, path),
);
step(
  "the thread's workspace has only one {string}, in {string}",
  (ctx: LinkedWorld, name: string, folder: string) =>
    onDisk(ctx, `${folder}/${name}`, `${folder}/${name}x`, `${folder}/my-${name}`),
);
step("the thread's workspace has an {string} in two packages", (ctx: LinkedWorld, name: string) =>
  onDisk(ctx, `packages/core/${name}`, `packages/shared/${name}`),
);

step("the agent's reply links {string}", (ctx: LinkedWorld, link: string) =>
  answer(ctx, `It is in [the file](${link}).`),
);
step("the user opens the link", async (ctx: LinkedWorld) => {
  await clickText(ctx, ctx.linkWords ?? "the file");
  await settleUi(ctx);
});
step("the user opens the link {string}", async (ctx: LinkedWorld, link: string) => {
  await answer(ctx, `It is in [the file](${link}).`);
  // Drawing the link asks the MC nothing: it is looked for once it is opened.
  expect(recorded(ctx, "searchFiles")).toEqual([]);
  await clickText(ctx, "the file");
  await settleUi(ctx);
});

/** `path` of the thread's workspace is in the viewer, its line `line` on top. */
async function expectOpen(ctx: LinkedWorld, path: string, line = 1) {
  expect(viewer(ctx)).toMatchObject({ path, message: "", top: line - 1 });
  expect(await snapshot(ctx)).toContain(
    ctx.onDisk ? `${path} line ${line}` : `the text of ${path}`,
  );
}

step("{string} opens", (ctx: LinkedWorld & ThreadsWorld, name: string) =>
  ctx.saysYes ? threadOpens(ctx, name) : expectOpen(ctx, name),
);
step("{string} opens at line {int}", expectOpen);
step("{string} in the thread's workspace opens", async (ctx: LinkedWorld, path: string) => {
  await expectOpen(ctx, path);
  expect(recorded(ctx, "readFile").map(([cwd, asked]) => [cwd, asked])).toEqual([[ROOT, path]]);
});
step("the link opens as written", async (ctx: LinkedWorld) => {
  expect(viewer(ctx)).toMatchObject({
    path: "index.ts",
    message: `failed to read file: there is no ${ROOT}/index.ts here (looked up in ${ROOT}). Several files here end in index.ts.`,
  });
  await resize(ctx, 200, 40);
  expect(await snapshot(ctx)).toContain("Several files here end in index.ts.");
});

const files = (ctx: TurnWorld) =>
  chunksOf(ctx).flatMap((part) =>
    chipFile(part) ? [{ ...chipFile(part)!, text: part.text }] : [],
  );

step("the agent's reply cites {string}", async (ctx: LinkedWorld, citation: string) => {
  onDisk(ctx, "http.ts");
  await answer(ctx, `The retry is in \`${citation}\`.`);
});
step("it is a file link labelled {string}", async (ctx: LinkedWorld, label: string) => {
  expect(files(ctx)).toEqual([{ path: "http.ts", line: 42, text: `http.ts ${label}` }]);
  expect(await snapshot(ctx)).toContain(`The retry is in http.ts ${label}.`);
});
step(
  "opening it opens {string} at line {int}",
  async (ctx: LinkedWorld, path: string, line: number) => {
    await clickText(ctx, "http.ts L");
    await settleUi(ctx);
    await expectOpen(ctx, path, line);
  },
);

step("the agent's reply has the inline code {string}", (ctx: LinkedWorld, code: string) =>
  answer(ctx, `See \`${code}\` first.`),
);
step(
  /^it is shown as (inline code|a file chip for line 12)$/,
  async (ctx: LinkedWorld, shown: string) => {
    // Its words stay as written either way.
    const [line] = linesOf(messageItem(ctx, "cite"));
    const code = line!.slice("See ".length, -" first.".length);
    expect(await snapshot(ctx)).toContain(line!);
    await clickText(ctx, code);
    await settleUi(ctx);
    if (shown === "inline code") {
      expect(files(ctx)).toEqual([]);
      expectColour((await cellOf(ctx, code)).fg, THEME.warning);
      expect(viewer(ctx)).toBeNull();
    } else {
      const path = code.replace("./", "").replace(":12", "");
      expect(files(ctx)).toEqual([{ path, line: 12, text: code }]);
      expect(viewer(ctx)).toMatchObject({ path });
    }
  },
);

step(
  "a reply links {string} on the environment {string}",
  async (ctx: LinkedWorld, path: string, machine: string) => {
    await turns(ctx);
    const shell = ctx.fake!.latestShell();
    ctx.fake!.emitShell({
      ...shell,
      projects: shell.projects.map((row) => ({ ...row, machine, machineId: machine })),
      machines: [
        { id: ENVIRONMENT_ID, label: "laptop", online: true },
        { id: machine, label: machine, online: true },
      ],
    } as typeof shell);
    ctx.onDisk = [];
    await answer(ctx, `Here is [the page after](${path}).`);
  },
);
step("the file is not there", (ctx: LinkedWorld) => {
  expect(ctx.onDisk).toEqual([]);
});
step(
  "the media says it was not found on {string} at its full path",
  async (ctx: LinkedWorld, machine: string) => {
    await clickText(ctx, "the page after");
    await settleUi(ctx);
    const message = `failed to read file: there is no ${ROOT}/shots/after.png on ${machine} (looked up in ${ROOT}).`;
    expect(viewer(ctx)).toMatchObject({ path: "shots/after.png", message });
    expect(await snapshot(ctx)).toContain(`on ${machine}`);
  },
);

const WORKTREE = ".worktrees/fix";

step(
  "the project has a gitignored nested git worktree at {string}",
  (ctx: LinkedWorld, file: string) => onDisk(ctx, file),
);
step("the thread runs in {string}", async (ctx: LinkedWorld, worktree: string) => {
  expect(worktree).toBe(WORKTREE);
  await setThread(ctx, { worktreePath: `${ROOT}/${worktree}`, branch: "fix" });
});
step(
  "the user clicks a file link to {string} in an agent reply",
  async (ctx: LinkedWorld, path: string) => {
    await answer(ctx, `It is in [the file](${path}).`);
    await clickText(ctx, "the file");
    await settleUi(ctx);
  },
);
step("{string} opens in the file preview", async (ctx: LinkedWorld, path: string) => {
  const inside = path.slice(`${WORKTREE}/`.length);
  await expectOpen(ctx, inside);
  expect(recorded(ctx, "readFile")[0]!.slice(0, 2)).toEqual([`${ROOT}/${WORKTREE}`, inside]);
});

step("a workspace contains the file {string}", (ctx: LinkedWorld, path: string) =>
  onDisk(ctx, path),
);
step("a message includes a relative Codex citation to {string}", (ctx: LinkedWorld, path: string) =>
  answer(ctx, `See :codex-file-citation{path="${path}" line_range_start="7"}.`),
);
step("the user clicks the citation", async (ctx: LinkedWorld) => {
  const [chip] = files(ctx);
  await clickText(ctx, chip!.text);
  await settleUi(ctx);
});
step(
  "the local file opens in the file viewer showing its contents instead of failing as an ordinary link",
  async (ctx: LinkedWorld) => {
    const path = ctx.onDisk![0]!.slice(ROOT.length + 1);
    expect(viewer(ctx)).toMatchObject({ path, status: "ready" });
    expect(await snapshot(ctx)).toContain(`${path} line 7`);
    expect(ctx.dispatched!.map(({ action }) => action)).not.toContain("link.open");
  },
);

step("a reply says {string}", (ctx: LinkedWorld, text: string) =>
  answer(ctx, `${text} See [example.ts](/repo/src/example.ts) and [src/a.ts](src/a.ts).`),
);
step("the reply is shown", async (ctx: LinkedWorld) => {
  await settleUi(ctx);
});
step("the prose stays, beside the usual file chip", async (ctx: LinkedWorld) => {
  // The words are the chip: what they link opens from them, and they stay in the sentence.
  expect(await snapshot(ctx)).toContain("This function validates the input.");
  expect(files(ctx)[0]).toEqual({
    path: "/repo/src/example.ts",
    line: 12,
    text: "validates the input",
  });
});
step(
  "a link labelled with a file name or path keeps the compact chip",
  async (ctx: LinkedWorld) => {
    expect(files(ctx).slice(1)).toEqual([
      { path: "/repo/src/example.ts", line: null, text: "example.ts" },
      { path: "src/a.ts", line: null, text: "src/a.ts" },
    ]);
  },
);
