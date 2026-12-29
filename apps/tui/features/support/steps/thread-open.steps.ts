// Opening a thread the list does not have yet (threads/creating.feature): the thread is
// served by a fake MC (fakeThreadMc.ts) and read by the real client, so what the MC says of
// a thread that is not made yet, was deleted or is archived is what the shell acts on.
import { expect } from "bun:test";

import type { TuiClient } from "../../../src/connection.ts";
import { step } from "../../steps.ts";
import { addThread, change, env, ENVIRONMENT_ID, flush, threadNamed, ui } from "../environment.ts";
import { startFakeThreadMc, type FakeThreadMc, type ThreadRow } from "../fakeThreadMc.ts";
import { thread } from "../fakeClient.ts";
import { connectTo, threadRows } from "../streamSyncWorld.ts";
import { message, timelineText } from "../threadWorld.ts";
import { chooseCommand, listedRow, selectThread, statusText } from "../threadUi.ts";
import { addItem, startRun, type TurnWorld } from "../turnWorld.ts";
import { pressKey, settle, snapshot, typeText, type World } from "../world.ts";

interface Served {
  readonly id: string;
  readonly mc: FakeThreadMc;
  readonly client: TuiClient;
}

interface OpenWorld extends World {
  served?: Served;
}

const REPLY = "Checkout adds the tax now.";

/** A thread one turn long, as the MC holds it. */
async function rowsOf(id: string, title: string): Promise<ThreadRow[]> {
  const made = {
    app: true,
    fake: { emitThread: () => {} },
    thread: { ...thread(), id, title },
  } as unknown as TurnWorld;
  await startRun(made, 30);
  await addItem(made, "assistant_message", { id: `${id}-reply`, text: REPLY });
  return threadRows(made);
}

/** The rows as the events that create them. */
const created = (rows: ReadonlyArray<ThreadRow>) =>
  rows.map(([kind, id, entity]) => [kind, id, { s: entity }] as const);

/** This client reads the thread `id` from a fake MC that holds `rows`. */
async function serve(ctx: OpenWorld, id: string, rows: ReadonlyArray<ThreadRow>): Promise<Served> {
  await ui(ctx);
  const mc = startFakeThreadMc({
    threadId: id,
    rows,
    environmentId: ENVIRONMENT_ID,
    mc: "home@fake",
  });
  const client = connectTo(mc, ENVIRONMENT_ID);
  ctx.cleanups.push(async () => {
    await client.dispose();
    mc.stop();
  });
  ctx.fake!.override("findThread", client.findThread);
  ctx.fake!.override("peekThread", client.peekThread);
  const others: TuiClient["subscribeThread"] = ctx.fake!.override(
    "subscribeThread",
    (threadId, onThread) =>
      threadId === (id as never)
        ? client.subscribeThread(threadId, onThread)
        : others(threadId, onThread),
  );
  return (ctx.served = { id, mc, client });
}

const openThreadId = (ctx: World) =>
  (ctx.host!.state.get("page") as { threadId?: string }).threadId;

async function follow(ctx: World, id: string) {
  await chooseCommand(ctx, "Open a thread link…");
  await typeText(ctx, `hal-c2://thread/${ENVIRONMENT_ID}/${id}`);
  await pressKey(ctx, "Enter");
  await ctx.host!.settled();
  await settle(ctx);
}

/** The open thread is the served one, and its messages are on screen. */
async function expectConversation(ctx: OpenWorld) {
  await flush(ctx);
  expect(openThreadId(ctx)).toBe(ctx.served!.id);
  const shown = timelineText(ctx).join("\n");
  expect(shown).toContain("Add tax to the cart");
  expect(shown).toContain(REPLY);
}

// --- Not in the list yet --------------------------------------------------------------------

step(
  "another client has just created the thread {string}",
  async (ctx: OpenWorld, title: string) => {
    await serve(ctx, "just-made", await rowsOf("just-made", title));
  },
);

step("the thread list here does not show {string} yet", async (ctx: OpenWorld, title: string) => {
  expect(ctx.fake!.latestShell().threads.map((row) => row.title)).not.toContain(title);
  expect(listedRow(ctx, title)).toBeUndefined();
});

step("the user opens a link to {string}", (ctx: OpenWorld) => follow(ctx, ctx.served!.id));

