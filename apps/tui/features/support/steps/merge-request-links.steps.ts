// Steps for source-control/pull-request-review.feature: links in a thread that name a file, a
// line or a commit of a GitLab merge request's changes, in the forms GitLab writes them.
import { expect } from "bun:test";
import * as NodeCrypto from "node:crypto";

import { step } from "../../steps.ts";
import { THEME } from "../../../src/theme.ts";
import { objectRows, rectOf, regionCells } from "../design.ts";
import { env } from "../environment.ts";
import { project, shell, thread } from "../fakeClient.ts";
import { hostMode, ready, scm, setDetail, settle } from "../gitWorld.ts";
import { clickText, message, recorded } from "../threadWorld.ts";
import type { World } from "../world.ts";

const CHANGES = "https://gitlab.com/acme/shop/-/merge_requests/4330/diffs";
const FILE = "src/tax/rates.ts";
const COMMIT = "8f3c2a1b9d7e6f5a4b3c2d1e0f9a8b7c6d5e4f3a";
const sha1 = (path: string) => NodeCrypto.createHash("sha1").update(path).digest("hex");

/** A file's diff: `context` rows from the two line numbers on, some of them said otherwise. */
const fileDiff = (path: string, old: number, next: number, rows: readonly string[]) =>
  [
    `diff --git a/${path} b/${path}`,
    "index 1111111..2222222 100644",
    `--- a/${path}`,
    `+++ b/${path}`,
    `@@ -${old},${rows.filter((row) => row[0] !== "+").length} +${next},${rows.filter((row) => row[0] !== "-").length} @@`,
    ...rows,
    "",
  ].join("\n");
const context = (from: number, count: number) =>
  Array.from({ length: count }, (_, i) => ` const kept${from + i} = ${from + i};`);

/** Old line 107 was removed at new line 106, and line 253 was added, below more than a screen. */
const TARGET = fileDiff(FILE, 61, 60, [
  ...context(60, 46),
  "-const removed = 107;",
  ...context(106, 147),
  "+const added = 253;",
  ...context(254, 40),
]);
const WHOLE = [
  fileDiff("src/app.ts", 1, 1, [...context(1, 30), "+const first = 1;"]),
  TARGET,
  // The same line numbers in another file: only the named one may be marked.
  fileDiff("src/zone.ts", 240, 240, [...context(240, 13), "+const other = 253;"]),
].join("");
const OF_COMMIT = fileDiff("src/commit.ts", 1, 1, ["+const committed = true;"]);

interface DiffState {
  open: boolean;
  scopeLabel: string;
  notice: string;
  files: Array<{ key: string; path: string; current: boolean }>;
}
const diffState = (ctx: World) => ctx.host!.state.get("diff") as DiffState;

/** The open thread's project is `acme/shop` on GitLab, and the MC reads its merge request. */
async function gitlabProject(ctx: World & { onGitlab?: true }): Promise<void> {
  if (ctx.onGitlab) return;
  ctx.onGitlab = true;
  scm(ctx);
  ctx.fake!.override("pullRequestDiff", async (ref) => ({
    diff: ref.commit === undefined ? WHOLE : OF_COMMIT,
    truncated: false,
    files: null,
  }));
  await ready(ctx);
  // The project here is this file's, not the one the feature's background lists.
  env(ctx).connected = true;
  ctx.fake!.emitShell(
    shell(undefined, [
      { ...project, repositoryIdentity: { canonicalKey: "gitlab.com/acme/shop" } },
    ] as never),
  );
  await settle(ctx);
}

/** Clicks the link in an answer of the agent's. */
async function follow(ctx: World, url: string): Promise<void> {
  await gitlabProject(ctx);
  setDetail(ctx, {
    ...thread(),
    messages: [message("m1", "assistant", `See [the change](${url}) for the rates.`, 1)],
  } as never);
  await settle(ctx);
  await clickText(ctx, "the change");
  // The rows of a long diff are laid out over a few frames.
  for (let i = 0; i < 4; i += 1) await settle(ctx);
}

