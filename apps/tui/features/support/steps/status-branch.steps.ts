// What the MC's git status says about the branch, as the source-control panel shows it
// (source-control/status-and-changes.feature). The MC works out the branch and its pull
// request; the terminal shows what the status stream carries.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { focusPanel, gitState, PR_URL, setCheckout, vcsStatus } from "../gitWorld.ts";
import { snapshot, type World } from "../world.ts";

step("the user checks status on branch {string}", async (ctx: World, branch: string) => {
  // HEAD is attached: the MC reports the branch's name, whatever characters it starts with.
  setCheckout(ctx, vcsStatus({ refName: branch }));
  await focusPanel(ctx);
});

step("the branch is shown as {string} with HEAD attached", async (ctx: World, branch: string) => {
  const screen = await snapshot(ctx);
  expect(gitState(ctx).branch).toBe(branch);
  expect(gitState(ctx).branchText).toBe(branch);
  expect(screen).toContain(`on ${branch}`);
  expect(screen).not.toContain("(detached)");
});

step("origin lists a GitHub URL followed by a GitLab mirror", (ctx: World) => {
  // The MC looked the branch up on the fetch host (GitHub) and found its pull request.
  setCheckout(
    ctx,
    vcsStatus({
      pr: {
        number: 42,
        title: "Add tax to the cart",
        url: PR_URL,
        baseRef: "main",
        headRef: "feature/tax",
        state: "open",
      },
    }),
  );
});

step("the user checks the current branch", async (ctx: World) => {
  await focusPanel(ctx);
});

step("the branch still shows its GitHub pull request", async (ctx: World) => {
  const screen = await snapshot(ctx);
  expect(gitState(ctx).prUrl).toBe(PR_URL);
  expect(gitState(ctx).prLabel).toBe("◰ PR #42 ");
  expect(screen).toContain("PR #42");
  expect(screen).toContain("open");
});
