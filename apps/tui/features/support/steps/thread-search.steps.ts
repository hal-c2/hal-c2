// features/threads/search.feature on the terminal: a sidebar search result, and find in thread
// (the bar under the thread's header; `src/host/threadFind.ts`). And the message search of
// features/mc/orchestration/search.feature, which the sidebar search asks the MC for.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { thread as baseThread } from "../fakeClient.ts";
import { addThread, env, ui } from "../environment.ts";
import { objectRows } from "../design.ts";
import { findBar, findText, markedMatch, openSearchable, type FindWorld } from "../threadSearch.ts";
import {
  click,
  contextMenu,
  filterBy,
  listedRow,
  listedTitles,
  rowPosition,
  sidebar,
} from "../threadUi.ts";
import { at, hostState, message, numberedLines } from "../threadWorld.ts";
import { clickObject, pressKey, settle, snapshot, type World } from "../world.ts";

// --- A sidebar search result -----------------------------------------------------------------

const onScreen = (ctx: World, title: string) => {
  const key = listedRow(ctx, title)?.key;
  return key !== undefined && sidebar(ctx).lines.some((line) => line.key === key);
};

interface SearchWorld extends World {
  chosen?: string;
}

step(
  "the user chooses a sidebar search result for a thread outside the visible list",
  async (ctx: SearchWorld) => {
    for (let n = 1; n <= 40; n += 1) addThread(ctx, `Task ${n}`, { project: "shop" });
    await ui(ctx);
    // With the keys first, then the other thread with the mouse.
    expect(onScreen(ctx, "Fix OAuth loop")).toBe(false);
    await filterBy(ctx, "oauth");
    expect(listedTitles(ctx)).toEqual(["Fix OAuth loop"]);
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expectChosen(ctx, "Fix OAuth loop");

    ctx.host!.dispatch("thread.open", { key: listedRow(ctx, "Task 40")!.key });
    await settle(ctx);
    expect(onScreen(ctx, "Add dark mode")).toBe(false);
    await filterBy(ctx, "dark");
    await click(ctx, rowPosition(ctx, "Add dark mode"));
    ctx.chosen = "Add dark mode";
  },
);

function expectChosen(ctx: World, title: string): void {
  // The search is over: every thread is listed again and the keys are back with the thread.
  expect(sidebar(ctx).filter).toBe("");
  expect(listedTitles(ctx)).toHaveLength(42);
  expect(hostState(ctx, "mode")).not.toBe("filter");
  expect(sidebar(ctx).activeThreadKey).toBe(listedRow(ctx, title)!.key);
  expect(onScreen(ctx, title), `"${title}" is on screen in the list`).toBe(true);
}

step("the search clears and the list scrolls to the opened thread", async (ctx: SearchWorld) => {
  await settle(ctx);
  expectChosen(ctx, ctx.chosen!);
  const [filter] = await objectRows(ctx, "sidebarFilter");
  expect(filter).not.toContain("dark");
});

// --- What was said in the threads --------------------------------------------------------------

interface MessagesWorld extends World {
  /** What the MC was asked to find. */
  asked?: string[];
}

step("a message reads {string}", async (ctx: MessagesWorld, text: string) => {
  addThread(ctx, "Rollout");
  addThread(ctx, "Fix the parser");
  const asked: string[] = (ctx.asked = []);
  // The MC compares apostrophes alike (`HalC2.TextFold`), and answers with the message as written.
  const folded = (words: string) => words.replaceAll("’", "'").toLowerCase();
  await ui(ctx);
  ctx.fake!.override("searchMessages", async (query) => {
    asked.push(query);
    const said = folded(text).includes(folded(query));
    const threadId = env(ctx).threads.find(({ title }) => title === "Rollout")!.id;
    return { matches: said ? [{ threadId, snippet: text }] : [], unasked: [] };
  });
});

step(
  "the user searches messages for {string} without a full-text index",
  async (ctx: MessagesWorld, query: string) => {
    await filterBy(ctx, query);
    await settle(ctx);
    expect(ctx.asked!.at(-1)).toBe(query);
  },
);