const readsOf = (ctx: World) => recorded(ctx, "pullRequestDiff").map(([ref]) => ref);
const ASKED = { projectId: "p1", host: "gitlab.com", repository: "acme/shop", number: 4330 };

/** The review is open at the file, whose header is on screen or scrolled off above its line. */
function expectAtFile(ctx: World): void {
  expect(hostMode(ctx)).toBe("diff");
  expect(readsOf(ctx)).toEqual([ASKED]);
  expect(diffState(ctx)).toMatchObject({ open: true, scopeLabel: "!4330", notice: "" });
  expect(diffState(ctx).files.find((file) => file.current)?.path).toBe(FILE);
  // Opened here, so not handed to the clipboard as a link the terminal cannot open.
  expect(ctx.clipboard ?? []).toEqual([]);
}

/** The rows in view that carry the pointer, which is in the accent colour. */
async function markedRows(ctx: World): Promise<string[]> {
  await objectRows(ctx, "diffScroll");
  const rows = (await regionCells(ctx, rectOf(ctx, "diffScroll"))).filter((row) =>
    row.some((cell) => cell.text === "▸" && cell.span.fg.equals(THEME.accent as never)),
  );
  return rows.map((row) =>
    row
      .map((cell) => cell.text)
      .join("")
      .trim(),
  );
}

step("a project on GitLab with merge request 4330", gitlabProject);
step("line 107 was removed in a GitLab merge request", gitlabProject);

step(
  "the user opens a link to line 253 of a file in the changes of merge request 4330",
  (ctx: World) => follow(ctx, `${CHANGES}#${sha1(FILE)}_255_253`),
);

step("the review of merge request 4330 opens at that file and line", async (ctx: World) => {
  expectAtFile(ctx);
  expect(await markedRows(ctx)).toEqual([expect.stringMatching(/^253▸\+ const added = 253;/)]);
});

step("the user follows its diff link ending in {string}", (ctx: World, end: string) =>
  follow(ctx, `${CHANGES}#${sha1(FILE)}${end}`),
);

step("the review selects removed line 107", async (ctx: World) => {
  expectAtFile(ctx);
  expect(await markedRows(ctx)).toEqual([expect.stringMatching(/^107▸- const removed = 107;/)]);
});

step("the user opens a merge request link with a commit_id parameter", (ctx: World) =>
  follow(ctx, `${CHANGES}?commit_id=${COMMIT}`),
);

step("the review shows the changes of the named commit", async (ctx: World) => {
  expect(readsOf(ctx)).toEqual([{ ...ASKED, commit: COMMIT }]);
  expect(diffState(ctx)).toMatchObject({ open: true, scopeLabel: "!4330 · commit 8f3c2a1b" });
  expect(await settle(ctx)).toContain("const committed = true;");
});

step("the user follows a Rapid Diffs line link ending in {string}", (ctx: World, end: string) =>
  follow(ctx, `${CHANGES}#line_${sha1(FILE).slice(0, 9)}${end}`),
);

step("the review opens the matching file at line 253", async (ctx: World) => {
  expectAtFile(ctx);
  expect(await markedRows(ctx)).toEqual([expect.stringMatching(/^253▸\+ const added = 253;/)]);
});

step(
  /^the user opens a merge request link naming a file by (its diff-content anchor|the file query parameter)$/,
  (ctx: World, by: string) =>
    follow(
      ctx,
      by === "its diff-content anchor"
        ? `${CHANGES}#diff-content-${sha1(FILE)}`
        : `${CHANGES}?file=${encodeURIComponent(FILE)}`,
    ),
);

step("the review opens at that file's changes", async (ctx: World) => {
  expectAtFile(ctx);
  // The file's own header is the first row in view.
  expect((await objectRows(ctx, "diffScroll"))[0]).toContain(FILE);
  expect(await markedRows(ctx)).toEqual([]);
});
