// threads/tags.feature in the terminal. The MC keeps the tags and serves the settings; the client
// leaves tagged threads out of what it shows (`host/hiddenThreads.ts`). A settings file edited by
// hand reaches it as the MC pushes the settings it read.
import { expect } from "bun:test";
import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";

import type { TuiSelectState } from "../../../src/host/composerState.ts";
import { step } from "../../steps.ts";
import { addThread, change, type EnvThread, flush, threadNamed, ui } from "../environment.ts";
import { thread } from "../fakeClient.ts";
import { ready, settle } from "../gitWorld.ts";
import { listedTitles, palette, selectThread, statusText } from "../threadUi.ts";
import { pressKey, snapshot, typeText, type World } from "../world.ts";
import { openPullRequest } from "./pull-request-actions.steps.ts";
import { command, pick } from "./slice-repository.steps.ts";

/** The thread on screen while the others are hidden; "Fix login" was forked from it. */
const OPEN = "Notes";
const select = (ctx: World) => ctx.host!.state.get("select") as TuiSelectState;
const labels = (ctx: World) => select(ctx).options.map(({ label }) => label);
const notified = (ctx: World) =>
  (ctx.host!.state.get("notifications") as { items: { description: string }[] }).items.map(
    ({ description }) => description,
  );
const openTitle = (ctx: World) => (ctx.host!.state.get("page") as { title?: string }).title;

/** The settings the MC serves once its file says so. */
async function hide(ctx: World, on: boolean, tag = "demo") {
  ctx.fake!.settings.emitServerSettings({
    ...DEFAULT_SERVER_SETTINGS,
    hiddenThreadTags: [tag],
    hideTaggedThreads: on,
  });
  await flush(ctx);
}

const turn = (state: "running" | "completed") =>
  ({
    turnId: "turn-1",
    state,
    requestedAt: "2026-07-15T11:00:00.000Z",
    startedAt: "2026-07-15T11:00:00.000Z",
    completedAt: state === "completed" ? "2026-07-15T11:05:00.000Z" : null,
    assistantMessageId: null,
  }) as unknown as EnvThread["latestTurn"];

const finish = async (ctx: World, title: string) => {
  change(ctx, () => {
    Object.assign(threadNamed(ctx, title), {
      session: { status: "idle" },
      latestTurn: turn("completed"),
    });
  });
  await flush(ctx);
};

/** `title`, forked from the open thread and working, with `tags`. */
async function working(ctx: World, title: string, tags: string[]) {
  const open = addThread(ctx, OPEN);
  addThread(ctx, title, {
    tags,
    session: { status: "running" },
    latestTurn: turn("running"),
    lineage: { rootThreadId: open.id, parentThreadId: open.id, relationshipToParent: "fork" },
  });
  await ui(ctx);
  await selectThread(ctx, OPEN);
  const { id, projectId } = open;
  ctx.fake!.emitThread({ ...thread(), id, projectId, title: OPEN } as never);
  await settle(ctx);
}

/** What the "@" menu and the palette's "linked threads" offer for `title`. */
async function mentions(ctx: World, title: string): Promise<string[]> {
  // A file of that name is always offered, so the menu is known to be there.
  const word = title.split(" ")[0]!;
  ctx.fake!.override("searchEntries", async () => [{ path: `${word}.md`, kind: "file" }] as never);
  await typeText(ctx, "@");
  await settle(ctx);
  await typeText(ctx, word);
  await settle(ctx);
  const [file, ...found] = labels(ctx);
  expect(file).toBe(`${word}.md`);
  await pressKey(ctx, "Escape");
  for (const _ of `@${word}`) await pressKey(ctx, "Backspace");
  return found;
}
async function related(ctx: World): Promise<string[]> {
  await pressKey(ctx, "Ctrl+K");
  await typeText(ctx, "linked threads");
  const offered = palette(ctx).commands.some(({ action }) => action === "thread.relatives");
  if (!offered) {
    await pressKey(ctx, "Escape");
    return [];
  }
  await pressKey(ctx, "Enter");
  await flush(ctx);
  const found = labels(ctx);
  await pressKey(ctx, "Escape");
  return found;
}

step(
  "the machine's settings hide threads tagged {string} with hiding switched off",
  async (ctx: World, tag: string) => {
    await working(ctx, "Fix login", []);
    await hide(ctx, false, tag);
  },
);

step("{string} carries the tag {string}", async (ctx: World, title: string, tag: string) => {
  change(ctx, () => {
    threadNamed(ctx, title).tags = [tag];
  });
  await finish(ctx, title);
  expect(listedTitles(ctx)).toEqual([title, OPEN]);
  expect(notified(ctx)).toEqual([title]);
});

step("the settings file is changed to switch hiding on", (ctx: World) => hide(ctx, true));

