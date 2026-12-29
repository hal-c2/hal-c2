import { afterEach, describe, expect, it } from "bun:test";
import { ReviewCommitUnavailableError } from "@hal-c2/contracts";

import {
  answer,
  commit,
  commitThread,
  diffState,
  newFile,
  pick,
  select,
} from "../../features/support/commitsWorld.ts";
import { hostMode, settle, statusText } from "../../features/support/gitWorld.ts";
import { palette } from "../../features/support/threadUi.ts";
import { clickText, recorded } from "../../features/support/threadWorld.ts";
import { pressKey, snapshot, type World } from "../../features/support/world.ts";

const worlds: World[] = [];
afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.splice(0).toReversed()) await cleanup();
});

const ONE = "https://github.com/acme/shop/commit/a1b2c3d";
const TWO = "https://github.com/acme/shop/commit/b2c3d4e";
const link = (sha: string) =>
  ({ sha, remote: "origin", repository: "github.com/acme/shop" }) as never;

/** Has the MC say whether it can show a commit. */
const say = new Map<World, (able: boolean) => void>();

async function open(able = true): Promise<World> {
  const ctx: World = { tags: [], cleanups: [] };
  worlds.push(ctx);
  say.set(ctx, await commitThread(ctx, able));
  const { server } = ctx.fake!;
  server.branchCommits = [
    commit("a1b2c3d", "Round the tax", newFile("src/tax.ts", "rounded")),
    commit("b2c3d4e", "Add the cart", newFile("src/cart.ts", "cart")),
  ];
  server.commitLinks.set(ONE, link("a1b2c3d")).set(TWO, link("b2c3d4e"));
  server.reviewDiffs.set("working-tree:all", newFile("src/draft.ts", "draft"));
  return ctx;
}

const press = async (ctx: World, key: string) => {
  await pressKey(ctx, key);
  await settle(ctx);
};
const openCommit = async (ctx: World) => {
  await answer(ctx, `See [the commit](${ONE}).`);
  await clickText(ctx, "the commit");
  await settle(ctx);
  expect(diffState(ctx).title).toContain("commit a1b2c3d0 · Round the tax");
};

describe("one commit in the diff viewer", () => {
  it("leaves to the uncommitted changes, or stays, from the keyboard", async () => {
    const ctx = await open();
    await openCommit(ctx);
    expect(diffState(ctx).header).toContain("h commits");

    await press(ctx, "h");
    expect(select(ctx).options[select(ctx).index]!.label).toBe("a1b2c3d0 Round the tax");
    await press(ctx, "Esc");
    expect(hostMode(ctx)).toBe("diff");
    expect(diffState(ctx).title).toContain("a1b2c3d0");

    await press(ctx, "h");
    await pick(ctx, "Uncommitted changes");
    await press(ctx, "Esc");
    // A choice left halfway goes back to the diff too, not to a prompt behind it.
    expect(hostMode(ctx)).toBe("diff");
    await press(ctx, "h");
    await pick(ctx, "Uncommitted changes");
    await pick(ctx, "Every change");
    expect(diffState(ctx).title).toBe("diff · uncommitted");
    expect(diffState(ctx).files.map(({ path }) => path)).toEqual(["src/draft.ts"]);

    await press(ctx, "h");
    await pick(ctx, "Changes against a base");
    expect(select(ctx).title).toBe("compare against");
  });

  it("names its key for as long as the MC can show a commit", async () => {
    const ctx = await open();
    await openCommit(ctx);
    say.get(ctx)!(false);
    await settle(ctx);
    expect(diffState(ctx).header).not.toContain("h commits");
    say.get(ctx)!(true);
    await settle(ctx);
    expect(diffState(ctx).header).toContain("h commits");
  });

  it("leaves whitespace out when asked, and is read again on reload", async () => {
    const ctx = await open();
    await openCommit(ctx);
    // Opened with what was read to know that it can be.
    expect(recorded(ctx, "commitDiff")).toHaveLength(1);
    await press(ctx, "r");
    expect(recorded(ctx, "commitDiff")).toHaveLength(2);

    await press(ctx, "h");
    await pick(ctx, "Add the cart");
    await pick(ctx, "Ignore whitespace");
    expect(recorded(ctx, "commitDiff").at(-1)!.slice(1, 3)).toEqual([
      "b2c3d4e".padEnd(40, "0"),
      true,
    ]);
    expect(diffState(ctx).title).toBe("diff · commit b2c3d4e0 · Add the cart · no whitespace");
  });

  it("takes notes on its lines, which name the commit", async () => {
    const ctx = await open();
    await openCommit(ctx);
    ctx.host!.dispatch("context.diffNote");
    await settle(ctx);
    await pick(ctx, "+rounded");
    ctx.host!.dispatch("ask.submit", { text: "Why?" });
    await settle(ctx);
    expect(statusText(ctx)).toBe("Note on src/tax.ts line 1 added to the prompt.");
    const { contexts } = ctx.host!.state.get("composer") as { contexts: unknown[] };
    expect(contexts).toHaveLength(1);
  });

  it("says in the MC's words why a picked commit is not shown", async () => {
    const ctx = await open();
    const detail = "The clone ends at a1b2c3d, so its changes are not known.";
    const refusal = new ReviewCommitUnavailableError({
      operation: "review.getCommitDiff",
      cwd: "/workspace/shop",
      reason: "parent-missing",
      detail,
    });
    ctx.fake!.server.branchCommits = [commit("a1b2c3d", "Round the tax", refusal)];
    ctx.host!.dispatch("repo.reviewCommit");
    await settle(ctx);
    await pick(ctx, "Round the tax");
    await pick(ctx, "Every change");
    expect(diffState(ctx).message).toBe(`failed to load diff: ${detail}`);
  });
});

