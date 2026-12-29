// Steps for source-control/review-diffs.feature: one commit of the checkout in the diff viewer,
// picked from the branch or opened from a link in the thread. What a link is of, and why a
// commit cannot be shown, is the MC's to say; these play its answers back.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import {
  answer,
  CHECKOUT,
  commit,
  commitThread,
  ctrlClick,
  diffState,
  newFile,
  pick,
  select,
} from "../commitsWorld.ts";
import { objectRows } from "../design.ts";
import { hostMode, settle, statusText } from "../gitWorld.ts";
import { chooseCommand } from "../threadUi.ts";
import { clickText, recorded } from "../threadWorld.ts";
import { pressKey, type World } from "../world.ts";

interface CommitWorld extends World {
  link?: string;
}

const title = async (ctx: World) => (await objectRows(ctx, "diffTitle")).join("");

step(
  "{string} has {int} commits on top of {string}",
  async (ctx: World, branch: string, count: number, base: string) => {
    expect([branch, base]).toEqual(["feature/tax", "main"]);
    await commitThread(ctx);
    // Newest first, as the MC lists them.
    ctx.fake!.server.branchCommits = Array.from({ length: count }, (_, i) => count - i).map((n) =>
      commit(`${n}c0ffee${n}`, `Step ${n}`, newFile(`src/step${n}.ts`, `export const n = ${n};`)),
    );
  },
);

step("the user picks the second of those commits in the diff", async (ctx: World) => {
  await chooseCommand(ctx, "Review one commit…");
  await settle(ctx);
  // The other diffs are a step away too: a way back from a commit.
  expect(select(ctx).options.map((option) => option.label)).toEqual([
    "Uncommitted changes…",
    "Changes against a base…",
    "3c0ffee3 Step 3",
    "2c0ffee2 Step 2",
    "1c0ffee1 Step 1",
  ]);
  await pick(ctx, "Step 2");
  await pick(ctx, "Every change");
});

step("the diff shows only the changes that commit made", async (ctx: World) => {
  expect(recorded(ctx, "commitDiff")).toEqual([
    [CHECKOUT, "2c0ffee2".padEnd(40, "0"), false, "p1"],
  ]);
  expect(hostMode(ctx)).toBe("diff");
  expect(diffState(ctx).files.map((file) => file.path)).toEqual(["src/step2.ts"]);
  const rows = (await objectRows(ctx, "diffViewer")).join("\n");
  expect(rows).toContain("export const n = 2;");
  expect(rows).not.toMatch(/step[13]/);
});

step("the commit's hash is shown in the diff's header", async (ctx: World) => {
  expect(await title(ctx)).toContain("commit 2c0ffee2 · Step 2");
});

// --- Links -------------------------------------------------------------------------------------

/** How each host writes a commit's address, and the repository's key as the MC has it. */
const HOSTS: Readonly<Record<string, readonly [url: string, repository: string]>> = {
  GitHub: ["https://github.com/acme/shop/commit/", "github.com/acme/shop"],
  GitLab: ["https://gitlab.com/acme/shop/-/commit/", "gitlab.com/acme/shop"],
  "Forgejo or Gitea": ["https://codeberg.org/acme/shop/commit/", "codeberg.org/acme/shop"],
  GitCafe: ["https://gitcafe.com/acme/shop/commit/", "gitcafe.com/acme/shop"],
  "Bitbucket Cloud": ["https://bitbucket.org/acme/shop/commits/", "bitbucket.org/acme/shop"],
  "Azure DevOps": [
    "https://dev.azure.com/acme/web/_git/shop/commit/",
    "dev.azure.com/acme/web/_git/shop",
  ],
};
const linkOn = (host: string, hash: string) => {
  const [url, repository] = HOSTS[host]!;
  return { url: `${url}${hash}`, link: { sha: hash, remote: "origin", repository } };
};
const lookups = (ctx: World) => recorded(ctx, "commitLink");

step(
  /^the thread's checkout has the commit "([^"]*)" and its remote is on (.+)$/,
  async (ctx: World, hash: string, host: string) => {
    await commitThread(ctx);
    ctx.fake!.server.branchCommits = [
      commit(hash, "Round the tax", newFile("src/tax.ts", "export const rounded = true;")),
    ];
    const { url, link } = linkOn(host, hash);
    ctx.fake!.server.commitLinks.set(url, link as never);
  },
);