step(
  "the results include {string} with its original punctuation",
  async (ctx: MessagesWorld, text: string) => {
    expect(listedTitles(ctx)).toEqual(["Rollout"]);
    const rows = (await snapshot(ctx)).split("\n");
    const heading = rows.findIndex((row) => row.includes("In messages"));
    expect(rows[heading + 1]).toContain("Rollout");
    expect(rows[heading + 2]).toContain(text);
    // Enter opens it, and the search is over.
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(sidebar(ctx).activeThreadKey).toBe(listedRow(ctx, "Rollout")!.key);
    expect(sidebar(ctx).filter).toBe("");
  },
);

/** The older message of "Add dark mode", before enough others that opening at the end hides it. */
step("an older message of {string} says {string}", async (ctx: FindWorld, title, text) => {
  const { id } = env(ctx).threads.find((thread) => thread.title === title)!;
  await ui(ctx);
  const messages = [
    message("m-old", "assistant", text, 0),
    ...Array.from({ length: 30 }, (_, n) =>
      message(`m${n}`, n % 2 ? "assistant" : "user", `Reply ${n}`, 10 + n),
    ),
  ];
  ctx.thread = { ...baseThread(), id, title, messages } as never;
  ctx.fake!.override("searchMessages", async (query) => ({
    // The MC names no message: only whose it is and when it was written.
    matches: text.includes(query)
      ? [{ threadId: id, snippet: text, source: "assistant", messageCreatedAt: at(0) }]
      : [],
    unasked: [],
  }));
});

step("the user opens the thread found", async (ctx: FindWorld) => {
  await settle(ctx);
  await pressKey(ctx, "Enter");
  ctx.fake!.emitThread(ctx.thread! as never);
  await settle(ctx);
});

step(
  "{string} is open at that message, with {string} marked",
  async (ctx: FindWorld, title: string, text: string) => {
    expect(sidebar(ctx).activeThreadKey).toBe(listedRow(ctx, title)!.key);
    expect(markedMatch(ctx)).toMatchObject({ text });
    const screen = await snapshot(ctx);
    expect(screen).toContain("the palette reads");
    expect(screen).not.toContain("Reply 29");
  },
);

// --- Find in the open thread -----------------------------------------------------------------

async function find(ctx: FindWorld, text: string): Promise<void> {
  await pressKey(ctx, "Ctrl+X");
  await pressKey(ctx, "/");
  expect(findBar(ctx)).not.toBeNull();
  await findText(ctx, text);
}

step("the open thread can be searched", (ctx: FindWorld) =>
  openSearchable(ctx, [message("m1", "user", "Please deploy it", 0)]),
);

step("the user opens the menu on the thread's title", (ctx: World) =>
  clickObject(ctx, "conversationTitle"),
);

step("{string} is its first entry, even for a client that can only read", (ctx: World, label) => {
  const [first] = contextMenu(ctx)!.items;
  expect(first).toMatchObject({ label });
  // Nothing about it asks for more than reading: it is not disabled, and finding sends nothing.
  expect((first as { disabled?: boolean }).disabled ?? false).toBe(false);
});

step(
  "the find bar opens on the open thread with the cursor in its field",
  async (ctx: FindWorld) => {
    await settle(ctx);
    expect(contextMenu(ctx)).toBeNull();
    expect(await objectRows(ctx, "findBar")).toEqual([expect.stringContaining("Find in thread")]);
    // What is typed goes into the field, and is found in the open thread.
    await findText(ctx, "deploy");
    expect((await objectRows(ctx, "findBar"))[0]).toMatch(/^deploy\s+1\/1$/);
    expect(ctx.asked).toEqual([{ threadId: ctx.thread!.id, query: "deploy", offset: 0 }]);
    expect(hostState(ctx, "composer").text).toBe("");
  },
);

step(
  "one message contains {int} occurrences of {string}",
  (ctx: FindWorld, count: number, word: string) =>
    openSearchable(ctx, [
      message("m1", "user", "Go on", 0),
      message("m2", "assistant", `${word} `.repeat(count).trim(), 10),
    ]),
);

