// Scenarios of features/timeline that stand alone on the terminal client: a reply line
// that starts with inline triple-backtick code (markdown.feature), an edit the provider
// lists no changes for (tool-calls.feature), a file cited from a checkout the agent
// entered (scrolling-and-links.feature).
import { expect } from "bun:test";
import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

import { step } from "../../steps.ts";
import { project } from "../fakeClient.ts";
import { chooseCommand } from "../threadUi.ts";
import { plain } from "../threadWorld.ts";
import {
  addItem,
  lastOf,
  linesOf,
  setItem,
  startRun,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { pressKey, settle, snapshot } from "../world.ts";

// --- markdown.feature: a line that starts with inline triple-backtick code ----------------

/** What the MC sends in paragraph mode: the reply so far, once per paragraph it finishes. */
const PARAGRAPHS = ["```npm ci``` installs it.", "Read **https://example.com/two**.", "Three."];
const AS_READ = ["npm ci installs it.", "Read https://example.com/two.", "Three."];

type ReplyWorld = TurnWorld & { paragraphs?: string[]; replies?: string[][] };

step("response streaming is set to paragraph mode", async (ctx: ReplyWorld) => {
  await turns(ctx);
  // The MC holds a reply back to whole paragraphs; the client draws what it sends.
  ctx.paragraphs = PARAGRAPHS;
});

step(
  "an assistant streams a paragraph whose line starts with inline triple-backtick code followed by more paragraphs",
  async (ctx: ReplyWorld) => {
    await startRun(ctx, 5);
    ctx.replies = [];
    for (const count of ctx.paragraphs!.keys()) {
      const text = ctx.paragraphs!.slice(0, count + 1).join("\n\n");
      if (count === 0)
        await addItem(ctx, "assistant_message", { id: "reply", text, streaming: true });
      else await setItem(ctx, "reply", { text, streaming: true });
      const screen = await snapshot(ctx);
      const shown = replyLines(ctx);
      for (const line of shown) expect(screen).toContain(line);
      ctx.replies.push(shown);
    }
  },
);

/** The reply's own lines, without the blank ones between its paragraphs. */
const replyLines = (ctx: ReplyWorld) =>
  lastOf(ctx, "message")
    .lines.map((entry) => plain(entry.text).trim())
    .filter((text) => text !== "");

step("that line is not treated as an opening code fence", (ctx: ReplyWorld) => {
  expect(ctx.replies![0]).toEqual(AS_READ.slice(0, 1));
});

step("subsequent paragraphs continue streaming incrementally as they arrive", (ctx: ReplyWorld) => {
  expect(ctx.replies).toEqual([AS_READ.slice(0, 1), AS_READ.slice(0, 2), AS_READ]);
  // Prose, not the inside of a code block: its address is a link.
  const links = lastOf(ctx, "message")
    .lines.flatMap((entry) => entry.text.chunks as ReadonlyArray<{ link?: { url: string } }>)
    .flatMap((part) => (part.link ? [part.link.url] : []));
  expect(links).toEqual(["https://example.com/two"]);
});

// --- tool-calls.feature: an edit the provider lists no changes for ------------------------

step(
  "the provider reports a file change for {string} with an empty list of changes",
  async (ctx: TurnWorld, fileName: string) => {
    await startRun(ctx, 5);
    await addItem(ctx, "file_change", { fileName, changes: [], status: "completed" });
  },
);

// The handoff history is text the MC writes for the next agent and never sends to a
// client; the MC's own run of this scenario reads it. The client's half is the work log.
step(
  "the work log and handoff history both name {string}",
  async (ctx: TurnWorld, name: string) => {
    expect(linesOf(lastOf(ctx, "work"))).toEqual([`✎ Changed ${name} ✓  ${name}`]);
    expect(await snapshot(ctx)).toContain(name);
  },
);

// --- scrolling-and-links.feature: a citation in the checkout the agent entered -------------

const CHECKOUT = "/home/sam/elsewhere";
const PLAN = "# The plan\n";

/** `opened`: the files `$EDITOR` was given, once a scenario cites one. */
export type CiteWorld = TurnWorld & { opened?: { file: string; content: string }[] };

/** Host options for a scenario that may open a cited file, set before it boots. */
export const recordingEditor = (ctx: CiteWorld): NonNullable<CiteWorld["hostOptions"]> => ({
  env: { EDITOR: "vim" },
  runEditor: async (_command, file) => {
    const content = NodeFS.readFileSync(file, "utf8");
    ctx.opened?.push({ file: NodePath.basename(file), content });
  },
});

step(
  "the agent changed into another checkout and cited a relative file found only there",
  async (ctx: CiteWorld) => {
    ctx.opened = [];
    await turns(ctx);
    // As the MC's `projects.readFile`: a full path is read in place, and the client's
    // call answers null for a file that is not there.
    ctx.fake!.override("readFile", async (_cwd: string, path: string) =>
      path === `${CHECKOUT}/notes/plan.md` ? { contents: PLAN, truncated: false } : null,
    );
    await startRun(ctx, 5);
    await addItem(ctx, "command_execution", {
      id: "enter",
      input: `cd ${CHECKOUT} && cat notes/plan.md`,
      output: PLAN,
      exitCode: 0,
    });
    await addItem(ctx, "assistant_message", {
      id: "cite",
      text: "See [the plan](notes/plan.md).",
      streaming: false,
    });
    const { projects } = ctx.fake!.latestShell();
    expect(projects.map((entry) => entry.workspaceRoot)).not.toContain(CHECKOUT);
  },
);

/** "the user follows the citation" (timeline-links.steps.ts) when the reply cites a file. */
export async function followFile(ctx: CiteWorld) {
  await chooseCommand(ctx, "Open a file reference in $EDITOR…");
  await pressKey(ctx, "Enter");
  await settle(ctx);
}

step(
  "the file opens from that checkout even if it is not registered as a project",
  (ctx: CiteWorld) => {
    expect(ctx.opened).toEqual([{ file: "plan.md", content: PLAN }]);
    // The thread's own copy is asked for first, and both of the thread's workspace: that
    // names its machine, where another one may list a project at the checkout's path.
    const asked = ctx.fake!.calls.filter((call) => call.method === "readFile");
    expect(asked.map((call) => call.args)).toEqual([
      [project.workspaceRoot, "notes/plan.md"],
      [project.workspaceRoot, `${CHECKOUT}/notes/plan.md`],
    ]);
  },
);
