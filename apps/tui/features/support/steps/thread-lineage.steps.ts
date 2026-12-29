// threads/fork-and-lineage.feature and threads/titles.feature: what the user does to a fork
// from its row's menu. Merging it back is asked for first, and what the MC refused is said
// until the next try; a fork's new title is made on the MC and shown when its row has it.
import { expect } from "bun:test";

import { threadKey } from "../../../src/host/sidebarState.ts";
import { AUTO_SETTLE_MENU_LABEL } from "../../../src/threadMenu.logic.ts";
import { step } from "../../steps.ts";
import {
  addThread,
  autoSettleSweep,
  change,
  env,
  flush,
  threadNamed,
  ui,
  type EnvThread,
} from "../environment.ts";
import {
  chooseMenuItem,
  contextMenu,
  fromMenu,
  listedRow,
  openMenu,
  selectThread,
  statusText,
  threadRows,
} from "../threadUi.ts";
import { thread } from "../fakeClient.ts";
import { pressKey, snapshot, type World } from "../world.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import { restart } from "./project-filter.steps.ts";

interface LineageWorld extends World {
  refusal?: string;
  tried?: number;
  again?: () => Promise<void>;
  /** What the next attempt waits for. */
  answers?: Promise<void>;
}

const FORK = "Try Stripe";

/** The fork of `source`, done with a turn of its own. */
const forkOf = (ctx: World, title: string, source: EnvThread, fields: Partial<EnvThread> = {}) =>
  addThread(ctx, title, {
    projectId: source.projectId,
    lineage: {
      rootThreadId: source.id,
      parentThreadId: source.id,
      relationshipToParent: "fork",
    },
    ...fields,
  });

const DONE = {
  turnId: "run-1",
  state: "completed",
  requestedAt: "2026-01-01T00:00:00.000Z",
  startedAt: "2026-01-01T00:00:00.000Z",
  completedAt: "2026-01-01T00:01:00.000Z",
  assistantMessageId: null,
} as never;

const MERGE = /^merge back into "(.+)"$/;

step(
  /^the MC rejects the next attempt to (merge back into ".+"|disconnect the agent session of) "(.+)"$/,
  async (ctx: LineageWorld, action: string, title: string) => {
    const source = addThread(ctx, "Plan billing");
    forkOf(ctx, title, source, { latestTurn: DONE, session: { status: "ready" } });
    ctx.tried = 0;
    ctx.refusal = MERGE.test(action)
      ? "The source thread is gone from this machine."
      : "The agent's process did not answer.";
    await ui(ctx);
    const attempt = async () => {
      ctx.tried! += 1;
      await ctx.answers;
      if (ctx.tried === 1) throw new Error(ctx.refusal);
    };
    ctx.fake!.override(MERGE.test(action) ? "mergeThreadBack" : "stopSession", attempt as never);
  },
);

step(
  /^the user chooses to (merge back into ".+"|disconnect the agent session of) "(.+)"$/,
  async (ctx: LineageWorld, action: string, title: string) => {
    const source = MERGE.exec(action)?.[1];
    ctx.again = async () => {
      if (source === undefined) {
        await selectThread(ctx, title);
        await runPaletteCommand(ctx, "Stop session");
      } else {
        const before = ctx.tried;
        await fromMenu(ctx, title, "Merge back into its source…");
        // Which goes into which is on screen, and nothing is merged yet.
        expect(await snapshot(ctx)).toContain(`merge “${title}” back into “${source}”`);
        expect(ctx.tried).toBe(before);
        await pressKey(ctx, "Enter");
      }
      await flush(ctx);
    };
    await ctx.again();
  },
);

const errorOnScreen = (ctx: World) => (ctx.host!.state.get("statusRow") as { label: string }).label;

step("the user sees the MC's error", async (ctx: LineageWorld) => {
  expect(ctx.tried).toBe(1);
  expect(statusText(ctx)).toContain(ctx.refusal!);
  // The bottom row cuts a long one; the status history has it whole.
  expect(await snapshot(ctx)).toContain(errorOnScreen(ctx));
});

step("the error goes away when the user tries again", async (ctx: LineageWorld) => {
  // Held back, so it is the try and not its success that takes the error away.
  const shown = errorOnScreen(ctx);
  let answer = () => {};
  ctx.answers = new Promise<void>((resolve) => (answer = resolve));
  await ctx.again!();
  expect(ctx.tried).toBe(2);
  expect(ctx.host!.state.get("statusError")).toBeNull();
  expect(await snapshot(ctx)).not.toContain(shown);
  answer();
  await flush(ctx);
  expect(await snapshot(ctx)).not.toContain(shown);
});