step("the user finds {string} in the thread", (ctx: FindWorld, text: string) => find(ctx, text));

step("all {int} matches can be visited in order", async (ctx: FindWorld, total: number) => {
  /** Match `index` (from 0) is counted, and marked where it is in the message. */
  const expectAt = async (index: number) => {
    await settle(ctx);
    expect(findBar(ctx)).toMatchObject({ count: `${index + 1}/${total}`, error: "" });
    const marked = markedMatch(ctx)!;
    expect(marked.text).toBe("ab");
    expect(marked.before.length).toBe(index * "ab ".length);
  };
  const nextTimes = (times: number) => {
    for (let n = 0; n < times; n += 1) ctx.host!.dispatch("thread.find.next");
  };
  await expectAt(0);
  for (let index = 1; index <= 5; index += 1) {
    await pressKey(ctx, "Enter");
    await expectAt(index);
  }
  // Presses faster than the answers all count, so every match in between has its turn.
  nextTimes(total / 2);
  await expectAt(5 + total / 2);
  nextTimes(total / 2 - 6);
  await expectAt(total - 1);
  await pressKey(ctx, "Enter");
  await expectAt(0);
  // And back, on terminals that tell Shift+Enter from Enter and on those that do not.
  await pressKey(ctx, "Shift+Enter");
  await expectAt(total - 1);
  await pressKey(ctx, "Up");
  await expectAt(total - 2);
});

step(
  "only line {int} of a message of {int} lines contains {string}",
  (ctx: FindWorld, at: number, count: number, word: string) =>
    openSearchable(ctx, [
      message("m1", "user", "Go on", 0),
      message("m2", "assistant", numberedLines(count, { [at]: `Here is the ${word}.` }), 10),
    ]),
);

step("the line with the match is on screen", async (ctx: FindWorld) => {
  expect(findBar(ctx)).toMatchObject({ count: "1/1", error: "" });
  const { text } = markedMatch(ctx)!;
  await settle(ctx);
  expect(await snapshot(ctx)).toContain(`Here is the ${text}.`);
});

step("a video has a generated failure description", async (ctx: FindWorld) => {
  const video = { type: "file", id: "v1", name: "demo.mp4", mimeType: "video/mp4", sizeBytes: 9 };
  await openSearchable(ctx, [
    message("m1", "user", "Here is the demo", 0, { attachments: [video] } as never),
  ]);
  // What the terminal says of a video it has no link to play from.
  expect(await settle(ctx)).toContain("link unavailable");
});

step("the user searches the thread for words found only in that description", (ctx: FindWorld) =>
  find(ctx, "unavailable"),
);

step("the search returns no match", async (ctx: FindWorld) => {
  expect(findBar(ctx)).toMatchObject({ count: "No matches", error: "" });
  expect((await objectRows(ctx, "findBar"))[0]).toMatch(/No matches$/);
  expect(markedMatch(ctx)).toBeNull();
  // The message itself is searched.
  await pressKey(ctx, "Escape");
  await find(ctx, "demo");
  expect(findBar(ctx)!.count).toBe("1/1");
  expect(markedMatch(ctx)!.text).toBe("demo");
});

step("a message mentions {string}", (ctx: FindWorld, path: string) =>
  openSearchable(ctx, [
    message("m1", "user", `Look at ${path}`, 0),
    // As the prompt's @ menu writes it.
    message("m2", "assistant", `I changed [${path.split("/").at(-1)}](${path}).`, 10),
  ]),
);

// In whatever the scenario has opened to search; the thread itself when it names nothing else.
step("the user searches for {string}", (ctx: FindWorld, text: string) =>
  (ctx.search ?? find)(ctx, text),
);

step("the message matches with the underscores intact", async (ctx: FindWorld) => {
  expect(findBar(ctx)!.count).toBe("1/2");
  expect(markedMatch(ctx)).toEqual({ text: "__init__.py", before: "Look at pkg/" });
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(findBar(ctx)!.count).toBe("2/2");
  expect(markedMatch(ctx)).toEqual({ text: "__init__.py", before: "I changed " });
});