step("{string} opens with its history", async (ctx: OpenWorld, title: string) => {
  await expectConversation(ctx);
  // It stays open when the list changes without it, and once the list has it.
  change(ctx, () => void addThread(ctx, "Something else"));
  await expectConversation(ctx);
  const row = addThread(ctx, title);
  change(ctx, () => Object.assign(row, { id: ctx.served!.id }));
  await expectConversation(ctx);
  expect(listedRow(ctx, title)).toBeDefined();
});

// The terminal has no start page: the thread the link was followed from stays open, as it does
// for a link that leads nowhere (fork-and-lineage.feature, moving-between-machines.feature).
step(
  "a link to a deleted or archived thread still returns to the start page",
  async (ctx: OpenWorld) => {
    await selectThread(ctx, "Current work");
    const from = openThreadId(ctx);
    const at = new Date(ctx.nowMs ?? 0).toISOString();
    const refuses = async (id: string, says: string) => {
      await follow(ctx, id);
      expect(statusText(ctx)).toBe(says);
      expect(openThreadId(ctx)).toBe(from);
    };
    const archived = "That thread is archived: open it from the archive.";
    for (const [field, says] of [
      ["deletedAt", "Thread no longer available."],
      ["archivedAt", archived],
    ] as const) {
      const rows = await rowsOf(field, "Old work");
      const ended = rows.map(([kind, id, entity]): ThreadRow =>
        kind === "thread" ? [kind, id, { ...entity, [field]: at }] : [kind, id, entity],
      );
      await serve(ctx, field, ended);
      await refuses(field, says);
    }
    // Archived, and in this client's list as such.
    const listed = addThread(ctx, "Older work");
    change(ctx, () => Object.assign(listed, { archivedAt: at }));
    await refuses(listed.id, archived);
  },
);

// --- Deleted ---------------------------------------------------------------------------------

step(
  "the timeline of {string} links to a thread that has been deleted",
  async (ctx: OpenWorld & { linkWords?: string }, title: string) => {
    const at = new Date(ctx.nowMs ?? 0).toISOString();
    const rows = await rowsOf("gone", "Old work");
    const deleted = rows.map(([kind, id, entity]): ThreadRow =>
      kind === "thread" ? [kind, id, { ...entity, deletedAt: at }] : [kind, id, entity],
    );
    await serve(ctx, "gone", deleted);
    const { id, projectId } = addThread(ctx, title);
    await flush(ctx);
    await selectThread(ctx, title);
    ctx.linkWords = "the old plan";
    // The link names no machine, so only asking the MC can tell that its thread is gone.
    ctx.fake!.emitThread({
      ...thread(),
      id,
      projectId,
      title,
      messages: [message("m-link", "assistant", "See [the old plan](hal-c2://thread/gone).", 5)],
    } as never);
    await settle(ctx);
  },
);
step("{string} stays open", async (ctx: OpenWorld, title: string) => {
  await ctx.host!.settled();
  await settle(ctx);
  expect(openThreadId(ctx)).toBe(threadNamed(ctx, title).id);
  expect(timelineText(ctx).join("\n")).toContain("See the old plan");
});
step("the user is told the thread is no longer available", async (ctx: OpenWorld) => {
  expect(statusText(ctx)).toBe("Thread no longer available.");
  expect(await snapshot(ctx)).toContain("Thread no longer available.");
});

// --- Read before the MC made it -------------------------------------------------------------

step(
  "the client asked for the new thread {string} before the MC had created it",
  async (ctx: OpenWorld) => {
    await serve(ctx, "early", []);
    await follow(ctx, "early");
  },
);

step("the MC answered that it does not exist", (ctx: OpenWorld) => {
  // The MC keeps no word for it: it answers with a snapshot that holds nothing.
  expect(ctx.served!.mc.subs.map(({ answer, rows }) => ({ answer, rows }))).toEqual([
    { answer: "snapshot", rows: [] },
  ]);
  expect(statusText(ctx)).toBe("Thread no longer available.");
});

step("the user opens {string} once it is created", async (ctx: OpenWorld, title: string) => {
  const { mc, id } = ctx.served!;
  // Nothing the first read left open brings it: the user's opening it does.
  mc.append(created(await rowsOf(id, title)), true);
  const row = addThread(ctx, title);
  change(ctx, () => Object.assign(row, { id }));
  await selectThread(ctx, title);
});

step("the client asks the MC again and shows its conversation", async (ctx: OpenWorld) => {
  const { mc, client, id } = ctx.served!;
  await mc.until(() => mc.subs.length === 2, "the thread to be asked for again");
  await client.findThread(id as never, "");
  await expectConversation(ctx);
});