step(
  "{string} leaves the thread list, the command palette, mentions and notifications",
  async (ctx: World, title: string) => {
    expect(listedTitles(ctx)).toEqual([OPEN]);
    expect(notified(ctx)).toEqual([]);
    expect(await mentions(ctx, title)).toEqual([]);
    expect(await related(ctx)).toEqual([]);
    const screen = await snapshot(ctx);
    expect(screen).not.toContain(title);
    // How many there are would say that one is missing.
    expect(statusText(ctx)).toContain("1 thread(s)");
  },
);

step("switching hiding off brings it back", async (ctx: World) => {
  const title = "Fix login";
  await hide(ctx, false);
  expect(listedTitles(ctx)).toEqual([title, OPEN]);
  expect(notified(ctx)).toEqual([title]);
  expect(await mentions(ctx, title)).toEqual([title]);
  expect(await related(ctx)).toEqual([title]);
  expect(await snapshot(ctx)).toContain(title);
});

step("{string} is hidden by its tag while its agent works", async (ctx: World, title: string) => {
  await working(ctx, title, ["demo"]);
  // It is on screen when hiding is switched on.
  await hide(ctx, false);
  await selectThread(ctx, title);
  expect(openTitle(ctx)).toBe(title);
  await hide(ctx, true);
  expect(openTitle(ctx)).toBe(OPEN);
  expect(await snapshot(ctx)).not.toContain(title);
});

step("the agent's turn finishes", (ctx: World) => finish(ctx, "Fix login"));

step("the turn is complete on the MC", (ctx: World) => {
  expect(threadNamed(ctx, "Fix login").latestTurn?.state).toBe("completed");
  // Hiding asked nothing of the MC: the agent was not stopped, nor the thread put away.
  const asked = ctx.fake!.calls.map(({ method }) => method);
  for (const method of ["interrupt", "settleThread", "archiveThread", "deleteThread"])
    expect(asked).not.toContain(method);
});

step("no notification names {string}", async (ctx: World, title: string) => {
  expect(notified(ctx)).toEqual([]);
  expect(await snapshot(ctx)).not.toContain(title);
});

step("{string} is hidden by its tag", async (ctx: World, title: string) => {
  await working(ctx, title, ["demo"]);
  await hide(ctx, true);
  expect(listedTitles(ctx)).toEqual([OPEN]);
});

const UNDER = ["Read the logs", "What broke?"];
step("{string} has a subagent and a side chat with no tags", async (ctx: World, title: string) => {
  const parentThreadId = threadNamed(ctx, title).id;
  const under = { rootThreadId: parentThreadId, parentThreadId };
  addThread(ctx, UNDER[0]!, { lineage: { ...under, relationshipToParent: "subagent" } });
  addThread(ctx, UNDER[1]!, {
    lineage: { ...under, relationshipToParent: "fork", sideChat: true },
  });
  change(ctx, () => {});
  await flush(ctx);
});

step("neither the subagent nor the side chat is shown", async (ctx: World) => {
  // Neither has a row of its own anywhere, so what can show one is opening it.
  const open = async (title: string) => {
    ctx.host!.dispatch("thread.open", { key: `local:${threadNamed(ctx, title).id}` });
    await flush(ctx);
    return openTitle(ctx);
  };
  for (const title of UNDER) {
    expect(await open(title)).toBe(OPEN);
    expect(statusText(ctx)).toBe("That thread is not shown while tagged threads are hidden.");
    expect(await snapshot(ctx)).not.toContain(title);
  }
  // They are there: with hiding off each opens.
  await hide(ctx, false);
  for (const title of UNDER) expect(await open(title)).toBe(title);
});

const UNSEEN = "Private plan";
step("hiding tagged threads is switched on", async (ctx: World) => {
  await ready(ctx);
  openPullRequest(ctx, 12);
  await hide(ctx, true);
});

step("a pull request links a thread this client has not loaded", (ctx: World) => {
  const linked = (id: string, title: string) => ({
    id,
    projectId: "p1",
    title,
    archivedAt: null,
    settled: false,
  });
  const threads = [linked("t1", "Thread one"), linked("t-unseen", UNSEEN)];
  ctx.fake!.override("linkedThreads", async () => ({ threads }) as never);
});

const lookAtThreads = async (ctx: World) => {
  await command(ctx, "Pull request actions…");
  await pick(ctx, "#12 Add tax to the cart");
  await pick(ctx, "Continue in a thread…");
};
step("the user looks at the pull request's threads", lookAtThreads);

step("that thread is not shown", async (ctx: World) => {
  expect(labels(ctx)).toEqual(["Thread one", "Start a new thread"]);
  expect(await settle(ctx)).not.toContain(UNSEEN);
  // It is the hiding that leaves it out.
  await pressKey(ctx, "Escape");
  await hide(ctx, false);
  await lookAtThreads(ctx);
  expect(labels(ctx)).toEqual(["Thread one", UNSEEN, "Start a new thread"]);
});
