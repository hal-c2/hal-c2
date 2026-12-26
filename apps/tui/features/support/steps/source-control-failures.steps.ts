// Steps for the source-control scenarios whose terminal half is what the client
// sends and what it shows of the MC's answer: a commit with the user's own message,
// failures the MC words, and a diff that writes its blank context lines empty.
// The MC half of each is proved by the MC's own steps.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import {
  focusPanel,
  scm,
  serverResult,
  setCheckout,
  settle,
  statusText,
  vcsStatus,
} from "../gitWorld.ts";
import type { World } from "../world.ts";

// --- a commit that needs no readable diff ---

// The client sends the user's message and nothing else: the writer is never asked, so a
// file git cannot convert to text never gets in the way.
step("a git text converter configured for {string} fails", (ctx: World) => {
  ctx.fake!.setGitOutcome({
    kind: "succeed",
    result: serverResult("commit", { subject: "Add tax to the cart" }),
  });
});

// --- failures the MC words ---

/**
 * What the user can read of the failure: the panel's log with each wrapped row joined
 * (the status line below it clips the same reason to one row).
 */
export async function failureText(ctx: World): Promise<string> {
  await settle(ctx);
  expect(statusText(ctx)).toContain("Git failed");
  await focusPanel(ctx);
  const screen = await settle(ctx);
  const rows = screen
    .split("\n")
    .map((row) => row.replace(/^.*?││\s?/, "").replace(/\s*│\s*$/, ""));
  const from = rows.findIndex((row) => row.includes("failed:"));
  expect(from).toBeGreaterThanOrEqual(0);
  const to = rows.findIndex((row, index) => index > from && row.trim().startsWith("x dismiss"));
  return rows.slice(from, to).join(" ").replace(/\s+/g, " ");
}

const FAILURES = {
  "git reports the push of {string} as rejected by the remote (a declining hook)":
    "The remote rejected the push. Push this branch from a terminal to see the server's message.",
  "git reports the push of {string} as rejected as not a fast-forward":
    "The remote has commits this branch doesn't have. Pull or rebase, then push again.",
} as const;

for (const [pattern, message] of Object.entries(FAILURES)) {
  step(pattern, (ctx: World) => {
    setCheckout(ctx, vcsStatus({ aheadCount: 1 }));
    ctx.fake!.setGitOutcome({ kind: "fail", message });
  });
}

step("the failure says {string}", async (ctx: World, message: string) => {
  expect(await failureText(ctx)).toContain(message);
});

step("the failure quotes none of the remote's output", async (ctx: World) => {
  const text = await failureText(ctx);
  expect(text).not.toContain("[rejected]");
  expect(text).not.toContain("remote:");
});

step("the checkout is on a detached HEAD", (ctx: World) => {
  setCheckout(ctx, vcsStatus({ refName: null, hasUpstream: false }));
  ctx.fake!.setGitOutcome({
    kind: "fail",
    message: "Cannot create a pull request from detached HEAD.",
  });
});

step("the action fails with {string}", async (ctx: World, message: string) => {
  expect(await failureText(ctx)).toContain(message);
});

// --- blank context lines ---

step("the user set git to suppress blank context lines in the project", () => {});

step(
  "turn {int} changed a line of {string} that follows a blank line",
  (ctx: World, turn: number, path: string) => {
    const state = scm(ctx);
    // diff.suppressBlankEmpty: the blank context line is an empty row, not " ".
    const text = [
      `diff --git a/${path} b/${path}`,
      "index 1111111..2222222 100644",
      `--- a/${path}`,
      `+++ b/${path}`,
      "@@ -1,4 +1,4 @@",
      " const first = 1;",
      "",
      "-const tax = 0;",
      "+const tax = rate;",
      " const last = 2;",
      "",
    ].join("\n");
    state.diffs.set(String(turn), text);
  },
);

step(
  "the blank line is shown as context and the changed line keeps its line number",
  async (ctx: World) => {
    const screen = await settle(ctx);
    const rows = screen.split("\n");
    const changed = rows.find((row) => row.includes("const tax = rate;"));
    const context = rows.find((row) => row.includes("const last = 2;"));
    expect(changed).toBeDefined();
    // The old line 3 became new line 3; the last line follows it as line 4.
    expect(changed).toMatch(/\b3\b/);
    expect(context).toMatch(/\b4\b/);
  },
);