step("a fork has inherited messages and no follow-up yet", async (ctx: LineageWorld) => {
  const source = addThread(ctx, "Plan billing", { latestTurn: DONE });
  // It has no turn of its own, and its row says nothing of the messages it inherited.
  forkOf(ctx, FORK, source, { latestUserMessageAt: null });
  env(ctx).makesTitles = true;
  await ui(ctx);
  // The MC takes the request on, and makes the title from what the fork inherited.
  ctx.fake!.override("regenerateThreadTitle", async (id, requestId) => {
    expect(id as string).toBe(threadNamed(ctx, FORK).id);
    change(ctx, () => (threadNamed(ctx, FORK).titleRegeneration = { requestId }));
  });
});

step("the user regenerates its title", async (ctx: LineageWorld) => {
  await fromMenu(ctx, FORK, "Regenerate title");
  // Asked for once: its menu says that one is being made.
  await openMenu(ctx, FORK);
  expect(contextMenu(ctx)!.items.map((item) => item.label)).toContain("Regenerating title…");
  await pressKey(ctx, "Escape");
});

step("the title uses the conversation up to the fork point", async (ctx: LineageWorld) => {
  const made = "Move billing over to Stripe";
  change(ctx, () =>
    Object.assign(threadNamed(ctx, FORK), { title: made, titleRegeneration: null }),
  );
  await flush(ctx);
  expect(listedRow(ctx, made)).toBeDefined();
  expect(listedRow(ctx, "Plan billing")).toBeDefined();
  expect(statusText(ctx)).toBe(`Title is now “${made}”.`);
});

// --- a fork of a thread with a place and settings of its own ----------------------------------

const COPY = "Plan billing fork";

/** What the panes say of the parent of the thread `id`, opened. */
async function parentShown(ctx: World, id: string) {
  ctx.fake!.emitThread({ ...thread(), id: id as never });
  ctx.host!.dispatch("thread.open", { key: threadKey(id) });
  await flush(ctx);
  ctx.host!.dispatch("agents.show", null);
  await flush(ctx);
  return {
    panel: (ctx.host!.state.get("agents") as { parent: string | null }).parent,
    screen: (await snapshot(ctx)).includes("↳ Quarterly review"),
  };
}

/** The checked one of a thread's two auto-settle settings, as its menu shows them. */
async function autoSettleSetting(ctx: World, title: string) {
  await openMenu(ctx, title);
  await chooseMenuItem(ctx, AUTO_SETTLE_MENU_LABEL);
  const checked = contextMenu(ctx)!.items.filter((item) => item.label.startsWith("✓"));
  await pressKey(ctx, "Escape");
  return checked.map((item) => item.label.slice(2));
}

step(
  "{string} is pinned, never auto-settles and was started as another thread's subagent",
  async (ctx: LineageWorld, title: string) => {
    const at = "2026-07-02T00:00:00.000Z";
    const { id } = addThread(ctx, "Quarterly review", { activeOrderKey: "a1" });
    const source = addThread(ctx, title, {
      pinnedAt: at,
      activeOrderKey: "a0",
      autoSettleDisabledAt: at,
      lineage: { rootThreadId: id, parentThreadId: id, relationshipToParent: "subagent" },
    });
    // The Background's client has no settings of its threads: this one is the environment's.
    await restart(ctx);
    expect(await parentShown(ctx, source.id)).toEqual({ panel: "Quarterly review", screen: true });
  },
);

step("a client forks {string}", async (ctx: LineageWorld, title: string) => {
  // The row the MC lists for a fork (`Commands.Thread.fork`): its own place, its source's root.
  change(ctx, () => {
    const source = threadNamed(ctx, title);
    const { rootThreadId } = source.lineage!;
    forkOf(ctx, `${title} fork`, source).lineage!.rootThreadId = rootThreadId;
  });
  await flush(ctx);
});

step("the fork is not pinned and is at the top of Active", async (ctx: LineageWorld) => {
  const active = threadRows(ctx).filter(({ thread }) => thread.section === "active");
  expect(active.map(({ thread }) => [thread.title, thread.pinned])).toEqual([
    [COPY, false],
    ["Plan billing", true],
    ["Quarterly review", false],
  ]);
});

step("the fork settles on its own like any new thread", async (ctx: LineageWorld) => {
  expect(await autoSettleSetting(ctx, COPY)).toEqual(["Enabled"]);
  autoSettleSweep(ctx);
  await flush(ctx);
  expect(listedRow(ctx, COPY)?.thread.section).toBe("settled");
  expect(threadNamed(ctx, COPY).settledOverride).toBe("settled");
});

step("the fork is not listed as a subagent of any thread", async (ctx: LineageWorld) => {
  expect(await parentShown(ctx, threadNamed(ctx, COPY).id)).toEqual({
    panel: null,
    screen: false,
  });
});