step(
  /^the user clicks an? (.+) link to commit "([^"]*)" of that repository$/,
  async (ctx: CommitWorld, host: string, hash: string) => {
    ctx.link = linkOn(host, hash).url;
    await answer(ctx, `Fixed in [the commit](${ctx.link}) just now.`);
    // Only the link's own words are the link.
    await clickText(ctx, "just now");
    expect(lookups(ctx)).toEqual([]);
    await clickText(ctx, "the commit");
    await settle(ctx);
  },
);

step("the diff shows commit {string}", async (ctx: CommitWorld, hash: string) => {
  expect(lookups(ctx)).toEqual([[CHECKOUT, ctx.link, "p1"]]);
  expect(hostMode(ctx)).toBe("diff");
  expect(await title(ctx)).toContain(`commit ${hash}`);
  expect((await objectRows(ctx, "diffViewer")).join("\n")).toContain(
    "export const rounded = true;",
  );
  expect(ctx.clipboard ?? []).toEqual([]);
});

step("the user clicks the link with a modifier held", async (ctx: CommitWorld) => {
  await pressKey(ctx, "Esc");
  expect(diffState(ctx).open).toBe(false);
  await ctrlClick(ctx, "the commit");
});

// A terminal client cannot open a browser on the user's machine: it copies the link for one.
step("the link opens in the browser instead", (ctx: CommitWorld) => {
  expect(ctx.clipboard).toEqual([ctx.link!]);
  expect(statusText(ctx)).toBe("Link copied: open it in your browser.");
  expect(diffState(ctx).open).toBe(false);
  expect(lookups(ctx)).toHaveLength(1);
});

step(
  "the thread's checkout does not have the commit a link points at",
  async (ctx: CommitWorld) => {
    await commitThread(ctx);
    const { url, link } = linkOn("GitHub", "a1b2c3d");
    ctx.link = url;
    ctx.fake!.server.commitLinks.set(url, link as never);
  },
);

step("the user clicks the link", async (ctx: CommitWorld) => {
  await answer(ctx, `Fixed in [the commit](${ctx.link}).`);
  await clickText(ctx, "the commit");
  await settle(ctx);
});

step("it opens the way links are set to open", (ctx: CommitWorld) => {
  expect(recorded(ctx, "commitDiff")).toEqual([[CHECKOUT, "a1b2c3d", false, "p1"]]);
  expect(diffState(ctx).open).toBe(false);
  expect(ctx.clipboard).toEqual([ctx.link!]);
  // With the MC's own words for why it is not shown here.
  expect(statusText(ctx)).toBe(
    "This checkout does not have the commit a1b2c3d. Link copied: open it in your browser.",
  );
});

step(
  "a pull request's commit opens in that pull request's review instead",
  async (ctx: CommitWorld) => {
    const url = "https://github.com/acme/shop/pull/42/commits/a1b2c3d";
    const { link } = linkOn("GitHub", "a1b2c3d");
    ctx.fake!.server.commitLinks.set(url, { ...link, pullRequestNumber: 42 } as never);
    ctx.fake!.override("pullRequestDiff", async () => ({
      diff: newFile("src/tax.ts", "export const reviewed = true;"),
      truncated: false,
      files: null,
    }));
    await answer(ctx, `See [its change](${url}).`);
    await clickText(ctx, "its change");
    await settle(ctx);
    expect(recorded(ctx, "pullRequestDiff")).toEqual([
      [
        {
          projectId: "p1",
          host: "github.com",
          repository: "acme/shop",
          number: 42,
          commit: "a1b2c3d",
        },
      ],
    ]);
    expect(await title(ctx)).toContain("#42 · commit a1b2c3d");
    expect((await objectRows(ctx, "diffViewer")).join("\n")).toContain("reviewed = true;");
    // Neither read from the checkout nor handed to the browser.
    expect(recorded(ctx, "commitDiff")).toHaveLength(1);
    expect(ctx.clipboard).toEqual([ctx.link!]);
  },
);
