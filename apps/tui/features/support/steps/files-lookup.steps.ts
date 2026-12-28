// Finding a file by its exact path and by an alias's own name (files/search.feature). What the
// MC finds is its own; here is what the terminal client does with the paths it answers with.
import { expect } from "bun:test";
import type { ProjectEntry } from "@hal-c2/contracts";

import type { TuiFilesState } from "../../../src/host/filesState.ts";
import { step } from "../../steps.ts";
import { clickText, recorded } from "../threadWorld.ts";
import { addItem, startRun, turns, type TurnWorld } from "../turnWorld.ts";
import { pasteText, pressKey, settle, snapshot, typeText } from "../world.ts";

interface LookupWorld extends TurnWorld {
  path?: string;
}

interface Menu {
  readonly open: boolean;
  readonly options: ReadonlyArray<{ readonly label: string }>;
}
const menu = (ctx: TurnWorld) => ctx.host!.state.get("select") as Menu;
const draft = (ctx: TurnWorld) => (ctx.host!.state.get("composer") as { text: string }).text;

// --- A newline in a folder's name ------------------------------------------------------------

step("an ignored nested worktree has a newline in its directory name", async (ctx: LookupWorld) => {
  const path = (ctx.path = "worktrees/fix\nlogin/src/cart.ts");
  await turns(ctx);
  // An ignored file is found by its whole path only, as the MC does.
  ctx.fake!.override("searchEntries", async (_cwd, query) => {
    const found = query === path ? path : query === "" ? "README.md" : null;
    return found === null ? [] : [{ path: found, kind: "file" } as ProjectEntry];
  });
  ctx.fake!.override("readFile", async (_cwd, asked) =>
    asked === path ? { contents: "export const cart = [];\n", truncated: false, path } : null,
  );
});

step("the user looks up a file by its exact project path", async (ctx: LookupWorld) => {
  await typeText(ctx, "@");
  await settle(ctx);
  await pasteText(ctx, ctx.path!);
});

step("the file can be attached or opened from a thread link", async (ctx: LookupWorld) => {
  // The name is on one line, its newline shown for what it is.
  expect(menu(ctx).options.map(({ label }) => label)).toEqual(["worktrees/fix␊login/src/cart.ts"]);
  expect(await snapshot(ctx)).toContain("▸ worktrees/fix␊login/src/cart.ts");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(draft(ctx)).toBe(`@${ctx.path} `);
  expect(await snapshot(ctx)).toContain("× @worktrees/fix␊login/src/");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  const link = "[cart.ts](worktrees/fix%0Alogin/src/cart.ts)";
  expect(recorded(ctx, "sendReply").map((args) => args[1])).toEqual([link]);
  // The agent links the same file.
  await startRun(ctx, 5);
  const text = `Look in [the file](${link.slice(link.indexOf("(") + 1, -1)}).`;
  await addItem(ctx, "assistant_message", { id: "cite", text, streaming: false });
  await settle(ctx);
  await clickText(ctx, "the file");
  await settle(ctx);
  const { viewer } = ctx.host!.state.get("files") as TuiFilesState;
  expect(viewer).toMatchObject({ path: ctx.path!, status: "ready", readOnly: null });
  const screen = await snapshot(ctx);
  expect(screen).toContain("shop · worktrees/fix␊login/src/");
  expect(screen).toContain("export const cart = [];");
});

// --- Symbolic links ---------------------------------------------------------------------------

const ALIASES: ReadonlyArray<ProjectEntry> = [
  { path: "docs/link.md", kind: "file" },
  { path: "link-src", kind: "directory" },
  { path: "link-secret.env", kind: "file", ignored: true },
];

step(
  "the project has file and directory aliases matching {string} and an ignored alias",
  async (ctx: LookupWorld, needle: string) => {
    expect(ALIASES.every(({ path }) => path.includes(needle))).toBe(true);
    await turns(ctx);
    ctx.fake!.override("searchEntries", async (_cwd, query) =>
      ALIASES.filter(({ path }) => path.includes(query)),
    );
  },
);

step(
  "the user searches for {string} in Files or with @",
  async (ctx: LookupWorld, needle: string) => {
    await typeText(ctx, "@");
    await settle(ctx);
    await typeText(ctx, needle);
    await settle(ctx);
  },
);

step("each visible alias appears once with its target's kind", async (ctx: LookupWorld) => {
  // A folder ends in its slash, a file does not, and the ignored one is not offered.
  expect(menu(ctx).options.map(({ label }) => label)).toEqual(["docs/link.md", "link-src/"]);
  const screen = await snapshot(ctx);
  expect(screen).toContain("docs/link.md");
  expect(screen).toContain("link-src/");
  expect(screen).not.toContain("link-secret.env");
});

step("the search does not descend through directory aliases", (ctx: LookupWorld) => {
  // Descending is the MC's: one search is all that is asked, and nothing is listed here.
  expect(recorded(ctx, "searchEntries").at(-1)!.slice(1)).toEqual(["link", 80]);
  expect(recorded(ctx, "listEntries")).toEqual([]);
});
