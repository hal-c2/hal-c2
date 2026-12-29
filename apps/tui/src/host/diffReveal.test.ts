// A link's place in the diff viewer (DiffViewer.qml), through the real host: the search for it
// waits for the rows to be laid out, and ends with the diff it was for.
import { afterEach, describe, expect, it } from "bun:test";

import { project, shell } from "../../features/support/fakeClient.ts";
import { scm } from "../../features/support/gitWorld.ts";
import { boot, findObject, type World } from "../../features/support/world.ts";

/** Runs what is due one turn at a time, so work that asks for itself again stays countable. */
class Turns {
  #next = 1;
  #due = new Map<number, () => void>();
  setTimeout(run: () => void, ms: number) {
    // A longer wait (a clock, a blink) is not this test's.
    if (ms <= 0) this.#due.set(this.#next, run);
    return this.#next++;
  }
  clearTimeout(id: unknown) {
    this.#due.delete(id as number);
  }
  setInterval() {
    return this.#next++;
  }
  clearInterval() {}
  get pending() {
    return this.#due.size;
  }
  turn() {
    const due = [...this.#due.values()];
    this.#due.clear();
    for (const run of due) run();
  }
}

const FILE = "src/rates.ts";
const added = (path: string, count: number) =>
  [
    `diff --git a/${path} b/${path}`,
    "new file mode 100644",
    "--- /dev/null",
    `+++ b/${path}`,
    `@@ -0,0 +1,${count} @@`,
    ...Array.from({ length: count }, (_, i) => `+${path} line ${i + 1}`),
    "",
  ].join("\n");
const CHANGES = added("src/app.ts", 60) + added(FILE, 60);

const worlds: World[] = [];
afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.splice(0).toReversed()) await cleanup();
});

/** The shell with a thread open, whose own changes hold the merge request's file too. */
async function open() {
  const turns = new Turns();
  const ctx: World = { tags: [], cleanups: [], qml: { scheduler: turns } };
  worlds.push(ctx);
  scm(ctx).diffs.set("all", CHANGES);
  const answers: Array<() => Promise<string>> = [];
  ctx.fake!.override("pullRequestDiff", async () => ({
    diff: await (answers.shift()?.() ?? CHANGES),
    truncated: false,
    files: null,
  }));
  const app = await boot(ctx);
  const landed = async () => {
    for (let i = 0; i < 3; i += 1) await new Promise((resolve) => setImmediate(resolve));
  };
  await landed();
  ctx.fake!.emitShell(
    shell(undefined, [
      { ...project, repositoryIdentity: { canonicalKey: "gitlab.com/acme/shop" } },
    ] as never),
  );
  await landed();
  const act = async (action: string, payload?: unknown) => {
    ctx.host!.dispatch(action, payload);
    await landed();
  };
  /** Turns with a frame after each, as many as a search that ends ever needs. */
  const frames = async () => {
    for (let i = 0; i < 8; i += 1) {
      turns.turn();
      await app.renderOnce();
    }
  };
  await frames();
  return {
    turns,
    answers,
    act,
    frames,
    /** Follows a link to the file; nothing is laid out yet. */
    follow: () =>
      act("link.open", {
        url: `https://gitlab.com/acme/shop/-/merge_requests/7/diffs?file=${encodeURIComponent(FILE)}`,
      }),
    shown: () =>
      ctx.host!.state.get("diff") as { open: boolean; scopeLabel: string; files: unknown[] },
    top: () => Number(findObject(ctx, "diffScroll").get("contentY")),
  };
}

describe("a link's place in the diff viewer", () => {
  it("comes into view, however late the rows are laid out", async () => {
    const view = await open();
    await view.follow();
    // Turns without a frame: another one was drawn just before.
    for (let i = 0; i < 5; i += 1) view.turns.turn();
    await view.frames();
    expect(view.shown().scopeLabel).toBe("!7");
    expect(view.top()).toBeGreaterThan(50);
    expect(view.turns.pending).toBe(0);
  });

  it("is no longer looked for once the diff is closed", async () => {
    const view = await open();
    await view.follow();
    await view.act("diff.close");
    await view.frames();
    expect(view.shown().open).toBe(false);
    expect(view.turns.pending).toBe(0);
  });

  it("is no longer looked for once a refresh failed", async () => {
    const view = await open();
    view.answers.push(
      () => Promise.resolve(CHANGES),
      () => Promise.reject(new Error("offline")),
    );
    await view.follow();
    await view.act("diff.refresh");
    await view.frames();
    expect(view.shown().files).toEqual([]);
    expect(view.turns.pending).toBe(0);
  });

  it("does not scroll a later diff that holds the same file", async () => {
    const view = await open();
    await view.follow();
    await view.act("diff.next");
    await view.frames();
    expect(view.shown()).toMatchObject({ open: true, scopeLabel: "all changes" });
    expect(view.shown().files).toHaveLength(2);
    expect(view.top()).toBe(0);
    expect(view.turns.pending).toBe(0);
  });

  it("does not scroll the thread's own changes opened after it was closed", async () => {
    const view = await open();
    await view.follow();
    await view.act("diff.close");
    await view.act("diff.open", {});
    await view.frames();
    expect(view.shown().files).toHaveLength(2);
    expect(view.top()).toBe(0);
    expect(view.turns.pending).toBe(0);
  });
});
