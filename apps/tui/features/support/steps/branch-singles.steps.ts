// Steps for branches and sync status changed outside the client: by a command in a terminal,
// or by an agent. The MC reads the repository (its own steps prove what it finds); the client
// must ask it again and show the newest answer, not one it kept.
import { expect } from "bun:test";
import type { VcsStatusStreamEvent } from "@hal-c2/contracts";

import { vcsStatusFold } from "../../../src/gitActions.logic.ts";
import { step } from "../../steps.ts";
import { sectionState } from "../settingsWorld.ts";
import {
  focusPanel,
  gitState,
  PR_URL,
  ready,
  scm,
  setCheckout,
  settle,
  statusText,
  vcsStatus,
} from "../gitWorld.ts";
import { pressKey, type World } from "../world.ts";
import { settleRun, type TurnWorld } from "../turnWorld.ts";
import { select } from "./controls.steps.ts";
import { command, pick } from "./slice-repository.steps.ts";

const SWITCH = "Switch or create a branch…";
const WHERE = "/workspace/shop";

/** The branches the MC finds, `current` checked out, until told otherwise. */
function repository(ctx: World, branches: readonly string[], current: string): void {
  ctx.fake!.override(
    "listRefs",
    async () =>
      ({
        refs: branches.map((name) => ({
          name,
          current: name === current,
          isDefault: name === "main",
          worktreePath: null,
        })),
        isRepo: true,
        hasPrimaryRemote: true,
        nextCursor: null,
        totalCount: branches.length,
      }) as never,
  );
}

/** The branch menu's names with what each says of itself. */
const listed = (ctx: World) =>
  Object.fromEntries(select(ctx).options.map((option) => [option.label, option.description]));

step("the user opened the branch list of {string} a moment ago", async (ctx: World) => {
  setCheckout(ctx, vcsStatus());
  await ready(ctx);
  repository(ctx, ["main", "feature/old", "feature/tax"], "feature/tax");
  await command(ctx, SWITCH);
  expect(Object.keys(listed(ctx))).toContain("feature/old");
  await pressKey(ctx, "Esc");
  await settle(ctx);
  expect(select(ctx).open).toBe(false);
});

step('the user ran "git branch round-1 && git branch -D feature/old" in a terminal', (ctx: World) =>
  repository(ctx, ["main", "feature/tax", "round-1"], "feature/tax"),
);

step("the user opens the branch list again", (ctx: World) => command(ctx, SWITCH));

// `"round-1" is listed` is threads.steps.ts: it reads the open picker when there is one.

// Of the list in view: the open picker's, or a settings page's.
step("{string} is not", async (ctx: World, name: string) => {
  const page = sectionState(ctx);
  expect((page.open ? page.rows : select(ctx).options).length).toBeGreaterThan(1);
  expect(await settle(ctx)).not.toContain(name);
});

step("the thread last showed main but the shell switched to topic", async (ctx: World) => {
  // The status the thread holds is from before the shell's checkout.
  setCheckout(ctx, vcsStatus({ refName: "main", isDefaultRef: true }));
  await ready(ctx);
  expect(gitState(ctx).branch).toBe("main");
  repository(ctx, ["main", "topic"], "topic");
  ctx.fake!.override("switchRef", async (_cwd, branch) => {
    repository(ctx, ["main", "topic"], branch);
    ctx.fake!.setVcsStatus(vcsStatus({ refName: branch, isDefaultRef: branch === "main" }));
    return undefined as never;
  });
});

step("the user chooses main in the thread", async (ctx: World) => {
  await command(ctx, SWITCH);
  expect(listed(ctx)).toMatchObject({ topic: "current", main: "local branch" });
  await pick(ctx, "main");
});

step("the checkout returns to main", async (ctx: World) => {
  const asked = ctx.fake!.calls.filter((call) => call.method === "switchRef");
  expect(asked.map((call) => call.args.slice(0, 2))).toEqual([[WHERE, "main"]]);
  expect(statusText(ctx)).toBe("Switched to main.");
  expect(gitState(ctx).branch).toBe("main");
  await command(ctx, SWITCH);
  expect(listed(ctx)).toMatchObject({ main: "current", topic: "local branch" });
});

// --- sync status after an agent's merge ---

interface StatusWorld extends World {
  /** The MC's status stream, folded as the connection folds it. */
  report?: (event: VcsStatusStreamEvent) => void;
}

const { hasUpstream: _u, aheadCount: _a, behindCount: _b, pr: _p, ...LOCAL } = vcsStatus();
const remote = (aheadCount: number, behindCount: number, pr: unknown = null) =>
  ({ hasUpstream: true, aheadCount, behindCount, pr }) as never;

step(
  "an agent merged the upstream branch and an older pull request lookup is pending",
  async (ctx: StatusWorld) => {
    scm(ctx);
    const fold = vcsStatusFold();
    ctx.report = (event) => ctx.fake!.setVcsStatus(fold(event));
    // From before the merge; the pull request is still being looked up.
    ctx.report({ _tag: "snapshot", local: LOCAL as never, remote: remote(1, 1) });
    await focusPanel(ctx);
    expect(await settle(ctx)).toContain("↑1 ↓1 upstream");
  },
);

step("the turn ends", (ctx: StatusWorld & TurnWorld) => {
  // A scenario about a turn's calls (timeline-tool-calls.steps.ts) has no checkout to report.
  if (!ctx.report) return settleRun(ctx, "completed", 30);
  // The turn left the tree clean; the counts are sent without waiting for the forge.
  ctx.report!({ _tag: "localUpdated", local: LOCAL as never });
  ctx.report!({ _tag: "remoteUpdated", remote: remote(2, 0) });
});

step("the latest local ahead and behind counts appear immediately", async (ctx: StatusWorld) => {
  const screen = await settle(ctx);
  expect(screen).toContain("↑2 upstream");
  expect(screen).not.toContain("↓1");
  expect(gitState(ctx).prUrl).toBeNull();
});

step("the late lookup cannot replace them with stale counts", async (ctx: StatusWorld) => {
  // The lookup's answer brings the pull request, with the counts as they are now.
  const pr = {
    number: 42,
    title: "Add tax to the cart",
    url: PR_URL,
    baseRef: "main",
    headRef: "feature/tax",
    state: "open",
  };
  ctx.report!({ _tag: "remoteUpdated", remote: remote(2, 0, pr) });
  const screen = await settle(ctx);
  expect(screen).toContain("PR #42");
  expect(screen).toContain("↑2 upstream");
  expect(screen).not.toContain("↓1");
});