describe("commit links", () => {
  it("open the one that was clicked, and are listed for the keyboard", async () => {
    const ctx = await open();
    await answer(ctx, `Both [first](${ONE}) and [second](${TWO}) are in.`);
    await clickText(ctx, "second");
    await settle(ctx);
    expect(diffState(ctx).title).toContain("b2c3d4e0");
    await press(ctx, "Esc");

    ctx.host!.dispatch("reach.timeline");
    await settle(ctx);
    const labels = select(ctx).options.map(({ label }) => label);
    expect(labels.filter((label) => label.includes("http"))).toEqual([
      `Open ${ONE}`,
      `Open in the browser: ${ONE}`,
      `Open ${TWO}`,
      `Open in the browser: ${TWO}`,
    ]);
    await pick(ctx, `Open in the browser: ${ONE}`);
    expect(ctx.clipboard).toEqual([ONE]);
    expect(diffState(ctx).open).toBe(false);
  });

  it("open from a table wider than the pane, and all of them are listed", async () => {
    const ctx = await open();
    const cells = (cell: string) => Array<string>(16).fill(cell).join(" | ");
    await answer(
      ctx,
      `| Commit | ${cells("column")} | Next |\n| ${cells("---")} | --- | --- |\n| [first](${ONE}) | ${cells("value")} | [second](${TWO}) |`,
    );
    expect(await snapshot(ctx)).toContain("⇥ ");
    ctx.host!.dispatch("reach.timeline");
    await settle(ctx);
    // The second is past the pane's edge, and only the mouse has to pan to it.
    const labels = select(ctx).options.map(({ label }) => label);
    expect(labels).toContain(`Open ${ONE}`);
    expect(labels).toContain(`Open ${TWO}`);
    await press(ctx, "Esc");
    await clickText(ctx, "first");
    await settle(ctx);
    expect(diffState(ctx).title).toContain("a1b2c3d0");
  });

  it("are the terminal's alone with an MC that cannot show a commit", async () => {
    const ctx = await open(false);
    await answer(ctx, `See [the commit](${ONE}).`);
    await clickText(ctx, "the commit");
    await settle(ctx);
    expect(recorded(ctx, "commitLink")).toEqual([]);
    expect(ctx.clipboard ?? []).toEqual([]);
    expect(diffState(ctx).open).toBe(false);
    expect(diffState(ctx).header).not.toContain("commits");
    await press(ctx, "Ctrl+K");
    const titles = palette(ctx).commands.map(({ title }) => title);
    expect(titles).toContain("Review uncommitted changes…");
    expect(titles).not.toContain("Review one commit…");
  });

  it("open once the MC says that it can show a commit", async () => {
    const ctx = await open(false);
    await answer(ctx, `See [the commit](${ONE}).`);
    say.get(ctx)!(true);
    await settle(ctx);
    await clickText(ctx, "the commit");
    await settle(ctx);
    expect(diffState(ctx).title).toContain("a1b2c3d0");
  });
});