step("a thread the MC said was deleted stays deleted", async (ctx: OpenWorld) => {
  const { mc, client, id } = ctx.served!;
  const at = new Date(ctx.nowMs ?? 0).toISOString();
  mc.append([["thread", id, { s: { deletedAt: at } }]]);
  change(ctx, (environment) => {
    environment.threads.splice(environment.threads.indexOf(threadNamed(ctx, "Fix checkout")), 1);
  });
  // The client lets the stream go once it hears of the deletion.
  await mc.until(() => mc.live === 0, "the client to take the deletion in");
  await settle(ctx);
  // Asked for once more, the MC still has its rows; it is gone all the same.
  expect(await client.findThread(id as never, "")).toBe("missing");
  await follow(ctx, id);
  expect(statusText(ctx)).toBe("Thread no longer available.");
  expect(openThreadId(ctx)).not.toBe(id);
  expect(client.peekThread(id as never)).toBeNull();
});

// --- A link followed while the environment is away (mobile/navigation-and-deep-links.feature) -

/** Out of reach: the list on screen is the one from before. */
const goOffline = async (ctx: OpenWorld) => {
  ctx.fake!.emitConnection("reconnecting");
  await settle(ctx);
};

/** The environment is back, and the MC has said what it holds of the thread. */
const comeBack = async (ctx: OpenWorld) => {
  const { mc, client, id } = ctx.served!;
  mc.reachable();
  ctx.fake!.emitConnection("connected");
  const found = await client.findThread(id as never, ENVIRONMENT_ID);
  await flush(ctx);
  await settle(ctx);
  return found;
};

/** A link to `id`, which only an MC that is out of reach can speak for. */
const followOffline = async (ctx: OpenWorld, id: string, rows: ReadonlyArray<ThreadRow>) => {
  const { mc } = await serve(ctx, id, rows);
  mc.drop(true);
  await goOffline(ctx);
  await follow(ctx, id);
};

/** Open and waiting: nothing said it is missing, and the list's own changes leave it be. */
const expectWaiting = async (ctx: OpenWorld, listChanges: () => void) => {
  change(ctx, listChanges);
  await settle(ctx);
  expect(openThreadId(ctx)).toBe(ctx.served!.id);
  expect(statusText(ctx)).not.toContain("no longer available");
};

// The phone's pairing is this terminal's: the one environment it is a client of.
step("the phone is paired with {string}", (ctx: OpenWorld, label: string) => {
  env(ctx).machines = [{ id: ENVIRONMENT_ID, label, online: true }];
});

step("{string} has the thread {string}", (ctx: OpenWorld, _machine: string, title: string) => {
  addThread(ctx, title);
});

step(
  "the client still shows the thread list it saved before going offline",
  async (ctx: OpenWorld) => {
    addThread(ctx, "Current work");
    addThread(ctx, "Other work");
    await ui(ctx);
    await selectThread(ctx, "Current work");
    await goOffline(ctx);
    expect(listedRow(ctx, "Current work")).toBeDefined();
  },
);

step(
  "the user follows a link to a thread created since on another device",
  async (ctx: OpenWorld) =>
    followOffline(ctx, "made-since", await rowsOf("made-since", "Made elsewhere")),
);

step("the link stays on that thread while the environment catches up", (ctx: OpenWorld) =>
  expectWaiting(ctx, () => void addThread(ctx, "Listed first")),
);

step("the thread opens once it arrives, instead of a new thread", async (ctx: OpenWorld) => {
  expect(await comeBack(ctx)).toBe("open");
  expect(ctx.host!.state.get("page")).toMatchObject({ kind: "thread" });
  await expectConversation(ctx);
});

step(
  "only a thread still missing once the environment is up to date leaves the link",
  async (ctx: OpenWorld) => {
    // One the user left by themselves takes nobody anywhere.
    await followOffline(ctx, "never-made-either", []);
    await selectThread(ctx, "Current work");
    const chosen = openThreadId(ctx);
    expect(await comeBack(ctx)).toBe("missing");
    expect(openThreadId(ctx)).toBe(chosen);
    expect(statusText(ctx)).not.toContain("no longer available");
    // One still open says so, and what was open before is back.
    await selectThread(ctx, "Other work");
    const from = openThreadId(ctx);
    await followOffline(ctx, "never-made", []);
    await expectWaiting(ctx, () => void addThread(ctx, "Listed second"));
    expect(await comeBack(ctx)).toBe("missing");
    expect(statusText(ctx)).toBe("Thread no longer available.");
    expect(openThreadId(ctx)).toBe(from);
  },
);
